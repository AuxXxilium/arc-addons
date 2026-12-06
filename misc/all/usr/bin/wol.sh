#!/usr/bin/env sh
#
# Copyright (C) 2023 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

SSKV=$([ -x "/usr/syno/bin/synosetkeyvalue" ] && echo "/usr/syno/bin/synosetkeyvalue" || echo "/bin/set_key_value")

# "Supports Wake-on: pumbg" / "Wake-on: g" of one interface.
wol_field() {
  /usr/bin/ethtool "${1}" 2>/dev/null | grep -E "^\s*${2}:" | awk -F':' '{print $2}' | xargs
}

for F in $(LC_ALL=C printf '%s\n' /sys/class/net/eth* | sort -V); do
  [ ! -e "${F}" ] && continue
  ETH="$(basename "${F}")"
  SUP="$(wol_field "${ETH}" "Supports Wake-on")"
  CUR="$(wol_field "${ETH}" "Wake-on")"
  # Set magic packet only when the card offers it and does not have it on yet:
  # some drivers write it to the card's NVM on every set (Intel's igb rewrites
  # the I210's NVM), so a set on every boot wears the NVM for nothing.
  case "${SUP}" in
    *g*)
      case "${CUR}" in
        *g*) ;;
        *)
          /usr/bin/ethtool -s "${ETH}" wol g 2>/dev/null
          CUR="$(wol_field "${ETH}" "Wake-on")"
          ;;
      esac
      ;;
  esac
  case "${CUR}" in
    *g*)
      echo "${ETH} supports wol and set to g"
      for CONF in "/etc/synoinfo.conf" "/etc.defaults/synoinfo.conf"; do "${SSKV}" "${CONF}" "${ETH}_wol_options" "g"; done
      ;;
    *)
      echo "${ETH} does not support wol"
      for CONF in "/etc/synoinfo.conf" "/etc.defaults/synoinfo.conf"; do "${SSKV}" "${CONF}" "${ETH}_wol_options" "d"; done
      ;;
  esac
done
