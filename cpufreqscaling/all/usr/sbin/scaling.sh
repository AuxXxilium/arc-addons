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

# Set at start, checked every 10s for the first minute (acpi-cpufreq is a
# module in DSM and can register after this service starts), then every 30s
# for as long as the system runs: DSM's scemd switches the governor to
# performance or powersave on its own, at some event after boot, and the
# choice was lost until the next reboot. Reading sysfs touches no disk.
ok=0
for t in 0 10 20 30 40 50 60; do
  [ "${t}" -gt 0 ] && sleep 10
  GOVERNOR="$(want_governor)"
  if all_cpus_set; then
    ok=$((ok + 1))
    [ "${ok}" -ge 2 ] && break
  else
    ok=0
    set_governor
  fi
done

# No cpufreq policy on any CPU after a minute: the kernel has no frequency
# driver for this CPU (none loaded, or none for it), and none comes later.
# Stop here rather than trying, and logging it, every 30s for good.
policies=0
for cpu in /sys/devices/system/cpu/cpu*; do
  [ -d "${cpu}/cpufreq" ] && policies=$((policies + 1))
done
if [ "${policies}" -eq 0 ]; then
  echo "CPUFreqScaling: No CPU has cpufreq support after 60s, nothing to watch, exiting"
  exit 0
fi

if all_cpus_set; then
  echo "CPUFreqScaling: All CPUs set to ${GOVERNOR}, watching"
else
  echo "CPUFreqScaling: Not all CPUs took ${GOVERNOR} within 60s, watching"
fi

while true; do
  sleep 30
  GOVERNOR="$(want_governor)"
  all_cpus_set && continue
  echo "CPUFreqScaling: governor changed to $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null), setting ${GOVERNOR} again"
  set_governor
done
