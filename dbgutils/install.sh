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

  LOADER_DISK_PART1="$(/sbin/blkid -L ARC1 2>/dev/null)"
   if [ ! -b "${LOADER_DISK_PART1}" ] && [ -b "/dev/synoboot1" ]; then
    LOADER_DISK_PART1="/dev/synoboot1"
  fi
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

if [ "${1}" = "early" ]; then
  echo "Installing addon dbgutils - ${1}"
  getlog "${1}"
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