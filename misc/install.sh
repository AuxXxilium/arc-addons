#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

if [ "${1}" = "early" ]; then
  echo "Installing addon misc - ${1}"

  # [CREATE][failed] Raidtool initsys
  SO_FILE="/usr/syno/bin/scemd"
  [ ! -f "${SO_FILE}.bak" ] && cp -pf "${SO_FILE}" "${SO_FILE}.bak"
  cp -pf "${SO_FILE}" "${SO_FILE}.tmp"
  xxd -c "$(xxd -p "${SO_FILE}.tmp" 2>/dev/null | wc -c)" -p "${SO_FILE}.tmp" 2>/dev/null \
    | sed "s/2d6520302e39/2d6520312e32/" \
    | xxd -r -p >"${SO_FILE}.new" 2>/dev/null
  ORIG_SIZE="$(wc -c <"${SO_FILE}.tmp" 2>/dev/null)"
  NEW_SIZE="$(wc -c <"${SO_FILE}.new" 2>/dev/null)"
  if [ -n "${NEW_SIZE}" ] && [ "${NEW_SIZE}" = "${ORIG_SIZE}" ]; then
    # Write in place (not mv) so the existing inode/mode (incl. exec bit) is kept -
    # mv would replace it with .new's fresh, umask-based mode and drop +x.
    cat "${SO_FILE}.new" >"${SO_FILE}"
  else
    echo "WARNING: scemd patch produced unexpected output (size ${NEW_SIZE:-0} vs ${ORIG_SIZE:-0}), leaving file untouched"
  fi
  rm -f "${SO_FILE}.new"
  rm -f "${SO_FILE}.tmp"

elif [ "${1}" = "patches" ]; then
  # getty
  for I in $(cat /proc/cmdline 2>/dev/null | grep -Eo 'getty=[^ ]+' | sed 's/getty=//'); do
    TTYN="$(echo "${I}" | cut -d',' -f1)"
    BAUD="$(echo "${I}" | cut -d',' -f2 | cut -d'n' -f1)"
    echo "ttyS0 ttyS1 ttyS2" | grep -wq "${TTYN}" && continue
    if [ -n "${TTYN}" ] && [ -e "/dev/${TTYN}" ]; then
      echo "Starting getty on ${TTYN}"
      if [ -n "${BAUD}" ]; then
        /usr/sbin/getty -L "${TTYN}" "${BAUD}" linux &
      else
        /usr/sbin/getty -L "${TTYN}" linux &
      fi
    fi
  done

  # network
  if grep -Eq '(^| )network\.[0-9a-fA-F:]{12,17}=' /proc/cmdline; then
    for I in $(tr ' ' '\n' </proc/cmdline | grep -E '^network\.[0-9a-fA-F:]{12,17}='); do
      MACR="$(echo "${I}" | cut -d. -f2 | cut -d= -f1 | sed 's/://g; s/.*/\L&/')"
      IPRS="$(echo "${I}" | cut -d= -f2)"
      for F in $(LC_ALL=C printf '%s\n' /sys/class/net/eth* | sort -V); do
        [ ! -e "${F}" ] && continue
        ETH="$(basename "${F}")"
        MACX=$(cat "/sys/class/net/${ETH}/address" 2>/dev/null | sed 's/://g; s/.*/\L&/')
        if [ "${MACR}" = "${MACX}" ]; then
          echo "Setting IP for ${ETH} to ${IPRS}"
          F="/etc/sysconfig/network-scripts/ifcfg-${ETH}"
          BRIDGE=$(/bin/get_key_value "${F}" "BRIDGE")
          [ -n "${BRIDGE}" ] && F="/etc/sysconfig/network-scripts/ifcfg-${BRIDGE}"
          /bin/set_key_value "${F}" "BOOTPROTO" "static"
          /bin/set_key_value "${F}" "ONBOOT" "yes"
          /bin/set_key_value "${F}" "IPADDR" "$(echo "${IPRS}" | cut -d/ -f1)"
          /bin/set_key_value "${F}" "NETMASK" "$(echo "${IPRS}" | cut -d/ -f2)"
          /bin/set_key_value "${F}" "GATEWAY" "$(echo "${IPRS}" | cut -d/ -f3)"
          /etc/rc.network restart ${ETH} >/dev/null 2>&1
          [ -n "$(echo "${IPRS}" | cut -d/ -f4)" ] && /etc/rc.network_routing "$(echo "${IPRS}" | cut -d/ -f4)" &
        fi
      done
    done
  fi

elif [ "${1}" = "rcExit" ]; then
  echo "Installing addon misc - ${1}"

  # enable telnet, but not in recovery mode, which has a sign-in of its own
  sed -i 's/^root:x:0:0/root::0:0/' /etc/passwd
  grep -wq "recovery" /proc/cmdline 2>/dev/null || inetd

  # invalid_disks
  # SH_FILE="/usr/syno/share/get_hcl_invalid_disks.sh"
  # [ -f "${SH_FILE}" ] && cp -pf "${SH_FILE}" "${SH_FILE}.bak" && printf '#!/bin/sh\nexit 0\n' >"${SH_FILE}"
  while true; do
    [ ! -f "/tmp/installable_check_pass" ] && touch "/tmp/installable_check_pass"
    sleep 1
  done & # using a while loop in case DSM is running in a VM

  # error message
  while true; do
    if [ ! -b /dev/synoboot ] || [ ! -b /dev/synoboot1 ] || [ ! -b /dev/synoboot2 ] || [ ! -b /dev/synoboot3 ]; then
      if [ ! -f /usr/syno/web/main.js.bak ]; then
        cp -f /usr/syno/web/main.js /usr/syno/web/main.js.bak
        sed -i 's/c("welcome","desc_install")/"Error: Boot disk mounting failed. Please change the USB port of the boot disk and refresh the page."/' /usr/syno/web/main.js 2>/dev/null
      fi
    else
      if [ -f /usr/syno/web/main.js.bak ]; then
        mv -f /usr/syno/web/main.js.bak /usr/syno/web/main.js
      fi
    fi
    sleep 1
  done &

  # The installer's httpd serves "/" from index.html (I:index.html in
  # /usr/syno/web/httpd.conf). DSM Enterprise ships the Web
  # Assistant only as web_index.html, so "/" fell through to the 404 page, which
  # redirects back to "/": the installer never opened.
  if [ ! -e /usr/syno/web/index.html ] && [ -f /usr/syno/web/web_index.html ]; then
    ln -sf web_index.html /usr/syno/web/index.html
  fi

  # disable DisabledPortDisks
  sed -i 's/^DisabledPortDisks=.*$/DisabledPortDisks=""/' /usr/syno/web/webman/get_state.cgi 2>/dev/null

  # reboot
  sed -i 's/reboot$/reboot -f/' /usr/syno/web/webman/reboot.cgi 2>/dev/null

  # recovery
  if grep -wq "recovery" /proc/cmdline 2>/dev/null && [ -x /usr/syno/web/webman/recovery.cgi ]; then
    /usr/syno/web/webman/recovery.cgi
  fi

elif [ "${1}" = "jrExit" ]; then
  echo "Installing addon misc - ${1}"

  /usr/bin/wol.sh 2>/dev/null || true

elif [ "${1}" = "late" ]; then
  echo "Installing addon misc - ${1}"
  mkdir -vp /tmpRoot/usr/arc/addons
  # cp -pf "${0}" "/tmpRoot/usr/arc/addons/"

  echo "Killing arc-recovery ttyd dufs..."
  /usr/bin/killall arc-recovery 2>/dev/null || true
  /usr/bin/killall ttyd 2>/dev/null || true
  /usr/bin/killall dufs 2>/dev/null || true

  # cp -pf /usr/sbin/ttyd /tmpRoot/usr/sbin/ttyd
  # cp -pf /usr/sbin/dufs /tmpRoot/usr/sbin/dufs

  # ethtool
  [ ! -f "/tmpRoot/usr/bin/ethtool" ] && cp -pf /usr/bin/ethtool /tmpRoot/usr/bin/ethtool

  # synoinfo.conf
  cp -vpf "/addons/synoinfo.conf" "/tmpRoot/usr/arc/addons/synoinfo.conf"
  for KEY in $(cat "/addons/synoinfo.conf" 2>/dev/null | cut -d= -f1); do
    [ -z "${KEY}" ] && continue
    VALUE="$(/bin/get_key_value /addons/synoinfo.conf "${KEY}")"
    echo "Setting ${KEY} to ${VALUE}"
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "${KEY}" "${VALUE}"; done
  done

  # pci.ids
  mkdir -vp /tmpRoot/usr/local/share
  cp -vpf /usr/local/share/pci.ids.gz /tmpRoot/usr/local/share/pci.ids.gz

  # CPU performance scaling
  mount -t sysfs sysfs /sys
  modprobe acpi-cpufreq
  CPUFREQ=$(ls -l /sys/devices/system/cpu/cpufreq/*/* 2>/dev/null | wc -l)
  if [ -f /tmpRoot/usr/lib/modules-load.d/70-cpufreq-kernel.conf ]; then
    if [ ${CPUFREQ} -eq 0 ]; then
      echo "CPU does NOT support CPU Performance Scaling, disabling"
      sed -i 's/^acpi-cpufreq/# acpi-cpufreq/g' /tmpRoot/usr/lib/modules-load.d/70-cpufreq-kernel.conf
    else
      echo "CPU supports CPU Performance Scaling, enabling"
      sed -i 's/^# acpi-cpufreq/acpi-cpufreq/g' /tmpRoot/usr/lib/modules-load.d/70-cpufreq-kernel.conf
      cp -vpf /usr/lib/modules/cpufreq_* /tmpRoot/usr/lib/modules/
    fi
  fi
  # Unloaded only when it made no policy: DSM loads it again, and the 5.10
  # kernels' thermal exit path removes only the policy CPU's QoS request, so
  # unloading a policy that spans several CPUs (shared _PSD, e.g. Mac Pro 6,1)
  # warns per CPU and leaves the others' requests on the freed policy.
  [ ${CPUFREQ} -eq 0 ] && modprobe -r acpi-cpufreq || true
  umount /sys

  # crypto-kernel
  if [ -f /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf ]; then
    # crc32c-intel
    if grep flags /proc/cpuinfo 2>/dev/null | grep -wq sse4_2; then
      echo "CPU Supports SSE4.2, crc32c-intel should load"
      sed -i 's/^# crc32c-intel/crc32c-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    else
      echo "CPU does NOT support SSE4.2, crc32c-intel will not load, disabling"
      sed -i 's/^crc32c-intel/# crc32c-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    fi

    # aesni-intel
    if grep flags /proc/cpuinfo 2>/dev/null | grep -wq aes; then
      echo "CPU Supports AES, aesni-intel should load"
      for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_aesni_intel" "yes"; done
      sed -i 's/^# aesni-intel/aesni-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    else
      echo "CPU does NOT support AES, aesni-intel will not load, disabling"
      for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_aesni_intel" "no"; done
      sed -i 's/^aesni-intel/# aesni-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    fi
  fi

  # Nvidia GPU
  if grep -iq 10de /proc/bus/pci/devices 2>/dev/null; then
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_nvidia_gpu" "yes"; done
    [ -f /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf ] && sed -i 's/^# nvidia/nvidia/g' /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf
  else
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_nvidia_gpu" "no"; done
    [ -f /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf ] && sed -i 's/^nvidia/# nvidia/g' /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf
  fi

  # AMD GPU
  AMDGPU_KO=""
  for K in "/tmpRoot/usr/lib/modules/amdgpu.ko" "/usr/lib/modules/amdgpu.ko"; do
    [ -z "${AMDGPU_KO}" ] && [ -f "${K}" ] && AMDGPU_KO="${K}"
  done

  AMDGPU_DEV=""
  if [ -n "${AMDGPU_KO}" ]; then
    AMDGPU_ALIAS="$(modinfo -F alias "${AMDGPU_KO}" 2>/dev/null)"
    if [ -n "${AMDGPU_ALIAS}" ]; then
      for E in $(lspci -n 2>/dev/null \
        | grep -E ' 03[0-9a-fA-F]{2}: 1002:[0-9a-fA-F]{4}' \
        | awk '{print $2 $3}' | tr -d ':' | tr 'A-F' 'a-f'); do
        CLASS="$(echo "${E}" | cut -c1-4)"
        DEV="$(echo "${E}" | cut -c9-12)"
        if echo "${AMDGPU_ALIAS}" | grep -qi "pci:v00001002d0000${DEV}sv"; then
          AMDGPU_DEV="${DEV}"
          break
        fi
        if echo "${AMDGPU_ALIAS}" | grep -qi "pci:v00001002d[*]sv[*]sd[*]bc$(echo "${CLASS}" | cut -c1-2)sc$(echo "${CLASS}" | cut -c3-4)"; then
          AMDGPU_DEV="${DEV}"
          break
        fi
        echo "amdgpu has no alias matching 1002:${DEV}, not forcing a load"
      done
    fi
  fi

  if [ -n "${AMDGPU_DEV}" ]; then
    echo "AMD GPU 1002:${AMDGPU_DEV} detected, forcing amdgpu to load"
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_amd_gpu" "yes"; done
    mkdir -vp /tmpRoot/usr/lib/modules-load.d
    echo "amdgpu" >/tmpRoot/usr/lib/modules-load.d/70-syno-amdgpu-gpu.conf
  else
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_amd_gpu" "no"; done
    [ -f /tmpRoot/usr/lib/modules-load.d/70-syno-amdgpu-gpu.conf ] && rm -f /tmpRoot/usr/lib/modules-load.d/70-syno-amdgpu-gpu.conf
  fi

  # sdcard
  [ ! -f /tmpRoot/usr/lib/udev/script/sdcard.sh.bak ] && cp -vpf /tmpRoot/usr/lib/udev/script/sdcard.sh /tmpRoot/usr/lib/udev/script/sdcard.sh.bak
  printf '#!/bin/sh\nexit 0\n' >/tmpRoot/usr/lib/udev/script/sdcard.sh

  # beep
  cp -vpf /usr/bin/beep /tmpRoot/usr/bin/beep

  # san
  cp -vpdf /usr/lib/libubsan.so* /tmpRoot/usr/lib/

  # arc
  cp -vpf /usr/bin/loader-reboot.sh /tmpRoot/usr/bin/loader-reboot.sh
  cp -vpf /usr/bin/grub-editenv /tmpRoot/usr/bin/grub-editenv
  cp -vpf /usr/bin/jq /tmpRoot/usr/bin/jq

  # SynoInitEth syno-oob-check-status syno_update_disk_logs syno-nic-supported-check syno-switch-check
  mkdir -vp /tmpRoot/usr/lib/systemd/system
  rm -f /tmpRoot/usr/lib/modules-load.d/70-network*.conf
  sed -i 's|^ExecStart=/|ExecStart=-/|g' /tmpRoot/usr/lib/systemd/system/systemd-modules-load.service 2>/dev/null
  sed -i 's|ExecStart=.*|ExecStart=/bin/true|g' /tmpRoot/usr/lib/systemd/system/SynoInitEth.service 2>/dev/null
  sed -i 's|ExecStart=.*|ExecStart=/bin/true|g' /tmpRoot/usr/lib/systemd/system/syno-oob-check-status.service 2>/dev/null
  sed -i 's|ExecStart=.*|ExecStart=/bin/true|g' /tmpRoot/usr/lib/systemd/system/syno_update_disk_logs.service 2>/dev/null

  # numanod (NUMA Node Optimization Daemon) is made for SA6400's four NUMA
  # nodes: with one it exits at once ("numa node should not < 2"), with two
  # or three it fails reading the masks of nodes 2 and 3 (IndexError). With
  # Restart=always, and restarted by 50-md-numanod.rules on every md change,
  # it then hits the start limit and stays "failed". Skip it by condition
  # where node3 is missing (no start, no restart, no failure); machines with
  # four or more nodes are unchanged. A drop-in in /etc, Synology's unit
  # stays untouched; written before DSM's systemd starts, so no
  # daemon-reload is needed.
  if [ -f /tmpRoot/usr/lib/systemd/system/numanod.service ]; then
    mkdir -p /tmpRoot/etc/systemd/system/numanod.service.d
    {
      echo "# arc misc addon: numanod needs four NUMA nodes"
      echo "[Unit]"
      echo "ConditionPathExists=/sys/devices/system/node/node3"
    } >/tmpRoot/etc/systemd/system/numanod.service.d/arc-numa.conf
  fi

  # getty
  for I in $(cat /proc/cmdline 2>/dev/null | grep -Eo 'getty=[^ ]+' | sed 's/getty=//'); do
    TTYN="$(echo "${I}" | cut -d',' -f1)"
    BAUD="$(echo "${I}" | cut -d',' -f2 | cut -d'n' -f1)"
    echo "ttyS0 ttyS1 ttyS2" | grep -wq "${TTYN}" && continue

    mkdir -vp /tmpRoot/usr/lib/systemd/system/getty.target.wants
    if [ -n "${TTYN}" ] && [ -e "/dev/${TTYN}" ]; then
      echo "Make getty\@${TTYN}.service"
      cp -vpf /tmpRoot/usr/lib/systemd/system/serial-getty\@.service /tmpRoot/usr/lib/systemd/system/getty\@${TTYN}.service
      sed -i "s|^ExecStart=.*|ExecStart=/sbin/agetty %I ${BAUD:-115200} linux|" /tmpRoot/usr/lib/systemd/system/getty\@${TTYN}.service
      mkdir -vp /tmpRoot/usr/lib/systemd/system/getty.target.wants
      ln -vsf /usr/lib/systemd/system/getty\@${TTYN}.service /tmpRoot/usr/lib/systemd/system/getty.target.wants/getty\@${TTYN}.service
    fi
  done

  # cleanup
  [ -f /tmpRoot/usr/sbin/arccontrol.sh ] && rm -f /tmpRoot/usr/sbin/arccontrol.sh 2>/dev/null
  [ -f /tmpRoot/usr/lib/systemd/system/arccontrol.service ] && rm -f /tmpRoot/usr/lib/systemd/system/arccontrol.service 2>/dev/null

  # arc-misc
  cp -vpf /usr/bin/arc-misc.sh /tmpRoot/usr/bin/arc-misc.sh

  DEST="/tmpRoot/usr/lib/systemd/system/arc-misc.service"
  {
    echo "[Unit]"
    echo "Description=arc-misc daemon"
    echo "After=multi-user.target"
    echo "After=scemd.service rc-network.service"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "RemainAfterExit=yes"
    echo "ExecStart=/usr/bin/arc-misc.sh"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } >"${DEST}"

  mkdir -vp /tmpRoot/usr/lib/systemd/system/multi-user.target.wants
  ln -vsf /usr/lib/systemd/system/arc-misc.service /tmpRoot/usr/lib/systemd/system/multi-user.target.wants/arc-misc.service

  # arc-once
  cp -vpf /usr/bin/arc-once.sh /tmpRoot/usr/bin/arc-once.sh

  DEST="/tmpRoot/usr/lib/systemd/system/arc-once.service"
  {
    echo "[Unit]"
    echo "Description=arc-once daemon"
    echo "After=multi-user.target"
    echo "After=scemd.service rc-network.service"
    echo "After=synoscgi.service nginx.service syno-mkcert.service"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "RemainAfterExit=yes"
    echo "ExecStart=/usr/bin/arc-once.sh"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } >"${DEST}"

  mkdir -vp /tmpRoot/usr/lib/systemd/system/multi-user.target.wants
  ln -vsf /usr/lib/systemd/system/arc-once.service /tmpRoot/usr/lib/systemd/system/multi-user.target.wants/arc-once.service

  # wol
  cp -pf /usr/bin/wol.sh /tmpRoot/usr/bin/wol.sh

  DEST="/tmpRoot/usr/lib/systemd/system/wol.service"
  {
    echo "[Unit]"
    echo "Description=Force WOL on ethN"
    echo "After=multi-user.target"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "RemainAfterExit=yes"
    echo "ExecStart=/usr/bin/wol.sh"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } >"${DEST}"

  mkdir -p /tmpRoot/usr/lib/systemd/system/multi-user.target.wants
  ln -vsf /usr/lib/systemd/system/wol.service /tmpRoot/usr/lib/systemd/system/multi-user.target.wants/wol.service
fi