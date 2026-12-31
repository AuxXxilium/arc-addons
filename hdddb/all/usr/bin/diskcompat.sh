#!/usr/bin/env bash
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#
# Makes DSM accept every attached drive.
#
# hdddb patches the persistent layer: synoinfo.conf and the
# /var/lib/disk-compatibility/*.db files. That alone is not enough, because
# synostoraged evaluates each disk at boot and caches the verdict under
# /run/synostorage/disks/<dev>/. A disk it has already flagged keeps showing as
# unverified/incompatible in Storage Manager no matter what the db says.
#
# This patches both layers, then refreshes the runtime state so the change
# applies without a reboot. Part of the hdddb addon: hdddb.service runs it
# after hdddb.sh, whether that succeeded or not.
#
# DSM checks a drive once, when it takes it up. One that comes later than that
# run is not in the db yet and stays unverified until the next boot, with every
# pool on it at risk. So hdddb-disks.path watches ${RUNTIME_ROOT}, where DSM
# makes a directory for each drive it takes up, and starts this with --new. So
# does DSM's own check at the end of every boot, which has the last word: it
# comes after hdddb.service, whether that got to every drive or not.

GKV=$([ -x "/usr/syno/bin/synogetkeyvalue" ] && echo "/usr/syno/bin/synogetkeyvalue" || echo "/bin/get_key_value")
SKV=$([ -x "/usr/syno/bin/synosetkeyvalue" ] && echo "/usr/syno/bin/synosetkeyvalue" || echo "/bin/set_key_value")

RUNTIME_ROOT="/run/synostorage/disks"
LATER=""
POOL_FILES="/run/space/pool_compatibility /run/space/pool_compatibility_legacy /var/lib/space/pool_compatibility /var/lib/space/pool_compatibility_legacy"
POOL_BAD="(^|=)(acceptable|note|at_risk|at_risk_high|not_support|unsupported|critical)[[:space:]]*$"
LOCK_RUNTIME="${DISKCOMPAT_LOCK:-0}"

_log() {
  echo "diskcompat: ${*}"
}

# What DSM made of each drive, one line per drive. A pulled drive keeps its
# directory, but not its device. Storage Manager shows compatibility_action's
# verdict (disk_status, on DSM 7.2 ui_compatibility) before compatibility's, and
# any sys_not_support, so "support" is only what all of them say.
verdicts() {
  for D in "${RUNTIME_ROOT}"/*; do
    [ -d "${D}" ] && [ -e "/dev/${D##*/}" ] || continue
    V="$(cat "${D}/compatibility" 2>/dev/null)"
    if [ "${V}" = "support" ]; then
      A="$(jq -r '[.disk_status, .ui_compatibility] | map(select(. != null and . != "support")) | .[0] // ""' "${D}/compatibility_action" 2>/dev/null)"
      [ -z "${A}" ] || V="${A}"
      [ ! -e "${D}/sys_not_support" ] || V="sys_not_support"
    fi
    echo "${D##*/} ${V} $(cat "${D}/adv_status" 2>/dev/null)"
  done
}

# True when a drive is there that DSM does not call supported, or a pool rated by
# one: the pool keeps its rating when the drive has a better one. Asked once the
# verdicts stand still: patching a drive DSM is still checking would be undone.
# Only /run is read, so this wakes no disk. Not while DSM's own check runs: it
# writes every verdict again.
later_drives() {
  LAST=""
  for _ in $(seq 1 30); do
    NOW="$(verdicts)"
    [ "${NOW}" = "${LAST}" ] && ! echo "${NOW}" | grep -q '^[^ ]*  ' &&
      [ "$(systemctl is-active syno-check-disk-compatibility.service 2>/dev/null)" != "activating" ] && break
    LAST="${NOW}"
    sleep 2
  done
  LATER="$(echo "${NOW}" | awk 'NF && $2 != "support" { printf "%s%s (%s)", s, $1, $2; s = ", " }')"
  if grep -qsE "${POOL_BAD}" ${POOL_FILES}; then LATER="${LATER:+${LATER}, }a pool"; fi
  [ -n "${LATER}" ]
}

# Nothing to do, nothing written: the path unit also fires when a drive is
# pulled, and this runs at every boot.
if [ "${1}" = "--new" ]; then
  later_drives || exit 0
fi

# Into hdddb.sh's log as well, which keeps it for the same reason: hdddb.service
# runs this right after it, within the same start timeout.
if [ ! -t 1 ]; then
  exec > >(while IFS= read -r line; do printf '%(%T)T %s\n' -1 "${line}"; done | tee -a /var/log/hdddb.log) 2>&1
  echo "--- $(basename -- "${0}") ${*} (pid $$, up $(cut -d' ' -f1 /proc/uptime)s)"
fi

disk_size_gb() {
  # synostorage names an NVMe drive by its controller (nvme0), the block
  # device is its namespace (nvme0n1)
  SIZE_FILE="/sys/block/${1}/size"
  [ -f "${SIZE_FILE}" ] || SIZE_FILE="/sys/block/${1}n1/size"
  SECTORS="$([ -f "${SIZE_FILE}" ] && tr -d '\r\n' <"${SIZE_FILE}" 2>/dev/null)"
  case "${SECTORS}" in
    *[!0-9]* | "") echo 0 ;;
    *) awk -v sectors="${SECTORS}" 'BEGIN { printf "%d\n", (sectors * 512 / 1000 / 1000 / 1000) + 0.5 }' ;;
  esac
}

# synostoraged creates the per-disk directories a little after the service
# starts. Without this the first boot patches nothing and the drives stay
# unverified until the next one.
wait_for_runtime() {
  for _ in $(seq 1 30); do
    for D in "${RUNTIME_ROOT}"/*; do
      [ -d "${D}" ] && return 0
    done
    sleep 2
  done
  _log "runtime disk directories did not appear, patching databases only"
  return 1
}

collect_disks() {
  TMP="${1}"
  : >"${TMP}"

  for DISK_DIR in "${RUNTIME_ROOT}"/*; do
    [ -d "${DISK_DIR}" ] || continue
    DEV="$(basename "${DISK_DIR}")"
    MODEL="$([ -f "${DISK_DIR}/model" ] && tr -d '\r\n' <"${DISK_DIR}/model" 2>/dev/null)"
    [ -n "${MODEL}" ] || MODEL="$([ -f "${DISK_DIR}/real_model" ] && tr -d '\r\n' <"${DISK_DIR}/real_model" 2>/dev/null)"
    [ -n "${MODEL}" ] || MODEL="Unknown"
    FIRM="$([ -f "${DISK_DIR}/firm" ] && tr -d '\r\n' <"${DISK_DIR}/firm" 2>/dev/null)"
    SIZE="$(disk_size_gb "${DEV}")"
    printf '%s\t%s\t%s\t%s\n' "${DEV}" "${MODEL}" "${FIRM}" "${SIZE}" >>"${TMP}"
  done

  for BLOCK_DIR in /sys/block/*; do
    [ -d "${BLOCK_DIR}" ] || continue
    DEV="$(basename "${BLOCK_DIR}")"
    case "${DEV}" in
      # Partitions carry the same prefix as their disk, so they have to go
      # first - sata1p1, sdq1 and nvme0n1p1 are not drives.
      sata*p[0-9]* | sas*p[0-9]* | sd*[0-9] | nvme*p[0-9]*) continue ;;
      sata* | sas* | sd* | nvme*) ;;
      *) continue ;;
    esac
    grep -q "^${DEV}	" "${TMP}" 2>/dev/null && continue
    MODEL="$([ -f "${BLOCK_DIR}/device/model" ] && tr -d '\r\n' <"${BLOCK_DIR}/device/model" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [ -n "${MODEL}" ] || MODEL="Unknown"
    FIRM="$([ -f "${BLOCK_DIR}/device/firmware_rev" ] && tr -d '\r\n' <"${BLOCK_DIR}/device/firmware_rev" 2>/dev/null)"
    [ -n "${FIRM}" ] || FIRM="$([ -f "${BLOCK_DIR}/device/rev" ] && tr -d '\r\n' <"${BLOCK_DIR}/device/rev" 2>/dev/null)"
    FIRM="$(printf '%s' "${FIRM}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    SIZE="$(disk_size_gb "${DEV}")"
    printf '%s\t%s\t%s\t%s\n' "${DEV}" "${MODEL}" "${FIRM}" "${SIZE}" >>"${TMP}"
  done
}

patch_database() {
  DB="${1}"
  DISKS="${2}"
  SUPPORT_INTERVAL='{"compatibility":"support","not_yet_rolling_status":"support","fw_dsm_update_status_notify":false,"barebone_installable":true,"barebone_installable_v2":"auto","smart_test_ignore":true,"smart_attr_ignore":true}'
  jq -e '.disk_compatbility_info | type == "object"' "${DB}" >/dev/null 2>&1 || return 0

  TMP="${DB}.tmp.$$"
  cp -p "${DB}" "${TMP}" || return 0
  while IFS="$(printf '\t')" read -r DEV MODEL FIRM SIZE; do
    [ -n "${MODEL}" ] || continue
    case "${SIZE}" in *[!0-9]* | "") SIZE=0 ;; esac
    jq -c \
      --arg model "${MODEL}" \
      --arg firm "${FIRM}" \
      --argjson size "${SIZE}" \
      --argjson interval "${SUPPORT_INTERVAL}" \
      '
      .disk_compatbility_info[$model] //= {}
      | .disk_compatbility_info[$model].default //= {}
      | if $size > 0 then .disk_compatbility_info[$model].default.size_gb = $size else . end
      | .disk_compatbility_info[$model].default.compatibility_interval = [$interval]
      | if $firm != "" then
          .disk_compatbility_info[$model][$firm] //= {}
          | .disk_compatbility_info[$model][$firm].fw_buildnumber //= 1
          # The nodes Synology ships all carry firm_bin with it; without it
          # synostgdisk logs "Invalid json format" on every check.
          | .disk_compatbility_info[$model][$firm].firm_bin //= ""
          | .disk_compatbility_info[$model][$firm].compatibility_interval = [$interval]
        else . end
      ' "${TMP}" >"${TMP}.new" && mv -f "${TMP}.new" "${TMP}" || {
      rm -f "${TMP}" "${TMP}.new"
      return 0
    }
  done <"${DISKS}"

  chmod 644 "${TMP}" 2>/dev/null || true
  mv -f "${TMP}" "${DB}"
}

patch_storage_settings() {
  DB="/var/lib/storage_setting/general_settings.db"
  [ -f "${DB}" ] || return 0
  jq -e . "${DB}" >/dev/null 2>&1 || return 0

  TMP="${DB}.tmp.$$"
  jq -c '.settings.allow_new_hcl_as_normal = {"dsm_ver":[],"values":[true]}' "${DB}" >"${TMP}" && mv -f "${TMP}" "${DB}"
}

clear_pool_compatibility() {
  for FILE in ${POOL_FILES}; do
    grep -qsE "${POOL_BAD}" "${FILE}" || continue
    sed -i -E "/${POOL_BAD}/d" "${FILE}"
  done
}

# DSM may set the immutable bit on these, and a previous run of this script
# will have done so when DISKCOMPAT_LOCK=1.
_unlock() {
  [ -e "${1}" ] || return 0
  chattr -i "${1}" 2>/dev/null || true
}

_write() {
  _unlock "${1}"
  printf '%s' "${2}" >"${1}" 2>/dev/null || true
}

refresh_runtime() {
  DISKS="${1}"
  # DSM 7.2 reads alert, pool_compatibility and ui_compatibility: without them it
  # lists the drive as not_in_support, whatever the other files say.
  SUPPORT_ACTION='{"alert":false,"allow_auto_repair":true,"allow_binding":true,"allow_detected_scan":true,"allow_ma_create":true,"cache_rescue_selectable":"yes","cache_selectable":"yes","cache_status":"healthy","disk_status":"support","hide_alloc_status":false,"hide_fw_version":false,"hide_is4Kn":false,"hide_remain_life":false,"hide_sb_days_left":false,"hide_serial":false,"hide_temperature":false,"hide_unc":false,"legacy_cache_rescue_selectable":"yes","legacy_cache_selectable":"yes","legacy_cache_status":"healthy","notification":false,"notify_health_status":true,"notify_lifetime":true,"notify_unc":true,"pool_compatibility":"support","pool_rescue_selectable":"yes","pool_selectable":"yes","pool_status":"healthy","selectable":true,"send_health_report":true,"show_lifetime_chart":true,"ui_compatibility":"support"}'
  COUNT=0
  while IFS="$(printf '\t')" read -r DEV MODEL FIRM SIZE; do
    DISK_DIR="${RUNTIME_ROOT}/${DEV}"
    [ -d "${DISK_DIR}" ] || continue

    # Drop the locks first, otherwise synostoraged keeps the cached verdict.
    _unlock "${DISK_DIR}/compatibility.lock"
    _unlock "${DISK_DIR}/compatibility_action.lock"
    rm -f "${DISK_DIR}/compatibility.lock" "${DISK_DIR}/compatibility_action.lock" 2>/dev/null || true

    # DSM 7.4 keys drive_status_key=disknotsupported off the presence of
    # sys_not_support, not its content. The file is normally empty, so no
    # amount of writing "support" elsewhere clears it - it has to go.
    _unlock "${DISK_DIR}/sys_not_support"
    rm -f "${DISK_DIR}/sys_not_support" 2>/dev/null || true

    _write "${DISK_DIR}/compatibility" "support"
    _write "${DISK_DIR}/force_compatibility" "support"
    _write "${DISK_DIR}/adv_status" "support"
    _write "${DISK_DIR}/compatibility_action" "${SUPPORT_ACTION}"
    _write "${DISK_DIR}/smart_attr_ignore" "1"
    _write "${DISK_DIR}/smart_test_ignore" "1"

    # Optional: make the files immutable so a later DSM re-evaluation cannot
    # undo them. Off by default - an immutable file in /run can make
    # synostoraged fail its own writes. Set DISKCOMPAT_LOCK=1 to enable.
    if [ "${LOCK_RUNTIME}" = "1" ]; then
      for F in compatibility force_compatibility adv_status compatibility_action; do
        [ -e "${DISK_DIR}/${F}" ] && chattr +i "${DISK_DIR}/${F}" 2>/dev/null || true
      done
    fi

    COUNT=$((COUNT + 1))
  done <"${DISKS}"
  _log "refreshed runtime state for ${COUNT} disk(s)"
}

if [ "${1}" = "--restore" ]; then
  # Only the immutable bits need undoing. The db files are regenerated by DSM
  # and the runtime tree lives in /run, so both are gone after a reboot.
  for DISK_DIR in "${RUNTIME_ROOT}"/*; do
    [ -d "${DISK_DIR}" ] || continue
    for F in compatibility force_compatibility adv_status compatibility_action; do
      _unlock "${DISK_DIR}/${F}"
    done
  done
  _log "removed immutable flags from runtime disk state"
  exit 0
fi

# Not support_disk_compatibility: hdddb.sh sets it, to "no" with -f, which Arc
# Control can choose, and this runs after it.
for F in "/etc/synoinfo.conf" "/etc.defaults/synoinfo.conf"; do "${SKV}" "${F}" "forbid_unsupport_extdev" "no"; done

patch_all() {
  [ -z "${LATER}" ] || _log "not supported yet: ${LATER}"
  DISKS="$(mktemp /tmp/diskcompat.XXXXXX)" || return 1
  collect_disks "${DISKS}"
  [ -s "${DISKS}" ] || {
    _log "no disks found"
    rm -f "${DISKS}"
    return 1
  }

  for DB in /var/lib/disk-compatibility/*_v*.db; do
    [ -f "${DB}" ] || continue
    patch_database "${DB}" "${DISKS}"
  done

  patch_storage_settings
  refresh_runtime "${DISKS}"
  # After the drives: DSM rates a pool by them.
  clear_pool_compatibility
  rm -f "${DISKS}"
}

wait_for_runtime
patch_all || exit 0

# DSM's check once more, now with the databases patched, as hdddb.sh ends with
# it at boot: without it a drive's firmware stays "upgrade_database". Then a look
# at what it made of the drives, and at those that came meanwhile, as the path
# unit does not watch while this runs.
if [ "${1}" = "--new" ]; then
  timeout 120 /usr/syno/sbin/synostgdisk --check-all-disks-compatibility >/dev/null 2>&1
  for _ in $(seq 1 5); do
    later_drives || break
    patch_all || break
  done
fi

exit 0
