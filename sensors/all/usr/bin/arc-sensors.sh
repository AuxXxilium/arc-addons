#!/usr/bin/env bash
#
# Copyright (C) 2026 AuxXxilium
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

# Fan curve — three temperature points, one column per mode. Column names are DSM's own
# fan_config_type_internal values; the headings are the labels Control Panel shows for them
# (from webman/texts/enu/strings rcfancontrol_*).
#
#              Full-speed   Cool        Quiet
#               (fullfan)   (coolfan)   (quietfan)
#              temp  pwm%   temp  pwm%  temp  pwm%
DEFCURVE_MIN="20 50  20 30  20 20"
DEFCURVE_MID="35 75  40 50  45 30"
DEFCURVE_MAX="50 100 60 70  70 50"

# Runtime curve state — overridden by load_task from DB values.
# Per-fan overrides use variables named CURVE_MIN_<key>/CURVE_MID_<key>/CURVE_MAX_<key>,
# where <key> is the sanitized "chip_pwmN" identifier from fan_curve_key(). Any fan without
# a matching override falls back to the global CURVE_MIN/MID/MAX below.
CURVE_MIN="${DEFCURVE_MIN}"
CURVE_MID="${DEFCURVE_MID}"
CURVE_MAX="${DEFCURVE_MAX}"
FANMODES=()

# Fan mode index: 0="Full-speed mode" (fullfan), 1="Cool mode" (coolfan),
# 2="Quiet mode" (quietfan). It selects which column of the curve every fan uses, and is
# never set per-fan — per-fan tuning is done with the CURVE_*_<key> row overrides instead.
#
# The mode comes from FANMODE in the 'Fancontrol 2.0' task, which is the only place it is
# stored. synoinfo's fan_config_type_internal is read once as a fallback, for platforms
# whose DSM populates it, and is never written. DSM's own Fan Speed Mode selector is not a
# source: applying a mode there writes nothing, and the selector does not reflect the key
# either (it showed "Quiet" while the key said fullfan and the fan ran at pwm 222), which
# is why set_fan_conf no longer enables the flags that display it.
DEFAULT_FANMODE=1

# Curve column to use, set via FANMODE in the DB task and read by read_fan_mode. Empty
# means "not set", in which case the mode falls back to synoinfo's
# fan_config_type_internal and then to DEFAULT_FANMODE.
FANMODE=""

# Space-separated list of fan_curve_key() identifiers (e.g. "nct6775_pwm2") to leave under
# BIOS/hardware automatic control instead of fan2go. Set via FAN_EXCLUDE in the DB task.
FAN_EXCLUDE=""

# The temperature a fan follows, per fan: SENSOR_<key> in the DB task, <key> as in
# fan_curve_key(). Without one a fan follows the CPU (find_cpu_temp_sensor), as every fan
# did before this setting existed. Arc Control's Fans page writes these values:
#   cpu                       the CPU
#   hw <chip> <device> <N>    temp<N>_input of the hwmon chip named <chip> whose device
#                             link ends in <device> ("-" for a chip without one); by name
#                             and device, as the hwmonX numbers can change between boots
#   disks [<disk>...]         the hottest of these disks, all of them when none is named
# A value that does not fit, or a sensor that is not there (any more), is the CPU.
SENSOR_SPEC_RE='^(cpu|hw [A-Za-z0-9_-]+ [A-Za-z0-9_.:-]+ [0-9]+|disks( [A-Za-z0-9]+)*)$'

# Disk temperatures as Arc Control's collector read them, once a minute: a line
# "t <epoch>", then "<disk> <degrees C>" or "<disk> asleep". The collector asks a sleeping
# disk nothing, so a fan that follows disks never wakes one; that is also why a disk's own
# drivetemp hwmon is never a sensor here (each read of it is a command to the disk).
# Older than DISK_TEMPS_MAXAGE seconds or missing (Arc Control not installed, collector
# stopped): those fans follow the CPU until readings come again.
DISK_TEMPS_FILE="/tmp/arc-control/disktemps"
DISK_TEMPS_MAXAGE=300
# Fans that follow disks: <key> -> the disks (empty = all), and the curve's lowest
# temperature, which a fan whose disks all sleep is given. Set by generate_fan2go_config.
declare -A DISK_FANS=() DISK_FAN_MIN=()
CPU_TEMP_PATH=""
DISK_TEMPS_WARNED=0

ESYNOSCHEDULER_DB="/usr/syno/etc/esynoscheduler/esynoscheduler.db"
FAN2GO_CONF="/etc/fan2go/fan2go.yaml"
FAN2GO_BIN="/usr/sbin/fan2go"
FAN_CHANNELS_CONF="/etc/fan2go/fan_channels.conf"
# fan2go's database, with the fans' measured curves. It runs from /run, a
# ramdisk: /etc is on DSM's system partition, a RAID 1 across every data
# disk, and a write there wakes them all. The copy in /etc is what survives a
# reboot - read in when fan2go starts, written back after it stops and only
# when it changed, which after the first measurement is never.
FAN2GO_DB="/run/fan2go/fan2go.db"
FAN2GO_DB_DISK="/etc/fan2go/fan2go.db"

# Discovered fan channels (hwmonX/pwmY), populated by load_fan_channels / save_fan_channels
FAN_CHANNELS=()

# The lowest duty fan control ever gives a fan: 77 of 255, 30%. Nothing tells which
# header holds the CPU fan (it87 and most Super I/O chips have no fan labels), so every
# fan is treated as one that must never stand still. fan2go gets a pwm map that lifts
# every value below this to it, which covers its first-run analysis as well as normal
# control: the analysis used to sweep each fan down to PWM 0, stopping the CPU fan, and
# a board whose firmware watches that fan can switch itself off. A fan that needs more
# than this to turn still gets it: the analysis finds that fan's start value above it.
PWM_FLOOR=77

# Each claimed channel's firmware state, "<pwmN_enable path> <enable> <pwm>" per line.
# It lives in /run, not in this process, so `arc-sensors.sh restore` (the unit's
# ExecStopPost) can hand the fans back to the firmware after any end of the daemon:
# a crash, kill -9, or fan2go dying under it.
PWM_STATE_DIR="/run/arc-sensors"
PWM_ORIG_FILE="${PWM_STATE_DIR}/pwm_orig"

# Channels on which fan2go's analysis found no fan that turns ("unable to detect start
# boundary, no spinning PWM found"), one fan_curve_key() per line. fan2go ends its
# controller for such a fan and leaves the channel in manual mode at a fixed duty; it goes
# back to the board firmware instead and stays out of fan2go's config. fan2go keeps no
# measurement of it, so the next analysis is whenever the channel is in the config again:
# the list is in /run, which makes that the next boot (or fan2go's database being gone,
# when every fan is measured again), and a fan connected later is found then. A restart of
# the service in between does not sweep the empty header again.
NOFAN_FILE="${PWM_STATE_DIR}/nofan"
# Set by watch_fan2go_pwm when it adds to NOFAN_FILE. The daemon hands the channel back on
# its next tick, so pwm_enable and PWM_ORIG_FILE keep a single writer.
NOFAN_FLAG="${PWM_STATE_DIR}/nofan.new"

# Firmware guard. A chip's fans are left to the board firmware (no manual mode, one log
# line, temperatures still shown) when its hwmon driver reported that it could not
# coordinate with the firmware, whatever the board and chip:
# 1. it87 asked the firmware for the board IDs and the call failed. it87 shows the answer
#    in ${GIGABYTE_ID_DIR}/gigabyte_siv and gigabyte_lid ("unavailable" when the SMI call
#    failed; dmesg then says "Gigabyte SMI call failed" / "Failed to read Gigabyte SIV
#    ID"). The firmware then drives the chip in a way the driver does not know, and
#    taking its fans over has switched a board off (H81M-DS2 with an IT8620E). it87 from
#    arc-modules/arc-custom with firmware_calls makes that call only for the chips that
#    use it (IT8688E, IT8689E, IT879x); an older build made it on every Gigabyte board.
# 2. The driver's I/O ports are also an ACPI region (an ACPI resource conflict the kernel
#    logged) and the driver bound anyway: the firmware's ACPI code drives the same
#    registers. Any Super I/O driver: it87, nct6775, nct6683, w83627ehf, f71882fg, ...
#    Not where the user overrode the conflict on purpose (acpi_enforce_resources=lax, or
#    the driver's ignore_resource_conflict=1): they keep fan control. eudev loads it87
#    with ignore_resource_conflict=1 itself when the conflict kept it from binding; that
#    is no user choice, and it87 shows it in sysfs, which does not depend on dmesg.
# 3. A board where taking the fans over is known to switch the computer off, and neither
#    sign above says so: Gigabyte with an IT8620E. Reported for the H81M-DS2 (2026-12) and
#    the H97N-WIFI (2027-01, at once after the start, in a fresh DSM too). Sign 1 showed it
#    only with the older it87, which asked every Gigabyte board for its IDs. As with sign 2,
#    an override set on purpose (acpi_override_set) keeps fan control.
GIGABYTE_ID_DIR="/sys/class/gigabyte/id"
GIGABYTE_GUARD_DRIVER="it87"
GIGABYTE_FAILED=""
ACPI_CONFLICTS_FILE="${PWM_STATE_DIR}/acpi_io_conflicts"
GUARDED_HWMONS=""

apply_amd_tctl_offset() {
  local offset=0 conf="/etc/sensors.d/k10temp-tdie.conf"
  grep -q 'AuthenticAMD' /proc/cpuinfo 2>/dev/null || return

  local hwmon_path pci_config
  local _hw
  for _hw in /sys/class/hwmon/hwmon*; do
    [ "$(cat "${_hw}/name" 2>/dev/null)" = "k10temp" ] && { hwmon_path="${_hw}/name"; break; }
  done
  pci_config="$(readlink -f "$(dirname "${hwmon_path}")/device" 2>/dev/null)/config"
  if [ -w "${pci_config}" ] && [ -r "${pci_config}" ]; then
    printf '\x00\x98\x05\x00' | dd of="${pci_config}" bs=1 seek=184 count=4 conv=notrunc 2>/dev/null
    local b0 b1 b2 b3
    b0="$(dd if="${pci_config}" bs=1 skip=188 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    b1="$(dd if="${pci_config}" bs=1 skip=189 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    b2="$(dd if="${pci_config}" bs=1 skip=190 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    b3="$(dd if="${pci_config}" bs=1 skip=191 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    if [ -n "${b0}" ] && [ -n "${b1}" ] && [ -n "${b2}" ] && [ -n "${b3}" ]; then
      local bug
      bug="$(awk "BEGIN { v=strtonum(\"0x${b3}\") * 16777216 + strtonum(\"0x${b2}\") * 65536 + strtonum(\"0x${b1}\") * 256 + strtonum(\"0x${b0}\"); print (int(v/524288)%2==0 && int(v/65536)%4==3) ? 1 : 0 }")"
      [ "${bug}" = "1" ] && offset=-49
    fi
  fi

  mkdir -p /etc/sensors.d
  if [ "${offset}" -ne 0 ]; then
    printf 'chip "k10temp-*"\n    compute temp1 @+(%d), @-(%d)\n' "${offset}" "${offset}" >"${conf}"
  else
    rm -f "${conf}"
  fi
}

# Only support_fan is set, which is what makes DSM show fan speed and temperature.
#
# supportadt7490 and support_fan_adjust_dual_mode are deliberately left alone (they
# default to "no"). Both render Control Panel selectors that do nothing here: DSM neither
# writes fan_config_type_internal when one is applied nor reads it back to show the
# current state, so the selector displayed "Quiet" while the key said fullfan and the fan
# was running at pwm 222. A control that reports the wrong profile and cannot change it is
# worse than no control - the fan mode lives in FANMODE in the 'Fancontrol 2.0' task
# instead. None of these keys affect fan control itself: discovery, pwm ownership and the
# curve all come from sysfs and that task, never from synoinfo.
set_fan_conf() {
  for F in "/etc/synoinfo.conf" "/etc.defaults/synoinfo.conf"; do
    /usr/syno/bin/synosetkeyvalue "${F}" "support_fan" "${1:-"no"}"
  done
}

SCEMD_XML="/usr/syno/etc/scemd.xml"

# Empty the <adt_fan_config> blocks in scemd.xml so scemd has no pwm channel or fan mapping
# to act on. The stock file maps pwm2 to the internal fan, which is the same channel
# discover_fans claims, so the two would be driving one register.
#
# Belt and braces: set_fan_conf no longer enables supportadt7490, so scemd should not take
# the ADT path at all, and it was never actually seen fighting fan2go (pwm*_enable stayed
# 1 and the pwm value tracked our curve). This only removes a way for that to start.
#
# Only the <adt_fan_config> elements are touched. The <fan_config hw_version="Synology-...">
# entries further down describe eBox/expansion units, which we do not control, and the
# alert_config thresholds inside adt_fan_config are what trigger overtemperature shutdown,
# so those are kept and only the pwm_config/fan_mapping_config/manual_config children that
# actually drive fans are dropped.
strip_scemd_fan_config() {
  [ -f "${SCEMD_XML}" ] || return 0
  grep -q '<adt_fan_config' "${SCEMD_XML}" 2>/dev/null || return 0
  # Nothing left to strip: already processed on an earlier boot.
  grep -q '<pwm_config\|<fan_mapping_config\|<manual_config' "${SCEMD_XML}" 2>/dev/null || return 0

  [ -f "${SCEMD_XML}.bak" ] || cp -pf "${SCEMD_XML}" "${SCEMD_XML}.bak"

  local tmp="${SCEMD_XML}.tmp"
  # Drop only the fan-driving children, and only while inside an adt_fan_config block.
  awk '
    /<adt_fan_config/       { in_adt = 1 }
    /<\/adt_fan_config>/    { in_adt = 0; print; next }
    in_adt && /<pwm_config|<fan_mapping_config|<manual_config/ { next }
    { print }
  ' "${SCEMD_XML}" >"${tmp}" 2>/dev/null

  # Only swap in the result if awk produced something sane, so a failure here can never
  # leave DSM with a truncated scemd.xml (scemd refuses to start on a malformed file).
  if [ -s "${tmp}" ] && grep -q '</scemd>' "${tmp}" 2>/dev/null; then
    cat "${tmp}" >"${SCEMD_XML}"
    rm -f "${tmp}"
    echo "arc-sensors: cleared ADT fan control entries from ${SCEMD_XML}"
  else
    rm -f "${tmp}"
    echo "arc-sensors: could not rewrite ${SCEMD_XML}, leaving it unchanged" >&2
  fi
}

percent_to_pwm() {
  local P="${1}"
  [ "${P}" -lt 0 ] && P=0
  [ "${P}" -gt 100 ] && P=100
  echo $(( P * 255 / 100 ))
}

# Derive FANMODES (temp min/max per mode) from a MIN/MAX curve pair.
# $1: CURVE_MIN-style string, $2: CURVE_MAX-style string. Defaults to the global curve.
derive_curve_vars() {
  local mn="${1:-${CURVE_MIN}}" mx="${2:-${CURVE_MAX}}"
  FANMODES=(
    "$(echo "${mn}" | awk '{print $1}') $(echo "${mx}" | awk '{print $1}')"
    "$(echo "${mn}" | awk '{print $3}') $(echo "${mx}" | awk '{print $3}')"
    "$(echo "${mn}" | awk '{print $5}') $(echo "${mx}" | awk '{print $5}')"
  )
}

# Sanitize a hwmon chip name + pwm index into a bash-identifier-safe key, e.g. "nct6775_pwm1".
fan_curve_key() {
  local hw_idx="${1}" fan_idx="${2}" platform
  platform="$(hwmon_platform "${hw_idx}")"
  platform="$(printf '%s' "${platform}" | tr -c 'A-Za-z0-9' '_')"
  echo "${platform}_pwm${fan_idx}"
}

# True if the given fan_curve_key() identifier is listed in FAN_EXCLUDE.
fan_is_excluded() {
  local key="${1}" x
  for x in ${FAN_EXCLUDE}; do
    [ "${x}" = "${key}" ] && return 0
  done
  return 1
}

# True if the given fan_curve_key() identifier is listed in NOFAN_FILE.
fan_has_no_fan() {
  local key="${1}" k
  [ -f "${NOFAN_FILE}" ] || return 1
  while IFS= read -r k; do
    [ "${k}" = "${key}" ] && return 0
  done <"${NOFAN_FILE}"
  return 1
}

# Echo "MIN|MID|MAX" curve strings for a given fan key, using its CURVE_*_<key> override
# if present and valid, else falling back to the global CURVE_MIN/MID/MAX.
curve_for_fan_key() {
  local key="${1}"
  local -n _min="CURVE_MIN_${key}" _mid="CURVE_MID_${key}" _max="CURVE_MAX_${key}"
  local pattern='^[0-9]+ +[0-9]+ +[0-9]+ +[0-9]+ +[0-9]+ +[0-9]+$'
  if [[ "${_min:-}" =~ ${pattern} ]] && [[ "${_mid:-}" =~ ${pattern} ]] && [[ "${_max:-}" =~ ${pattern} ]]; then
    echo "${_min}|${_mid}|${_max}"
  else
    echo "${CURVE_MIN}|${CURVE_MID}|${CURVE_MAX}"
  fi
}

# The fan's SENSOR_<key> setting (see SENSOR_SPEC_RE), "cpu" without a usable one.
fan_sensor_spec() {
  local -n _spec="SENSOR_${1}"
  if [[ "${_spec:-}" =~ ${SENSOR_SPEC_RE} ]]; then
    echo "${_spec}"
  else
    echo "cpu"
  fi
}

# The device a hwmon chip sits on, as SENSOR_<key> names it: the last part of its
# device link, "-" without one. Arc Control's getFanCurves.cgi names them the same way.
hwmon_device_id() {
  local d
  [ -e "${1}/device" ] || { echo "-"; return; }
  d="$(readlink -f "${1}/device" 2>/dev/null)"
  d="${d##*/}"
  echo "${d:--}"
}

# <chip> <device> <N> -> the path of that temperature input, or false. A disk's
# drivetemp is never one: each read of it is a command to the disk.
resolve_hw_sensor() {
  local chip="${1}" dev="${2}" n="${3}" HW
  [ "${chip}" = "drivetemp" ] && return 1
  for HW in /sys/class/hwmon/hwmon*; do
    [ "$(cat "${HW}/name" 2>/dev/null)" = "${chip}" ] || continue
    [ "$(hwmon_device_id "${HW}")" = "${dev}" ] || continue
    [ -r "${HW}/temp${n}_input" ] || continue
    echo "${HW}/temp${n}_input"
    return 0
  done
  return 1
}

# Writes, for every fan that follows disks, the hottest of its disks into the file
# fan2go reads as that fan's sensor (millidegrees, like a hwmon input). The values
# come from Arc Control's collector (DISK_TEMPS_FILE), never from the disks: a disk
# asleep stays asleep. All of a fan's disks asleep: the curve's lowest temperature,
# so the fan turns at its lowest point. No current readings: the CPU's temperature,
# what the fan followed before.
update_disk_sensors() {
  [ "${#DISK_FANS[@]}" -gt 0 ] || return 0
  local -A dt=()
  local t=0 now n v key list best d out f fresh=0
  now="$(date +%s)"
  if [ -r "${DISK_TEMPS_FILE}" ]; then
    while read -r n v; do
      [ -n "${n}" ] || continue
      if [ "${n}" = "t" ]; then t="${v}"; else dt["${n}"]="${v}"; fi
    done <"${DISK_TEMPS_FILE}"
  fi
  [[ "${t}" =~ ^[0-9]+$ ]] && [ $(( now - t )) -le "${DISK_TEMPS_MAXAGE}" ] && fresh=1
  if [ "${fresh}" -eq 1 ]; then
    [ "${DISK_TEMPS_WARNED}" -eq 1 ] && echo "arc-sensors: disk temperatures from Arc Control are current again, the fans set to disks follow them."
    DISK_TEMPS_WARNED=0
  elif [ "${DISK_TEMPS_WARNED}" -eq 0 ]; then
    echo "arc-sensors: no current disk temperatures from Arc Control (${DISK_TEMPS_FILE}), the fans set to disks follow the CPU meanwhile."
    DISK_TEMPS_WARNED=1
  fi
  for key in "${!DISK_FANS[@]}"; do
    list="${DISK_FANS[${key}]}"
    [ -n "${list// /}" ] || list="${!dt[*]}"
    best=""
    for d in ${list}; do
      v="${dt[${d}]:-}"
      [[ "${v}" =~ ^[0-9]+$ ]] || continue
      { [ -z "${best}" ] || [ "${v}" -gt "${best}" ]; } && best="${v}"
    done
    if [ "${fresh}" -ne 1 ]; then
      out="$(cat "${CPU_TEMP_PATH}" 2>/dev/null)"
      [[ "${out}" =~ ^[0-9]+$ ]] || out=$(( ${DISK_FAN_MIN[${key}]:-0} * 1000 ))
    elif [ -n "${best}" ]; then
      out=$(( best * 1000 ))
    else
      out=$(( ${DISK_FAN_MIN[${key}]:-0} * 1000 ))
    fi
    f="${PWM_STATE_DIR}/disks_${key}"
    [ "$(cat "${f}" 2>/dev/null)" = "${out}" ] && continue
    mkdir -p "${PWM_STATE_DIR}"
    printf '%s\n' "${out}" >"${f}.tmp" && mv -f "${f}.tmp" "${f}"
  done
}

# Read CURVE_MIN/MID/MAX (+ any per-fan CURVE_*_<key> overrides) from esynoscheduler DB task.
load_task() {
  CURVE_MIN="${DEFCURVE_MIN}"
  CURVE_MID="${DEFCURVE_MID}"
  CURVE_MAX="${DEFCURVE_MAX}"
  FAN_EXCLUDE=""
  FANMODE=""

  # Clear per-fan overrides from any previous load so removed/renamed entries don't linger.
  local _stale
  for _stale in $(compgen -v -X '!CURVE_MIN_*'; compgen -v -X '!CURVE_MID_*'; compgen -v -X '!CURVE_MAX_*'; compgen -v -X '!SENSOR_*'); do
    [ "${_stale}" = "SENSOR_SPEC_RE" ] && continue
    unset "${_stale}"
  done

  [ -f "${ESYNOSCHEDULER_DB}" ] || { derive_curve_vars; return; }
  local OP
  OP="$(sqlite3 "${ESYNOSCHEDULER_DB}" "SELECT operation FROM task WHERE task_name='Fancontrol 2.0';" 2>/dev/null)"
  if [ -n "${OP}" ]; then
    # Evaluate assignments line-by-line rather than eval'ing the whole blob: a single
    # malformed line (stray quote, smart quote pasted from a browser) would otherwise
    # abort the eval partway and silently leave later curve values unset, so the user's
    # edited curve "doesn't stick" with no error reported anywhere.
    local _line _err=0
    while IFS= read -r _line; do
      case "${_line}" in
        ''|'#'*) continue ;;
        CURVE_MIN=*|CURVE_MID=*|CURVE_MAX=*|CURVE_MIN_*=*|CURVE_MID_*=*|CURVE_MAX_*=*|FAN_EXCLUDE=*|FANMODE=*) ;;
        # Only a plain SENSOR_<key>="..." line: the key part must be a name, so the
        # eval cannot reach SENSOR_SPEC_RE or anything but a fan's own setting.
        SENSOR_SPEC_RE=*) continue ;;
        SENSOR_[A-Za-z0-9]*=*) [[ "${_line}" =~ ^SENSOR_[A-Za-z0-9_]+=\"[A-Za-z0-9_.:\ -]*\"$ ]] || { echo "arc-sensors: ignoring malformed fan sensor line: ${_line}" >&2; continue; } ;;
        *) continue ;;
      esac
      if ! eval "${_line}" 2>/dev/null; then
        echo "arc-sensors: ignoring malformed fan curve line: ${_line}" >&2
        _err=1
      fi
    done <<<"${OP}"
    [ "${_err}" -eq 1 ] && echo "arc-sensors: some fan curve settings were skipped, check the 'Fancontrol 2.0' task" >&2
    [[ "${FAN_EXCLUDE}" =~ ^[A-Za-z0-9_\ ]*$ ]] || FAN_EXCLUDE=""

    # Anything outside 0-2 would index past the end of FANMODES and produce an empty curve,
    # so report it and fall back rather than running the fans off a garbage config.
    if [ -n "${FANMODE}" ] && ! [[ "${FANMODE}" =~ ^[0-2]$ ]]; then
      echo "arc-sensors: FANMODE='${FANMODE}' is not 0, 1 or 2 - ignoring it" >&2
      FANMODE=""
    fi

    [[ "${CURVE_MIN}" =~ ^[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+$ ]] || CURVE_MIN="${DEFCURVE_MIN}"
    [[ "${CURVE_MID}" =~ ^[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+$ ]] || CURVE_MID="${DEFCURVE_MID}"
    [[ "${CURVE_MAX}" =~ ^[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+\ +[0-9]+$ ]] || CURVE_MAX="${DEFCURVE_MAX}"
  fi
  derive_curve_vars
}

# Write the esynoscheduler task only if it doesn't exist yet (first boot).
# After that the CGI owns updates; we never overwrite user-edited values.
update_task() {
  [ -f "${ESYNOSCHEDULER_DB}" ] || return
  local exists
  exists="$(sqlite3 "${ESYNOSCHEDULER_DB}" "SELECT COUNT(*) FROM task WHERE task_name='Fancontrol 2.0';" 2>/dev/null)"
  [ "${exists:-0}" -gt 0 ] && return

  local operation
  operation='# Fan control — set these in arc-control, which applies them right away.
# Editing them here works too, but only takes effect after: systemctl restart sensors
#
# Which curve column is used. Set this to pick the fan profile:
#   0 = Full-speed    1 = Cool (default)    2 = Quiet
#
# The mode lives in this task either way, so the choice survives a reboot. DSM Control
# Panel has no working Fan Speed Mode selector on this hardware (it neither saves nor
# displays the real mode), so it is not shown.
FANMODE="'"${DEFAULT_FANMODE}"'"
#
# One "temperature pwm%" pair per mode, per row.
#
#           Full-speed   Cool        Quiet
#           temp  pwm%   temp  pwm%  temp  pwm%
CURVE_MIN="'"${CURVE_MIN}"'"
CURVE_MID="'"${CURVE_MID}"'"
CURVE_MAX="'"${CURVE_MAX}"'"
#
# Optional per-fan overrides — add CURVE_MIN_<key>/CURVE_MID_<key>/CURVE_MAX_<key>
# lines to give one PWM controller its own curve. All three must be set for the
# override to apply; any fan without a complete set uses the CURVE_MIN/MID/MAX
# above. Setting a curve for a single fan in arc-control writes these for you.
#
# The <key> values on this system are:'"$(fan_curve_examples)"'
#
# Optional exclusion list — space-separated "<chip>_pwm<N>" keys (same <key> as above) to
# leave under BIOS/hardware automatic control instead of fan2go, e.g.:
#FAN_EXCLUDE="'"$(fan_exclude_example)"'"
#
# Optional temperature per fan - SENSOR_<key> (same <key> as above); without one a fan
# follows the CPU. Set in arc-control: cpu, "hw <chip> <device> <N>" (a hwmon sensor) or
# "disks [<disk>...]" (the hottest of these disks, read without waking a sleeping one).
'

  sqlite3 "${ESYNOSCHEDULER_DB}" <<EOF
INSERT INTO task VALUES('Fancontrol 2.0', '', 'bootup', '', 0, 0, 0, 0, '', 0, '$(printf '%s' "${operation}" | sed "s/'/''/g")', 'script', '{}', '', '', '{}', '{}');
EOF
}

# List the CURVE_*_<key> key names for every discovered fan, for the first-boot
# task template written by update_task().
#
# Only the key names are listed, not full commented-out assignments. A complete
# `#CURVE_MIN_<key>="..."` line reads as configuration rather than as a
# template: arc-control's save used to carry those lines forward verbatim on
# every write, so they accumulated in the task and made the file disagree with
# what its own reader reported. Naming the keys documents them just as well,
# and there is nothing left for a rewrite to preserve by mistake.
fan_curve_examples() {
  local chan hw_idx fan_idx key
  for chan in "${FAN_CHANNELS[@]}"; do
    hw_idx="$(echo "${chan}" | sed 's/hwmon\([0-9]*\)\/.*/\1/')"
    fan_idx="$(echo "${chan}" | sed 's/.*pwm\([0-9]*\)/\1/')"
    key="$(fan_curve_key "${hw_idx}" "${fan_idx}")"
    printf '\n#   %s' "${key}"
  done
}

# Echo the first discovered fan's key, as a sample value for the FAN_EXCLUDE example
# line in the first-boot task template written by update_task().
fan_exclude_example() {
  [ "${#FAN_CHANNELS[@]}" -eq 0 ] && return
  local chan="${FAN_CHANNELS[0]}" hw_idx fan_idx
  hw_idx="$(echo "${chan}" | sed 's/hwmon\([0-9]*\)\/.*/\1/')"
  fan_idx="$(echo "${chan}" | sed 's/.*pwm\([0-9]*\)/\1/')"
  fan_curve_key "${hw_idx}" "${fan_idx}"
}

# Save discovered fan channels to persistent file (one hwmonX/pwmY per line).
save_fan_channels() {
  mkdir -p /etc/fan2go
  printf '%s\n' "${FAN_CHANNELS[@]}" >"${FAN_CHANNELS_CONF}"
}

# Load fan channels from persistent file into FAN_CHANNELS array.
load_fan_channels() {
  FAN_CHANNELS=()
  [ -f "${FAN_CHANNELS_CONF}" ] || return
  while IFS= read -r line; do
    [ -n "${line}" ] && FAN_CHANNELS+=("${line}")
  done <"${FAN_CHANNELS_CONF}"
}

# Discover hwmon fans with a matching writable pwm channel, skipping any listed in
# FAN_EXCLUDE or NOFAN_FILE (identified by fan_curve_key()). Populates FAN_CHANNELS array.
# Requires FAN_EXCLUDE to already be loaded (call load_task first).
#
# RPM is deliberately not used as a liveness test. With BIOS fan-stop (Q-Fan and the
# various "silent" profiles) a perfectly controllable fan sits at 0 RPM until something
# heats up, which on an idle NAS may be hours - so a fan reporting 0 now says nothing
# about whether it can be driven. A writable pwm channel is the thing that matters.
discover_fans() {
  FAN_CHANNELS=()
  # Without any database fan2go measures every fan again, so the channels it found no fan
  # on get their analysis too.
  [ -f "${NOFAN_FILE}" ] && [ ! -f "${FAN2GO_DB}" ] && [ ! -f "${FAN2GO_DB_DISK}" ] && rm -f "${NOFAN_FILE}"
  for HW in /sys/class/hwmon/hwmon*; do
    local IDX
    IDX="$(basename "${HW}" | sed 's/hwmon//')"
    hwmon_left_to_firmware "${IDX}" && continue
    for FAN in "${HW}"/fan[0-9]*_input; do
      [ -r "${FAN}" ] || continue
      local FNUM KEY
      FNUM="$(basename "${FAN}" | sed 's/fan\([0-9]*\)_input/\1/')"
      [ -w "${HW}/pwm${FNUM}" ] || continue
      KEY="$(fan_curve_key "${IDX}" "${FNUM}")"
      fan_is_excluded "${KEY}" && continue
      fan_has_no_fan "${KEY}" && continue
      FAN_CHANNELS+=("hwmon${IDX}/pwm${FNUM}")
    done
  done
}

# Signal 1. True when it87 tried the Gigabyte firmware's board IDs and the SMI call
# failed. The sysfs files are the driver's own record of it; dmesg is the fallback for a
# build without them. Worked out once per run.
gigabyte_ids_failed() {
  if [ -z "${GIGABYTE_FAILED}" ]; then
    GIGABYTE_FAILED=0
    if [ -d "${GIGABYTE_ID_DIR}" ]; then
      local f
      for f in gigabyte_siv gigabyte_lid; do
        [ "$(cat "${GIGABYTE_ID_DIR}/${f}" 2>/dev/null)" = "unavailable" ] && GIGABYTE_FAILED=1
      done
    elif dmesg 2>/dev/null | grep -qE 'it87: (Gigabyte SMI call failed|Failed to read Gigabyte (SIV|LID) ID)'; then
      GIGABYTE_FAILED=1
    fi
  fi
  [ "${GIGABYTE_FAILED}" = "1" ]
}

# The I/O ranges the kernel found to be ACPI OpRegions as well, "<start> <end>" (hex,
# lowercase, no 0x) per line. ACPICA logs each one at the driver's
# acpi_check_resource_conflict() ("SystemIO range 0x...-0x... conflicts with OpRegion"),
# also where the driver then binds anyway. Read from dmesg once per boot and kept in
# ${ACPI_CONFLICTS_FILE}, so a restart long after boot still knows them.
acpi_io_conflicts() {
  if [ ! -f "${ACPI_CONFLICTS_FILE}" ]; then
    mkdir -p "${PWM_STATE_DIR}"
    dmesg 2>/dev/null |
      sed -n 's/.*SystemIO range 0x\([0-9A-Fa-f]*\)-0x\([0-9A-Fa-f]*\) conflicts with OpRegion.*/\1 \2/p' |
      tr 'A-F' 'a-f' | sort -u >"${ACPI_CONFLICTS_FILE}"
  fi
  cat "${ACPI_CONFLICTS_FILE}" 2>/dev/null
}

# True when the user explicitly told the kernel or driver <drv> to bind despite an ACPI
# resource conflict: acpi_enforce_resources=lax (or =no) on the kernel command line, or
# the driver's ignore_resource_conflict=1 on the command line (<drv>.ignore_...), in its
# "options <drv>" line of a modprobe config. Arc itself sets none of these. The sysfs
# parameter does not count: it shows the value, not who set it, and eudev sets it for
# it87 when the conflict kept the driver from binding (acpi_conflict_ignored).
ACPI_CMDLINE="/proc/cmdline"
MODPROBE_DIRS="/etc/modprobe.d /usr/lib/modprobe.d /lib/modprobe.d /run/modprobe.d /usr/local/lib/modprobe.d"
acpi_override_set() {
  local drv="${1}" mod cmdline v
  mod="${drv//-/_}"
  cmdline=" $(cat "${ACPI_CMDLINE}" 2>/dev/null) "
  case "${cmdline}" in
    *" acpi_enforce_resources=lax "* | *" acpi_enforce_resources=no "*) return 0 ;;
  esac
  printf '%s' "${cmdline}" | tr ' ' '\n' |
    grep -qiE "^(${drv}|${mod})\.ignore_resource_conflict=(1|y|yes|true|on)?$" && return 0
  local d
  for d in ${MODPROBE_DIRS}; do
    [ -d "${d}" ] || continue
    cat "${d}"/*.conf 2>/dev/null |
      grep -qiE "^[[:space:]]*options[[:space:]]+(${drv}|${mod})[[:space:]].*\bignore_resource_conflict(=(1|y|yes|true|on))?([[:space:]]|$)" && return 0
  done
  return 1
}

# Signal 2. True when an I/O range driver <drv> holds (/proc/ioports) is also an ACPI
# OpRegion the kernel warned about: the firmware's ACPI code drives the same registers,
# or the driver's ignore_resource_conflict reads Y in sysfs without a user override.
# The driver bound anyway (ignore_resource_conflict, its own board list, or
# acpi_enforce_resources=lax), or it would hold no range. Not where the driver itself
# says the conflict is expected: it87's board list marks boards whose OpRegion is never
# used ("Ignoring expected ACPI resource conflict"). Not either where the user overrode
# the conflict on purpose (acpi_override_set): they keep fan control.
acpi_conflict_ignored() {
  local drv="${1}" conflicts held mod
  mod="${drv//-/_}"
  acpi_override_set "${drv}" && return 1
  # The driver says it bound over the conflict (it87 from arc-modules/arc-custom shows
  # ignore_resource_conflict; eudev sets it only when the conflict refused the driver).
  case "$(cat "/sys/module/${mod}/parameters/ignore_resource_conflict" 2>/dev/null)" in
    Y | y | 1) return 0 ;;
  esac
  conflicts="$(acpi_io_conflicts)"
  [ -n "${conflicts}" ] || return 1
  dmesg 2>/dev/null | grep -q "${drv}: Ignoring expected ACPI resource conflict" && return 1
  held="$(awk -F' : ' -v d="${drv}" '{ gsub(/^ +/, "", $1) } $2 == d { print $1 }' /proc/ioports 2>/dev/null | tr '-' ' ')"
  [ -n "${held}" ] || return 1
  # Any overlap of a held range with a conflicting one (bash does the hex; BusyBox awk
  # has no strtonum).
  local hs he cs ce
  while read -r hs he; do
    [ -n "${hs}" ] || continue
    hs=$((16#${hs})); he=$((16#${he}))
    while read -r cs ce; do
      [ -n "${cs}" ] || continue
      cs=$((16#${cs})); ce=$((16#${ce}))
      [ "${hs}" -le "${ce}" ] && [ "${cs}" -le "${he}" ] && return 0
    done <<<"${conflicts}"
  done <<<"${held}"
  return 1
}

# Signal 3. True for an IT8620E on a Gigabyte board.
DMI_DIR="/sys/class/dmi/id"
gigabyte_it8620() {
  [ "$(cat "/sys/class/hwmon/hwmon${1}/name" 2>/dev/null)" = "it8620" ] || return 1
  case "$(cat "${DMI_DIR}/board_vendor" 2>/dev/null)" in
    Gigabyte* | GIGABYTE*) return 0 ;;
  esac
  return 1
}

# True if the fans of hwmon<idx> stay with the board firmware: its driver reported that
# it could not coordinate with the firmware (signal 1, 2 or 3 above). Says why once per chip.
hwmon_left_to_firmware() {
  local idx="${1}" drv why=""
  drv="$(readlink -f "/sys/class/hwmon/hwmon${idx}/device/driver" 2>/dev/null)"
  drv="${drv##*/}"
  [ -n "${drv}" ] || return 1
  if [ "${drv}" = "${GIGABYTE_GUARD_DRIVER}" ] && gigabyte_ids_failed; then
    why="it87 could not read the Gigabyte board IDs (SMI call failed)"
  elif gigabyte_it8620 "${idx}" && ! acpi_override_set "${drv}"; then
    why="Gigabyte boards with an IT8620E switch off when their fans are taken over"
  elif acpi_conflict_ignored "${drv}"; then
    why="${drv}'s I/O ports are an ACPI region the firmware uses too (ACPI resource conflict, ignored)"
  else
    return 1
  fi
  case " ${GUARDED_HWMONS} " in
    *" ${idx} "*) ;;
    *)
      GUARDED_HWMONS="${GUARDED_HWMONS} ${idx}"
      echo "arc-sensors: fans of $(hwmon_platform "${idx}") (hwmon${idx}) left to the board firmware: ${why}, manual fan control is not safe on this board"
      ;;
  esac
  return 0
}

# Look up a pwmN_enable path's saved firmware state; echoes "<enable> <pwm>".
pwm_orig_lookup() {
  [ -f "${PWM_ORIG_FILE}" ] || return 1
  awk -v k="${1}" '$1 == k { print $2, $3; found = 1; exit } END { exit !found }' "${PWM_ORIG_FILE}"
}

# Switch every channel in FAN_CHANNELS to manual control, noting its firmware state
# first (once: a state already on file is from before we touched it, so a restart after
# a crash does not take our own manual mode for the firmware's). The duty is lifted to
# PWM_FLOOR at once, so no fan waits below it for fan2go to start. Safe to repeat.
take_manual_control() {
  local chan pwm en state cur
  mkdir -p "${PWM_STATE_DIR}"
  for chan in "${FAN_CHANNELS[@]}"; do
    pwm="/sys/class/hwmon/${chan}"
    en="${pwm}_enable"
    [ -w "${en}" ] || continue
    if [ -z "${PWM_ENABLE_ORIG[${en}]}" ]; then
      state="$(pwm_orig_lookup "${en}")"
      if [ -z "${state}" ]; then
        state="$(cat "${en}" 2>/dev/null) $(cat "${pwm}" 2>/dev/null)"
        echo "${en} ${state}" >>"${PWM_ORIG_FILE}"
      fi
      PWM_ENABLE_ORIG["${en}"]="${state}"
    fi
    echo 1 >"${en}" 2>/dev/null
    read -r cur 2>/dev/null <"${pwm}"
    [ "${cur:-0}" -lt "${PWM_FLOOR}" ] 2>/dev/null && echo "${PWM_FLOOR}" >"${pwm}" 2>/dev/null
  done
}

# Give one pwmN_enable path back to the firmware state it had, and forget it.
restore_pwm_channel() {
  local en="${1}" state e p
  state="${PWM_ENABLE_ORIG[${en}]:-$(pwm_orig_lookup "${en}")}"
  if [ -n "${state}" ] && [ -w "${en}" ]; then
    read -r e p <<<"${state}"
    echo "${e}" >"${en}" 2>/dev/null
    # The firmware had it in manual mode too: its duty goes back as well.
    [ "${e}" = "1" ] && [ -n "${p}" ] && echo "${p}" >"${en%_enable}" 2>/dev/null
  fi
  unset "PWM_ENABLE_ORIG[${en}]"
  if [ -f "${PWM_ORIG_FILE}" ]; then
    awk -v k="${en}" '$1 != k' "${PWM_ORIG_FILE}" >"${PWM_ORIG_FILE}.tmp" 2>/dev/null
    mv -f "${PWM_ORIG_FILE}.tmp" "${PWM_ORIG_FILE}"
  fi
}

# Give every claimed channel back to the firmware: the ones this process knows and
# the ones on file, which is all of them even in a fresh process (ExecStopPost).
restore_all_pwm() {
  local en
  for en in "${!PWM_ENABLE_ORIG[@]}"; do
    restore_pwm_channel "${en}"
  done
  if [ -f "${PWM_ORIG_FILE}" ]; then
    for en in $(awk '{ print $1 }' "${PWM_ORIG_FILE}"); do
      restore_pwm_channel "${en}"
    done
    rm -f "${PWM_ORIG_FILE}"
  fi
}

# Give every claimed channel listed in NOFAN_FILE back to the firmware, one line each, and
# drop it from FAN_CHANNELS. fan2go let go of it already: its controller for that fan ended
# after the failed analysis. False when watch_fan2go_pwm has added nothing since last time.
nofan_hand_back() {
  [ -e "${NOFAN_FLAG}" ] || return 1
  rm -f "${NOFAN_FLAG}"
  local en idx num rpm chan keep=()
  for en in "${!PWM_ENABLE_ORIG[@]}"; do
    [[ "${en}" =~ hwmon([0-9]+)/pwm([0-9]+)_enable$ ]] || continue
    idx="${BASH_REMATCH[1]}"
    num="${BASH_REMATCH[2]}"
    fan_has_no_fan "$(fan_curve_key "${idx}" "${num}")" || continue
    rpm=0
    read -r rpm 2>/dev/null <"/sys/class/hwmon/hwmon${idx}/fan${num}_input"
    restore_pwm_channel "${en}"
    # The analysis gives the same error when every duty it set read back as another one,
    # so a fan that does turn is named as such.
    if [ "${rpm:-0}" -gt 0 ] 2>/dev/null; then
      echo "arc-sensors: $(hwmon_platform "${idx}") pwm${num} turns a fan at ${rpm} RPM that fan2go could not measure, the board firmware keeps it"
    else
      echo "arc-sensors: $(hwmon_platform "${idx}") pwm${num} has no fan that turns, the board firmware keeps it"
    fi
  done
  for chan in "${FAN_CHANNELS[@]}"; do
    [[ "${chan}" =~ ^hwmon([0-9]+)/pwm([0-9]+)$ ]] &&
      fan_has_no_fan "$(fan_curve_key "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")" && continue
    keep+=("${chan}")
  done
  FAN_CHANNELS=("${keep[@]}")
  return 0
}

# What the chip reads back for each duty fan2go may write (PWM_FLOOR..255), as the
# fan's setPwmToGetPwmMap. fan2go would measure this itself, but its sweep starts at
# PWM 0. "identity" when every value reads back as written (nct67xx, newer it87), else
# the measured values (7-bit chips round). Measured once per boot, kept in /run.
pwm_readback_map() {
  local chan="${1}" cache="${PWM_STATE_DIR}/readback_${1//\//_}"
  if [ -s "${cache}" ]; then
    cat "${cache}"
    return
  fi
  local pwm="/sys/class/hwmon/${chan}" orig v got prev=-1 same=1 ok=1 values=""
  read -r orig 2>/dev/null <"${pwm}" || { echo "identity"; return; }
  for ((v = PWM_FLOOR; v <= 255; v++)); do
    echo "${v}" >"${pwm}" 2>/dev/null || { ok=0; break; }
    read -r got 2>/dev/null <"${pwm}" || { ok=0; break; }
    [[ "${got}" =~ ^[0-9]+$ ]] && [ "${got}" -ge "${prev}" ] || { ok=0; break; }
    [ "${got}" = "${v}" ] || same=0
    prev="${got}"
    values+="        ${v}: ${got}"$'\n'
  done
  echo "${orig}" >"${pwm}" 2>/dev/null
  mkdir -p "${PWM_STATE_DIR}"
  if [ "${ok}" -eq 0 ] || [ "${same}" -eq 1 ]; then
    echo "identity" >"${cache}"
  else
    printf '\n      values:\n%s' "${values%$'\n'}" >"${cache}"
  fi
  cat "${cache}"
}

# Find the best CPU temp sensor path (hwmonX/tempY_input).
find_cpu_temp_sensor() {
  local HW IDX name
  for HW in /sys/class/hwmon/hwmon*; do
    [ -r "${HW}/name" ] || continue
    name="$(cat "${HW}/name" 2>/dev/null)"
    case "${name}" in coretemp|k10temp|zenpower)
      IDX="$(basename "${HW}" | sed 's/hwmon//')"
      echo "hwmon${IDX}/temp1_input"
      return
    esac
  done
  # Never a disk's drivetemp sensor: each read is a SMART command to the
  # disk, and fan2go polls every few seconds, so the disk never sleeps.
  for HW in /sys/class/hwmon/hwmon*; do
    [ -r "${HW}/temp1_input" ] || continue
    [ "$(cat "${HW}/name" 2>/dev/null)" = "drivetemp" ] && continue
    IDX="$(basename "${HW}" | sed 's/hwmon//')"
    echo "hwmon${IDX}/temp1_input"
    return
  done
}

# Get fan2go platform string for a hwmonX index.
hwmon_platform() {
  local idx="${1}"
  local name
  name="$(cat "/sys/class/hwmon/hwmon${idx}/name" 2>/dev/null)"
  echo "${name:-hwmon${idx}}"
}

# Compute MINTEMP/MIDTEMP/MAXTEMP + PWM_MIN/MID/MAX (0-255) for one fan at the given mode
# index, honoring that fan's CURVE_*_<key> override if set. Results are echoed as a single
# "MINTEMP MIDTEMP MAXTEMP PWM_MIN PWM_MID PWM_MAX" line for the caller to read into vars.
# $1: mode index (0=fullfan/Full-speed, 1=coolfan/Cool, 2=quietfan/Quiet), $2: fan curve key (chip_pwmN)
fan_mode_curve() {
  local MIDX="${1}" key="${2}"
  local mn mid mx
  IFS='|' read -r mn mid mx <<<"$(curve_for_fan_key "${key}")"

  local FANMODES_LOCAL
  derive_curve_vars "${mn}" "${mx}"
  FANMODES_LOCAL=("${FANMODES[@]}")

  # Named _MODE_RANGE, not FANMODE: FANMODE is the global holding the task's mode index,
  # and shadowing it here would hide that value from anything called further down.
  local _MODE_RANGE="${FANMODES_LOCAL[${MIDX}]}"
  local MINTEMP MIDTEMP MAXTEMP
  local _tempcol=$(( MIDX * 2 + 1 ))
  MINTEMP="$(echo "${_MODE_RANGE}" | cut -d' ' -f1)"
  MAXTEMP="$(echo "${_MODE_RANGE}" | cut -d' ' -f2)"
  MIDTEMP="$(echo "${mid}" | awk "{print \$${_tempcol}}")"

  local _pwmcol=$(( MIDX * 2 + 2 ))
  local P_MIN P_MID P_MAX
  P_MIN="$(echo "${mn}" | awk "{print \$${_pwmcol}}")"
  P_MID="$(echo "${mid}" | awk "{print \$${_pwmcol}}")"
  P_MAX="$(echo "${mx}" | awk "{print \$${_pwmcol}}")"

  echo "${MINTEMP} ${MIDTEMP} ${MAXTEMP} $(percent_to_pwm "${P_MIN}") $(percent_to_pwm "${P_MID}") $(percent_to_pwm "${P_MAX}")"
}

# Generate /etc/fan2go/fan2go.yaml from FAN_CHANNELS + active mode index, using each fan's
# own curve (CURVE_*_<key> override if set, else the global CURVE_MIN/MID/MAX).
# $1: mode index (0=fullfan/Full-speed, 1=coolfan/Cool, 2=quietfan/Quiet)
generate_fan2go_config() {
  local MIDX="${1:-${DEFAULT_FANMODE}}"
  [ "${#FANMODES[@]}" -eq 0 ] && derive_curve_vars

  local CPU_SENSOR
  CPU_SENSOR="$(find_cpu_temp_sensor)"
  local CPU_HW_IDX CPU_TEMP_IDX CPU_PLATFORM
  CPU_HW_IDX="$(echo "${CPU_SENSOR}" | sed 's/hwmon\([0-9]*\)\/.*/\1/')"
  CPU_TEMP_IDX="$(echo "${CPU_SENSOR}" | sed 's/.*temp\([0-9]*\)_input/\1/')"
  CPU_PLATFORM="$(hwmon_platform "${CPU_HW_IDX}")"
  CPU_TEMP_PATH="/sys/class/hwmon/${CPU_SENSOR}"

  # The sensor each fan's curve follows (SENSOR_<key>, see SENSOR_SPEC_RE): cpu_temp,
  # as before, unless the fan is set to another one. Those are file sensors: a hwmon
  # input read by its path (fan2go's hwmon sensor goes by platform name, which two
  # chips of one kind share), or the file update_disk_sensors keeps for disks.
  local -A FAN_SENSOR_ID=() FILE_SENSORS=()
  DISK_FANS=()
  DISK_FAN_MIN=()
  local _chan _hi _fi _key _spec _sid _path _chip _dev _n
  for _chan in "${FAN_CHANNELS[@]}"; do
    _hi="$(echo "${_chan}" | sed 's/hwmon\([0-9]*\)\/.*/\1/')"
    _fi="$(echo "${_chan}" | sed 's/.*pwm\([0-9]*\)/\1/')"
    _key="$(fan_curve_key "${_hi}" "${_fi}")"
    _spec="$(fan_sensor_spec "${_key}")"
    _sid="cpu_temp"
    case "${_spec}" in
      hw\ *)
        read -r _ _chip _dev _n <<<"${_spec}"
        if _path="$(resolve_hw_sensor "${_chip}" "${_dev}" "${_n}")"; then
          _sid="hw_$(printf '%s' "${_path#/sys/class/hwmon/}" | tr -c 'A-Za-z0-9' '_')"
          FILE_SENSORS["${_sid}"]="${_path}"
        else
          echo "arc-sensors: ${_key}: temperature sensor '${_spec}' not found, the fan follows the CPU" >&2
        fi
        ;;
      disks*)
        _sid="disks_${_key}"
        DISK_FANS["${_key}"]="${_spec#disks}"
        FILE_SENSORS["${_sid}"]="${PWM_STATE_DIR}/disks_${_key}"
        ;;
    esac
    FAN_SENSOR_ID["${_key}"]="${_sid}"
    [ "${_sid}" = "cpu_temp" ] || echo "Fan ${_key} follows ${_spec}"
  done

  # Load persisted startPwm:maxPwm values learned by fan2go during training
  local -A FAN_LEARNED_START=() FAN_LEARNED_MAX=()
  if [ -f /etc/fan2go/startpwm.conf ]; then
    while IFS='=' read -r fid val; do
      [ -n "${fid}" ] || continue
      FAN_LEARNED_START["${fid}"]="${val%%:*}"
      FAN_LEARNED_MAX["${fid}"]="${val#*:}"
    done </etc/fan2go/startpwm.conf
  fi

  mkdir -p /etc/fan2go

  {
    cat <<YAML
dbPath: ${FAN2GO_DB}
runFanInitializationInParallel: false

fans:
YAML

    for chan in "${FAN_CHANNELS[@]}"; do
      local hw_idx fan_idx platform fan_id key
      hw_idx="$(echo "${chan}" | sed 's/hwmon\([0-9]*\)\/.*/\1/')"
      fan_idx="$(echo "${chan}" | sed 's/.*pwm\([0-9]*\)/\1/')"
      platform="$(hwmon_platform "${hw_idx}")"
      fan_id="fan_${hw_idx}_${fan_idx}"
      key="$(fan_curve_key "${hw_idx}" "${fan_idx}")"

      local _fan_pwm_min
      read -r _ _ _ _fan_pwm_min _ _ <<<"$(fan_mode_curve "${MIDX}" "${key}")"

      local min_pwm=1
      local start_pwm="${FAN_LEARNED_START[${fan_id}]:-}"
      if [ -n "${start_pwm}" ] && [ "${start_pwm}" -ge 30 ] 2>/dev/null; then
        min_pwm="${start_pwm}"
      fi
      local curve_min="${_fan_pwm_min}"
      [ "${curve_min}" -lt "${min_pwm}" ] 2>/dev/null && curve_min="${min_pwm}"

      local max_pwm=255
      local learned_max="${FAN_LEARNED_MAX[${fan_id}]:-}"
      if [ -n "${learned_max}" ] && [ "${learned_max}" -gt 0 ] 2>/dev/null; then
        max_pwm="${learned_max}"
      fi

      # pwmMap: every value fan2go writes, in its first-run analysis as in normal
      # control, goes through this map. Below PWM_FLOOR it is lifted to PWM_FLOOR, above
      # it is 1:1, so curve values keep their meaning and an analysis saved by an older
      # version still fits. setPwmToGetPwmMap is given too, because fan2go's own
      # measurement of it sweeps the fan from PWM 0.
      cat <<YAML
  - id: "${fan_id}"
    hwmon:
      platform: "${platform}"
      rpmChannel: ${fan_idx}
      pwmChannel: ${fan_idx}
    neverStop: true
    minPwm: ${min_pwm}
    maxPwm: ${max_pwm}
    pwmMap:
      linear:
        0: ${PWM_FLOOR}
        $(( PWM_FLOOR + 1 )): $(( PWM_FLOOR + 1 ))
        255: 255
    setPwmToGetPwmMap: $(pwm_readback_map "${chan}")
    useUnscaledCurveValues: true
    curve: "curve_${hw_idx}_${fan_idx}"
YAML
    done

    # cpu_temp only where a fan follows it: fan2go warns about a sensor no curve uses.
    echo
    echo "sensors:"
    local _k _cpu_used=0
    for _k in "${!FAN_SENSOR_ID[@]}"; do
      [ "${FAN_SENSOR_ID[${_k}]}" = "cpu_temp" ] && _cpu_used=1
    done
    if [ "${_cpu_used}" -eq 1 ] || [ "${#FILE_SENSORS[@]}" -eq 0 ]; then
      cat <<YAML
  - id: cpu_temp
    hwmon:
      platform: "${CPU_PLATFORM}"
      channel: ${CPU_TEMP_IDX}
YAML
    fi

    local _fs
    for _fs in "${!FILE_SENSORS[@]}"; do
      cat <<YAML
  - id: ${_fs}
    file:
      path: "${FILE_SENSORS[${_fs}]}"
YAML
    done

    cat <<YAML

curves:
YAML

    for chan in "${FAN_CHANNELS[@]}"; do
      local hw_idx fan_idx key
      hw_idx="$(echo "${chan}" | sed 's/hwmon\([0-9]*\)\/.*/\1/')"
      fan_idx="$(echo "${chan}" | sed 's/.*pwm\([0-9]*\)/\1/')"
      key="$(fan_curve_key "${hw_idx}" "${fan_idx}")"

      local _mintemp _midtemp _maxtemp _pwm_min _pwm_mid _pwm_max
      read -r _mintemp _midtemp _maxtemp _pwm_min _pwm_mid _pwm_max <<<"$(fan_mode_curve "${MIDX}" "${key}")"

      local fan_id="fan_${hw_idx}_${fan_idx}"
      local start_pwm="${FAN_LEARNED_START[${fan_id}]:-}"
      local curve_min="${_pwm_min}"
      if [ -n "${start_pwm}" ] && [ "${start_pwm}" -ge 30 ] 2>/dev/null && [ "${curve_min}" -lt "${start_pwm}" ] 2>/dev/null; then
        curve_min="${start_pwm}"
      fi
      [ -n "${DISK_FANS[${key}]+x}" ] && DISK_FAN_MIN["${key}"]="${_mintemp}"

      cat <<YAML
  - id: "curve_${hw_idx}_${fan_idx}"
    linear:
      sensor: ${FAN_SENSOR_ID[${key}]:-cpu_temp}
      steps:
        ${_mintemp}: ${curve_min}
        ${_midtemp}: ${_pwm_mid}
        ${_maxtemp}: ${_pwm_max}
YAML
    done

    cat <<YAML

fanController:
  adjustmentTickRate: 2000ms
  tempRollingWindowSize: 5
YAML
  } >"${FAN2GO_CONF}"

  # fan2go reads the disk files from its start: they must hold a value by then.
  update_disk_sensors
}

FAN2GO_PID=""
FAN2GO_WATCHER_PID=""
FAN2GO_LOG="/tmp/fan2go.log"

# Parse fan2go log for boundary lines and persist startPwm:maxPwm to
# /etc/fan2go/startpwm.conf as "fan_id=startPwm:maxPwm" lines.
# Uses two log patterns:
#   "PWM settings of fan 'ID': Min M, Start S, Max X"  — after DB reuse
#   "Fan ID: Analysis boundaries detected ... Start S, Max X" — after live sweep
# A fan whose analysis found nothing turning ends its fan2go controller with
#   "Something went wrong: fan ID: unable to detect start boundary, no spinning PWM found"
# (about 40s after the start): it goes into NOFAN_FILE for the daemon to hand back, and
# counts as seen.
# Runs in background after fan2go starts; exits once all fans are seen or 120s timeout.
watch_fan2go_pwm() {
  local log_offset="${1:-0}" conf="/etc/fan2go/startpwm.conf"
  local expected="${#FAN_CHANNELS[@]}" elapsed=0
  local -A handed=()

  while [ "${elapsed}" -lt 120 ]; do
    sleep 3
    elapsed=$(( elapsed + 3 ))
    [ -f "${FAN2GO_LOG}" ] || continue

    local tmp_conf="" seen=0 saved=0
    local -A start_map=() max_map=() nofan_map=()

    while IFS= read -r line; do
      local fid
      if [[ "${line}" =~ PWM\ settings\ of\ fan\ \'([^\']+)\'.*Start\ ([0-9]+),\ Max\ ([0-9]+) ]]; then
        fid="${BASH_REMATCH[1]}"
        start_map["${fid}"]="${BASH_REMATCH[2]}"
        max_map["${fid}"]="${BASH_REMATCH[3]}"
      elif [[ "${line}" =~ Fan\ ([^:]+):\ Analysis\ boundaries\ detected.*Start\ ([0-9]+),\ Max\ ([0-9]+) ]]; then
        fid="${BASH_REMATCH[1]}"
        start_map["${fid}"]="${BASH_REMATCH[2]}"
        max_map["${fid}"]="${BASH_REMATCH[3]}"
      elif [[ "${line}" =~ Something\ went\ wrong:\ fan\ ([^:]+):\ unable\ to\ detect\ start\ boundary,\ no\ spinning\ PWM\ found ]]; then
        nofan_map["${BASH_REMATCH[1]}"]=1
      fi
    done < <(tail -n +"$(( log_offset + 1 ))" "${FAN2GO_LOG}" 2>/dev/null)

    for chan in "${FAN_CHANNELS[@]}"; do
      local hi ni fid
      hi="$(echo "${chan}" | sed 's/hwmon\([0-9]*\)\/.*/\1/')"
      ni="$(echo "${chan}" | sed 's/.*pwm\([0-9]*\)/\1/')"
      fid="fan_${hi}_${ni}"
      if [ -n "${nofan_map[${fid}]:-}" ]; then
        if [ -z "${handed[${fid}]:-}" ]; then
          handed["${fid}"]=1
          local key
          key="$(fan_curve_key "${hi}" "${ni}")"
          mkdir -p "${PWM_STATE_DIR}"
          fan_has_no_fan "${key}" || echo "${key}" >>"${NOFAN_FILE}"
          : >"${NOFAN_FLAG}"
        fi
        seen=$(( seen + 1 ))
        continue
      fi
      local sp="${start_map[${fid}]:-}" mp="${max_map[${fid}]:-}"
      [ -n "${sp}" ] && [ -n "${mp}" ] || continue
      tmp_conf+="${fid}=${sp}:${mp}"$'\n'
      seen=$(( seen + 1 ))
      saved=$(( saved + 1 ))
    done

    if [ "${seen}" -ge "${expected}" ]; then
      # Only when it changed: /etc is on the disks, and a write there wakes them.
      if [ "${saved}" -gt 0 ] && [ "$(cat "${conf}" 2>/dev/null)" != "${tmp_conf%$'\n'}" ]; then
        mkdir -p /etc/fan2go
        printf '%s' "${tmp_conf}" >"${conf}"
        echo "Saved startPwm/maxPwm for ${saved} fan(s) to ${conf}"
      fi
      break
    fi
  done
}

stop_fan2go() {
  if [ -n "${FAN2GO_WATCHER_PID}" ]; then
    # The /proc test spares DSM's bash its BASH_ERR syslog line for a pid that is gone.
    [ -d "/proc/${FAN2GO_WATCHER_PID}" ] && kill "${FAN2GO_WATCHER_PID}" 2>/dev/null
    wait "${FAN2GO_WATCHER_PID}" 2>/dev/null || true
    FAN2GO_WATCHER_PID=""
  fi
  if [ -n "${FAN2GO_PID}" ]; then
    [ -d "/proc/${FAN2GO_PID}" ] && kill -9 "${FAN2GO_PID}" 2>/dev/null
    wait "${FAN2GO_PID}" 2>/dev/null || true
    FAN2GO_PID=""
  fi
}

# The database from the disks into /run, unless fan2go already has one there.
fan2go_db_load() {
  mkdir -p "${FAN2GO_DB%/*}"
  [ -f "${FAN2GO_DB}" ] || [ ! -f "${FAN2GO_DB_DISK}" ] || cp -f "${FAN2GO_DB_DISK}" "${FAN2GO_DB}" 2>/dev/null || true
}

# Back to the disks, with fan2go stopped (bolt leaves a consistent file even
# after kill -9), and only when it changed - a write is what wakes them.
fan2go_db_save() {
  [ -f "${FAN2GO_DB}" ] || return 0
  [ -f "${FAN2GO_DB_DISK}" ] && [ "$(md5sum <"${FAN2GO_DB}")" = "$(md5sum <"${FAN2GO_DB_DISK}")" ] && return 0
  mkdir -p "${FAN2GO_DB_DISK%/*}"
  cp -f "${FAN2GO_DB}" "${FAN2GO_DB_DISK}.tmp" 2>/dev/null && mv -f "${FAN2GO_DB_DISK}.tmp" "${FAN2GO_DB_DISK}"
}

restart_fan2go() {
  stop_fan2go
  fan2go_db_save
  fan2go_db_load
  mkdir -p /etc/fan2go
  local log_offset=0
  [ -f "${FAN2GO_LOG}" ] && log_offset="$(wc -l <"${FAN2GO_LOG}" 2>/dev/null || echo 0)"
  "${FAN2GO_BIN}" --config "${FAN2GO_CONF}" --no-style >>"${FAN2GO_LOG}" 2>&1 &
  FAN2GO_PID=$!
  watch_fan2go_pwm "${log_offset}" &
  FAN2GO_WATCHER_PID=$!
}

RELOAD_FLAG="/run/arc-sensors.reload"
RELOAD_NEEDED=0
declare -A PWM_ENABLE_ORIG=()

reload_config() {
  RELOAD_NEEDED=1
}

# Restore pwm*_enable to its pre-manual-mode value for any fan that is now listed in
# FAN_EXCLUDE, handing it back to BIOS/hardware automatic control, and forget it so
# cleanup() no longer touches it. Call after load_task on reload (FAN_EXCLUDE must be current).
restore_excluded_pwm_enable() {
  local PWM_ENABLE
  for PWM_ENABLE in "${!PWM_ENABLE_ORIG[@]}"; do
    [[ "${PWM_ENABLE}" =~ hwmon([0-9]+)/pwm([0-9]+)_enable$ ]] || continue
    fan_is_excluded "$(fan_curve_key "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")" || continue
    restore_pwm_channel "${PWM_ENABLE}"
  done
}

init_fans() {
  apply_amd_tctl_offset
  # libsensors requires /etc/sensors3.conf — ensure it exists even if tgz was older
  [ -f /etc/sensors3.conf ] || touch /etc/sensors3.conf

  local _fan_found=0
  for _f in /sys/class/hwmon/hwmon*/fan[0-9]*_input; do
    [ -r "${_f}" ] && { _fan_found=1; break; }
  done
  if [ "${_fan_found}" -eq 0 ]; then
    echo "No fan detected, skipping fan control..."
    set_fan_conf "no"
    return 1
  fi

  set_fan_conf "yes"
  # Take scemd's fan mappings away before claiming the pwm channels below.
  strip_scemd_fan_config

  # Load FAN_EXCLUDE (+ curves) before touching pwm*_enable so excluded fans are left
  # entirely under BIOS/hardware automatic control.
  load_task

  # Only the channels fan2go will drive are switched to manual: a pwm channel with no
  # fan input, an excluded fan, a channel fan2go found no fan on and a chip left to the
  # firmware keep the firmware's control, instead of sitting in manual mode at a duty
  # nobody adjusts.
  discover_fans

  if [ "${#FAN_CHANNELS[@]}" -eq 0 ]; then
    if [ -n "${GUARDED_HWMONS}" ]; then
      # Temperatures and fan speeds stay visible (support_fan stays on); there is just
      # nothing for fan control to do, and retrying will not change that.
      echo "No PWM fans left for fan control, the board firmware keeps them."
      return 2
    fi
    echo "No controllable PWM fans found (no fan with a writable pwm channel), skipping fan control..."
    set_fan_conf "no"
    return 1
  fi

  take_manual_control
  save_fan_channels
  update_task
  return 0
}

start_fan2go() {
  local FanMode="${1:-${DEFAULT_FANMODE}}"
  generate_fan2go_config "${FanMode}"
  restart_fan2go
}

# Map DSM's fan_config_type_internal to a curve column index.
#
# The vocabulary is DSM's, not ours. The AdminCenter UI module emits exactly five values —
# fullfan, coolfan, quietfan, highfan, lowfan — and the labels in webman/texts/enu/strings
# show they are two different axes:
#
#   fullfan  "Full-speed mode"      loudest, always maximum
#   coolfan  "Cool mode"            higher speed, cooler, more noise
#   quietfan "Quiet mode"           lower speed, quieter, warmer
#   highfan  '3.5" hard disk mode'  disk-type profile, not a noise level
#   lowfan   '2.5" hard disk mode'  disk-type profile, not a noise level
#
# Only the first three describe fan aggressiveness, and they are the three curve columns.
# highfan/lowfan select a profile for the installed disk type and say nothing about how hard
# to run the fan, so mapping them onto a noise column would be a guess — they fall through
# to the default and get logged instead. (The DUAL_MODE_LOW/DUAL_MODE_HIGH pair in
# /usr/syno/etc/scemd.xml is that same disk-type axis, not full/cool/quiet.)
#
# Echoes "<mode index> <raw value>" so the caller can report an unrecognized value without
# this function keeping state: it runs in a command substitution, so any variable it set
# would be lost with the subshell and the warning would repeat on every tick.
fantype_to_mode() {
  local raw
  raw="$(/bin/get_key_value /etc/synoinfo.conf fan_config_type_internal 2>/dev/null)"
  case "${raw}" in
    fullfan)
      echo "0 ${raw}" ;;
    coolfan)
      echo "1 ${raw}" ;;
    quietfan)
      echo "2 ${raw}" ;;
    *)
      echo "${DEFAULT_FANMODE} ?${raw}" ;;
  esac
}

# Write mode index $1 into the 'Fancontrol 2.0' task's FANMODE line, used to adopt a mode
# from synoinfo into the task once. Only that one line is touched: the curves, comments
# and per-fan CURVE_*_<key> overrides around it are the user's and must come through
# untouched, which is why this rewrites the existing operation text rather than
# regenerating it.
persist_fan_mode() {
  local _mode="${1}"
  [[ "${_mode}" =~ ^[0-2]$ ]] || return 0
  [ -f "${ESYNOSCHEDULER_DB}" ] || return 0

  local _op
  _op="$(sqlite3 "${ESYNOSCHEDULER_DB}" "SELECT operation FROM task WHERE task_name='Fancontrol 2.0';" 2>/dev/null)"
  [ -n "${_op}" ] || return 0

  local _new
  if printf '%s\n' "${_op}" | grep -q '^FANMODE='; then
    _new="$(printf '%s\n' "${_op}" | sed "s/^FANMODE=.*/FANMODE=\"${_mode}\"/")"
  else
    _new="FANMODE=\"${_mode}\"
${_op}"
  fi

  # Nothing to do if the substitution changed nothing, so we never rewrite the row - and
  # never race arc-control writing the same task - on every poll tick.
  [ "${_new}" = "${_op}" ] && return 0

  sqlite3 "${ESYNOSCHEDULER_DB}" <<EOF 2>/dev/null || echo "arc-sensors: could not save FANMODE=${_mode} to the task" >&2
UPDATE task SET operation='$(printf '%s' "${_new}" | sed "s/'/''/g")' WHERE task_name='Fancontrol 2.0';
EOF
}

# Resolve the current fan mode index into the variable named by $1, warning once per
# distinct unrecognized fan_config_type_internal value (tracked in _FANTYPE_WARNED).
_FANTYPE_WARNED=""
read_fan_mode() {
  local _out_var="${1}" _idx _raw

  # FANMODE in the 'Fancontrol 2.0' task is the one store, so it wins outright. Nothing
  # writes synoinfo's fan_config_type_internal any more - not arc-control, and not DSM,
  # whose Fan Speed Mode selector neither saves to that key nor displays it, which is why
  # set_fan_conf stopped enabling the flags that render it.
  #
  # The key is still read once, but only when the task has no mode: that adopts a value
  # from a platform whose DSM does populate it, and persist_fan_mode writes it into the
  # task so the lookup does not repeat. Keeping a second copy in sync was the alternative,
  # and it could only drift from the task and then override it.
  if [[ "${FANMODE}" =~ ^[0-2]$ ]]; then
    printf -v "${_out_var}" '%s' "${FANMODE}"
    return
  fi

  read -r _idx _raw <<<"$(fantype_to_mode)"

  # Task has no mode but DSM has one: adopt it and record it in the task, so this is a
  # one-time migration rather than a lookup repeated forever.
  if [ "${_raw#\?}" = "${_raw}" ]; then
    persist_fan_mode "${_idx}"
    FANMODE="${_idx}"
    printf -v "${_out_var}" '%s' "${_idx}"
    return
  fi

  if [ "${_FANTYPE_WARNED}" != "${_raw}" ]; then
    _FANTYPE_WARNED="${_raw}"
    echo "arc-sensors: no fan mode set (FANMODE in the 'Fancontrol 2.0' task, or DSM's" >&2
    echo "arc-sensors: fan_config_type_internal), using default mode ${DEFAULT_FANMODE}" >&2
  fi
  printf -v "${_out_var}" '%s' "${_idx}"
}

main() {
  local FanBaseMode="" FansActive=0 NoFanTick=0 NoFanRetries=0 DiskTick=0

  # hwmon/pwm nodes can show up after this service starts (driver load ordering), so the
  # first look can legitimately come up empty. Retry every 6 ticks (30s) for ~5 minutes,
  # then give up: a box with no writable pwm channel has nothing to control, and idling
  # in a retry loop forever just wakes up to re-read the task. Exit 0 so systemd leaves
  # it stopped - the unit uses Restart=on-failure, so a clean exit is final.
  local NOFAN_MAX_RETRIES=10

  # fan2go ending on its own (crash, OOM kill, a config it rejects) leaves its fans in
  # manual mode at whatever duty it set last. The fans go back to the firmware at once
  # and fan2go is started again 30s later; after FAN2GO_MAX_DEATHS ends in a row, each
  # within 10 minutes of its start, the firmware keeps them and this exits.
  local FAN2GO_MAX_DEATHS=3 Fan2goDeaths=0 Fan2goRetryTick=0 Fan2goStarted=0 rc

  trap 'reload_config' HUP

  # Resolve the mode only after init_fans, since it runs load_task and that is what
  # populates FANMODE. Reading it earlier would always see an empty FANMODE and fall back
  # to synoinfo, so a mode set in the task would not apply until the first reload.
  init_fans
  rc=$?
  if [ "${rc}" -eq 0 ]; then
    FansActive=1
    read_fan_mode FanBaseMode
    echo "Fan mode at start: ${FanBaseMode} (0=Full-speed/fullfan, 1=Cool/coolfan, 2=Quiet/quietfan)"
    start_fan2go "${FanBaseMode}"
    Fan2goStarted=${SECONDS}
  elif [ "${rc}" -eq 2 ]; then
    cleanup
    return 0
  else
    read_fan_mode FanBaseMode
  fi

  while true; do
    sleep 5

    if [ "${FansActive}" -eq 0 ]; then
      NoFanTick=$(( NoFanTick + 1 ))
      if [ "${NoFanTick}" -ge 6 ]; then
        NoFanTick=0
        init_fans
        rc=$?
        if [ "${rc}" -eq 0 ]; then
          FansActive=1
          read_fan_mode FanBaseMode
          start_fan2go "${FanBaseMode}"
          Fan2goStarted=${SECONDS}
        elif [ "${rc}" -eq 2 ]; then
          cleanup
          return 0
        else
          NoFanRetries=$(( NoFanRetries + 1 ))
          if [ "${NoFanRetries}" -ge "${NOFAN_MAX_RETRIES}" ]; then
            echo "No controllable PWM fans after $(( NoFanRetries * 30 ))s, stopping fan control."
            # cleanup restores the pwm*_enable values init_fans switched to manual; the
            # INT/TERM/HUP trap does not fire on a normal return, so call it here.
            cleanup
            return 0
          fi
        fi
      fi
      continue
    fi

    # Fans set to disks: their sensor files every 30s, from Arc Control's collector,
    # which reads the disks once a minute.
    DiskTick=$(( DiskTick + 1 ))
    if [ "${DiskTick}" -ge 6 ]; then
      DiskTick=0
      update_disk_sensors
    fi

    # A channel fan2go's analysis found no fan on goes back to the firmware; fan2go runs on
    # for the others, and is not restarted: its next config leaves the channel out.
    if nofan_hand_back && [ "${#FAN_CHANNELS[@]}" -eq 0 ]; then
      echo "arc-sensors: no PWM fans left for fan control, the board firmware keeps them."
      cleanup
      return 0
    fi

    if [ -n "${FAN2GO_PID}" ] && [ ! -d "/proc/${FAN2GO_PID}" ]; then
      wait "${FAN2GO_PID}" 2>/dev/null
      rc=$?
      FAN2GO_PID=""
      stop_fan2go
      fan2go_db_save
      restore_all_pwm
      [ $(( SECONDS - Fan2goStarted )) -ge 600 ] && Fan2goDeaths=0
      Fan2goDeaths=$(( Fan2goDeaths + 1 ))
      if [ "${Fan2goDeaths}" -ge "${FAN2GO_MAX_DEATHS}" ]; then
        echo "arc-sensors: fan2go ended ${Fan2goDeaths} times in a row (last exit ${rc}), the board firmware keeps the fans."
        cleanup
        return 0
      fi
      echo "arc-sensors: fan2go ended (exit ${rc}), the fans are back with the board firmware; starting it again in 30s."
      Fan2goRetryTick=6
      continue
    fi

    if [ "${Fan2goRetryTick}" -gt 0 ]; then
      Fan2goRetryTick=$(( Fan2goRetryTick - 1 ))
      [ "${Fan2goRetryTick}" -eq 0 ] || continue
      load_task
      read_fan_mode FanBaseMode
      discover_fans
      if [ "${#FAN_CHANNELS[@]}" -eq 0 ]; then
        echo "arc-sensors: no PWM fans left for fan control, the board firmware keeps them."
        cleanup
        return 0
      fi
      take_manual_control
      save_fan_channels
      start_fan2go "${FanBaseMode}"
      Fan2goStarted=${SECONDS}
      continue
    fi

    # Curves and FANMODE are only re-read on an explicit reload, never polled. Saving in
    # arc-control restarts this service, so its changes are already live by the time the
    # next tick runs; polling the task added an sqlite3 fork every 5s to catch nothing.
    # A task edited by hand in DSM's Task Scheduler applies on the next restart, or
    # immediately via SIGHUP / touching RELOAD_FLAG.
    if [ "${RELOAD_NEEDED}" -eq 1 ] || [ -f "${RELOAD_FLAG}" ]; then
      echo "Reloading fan curves..."
      RELOAD_NEEDED=0
      rm -f "${RELOAD_FLAG}"
      load_task
      # load_task may have brought in a new FANMODE, so re-resolve before regenerating
      # rather than reusing the mode this loop started with.
      read_fan_mode FanBaseMode
      restore_excluded_pwm_enable
      discover_fans
      # A fan taken off FAN_EXCLUDE is claimed here; the others are claimed already.
      take_manual_control
      save_fan_channels
      generate_fan2go_config "${FanBaseMode}"
      restart_fan2go
      Fan2goStarted=${SECONDS}
    fi
  done
}

cleanup() {
  stop_fan2go
  fan2go_db_save
  # One line for a channel the watcher found no fan on just before the stop.
  nofan_hand_back
  # Every fan back to the firmware state take_manual_control noted.
  restore_all_pwm
}

# ExecStopPost of sensors.service: runs after every end of the daemon, a clean stop as
# much as a crash or kill -9, when none of its traps could run. Whatever is still on
# file in PWM_ORIG_FILE goes back to the firmware; after a clean stop that is nothing.
if [ "${1}" = "restore" ]; then
  fan2go_db_save
  restore_all_pwm
  exit 0
fi

# HUP is deliberately not in this list. It is the reload signal (arc-control
# sends it after saving curves), and main() installs its own HUP handler — but
# main() only gets there after init_fans(), which can run for a while on a slow
# hwmon probe. A HUP arriving in that window used to hit this trap instead and
# shut fan control down outright, so the reload handler is installed up front
# and main() merely re-affirms it.
trap 'reload_config' HUP
trap 'cleanup; exit' INT TERM
main
