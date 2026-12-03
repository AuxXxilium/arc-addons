#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

if [ "${1}" = "late" ]; then
  echo "Installing addon reducelogs - ${1}"
  mkdir -p "/tmpRoot/usr/arc/addons/"
  cp -pf "${0}" "/tmpRoot/usr/arc/addons/"

  addblocklog() {
    [ -z "${1}" ] && return 1
    FNAME="f_$(echo "${1}" | sed 's/[^a-zA-Z0-9]/_/g' | sed 's/.*/\L&/' | cut -c 1-30)"
    REGEX="${1}"
    mkdir -p "${SYSLOG_NG_PATH}"
        sed -i "/${FNAME}/d" "${SYSLOG_NG_PATH}/ARC.conf" 2>/dev/null
    # shellcheck disable=SC2059
    printf "filter ${FNAME} { match(\"${REGEX}\" value(\"MESSAGE\")); };\nlog { source(src); filter(${FNAME}); flags(final); };\n" >>"${SYSLOG_NG_PATH}/ARC.conf"
    chown system:log "${SYSLOG_NG_PATH}/ARC.conf"
    chmod 644 "${SYSLOG_NG_PATH}/ARC.conf"

    for D in not2kern not2msg; do
      mkdir -p "${SYSLOG_NG_PATH}/include/${D}"
      sed -i "/${FNAME}/d" "${SYSLOG_NG_PATH}/include/${D}/ARC_${D}.conf" 2>/dev/null
      echo "and not filter(${FNAME})" >>"${SYSLOG_NG_PATH}/include/${D}/ARC_${D}.conf"
      chown system:log "${SYSLOG_NG_PATH}/include/${D}/ARC_${D}.conf"
      chmod 644 "${SYSLOG_NG_PATH}/include/${D}/ARC_${D}.conf"
    done

    # systemctl restart syslog-ng
  }

  delblocklog() {
    [ -z "${1}" ] && return 1
    if echo "all *" | grep -wq "${1}"; then
      rm -f "${SYSLOG_NG_PATH}/ARC.conf"
      for D in not2kern not2msg; do
        rm -f "${SYSLOG_NG_PATH}/include/${D}/ARC_${D}.conf"
      done
    else
      FNAME="f_$(echo "${1}" | sed 's/[^a-zA-Z0-9]/_/g' | sed 's/.*/\L&/' | cut -c 1-30)"
      sed -i "/${FNAME}/d" "${SYSLOG_NG_PATH}/ARC.conf" 2>/dev/null
      for D in not2kern not2msg; do
        sed -i "/${FNAME}/d" "${SYSLOG_NG_PATH}/include/${D}/ARC_${D}.conf" 2>/dev/null
      done
    fi
  }

  getblocklog() {
    grep -Eo "filter.*match.*" "${SYSLOG_NG_PATH}/ARC.conf" 2>/dev/null | sed 's/filter \(.*\) { match(\(.*\) value("MESSAGE")); };/\1=\2/'
  }

  # syslog-ng
  ROOT_PATH="/tmpRoot"
  SYSLOG_NG_PATH="${ROOT_PATH}/etc/syslog-ng/patterndb.d"
  delblocklog "*"
  addblocklog "synobios get empty ttyS current"
  addblocklog "telnet/tcp: bind: Address already in use"
  addblocklog "Invalid parameter"
  addblocklog "Failed to get"
  addblocklog "Failed to load"
  addblocklog "Failed to check"
  addblocklog "Failed to update"
  addblocklog "fail to get all"
  addblocklog "Can't get sata chip name"
  addblocklog "redundant_power_chec"
  addblocklog "fan/fan_"
  addblocklog "fan/fan_"
  addblocklog "plugin_action"
  addblocklog "package_action"
  addblocklog "No NVIDIA"
  addblocklog "/usr/sbin/powersched"
  # synostoraged on an NVMe drive it has no temperature limits for (a WD Red
  # SN700 on SA6400): "The temperature[49] of /dev/nvme0n1 >= T2. (T1: -273,
  # T2: -273)" every minute or two. The limits are unset (0 K), not exceeded;
  # a real warning, with real limits, still gets through.
  addblocklog "T1: -273, T2: -273"
  # scemd on platforms without the device-tree LED node (SA6400): every LED
  # switch logs both lines to /var/log/scemd.log on md0, also while the disks
  # sleep -- that write wakes them again.
  addblocklog "Fail to get fdt property of led_type"
  addblocklog "Enable power & phy LED"

  # syno-dump-core
  SH_FILE="/tmpRoot/usr/syno/sbin/syno-dump-core.sh"
  /usr/bin/arc-backup.sh take "${SH_FILE}"
  printf '#!/usr/bin/env sh\nexit 0\n' >"${SH_FILE}"
  /usr/bin/arc-backup.sh seal "${SH_FILE}"
elif [ "${1}" = "uninstall" ]; then
  echo "Uninstalling addon reducelogs - ${1}"

  # syslog-ng
  SYSLOG_NG_PATH="/tmpRoot/etc/syslog-ng/patterndb.d"
  rm -f "${SYSLOG_NG_PATH}/ARC.conf"
  for D in not2kern not2msg; do
    rm -f "${SYSLOG_NG_PATH}/include/${D}/ARC_${D}.conf"
  done

  # syno-dump-core
  SH_FILE="/tmpRoot/usr/syno/sbin/syno-dump-core.sh"
  /usr/bin/arc-backup.sh restore "${SH_FILE}"
fi