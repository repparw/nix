#!/usr/bin/env python3
"""TP-Link Wi-Fi visitor tracking for Home Assistant (HA-local helper).

Durable visit/session state in /config/tplink_visitor_state.json.
Sessions: an arrival after a departure that happened >= 15 min ago starts a
new visit; shorter router-side flaps continue the current visit.

Classification:
  family   - household person: tracker linked to a person entity or labelled
             tptk_family. Every visit is announced.
  visitor  - guest phone: labelled tptk_visitor or flagged in the state file.
             Every visit is announced as a guest arrival and the device is
             never queued for a name.
  ignored  - silent: labelled tptk_ignored or flagged in the state file.
  none     - unidentified: first visit is reported, later visits ask for a
             name through the notification reply field.
"""

import json, sys, time, os, re, fcntl
from functools import cache

from custom_components.lan_presence.mac import visitor_key

CFG = os.environ.get("TPTK_CONFIG", "/var/lib/hass")
STATE_F = CFG + "/tplink_visitor_state.json"
OUTBOX_F = CFG + "/tplink_visitor_outbox.json"
LOG_F = CFG + "/tplink_visitor_events.log"
NEW_VISIT_GAP = 900  # seconds since departure -> new visit
PENDING_REPROMPT = 86400  # re-arm identification prompt once a day
MAX_LOG = 4000
MAX_LOG_BYTES = MAX_LOG * 200
PERSON_TEMPLATE = (
    "{% set ns = namespace(items=[]) %}"
    "{% for s in states.person %}"
    '{% set ns.items = ns.items + [{"entity_id": s.entity_id, '
    '"friendly_name": s.attributes.get("friendly_name") or "", '
    '"device_trackers": s.attributes.get("device_trackers") or []}] %}'
    "{% endfor %}"
    "{{ ns.items | to_json }}"
)
FAMILY_LABEL = "tptk_family"
VISITOR_LABEL = "tptk_visitor"
IGNORED_LABEL = "tptk_ignored"


def mask(mac: str) -> str:
    return "…" + mac.replace(":", "-")[-5:] if mac else "?"


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default


def save(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


def log(msg):
    try:
        line = time.strftime("%F %T ") + msg + "\n"
        with open(LOG_F, "a") as f:
            f.write(line)
        if os.path.getsize(LOG_F) > MAX_LOG_BYTES:
            with open(LOG_F) as f:
                lines = f.read().splitlines()
            tmp = LOG_F + ".tmp"
            with open(tmp, "w") as f:
                f.write("\n".join(lines[-MAX_LOG:]) + "\n")
            os.replace(tmp, LOG_F)
    except Exception:
        pass


def norm_mac(mac):
    """Normalize a MAC (or a unique-id tail) to bare upper-case hex."""
    return re.sub(r"[^0-9A-F]", "", (mac or "").upper())


def lookup_registry(mac):
    """Return the entity registry entry for a LAN tracker, or None."""
    return tracker_registry().get(norm_mac(mac))


@cache
def tracker_registry():
    # HA saves the registry asynchronously. Use the live entries so a prompt
    # reply can rename a tracker as soon as the arrival event is published.
    entries = ha_ws({"type": "config/entity_registry/list"})
    return {
        norm_mac(entry["unique_id"]): entry
        for entry in entries
        if entry["platform"] == "lan_presence"
    }


def lookup_entity(mac):
    """Resolve (entity_id, name, labels) from the entity registry."""
    e = lookup_registry(mac)
    if not e:
        return None, "", []
    labels = set(e.get("labels") or [])
    if e.get("disabled_by"):
        labels.add(IGNORED_LABEL)
    return (
        e.get("entity_id"),
        e.get("name") or e.get("original_name") or "",
        sorted(labels),
    )


def clean(name):
    name = re.sub(r"[^A-Za-z0-9 ._-]", "", name or "")[:40]
    return name or "unknown device"


import jwt, requests


@cache
def ha_token():
    with open(CFG + "/.storage/auth") as f:
        auth = json.load(f)["data"]
    admins = {
        u["id"]
        for u in auth["users"]
        if u.get("is_active") and "system-admin" in u.get("group_ids", [])
    }
    rt = next(t for t in auth["refresh_tokens"] if t["user_id"] in admins)
    now = int(time.time())
    return jwt.encode(
        {"iss": rt["id"], "iat": now, "exp": now + 300},
        rt["jwt_key"],
        algorithm="HS256",
    )


def ha_request(method, url, payload=None):
    return requests.request(
        method,
        "http://127.0.0.1:8123" + url,
        headers={"Authorization": "Bearer " + ha_token()},
        json=payload,
        timeout=10,
    )


def ha_call(method, url, payload=None):
    return ha_request(method, url, payload).status_code


def ha_ws(payload):
    """Run one authenticated Home Assistant websocket command."""
    import asyncio
    import aiohttp

    async def run():
        async with aiohttp.ClientSession() as session:
            async with session.ws_connect("ws://127.0.0.1:8123/api/websocket") as ws:
                await ws.receive_json()
                await ws.send_json({"type": "auth", "access_token": ha_token()})
                msg = await ws.receive_json()
                if msg.get("type") != "auth_ok":
                    raise RuntimeError("Home Assistant websocket authentication failed")
                await ws.send_json({"id": 1, **payload})
                while True:
                    msg = await ws.receive_json()
                    if msg.get("id") == 1:
                        if not msg.get("success"):
                            raise RuntimeError(
                                f"Home Assistant websocket command failed: {msg['error']['code']}"
                            )
                        return msg.get("result")

    async def timed_run():
        async with asyncio.timeout(10):
            return await run()

    return asyncio.run(timed_run())


def ha_entity_update(entity_id, name=None, labels=None):
    """Rename a tracker entity and set its labels."""
    payload = {"type": "config/entity_registry/update", "entity_id": entity_id}
    if name is not None:
        payload["name"] = name
    if labels is not None:
        payload["labels"] = labels
    ha_ws(payload)
    tracker_registry.cache_clear()


def person_map_from_template():
    """Fetch {tracker entity: person name} via POST /api/template."""
    resp = ha_request("POST", "/api/template", {"template": PERSON_TEMPLATE})
    if resp.status_code != 200:
        raise RuntimeError(f"HTTP {resp.status_code}")
    items = json.loads(resp.text)
    if not isinstance(items, list) or not all(isinstance(i, dict) for i in items):
        raise ValueError("malformed template payload")
    people = {}
    for item in items:
        entity_id = item.get("entity_id", "")
        if not isinstance(entity_id, str) or not entity_id.startswith("person."):
            continue
        trackers = item.get("device_trackers")
        if trackers is not None and not isinstance(trackers, list):
            raise ValueError("malformed device_trackers")
        name = clean(item.get("friendly_name") or entity_id.split(".", 1)[1])
        for tracker in trackers or []:
            people[tracker] = name
    return people


def person_map_from_states():
    """Fetch {tracker entity: person name} via GET /api/states."""
    resp = ha_request("GET", "/api/states")
    if resp.status_code != 200:
        raise RuntimeError(f"HTTP {resp.status_code}")
    states = resp.json()
    if isinstance(states, dict):
        states = [states]
    people = {}
    for state in states:
        entity_id = state.get("entity_id", "")
        if not entity_id.startswith("person."):
            continue
        attrs = state.get("attributes") or {}
        name = clean(attrs.get("friendly_name") or entity_id.split(".", 1)[1])
        for tracker in attrs.get("device_trackers") or []:
            people[tracker] = name
    return people


@cache
def person_map():
    """Return {tracker entity: person name} for every person entity."""
    try:
        return person_map_from_template()
    except Exception:
        pass

    try:
        return person_map_from_states()
    except Exception as e:
        log(f"person lookup failed: {type(e).__name__}")
        return {}


def linked_person(entity, people=None):
    """Return the person name that lists this tracker, if any."""
    if not entity:
        return ""
    if people is None:
        people = person_map()
    return people.get(entity, "")


def classify_device(d, labels, entity, people=None):
    """Return the classification of a tracked device."""
    if d.get("ignored") or IGNORED_LABEL in labels:
        return "ignored"
    if FAMILY_LABEL in labels or linked_person(entity, people):
        return "family"
    if d.get("visitor") or VISITOR_LABEL in labels:
        return "visitor"
    return "none"


def notify(title, message, actions=None, tag=None):
    data = {"title": title, "message": message}
    payload = {}
    if actions:
        payload["actions"] = actions
    if tag:
        payload["tag"] = tag
    if payload:
        data["data"] = payload
    code = ha_call("POST", "/api/services/notify/mobile_app_s23u", data)
    log(f"notify -> {title[:30]} http={code}")
    return code == 200


def clear_prompt(target):
    """Ask the phone to remove the naming prompt for a device.

    The Android app keeps a notification in the shade after an inline reply,
    so the prompt is tagged and then explicitly cleared once it is handled.
    """
    tag = "tptk_" + norm_mac(target)
    data = {"message": "clear_notification", "data": {"tag": tag}}
    code = ha_call("POST", "/api/services/notify/mobile_app_s23u", data)
    log(f"clear prompt -> {tag} http={code}")
    return code == 200


def set_state(entity, value):
    code = ha_call(
        "POST",
        "/api/services/input_text/set_value",
        {"entity_id": entity, "value": value},
    )
    if code != 200:
        raise RuntimeError(f"Helper update failed: HTTP {code}")


def reconcile_devices(st, people=None):
    if people is None:
        people = person_map()
    for mac, d in st["devices"].items():
        entity, _, labels = lookup_entity(mac)
        if entity:
            d.update({"entity": entity, "labels": labels})
        d["last_classified"] = classify_device(d, labels, entity, people)
        if d["last_classified"] != "none":
            d.pop("pending_since", None)


def sync_review_helper(st):
    pending = [
        f"{d['name']} (visit {d['visits']})"
        for d in st["devices"].values()
        if d.get("last_classified") == "none" and d.get("visits", 0) >= 2
    ]
    set_state("input_text.tptk_review", "; ".join(pending)[:250] or "clear")


def refresh_review(st, people=None):
    reconcile_devices(st, people)
    save(STATE_F, st)
    sync_review_helper(st)


def arrival(mac, name, first=False):
    now = int(time.time())
    mac = visitor_key(mac.strip())
    name = clean(name)
    entity, reg_name, labels = lookup_entity(mac)
    people = person_map()
    person_name = linked_person(entity, people)
    st = load(STATE_F, {"devices": {}, "outbox_seq": 0})
    d = st["devices"].setdefault(mac, {"visits": 0, "first_seen": now})
    classified = classify_device(d, labels, entity, people)
    display = d.get("assigned_name") or person_name or reg_name or name
    d.update(
        {
            "name": display,
            "entity": entity or "",
            "labels": labels,
            "last_seen": now,
            "last_classified": classified,
        }
    )
    dep = d.get("last_departure", 0)
    if d["visits"] == 0 or (dep and now - dep >= NEW_VISIT_GAP):
        d["visits"] += 1
        visit = True
    else:
        visit = False
    d.pop("last_departure", None)
    n = d["visits"]
    title = message = None
    if visit:
        log(
            f"visit#{n} entity={entity} mac={mask(mac)} class={classified} name={display[:20]}"
        )
        if classified == "ignored":
            pass
        elif classified == "family":
            title, message = "Wi-Fi arrival", f"📶 {display} arrived"
        elif classified == "visitor":
            title, message = "Guest arrived", f"👋 {display} arrived"
        elif n == 1:
            title, message = (
                "New Wi-Fi device",
                f"📶 A device joined the Wi-Fi for the first time: {display}. "
                "Tap the reply field to name it.",
            )
        elif n == 2 or (n > 2 and now - d.get("pending_since", 0) >= PENDING_REPROMPT):
            d["pending_since"] = now
            title, message = (
                "Unidentified Wi-Fi device",
                f"❓ {display} joined the Wi-Fi again (visit #{n}). "
                "Tap the reply field and type the name.",
            )
        d["last_visit_notified"] = now if title else d.get("last_visit_notified", 0)
    reconcile_devices(st, people)
    save(STATE_F, st)
    if title:
        macid = norm_mac(mac)
        acts = (
            [
                {
                    "action": "tptk_name_" + macid,
                    "title": "Name it",
                    "behavior": "textInput",
                },
                {"action": "tptk_ignore_" + macid, "title": "Ignore it"},
            ]
            if classified == "none"
            else None
        )
        notify(title, message, acts, "tptk_" + macid if acts else None)
    sync_review_helper(st)
    print(json.dumps({"visit": visit, "visits": n, "classified": classified}))


def departure(mac, name):
    now = int(time.time())
    mac = visitor_key(mac.strip())
    st = load(STATE_F, {"devices": {}, "outbox_seq": 0})
    d = st["devices"].setdefault(mac, {"visits": 0, "first_seen": now})
    d["last_departure"] = now
    save(STATE_F, st)
    log(f"departure mac={mask(mac)}")


def test():
    if notify("Wi-Fi arrival test", "✅ Visitor notifications are working."):
        print("NOTIFY OK")
    else:
        print("NOTIFY FAILED")
        sys.exit(1)


def snapshot():
    st = load(STATE_F, {"devices": {}, "outbox_seq": 0})
    now = int(time.time())
    pending, others = [], []
    for mac, d in sorted(
        st["devices"].items(), key=lambda kv: -kv[1].get("last_seen", 0)
    ):
        item = {
            "name": d.get("name", "unknown"),
            "entity": d.get("entity", ""),
            "visits": d.get("visits", 0),
            "classified": d.get("last_classified", "none"),
            "first_seen": d.get("first_seen", 0),
            "last_seen": d.get("last_seen", 0),
        }
        (
            pending
            if d.get("pending_since")
            and d.get("last_classified") == "none"
            and item["classified"] == "none"
            else others
        ).append(item)
    fmt = lambda t: time.strftime("%Y-%m-%d %H:%M", time.localtime(t)) if t else "-"
    lines = [
        f"• {p['name']} — visit #{p['visits']}, last seen {fmt(p['last_seen'])}"
        for p in pending
    ]
    print(
        json.dumps(
            {
                "pending_count": len(pending),
                "digest": "\n".join(lines) or "none",
                "pending": pending,
                "devices": others,
                "tracked_total": len(st["devices"]),
            }
        )
    )


def review():
    st = load(STATE_F, {"devices": {}})
    refresh_review(st)
    pend = [
        (d.get("name", "?"), d.get("visits", 0))
        for d in st["devices"].values()
        if d.get("last_classified") == "none" and d.get("visits", 0) >= 2
    ]
    if pend:
        notify(
            "Wi-Fi devices needing review",
            "\n".join(f"• {n} (visit #{v})" for n, v in pend),
        )
        log(f"digest sent: {len(pend)} pending")
    else:
        log("digest: nothing pending")


def find_device(st, target):
    """Return the state key for a MAC target (full id or suffix)."""
    want = norm_mac(target)
    exact = [m for m in st["devices"] if norm_mac(m) == want]
    if len(exact) == 1:
        return exact[0]
    suffix = [m for m in st["devices"] if norm_mac(m).endswith(want)]
    if len(suffix) == 1:
        return suffix[0]
    return None


def apply_labels(entity, labels, name=None):
    """Write labels (and optionally a name) to the entity registry."""
    try:
        ha_entity_update(entity, name=name, labels=labels)
    except Exception as e:
        log(f"entity update failed for {entity}: {type(e).__name__}: {e}")
        return None
    return labels


def classify(action, target, name=""):
    st = load(STATE_F, {"devices": {}})
    key = find_device(st, target)
    if key is None:
        # The device may be missing from the state file; fall back to the
        # registry so a name can still be applied.
        entry = lookup_registry(target)
        if not entry:
            raise ValueError("Naming target missing or ambiguous")
        key = visitor_key(entry["unique_id"])
        st["devices"].setdefault(key, {"visits": 0, "first_seen": int(time.time())})
    d = st["devices"][key]
    entity, reg_name, labels = lookup_entity(key)
    if action == "ignore":
        d["ignored"] = True
        d["visitor"] = False
        d["last_classified"] = "ignored"
        if entity:
            keep = sorted((set(labels) - {VISITOR_LABEL}) | {IGNORED_LABEL})
            if apply_labels(entity, keep) is not None:
                d["labels"] = keep
    else:
        d["assigned_name"] = clean(name)
        d["name"] = d["assigned_name"]
        d["ignored"] = False
        d["visitor"] = True
        d["last_classified"] = "visitor"
        # Carry the name into Home Assistant and mark the tracker as a guest,
        # so later visits are announced as guest arrivals and never queued
        # for review.
        if entity:
            keep = sorted(
                (set(labels) - {IGNORED_LABEL, FAMILY_LABEL}) | {VISITOR_LABEL}
            )
            if apply_labels(entity, keep, name=d["assigned_name"]) is not None:
                d["entity"] = entity
                d["labels"] = keep
    d.pop("pending_since", None)
    refresh_review(st)
    clear_prompt(target)
    print("Classification saved")


def mark_visitor(target):
    """Track a device as a guest phone without naming it."""
    st = load(STATE_F, {"devices": {}})
    key = find_device(st, target)
    if key is None:
        raise ValueError("Visitor target missing or ambiguous")
    d = st["devices"][key]
    d["visitor"] = True
    d["ignored"] = False
    d["last_classified"] = "visitor"
    entity, reg_name, labels = lookup_entity(key)
    if entity:
        keep = sorted((set(labels) - {IGNORED_LABEL, FAMILY_LABEL}) | {VISITOR_LABEL})
        if apply_labels(entity, keep) is not None:
            d["entity"] = entity
            d["labels"] = keep
    d.pop("pending_since", None)
    refresh_review(st)
    print("Device marked as guest")


if __name__ == "__main__":
    lock = open(CFG + "/.tplink-visitors.lock", "a")
    fcntl.flock(lock, fcntl.LOCK_EX)
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "arrival":
        arrival(
            sys.argv[sys.argv.index("--mac") + 1],
            sys.argv[sys.argv.index("--name") + 1] if "--name" in sys.argv else "",
            first="--first" in sys.argv,
        )
    elif cmd == "departure":
        departure(sys.argv[sys.argv.index("--mac") + 1], "")
    elif cmd in ("ignore", "name"):
        classify(cmd, sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "")
    elif cmd == "visitor":
        mark_visitor(sys.argv[2])
    elif cmd == "test":
        test()
    elif cmd == "snapshot":
        snapshot()
    elif cmd == "reconcile":
        refresh_review(load(STATE_F, {"devices": {}}))
        print("Review list reconciled")
    elif cmd == "review":
        review()
    else:
        print(
            "usage: arrival|departure|name|ignore|visitor|test|snapshot|review",
            file=sys.stderr,
        )
        sys.exit(2)
