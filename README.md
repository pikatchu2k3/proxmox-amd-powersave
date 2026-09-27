# Proxmox Energiesparen: AMD `amd-pstate-epp` (Governor + EPP)

> Senkt den Leerlaufverbrauch von AMD-Ryzen-Hosts, indem der Proxmox-Standard
> `performance` durch `powersave` + einen EPP-Wert ersetzt wird. **Wie viel das bringt,
> hängt vom Gerät ab – bitte selbst messen (Abschnitt „Messen").**

| Thema | Details |
|-------|---------|
| Plattform | Proxmox VE 8/9, AMD Ryzen (Zen 2+) mit Treiber `amd-pstate-epp` (Kernel ≥ 6.5). Getestet: PVE 9.2, Kernel 7.0, Ryzen 7 8745HS |
| Wirkung | geringere Leistungsaufnahme bei wenig Last; Einsparung geräteabhängig (eigene Messung: `__ W → __ W` an der Steckdose, je 2×24 h) |
| Risiko | gering: Laufzeit-Einstellung, nach Neustart weg. **Kernel-Parameter** (Troubleshooting) und ASPM-Tuning haben eigene Risiken, siehe dort |
| Dauer | ca. 10 Minuten + 2–4 Tage Messung |

## Was passiert hier?

Der Proxmox-Kernel setzt `performance` als Standard-Governor
(pve-kernel README: `CONFIG_CPU_FREQ_DEFAULT_GOV_PERFORMANCE=y`). Mit dem Treiber
`amd-pstate-epp` bedeutet das:

- EPP (Energy Performance Preference) ist fest auf `performance` (0x00).
- **Aktive** Kerne fallen nicht unter den Nominaltakt (z. B. 3,8 GHz beim 8745HS). Boost bleibt möglich.
- **Leerlaufende** Kerne schlafen trotzdem in C-States. „Immer Maximaltakt" stimmt also nicht.

Mit `powersave` regelt die CPU (CPPC-Firmware) den Takt selbst, zwischen
`scaling_min_freq` und `scaling_max_freq`. Wie früh und wie hoch sie hochtaktet, bestimmt
der EPP-Wert. Unter `amd-pstate-epp` ist „powersave" also **keine** Taktbremse,
sondern die Voraussetzung dafür, dass EPP überhaupt wirkt.

## Schritt 1: Treiber und Modus prüfen

```bash
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver   # erwartet: amd-pstate-epp
cat /sys/devices/system/cpu/amd_pstate/status              # erwartet: active
cat /sys/firmware/acpi/pm_profile                          # 1=Desktop, 2=Mobile ok; 4/5/7=Server -> siehe Troubleshooting
```

| Ergebnis | Bedeutung | Weiter |
|---|---|---|
| `amd-pstate-epp` / `active` | passt | Schritt 2 |
| `amd-pstate` / `passive` oder `guided` | kein EPP; Governor `schedutil` regelt | Diese Anleitung passt nicht. `schedutil` ist dort die sparsame Wahl |
| `acpi-cpufreq` | alter Treiber | **Kein `powersave` setzen** (= Dauer-Mindesttakt). Erst Troubleshooting |

## Schritt 2: Ist-Zustand ansehen

```bash
cat /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors      # performance powersave
cat /sys/devices/system/cpu/cpufreq/policy*/scaling_governor | sort | uniq -c
cat /sys/devices/system/cpu/cpufreq/policy0/energy_performance_available_preferences
cat /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference | sort | uniq -c
```

Oder mit dem Skript: `pve-powersave.sh --status`

## Schritt 3: Testweise umstellen (bis zum nächsten Neustart)

Reihenfolge beachten: erst Governor, dann EPP. Unter `performance` lehnt der Kernel
andere EPP-Werte ab.

```bash
echo powersave            | tee /sys/devices/system/cpu/cpufreq/policy*/scaling_governor
echo balance_performance  | tee /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference
```

### EPP-Werte

| Profil | Wert | Verhalten | Einsatz |
|---|---|---|---|
| `performance` | 0x00 | taktet sofort hoch; unter Governor `performance` erzwungen | Proxmox-Standard |
| `balance_performance` | 0x80 | reagiert zügig, spart im Leerlauf | **Server mit VMs / Home Assistant (Empfehlung)** |
| `balance_power` | 0xBF | taktet später und niedriger hoch | genügsame Einzelrechner; auf Servern nur, wenn die Messung einen Vorteil zeigt |
| `power` | 0xFF | sehr zögerliches Hochtakten | **nicht für VM-Hosts**: spürbare Latenz, Ersparnis unsicher |

Die Einsparung zwischen `balance_performance` und `balance_power` ist klein. Der große
Schritt ist `performance` → `powersave`.

## Schritt 4: C-States prüfen

```bash
grep . /sys/devices/system/cpu/cpu0/cpuidle/state*/name   # AMD typisch: POLL C1 C2 C3
grep . /sys/devices/system/cpu/cpu0/cpuidle/state*/disable # alles 0
```

AMD-Systeme melden unter Linux ACPI-C-States bis **C3**. Das ist normal und keine
Einschränkung von Mini-PCs. Intel-Bezeichnungen wie C6/C8/C10 gibt es hier nicht.
Entscheidend ist, wie viel Zeit die Kerne im tiefsten State verbringen.

**Residency richtig messen** (10-s-Fenster, alle CPUs):

```bash
s() { cat /sys/devices/system/cpu/cpu[0-9]*/cpuidle/state3/time | awk '{t+=$1} END{printf "%d", t}'; }
a=$(s); sleep 10; b=$(s)
awk -v a="$a" -v b="$b" -v n="$(nproc)" 'BEGIN{printf "C3: %.1f %%\n", 100*(b-a)/(10*1e6*n)}'
```

Im Leerlauf sind ≥ 90 % üblich. Wenig C3 bedeutet: Etwas weckt die CPU. Dann hilft
kein Governor, sondern nur die Suche nach dem Verursacher (`top`, Gäste).

Falls nur POLL/C1 erscheinen: im BIOS „Global C-state Control" auf *Enabled/Auto* stellen
(bei AMD CBS meist unter *CPU Common Options*).

## Schritt 5: Dauerhaft einrichten

```bash
install -m 0755 pve-powersave.sh /usr/local/bin/pve-powersave.sh
pve-powersave.sh --dry-run powersave balance_performance   # zeigt, was passieren würde

cat > /etc/systemd/system/pve-powersave.service <<'EOF'
[Unit]
Description=CPU-Energiesparprofil (Governor + EPP)
# vor dem VM-Autostart, nach Diensten, die selbst Governor/EPP setzen
Before=pve-guests.service
After=tuned.service power-profiles-daemon.service
ConditionPathExists=/sys/devices/system/cpu/cpufreq/policy0

[Service]
Type=oneshot
ExecStart=/usr/local/bin/pve-powersave.sh powersave balance_performance
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now pve-powersave.service
systemctl status pve-powersave.service     # muss "OK: governor=… auf N/N Policies" zeigen
```

**Kein `After=multi-user.target`.** Zusammen mit `Before=pve-guests.service` entstünde
eine Ordnungsschleife.

**Nach Updates:** Die Werte leben nur im Kernel und werden bei jedem Boot neu gesetzt.
Kernel- und PVE-Updates ändern die Unit nicht. Scheitert das Skript, etwa weil ein neuer
Kernel einen anderen Modus nutzt, steht die Unit auf *failed* (`systemctl --failed`).
Läuft ein anderer Energie-Dienst (tuned, power-profiles-daemon, TLP), gewinnt der zuletzt
schreibende. Auf Proxmox also nur **ein** Werkzeug verwenden.

## Messen statt glauben

1. Messgerät zwischen Steckdose und **nur** diesem Host.
2. Gleiche Bedingungen: dieselben Gäste laufen, keine Backups/Updates/Scrubs im Messfenster.
3. Phase A (`pve-powersave.sh performance`) 24 h, Phase B (`pve-powersave.sh powersave balance_performance`) 24 h.
   Optional Phase C mit `balance_power`. Danach A und B **noch einmal**, um die Tag-zu-Tag-Streuung zu sehen.
4. Mittlere Leistung = Wh ÷ 24. Nur Unterschiede, die größer sind als die Streuung zwischen den zwei A-Tagen, zählen.
5. Ergebnis mit Gerät, Messdauer und Last veröffentlichen, z. B. „Ryzen 7 8745HS, PVE 9.2, 3 Gäste: A 1_,_ W, B 1_,_ W, Differenz _,_ W (−_ %)".

Zur Einordnung: 1 W Dauerlast = 8,76 kWh/Jahr.

## Was man auf einem Server **nicht** tun sollte

| Maßnahme | Warum nicht |
|---|---|
| `pcie_aspm=force` | Kernel-Doku: „may cause system lockups". Wirkungslos, wenn das BIOS ASPM an den Root-Ports abschaltet. Stattdessen: BIOS-Option, dann vorsichtig testen |
| `powertop --auto-tune` | legt auch USB (Zigbee-/Z-Wave-Sticks!), SATA-Links und NICs schlafen → Abbrüche |
| TLP / auto-cpufreq | Laptop-Werkzeuge, konkurrieren mit diesem Skript |
| EPP `power` | Latenz für VMs/Home Assistant, Ersparnis unsicher |
| `processor.max_cstate=…`, `idle=…` | kosten Strom (verbieten tiefe C-States) |
| `nvme_core.default_ps_max_latency_us=0` ohne Anlass | schaltet NVMe-Stromsparen (APST) ab; nur bei belegten NVMe-Aussetzern |

## Rückgängig machen

```bash
systemctl disable --now pve-powersave.service   # Werte bleiben bis zum Neustart!
/usr/local/bin/pve-powersave.sh performance      # sofort zurück zum Proxmox-Standard
rm /etc/systemd/system/pve-powersave.service /usr/local/bin/pve-powersave.sh
systemctl daemon-reload
```

## Troubleshooting

| Problem | Ursache / Lösung |
|---|---|
| `acpi-cpufreq` statt `amd-pstate-epp` | 1. BIOS: CPPC = Enabled. 2. `cat /sys/firmware/acpi/pm_profile`: Bei 0 (Unspecified) lädt amd-pstate nicht automatisch, bei 4/5/7 (Server) nicht auf Zen 2–4. 3. Dann Kernel-Parameter `amd_pstate=active` (in `/etc/kernel/cmdline` + `proxmox-boot-tool refresh` bzw. `/etc/default/grub` + `update-grub`). Mit Konsolenzugang testen |
| CPU bleibt auf Mindesttakt | Treiber prüfen (acpi-cpufreq + powersave = Mindesttakt). Sonst EPP in Richtung `balance_performance` und `scaling_max_freq` prüfen |
| `energy_performance_preference` fehlt | amd-pstate läuft im Modus passive/guided oder gar nicht (Schritt 1) |
| EPP-Schreiben: „Device or resource busy" | Governor steht noch auf `performance`. Erst Governor umstellen |
| Werte nach einiger Zeit wieder anders | anderer Dienst schreibt mit (tuned, power-profiles-daemon, TLP): `pve-powersave.sh --status` |
| C-States nur bis C1 | BIOS: Global C-state Control |

> Nicht mehr verwenden: `amd_pstate.shared_mem=1` (Parameter existiert nicht mehr) und
> `initcall_blacklist=acpi_cpufreq_init` (lässt keinen Treiber übrig, falls amd-pstate nicht lädt).

## Quellen

- Linux-Kernel: amd-pstate – https://docs.kernel.org/admin-guide/pm/amd-pstate.html
- Linux-Kernel: CPU Performance Scaling (Governors) – https://docs.kernel.org/admin-guide/pm/cpufreq.html
- Linux-Kernel: Kernel-Parameter – https://docs.kernel.org/admin-guide/kernel-parameters.html
- Quelltext: `drivers/cpufreq/amd-pstate.c` (EPP-Werte, performance-Policy)
- pve-kernel README (Standard-Governor): https://github.com/proxmox/pve-kernel/blob/master/README
- Proxmox-Forum: AMD pstate – https://forum.proxmox.com/threads/amd-pstate-driver-steps-and-discussion.118873/
