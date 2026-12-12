"""Drift telemetry WSGI relay. Run one worker behind a trusted HTTPS proxy."""

import http.client
import ipaddress
import json
import os
import re
import threading
import time
import uuid
from datetime import datetime, timezone

MAX_BODY = 1024
CLIENT_PER_MINUTE = 60
GLOBAL_PER_DAY = 10_000

DETAILS = {
    "welcome_page_reached": {"basics", "tools", "sharing"},
    "welcome_finished": {"skipped", "guided"},
    "first_torrent_added": {None},
    "feature_outcome": {
        "booster_queued", "booster_start_failed",
        "search_setup_attempt", "search_setup_success", "search_setup_failed",
        "tunnel_start_attempt", "tunnel_connected", "tunnel_start_failed",
        "import_attempt", "import_success", "import_partial", "import_failed",
        "trackers_sync_success", "trackers_sync_failed",
        "blocklist_sync_success", "blocklist_sync_failed",
    },
}
REQUIRED_FIELDS = {"id", "distinct_id", "event", "build", "macos_major", "timestamp"}

lock = threading.Lock()
day = minute = -1
total = 0
clients = {}


def admit(client):
    global day, minute, total
    now = int(time.time())
    with lock:
        if now // 86400 != day:
            day = now // 86400
            total = 0
        if now // 60 != minute:
            minute = now // 60
            clients.clear()
        count = clients.get(client, 0)
        if count >= CLIENT_PER_MINUTE or total >= GLOBAL_PER_DAY:
            return False
        clients[client] = count + 1
        total += 1
        return True


def capture_event(data, token):
    event = json.loads(data)
    if not isinstance(event, dict) or set(event) - {"detail"} != REQUIRED_FIELDS:
        raise ValueError("unexpected fields")
    name = event["event"]
    detail = event.get("detail")
    if name not in DETAILS or detail not in DETAILS[name]:
        raise ValueError("unknown event")
    if not re.fullmatch(r"[0-9]{1,12}(?:\.[0-9]{1,12}){0,2}", event["build"]):
        raise ValueError("invalid build")
    os_major = event["macos_major"]
    if type(os_major) is not int or not 26 <= os_major <= 100:
        raise ValueError("invalid macOS version")
    sent = datetime.fromisoformat(event["timestamp"])
    age = (datetime.now(timezone.utc) - sent).total_seconds()
    if not -300 <= age <= 8 * 86400:
        raise ValueError("event timestamp outside delivery window")
    properties = {
        "distinct_id": str(uuid.UUID(event["distinct_id"])),
        "$insert_id": str(uuid.UUID(event["id"])),
        "$process_person_profile": False,
        "$geoip_disable": True,
        "build": event["build"],
        "macos_major": os_major,
    }
    if detail is not None:
        properties["detail"] = detail
    return json.dumps({
        "api_key": token, "event": name, "properties": properties,
        "timestamp": sent.isoformat(),
    }).encode()


def forward(payload):
    connection = http.client.HTTPSConnection("us.i.posthog.com", timeout=5)
    try:
        connection.request("POST", "/capture/", payload, {"Content-Type": "application/json"})
        upstream = connection.getresponse()
        return upstream.status == 200 and json.loads(upstream.read(4096)).get("status") == 1
    finally:
        connection.close()


def application(environ, start_response):
    def respond(status):
        start_response(status, [("Cache-Control", "no-store")])
        return [b""]

    if environ.get("PATH_INFO") != "/telemetry":
        return respond("404 Not Found")
    if environ.get("REQUEST_METHOD") != "POST":
        return respond("405 Method Not Allowed")
    if environ.get("CONTENT_TYPE", "").split(";")[0].strip().lower() != "application/json":
        return respond("415 Unsupported Media Type")
    token = os.environ.get("DRIFT_POSTHOG_PROJECT_TOKEN", "")
    if not token.startswith("phc_"):
        return respond("503 Service Unavailable")

    try:
        length = int(environ.get("CONTENT_LENGTH", ""))
        if length <= 0 or length > MAX_BODY:
            return respond("413 Content Too Large")
        # The loopback-only upstream trusts the proxy to overwrite this header.
        client = str(ipaddress.ip_address(environ.get("HTTP_X_REAL_IP", "")))
        raw = environ["wsgi.input"].read(length)
        if len(raw) != length:
            return respond("400 Bad Request")
        payload = capture_event(raw, token)
    except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
        return respond("400 Bad Request")

    if not admit(client):
        return respond("429 Too Many Requests")
    try:
        if forward(payload):
            return respond("204 No Content")
    except (OSError, http.client.HTTPException, ValueError, AttributeError):
        pass
    return respond("502 Bad Gateway")
