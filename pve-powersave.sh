#!/usr/bin/env bash
# pve-powersave.sh — CPU-Governor und EPP setzen (AMD amd-pstate-epp, analog intel_pstate)
#
# Aufruf (rückwärtskompatibel zur ersten Fassung):
#   pve-powersave.sh [governor] [epp_profile]
#   Standard: powersave balance_power
#
# Zusätzliche Optionen (dürfen vor oder nach den Positionsargumenten stehen):
#   --status     nur anzeigen (Treiber, Modus, Governor/EPP je Policy, konkurrierende Dienste)
#   --dry-run    prüfen und anzeigen, was geändert würde, ohne zu schreiben
#   -h, --help   Hilfe
#
# Beispiele:
#   pve-powersave.sh                              # powersave + balance_power
#   pve-powersave.sh powersave balance_performance  # Empfehlung für latenzkritische Hosts
#   pve-powersave.sh performance                  # zurück zum Proxmox-Standard
#   pve-powersave.sh --dry-run powersave power
#
# Sicherheitsregel: 'powersave' wird nur mit amd-pstate-epp/intel_pstate gesetzt (dort
# dynamisch). Mit acpi-cpufreq & Co. hieße 'powersave' Dauer-Minimaltakt -> Abbruch.
#
# Exit-Codes: 0 = alles gesetzt/gewünschter Zustand
#             1 = mindestens ein Schreibvorgang fehlgeschlagen oder keine Root-Rechte
#             2 = ungültiger Aufruf/Wert
#             3 = keine cpufreq-Unterstützung (kein Treiber geladen)

set -u

CPUF=/sys/devices/system/cpu/cpufreq
PST=/sys/devices/system/cpu/amd_pstate
TAG=pve-powersave

MODE=apply
declare -a POS=()
for a in "$@"; do
  case "$a" in
    --status)  MODE=status ;;
    --dry-run|-n) MODE=dryrun ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    -*) echo "$TAG: unbekannte Option: $a (siehe --help)" >&2; exit 2 ;;
    *) POS+=("$a") ;;
  esac
done
if [ "${#POS[@]}" -gt 2 ]; then
  echo "$TAG: zu viele Argumente. Aufruf: $0 [governor] [epp_profile] [--dry-run|--status]" >&2
  exit 2
fi
GOVERNOR="${POS[0]:-powersave}"
EPP_GIVEN=0; [ "${#POS[@]}" -ge 2 ] && EPP_GIVEN=1
EPP_PROFILE="${POS[1]:-balance_power}"

# ---------------------------------------------------------------- Logging ---
# Unter systemd landet stdout/stderr ohnehin im Journal; interaktiv zusätzlich syslog.
log() { # stufe text
  local lvl=$1; shift
  case "$lvl" in
    info) printf '%s: %s\n' "$TAG" "$*" ;;
    *)    printf '%s: %s: %s\n' "$TAG" "$lvl" "$*" >&2 ;;
  esac
  if [ -z "${INVOCATION_ID:-}" ] && [ "$MODE" = apply ] && command -v logger >/dev/null 2>&1; then
    logger -t "$TAG" -- "$lvl: $*" 2>/dev/null || true
  fi
}
rd() { local v; v=$(cat "$1" 2>/dev/null) || v=""; printf '%s' "${v:--}"; }
mhz() { local v; v=$(rd "$1"); case "$v" in ''|*[!0-9]*) printf -- '-' ;; *) printf '%s' $((v / 1000)) ;; esac; }

# ------------------------------------------------------------ Umgebung -----
shopt -s nullglob
POLICIES=("$CPUF"/policy*)
if [ "${#POLICIES[@]}" -eq 0 ]; then
  log FEHLER "keine cpufreq-Policies unter $CPUF - kein Frequenztreiber geladen (BIOS: CPPC? Kernel: amd_pstate=?)."
  exit 3
fi
P0=${POLICIES[0]}
DRIVER=$(rd "$P0/scaling_driver")
PMODE=$(rd "$PST/status")
AVAIL_GOV=$(rd "$P0/scaling_available_governors")
AVAIL_EPP=$(rd "$P0/energy_performance_available_preferences")
HAS_EPP=0; [ -e "$P0/energy_performance_preference" ] && HAS_EPP=1

conflicting_services() {
  local s out=""
  command -v systemctl >/dev/null 2>&1 || return 0
  for s in tuned power-profiles-daemon tlp auto-cpufreq; do
    [ "$(systemctl is-active "$s" 2>/dev/null)" = active ] && out="$out $s"
  done
  printf '%s' "${out# }"
}

show_status() {
  local p
  printf 'Treiber: %s   amd_pstate-Modus: %s   dynamic_epp: %s\n' "$DRIVER" "$PMODE" "$(rd "$PST/dynamic_epp")"
  printf 'Governors verfügbar: %s\n' "$AVAIL_GOV"
  printf 'EPP verfügbar:       %s\n' "$([ "$HAS_EPP" -eq 1 ] && echo "$AVAIL_EPP" || echo 'nicht vorhanden')"
  printf '%-9s %-12s %-20s %-9s %-9s\n' policy governor epp min_MHz max_MHz
  for p in "${POLICIES[@]}"; do
    printf '%-9s %-12s %-20s %-9s %-9s\n' "${p##*/}" "$(rd "$p/scaling_governor")" \
      "$(rd "$p/energy_performance_preference")" \
      "$(mhz "$p/scaling_min_freq")" "$(mhz "$p/scaling_max_freq")"
  done
  local c; c=$(conflicting_services)
  [ -n "$c" ] && printf 'ACHTUNG: aktive Dienste, die Governor/EPP ebenfalls setzen: %s\n' "$c"
  return 0
}

if [ "$MODE" = status ]; then
  show_status
  exit 0
fi

# ------------------------------------------------------------ Prüfungen ----
case "$DRIVER" in
  amd-pstate-epp) : ;;
  amd-pstate)   log WARNUNG "amd-pstate im Modus '$PMODE': kein EPP; Governor regelt (z. B. schedutil). EPP-Teil entfällt." ;;
  acpi-cpufreq) log WARNUNG "acpi-cpufreq aktiv: kein EPP. BIOS (CPPC) und ACPI-PM-Profil prüfen, bevor Kernel-Parameter gesetzt werden." ;;
  *)            log WARNUNG "Treiber '$DRIVER' - nicht getestet." ;;
esac

case " $AVAIL_GOV " in
  *" $GOVERNOR "*) : ;;
  *) log FEHLER "Governor '$GOVERNOR' nicht verfügbar. Möglich: $AVAIL_GOV"; exit 2 ;;
esac

# Nur bei amd-pstate-epp / intel_pstate (aktiv) ist 'powersave' eine dynamische Policy.
# Bei acpi-cpufreq, amd-pstate (passive/guided), intel_cpufreq ist 'powersave' der
# generische Governor und KLEMMT den Takt dauerhaft auf scaling_min_freq.
if [ "$GOVERNOR" = powersave ]; then
  case "$DRIVER" in
    amd-pstate-epp|intel_pstate) : ;;
    *)
      if [ "${PVE_POWERSAVE_FORCE:-0}" != 1 ]; then
        log FEHLER "Treiber '$DRIVER': 'powersave' würde den Takt dauerhaft auf das Minimum setzen. Stattdessen z. B. 'schedutil' verwenden (verfügbar: $AVAIL_GOV). Erzwingen nur mit PVE_POWERSAVE_FORCE=1."
        exit 2
      fi
      log WARNUNG "PVE_POWERSAVE_FORCE=1: 'powersave' mit '$DRIVER' = Minimaltakt." ;;
  esac
fi

DO_EPP=1
if [ "$HAS_EPP" -eq 0 ]; then
  DO_EPP=0
  [ "$EPP_GIVEN" -eq 1 ] && log WARNUNG "EPP '$EPP_PROFILE' angefordert, aber kein energy_performance_preference vorhanden (Treiber $DRIVER, Modus $PMODE) - übersprungen."
elif [ "$GOVERNOR" = performance ]; then
  # amd-pstate erzwingt unter 'performance' EPP=0 und lehnt andere Werte mit EBUSY ab.
  DO_EPP=0
  if [ "$EPP_GIVEN" -eq 1 ] && [ "$EPP_PROFILE" != performance ]; then
    log WARNUNG "Governor 'performance' erzwingt EPP 'performance' - '$EPP_PROFILE' wird nicht gesetzt."
  fi
else
  case "$EPP_PROFILE" in
    ''|*[!0-9]*)
      case " $AVAIL_EPP " in
        *" $EPP_PROFILE "*) : ;;
        *) log FEHLER "EPP '$EPP_PROFILE' nicht verfügbar. Möglich: $AVAIL_EPP"; exit 2 ;;
      esac ;;
    *)
      if [ "$EPP_PROFILE" -gt 255 ]; then log FEHLER "EPP-Zahl muss 0..255 sein."; exit 2; fi ;;
  esac
  [ "$EPP_PROFILE" = power ] && log WARNUNG "EPP 'power' (0xFF) verzögert Hochtakten deutlich - auf VM-Hosts nicht empfohlen."
fi

[ "$(rd "$PST/dynamic_epp")" = enabled ] && [ "$DO_EPP" -eq 1 ] && \
  log WARNUNG "amd_pstate dynamic_epp ist aktiv und kann den EPP-Wert später selbst ändern."

CONFL=$(conflicting_services)
[ -n "$CONFL" ] && log WARNUNG "aktive Dienste setzen Governor/EPP ebenfalls: $CONFL - der zuletzt schreibende gewinnt (z. B. nach Update-Neustart)."

if [ "$MODE" = apply ] && [ "$(id -u)" -ne 0 ]; then
  log FEHLER "Root-Rechte nötig (sysfs). Mit sudo ausführen oder --dry-run/--status nutzen."
  exit 1
fi

# ----------------------------------------------------------- Anwenden ------
# Schreibt $2 nach $1 und liest zurück. Rückgabe 0 = Zielwert steht drin.
write_sysfs() {
  local f=$1 val=$2 cur err
  cur=$(rd "$f")
  if [ "$cur" = "$val" ]; then return 0; fi
  if [ "$MODE" = dryrun ]; then
    printf '  würde setzen: %s: %s -> %s\n' "$f" "$cur" "$val"
    return 0
  fi
  if ! err=$( { printf '%s' "$val" > "$f"; } 2>&1 ); then
    log FEHLER "$f: Schreiben von '$val' fehlgeschlagen: ${err:-unbekannt}"
    return 1
  fi
  cur=$(rd "$f")
  # Zahlen-EPP wird vom Kernel ggf. als Name zurückgemeldet - dann nicht als Fehler werten.
  case "$val" in
    ''|*[!0-9]*) [ "$cur" = "$val" ] || { log FEHLER "$f: steht nach dem Schreiben auf '$cur' statt '$val'"; return 1; } ;;
  esac
  return 0
}

fail=0; ok_g=0; ok_e=0; n=${#POLICIES[@]}
# Reihenfolge ist wichtig: erst Governor (powersave), dann EPP.
for p in "${POLICIES[@]}"; do
  if write_sysfs "$p/scaling_governor" "$GOVERNOR"; then ok_g=$((ok_g + 1)); else fail=1; fi
done
if [ "$DO_EPP" -eq 1 ]; then
  for p in "${POLICIES[@]}"; do
    if write_sysfs "$p/energy_performance_preference" "$EPP_PROFILE"; then ok_e=$((ok_e + 1)); else fail=1; fi
  done
fi

epp_txt="EPP unverändert"
[ "$DO_EPP" -eq 1 ] && epp_txt="EPP=$EPP_PROFILE auf $ok_e/$n"
pfx=""; [ "$MODE" = dryrun ] && pfx="[dry-run] "
if [ "$fail" -eq 0 ]; then
  log info "${pfx}OK: governor=$GOVERNOR auf $ok_g/$n Policies, $epp_txt (Treiber $DRIVER, Modus $PMODE)"
else
  log FEHLER "${pfx}unvollständig: governor=$GOVERNOR auf $ok_g/$n Policies, $epp_txt (Treiber $DRIVER, Modus $PMODE)"
fi
exit "$fail"
