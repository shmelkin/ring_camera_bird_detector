# Vogelcam – Ring Indoor Cam (2. Gen.) → Vogelerkennung → Push aufs Handy

```
Ring-Cloud ──► ring-mqtt (RTSP) ──► Frigate (OpenVINO, nur "bird") ──► Clips/Snapshots ──► NAS (SMB)
                                        │
                                        └─ MQTT ──► notifier ──► ntfy ──► Handy
```

Alles läuft in **einem unprivilegierten Debian-LXC** auf Proxmox mit Docker.
Ressourcen: 2 Kerne, 2 GB RAM, 12 GB Disk. Erwartete Last etwa 0,3–0,6 Kerne, ohne iGPU vor allem fürs Dekodieren.

## Ordner

| Pfad | Inhalt |
|---|---|
| `proxmox/setup-host.sh` | Auf dem Proxmox-Host: SMB-Mount, Zugangsdaten, LXC, Installation |
| `lxc/install-docker.sh` | Läuft automatisch im LXC: Docker, `.env`, Autostart-Dienst |
| `stack/` | docker-compose, Frigate-, ring-mqtt- und MQTT-Konfiguration, Benachrichtigungsdienst |

## Sicherheit der Zugangsdaten

- **NAS-Login** liegt nur auf dem Proxmox-Host in `/root/.smbcredentials-vogelcam` (Rechte `600`, root).
  Er steht nicht in der fstab und nicht im LXC. Der Container bekommt nur den fertig gemounteten Ordner.
- **Ring** speichert nach dem Login nur einen Refresh-Token in `/opt/vogelcam/ring-mqtt/ring-state.json` (Ordner `700`).
  Dein Ring-Passwort wird nirgends gespeichert.
- **ntfy-Topic** und optionaler Token stehen in `/opt/vogelcam/.env` (Rechte `600`).
- Mosquitto und der RTSP-Stream sind nur im internen Docker-Netz erreichbar. Nach außen offen sind nur
  Port 8971 (Frigate, mit Login) und 55123 (Ring-Login).

## Installation

**1. NAS vorbereiten:** Auf dem NAS SMB aktivieren und einen eigenen Benutzer mit Schreibrecht auf die Freigabe anlegen.
Beispiel FRITZ!Box als NAS: Heimnetz → Speicher (NAS) → „Speicher (NAS) aktiv“, Benutzer unter System → FRITZ!Box-Benutzer mit
Recht „Zugang zu NAS-Inhalten“. Die Freigabe heißt dort standardmäßig `FRITZ.NAS`, und der USB-Datenträger liegt als Unterordner darin.

**2. Repository auf den Proxmox-Host holen:**

```bash
git clone https://github.com/shmelkin/ring_camera_bird_detector.git /root/vogelcam
```

**3. Werte oben in `proxmox/setup-host.sh` anpassen:**
- Pflicht: `NAS_HOST` und `NAS_SHARE`. Das Skript bricht ab, solange dort `CHANGE_ME` steht.
- Optional: `NAS_SUBDIR`, `CTID`, `CT_STORAGE`, `BRIDGE`, Ressourcen.
- `CTID` leer lassen, dann nimmt das Skript die nächste freie ID. Für spätere Wiederholungen des Skripts die vergebene ID dort eintragen.

Beispiel FRITZ!Box: `NAS_SHARE="FRITZ.NAS"` und `NAS_SUBDIR="USB-Stick/vogelcam"`.

In allen Befehlen unten steht `<CTID>` für die ID des LXC. Das Skript gibt sie am Ende aus.

**4. Auf dem Proxmox-Host ausführen:**

```bash
cd /root/vogelcam && bash proxmox/setup-host.sh
```

Das Skript fragt einmal nach NAS-Benutzer und Passwort. Am Ende zeigt es die IP des LXC an.

**5. Bei Ring anmelden:** `http://<LXC-IP>:55123` öffnen, mit dem Ring-Konto anmelden und den 2FA-Code eingeben.
Danach die Kamera-ID prüfen:

```bash
pct exec <CTID> -- docker exec vogelcam-mosquitto-1 sh -c "timeout 10 mosquitto_sub -t 'ring/#' -v" | grep -i rtsp
```

Erwartet wird etwas wie `rtsp://…:8554/0123456789ab_live`. Die ID ist normalerweise die MAC-Adresse der Kamera
ohne Doppelpunkte, klein geschrieben. Trage sie in `/opt/vogelcam/frigate/config.yml` statt `CAMERA_ID` ein
und starte Frigate neu:

```bash
pct exec <CTID> -- bash -c "cd /opt/vogelcam && docker compose restart frigate"
```

**6. Frigate öffnen:** `https://<LXC-IP>:8971`. Das Admin-Passwort steht beim ersten Start im Log:

```bash
pct exec <CTID> -- bash -c "docker logs vogelcam-frigate-1 2>&1 | grep -i -A3 password"
```

Der Benutzer heißt `admin`. Steht kein Passwort mehr im Log, `auth: { reset_admin_password: true }` in die
Frigate-Konfiguration schreiben, Frigate neu starten, Passwort auslesen und den Eintrag wieder entfernen.

**7. Handy einrichten:** App **ntfy** (Android/iOS) installieren und das Topic abonnieren, das hier ausgegeben wird:

```bash
pct exec <CTID> -- grep NTFY_URL /opt/vogelcam/.env
```

Optional `FRIGATE_PUBLIC_URL=https://<LXC-IP>:8971` in die `.env` eintragen. Dann öffnet ein Antippen der
Benachrichtigung direkt Frigate. Danach: `pct exec <CTID> -- systemctl restart vogelcam`.

## Auch Personen und Gesichter erkennen (optional)

1. In `frigate/config.yml` unter `objects.track` und `review.alerts.labels` zusätzlich `person` eintragen.
2. Gesichtserkennung (Frigate 0.16 oder neuer) als eigenen Block ergänzen:
   ```yaml
   face_recognition:
     enabled: true
     model_size: small
   ```
   Personen lernst du in der Frigate-Oberfläche unter **Face Library** an. Für Gesichter sollte `detect`
   mindestens 1280×720 sein, das kostet mehr CPU.
3. Für Pushes bei Personen in `.env` `LABELS=bird,person` setzen.
4. `pct exec <CTID> -- systemctl restart vogelcam`

Hinweis: Filmt die Kamera auch Besucher oder Nachbarn, fallen Gesichtsdaten unter die DSGVO.

## Wo landet was auf dem NAS?

```
<Freigabe>/<NAS_SUBDIR>/
├── .nas-mounted        Marker-Datei, bitte nicht löschen
├── recordings/         Videoclips (nur rund um Vogel-Ereignisse, 30 Tage)
├── clips/              Snapshots und Vorschaubilder (30 Tage)
└── exports/            Manuell aus der UI exportierte Videos
```

Die Frigate-Datenbank bleibt bewusst lokal im LXC, weil SQLite auf SMB nicht zuverlässig funktioniert.

## Ressourcen weiter senken

- **Intel-iGPU durchreichen** (größter Effekt): In der Proxmox-UI unter CT → Ressourcen → Hinzufügen → Gerät
  `/dev/dri/renderD128` mit GID 104 (`render`) eintragen. Dann in `docker-compose.yml` den `devices`-Block
  und in `frigate/config.yml` `hwaccel_args: preset-vaapi` einkommentieren. Optional `device: GPU` beim Detektor.
- `detect.fps` von 5 auf 3 senken. Für Vögel am Futterhaus reicht das meist.
- In Frigate eine **Bewegungsmaske** für Bereiche setzen, die ständig Bewegung erzeugen (Bäume im Wind, Gardinen).
  Das spart Detektor-Läufe.

## Gut zu wissen

- **Livestream ohne Abo:** Der Livestream ist kostenlos. ring-mqtt beendet die Ring-Sessions nach einigen Minuten
  und baut sie automatisch neu auf. Dabei entstehen kurze Lücken von ein paar Sekunden.
- **Ring-App:** Solange Frigate zuschaut, zeigt die Ring-App die Kamera als „live“ an, und die blaue LED an der Kamera leuchtet.
- **Hinter Glas:** Steht die Kamera drinnen und filmt durch eine Scheibe, nachts in der Ring-App das Infrarotlicht
  (Nachtsicht) abschalten. Sonst blendet die Spiegelung.
- **Datenschutz bei ntfy.sh:** Benachrichtigung und Bild laufen über den öffentlichen ntfy.sh-Server. Das zufällige Topic
  ist der Schutz. Wer das vermeiden will, betreibt ntfy selbst (ein weiterer kleiner Container) und setzt `NTFY_URL`/`NTFY_TOKEN`.
- **Falsche Meldungen:** `MIN_SCORE` in `.env` erhöhen (z. B. 0.8) und/oder `objects.filters.bird.threshold` in der Frigate-Konfiguration.

## Nützliche Befehle (im LXC: `pct enter <CTID>`)

```bash
cd /opt/vogelcam
docker compose ps
docker compose logs -f frigate notifier ring-mqtt
systemctl restart vogelcam      # alles neu starten
docker compose pull && systemctl restart vogelcam   # Updates
```
