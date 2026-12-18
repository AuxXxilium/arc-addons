#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

# What this boot did, kept in DSM as /var/log/arc-sortnetif.log (late stage),
# and in the kernel log, which DSM keeps in /var/log/kern.log.
LOG=/tmp/sortnetif.log
# The interfaces as sysfs shows them. The late stage mounts a sysfs of its own
# when linuxrc has taken /sys away by then.
SYSNET=/sys/class/net

_log() {
  echo "sortnetif: $*"
  echo "sortnetif: $*" >/dev/kmsg 2>/dev/null
  echo "$(cut -d' ' -f1 /proc/uptime 2>/dev/null)s $*" >>"${LOG}"
}

# MAC of interface ${1}: lower case, no colons; "-" when it has none.
_mac() {
  M="$(sed 's/://g' "${SYSNET}/${1}/address" 2>/dev/null | tr 'A-F' 'a-f')"
  echo "${M:--}"
}

# Sort key of interface ${1}, as the loader's _netif_key: the PCI address its
# device sits on, as decimals (bus addresses are hex, which sort -V puts wrong:
# 0000:1b before 0000:13), a virtio NIC by the virtio-pci device it is behind.
# A USB NIC sorts after every PCI one, by its path, and one with no device last.
_netif_key() {
  P="$(readlink -f "${SYSNET}/${1}/device" 2>/dev/null)"
  [ -z "${P}" ] && echo "3 ${1}" && return
  case "${P}" in */usb*) echo "2 ${P}" && return ;; esac
  A="$(echo "${P}" | tr '/' '\n' | grep -E '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$' | tail -1)"
  [ -z "${A}" ] && echo "2 ${P}" && return
  D="${A%%:*}"
  A="${A#*:}"
  B="${A%%:*}"
  A="${A#*:}"
  printf '1 %05d %03d %03d %d\n' "$((0x${D}))" "$((0x${B}))" "$((0x${A%.*}))" "$((0x${A#*.}))"
}

# The pinned MACs, in list order: from the cmdline, which the loader writes on
# every boot, so a config change takes effect on the next boot with no rebuild.
# ${1} is still honoured as a fallback for ramdisks built before that was wired
# up.
_maclist() {
  L="$(sed -n 's/.*sortnetif=\([^ ]*\).*/\1/p' /proc/cmdline 2>/dev/null)"
  [ -z "${L}" ] && L="${1}"
  echo "${L}" | sed 's/://g; s/,/ /g' | tr 'A-F' 'a-f'
}

# "<mac>:<ifindex>[u]" of every pinned MAC that is an eth* interface now, "u"
# for one on USB; the MACs that are not go to MISSING.
_present() {
  PRESENT=""
  MISSING=""
  for MACX in ${MACLIST}; do
    HIT=""
    for F in ${SYSNET}/eth*; do
      [ -e "${F}" ] || continue
      [ "$(_mac "$(basename "${F}")")" = "${MACX}" ] || continue
      HIT="${MACX}:$(cat "${F}/ifindex" 2>/dev/null)"
      case "$(readlink -f "${F}/device" 2>/dev/null)" in */usb*) HIT="${HIT}u" ;; esac
      break
    done
    if [ -n "${HIT}" ]; then PRESENT="${PRESENT} ${HIT}"; else MISSING="${MISSING} ${MACX}"; fi
  done
}

# Wait, at most ${1} seconds, until every pinned MAC is an eth* interface. A
# USB NIC can come long after udev has settled: a dock's hub enumerates its
# ports seconds later, and r8152's cfgselector resets the adapter before its
# interface appears (cdc_ncm may hold it for a moment before that). One on USB
# counts once it has been the same interface for a second.
_wait_macs() {
  T=0
  PREV=""
  while :; do
    _present
    if [ -z "${MISSING}" ]; then
      case "${PRESENT}" in *u*) [ "${PRESENT}" = "${PREV}" ] && break ;; *) break ;; esac
    fi
    [ "${T}" -ge "${1}" ] && break
    PREV="${PRESENT}"
    sleep 1
    T=$((T + 1))
  done
  [ "${T}" -gt 0 ] && _log "waited ${T}s for the listed NICs"
  [ -n "${MISSING}" ] && _log "not there:${MISSING}; the other NICs are sorted without them"
  return 0
}

# Give eth0..ethN to the listed MACs in list order, then to the rest in the
# loader's order. ${1} is the stage, for the log.
_sort_netif() {
  # One line per NIC, "<key> <name> <mac>", in the loader's order: by key,
  # then by name.
  ETHLIST=""
  for F in ${SYSNET}/eth*; do
    [ ! -e "${F}" ] && continue
    ETH="$(basename "${F}")"
    ETHLIST="${ETHLIST}$(_netif_key "${ETH}") ${ETH} $(_mac "${ETH}")
"
  done
  ETHLIST="$(printf '%s' "${ETHLIST}" | LC_ALL=C sort)"
  [ -z "${ETHLIST}" ] && _log "${1}: no eth interface" && return 0
  # The pinned MACs go first, in list order, matched on the MAC column only.
  ETHLISTM=""
  for MACX in ${MACLIST}; do
    ETHLISTM="${ETHLISTM}$(echo "${ETHLIST}" | awk -v m="${MACX}" '$NF == m')
"
    ETHLIST="$(echo "${ETHLIST}" | awk -v m="${MACX}" '$NF != m')"
  done
  ETHLIST="$(printf '%s\n%s\n' "${ETHLISTM}" "${ETHLIST}" | grep -v '^$')"
  ORDER="$(echo "${ETHLIST}" | awk '{print $(NF - 1)}')"

  echo "${ETHLIST}"
  SORTED=true
  I=0
  for N in ${ORDER}; do
    [ "${N}" = "eth${I}" ] || SORTED=false
    I=$((I + 1))
  done
  if [ "${SORTED}" = "true" ]; then
    _log "${1}: in order: $(echo "${ETHLIST}" | awk '{printf "%s=%s ", $(NF - 1), $NF}')"
    return 0
  fi
  /etc/rc.network stop
  # Through temporary names: eth0 cannot become eth1 while eth1 is there.
  # The kernel refuses to rename an interface that is up, and rc.network
  # stop does not take every link down.
  I=0
  for N in ${ORDER}; do
    ip link set dev "${N}" down
    ip link set dev "${N}" name "tmp${I}" || _log "${1}: ${N} could not be renamed"
    I=$((I + 1))
  done
  I=0
  for N in ${ORDER}; do
    ip link set dev "tmp${I}" name "eth${I}" || _log "${1}: tmp${I} (was ${N}) could not be renamed to eth${I}"
    I=$((I + 1))
  done
  /etc/rc.network start
  NEW=""
  for F in ${SYSNET}/eth*; do
    [ -e "${F}" ] && NEW="${NEW}$(basename "${F}")=$(_mac "$(basename "${F}")") "
  done
  _log "${1}: sorted, was $(echo "${ORDER}" | tr '\n' ' ')now ${NEW}"
}

if [ "${1}" = "patches" ]; then
  echo "Installing addon sortnetif - ${1}"
  rm -f "${LOG}"
  MACLIST="$(_maclist "${2}")"
  _log "list: ${MACLIST:-none}"
  [ -n "${MACLIST}" ] && _wait_macs 20
  _sort_netif "${1}"

elif [ "${1}" = "late" ]; then
  echo "Installing addon sortnetif - ${1}"
  # Last look before DSM brings its network up on these names: a listed NIC
  # that came after the patches stage gave up waiting is put in its place now.
  MACLIST="$(_maclist "${2}")"
  SYSMNT=""
  if [ ! -e "${SYSNET}/lo" ]; then
    SYSMNT=/tmp/sortnetif-sys
    mkdir -p "${SYSMNT}"
    mount -t sysfs sysfs "${SYSMNT}" 2>/dev/null && SYSNET="${SYSMNT}/class/net"
  fi
  if [ -n "${MACLIST}" ] && [ -e "${SYSNET}/lo" ]; then
    _present
    [ -n "${MISSING}" ] && _log "late: still not there:${MISSING}; DSM names the NICs that are, a listed one plugged in later gets the next free ethN"
    _sort_netif "${1}"
  elif [ -n "${MACLIST}" ]; then
    _log "late: no sysfs, the order was not checked again"
  fi
  [ -n "${SYSMNT}" ] && { umount "${SYSMNT}" 2>/dev/null; rmdir "${SYSMNT}" 2>/dev/null; }
  mkdir -p /tmpRoot/var/log
  cp -f "${LOG}" /tmpRoot/var/log/arc-sortnetif.log 2>/dev/null || true
fi
