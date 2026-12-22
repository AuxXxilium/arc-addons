#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium> and Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

# The logs hold one boot: they are cleared by the first stage of each DSM boot
# that reaches the loader disk, whichever way DSM was started (the loader's
# boot, directboot, a kexec), so they are what the loader's config mode greps
# after that boot. Which stage that is varies - early mostly runs before the
# loader disk is there - so the kernel's boot id tells a new boot: it stays the
# same from the ramdisk to the system and changes at every boot. Without one,
# what is older than three days goes, as before.
cleanlogs() {
  local id
  id="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
  if [ -z "${id}" ]; then
    find "${1}" -mindepth 1 -maxdepth 1 -mtime +3 -exec rm -rf {} + 2>/dev/null || true
    return 0
  fi
  [ "$(cat "${1}/.boot_id" 2>/dev/null)" = "${id}" ] && return 0
  rm -rf "${1}" 2>/dev/null || true
  mkdir -p "${1}"
  echo "${id}" >"${1}/.boot_id"
}

# At most the last 2 MB of a log, so no log can fill p1: the loader's 50 MB
# partition, which also holds GRUB and has to have room for its updates.
copylog() {
  [ -f "${1}" ] || return 0
  tail -c 2097152 "${1}" >"${2}" 2>/dev/null || true
}

getlog() {
  if [ -z "${1}" ]; then
    echo "Usage: ${0} {early|jrExit|rcExit|late|dsm}"
    exit 1
  fi

  # /dev/synoboot is the disk DSM was started from; the label is on every
  # other loader disk too (an old stick, a copy), and blkid picks any of them.
  LOADER_DISK_PART1="/dev/synoboot1"
  [ -b "${LOADER_DISK_PART1}" ] || LOADER_DISK_PART1="$(/sbin/blkid -L ARC1 2>/dev/null)"
  if [ ! -b "${LOADER_DISK_PART1}" ]; then
    echo "Boot disk not found"
    exit 1
  fi

  modprobe -q vfat
  echo 1 >/proc/sys/kernel/syno_install_flag 2>/dev/null
  [ -f "/sbin/fsck.vfat" ] && fsck.vfat -aw "${LOADER_DISK_PART1}" >/dev/null 2>&1 || true

  WORK_PATH="/mnt/p1"
  mkdir -p "${WORK_PATH}"
  mount | grep -q "${LOADER_DISK_PART1}" && umount "${LOADER_DISK_PART1}" 2>/dev/null || true
  mount -t vfat "${LOADER_DISK_PART1}" "${WORK_PATH}" || {
    echo "Can't mount ${LOADER_DISK_PART1}."
    exit 1
  }

  cleanlogs "${WORK_PATH}/logs"

  DEST_PATH="${WORK_PATH}/logs/${1}"
  rm -rf "${DEST_PATH}"
  mkdir -p "${DEST_PATH}"

  dmesg >"${DEST_PATH}/dmesg.log"
  lsmod >"${DEST_PATH}/lsmod.log"
  lspci -nnk >"${DEST_PATH}/lspci.log" || true
  ip addr >"${DEST_PATH}/ip-addr.log" || true
  ip link >"${DEST_PATH}/ip-link.log" || true
  ip route >"${DEST_PATH}/ip-route.log" || true

  ls -l /sys/class/net/*/device/driver >"${DEST_PATH}/net-driver.log" || true
  for N in /sys/class/net/*; do
    echo "${N##*/} oper=$(cat "${N}/operstate" 2>/dev/null) carrier=$(cat "${N}/carrier" 2>/dev/null)"
  done >"${DEST_PATH}/net-state.log" 2>&1 || true
  # Every USB device and interface with its driver: a NIC or a disk with
  # none is what a junior without a network or a loader disk shows.
  for D in /sys/bus/usb/devices/*; do
    [ -e "${D}" ] || continue
    echo "${D##*/} id=$(cat "${D}/idVendor" 2>/dev/null):$(cat "${D}/idProduct" 2>/dev/null) speed=$(cat "${D}/speed" 2>/dev/null) config=$(cat "${D}/bConfigurationValue" 2>/dev/null) class=$(cat "${D}/bInterfaceClass" 2>/dev/null) driver=$(basename "$(readlink "${D}/driver" 2>/dev/null)" 2>/dev/null) $(cat "${D}/product" 2>/dev/null)"
  done >"${DEST_PATH}/usb.log" 2>&1 || true
  ps >"${DEST_PATH}/ps.log" 2>&1 || true
  cat /proc/uptime >"${DEST_PATH}/uptime.log" 2>&1 || true

  ls -l /sys/class/block >"${DEST_PATH}/disk-block.log" || true
  ls -l /sys/class/scsi_host >"${DEST_PATH}/disk-scsi_host.log" || true
  cat /sys/block/*/device/syno_block_info >"${DEST_PATH}/disk-syno_block_info.log" || true

  [ -f "/addons/addons.sh" ] && cp -pf "/addons/addons.sh" "${DEST_PATH}/addons.sh" || true
  [ -f "/addons/model.dts" ] && cp -pf "/addons/model.dts" "${DEST_PATH}/model.dts" || true

  copylog "/var/log/messages" "${DEST_PATH}/messages"
  copylog "/var/log/linuxrc.syno.log" "${DEST_PATH}/linuxrc.syno.log"
  copylog "/tmp/installer_sh.log" "${DEST_PATH}/installer_sh.log"

  sync
  # Only the empty mount point goes: with an unmount that failed, rm -rf
  # would have emptied the loader's first partition.
  umount "${WORK_PATH}" 2>/dev/null || umount "${LOADER_DISK_PART1}" 2>/dev/null
  rmdir "${WORK_PATH}" 2>/dev/null || true

  echo 0 >/proc/sys/kernel/syno_install_flag 2>/dev/null
}

# Junior is the mode a box with no DSM on its disks, or one that failed to
# start it, waits in for an installation. Its own stage (jrExit) runs as junior
# begins, often before a USB loader disk is there, and nothing runs later: a
# box that stays in junior without a network left no logs at all. So from the
# early stage on, in the background: once the ramdisk says junior, a snapshot
# at 1, 2 and 4 minutes of uptime. At 5 minutes a junior that still has no
# IPv4 address, and no installation started, restarts into the loader's config
# mode, where the logs can be read. A box that boots DSM leaves the ramdisk
# (/addons goes with it) and the job ends without doing anything.
injunior() {
  grep -q "go to junior mode" /var/log/linuxrc.syno.log 2>/dev/null
}

installing() {
  [ -e /tmp/installer_sh.log ] && return 0
  ps 2>/dev/null | grep -v grep | grep -q -E "installer\.sh|/updater|synoupgrade"
}

hasipv4() {
  ip -4 addr show 2>/dev/null | grep "inet " | grep -v -q " 127\."
}

waituptime() {
  while [ "$(cut -d. -f1 /proc/uptime)" -lt "${1}" ]; do
    [ -d /addons ] || return 1
    sleep 5
  done
  [ -d /addons ]
}

juniorlogs() {
  local T
  for T in 60 120 240; do
    waituptime "${T}" || return 0
    injunior || continue
    installing && continue
    # Someone else has the loader disk mounted (the installer writes to it):
    # getlog would take it away from them.
    mount | grep -q -E "synoboot1|/mnt/p1" && continue
    (getlog "junior-${T}s") >/dev/null 2>&1 || true
  done
  waituptime 300 || return 0
  injunior || return 0
  installing && return 0
  hasipv4 && return 0
  echo "dbgutils: junior for 5 minutes without a network, restarting into the loader's config mode" >/dev/kmsg 2>/dev/null || true
  [ -x /usr/bin/loader-reboot.sh ] && /usr/bin/loader-reboot.sh config
}

if [ "${1}" = "early" ]; then
  echo "Installing addon dbgutils - ${1}"
  (getlog "${1}") || true
  (juniorlogs) </dev/null >/dev/null 2>&1 &
elif [ "${1}" = "jrExit" ]; then
  echo "Installing addon dbgutils - ${1}"
  getlog "${1}"
elif [ "${1}" = "rcExit" ]; then
  echo "Installing addon dbgutils - ${1}"
  getlog "${1}"
elif [ "${1}" = "late" ]; then
  echo "Installing addon dbgutils - ${1}"
  getlog "${1}"
fi