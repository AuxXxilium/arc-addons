#!/usr/bin/env bash
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#
# unmount_test.sh [arc-loaderdisk.sh]: unmountLoaderDisk with real bind mounts, as Arc
# Control's build leaves them for a moment. As root, on a build host: everything happens in
# a mount namespace of its own, on folders of its own. Not part of the addon's package.

SCRIPT="$(readlink -f "${1:-$(dirname "$0")/../all/usr/bin/arc-loaderdisk.sh}")"
if [ -z "${IN_NS:-}" ]; then
  T="$(mktemp -d)"
  IN_NS=1 T="${T}" unshare -m --propagation private bash "$0" "${SCRIPT}"
  RC=$?
  rmdir "${T}" 2>/dev/null
  exit ${RC}
fi
[ "$(readlink /proc/self/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ] || { echo "not in a namespace of its own"; exit 2; }
mount -t tmpfs t "${T}" && mkdir -p "${T}/mnt" "${T}/run" && mount --bind "${T}/mnt" /mnt && mount --bind "${T}/run" /run || exit 2
BAD=0
check() { if eval "$2"; then echo "PASS ${CASE}: $1"; else echo "FAIL ${CASE}: $1"; BAD=1; fi; }
R=/mnt/initrd; S=/run/arc-loaderdisk

# The loader's three partitions and a /dev, all of them folders with files.
setup() {
  CASE="$1"; rm -rf "${T:?}/disk"; mkdir -p "${T}/disk/p1/boot/grub" "${T}/disk/p2" "${T}/disk/p3" "${T}/disk/dev/a b" "${S}/rw-holders"
  for f in p1/loader.json p1/boot/grub/grub.cfg p2/zImage p3/initrd-dsm dev/null "dev/a b/c"; do echo x >"${T}/disk/${f}"; done
  for i in 1 2 3; do mkdir -p /mnt/p$i; mount --bind "${T}/disk/p$i" /mnt/p$i; done
  mkdir -p "${R}"; mount --bind "${R}" "${R}"; mkdir -p "${R}/dev" "${R}/usr/bin" "${R}/tmp x"; echo x >"${R}/usr/bin/arc-boot"
  mount --bind "${T}/disk/dev" "${R}/dev"; mount --bind "${T}/disk/dev/a b" "${R}/tmp x"
  for i in 1 2 3; do mkdir -p "${R}/mnt/p$i"; mount --bind "/mnt/p$i" "${R}/mnt/p$i"; done
  mount --bind "${T}/disk/p1" "${R}/mnt/p1"
  : >"${S}/mountloader"
}
files() { find "${T}/disk" -type f | wc -l; }
below() { grep -c " ${R}[ /]" /proc/self/mountinfo; }
clear_all() { grep -oE ' /mnt/[^ ]*' /proc/self/mountinfo | tac | while read -r m; do umount "$(printf '%b' "$(echo "${m}" | sed 's/\\\([0-7]\{3\}\)/\\0\1/g')")"; done; rm -rf --one-file-system "${T:?}/mnt/initrd" "${S}"; }

setup "right after a build"
OUT="$(bash "${SCRIPT}" unmountLoaderDisk now)"; RC=$?
check "succeeds" '[ ${RC} = 0 ]'
check "no file of the disk or of /dev is gone" '[ "$(files)" = 6 ]'
check "nothing is mounted any more" '! grep -q " /mnt/" /proc/self/mountinfo'
check "the unpacked root is gone" '[ ! -e "${R}" ] && [ ! -e "${S}/mountloader" ]'
clear_all

setup "a process still in there"
(cd "${R}/mnt/p1/boot" && exec sleep 60) & P=$!; sleep 0.3
OUT="$(bash "${SCRIPT}" unmountLoaderDisk now)"; RC=$?
check "fails and says why" '[ ${RC} != 0 ] && [ -n "${OUT}" ]'
check "nothing deleted" '[ "$(files)" = 6 ] && [ -f "${R}/usr/bin/arc-boot" ]'
check "the partitions stay mounted" '[ "$(grep -c " /mnt/p[123] " /proc/self/mountinfo)" = 3 ] && [ -e "${S}/mountloader" ]'
kill ${P}; wait ${P} 2>/dev/null
OUT="$(bash "${SCRIPT}" unmountLoaderDisk now)"; RC=$?
check "and succeeds once it has ended" '[ ${RC} = 0 ] && [ "$(files)" = 6 ] && [ ! -e "${R}" ]'
clear_all

setup "a job that is still at work"
sleep 60 & P=$!; : >"${S}/rw-holders/${P}"; N="$(below)"
OUT="$(bash "${SCRIPT}" unmountLoaderDisk now)"; RC=$?
check "fails and says why" '[ ${RC} != 0 ] && [ -n "${OUT}" ]'
check "nothing of it is unmounted or deleted" '[ "$(below)" = "${N}" ] && [ "$(files)" = 6 ]'
kill ${P}; wait ${P} 2>/dev/null; bash "${SCRIPT}" unmountLoaderDisk now >/dev/null
clear_all

setup "a job that cleans up a second later"
sleep 1.2 & P=$!; : >"${S}/rw-holders/${P}"
OUT="$(bash "${SCRIPT}" unmountLoaderDisk now)"; RC=$?
check "waits for it and succeeds" '[ ${RC} = 0 ] && [ "$(files)" = 6 ] && [ ! -e "${R}" ]'
clear_all
umount /run /mnt; umount "${T}"; exit ${BAD}
