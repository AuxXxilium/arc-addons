#!/usr/bin/env sh
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

PLATFORM="$(/bin/get_key_value /etc.defaults/synoinfo.conf unique | cut -d"_" -f2)"

# PAS7700 (support_dual_pool="yes") keeps everything on NVMe namespaces, five
# per drive (libsynostoragecore PlanNSLayout): n1 meta 2 GiB (shared by both
# controllers), n2 system of controller A 8 GiB, n3 system of B 8 GiB, n4 data
# of A and n5 data of B, (capacity - 18 GiB) / 2 each, whole GiB. DSM drives
# them with the nvme tool (libsynonvme), and a real PAS has dual-port drives:
# - It sizes a drive from "id-ctrl"'s tnvmcap, which a drive may leave 0 (QEMU
#   does): the layout planned from it then matches nothing and Storage Manager
#   shows 0 bytes. A 0 tnvmcap becomes the sum of all allocated namespaces, a
#   0 nvmcap (id-ns) the namespace's size.
# - It tells namespaces apart by nguid, else eui64. Where both are 0 (QEMU's
#   default) every namespace was the same one to it; such a namespace gets a
#   stable nguid made of its nsid and the drive's serial.
# - Pools and the meta namespace are attached to "the remote controller" too
#   (list-ctrl must show two). A drive with one controller gets a phantom one
#   (local cntlid + 1): attaching to it does nothing, a namespace attached to
#   no local controller counts as its (n3/n5 of a dual-port drive).
# - It makes the layout itself (create-ns, the drive needs namespace
#   management), n1 shared (NMIC 1). A drive with one controller (CMIC bit 1
#   clear) may refuse a shared namespace: it gets a private one, shared with
#   nobody either way.
# - The meta namespace is guarded with NVMe reservations and a host identifier
#   (feature 0x81). A drive without them (ONCS bit 5 clear) gets them kept per
#   boot in /tmp, with this host as the only one.
# Everything else is the real binary's answer, unchanged.
# The real binary goes to /usr/syno/bin: DSM's AppArmor profiles (e.g.
# synostgdisk's) may execute /usr/sbin/nvme and /usr/syno/bin/*, but not
# /usr/sbin/nvme.real. The wrapper uses shell builtins only, for the same
# reason. ${1}: the root to wrap it in ("" the installer, /tmpRoot DSM).
nvmeWrap() {
  NVME="${1}/usr/sbin/nvme"
  REAL="${1}/usr/syno/bin/nvme.real"
  [ -f "${1}/usr/sbin/nvme.real" ] && mv -f "${1}/usr/sbin/nvme.real" "${REAL}"
  if [ -f "${NVME}" ] && ! grep -q "arc nvme capacity" "${NVME}" 2>/dev/null; then
    mv -f "${NVME}" "${REAL}"
  fi
  [ -f "${REAL}" ] || return 0
  cat >"${NVME}" <<'EOF'
#!/bin/sh
# arc nvme capacity wrapper (epyc7003ntb): fill a tnvmcap/nvmcap left at 0,
# and answer what DSM's dual-pool namespace code asks of a second (remote)
# controller and of NVMe reservations, for a drive that has one controller
# (a phantom remote controller, local cntlid + 1, attaching to it is a no-op)
# and no reservations (ONCS bit 5 clear; this host is the only one).
REAL=/usr/syno/bin/nvme.real
case "$1" in
  id-ctrl | id-ns | resv-register | resv-acquire | resv-release | resv-report) ;;
  get-feature | set-feature | list-ctrl | attach-ns | detach-ns | create-ns | delete-ns) ;;
  *) exec "${REAL}" "$@" ;;
esac
CMD="$1"; DEV=""; NS=""; P=""; FID=""; CL=""
for A in "$@"; do
  case "${A}" in /dev/nvme*) DEV="${A#/dev/nvme}" ;; esac
  case "${P}" in -n) NS="${A}" ;; -f) FID="${A}" ;; -c) CL="${A}" ;; esac
  case "${A}" in
    --namespace-id=*) NS="${A#*=}" ;; --feature-id=*) FID="${A#*=}" ;; --controllers=*) CL="${A#*=}" ;;
  esac
  P="${A}"
done
CTRL=""
[ -n "${DEV}" ] && CTRL="nvme${DEV%%n*}"
case "${DEV}" in *n*) [ -z "${NS}" ] && NS="${DEV#*n}" ;; esac
[ -n "${CTRL}" ] && [ -c "/dev/${CTRL}" ] || exec "${REAL}" "$@"

S=/tmp/arc-nvme.${CTRL}
# nsBytes <id-ns output>: the size of the namespace it describes
nsBytes() {
  Z=0; LBADS=9
  while IFS= read -r L; do
    case "${L}" in
      "nsze "*) Z="${L##*: }" ;;
      "lbaf "*"(in use)"*) LBADS="${L#*lbads:}"; LBADS="${LBADS%% *}" ;;
    esac
  done <<EOT
$1
EOT
  echo $((Z * (1 << LBADS)))
}

case "${CMD}" in
id-ctrl | id-ns)
  OUT="$("${REAL}" "$@")"; RC=$?
  T=0; NG=""
  if [ "${RC}" -eq 0 ]; then
    if [ "${CMD}" = "id-ctrl" ]; then
      # every allocated namespace, attached here or not
      if [ -f "${S}.tnvmcap" ]; then
        read -r T <"${S}.tnvmcap"
      else
        while IFS= read -r L; do
          case "${L}" in
            "["*"]:"*)
              I="$("${REAL}" id-ns "/dev/${CTRL}" -n "$((${L##*]:}))" -f 2>/dev/null)" &&
                T=$((T + $(nsBytes "${I}"))) ;;
          esac
        done <<EOT
$("${REAL}" list-ns "/dev/${CTRL}" -a 2>/dev/null)
EOT
        [ "${T}" -gt 0 ] && printf '%s\n' "${T}" >"${S}.tnvmcap"
      fi
    else
      T=$(nsBytes "${OUT}")
      # DSM tells namespaces apart by nguid, else eui64; with both 0 (QEMU's
      # default) every namespace is the same one to it. Give such a
      # namespace an nguid of its own: "a7c" + nsid + the end of the drive's
      # serial, the same at every boot.
      ID=0
      while IFS= read -r L; do
        case "${L}" in
          "nguid "*) case "${L##*: }" in *[1-9a-f]*) ID=1 ;; esac ;;
          "eui64 "*) case "${L##*: }" in *[1-9a-f]*) ID=1 ;; esac ;;
        esac
      done <<EOT
${OUT}
EOT
      NG=""
      if [ "${ID}" = 0 ] && [ -n "${NS}" ] && [ -f "/sys/class/nvme/${CTRL}/serial" ]; then
        read -r SN <"/sys/class/nvme/${CTRL}/serial"
        while [ "${#SN}" -gt 12 ]; do SN="${SN#?}"; done
        NG="$(printf 'a7c%05x' "$((NS))")"
        while [ -n "${SN}" ] && [ "${#NG}" -lt 32 ]; do
          NG="${NG}$(printf '%02x' "'${SN%"${SN#?}"}")"; SN="${SN#?}"
        done
        while [ "${#NG}" -lt 32 ]; do NG="${NG}0"; done
      fi
    fi
  fi
  [ -n "${OUT}" ] && while IFS= read -r L; do
    case "${L}" in
      "tnvmcap "*": 0" | "nvmcap "*": 0")
        [ "${T}" -gt 0 ] && L="${L%0}${T}" ;;
      "nguid "*)
        [ -n "${NG}" ] && L="${L%%: *}: ${NG}" ;;
    esac
    printf '%s\n' "${L}"
  done <<EOT
${OUT}
EOT
  exit "${RC}"
  ;;
esac

# Controller facts, cached per boot in /tmp: oncs, cntlid, the number of
# controllers in its subsystem, the phantom's cntlid (-1: none needed), cmic.
PH=""; CMIC=""
[ -f "${S}.ctrl" ] && read -r ONCS CNTLID NCTRL PH CMIC <"${S}.ctrl"
if [ -z "${CMIC}" ]; then
  ONCS=0; CNTLID=0; NCTRL=0; CMIC=0
  "${REAL}" id-ctrl "/dev/${CTRL}" 2>/dev/null >"${S}.idctrl"
  while IFS=': ' read -r K V; do
    case "${K}" in oncs) ONCS="${V}" ;; cntlid) CNTLID="${V}" ;; cmic) CMIC="${V}" ;; esac
  done <"${S}.idctrl"
  "${REAL}" list-ctrl "/dev/${CTRL}" 2>/dev/null >"${S}.lctrl"
  while IFS= read -r L; do
    case "${L}" in "num of ctrls present: "*) NCTRL="${L##*: }" ;; esac
  done <"${S}.lctrl"
  case "${CNTLID}" in 0x*) ;; *) CNTLID="0x${CNTLID}" ;; esac
  ONCS=$((ONCS)); CNTLID=$((CNTLID)); CMIC=$((CMIC)); PH=-1
  [ "${NCTRL}" = 1 ] && PH=$(((CNTLID + 1) & 65535))
  printf '%s %s %s %s %s\n' "${ONCS}" "${CNTLID}" "${NCTRL}" "${PH}" "${CMIC}" >"${S}.ctrl"
fi

case "${CMD}" in
create-ns | delete-ns)
  if [ "${CMD}" = "create-ns" ] && [ $((CMIC & 2)) -eq 0 ]; then
    # NMIC 1 (shared) on a drive with one controller becomes 0
    N=$#; P=""
    for A in "$@"; do
      case "${P}" in -m | --nmic) case "${A}" in 1 | 0x1) A=0 ;; esac ;; esac
      case "${A}" in --nmic=1 | --nmic=0x1) A="--nmic=0" ;; esac
      set -- "$@" "${A}"; P="${A}"
    done
    shift "${N}"
  fi
  OUT="$("${REAL}" "$@")"; RC=$?
  [ -n "${OUT}" ] && printf '%s\n' "${OUT}"
  # what was kept here about a namespace that is new or gone
  if [ "${RC}" -eq 0 ]; then
    case "${CMD}:${OUT}" in
      create-ns:*"created nsid:"*) N="${OUT##*created nsid:}"; N="${N%%[!0-9]*}"; [ -n "${N}" ] && rm -f "${S}.ns${N}" "${S}.ns${N}.remote" ;;
      delete-ns:*) rm -f "${S}.ns"* ;;
    esac
  fi
  exit "${RC}"
  ;;
list-ctrl)
  OUT="$("${REAL}" "$@")"; RC=$?
  if [ "${RC}" -ne 0 ] || [ "${PH}" -lt 0 ]; then
    [ -n "${OUT}" ] && printf '%s\n' "${OUT}"
    exit "${RC}"
  fi
  # The phantom is in the subsystem, and on a namespace once attached to it,
  # or while that namespace is attached to no controller here (it is the
  # other port's, as a dual-port drive's remote namespaces are).
  N=0; IDS=""
  while IFS= read -r L; do
    case "${L}" in "["*"]:"*) IDS="${IDS} ${L##*]:}"; N=$((N + 1)) ;; esac
  done <<EOT
${OUT}
EOT
  ADD=1
  if [ -n "${NS}" ]; then
    R=""; [ -f "${S}.ns${NS}.remote" ] && read -r R <"${S}.ns${NS}.remote"
    [ -z "${R}" ] && { R=0; [ "${N}" = 0 ] && R=1; }
    [ "${R}" = 1 ] || ADD=0
  fi
  [ "${ADD}" = 1 ] && { IDS="${IDS} $(printf '%#x' "${PH}")"; N=$((N + 1)); }
  printf 'num of ctrls present: %s\n' "${N}"
  I=0
  for C in ${IDS}; do printf '[%4u]:%s\n' "${I}" "${C}"; I=$((I + 1)); done
  exit 0
  ;;
attach-ns | detach-ns)
  if [ "${PH}" -lt 0 ] || [ -z "${NS}" ] || [ -z "${CL}" ]; then exec "${REAL}" "$@"; fi
  # the phantom's part is a no-op, the rest goes to the drive
  REST=""; HIT=0; OIFS="${IFS}"; IFS=","
  for C in ${CL}; do
    if [ "$((C))" = "${PH}" ]; then HIT=1; else REST="${REST:+${REST},}${C}"; fi
  done
  IFS="${OIFS}"
  [ "${HIT}" = 0 ] && exec "${REAL}" "$@"
  R=0; [ "${CMD}" = "attach-ns" ] && R=1
  printf '%s\n' "${R}" >"${S}.ns${NS}.remote"
  [ -n "${REST}" ] && exec "${REAL}" "${CMD}" "/dev/${CTRL}" -n "${NS}" -c "${REST}"
  printf '%s: Success, nsid:%s\n' "${CMD}" "${NS}"
  exit 0
  ;;
esac

# Reservations and the host identifier (feature 0x81): the drive's own when it
# supports them, else kept here per namespace (S.nsN: key type holder gen).
[ $((ONCS & 32)) -ne 0 ] && exec "${REAL}" "$@"
case "${CMD}" in
get-feature | set-feature)
  case "$((FID))" in 129) ;; *) exec "${REAL}" "$@" ;; esac
  HID=0; [ -f "${S}.hostid" ] && read -r HID <"${S}.hostid"
  if [ "${CMD}" = "set-feature" ]; then
    # the host identifier comes on stdin (-l 8): 8 bytes, little endian
    IFS= read -r D || true
    HID=0; I=0
    while [ "${I}" -lt 8 ] && [ -n "${D}" ]; do
      C="${D%"${D#?}"}"; D="${D#?}"
      HID=$((HID | ($(printf '%d' "'${C}") << (I * 8))))
      I=$((I + 1))
    done
    printf '%s\n' "${HID}" >"${S}.hostid"
    printf 'set-feature:0x81 (Host Identifier), value:0x00000000, cdw12:00000000, save:0\n'
  else
    printf 'get-feature:0x81 (Host Identifier), Current value:00000000\n'
    printf '\tHost Identifier (HOSTID):  %s\n' "$(printf '%u' "${HID}")"
  fi
  exit 0
  ;;
esac
[ -n "${NS}" ] || exec "${REAL}" "$@"
F="${S}.ns${NS}"
KEY=0; TYPE=0; HOLD=0; GEN=0
[ -f "${F}" ] && read -r KEY TYPE HOLD GEN <"${F}"
CRKEY=0; NRKEY=0; PRKEY=0; RTYPE=0; ACT=0; IEKEY=0; P=""
for A in "$@"; do
  case "${P}" in
    -c) CRKEY="${A}" ;; -k) NRKEY="${A}" ;; -p) PRKEY="${A}" ;; -t) RTYPE="${A}" ;;
    -r | -a) ACT="${A}" ;;
  esac
  case "${A}" in
    --crkey=*) CRKEY="${A#*=}" ;; --nrkey=*) NRKEY="${A#*=}" ;; --prkey=*) PRKEY="${A#*=}" ;;
    --rtype=*) RTYPE="${A#*=}" ;; --rrega=* | --racqa=* | --rrela=*) ACT="${A#*=}" ;;
    --iekey | -i) IEKEY=1 ;;
  esac
  P="${A}"
done
conflict() {
  echo "NVMe status: RESERVATION_CONFLICT: The command was aborted due to a conflict with a reservation held on the accessed namespace(0x83)"
  exit 22
}
save() { printf '%s %s %s %s\n' "${KEY}" "${TYPE}" "${HOLD}" "${GEN}" >"${F}"; }
case "${CMD}" in
resv-register)
  case "${ACT}" in
    0) [ "${KEY}" != 0 ] && [ "${KEY}" != "${NRKEY}" ] && [ "${IEKEY}" = 0 ] && conflict
       KEY="${NRKEY}" ;;
    1) [ "${IEKEY}" = 0 ] && [ "${KEY}" != "${CRKEY}" ] && conflict
       KEY=0; TYPE=0; HOLD=0 ;;
    2) [ "${KEY}" = 0 ] && conflict
       [ "${IEKEY}" = 0 ] && [ "${KEY}" != "${CRKEY}" ] && conflict
       KEY="${NRKEY}" ;;
    *) exec "${REAL}" "$@" ;;
  esac
  GEN=$((GEN + 1)); save
  echo "NVME Reservation  success"
  ;;
resv-acquire)
  { [ "${KEY}" = 0 ] || [ "${KEY}" != "${CRKEY}" ]; } && conflict
  case "${ACT}" in
    0) [ "${HOLD}" = 1 ] && [ "${TYPE}" != "${RTYPE}" ] && conflict ;;
    1 | 2) GEN=$((GEN + 1)) ;;
    *) exec "${REAL}" "$@" ;;
  esac
  HOLD=1; TYPE="${RTYPE}"; save
  echo "NVME Reservation Acquire success"
  ;;
resv-release)
  { [ "${KEY}" = 0 ] || [ "${KEY}" != "${CRKEY}" ]; } && conflict
  case "${ACT}" in
    0) if [ "${HOLD}" = 1 ]; then
         [ "${TYPE}" != "${RTYPE}" ] && { echo "NVMe status: INVALID_FIELD: A reserved coded value or an unsupported value in a defined field(0x4002)"; exit 22; }
         HOLD=0; TYPE=0
       fi ;;
    1) KEY=0; TYPE=0; HOLD=0; GEN=$((GEN + 1)) ;;
    *) exec "${REAL}" "$@" ;;
  esac
  save
  echo "NVME Reservation Release success"
  ;;
resv-report)
  HID=0; [ -f "${S}.hostid" ] && read -r HID <"${S}.hostid"
  N=0; [ "${KEY}" != 0 ] && N=1
  RT=0; [ "${HOLD}" = 1 ] && RT="${TYPE}"
  printf '{\n  "gen" : %s,\n  "rtype" : %s,\n  "regctl" : %s,\n  "ptpls" : 0,\n  "regctls" : [' "${GEN}" "${RT}" "${N}"
  if [ "${N}" = 1 ]; then
    printf '\n    {\n      "cntlid" : %s,\n      "rcsts" : %s,\n      "hostid" : %s,\n      "rkey" : %s\n    }\n  ' \
      "${CNTLID}" "${HOLD}" "$(printf '%u' "${HID}")" "$(printf '%u' "${KEY}")"
  fi
  printf ']\n}\n'
  ;;
esac
exit 0
EOF
  chmod 755 "${NVME}"
}

if [ "${1}" = "early" ]; then
  echo "Installing addon misc - ${1}"

  # [CREATE][failed] Raidtool initsys
  SO_FILE="/usr/syno/bin/scemd"
  [ ! -f "${SO_FILE}.bak" ] && cp -pf "${SO_FILE}" "${SO_FILE}.bak"
  cp -pf "${SO_FILE}" "${SO_FILE}.tmp"
  xxd -c "$(xxd -p "${SO_FILE}.tmp" 2>/dev/null | wc -c)" -p "${SO_FILE}.tmp" 2>/dev/null \
    | sed "s/2d6520302e39/2d6520312e32/" \
    | xxd -r -p >"${SO_FILE}.new" 2>/dev/null
  ORIG_SIZE="$(wc -c <"${SO_FILE}.tmp" 2>/dev/null)"
  NEW_SIZE="$(wc -c <"${SO_FILE}.new" 2>/dev/null)"
  if [ -n "${NEW_SIZE}" ] && [ "${NEW_SIZE}" = "${ORIG_SIZE}" ]; then
    # Write in place (not mv) so the existing inode/mode (incl. exec bit) is kept -
    # mv would replace it with .new's fresh, umask-based mode and drop +x.
    cat "${SO_FILE}.new" >"${SO_FILE}"
  else
    echo "WARNING: scemd patch produced unexpected output (size ${NEW_SIZE:-0} vs ${ORIG_SIZE:-0}), leaving file untouched"
  fi
  rm -f "${SO_FILE}.new"
  rm -f "${SO_FILE}.tmp"

  if echo "epyc7003ntb" | grep -wq "${PLATFORM}"; then
    # for epyc7003ntb console error "sh: invalid number 'Read error'"
    sed -i 's/^main "\$@"$/# main "\$@"/' "/usr/syno/sbin/i2c_hb_checker.sh" 2>/dev/null || true
    sed -i -E 's/169\.254\.4\.(1|2)/127.0.0.1/g; s/ --interface ntb_eth[0-9]{1,2}//g; s/check_ntb_connection$/exit 0 # check_ntb_connection/' /usr/syno/share/clusterInstall.sh || true
    # A clean install lays out the drives' NVMe namespaces (installer.sh -n,
    # "synostgcore --init-ns") only when both controllers are in junior. One
    # controller never is: without it a drive that is not laid out yet (any
    # new drive, one namespace) has no system namespace and the install fails
    # ("No disk to create system", error_mkfs). Do it on a clean install when
    # no drive is laid out yet: --init-ns deletes and makes every namespace
    # again, also those of drives that are laid out already.
    F="/usr/syno/sbin/installer.sh"
    if [ -f "${F}" ] && ! grep -q "arc: one controller" "${F}"; then
      sed -i '/# For FSDN Namespace root, we need to prepare namespace before create raid/i\	[ "${DO_CLEAN_ALL}" = yes ] \&\& [ "${DO_PREPARE_NAMESPACE}" != yes ] \&\& [ -z "${InstallableDisks}" ] \&\& DoOrExit CREATE_NS /usr/syno/bin/synostgcore --init-ns # arc: one controller lays out its namespaces itself' "${F}"
    fi

    # synomulticontroller is a symlink to scemd (the multicall HA/NTB daemon binary).
    # On a single-node redpill box there's no real NTB peer, so the genuine binary
    # blocks scemd's apply-lock/HA identity checks (--up_lock_ctrl, --location, etc.)
    # waiting on a peer that will never answer, which stalls synoconfstored/nginx
    # and leaves the WebUI unreachable even though the DSM install itself completed.
    # Replace it with a shim that always reports "no peer, degraded, lock granted".
    SMC="/usr/syno/bin/synomulticontroller"
    # Must rm the symlink first, not overwrite through it - it points at the real
    # scemd daemon binary, and writing through the link would corrupt scemd itself.
    if [ -e "${SMC}" ]; then
      rm -f "${SMC}"
      cat >"${SMC}" <<'EOF'
#!/bin/sh
# Single-node synomulticontroller shim (epyc7003ntb, no NTB peer).
for a in "$@"; do
  case "${a}" in
    --location)            echo "location:0"; exit 0 ;;
    --check_chassis_match) echo "Chassis match"; exit 0 ;;
    --is_remote_power_on)  exit 1 ;;
    --ntb_heartbeat_check) echo "Current link is down"; exit 1 ;;
    --link_status)         echo "link down"; exit 1 ;;
  esac
done
# Lock/apply calls etc: no peer to coordinate with, treat as success.
exit 0
EOF
      chmod +x "${SMC}"
    fi
    # The installer lays out and checks the drives' namespaces too.
    nvmeWrap ""
  fi

elif [ "${1}" = "patches" ]; then
  # getty
  for I in $(cat /proc/cmdline 2>/dev/null | grep -Eo 'getty=[^ ]+' | sed 's/getty=//'); do
    TTYN="$(echo "${I}" | cut -d',' -f1)"
    BAUD="$(echo "${I}" | cut -d',' -f2 | cut -d'n' -f1)"
    echo "ttyS0 ttyS1 ttyS2" | grep -wq "${TTYN}" && continue
    if [ -n "${TTYN}" ] && [ -e "/dev/${TTYN}" ]; then
      echo "Starting getty on ${TTYN}"
      if [ -n "${BAUD}" ]; then
        /usr/sbin/getty -L "${TTYN}" "${BAUD}" linux &
      else
        /usr/sbin/getty -L "${TTYN}" linux &
      fi
    fi
  done

  # network
  if grep -Eq '(^| )network\.[0-9a-fA-F:]{12,17}=' /proc/cmdline; then
    for I in $(tr ' ' '\n' </proc/cmdline | grep -E '^network\.[0-9a-fA-F:]{12,17}='); do
      MACR="$(echo "${I}" | cut -d. -f2 | cut -d= -f1 | sed 's/://g; s/.*/\L&/')"
      IPRS="$(echo "${I}" | cut -d= -f2)"
      for F in $(LC_ALL=C printf '%s\n' /sys/class/net/eth* | sort -V); do
        [ ! -e "${F}" ] && continue
        ETH="$(basename "${F}")"
        MACX=$(cat "/sys/class/net/${ETH}/address" 2>/dev/null | sed 's/://g; s/.*/\L&/')
        if [ "${MACR}" = "${MACX}" ]; then
          echo "Setting IP for ${ETH} to ${IPRS}"
          F="/etc/sysconfig/network-scripts/ifcfg-${ETH}"
          BRIDGE=$(/bin/get_key_value "${F}" "BRIDGE")
          [ -n "${BRIDGE}" ] && F="/etc/sysconfig/network-scripts/ifcfg-${BRIDGE}"
          /bin/set_key_value "${F}" "BOOTPROTO" "static"
          /bin/set_key_value "${F}" "ONBOOT" "yes"
          /bin/set_key_value "${F}" "IPADDR" "$(echo "${IPRS}" | cut -d/ -f1)"
          /bin/set_key_value "${F}" "NETMASK" "$(echo "${IPRS}" | cut -d/ -f2)"
          /bin/set_key_value "${F}" "GATEWAY" "$(echo "${IPRS}" | cut -d/ -f3)"
          /etc/rc.network restart ${ETH} >/dev/null 2>&1
          [ -n "$(echo "${IPRS}" | cut -d/ -f4)" ] && /etc/rc.network_routing "$(echo "${IPRS}" | cut -d/ -f4)" &
        fi
      done
    done
  fi

elif [ "${1}" = "rcExit" ]; then
  echo "Installing addon misc - ${1}"

  # enable telnet
  sed -i 's/^root:x:0:0/root::0:0/' /etc/passwd
  inetd

  # invalid_disks
  # SH_FILE="/usr/syno/share/get_hcl_invalid_disks.sh"
  # [ -f "${SH_FILE}" ] && cp -pf "${SH_FILE}" "${SH_FILE}.bak" && printf '#!/bin/sh\nexit 0\n' >"${SH_FILE}"
  while true; do
    [ ! -f "/tmp/installable_check_pass" ] && touch "/tmp/installable_check_pass"
    sleep 1
  done & # using a while loop in case DSM is running in a VM

  # error message
  while true; do
    if [ ! -b /dev/synoboot ] || [ ! -b /dev/synoboot1 ] || [ ! -b /dev/synoboot2 ] || [ ! -b /dev/synoboot3 ]; then
      if [ ! -f /usr/syno/web/main.js.bak ]; then
        cp -f /usr/syno/web/main.js /usr/syno/web/main.js.bak
        sed -i 's/c("welcome","desc_install")/"Error: Boot disk mounting failed. Please change the USB port of the boot disk and refresh the page."/' /usr/syno/web/main.js 2>/dev/null
      fi
    else
      if [ -f /usr/syno/web/main.js.bak ]; then
        mv -f /usr/syno/web/main.js.bak /usr/syno/web/main.js
      fi
    fi
    sleep 1
  done &

  # The installer's httpd serves "/" from index.html (I:index.html in
  # /usr/syno/web/httpd.conf). DSM Enterprise for PAS7700 ships the Web
  # Assistant only as web_index.html, so "/" fell through to the 404 page, which
  # redirects back to "/": the installer never opened.
  if [ ! -e /usr/syno/web/index.html ] && [ -f /usr/syno/web/web_index.html ]; then
    ln -sf web_index.html /usr/syno/web/index.html
  fi

  # for epyc7003ntb web error
  if echo "epyc7003ntb" | grep -wq "${PLATFORM}"; then
    sed -i 's/check_ntb_connection$/exit 0 # check_ntb_connection/' "/usr/syno/share/clusterInstall.sh" 2>/dev/null || true
  fi

  # disable DisabledPortDisks
  sed -i 's/^DisabledPortDisks=.*$/DisabledPortDisks=""/' /usr/syno/web/webman/get_state.cgi 2>/dev/null

  # reboot
  sed -i 's/reboot$/reboot -f/' /usr/syno/web/webman/reboot.cgi 2>/dev/null

  # recovery
  if grep -wq "recovery" /proc/cmdline 2>/dev/null && [ -x /usr/syno/web/webman/recovery.cgi ]; then
    /usr/syno/web/webman/recovery.cgi
  fi

elif [ "${1}" = "jrExit" ]; then
  echo "Installing addon misc - ${1}"

  /usr/bin/wol.sh 2>/dev/null || true

elif [ "${1}" = "late" ]; then
  echo "Installing addon misc - ${1}"
  mkdir -vp /tmpRoot/usr/arc/addons
  # cp -pf "${0}" "/tmpRoot/usr/arc/addons/"

  echo "Killing ttyd dufs..."
  /usr/bin/killall ttyd 2>/dev/null || true
  /usr/bin/killall dufs 2>/dev/null || true

  # cp -pf /usr/sbin/ttyd /tmpRoot/usr/sbin/ttyd
  # cp -pf /usr/sbin/dufs /tmpRoot/usr/sbin/dufs

  # ethtool
  [ ! -f "/tmpRoot/usr/bin/ethtool" ] && cp -pf /usr/bin/ethtool /tmpRoot/usr/bin/ethtool

  # synoinfo.conf
  cp -vpf "/addons/synoinfo.conf" "/tmpRoot/usr/arc/addons/synoinfo.conf"
  for KEY in $(cat "/addons/synoinfo.conf" 2>/dev/null | cut -d= -f1); do
    [ -z "${KEY}" ] && continue
    VALUE="$(/bin/get_key_value /addons/synoinfo.conf "${KEY}")"
    echo "Setting ${KEY} to ${VALUE}"
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "${KEY}" "${VALUE}"; done
  done

  # PAS7700 (epyc7003ntb) as a single controller.
  if echo "epyc7003ntb" | grep -wq "${PLATFORM}"; then
    # The installed DSM is one controller of an FSDN pair whose AA cluster
    # stack needs a hardware UUID: SLIBGetSerialNumber(), which on FSDN is the
    # chassis serial that RecordChassisSn.sh stores in
    # /tmp/syno-chassis-serial-number from "synomulticontroller
    # --chassis_sn_get". That reads the chassis EEPROM over I2C, which is not
    # there, so the UUID was empty: synoaa-init, the distributed lock server
    # and everything waiting on an AA lock (nginx among them) never came up.
    # Wrap synomulticontroller so the chassis answers with a serial that
    # belongs to this controller; everything else goes to the real binary.
    # libhwcontrol's SYNOCheckControllerMatchChassis() pairs characters 5-7
    # of the controller serial with those of the chassis serial (R6R-QVR,
    # S4R-S2R, WAR-W8R, WJR-WRR, Y8R-WTR); without a pair AA boots the
    # controller as standby ("bad_hardware") and it never brings up its
    # network. The chassis serial is the controller's with its pair's code.
    SMC="/tmpRoot/usr/syno/bin/synomulticontroller"
    if [ -f "${SMC}" ] && ! grep -q "arc single-controller" "${SMC}" 2>/dev/null; then
      mv -f "${SMC}" "${SMC}.real"
    fi
    cat >"${SMC}" <<'EOF'
#!/bin/sh
# arc single-controller wrapper (epyc7003ntb): no chassis EEPROM, no peer.
SN="$(cat /proc/sys/kernel/syno_serial 2>/dev/null)"
case "$(echo "${SN}" | cut -c5-7)" in
  R6R) C=QVR ;; S4R) C=S2R ;; WAR) C=W8R ;; WJR) C=WRR ;; Y8R) C=WTR ;;
  *) C="$(echo "${SN}" | cut -c5-7)" ;;
esac
CSN="$(echo "${SN}" | cut -c1-4)${C}$(echo "${SN}" | cut -c8-)"
for A in "$@"; do
  case "${A}" in
    --chassis_sn_get)      echo "Chassis Serial Number:${CSN}"; exit 0 ;;
    --check_chassis_match) echo "Controller match this chassis"; exit 0 ;;
  esac
done
exec /usr/syno/bin/synomulticontroller.real "$@"
EOF
    chmod 755 "${SMC}"

    # The controllers talk over NTB as ntb_eth0 (169.254.4.1 controller A,
    # .2 controller B), and DSM Enterprise binds its own services to that
    # address: the session pool's Redis ("bind 127.0.0.1 169.254.4.1"), which
    # synocgid needs to create a session - without it the setup wizard and
    # every sign-in fail. With no NTB there is no ntb_eth0: make one, as a
    # veth pair that never leaves this box (a VLAN on the LAN would put
    # 169.254.4.x on the wire and clash with a second box).
    cat >"/tmpRoot/usr/sbin/arc-ntb-eth0.sh" <<'EOF'
#!/bin/sh
# arc single-controller ntb_eth0 (epyc7003ntb)
IP=169.254.4.1
grep -q '"is_controller0":false' /usr/syno/etc/synoaa/conf/hardware_info 2>/dev/null && IP=169.254.4.2
if ! /sbin/ip link show ntb_eth0 >/dev/null 2>&1; then
  /sbin/modprobe veth 2>/dev/null
  /sbin/ip link add ntb_eth0 type veth peer name ntb_peer0
fi
/sbin/ip addr show ntb_eth0 | grep -q "inet ${IP}/" || /sbin/ip addr add "${IP}/24" dev ntb_eth0
/sbin/ip link set ntb_peer0 up
/sbin/ip link set ntb_eth0 up
exit 0
EOF
    chmod 755 "/tmpRoot/usr/sbin/arc-ntb-eth0.sh"
    cat >"/tmpRoot/usr/lib/systemd/system/arc-ntb-eth0.service" <<'EOF'
[Unit]
Description=arc single-controller ntb_eth0
DefaultDependencies=no
After=syno-kernel-modules-load.service
Before=synoconfstoreeventd.service synoconfstored.service synoaa-init.service synocgid-fsdn-session-redis.service sysinit.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/arc-ntb-eth0.sh

[Install]
WantedBy=sysinit.target
EOF
    mkdir -p "/tmpRoot/usr/lib/systemd/system/sysinit.target.wants"
    ln -sf /usr/lib/systemd/system/arc-ntb-eth0.service "/tmpRoot/usr/lib/systemd/system/sysinit.target.wants/arc-ntb-eth0.service"

    # DSM's namespace, reservation and remote-controller calls, see nvmeWrap.
    nvmeWrap /tmpRoot

    # Classic storage: support_dual_pool "no" and partition_curr_version "9"
    # in Arc's synoinfo, for SATA, SAS/HBA and plain NVMe drives. The system
    # then sits on every drive, as on any other DSM. libsynostoragecore lets a
    # drive join the system RAID only when it is an NVMe system namespace
    # (SYNOStgCorePartitionCanJoinSystem is SYNOStgCoreNSIsSysNS), so a pool
    # on drives that already hold md0 wipes their partitions and fails
    # ("Failed to create system partition"). And IsModelNeedDiskJoinSystem
    # says no on a model with support_all_disks_system, so a new or
    # replacement drive got its system partitions but never joined md0/md1
    # (synostg_system_monitor joins only drives in the dual-pool layout).
    # An expansion or migration first builds a "raid meta" RAID 1 from
    # partition 1 of the members, which is md0 here, so it never started;
    # the shim makes no raid meta and keeps the reshape backup file in
    # /var/lib/space/arc_raid_bkp instead, linked as
    # /run/space/raid_meta/md_arc so the boot assembly finds it after a
    # crash during a reshape.
    # libarc_canjoin.so (src/) answers all of these as any other DSM while dual pool
    # is off and keeps DSM's own answers while it is on. It is preloaded, so
    # it needs no offsets and DSM's files stay as they are.
    PRELOAD="/tmpRoot/etc/ld.so.preload"
    CANJOIN="/usr/lib/libarc_canjoin.so"
    if [ "$(/bin/get_key_value /tmpRoot/etc.defaults/synoinfo.conf support_dual_pool)" = "no" ] && [ -f "${CANJOIN}" ]; then
      cp -pf "${CANJOIN}" "/tmpRoot${CANJOIN}"
      chmod 755 "/tmpRoot${CANJOIN}"
      grep -qx "${CANJOIN}" "${PRELOAD}" 2>/dev/null || echo "${CANJOIN}" >>"${PRELOAD}"
    elif [ -f "${PRELOAD}" ]; then
      sed -i "\|^${CANJOIN}\$|d" "${PRELOAD}"
      [ -s "${PRELOAD}" ] || rm -f "${PRELOAD}"
    fi
  fi

  # pci.ids
  mkdir -vp /tmpRoot/usr/local/share
  cp -vpf /usr/local/share/pci.ids.gz /tmpRoot/usr/local/share/pci.ids.gz

  # CPU performance scaling
  mount -t sysfs sysfs /sys
  modprobe acpi-cpufreq
  CPUFREQ=$(ls -l /sys/devices/system/cpu/cpufreq/*/* 2>/dev/null | wc -l)
  if [ -f /tmpRoot/usr/lib/modules-load.d/70-cpufreq-kernel.conf ]; then
    if [ ${CPUFREQ} -eq 0 ]; then
      echo "CPU does NOT support CPU Performance Scaling, disabling"
      sed -i 's/^acpi-cpufreq/# acpi-cpufreq/g' /tmpRoot/usr/lib/modules-load.d/70-cpufreq-kernel.conf
    else
      echo "CPU supports CPU Performance Scaling, enabling"
      sed -i 's/^# acpi-cpufreq/acpi-cpufreq/g' /tmpRoot/usr/lib/modules-load.d/70-cpufreq-kernel.conf
      cp -vpf /usr/lib/modules/cpufreq_* /tmpRoot/usr/lib/modules/
    fi
  fi
  # Unloaded only when it made no policy: DSM loads it again, and the 5.10
  # kernels' thermal exit path removes only the policy CPU's QoS request, so
  # unloading a policy that spans several CPUs (shared _PSD, e.g. Mac Pro 6,1)
  # warns per CPU and leaves the others' requests on the freed policy.
  [ ${CPUFREQ} -eq 0 ] && modprobe -r acpi-cpufreq || true
  umount /sys

  # crypto-kernel
  if [ -f /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf ]; then
    # crc32c-intel
    if grep flags /proc/cpuinfo 2>/dev/null | grep -wq sse4_2; then
      echo "CPU Supports SSE4.2, crc32c-intel should load"
      sed -i 's/^# crc32c-intel/crc32c-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    else
      echo "CPU does NOT support SSE4.2, crc32c-intel will not load, disabling"
      sed -i 's/^crc32c-intel/# crc32c-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    fi

    # aesni-intel
    if grep flags /proc/cpuinfo 2>/dev/null | grep -wq aes; then
      echo "CPU Supports AES, aesni-intel should load"
      for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_aesni_intel" "yes"; done
      sed -i 's/^# aesni-intel/aesni-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    else
      echo "CPU does NOT support AES, aesni-intel will not load, disabling"
      for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_aesni_intel" "no"; done
      sed -i 's/^aesni-intel/# aesni-intel/g' /tmpRoot/usr/lib/modules-load.d/70-crypto-kernel.conf
    fi
  fi

  # Nvidia GPU
  if grep -iq 10de /proc/bus/pci/devices 2>/dev/null; then
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_nvidia_gpu" "yes"; done
    [ -f /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf ] && sed -i 's/^# nvidia/nvidia/g' /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf
  else
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_nvidia_gpu" "no"; done
    [ -f /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf ] && sed -i 's/^nvidia/# nvidia/g' /tmpRoot/usr/lib/modules-load.d/70-syno-nvidia-gpu.conf
  fi

  # AMD GPU
  AMDGPU_KO=""
  for K in "/tmpRoot/usr/lib/modules/amdgpu.ko" "/usr/lib/modules/amdgpu.ko"; do
    [ -z "${AMDGPU_KO}" ] && [ -f "${K}" ] && AMDGPU_KO="${K}"
  done

  AMDGPU_DEV=""
  if [ -n "${AMDGPU_KO}" ]; then
    AMDGPU_ALIAS="$(modinfo -F alias "${AMDGPU_KO}" 2>/dev/null)"
    if [ -n "${AMDGPU_ALIAS}" ]; then
      for E in $(lspci -n 2>/dev/null \
        | grep -E ' 03[0-9a-fA-F]{2}: 1002:[0-9a-fA-F]{4}' \
        | awk '{print $2 $3}' | tr -d ':' | tr 'A-F' 'a-f'); do
        CLASS="$(echo "${E}" | cut -c1-4)"
        DEV="$(echo "${E}" | cut -c9-12)"
        if echo "${AMDGPU_ALIAS}" | grep -qi "pci:v00001002d0000${DEV}sv"; then
          AMDGPU_DEV="${DEV}"
          break
        fi
        if echo "${AMDGPU_ALIAS}" | grep -qi "pci:v00001002d[*]sv[*]sd[*]bc$(echo "${CLASS}" | cut -c1-2)sc$(echo "${CLASS}" | cut -c3-4)"; then
          AMDGPU_DEV="${DEV}"
          break
        fi
        echo "amdgpu has no alias matching 1002:${DEV}, not forcing a load"
      done
    fi
  fi

  if [ -n "${AMDGPU_DEV}" ]; then
    echo "AMD GPU 1002:${AMDGPU_DEV} detected, forcing amdgpu to load"
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_amd_gpu" "yes"; done
    mkdir -vp /tmpRoot/usr/lib/modules-load.d
    echo "amdgpu" >/tmpRoot/usr/lib/modules-load.d/70-syno-amdgpu-gpu.conf
  else
    for F in "/tmpRoot/etc/synoinfo.conf" "/tmpRoot/etc.defaults/synoinfo.conf"; do /bin/set_key_value "${F}" "support_amd_gpu" "no"; done
    [ -f /tmpRoot/usr/lib/modules-load.d/70-syno-amdgpu-gpu.conf ] && rm -f /tmpRoot/usr/lib/modules-load.d/70-syno-amdgpu-gpu.conf
  fi

  # sdcard
  [ ! -f /tmpRoot/usr/lib/udev/script/sdcard.sh.bak ] && cp -vpf /tmpRoot/usr/lib/udev/script/sdcard.sh /tmpRoot/usr/lib/udev/script/sdcard.sh.bak
  printf '#!/bin/sh\nexit 0\n' >/tmpRoot/usr/lib/udev/script/sdcard.sh

  # beep
  cp -vpf /usr/bin/beep /tmpRoot/usr/bin/beep

  # san
  cp -vpdf /usr/lib/libubsan.so* /tmpRoot/usr/lib/

  # arc
  cp -vpf /usr/bin/loader-reboot.sh /tmpRoot/usr/bin/loader-reboot.sh
  cp -vpf /usr/bin/grub-editenv /tmpRoot/usr/bin/grub-editenv
  cp -vpf /usr/bin/jq /tmpRoot/usr/bin/jq

  # SynoInitEth syno-oob-check-status syno_update_disk_logs syno-nic-supported-check syno-switch-check
  mkdir -vp /tmpRoot/usr/lib/systemd/system
  rm -f /tmpRoot/usr/lib/modules-load.d/70-network*.conf
  sed -i 's|^ExecStart=/|ExecStart=-/|g' /tmpRoot/usr/lib/systemd/system/systemd-modules-load.service 2>/dev/null
  sed -i 's|ExecStart=.*|ExecStart=/bin/true|g' /tmpRoot/usr/lib/systemd/system/SynoInitEth.service 2>/dev/null
  sed -i 's|ExecStart=.*|ExecStart=/bin/true|g' /tmpRoot/usr/lib/systemd/system/syno-oob-check-status.service 2>/dev/null
  sed -i 's|ExecStart=.*|ExecStart=/bin/true|g' /tmpRoot/usr/lib/systemd/system/syno_update_disk_logs.service 2>/dev/null

  # numanod (NUMA Node Optimization Daemon) is made for SA6400's four NUMA
  # nodes: with one it exits at once ("numa node should not < 2"), with two
  # or three it fails reading the masks of nodes 2 and 3 (IndexError). With
  # Restart=always, and restarted by 50-md-numanod.rules on every md change,
  # it then hits the start limit and stays "failed". Skip it by condition
  # where node3 is missing (no start, no restart, no failure); machines with
  # four or more nodes are unchanged. A drop-in in /etc, Synology's unit
  # stays untouched; written before DSM's systemd starts, so no
  # daemon-reload is needed.
  if [ -f /tmpRoot/usr/lib/systemd/system/numanod.service ]; then
    mkdir -p /tmpRoot/etc/systemd/system/numanod.service.d
    {
      echo "# arc misc addon: numanod needs four NUMA nodes"
      echo "[Unit]"
      echo "ConditionPathExists=/sys/devices/system/node/node3"
    } >/tmpRoot/etc/systemd/system/numanod.service.d/arc-numa.conf
  fi

  # getty
  for I in $(cat /proc/cmdline 2>/dev/null | grep -Eo 'getty=[^ ]+' | sed 's/getty=//'); do
    TTYN="$(echo "${I}" | cut -d',' -f1)"
    BAUD="$(echo "${I}" | cut -d',' -f2 | cut -d'n' -f1)"
    echo "ttyS0 ttyS1 ttyS2" | grep -wq "${TTYN}" && continue

    mkdir -vp /tmpRoot/usr/lib/systemd/system/getty.target.wants
    if [ -n "${TTYN}" ] && [ -e "/dev/${TTYN}" ]; then
      echo "Make getty\@${TTYN}.service"
      cp -vpf /tmpRoot/usr/lib/systemd/system/serial-getty\@.service /tmpRoot/usr/lib/systemd/system/getty\@${TTYN}.service
      sed -i "s|^ExecStart=.*|ExecStart=/sbin/agetty %I ${BAUD:-115200} linux|" /tmpRoot/usr/lib/systemd/system/getty\@${TTYN}.service
      mkdir -vp /tmpRoot/usr/lib/systemd/system/getty.target.wants
      ln -vsf /usr/lib/systemd/system/getty\@${TTYN}.service /tmpRoot/usr/lib/systemd/system/getty.target.wants/getty\@${TTYN}.service
    fi
  done

  # cleanup
  [ -f /tmpRoot/usr/sbin/arccontrol.sh ] && rm -f /tmpRoot/usr/sbin/arccontrol.sh 2>/dev/null
  [ -f /tmpRoot/usr/lib/systemd/system/arccontrol.service ] && rm -f /tmpRoot/usr/lib/systemd/system/arccontrol.service 2>/dev/null

  # arc-misc
  cp -vpf /usr/bin/arc-misc.sh /tmpRoot/usr/bin/arc-misc.sh

  DEST="/tmpRoot/usr/lib/systemd/system/arc-misc.service"
  {
    echo "[Unit]"
    echo "Description=arc-misc daemon"
    echo "After=multi-user.target"
    echo "After=scemd.service rc-network.service"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "RemainAfterExit=yes"
    echo "ExecStart=/usr/bin/arc-misc.sh"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } >"${DEST}"

  mkdir -vp /tmpRoot/usr/lib/systemd/system/multi-user.target.wants
  ln -vsf /usr/lib/systemd/system/arc-misc.service /tmpRoot/usr/lib/systemd/system/multi-user.target.wants/arc-misc.service

  # arc-once
  cp -vpf /usr/bin/arc-once.sh /tmpRoot/usr/bin/arc-once.sh

  DEST="/tmpRoot/usr/lib/systemd/system/arc-once.service"
  {
    echo "[Unit]"
    echo "Description=arc-once daemon"
    echo "After=multi-user.target"
    echo "After=scemd.service rc-network.service"
    echo "After=synoscgi.service nginx.service syno-mkcert.service"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "RemainAfterExit=yes"
    echo "ExecStart=/usr/bin/arc-once.sh"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } >"${DEST}"

  mkdir -vp /tmpRoot/usr/lib/systemd/system/multi-user.target.wants
  ln -vsf /usr/lib/systemd/system/arc-once.service /tmpRoot/usr/lib/systemd/system/multi-user.target.wants/arc-once.service

  # wol
  cp -pf /usr/bin/wol.sh /tmpRoot/usr/bin/wol.sh

  DEST="/tmpRoot/usr/lib/systemd/system/wol.service"
  {
    echo "[Unit]"
    echo "Description=Force WOL on ethN"
    echo "After=multi-user.target"
    echo
    echo "[Service]"
    echo "Type=oneshot"
    echo "RemainAfterExit=yes"
    echo "ExecStart=/usr/bin/wol.sh"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } >"${DEST}"

  mkdir -p /tmpRoot/usr/lib/systemd/system/multi-user.target.wants
  ln -vsf /usr/lib/systemd/system/wol.service /tmpRoot/usr/lib/systemd/system/multi-user.target.wants/wol.service
fi