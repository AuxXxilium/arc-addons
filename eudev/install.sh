#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

# Point modprobe/modinfo/depmod under the rootfs $1 ("" for the ramdisk) at kmod.
_link_kmod() {
  for _T in modprobe modinfo depmod; do
    [ -L "${1}/usr/sbin/${_T}" ] || ln -vsf /usr/bin/kmod "${1}/usr/sbin/${_T}"
  done
}

# _igpu_share <vendor+device>: true when that Intel iGPU is an SR-IOV virtual
# function: it has no I/O BAR (4), a whole iGPU always has one. DG1, DG2 and
# ATS-M have none either and are left out.
_igpu_share() {
  case "$(echo "$1" | cut -c5-8)" in 49* | 56* | 4f*) return 1 ;; esac
  for _D in /sys/bus/pci/devices/*; do
    [ "$(cat "${_D}/vendor" "${_D}/device" 2>/dev/null | sed "s/^0x//" | tr -d "\n")" = "$(echo "$1" | tr "A-F" "a-f")" ] || continue
    _R="$(sed -n 5p "${_D}/resource" 2>/dev/null)"
    [ -n "${_R}" ] && [ -z "$(echo "${_R}" | tr -d " x0")" ] && return 0
  done
  return 1
}

# Every display device of PCI vendor $1, as space-separated "vvvvdddd". Matches
# the whole display class (03), not just subclass 0300 "VGA compatible
# controller": modern Intel iGPUs report 0380 "Display controller" instead - a
# Raptor Lake-S UHD (8086:a782) shows up as class 0380 - and some report 0302.
_gpu_ids() {
  lspci -n 2>/dev/null | grep -E " 03[0-9a-fA-F]{2}: ${1}:[0-9a-fA-F]{4}" \
    | grep -Eo "${1}:[0-9a-fA-F]{4}" | sed 's/://' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# Whether a DG2 card (Arc A-series, Flex) is present, at any position: every DG2
# and ATS-M ID is 8086:56xx, and no other Intel GPU uses that range.
_has_dg2() {
  lspci -n 2>/dev/null | grep -Eq " 03[0-9a-fA-F]{2}: 8086:56[0-9a-fA-F]{2}"
}

# Path of module $1, the update/ copy first; nothing when neither exists.
_find_ko() {
  for _D in /usr/lib/modules/update /usr/lib/modules; do
    [ -f "${_D}/${1}.ko" ] && { echo "${_D}/${1}.ko"; return 0; }
  done
}

# Every module file under module root $1 as depmod names it (relative path),
# by name. The prune of ./update is belt and braces: the GPU check of the
# modules stage merges or deletes the directory before anything asks.
_ko_list() {
  [ -d "${1}" ] || return 0
  (cd "${1}" && find . -path ./update -prune -o -type f -name "*.ko" -print | sed 's|^\./||' | sort)
}

# DSM's own modules.order and modules.dep of its module tree $1, saved to
# /tmp before arc's modules go over it (the late stage merges with them).
_save_dsm_order() {
  rm -f /tmp/eudev.dsm.order /tmp/eudev.dsm.dep
  [ -f "${1}/modules.order" ] && cp -f "${1}/modules.order" /tmp/eudev.dsm.order
  [ -f "${1}/modules.dep" ] && cp -f "${1}/modules.dep" /tmp/eudev.dsm.dep
  return 0
}

# modules.order for DSM's module tree $1, merged rather than replaced: the
# ramdisk's order (the package's, which ranks DSM's own in-tree modules where
# the kernel does and puts arc's preference list over the conflicts), then
# what DSM's own modules.order lists beyond it, then the rest of the tree in
# the order DSM's depmod had it (modules.dep), then by name; only modules the
# tree has. DSM ships no modules.order itself, so the last two are its
# modules outside the kernel's tree (synobios, its v2 drivers, ...).
_merge_order() {
  {
    cat /usr/lib/modules/modules.order 2>/dev/null
    cat /tmp/eudev.dsm.order 2>/dev/null
    sed -n 's/^\([^:]*\.ko\):.*/\1/p' /tmp/eudev.dsm.dep 2>/dev/null
    _ko_list "${1}"
  } | awk 'NF && !seen[$0]++' | while read -r _L; do
    [ -f "${1}/${_L}" ] && echo "${_L}"
  done >"${1}/modules.order.new"
  mv -f "${1}/modules.order.new" "${1}/modules.order"
}

# "md5 path" of every file under directory $1, path relative to it.
_list_md5() {
  (cd "${1}" && find . -type f | sed 's|^\./||') | while read -r _F; do
    echo "$("${MD5SUM}" "${1}/${_F}" | cut -d' ' -f1) ${_F}"
  done
}

# Delete the named modules from the module root.
_rm_ko() {
  for _M in "$@"; do
    rm -f "/usr/lib/modules/${_M}.ko" 2>/dev/null || true
  done
}

# Delete the named modules from the module root, except those a module that
# stays still depends on (its modinfo depends, followed until nothing more
# turns up). The GPU lists below say which modules belong to which vendor; the
# modules themselves say what they need, and a list can be wrong about that:
# on the official 5.10 kernels drm itself depends on i915-compat, which carries
# the HDMI infoframe helpers those kernels do not export, and the list that
# took it away with i915 left drm, amdgpu and the NVIDIA driver on "Unknown
# symbol" on every machine without an Intel GPU. Names are compared with "-"
# and "_" alike, as the kernel does.
_rm_unneeded() {
  [ -n "$*" ] || return 0
  _RMLIST="$*"
  _KEEP=""
  for _F in /usr/lib/modules/*.ko; do
    [ -f "${_F}" ] || continue
    case " ${_RMLIST} " in
      *" $(basename "${_F}" .ko) "*) ;;
      *) _KEEP="${_KEEP} ${_F}" ;;
    esac
  done
  while [ -n "${_KEEP}" ]; do
    _DEPS=" $(modinfo -F depends ${_KEEP} 2>/dev/null | tr ',\n' '  ' | tr '-' '_') "
    _KEEP=""
    _LEFT=""
    for _M in ${_RMLIST}; do
      case "${_DEPS}" in
        *" $(echo "${_M}" | tr '-' '_') "*)
          if [ -f "/usr/lib/modules/${_M}.ko" ]; then
            echo "eudev: keeping ${_M}, a module that stays depends on it"
            _KEEP="${_KEEP} /usr/lib/modules/${_M}.ko"
          fi
          ;;
        *) _LEFT="${_LEFT} ${_M}" ;;
      esac
    done
    _RMLIST="${_LEFT}"
  done
  _rm_ko ${_RMLIST}
}

# Realtek NICs with DASH remote management (RTL8111EP/FP and relatives: a
# 10ec:8168 whose slot also carries the DASH firmware's functions 816a-816e)
# are reset before r8168 binds them, so the driver starts from the chip's
# reset state and not from what the loader's driver left across the kexec
# (an HP EliteDesk 705 G4 had its link in the loader and never in DSM). The
# loader does the same before it starts DSM; this is the backstop for a
# loader that did not. Only a function without a driver is reset, and only
# through the kernel's function reset: with other functions beside it, a
# 5.10 kernel offers no bus or slot reset for it. Plain 8168s are not
# touched; each skip is one line.
_dash_reset() {
  for _D in /sys/bus/pci/devices/*; do
    [ "$(cat "${_D}/vendor" 2>/dev/null)" = "0x10ec" ] || continue
    [ "$(cat "${_D}/device" 2>/dev/null)" = "0x8168" ] || continue
    _DASH=false
    for _F in "${_D%.*}".*; do
      [ "${_F}" = "${_D}" ] && continue
      [ "$(cat "${_F}/vendor" 2>/dev/null)" = "0x10ec" ] || continue
      case "$(cat "${_F}/device" 2>/dev/null)" in
        0x816a | 0x816b | 0x816c | 0x816d | 0x816e) _DASH=true ;;
      esac
    done
    [ "${_DASH}" = true ] || continue
    _B="$(basename "${_D}")"
    if [ -e "${_D}/driver" ]; then
      echo "eudev: Realtek DASH NIC ${_B} already has a driver, not reset"
    elif [ ! -e "${_D}/reset" ]; then
      echo "eudev: Realtek DASH NIC ${_B} offers no function reset, skipped"
    elif echo 1 >"${_D}/reset" 2>/dev/null; then
      echo "eudev: Realtek DASH NIC ${_B} reset"
    else
      echo "eudev: Realtek DASH NIC ${_B} reset failed"
    fi
  done
}

# Load it87. When it found its chip but refused to bind because the
# board's ACPI declares the chip's sensor ports as a region of its own (an
# ACPI resource conflict, common on Gigabyte boards), load it again with
# ignore_resource_conflict=1, so the sensors are shown. The firmware still
# uses those ports, so the sensors addon then leaves these fans to the
# board (it reads the setting in sysfs). Not when the command line already
# decides it (it87.ignore_resource_conflict=, acpi_enforce_resources=):
# the user's choice stands.
_load_it87() {
  /usr/sbin/modprobe it87 && return 0
  grep -q '^it87 ' /proc/modules 2>/dev/null && return 0
  grep -qE '(^| )(it87\.ignore_resource_conflict|acpi_enforce_resources)=' /proc/cmdline 2>/dev/null && return 1
  _L="$(dmesg 2>/dev/null | tail -n 50)"
  echo "${_L}" | grep -q 'it87: Found ' || return 1
  echo "${_L}" | grep -q 'conflicts with OpRegion' || return 1
  /usr/sbin/modprobe it87 ignore_resource_conflict=1 || return 1
  echo "eudev: it87: the sensor ports are an ACPI region of the board, loaded with ignore_resource_conflict=1; fan control stays with the board"
}

# Thunderbolt / USB4 devices: approve every one as it appears. The kernel only
# connects a device's PCIe tunnel (an NVMe or SATA enclosure, a TB3 dock's own
# USB controller) once userspace writes 1 to its "authorized"; a PC does that
# with boltd, DSM has nothing that would. Without it only what the BIOS already
# connected before boot shows up - a disk plugged in later, or every disk on a
# board whose BIOS leaves that to the OS, never does. The PCI rescan picks up
# the new tunnel on kernels without PCIe hotplug (r1000nk/v1000nk). Written
# here so the modules stage's udevd uses it, and copied to DSM with the other
# rules in the late stage.
_tb_rule() {
  mkdir -p /usr/lib/udev/rules.d
  cat >/usr/lib/udev/rules.d/99-arc-thunderbolt.rules <<'EOF'
# Arc: approve Thunderbolt/USB4 devices (DSM has no boltd), then rescan PCI for
# kernels without PCIe hotplug.
ACTION=="add", SUBSYSTEM=="thunderbolt", ENV{DEVTYPE}=="thunderbolt_device", ATTR{authorized}=="0", ATTR{authorized}="1", RUN+="/bin/sh -c 'sleep 2; echo 1 > /sys/bus/pci/rescan'"
EOF
}

if [ "${1}" = "early" ]; then
  echo "Installing addon eudev - ${1}"

  EUDEVPKG="$(ls /addons/eudev-*-*.tgz 2>/dev/null | head -n1)"
  if [ -z "${EUDEVPKG}" ]; then
    echo "ERROR: no eudev-*.tgz found in /addons/"
    exit 1
  fi
  tar -zxf "${EUDEVPKG}" -C /
  _link_kmod ""
  _tb_rule
  exit 0

elif [ "${1}" = "modules" ]; then
  echo "Installing addon eudev - ${1}"

  GPU="$(_gpu_ids 8086)"
  AMDGPU="$(_gpu_ids 1002)"
  # Two module-set layouts are in the field and both have to work here:
  #
  #   split - i915 and its DRM stack live in /usr/lib/modules/update, shadowing
  #           the kernel's own 5.10 drm/ttm/drm_kms_helper by the same names.
  #           depmod treats update/ as higher priority on its own, so leaving
  #           the directory in place silently installs the backport whether or
  #           not it fits this GPU. The directory therefore has to be either
  #           moved down into the module root or deleted outright.
  #   flat  - a single set with i915.ko at the module root and no update/ at
  #           all, because the colliding 5.10 DRM modules are not built. Here
  #           nothing shadows anything and the only question is whether i915
  #           is wanted; if not, the stack is removed by name.
  #
  # The core is shared: i915 and amdgpu are both built against it, so it is only
  # dead weight when neither vendor's GPU is present. Each vendor driver goes
  # when its own GPU is absent.
  # The custom kernels' packs carry the GPU stack of Linux 6.18: i915, xe and
  # amdgpu on one core, which adds drmbp_compat, gpu_buddy, drm_exec and
  # drm_panel_backlight_quirks to it (names a 6.5 pack does not have are
  # skipped by _rm_ko). i915-compat, the 6.5 backport's compat layer, is
  # listed with i915 but is no i915 module only: on the official 5.10
  # kernels drm, drm_display_helper and amdgpu need it too (it exports the
  # HDMI infoframe helpers those kernels lack), and _rm_unneeded keeps it
  # wherever a module that stays depends on it.
  DRM_CORE="drm drm_kms_helper drm_display_helper drm_buddy drm_mipi_dsi ttm dmabuf \
            drm_ttm_helper drm_suballoc_helper drm_panel_orientation_quirks gpu-sched \
            drmbp_compat gpu_buddy drm_exec drm_panel_backlight_quirks"
  I915_ONLY="i915 i915-compat intel-gtt"
  AMD_ONLY="amdgpu amdxcp"
  XE_ONLY="xe drm_gpuvm drm_gpusvm_helper"
  I915KO="$(_find_ko i915)"
  AMDKO="$(_find_ko amdgpu)"
  XEKO="$(_find_ko xe)"

  I915_WANTED=false
  if [ -n "${I915KO}" ] && [ -n "${GPU}" ]; then
    # Every Intel GPU counts, not just the first one on the bus: an iGPU this
    # i915 does not know must not take it away from an Arc card it does.
    I915_ALIASES="$(modinfo -F alias "${I915KO}" 2>/dev/null)"
    for _G in ${GPU}; do
      PCI="pci:v0000$(echo "${_G}" | cut -c1-4)d0000$(echo "${_G}" | cut -c5-8)"
      if echo "${I915_ALIASES}" | grep -iq "${PCI}"; then
        I915_WANTED=true
        echo "eudev: i915 supports ${_G}"
      else
        echo "eudev: i915 does not support ${_G}"
      fi
    done
    [ "${I915_WANTED}" = true ] && echo "eudev: keeping i915" || echo "eudev: removing i915"
  elif [ -n "${I915KO}" ]; then
    echo "eudev: no Intel GPU present, removing i915"
  fi

  # xe (6.18 packs): Lunar Lake, Panther and Wildcat Lake, Arc B. It takes the
  # Intel GPUs i915 does not claim (the packs' softdep loads i915 first), by
  # its own aliases as for i915; the IDs both name stay i915's.
  XE_WANTED=false
  if [ -n "${XEKO}" ] && [ -n "${GPU}" ]; then
    XE_ALIASES="$(modinfo -F alias "${XEKO}" 2>/dev/null)"
    I915_ALIASES="$( [ -n "${I915KO}" ] && modinfo -F alias "${I915KO}" 2>/dev/null)"
    for _G in ${GPU}; do
      PCI="pci:v0000$(echo "${_G}" | cut -c1-4)d0000$(echo "${_G}" | cut -c5-8)"
      if [ -n "${I915_ALIASES}" ] && echo "${I915_ALIASES}" | grep -iq "${PCI}"; then
        # A share of an iGPU (SR-IOV) goes to i915 first, but only where the
        # host runs an i915 with SR-IOV or its xe serves i915 guests. i915
        # hands it over otherwise (mainline xe as in Ignis): xe must be there.
        _igpu_share "${_G}" || continue
      fi
      if echo "${XE_ALIASES}" | grep -iq "${PCI}"; then
        XE_WANTED=true
        echo "eudev: xe supports ${_G}"
      fi
    done
    [ "${XE_WANTED}" = true ] && echo "eudev: keeping xe" || echo "eudev: removing xe"
  elif [ -n "${XEKO}" ]; then
    echo "eudev: no Intel GPU present, removing xe"
  fi

  # DG2 loads its HuC through the GSC on the card, which i915 reaches via
  # mei-gsc and mei_pxp, and the HuC does the encoder's bitrate control. xe's
  # GPUs need it too: Lunar, Panther and Wildcat Lake load the GSC firmware
  # and through it the HuC with mei_gsc_proxy on the CPU's ME (mei-me), a
  # Battlemage card through mei-gsc. Anywhere else mei-me would only bind the
  # CPU's own ME, which DSM has never driven, so the MEI set goes.
  MEI_ONLY="mei mei-me mei-gsc mei_pxp mei_gsc_proxy mei_lb"
  MEI_WANTED=false
  if [ "${I915_WANTED}" = true ] && _has_dg2; then
    MEI_WANTED=true
    echo "eudev: DG2 present, keeping mei for the HuC"
  elif [ "${XE_WANTED}" = true ]; then
    MEI_WANTED=true
    echo "eudev: xe GPU present, keeping mei for the GSC and HuC"
  fi

  # Matched by vendor rather than by alias: amdgpu binds every 1002 display device
  # through a PCI_ANY_ID catch-all, so an alias lookup would reject supported
  # hardware the ID table never names individually.
  AMD_WANTED=false
  if [ -n "${AMDKO}" ] && [ -n "${AMDGPU}" ]; then
    AMD_WANTED=true
    echo "eudev: AMD GPU ${AMDGPU} present, keeping amdgpu"
  elif [ -n "${AMDKO}" ]; then
    echo "eudev: no AMD GPU present, removing amdgpu"
  fi

  # What goes is collected first and deleted in one go by _rm_unneeded, which
  # keeps anything a module that stays depends on.
  GPU_RM=""
  if [ -n "${I915KO}" ] || [ -n "${AMDKO}" ] || [ -n "${XEKO}" ]; then
    if [ "${I915_WANTED}" = true ] || [ "${AMD_WANTED}" = true ] || [ "${XE_WANTED}" = true ]; then
      # On a split set the backport has to come down to the module root, where
      # it replaces the 5.10 modules of the same name - the whole point of the
      # shadowing. On a flat set there is nothing to move and the mv is a no-op.
      [ -d /usr/lib/modules/update ] && mv -f /usr/lib/modules/update/* /usr/lib/modules/ 2>/dev/null
      [ "${I915_WANTED}" = true ] || GPU_RM="${GPU_RM} ${I915_ONLY}"
      [ "${AMD_WANTED}" = true ] || GPU_RM="${GPU_RM} ${AMD_ONLY}"
      [ "${XE_WANTED}" = true ] || GPU_RM="${GPU_RM} ${XE_ONLY}"
    elif [ -n "$(_gpu_ids 10de)" ]; then
      # An NVIDIA card: its driver (a package, not the pack) needs the DRM
      # core - nvidia.ko links drm_gem_object_free & co. Without it in DSM's
      # tree, DSM's udev loads nvidia.ko at boot by its PCI alias and gets
      # "Unknown symbol drm_gem_object_free", before the package's own start.
      echo "eudev: NVIDIA GPU present, keeping the DRM core for its driver"
      GPU_RM="${I915_ONLY} ${AMD_ONLY} ${XE_ONLY}"
    else
      GPU_RM="${I915_ONLY} ${AMD_ONLY} ${XE_ONLY} ${DRM_CORE}"
    fi
  fi
  # After the merge above: a split set's update/ copies are in the module root
  # by now, or go with update/ below.
  [ "${MEI_WANTED}" = true ] || GPU_RM="${GPU_RM} ${MEI_ONLY}"
  _rm_unneeded ${GPU_RM}
  # Nothing below may see update/ any more: it is either merged, or its content
  # is unwanted. Anything else left in there would still outrank the base set at
  # depmod time without ever appearing in modules.order.
  rm -rf /usr/lib/modules/update 2>/dev/null || true

  [ -e /proc/sys/kernel/hotplug ] && printf '\000\000\000\000' >/proc/sys/kernel/hotplug

  rm -f /usr/lib/modules/pgdrv.ko 2>/dev/null || true

  [ -e /usr/lib/modules/modules.builtin ] || : > /usr/lib/modules/modules.builtin

  # depmod ranks the modules that claim the same alias by modules.order, and
  # modprobe <modalias> loads them in that rank: the first that binds the
  # device has it. arc-modules ships the order (the kernel's for DSM's own
  # modules, then its own, its preference list for the conflicts) and arc
  # puts it here; its lines also name modules this ramdisk does not carry,
  # which depmod skips, and the late stage needs them for DSM's tree. What
  # it does not list (a module added by hand, a custom kernel's) goes after
  # it by name. Without one the order is the alphabet, as it always was.
  if [ -s /usr/lib/modules/modules.order ]; then
    echo "eudev: modules.order from the modules package"
    _ko_list /usr/lib/modules | awk 'NR==FNR {seen[$0]=1; next} !seen[$0]' \
      /usr/lib/modules/modules.order - >>/usr/lib/modules/modules.order
  else
    _ko_list /usr/lib/modules >/usr/lib/modules/modules.order
  fi

  /usr/sbin/depmod -a || echo "boot depmod skipped"
  # Before udevd: nothing has bound the NICs yet.
  _dash_reset
  /usr/sbin/udevd -d || {
    echo "FAIL"
    exit 1
  }
  echo "Triggering events to udev"
  udevadm trigger --type=subsystems --action=add
  udevadm trigger --type=devices --action=add
  udevadm trigger --type=devices --action=change
  udevadm settle --timeout=60 || echo "udevadm settle after 60s failed"
  /usr/bin/killall udevd 2>/dev/null || true

  # With udevd gone, a device that turns up later still gets its driver: the
  # kernel runs its uevent helper for every event, and this one does what
  # 80-drivers.rules does (kmod load $MODALIAS, blacklist honoured). A USB NIC
  # behind a slow hub needs it: a Legion Go's dock enumerates its 8153 at 7 s,
  # after the sweep below. It holds until the late stage, which clears it
  # before DSM takes over; a junior keeps it, so a device plugged in there is
  # served as well.
  if [ -e /proc/sys/kernel/hotplug ]; then
    cat >/usr/sbin/arc-hotplug <<'EOF'
#!/bin/sh
[ "${ACTION}" = "add" ] && [ -n "${MODALIAS}" ] && /usr/sbin/modprobe -b -q "${MODALIAS}" </dev/null >/dev/null 2>&1
exit 0
EOF
    chmod 755 /usr/sbin/arc-hotplug
    echo /usr/sbin/arc-hotplug >/proc/sys/kernel/hotplug
  fi

  /usr/sbin/modprobe pcspeaker || true
  /usr/sbin/modprobe pcspkr || true

  /usr/sbin/modprobe sg || true

  for I in coretemp k10temp hwmon-vid; do
    /usr/sbin/modprobe "${I}" || true
  done

  MEV="$(sed -n 's/.*\bmev=\([^ ]*\).*/\1/p' /proc/cmdline 2>/dev/null)"
  # No drivetemp: reading its temp1_input sends a SMART command to the
  # disk, so anything polling hwmon keeps SATA disks from spinning down.
  # DSM reads disk temperatures itself.
  if [ "${MEV}" = "physical" ] || [ -z "${MEV}" ]; then
    for I in wmi it87 it5571 nct6683 nct6775 nct7802 f71805f f71882fg f75375s dme1737 \
             w83627ehf w83627hf w83781d w83791d w83792d w83793 w83795 asc7621 \
             adt7462 adt7470 adt7475 adm1021 adm1025 adm1026 adm1031 adm9240 \
             lm63 lm75 lm77 lm78 lm80 lm85 lm90 lm95245 max6639 \
             asus_atk0110; do
      if [ "${I}" = "it87" ]; then
        _load_it87 || true
        continue
      fi
      /usr/sbin/modprobe "${I}" || true
    done
  else
    /usr/sbin/modprobe 9p || true
    /usr/sbin/modprobe virtiofs || true
  fi

  for P in tcp sch; do
    for F in $(LC_ALL=C printf '%s\n' /usr/lib/modules/${P}_*.ko | sort -V); do
      [ ! -e "${F}" ] && continue
      /usr/sbin/modprobe "$(basename "${F}" .ko 2>/dev/null)" || true
    done
  done

  for D in /sys/bus/*/devices/*/modalias /sys/devices/*/modalias; do
    [ -r "${D}" ] && cat "${D}"
  done 2>/dev/null | sort -u | while read -r A; do
    [ -n "${A}" ] || continue
    /usr/sbin/modprobe "${A}" 2>/dev/null && echo "eudev: loaded driver for ${A}" || true
  done

  # Remove kvm module
  /usr/sbin/lsmod 2>/dev/null | grep -q ^kvm_intel && /usr/sbin/modprobe -r kvm_intel || true # kvm-intel.ko
  /usr/sbin/lsmod 2>/dev/null | grep -q ^kvm_amd && /usr/sbin/modprobe -r kvm_amd || true     # kvm-amd.ko

elif [ "${1}" = "late" ]; then
  echo "Installing addon eudev - ${1}"
  # The modules stage's uevent helper lives in this ramdisk only.
  [ -e /proc/sys/kernel/hotplug ] && printf '\000\000\000\000' >/proc/sys/kernel/hotplug
  _link_kmod /tmpRoot
  [ ! -f "/tmpRoot/usr/bin/eject" ] && cp -vpf /usr/bin/eject /tmpRoot/usr/bin/eject

  # Every module of the pack goes to DSM, on DSM's kernel and on a custom one
  # alike, on every boot - over a clean copy of DSM's own tree: the backup of
  # it is restored first, so what an earlier loader put there never stays, and
  # a loader without a module takes it away again. No list picks the modules
  # any more: the pack is what arc built for this kernel (the GPU check of the
  # modules stage has already taken out what this machine cannot use).
  #
  #   modules.<platform>-<productver>.tgz  DSM's own tree, taken once
  #   /usr/arc/modules.stamp                the DSM build it was taken from
  #   /usr/arc/modules.added                md5 and path of every file copied
  #   /usr/arc/modules.kept                 md5 and path of a package's modules
  #
  # A DSM update replaces DSM's own modules, so a backup from the build before
  # would put the old ones back: a new build takes a new backup instead. The
  # tree it is taken from still holds ours from the last boot; every file that
  # is still byte for byte what we copied comes out first (DSM's own from the
  # old backup, ours deleted), so the new backup is DSM's alone again.
  echo "copy modules"
  export LD_LIBRARY_PATH=/tmpRoot/usr/bin:/tmpRoot/usr/lib
  isChange=false
  # Copy firmware files
  /tmpRoot/usr/bin/cp -rnf /usr/lib/firmware/* /tmpRoot/usr/lib/firmware/
  MODBAK="/tmpRoot/usr/lib/modules.${PLATFORM}-${PRODUCTVER}.tgz"
  MODDIR="/tmpRoot/usr/lib/modules"
  MODSTAMP="/tmpRoot/usr/arc/modules.stamp"
  MODADDED="/tmpRoot/usr/arc/modules.added"
  MODKEPT="/tmpRoot/usr/arc/modules.kept"
  mkdir -p /tmpRoot/usr/arc
  MD5SUM="$(command -v md5sum 2>/dev/null || echo /tmpRoot/usr/bin/md5sum)"
  DSMBUILD="$(
    buildnumber="" smallfixnumber=""
    . /tmpRoot/etc.defaults/VERSION 2>/dev/null
    echo "${buildnumber}-${smallfixnumber:-0}"
  )"

  # Remove stale backups from other platform/productver combos (old dirs and old tgz alike)
  for STALE in /tmpRoot/usr/lib/modules.*; do
    [ -e "${STALE}" ] || continue
    [ "${STALE}" = "${MODBAK}" ] && continue
    /tmpRoot/usr/bin/rm -rf "${STALE}" 2>/dev/null || true
  done

  BAKOK=false
  [ -f "${MODBAK}" ] && tar -tzf "${MODBAK}" >/dev/null 2>&1 && BAKOK=true
  # No stamp is a backup from before the stamp: it was taken the same way and
  # is trusted once, then stamped.
  STAMP="$(cat "${MODSTAMP}" 2>/dev/null)"

  if [ "${BAKOK}" = true ] && { [ -z "${STAMP}" ] || [ "${STAMP}" = "${DSMBUILD}" ]; }; then
    echo "eudev: DSM's modules from the backup (${DSMBUILD})"
    # Modules a package put into DSM's tree (a GPU driver package installs
    # its nvidia*.ko there, and replaces them on an update) stay: a .ko that
    # is neither ours from the last boot (modules.added) nor DSM's own as in
    # the backup is saved and put back after the restore. Found again on every
    # boot and never written into the backup, so a package that removes its
    # module on uninstall removes it for good. Only with a modules.added to
    # tell ours apart - without one, every copy of ours would look foreign.
    KEEP=/tmp/eudev.keep
    rm -rf "${KEEP}" /tmp/eudev.bak
    if [ -s "${MODADDED}" ]; then
      mkdir -p "${KEEP}" /tmp/eudev.bak
      tar -zxf "${MODBAK}" -C /tmp/eudev.bak 2>/dev/null || true
      (cd "${MODDIR}" 2>/dev/null && find . -type f -name '*.ko' | sed 's|^\./||') | while read -r F; do
        # An empty .ko is no package's module: it is one of these files cut
        # off by a power loss or reset while they were written (the restore
        # and the copy below write a few hundred of them on every boot, with
        # no sync). Kept, it was put back over the backup's good copy on
        # every later boot, for good: dm-mod.ko empty, no device-mapper, the
        # volume not mounted, every package on it broken (seen in a DSM VM
        # reset while it started). Left to the restore, it is DSM's again.
        [ -s "${MODDIR}/${F}" ] || continue
        SUM="$("${MD5SUM}" "${MODDIR}/${F}" 2>/dev/null | cut -d' ' -f1)"
        [ -n "${SUM}" ] || continue
        grep -qxF "${SUM} ${F}" "${MODADDED}" && continue
        [ -f "/tmp/eudev.bak/${F}" ] && [ "$("${MD5SUM}" "/tmp/eudev.bak/${F}" 2>/dev/null | cut -d' ' -f1)" = "${SUM}" ] && continue
        echo "eudev: keeping ${F}, added to DSM's modules since the backup"
        mkdir -p "${KEEP}/$(dirname "${F}")"
        cp -p "${MODDIR}/${F}" "${KEEP}/${F}"
      done
      rm -rf /tmp/eudev.bak
    fi
    /tmpRoot/usr/bin/rm -rf "${MODDIR}" 2>/dev/null || true
    mkdir -p "${MODDIR}"
    tar -zxf "${MODBAK}" -C "${MODDIR}" 2>/dev/null || true
    : >"${MODKEPT}"
    if [ -d "${KEEP}" ] && [ -n "$(ls -A "${KEEP}" 2>/dev/null)" ]; then
      /tmpRoot/usr/bin/cp -rpf "${KEEP}/." "${MODDIR}/" 2>/dev/null || true
      _list_md5 "${KEEP}" >"${MODKEPT}"
    fi
    rm -rf "${KEEP}"
    echo "${DSMBUILD}" >"${MODSTAMP}"
  else
    if [ "${BAKOK}" = true ]; then
      echo "eudev: DSM was updated (${STAMP} -> ${DSMBUILD}), a new backup of its modules"
    elif [ -f "${MODBAK}" ]; then
      echo "eudev: the backup of DSM's modules is unreadable, a new one"
    else
      echo "eudev: a backup of DSM's modules (${DSMBUILD})"
    fi
    # Ours from the last boot out of the tree, as far as DSM left them alone.
    if [ -s "${MODADDED}" ]; then
      [ "${BAKOK}" = true ] && tar -tzf "${MODBAK}" 2>/dev/null | sed 's|^\./||' >/tmp/eudev.bak.list
      while read -r SUM F; do
        [ -n "${F}" ] && [ -f "${MODDIR}/${F}" ] || continue
        [ "$("${MD5SUM}" "${MODDIR}/${F}" 2>/dev/null | cut -d' ' -f1)" = "${SUM}" ] || continue
        if [ "${BAKOK}" = true ] && grep -qxF "${F}" /tmp/eudev.bak.list 2>/dev/null; then
          tar -zxf "${MODBAK}" -C "${MODDIR}" "./${F}" 2>/dev/null || tar -zxf "${MODBAK}" -C "${MODDIR}" "${F}" 2>/dev/null || true
        else
          /tmpRoot/usr/bin/rm -f "${MODDIR}/${F}" 2>/dev/null || true
        fi
      done <"${MODADDED}"
      rm -f /tmp/eudev.bak.list
    fi
    # A package's modules from the last boot (modules.kept) stay out of the
    # new backup too, as far as DSM left them alone: moved aside while it is
    # taken, then put back.
    KEEP=/tmp/eudev.keep
    rm -rf "${KEEP}"; mkdir -p "${KEEP}"
    if [ -s "${MODKEPT}" ]; then
      while read -r SUM F; do
        [ -n "${F}" ] && [ -f "${MODDIR}/${F}" ] || continue
        [ "$("${MD5SUM}" "${MODDIR}/${F}" 2>/dev/null | cut -d' ' -f1)" = "${SUM}" ] || continue
        mkdir -p "${KEEP}/$(dirname "${F}")"
        mv -f "${MODDIR}/${F}" "${KEEP}/${F}"
      done <"${MODKEPT}"
    fi
    /tmpRoot/usr/bin/rm -f "${MODBAK}" "${MODSTAMP}" 2>/dev/null || true
    BAKTAKEN=false
    tar -zcf "${MODBAK}" -C "${MODDIR}" . 2>/dev/null && tar -tzf "${MODBAK}" >/dev/null 2>&1 && BAKTAKEN=true
    : >"${MODKEPT}"
    if [ -n "$(ls -A "${KEEP}" 2>/dev/null)" ]; then
      /tmpRoot/usr/bin/cp -rpf "${KEEP}/." "${MODDIR}/" 2>/dev/null || true
      _list_md5 "${KEEP}" >"${MODKEPT}"
    fi
    rm -rf "${KEEP}"
    if [ "${BAKTAKEN}" = true ]; then
      echo "${DSMBUILD}" >"${MODSTAMP}"
      BAKOK=true
    else
      # Without a good backup the copy below would be a one-way trip: the next
      # boot could not take it back. DSM keeps its own modules this time.
      echo "eudev: WARNING - module backup failed, DSM keeps its own modules"
      /tmpRoot/usr/bin/rm -f "${MODBAK}" 2>/dev/null || true
      BAKOK=false
    fi
  fi

  if [ "${BAKOK}" = true ]; then
    # DSM's own tree as it is now, before ours goes over it
    _save_dsm_order "${MODDIR}"
    /tmpRoot/usr/bin/cp -rpf /usr/lib/modules/* "${MODDIR}" 2>/dev/null || true
    # Not redpill: it is loaded from the ramdisk and hides itself, and DSM
    # never loads it again. In DSM's tree its shim exports (intel_auxiliary_*
    # on 5.10) would make depmod name it, not intel_auxiliary, as what i40e,
    # ice and iavf need - and modprobe there cannot use a hidden module, so
    # those NICs would not load at all.
    /tmpRoot/usr/bin/rm -f "${MODDIR}/redpill.ko" 2>/dev/null || true
    (cd /usr/lib/modules && find . -type f ! -name redpill.ko | sed 's|^\./||') | while read -r F; do
      [ -f "${MODDIR}/${F}" ] && echo "$("${MD5SUM}" "${MODDIR}/${F}" | cut -d' ' -f1) ${F}"
    done >"${MODADDED}"
    echo "eudev: $(grep -c '\.ko$' "${MODADDED}") modules of the pack copied to DSM"
    isChange=true
  fi

  if [ -f "${MODDIR}/pgdrv.ko" ]; then
    echo "eudev: Removing pgdrv.ko (Realtek PG tool) - conflicts with the r81xx NIC drivers"
    /tmpRoot/usr/bin/rm -f "${MODDIR}/pgdrv.ko" 2>/dev/null || true
    isChange=true
  fi

  echo "isChange: ${isChange}"
  if [ "${isChange}" = true ]; then
    [ -f /usr/lib/modules/modules.builtin ] && cp -f /usr/lib/modules/modules.builtin /tmpRoot/usr/lib/modules/modules.builtin
    _merge_order "${MODDIR}"
    echo "eudev: modules.order of DSM merged, $(wc -l <"${MODDIR}/modules.order") modules"
    /usr/sbin/depmod -a -b /tmpRoot || echo "dsm depmod skipped"
  fi
  rm -f /tmp/eudev.dsm.order /tmp/eudev.dsm.dep

  # The package's softdeps (a fallback driver loads after the specific ones),
  # for DSM's udev and modprobe too; gone again with a package that has none.
  # /usr/lib/modprobe.d: DSM's libkmod reads /lib/modprobe.d (/lib is usr/lib),
  # /run and /usr/etc, not /etc/modprobe.d.
  rm -f /tmpRoot/etc/modprobe.d/arc-modules.conf 2>/dev/null || true
  if [ -f /usr/lib/modprobe.d/arc-modules.conf ]; then
    mkdir -p /tmpRoot/usr/lib/modprobe.d
    cp -f /usr/lib/modprobe.d/arc-modules.conf /tmpRoot/usr/lib/modprobe.d/arc-modules.conf
  else
    rm -f /tmpRoot/usr/lib/modprobe.d/arc-modules.conf 2>/dev/null || true
  fi

  # Restore kvm module
  /usr/sbin/modprobe kvm_intel || true
  /usr/sbin/modprobe kvm_amd || true

  echo "Copy rules"
  /tmpRoot/usr/bin/cp -vrf /usr/lib/udev/* /tmpRoot/usr/lib/udev/

  mkdir -p "/tmpRoot/usr/lib/systemd/system"
  DEST="/tmpRoot/usr/lib/systemd/system/udevrules.service"
  {
    echo "[Unit]"
    echo "Description=addon udev daemon"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "RemainAfterExit=yes"
    echo "ExecStart=/usr/bin/udevadm hwdb --update"
    echo "ExecStart=/usr/bin/udevadm control --reload-rules"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } >"${DEST}"

  mkdir -vp /tmpRoot/usr/lib/systemd/system/multi-user.target.wants
  ln -vsf /usr/lib/systemd/system/udevrules.service /tmpRoot/usr/lib/systemd/system/multi-user.target.wants/udevrules.service
fi