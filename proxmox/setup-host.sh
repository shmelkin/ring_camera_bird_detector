#!/usr/bin/env bash
# Auf dem PROXMOX-HOST als root ausführen:  bash proxmox/setup-host.sh
#
# Macht:
#  1. NAS-Zugangsdaten abfragen und in /root/.smbcredentials-vogelcam ablegen (Rechte 600, nur root)
#  2. SMB-Freigabe per /etc/fstab auf dem Host mounten
#  3. Dafür sorgen, dass Gäste erst nach dem Mount starten
#  4. Unprivilegierten Debian-LXC mit Docker-Unterstützung anlegen, NAS-Ordner hineinreichen
#  5. Stack nach /opt/vogelcam kopieren und Docker installieren
#
# Die Zugangsdaten verlassen den Host nie – der LXC sieht nur den fertigen Mount.
set -euo pipefail

# ======================= ANPASSEN =======================
NAS_HOST="CHANGE_ME"      # IP oder Hostname des NAS, z. B. 192.168.1.10
NAS_SHARE="CHANGE_ME"     # Name der SMB-Freigabe, z. B. FRITZ.NAS (Leerzeichen sind hier nicht erlaubt)
NAS_SUBDIR="vogelcam"     # Unterordner auf der Freigabe, z. B. "USB-Stick/vogelcam" (wird angelegt)
SMB_VERS="3.0"            # bei Mount-Fehlern "2.1" probieren

CTID=""                   # leer = nächste freie ID; bei erneutem Ausführen die vergebene ID eintragen
CT_HOSTNAME="vogelcam"
CT_STORAGE="local-lvm"    # Storage für die LXC-Disk
TPL_STORAGE="local"       # Storage für LXC-Templates
BRIDGE="vmbr0"
CORES="2"
MEMORY="2048"             # MB
SWAP="512"                # MB
DISK_GB="12"
# ========================================================

BASE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CRED_FILE="/root/.smbcredentials-vogelcam"
MNT_ROOT="/mnt/pve-nas/${NAS_SHARE}"
BIND_SRC="${MNT_ROOT}/${NAS_SUBDIR}"
CT_MOUNT="/mnt/nas-frigate"
# Container-root (UID 0) entspricht im unprivilegierten LXC Host-UID 100000
CT_ROOT_UID="100000"

[[ $EUID -eq 0 ]] || { echo "Bitte als root ausführen."; exit 1; }
command -v pct >/dev/null || { echo "pct nicht gefunden – ist das ein Proxmox-Host?"; exit 1; }
if [[ $NAS_HOST == CHANGE_ME || $NAS_SHARE == CHANGE_ME ]]; then
  echo "Bitte zuerst NAS_HOST und NAS_SHARE oben im Skript eintragen."; exit 1
fi
if [[ -z $CTID ]]; then
  CTID="$(pvesh get /cluster/nextid)"
  echo "==> Keine CTID angegeben, verwende nächste freie ID: ${CTID}"
fi

echo "==> cifs-utils installieren"
command -v mount.cifs >/dev/null || { apt-get update -qq && apt-get install -y -qq cifs-utils; }

echo "==> NAS-Zugangsdaten"
if [[ -f $CRED_FILE ]]; then
  echo "    $CRED_FILE existiert bereits – wird weiterverwendet."
else
  read -rp  "    NAS-Benutzer: " SMB_USER
  read -rsp "    NAS-Passwort: " SMB_PASS; echo
  ( umask 077; printf 'username=%s\npassword=%s\n' "$SMB_USER" "$SMB_PASS" > "$CRED_FILE" )
  unset SMB_PASS
fi
chown root:root "$CRED_FILE"
chmod 600 "$CRED_FILE"

echo "==> SMB-Mount in /etc/fstab"
mkdir -p "$MNT_ROOT"
OPTS="credentials=${CRED_FILE},vers=${SMB_VERS},uid=${CT_ROOT_UID},gid=${CT_ROOT_UID},file_mode=0660,dir_mode=0770,iocharset=utf8,_netdev,nofail"
if grep -qsF " ${MNT_ROOT} cifs " /etc/fstab; then
  echo "    Eintrag existiert bereits."
else
  cp /etc/fstab "/etc/fstab.bak.$(date +%s)"
  echo "//${NAS_HOST}/${NAS_SHARE} ${MNT_ROOT} cifs ${OPTS} 0 0" >> /etc/fstab
fi
systemctl daemon-reload
mountpoint -q "$MNT_ROOT" || mount "$MNT_ROOT"
mountpoint -q "$MNT_ROOT" || { echo "Mount fehlgeschlagen – Freigabe, Benutzer und SMB_VERS prüfen."; exit 1; }

mkdir -p "$BIND_SRC"
touch "$BIND_SRC/.nas-mounted"   # Marker: der LXC prüft ihn vor dem Start von Frigate
echo "    OK: ${MNT_ROOT} ist gemountet, Zielordner ${BIND_SRC}"

echo "==> Gäste erst nach dem NAS-Mount starten"
MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$MNT_ROOT")"
mkdir -p /etc/systemd/system/pve-guests.service.d
cat > /etc/systemd/system/pve-guests.service.d/vogelcam-nas.conf <<EOF
# Wants (nicht Requires): ist das NAS weg, starten alle anderen Gäste trotzdem.
# Der Vogelcam-LXC selbst startet dann nicht, weil sein Bind-Mount-Ordner fehlt.
[Unit]
Wants=${MOUNT_UNIT}
After=${MOUNT_UNIT}
EOF
systemctl daemon-reload

echo "==> LXC ${CTID}"
if pct status "$CTID" &>/dev/null; then
  echo "    CT ${CTID} existiert bereits – wird nicht neu angelegt."
else
  pveam update >/dev/null || true
  # Nur Templates passend zur Host-Architektur (sonst landet z. B. arm64 vor amd64 in der Sortierung)
  HOST_ARCH="$(dpkg --print-architecture)"
  TEMPLATE="$(pveam available --section system | awk '{print $2}' \
    | grep -E "^debian-1[2-9]-standard_.*_${HOST_ARCH}\.tar\." | sort -V | tail -1)"
  [[ -n $TEMPLATE ]] || { echo "Kein Debian-Template gefunden."; exit 1; }
  pveam list "$TPL_STORAGE" | grep -qF "$TEMPLATE" || pveam download "$TPL_STORAGE" "$TEMPLATE"
  pct create "$CTID" "${TPL_STORAGE}:vztmpl/${TEMPLATE}" \
    --hostname "$CT_HOSTNAME" --ostype debian \
    --unprivileged 1 --features nesting=1,keyctl=1 \
    --cores "$CORES" --memory "$MEMORY" --swap "$SWAP" \
    --rootfs "${CT_STORAGE}:${DISK_GB}" \
    --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp" \
    --onboot 1 \
    --mp0 "${BIND_SRC},mp=${CT_MOUNT}"
fi

[[ "$(pct status "$CTID")" == *running* ]] || pct start "$CTID"
echo "    Warte auf Netzwerk im LXC ..."
for _ in $(seq 1 60); do
  pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1 && break
  sleep 2
done

echo "==> Stack nach /opt/vogelcam kopieren (bestehende Dateien werden nicht überschrieben)"
TMP_TGZ="$(mktemp --suffix=.tgz)"
tar -C "${BASE_DIR}/stack" -czf "$TMP_TGZ" .
pct exec "$CTID" -- mkdir -p /opt/vogelcam
pct push "$CTID" "$TMP_TGZ" /tmp/vogelcam-stack.tgz
pct push "$CTID" "${BASE_DIR}/lxc/install-docker.sh" /tmp/install-docker.sh
rm -f "$TMP_TGZ"
pct exec "$CTID" -- tar -xzf /tmp/vogelcam-stack.tgz -C /opt/vogelcam --skip-old-files

echo "==> Docker im LXC installieren und Stack starten"
pct exec "$CTID" -- bash /tmp/install-docker.sh

CT_IP="$(pct exec "$CTID" -- hostname -I | awk '{print $1}')"
cat <<EOF

=====================================================================
 Fertig. LXC ${CTID} läuft mit IP ${CT_IP}

 Nächste Schritte (Details im README):
  1. Ring-Login:      http://${CT_IP}:55123
  2. Kamera-ID ermitteln und in /opt/vogelcam/frigate/config.yml statt CAMERA_ID eintragen (README, Schritt 5)
  3. Frigate-UI:      https://${CT_IP}:8971   (Passwort: pct exec ${CTID} -- docker logs vogelcam-frigate-1 | grep -i password)
  4. ntfy-App aufs Handy, Topic aus /opt/vogelcam/.env abonnieren:
       pct exec ${CTID} -- grep NTFY_URL /opt/vogelcam/.env
=====================================================================
EOF
