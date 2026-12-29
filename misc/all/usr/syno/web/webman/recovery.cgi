#!/bin/sh
#
# Copyright (C) 2025 AuxXxilium <https://github.com/AuxXxilium> and Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

echo -ne "Content-type: text/plain; charset=\"UTF-8\"\r\n\r\n"

# The terminal and the files are behind a sign-in here: no telnet beside them,
# which lets root in without a password, and none to start by its address either.
/usr/bin/killall inetd 2>/dev/null || true
rm -f /usr/syno/web/webman/start_telnet.cgi

IP="$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)"
[ -z "${IP}" ] && IP="$(ip -4 addr show scope global 2>/dev/null | sed -n 's/.* inet \([0-9.]*\).*/\1/p' | head -n 1)"
IP="${IP:-<ip>}"

{
  echo "Arc Recovery Mode"
  echo
  echo "Using terminal commands to modify system configs, execute external binary"
  echo "files, add files, or install unauthorized third-party apps may lead to system"
  echo "damages or unexpected behavior, or cause data loss. Make sure you are aware of"
  echo "the consequences of each command and proceed at your own risk."
  echo
  echo "Warning: Data should only be stored in shared folders. Data stored elsewhere"
  echo "may be deleted when the system is updated/restarted."
  echo
  echo "'System partition /dev/md0 mounted to': /tmpRoot"
  echo "To 'Open terminal and files': https://${IP}:7681"
  echo "To 'Force re-install DSM': http://${IP}:5000/web_install.html"
  echo "To 'Reboot to Config Mode': http://${IP}:5000/webman/reboot_to_loader.cgi"
  echo "To 'Show Boot Log': http://${IP}:5000/webman/get_logs.cgi"
} >/etc/motd

# HTTPS on port 7681, sign-in as root with the password of the loader's page.
# Only one runs at a time, a second one ends by itself.
echo "Starting terminal and files ..."
/usr/sbin/arc-recovery >/var/log/arc-recovery.log 2>&1 </dev/null &

cp -pf /usr/syno/web/web_index.html /usr/syno/web/web_install.html
cp -pf /addons/web_index.html /usr/syno/web/web_index.html
mkdir -p /tmpRoot
[ -b /dev/md0 ] && ! mountpoint -q /tmpRoot && mount /dev/md0 /tmpRoot
echo "Recovery mode is ready"