"""Schickt eine Push-Nachricht mit Schnappschuss über ntfy, sobald Frigate einen Vogel erkennt."""

import json
import logging
import os
import threading
import time
import urllib.request
from collections import deque

import paho.mqtt.client as mqtt

MQTT_HOST = os.getenv("MQTT_HOST", "mosquitto")
MQTT_PORT = int(os.getenv("MQTT_PORT", "1883"))
FRIGATE_URL = os.getenv("FRIGATE_URL", "http://frigate:5000").rstrip("/")
FRIGATE_PUBLIC_URL = os.getenv("FRIGATE_PUBLIC_URL", "").rstrip("/")
NTFY_URL = os.environ["NTFY_URL"]
NTFY_TOKEN = os.getenv("NTFY_TOKEN", "")
LABELS = {l.strip() for l in os.getenv("LABELS", "bird").split(",") if l.strip()}
MIN_SCORE = float(os.getenv("MIN_SCORE", "0.7"))
COOLDOWN = int(os.getenv("COOLDOWN_SECONDS", "300"))

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("notifier")

NAMES = {"bird": "Vogel", "person": "Person"}
last_sent = {}             # Kamera -> Zeitpunkt der letzten Nachricht
handled = deque(maxlen=500)  # bereits behandelte Event-IDs


def send(event_id, camera, label, score):
    try:
        url = f"{FRIGATE_URL}/api/events/{event_id}/snapshot.jpg?bbox=1&quality=80"
        with urllib.request.urlopen(url, timeout=15) as r:
            image = r.read()
    except Exception as e:  # ohne Bild trotzdem melden
        log.warning("Snapshot nicht abrufbar (%s), sende ohne Bild", e)
        image = None

    name = NAMES.get(label, label)
    headers = {
        "Title": f"{name} erkannt",
        "Message": f"{name} an Kamera {camera} ({score:.0%})",
        "Tags": {"bird": "bird", "person": "bust_in_silhouette"}.get(label, "camera"),
    }
    if image:
        headers["Filename"] = f"{camera}-{event_id}.jpg"
    if FRIGATE_PUBLIC_URL:
        headers["Click"] = f"{FRIGATE_PUBLIC_URL}/review"
    if NTFY_TOKEN:
        headers["Authorization"] = f"Bearer {NTFY_TOKEN}"

    req = urllib.request.Request(NTFY_URL, data=image or headers["Message"].encode(),
                                 headers=headers, method="PUT")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            log.info("Push gesendet: %s %s (HTTP %s)", label, event_id, r.status)
    except Exception as e:
        log.error("Push fehlgeschlagen: %s", e)


def on_connect(client, userdata, flags, reason_code, properties):
    log.info("MQTT verbunden (%s)", reason_code)
    client.subscribe("frigate/events")


def on_message(client, userdata, msg):
    try:
        after = json.loads(msg.payload).get("after") or {}
    except ValueError:
        return
    event_id = after.get("id")
    label = after.get("label")
    camera = after.get("camera", "?")
    score = after.get("top_score") or after.get("score") or 0

    if label not in LABELS or event_id in handled or after.get("false_positive"):
        return
    if score < MIN_SCORE or not after.get("has_snapshot"):
        return  # auf ein späteres Update mit besserem Score / fertigem Snapshot warten

    handled.append(event_id)
    now = time.time()
    if now - last_sent.get(camera, 0) < COOLDOWN:
        log.info("Cooldown aktiv, %s %s wird nicht gemeldet", label, event_id)
        return
    last_sent[camera] = now
    threading.Thread(target=send, args=(event_id, camera, label, score), daemon=True).start()


client = mqtt.Client(callback_api_version=mqtt.CallbackAPIVersion.VERSION2,
                     client_id="vogelcam-notifier")
client.on_connect = on_connect
client.on_message = on_message
client.reconnect_delay_set(min_delay=2, max_delay=60)
client.connect_async(MQTT_HOST, MQTT_PORT, keepalive=60)
log.info("Warte auf Ereignisse für %s (min. Score %.2f, Cooldown %ss)",
         ", ".join(sorted(LABELS)), MIN_SCORE, COOLDOWN)
client.loop_forever(retry_first_connection=True)
