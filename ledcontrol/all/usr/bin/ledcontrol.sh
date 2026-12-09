#!/usr/bin/env bash
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

UGREEN_LED="/usr/sbin/ugreen_led"

# By exact process name, so nothing else whose command line contains
# "ugreen_led" is hit. Arc Control restarts the daemon this way after saving a
# disk LED map, and a survivor would keep driving the old one.
_ugreen_running() { pkill -0 -x ugreen_led 2>/dev/null; }

pkill -9 -x ugreen_led 2>/dev/null || true
# The kill is not instant, and "auto" below only starts a daemon if none is
# listed, so give the old one a moment to go.
for _ in 1 2 3 4 5 6 7 8 9 10; do
    _ugreen_running || break
    sleep 0.2
done

if [ "${1}" = "on" ]; then
    echo "Enable Ugreen LED"
    "${UGREEN_LED}" on
elif [ "${1}" = "off" ]; then
    echo "Disable Ugreen LED"
    "${UGREEN_LED}" off
else
    if ! _ugreen_running; then
        "${UGREEN_LED}" &
    fi
fi

exit 0