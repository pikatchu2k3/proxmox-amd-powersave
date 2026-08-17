# ⚡ Proxmox Energiesparen: AMD CPU Governor & C-States

> **Bis zu 53% Stromersparnis im Idle** — ohne Leistungsverlust. Getestet auf Proxmox VE mit AMD Ryzen.

---

## 📋 Überblick

| Thema | Details |
|-------|---------|
| **Plattform** | Proxmox VE 7/8 mit AMD Ryzen (Intel mit `intel_pstate` analog) |
| **Einsparung** | ca. 2–7 Watt im Leerlauf (typisch 30–53%) |
| **Risiko** | Kein — jederzeit reversibel |
| **Dauer** | ca. 10 Minuten |

### Was passiert hier?

Proxmox nutzt standardmäßig den `performance`-Governor — die CPU läuft **immer mit max. Taktfrequenz**, auch im Leerlauf. Mit `powersave` + `amd-pstate-epp` wird die Taktfrequenz dynamisch geregelt.

---

## 🔧 Schritt 1: Treiber prüfen

```bash
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver
```

**Erwartet:** `amd-pstate-epp` (bei modernen AMD Ryzen) oder `amd-pstate`

> ⚠️ Steht dort `acpi-cpufreq`, funktioniert dieser Guide trotzdem — die Schritte sind analog.

---

## 📊 Schritt 2: Verfügbare Governors & EPP anzeigen

```bash
# Governors
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors
# Meist: performance powersave

# Aktueller Governor (Proxmox-Standard: performance)
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor

# EPP-Profile (nur bei amd-pstate-epp)
cat /sys/devices/system/cpu/cpufreq/policy0/energy_performance_available_preferences
# Meist: default performance balance_performance balance_power power
```

---

## ⚡ Schritt 3: Energiesparmodus aktivieren (zum Testen)

```bash
# Governor auf powersave
echo "powersave" | tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor

# EPP auf balance_power (empfohlen für Homelab)
echo "balance_power" | tee /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference
```

### EPP-Profile im Vergleich

| Profil | Verhalten | Empfehlung |
|--------|-----------|------------|
| `performance` | Volle Leistung immer | Proxmox-Standard |
| `balance_performance` | Leistung bevorzugt, etwas Einsparung | |
| **`balance_power`** | **Ausgewogen** | ✅ **Homelab-Empfehlung** |
| `power` | Maximale Einsparung | Spürbar langsamer |

### Verifying

```bash
# Aktueller Governor
cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor

# Taktfrequenz in Echtzeit beobachten
watch grep \"cpu MHz\" /proc/cpuinfo
```

> 💡 **Tipp:** Stromverbrauch vorher/nachher messen! Typische Einsparung: 2–5 Watt im Leerlauf.

---

## ❄️ Schritt 4: C-States prüfen

C-States sind die tieferen Energiesparmodi der CPU:

```bash
cat /sys/devices/system/cpu/cpu0/cpuidle/state*/name
# z.B.: POLL, C1, C2, C3
```

### C-State-Übersicht

| C-State | Bedeutung | Einsparung |
|---------|-----------|------------|
| C0 | CPU aktiv | — |
| C1/C2 | Leicht reduziert | Minimal |
| C3 | Takt gestoppt, Cache geleert | Gut |
| C6/C8 | Spannung fast 0V | Sehr gut |

> ℹ️ **Mini-PCs** (Beelink, Intel NUC etc.) unterstützen oft nur bis C3 — das ist normal und bereits ein gutes Ergebnis. 90% C3-Zeit im Leerlauf ist optimal.

### C-States im BIOS aktivieren

Falls C6/C8 nicht verfügbar ist, prüfe im BIOS:

```
Advanced → AMD CBS → CPU Common Options → Global C-state Control
```

> ⚠️ **Optional aber empfohlen:** C-States so hoch wie möglich aktivieren.

---

## 🚀 Schritt 5: Dauerhaft einrichten

### Skript erstellen

```bash
cat > /usr/local/bin/pve-powersave.sh << 'EOF'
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
EOF
chmod +x /usr/local/bin/pve-powersave.sh
```

> 💡 **Optional:** Parameter übergeben — `./pve-powersave.sh performance performance`

### systemd-Service anlegen

```bash
cat > /etc/systemd/system/pve-powersave.service << 'EOF'
[Unit]
Description=Proxmox Power Saving (AMD pstate-epp)
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/pve-powersave.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
```

### Aktivieren

```bash
systemctl daemon-reload
systemctl enable --now pve-powersave.service
systemctl status pve-powersave.service
```

---

## ↩️ Rückgängig machen

```bash
# Service deaktivieren (nach Neustart alles zurückgesetzt)
systemctl disable --now pve-powersave.service

# Sofort zurücksetzen
echo "performance" | tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor
echo "performance" | tee /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference
```

---

## 🔍 Troubleshooting

| Problem | Lösung |
|---------|--------|
| `scaling_driver` zeigt `acpi-cpufreq` | Kernel-Parameter prüfen (siehe unten) |
| CPU bleibt auf Min-Takt | EPP-Profil auf `balance_power` wechseln |
| Keine `energy_performance_preference` | `amd-pstate-epp` Treiber nicht aktiv |
| C-States nur bis C1 | BIOS prüfen: Global C-state Control |

### amd-pstate aktivieren (falls noch acpi-cpufreq)

```bash
# /etc/kernel/cmdline (UEFI) oder /etc/default/grub
# Diese Parameter anhängen:
initcall_blacklist=acpi_cpufreq_init amd_pstate.shared_mem=1

# Danach:
proxmox-boot-tool refresh   # UEFI
# oder
update-grub                  # GRUB

reboot
```

---

## 📚 Quellen

- [AMD pstate driver — Proxmox Forum](https://forum.proxmox.com/threads/amd-pstate-driver-steps-and-discussion.118873/)
- [Linux Kernel: amd-pstate](https://docs.kernel.org/5.17/admin-guide/pm/amd-pstate.html)
- [CPUFreq Governors](https://www.kernel.org/doc/Documentation/cpu-freq/governors.txt)

---

## 📄 Lizenz

MIT — frei nutzbar.Kein Support, keine Haftung.
