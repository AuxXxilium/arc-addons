#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium> and Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

if [ "${1}" = "late" ]; then
  echo "Installing addon beep - ${1}"
  mkdir -p "/tmpRoot/usr/arc/addons/"
  cp -pf "${0}" "/tmpRoot/usr/arc/addons/"

  if [ ! -f /tmpRoot/usr/syno/etc/esynoscheduler/esynoscheduler.db ]; then
    echo "copy esynoscheduler.db"
    mkdir -p /tmpRoot/usr/syno/etc/esynoscheduler
    cp -pf /addons/esynoscheduler.db /tmpRoot/usr/syno/etc/esynoscheduler/esynoscheduler.db
  fi
  export LD_LIBRARY_PATH=/tmpRoot/usr/bin:/tmpRoot/usr/lib
  ESYNOSCHEDULER_DB="/tmpRoot/usr/syno/etc/esynoscheduler/esynoscheduler.db"
  if [ "${2}" = "-m" ]; then
    BB="beep -f 130 -l 100 -n -f 262 -l 100 -n -f 330 -l 100 -n -f 392 -l 100 -n -f 523 -l 100 -n -f 660 -l 100 -n -f 784 -l 300 -n -f 660 -l 300 -n -f 146 -l 100 -n -f 262 -l 100 -n -f 311 -l 100 -n -f 415 -l 100 -n -f 523 -l 100 -n -f 622 -l 100 -n -f 831 -l 300 -n -f 622 -l 300 -n -f 155 -l 100 -n -f 294 -l 100 -n -f 349 -l 100 -n -f 466 -l 100 -n -f 588 -l 100 -n -f 699 -l 100 -n -f 933 -l 300 -n -f 933 -l 100 -n -f 933 -l 100 -n -f 933 -l 100 -n -f 1047 -l 400"
    BS="beep -f 659 -l 460 -n -f 784 -l 340 -n -f 659 -l 230 -n -f 659 -l 110 -n -f 880 -l 230 -n -f 659 -l 230 -n -f 587 -l 230 -n -f 659 -l 460 -n -f 988 -l 340 -n -f 659 -l 230 -n -f 659 -l 110 -n -f 1047 -l 230 -n -f 988 -l 230 -n -f 784 -l 230 -n -f 659 -l 230 -n -f 988 -l 230 -n -f 1318 -l 230 -n -f 659 -l 110 -n -f 587 -l 230 -n -f 587 -l 110 -n -f 494 -l 230 -n -f 740 -l 230 -n -f 659 -l 460"
  else
    BB="beep -f 500 -l 500 -d 500 -r 1"
    BS="beep -f 500 -l 500 -d 500 -r 1"
  fi
  # Releases before July 2026 named the boot task BeepOnBoot; later ones
  # never removed it, so a box that had the addon then beeped twice at boot.
  /tmpRoot/usr/bin/sqlite3 "${ESYNOSCHEDULER_DB}" "DELETE FROM task WHERE task_name = 'BeepOnBoot';" 2>/dev/null
  # Written when missing or when they play something else than the value in
  # the config asks for (plain, or -m), so changing the value takes effect.
  # Tasks already right are left alone, and with them whether the user turned
  # one off in Task Scheduler.
  CUR_BB="$(/tmpRoot/usr/bin/sqlite3 "${ESYNOSCHEDULER_DB}" "SELECT operation FROM task WHERE task_name = 'BeepOnBootup';" 2>/dev/null)"
  CUR_BS="$(/tmpRoot/usr/bin/sqlite3 "${ESYNOSCHEDULER_DB}" "SELECT operation FROM task WHERE task_name = 'BeepOnShutdown';" 2>/dev/null)"
  if [ "${CUR_BB}" = "${BB}" ] && [ "${CUR_BS}" = "${BS}" ]; then
    echo "beep task already exists"
  else
    echo "insert beep task to esynoscheduler.db"
    /tmpRoot/usr/bin/sqlite3 "${ESYNOSCHEDULER_DB}" <<EOF
DELETE FROM task WHERE task_name LIKE 'BeepOnBootup';
INSERT INTO task VALUES('BeepOnBootup', '', 'bootup', '', 1, 0, 0, 0, '', 0, '${BB}', 'script', '{}', '', '', '{}', '{}');
DELETE FROM task WHERE task_name LIKE 'BeepOnShutdown';
INSERT INTO task VALUES('BeepOnShutdown', '', 'shutdown', '', 1, 0, 0, 0, '', 0, '${BS}', 'script', '{}', '', '', '{}', '{}');
EOF
  fi
elif [ "${1}" = "uninstall" ]; then
  echo "Uninstalling addon beep - ${1}"

  export LD_LIBRARY_PATH=/tmpRoot/usr/bin:/tmpRoot/usr/lib
  ESYNOSCHEDULER_DB="/tmpRoot/usr/syno/etc/esynoscheduler/esynoscheduler.db"
  if [ -f "${ESYNOSCHEDULER_DB}" ]; then
    echo "delete beep task from esynoscheduler.db"
    /tmpRoot/usr/bin/sqlite3 "${ESYNOSCHEDULER_DB}" <<EOF
DELETE FROM task WHERE task_name LIKE 'BeepOnBoot';
DELETE FROM task WHERE task_name LIKE 'BeepOnBootup';
DELETE FROM task WHERE task_name LIKE 'BeepOnShutdown';
EOF
  fi
fi