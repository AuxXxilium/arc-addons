#!/usr/bin/env bash
#
# Copyright (C) 2025 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

set_governor() {
  echo "CPUFreqScaling: Setting governor to ${GOVERNOR}"
  scaling_files=()
  for cpu in /sys/devices/system/cpu/cpu*; do
    [ -d "${cpu}/cpufreq" ] && scaling_files+=("${cpu}/cpufreq/scaling_governor")
  done
  if [ "${#scaling_files[@]}" -gt 0 ]; then
    echo "${GOVERNOR}" | tee "${scaling_files[@]}" > /dev/null
    echo "CPUFreqScaling: Governor set to ${GOVERNOR} for all CPUs"
  else
    echo "CPUFreqScaling: No CPUs with cpufreq support found"
  fi
}

all_cpus_set() {
  # No cpufreq policy yet is not "set": without the count this passed over
  # an empty set, and the governor was never written.
  found=0
  for cpu in /sys/devices/system/cpu/cpu*; do
    [ -d "${cpu}/cpufreq" ] || continue
    found=$((found + 1))
    [ "$(cat "${cpu}/cpufreq/scaling_governor" 2>/dev/null)" != "${GOVERNOR}" ] && return 1
  done
  [ "${found}" -gt 0 ]
}

echo "CPUFreqScaling: Starting CPU frequency scaling setup"
GOVERNOR="$(grep -o 'governor=[^ ]*' /proc/cmdline 2>/dev/null | cut -d'=' -f2)"

# Nothing to do is no failure: exit 1 made systemd (Restart=on-failure)
# start this again every 30s, for as long as the system ran.
if [ -z "${GOVERNOR}" ]; then
  echo "CPUFreqScaling: No governor specified, exiting"
  exit 0
fi

if [ "${GOVERNOR}" != "schedutil" ]; then
  REQUIRED_MODULES=("cpufreq_stats" "cpufreq_governor" "cpufreq_${GOVERNOR}")

  for MODULE in "${REQUIRED_MODULES[@]}"; do
    if ! lsmod | grep -qw "${MODULE}"; then
      MODULE_PATH="/usr/lib/modules/${MODULE}.ko"
      if [ -f "${MODULE_PATH}" ]; then
        insmod "${MODULE_PATH}" 2>/dev/null || echo "Failed to load module: ${MODULE}"
      fi
    fi
  done
fi

# With HWP (Intel Speed Shift) on, the processor picks its own clock across
# its whole range and the governor is not enforced: cores run below
# scaling_min_freq and above a scaling_max_freq cap, and every governor gives
# the same clocks. The Arc custom kernel turns HWP on where the firmware has no
# _PSS (dmesg "x86/hybrid: HWP enabled"); MSR_PM_ENABLE (0x770) bit 0 says so
# on any kernel. Nothing is written then; Arc Control's Energy Performance
# Preference is the setting that counts.
hwp_active() {
  local v
  dmesg 2>/dev/null | grep -q 'x86/hybrid: HWP enabled' && return 0
  grep -qw hwp /proc/cpuinfo 2>/dev/null && [ -r /dev/cpu/0/msr ] || return 1
  v="$(dd if=/dev/cpu/0/msr bs=8 count=1 skip=$((0x770)) iflag=skip_bytes 2>/dev/null | od -An -tu8 | tr -d ' \n')"
  [ -n "${v}" ] && [ $((v & 1)) -eq 1 ]
}
if hwp_active; then
  echo "CPUFreqScaling: HWP is active, the processor picks its own clock; governor ${GOVERNOR} not set"
  exit 0
fi

# The governor asked for: one chosen on Arc Control's Tuning page, which it
# keeps in /usr/local/etc/rc.d/S99governor.sh and which outranks the loader's,
# else the loader's from the kernel command line. Read again on every check,
# so a choice made there holds from the next check on.
OVERRIDE="/usr/local/etc/rc.d/S99governor.sh"
want_governor() {
  local g=""
  [ -f "${OVERRIDE}" ] && g="$(awk '/echo [a-z]+ > / {for (i = 1; i < NF; i++) if ($i == "echo") {print $(i + 1); exit}}' "${OVERRIDE}")"
  [ -n "${g}" ] && grep -qw "${g}" /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null || g="${CMDLINE_GOVERNOR}"
  echo "${g}"
}
CMDLINE_GOVERNOR="${GOVERNOR}"

# Set at start, then checked every 10s for two minutes: acpi-cpufreq is a
# module in DSM and can register after this service starts, and DSM's scemd
# switches the governor to performance or powersave on its own early after
# boot. It does not switch it again later, so after two minutes this ends
# (exit 0: Restart=on-failure does not start it again). Reading sysfs
# touches no disk.
for t in $(seq 0 10 120); do
  [ "${t}" -gt 0 ] && sleep 10
  GOVERNOR="$(want_governor)"
  all_cpus_set || set_governor
  # No cpufreq policy on any CPU after a minute: the kernel has no frequency
  # driver for this CPU (none loaded, or none for it), and none comes later.
  if [ "${t}" -eq 60 ] && ! ls -d /sys/devices/system/cpu/cpu*/cpufreq >/dev/null 2>&1; then
    echo "CPUFreqScaling: No CPU has cpufreq support after 60s, nothing to watch, exiting"
    exit 0
  fi
done

if all_cpus_set; then
  echo "CPUFreqScaling: All CPUs set to ${GOVERNOR}, done"
else
  echo "CPUFreqScaling: Not all CPUs took ${GOVERNOR} within 120s, giving up"
fi
exit 0
