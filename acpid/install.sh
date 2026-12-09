#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

# DSM before its installation (junior) runs from the ramdisk and never reaches
# the late stage, so the power button did nothing there: a VM had to be
# switched off by force. rcExit, the end of junior's /etc/rc, runs in junior
# only (jrExit runs on every boot): acpid from this addon's package then runs
# in the ramdisk with a rule of its own, which powers off.
junior() {
  local R=/etc/acpi/junior
  [ -x /usr/sbin/acpid ] || tar -zxf /addons/acpid-7.1.tgz -C / ./usr/sbin/acpid 2>/dev/null || return 1
  /sbin/modprobe button 2>/dev/null || insmod /usr/lib/modules/button.ko 2>/dev/null || true
  mkdir -p "${R}/events"
  cat >"${R}/power.sh" <<'EOF'
#!/bin/sh
# Boards with two power buttons send two events for one press: once is enough.
mkdir /tmp/acpid-junior.lock 2>/dev/null || exit 0
echo "acpid: power button in junior, powering off" >/dev/kmsg 2>/dev/null
sync
if [ -x /usr/syno/sbin/synopoweroff ]; then
  /usr/syno/sbin/synopoweroff
else
  poweroff
fi
sleep 30
poweroff -f
EOF
  chmod 0755 "${R}/power.sh"
  printf 'event=button/power\naction=%s/power.sh\n' "${R}" >"${R}/events/power"
  /usr/sbin/acpid -c "${R}/events" -p "${R}/acpid.pid" </dev/null >/dev/null 2>&1
}

if [ "${1}" = "rcExit" ]; then
  echo "Installing addon acpid - ${1}"
  if junior; then
    echo "acpid: running in junior, the power button powers off" >/dev/kmsg 2>/dev/null || true
  else
    echo "acpid: could not start in junior" >/dev/kmsg 2>/dev/null || true
  fi
elif [ "${1}" = "late" ]; then
  echo "Installing addon acpid - ${1}"
  mkdir -p "/tmpRoot/usr/arc/addons/"
  cp -pf "${0}" "/tmpRoot/usr/arc/addons/"

  tar -zxf /addons/acpid-7.1.tgz -C /tmpRoot/
  if [ -f /usr/lib/modules/button.ko ]; then
    cp -vpf /usr/lib/modules/button.ko /tmpRoot/usr/lib/modules/button.ko
  else
    echo "No button.ko found"
  fi
elif [ "${1}" = "uninstall" ]; then
  echo "Uninstalling addon acpid - ${1}"

  rm -f "/tmpRoot/usr/lib/systemd/system/multi-user.target.wants/acpid.service"
  rm -f "/tmpRoot/usr/lib/systemd/system/acpid.service"

  rm -rf /tmpRoot/etc/acpi
  rm -f /tmpRoot/usr/bin/acpi_listen
  rm -f /tmpRoot/usr/bin/acpitool
  rm -f /tmpRoot/usr/sbin/acpid
  rm -f /tmpRoot/usr/sbin/kacpimon
fi
