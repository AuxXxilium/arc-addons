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

# Delete the named modules from the module root.
_rm_ko() {
  for _M in "$@"; do
    rm -f "/usr/lib/modules/${_M}.ko" 2>/dev/null || true
  done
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
  DRM_CORE="drm drm_kms_helper drm_display_helper drm_buddy drm_mipi_dsi ttm dmabuf \
            drm_ttm_helper drm_suballoc_helper drm_panel_orientation_quirks gpu-sched"
  I915_ONLY="i915 i915-compat intel-gtt"
  AMD_ONLY="amdgpu amdxcp"
  I915KO="$(_find_ko i915)"
  AMDKO="$(_find_ko amdgpu)"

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

  # DG2 loads its HuC through the GSC on the card, which i915 reaches via
  # mei-gsc and mei_pxp, and the HuC does the encoder's bitrate control.
  # Anywhere else mei-me would only bind the CPU's own ME, which DSM has
  # never driven, so the MEI set stays only for a DG2.
  MEI_ONLY="mei mei-me mei-gsc mei_pxp"
  MEI_WANTED=false
  if [ "${I915_WANTED}" = true ] && _has_dg2; then
    MEI_WANTED=true
    echo "eudev: DG2 present, keeping mei for the HuC"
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

  if [ -n "${I915KO}" ] || [ -n "${AMDKO}" ]; then
    if [ "${I915_WANTED}" = true ] || [ "${AMD_WANTED}" = true ]; then
      # On a split set the backport has to come down to the module root, where
      # it replaces the 5.10 modules of the same name - the whole point of the
      # shadowing. On a flat set there is nothing to move and the mv is a no-op.
      [ -d /usr/lib/modules/update ] && mv -f /usr/lib/modules/update/* /usr/lib/modules/ 2>/dev/null
      [ "${I915_WANTED}" = true ] || _rm_ko ${I915_ONLY}
      [ "${AMD_WANTED}" = true ] || _rm_ko ${AMD_ONLY}
    else
      _rm_ko ${I915_ONLY} ${AMD_ONLY} ${DRM_CORE}
    fi
  fi
  # After the merge above: a split set's update/ copies are in the module root
  # by now, or go with update/ below.
  [ "${MEI_WANTED}" = true ] || _rm_ko ${MEI_ONLY}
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
  _link_kmod /tmpRoot
  [ ! -f "/tmpRoot/usr/bin/eject" ] && cp -vpf /usr/bin/eject /tmpRoot/usr/bin/eject

  echo "copy modules"
  export LD_LIBRARY_PATH=/tmpRoot/usr/bin:/tmpRoot/usr/lib
  isChange=false
  SKIPOVERLAY=false
  # Copy firmware files
  /tmpRoot/usr/bin/cp -rnf /usr/lib/firmware/* /tmpRoot/usr/lib/firmware/
  MODBAK="/tmpRoot/usr/lib/modules.${PLATFORM}-${PRODUCTVER}.tgz"
  MODDIR="/tmpRoot/usr/lib/modules"

  # Remove stale backups from other platform/productver combos (old dirs and old tgz alike)
  for STALE in /tmpRoot/usr/lib/modules.*; do
    [ -e "${STALE}" ] || continue
    [ "${STALE}" = "${MODBAK}" ] && continue
    /tmpRoot/usr/bin/rm -rf "${STALE}" 2>/dev/null || true
  done

  if grep -q 'AuxXxilium@Xpenology' /proc/version 2>/dev/null; then
    if [ -f "${MODBAK}" ] && tar -tzf "${MODBAK}" >/dev/null 2>&1; then
      echo "Custom Kernel - restore stock modules from backup."
      /tmpRoot/usr/bin/rm -rf "${MODDIR}" 2>/dev/null || true
      mkdir -p "${MODDIR}"
      tar -zxf "${MODBAK}" -C "${MODDIR}" 2>/dev/null || true
    else
      # A backup that exists but does not list is truncated or corrupt - drop it and take a
      # fresh one. Restoring from it would wipe MODDIR and leave nothing bootable behind.
      [ -f "${MODBAK}" ] && echo "Custom Kernel - backup is unreadable, discarding it."
      /tmpRoot/usr/bin/rm -f "${MODBAK}" 2>/dev/null || true
      echo "Custom Kernel - backup stock modules."
      if ! tar -zcf "${MODBAK}" -C "${MODDIR}" . 2>/dev/null || ! tar -tzf "${MODBAK}" >/dev/null 2>&1; then
        # Without a good backup the overlay below is a one-way trip: the official-kernel boot
        # would have nothing to restore and would keep running custom modules. Skip it.
        echo "eudev: WARNING - module backup failed, skipping custom module overlay."
        /tmpRoot/usr/bin/rm -f "${MODBAK}" 2>/dev/null || true
        isChange=false
        SKIPOVERLAY=true
      fi
    fi
    # DSM's own tree as it is now (restored or still stock), before ours goes over it
    _save_dsm_order "${MODDIR}"
    if [ "${SKIPOVERLAY}" != true ]; then
      /tmpRoot/usr/bin/cp -rpf /usr/lib/modules/* "${MODDIR}" 2>/dev/null || true
      isChange=true
    fi
  else
    if [ -f "${MODBAK}" ] && tar -tzf "${MODBAK}" >/dev/null 2>&1; then
      echo "Official Kernel - restore modules from backup."
      /tmpRoot/usr/bin/rm -rf "${MODDIR}" 2>/dev/null || true
      mkdir -p "${MODDIR}"
      tar -zxf "${MODBAK}" -C "${MODDIR}" 2>/dev/null || true
      /tmpRoot/usr/bin/rm -f "${MODBAK}" 2>/dev/null || true
    elif [ -f "${MODBAK}" ]; then
      # Corrupt backup: leave MODDIR alone. It still holds the custom modules from the last
      # boot, which is wrong but bootable - wiping it for a failed extract would not be.
      echo "eudev: WARNING - module backup is unreadable, keeping modules as-is."
      /tmpRoot/usr/bin/rm -f "${MODBAK}" 2>/dev/null || true
    fi
    _save_dsm_order "${MODDIR}"
    for L in $(grep -v '^\s*$\|^\s*#' /addons/modulelist 2>/dev/null | awk 'NF==2 {print $1"###"$2}'); do
      O="${L%%###*}"
      M="${L##*###}"
      [ -z "${M}" ] || [ ! -f "/usr/lib/modules/${M}" ] && continue
      case "${O}" in
        [Ff]*) /tmpRoot/usr/bin/cp -vrf "/usr/lib/modules/${M}" "${MODDIR}/" 2>/dev/null || true ;;
        *)     /tmpRoot/usr/bin/cp -vrn "/usr/lib/modules/${M}" "${MODDIR}/" 2>/dev/null || true ;;
      esac
      isChange=true
    done
  fi

  if [ -f "${MODDIR}/pgdrv.ko" ]; then
    echo "eudev: Removing pgdrv.ko (Realtek PG tool) - conflicts with the r81xx NIC drivers"
    /tmpRoot/usr/bin/rm -f "${MODDIR}/pgdrv.ko" 2>/dev/null || true
    isChange=true
  fi

  if [ -f /usr/lib/modules/sg.ko ] && [ ! -f "${MODDIR}/sg.ko" ]; then
    echo "eudev: Adding sg.ko (SCSI generic - needed by IronWolf Health Management)"
    /tmpRoot/usr/bin/cp -vpf /usr/lib/modules/sg.ko "${MODDIR}/" 2>/dev/null || true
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