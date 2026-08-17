#!/usr/bin/env bash
# pve-powersave.sh — AMD CPU Governor & EPP für Proxmox
# Optional: ./pve-powersave.sh [governor] [epp_profile]
# Defaults: powersave / balance_power

GOVERNOR="${1:-powersave}"
EPP_PROFILE="${2:-balance_power}"

for i in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
  printf '%s' "$GOVERNOR" > "$i" >/dev/null 2>&1
done

for i in /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference; do
  printf '%s' "$EPP_PROFILE" > "$i" >/dev/null 2>&1
done
