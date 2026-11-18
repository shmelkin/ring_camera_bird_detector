#!/usr/bin/env bash
# Läuft IM LXC (wird von setup-host.sh automatisch aufgerufen).
set -euo pipefail
STACK=/opt/vogelcam
export DEBIAN_FRONTEND=noninteractive

echo "--> Docker aus dem offiziellen Docker-Repository installieren"
if ! command -v docker >/dev/null; then
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
fi

echo "--> .env anlegen (nur für root lesbar)"
if [[ ! -f $STACK/.env ]]; then
  TOPIC="vogelcam-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  sed "s|^NTFY_URL=.*|NTFY_URL=https://ntfy.sh/${TOPIC}|" "$STACK/.env.example" > "$STACK/.env"
fi
chown root:root "$STACK/.env"
chmod 600 "$STACK/.env"
chmod 700 "$STACK/ring-mqtt"   # enthält später den Ring-Refresh-Token

echo "--> systemd-Dienst für den Autostart"
cat > /etc/systemd/system/vogelcam.service <<'EOF'
[Unit]
Description=Vogelcam (ring-mqtt + Frigate + Benachrichtigung)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/vogelcam
# Nur starten, wenn das NAS wirklich da ist
ExecStartPre=/usr/bin/test -f /mnt/nas-frigate/.nas-mounted
ExecStart=/usr/bin/docker compose up -d --build --remove-orphans
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now vogelcam.service

echo "--> Läuft:"
docker compose -f "$STACK/docker-compose.yml" ps
