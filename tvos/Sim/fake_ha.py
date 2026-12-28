"""A stand-in Home Assistant for the simulated test (HavenUITests): made-up devices, one of every kind, behind the same
WebSocket + REST calls the app uses. Nothing here talks to a real home.

It answers service calls the way Home Assistant does (the state changes a moment later, unsupported ones are refused) and
writes down each one, so the test can check what a press really sent. The test drives it over /test/... (see the bottom).

usage: python fake_ha.py <cert.pem> <key.pem> <videos dir> <out dir>      (SIM = the simulator's id, for screenshots)"""
import asyncio, copy, datetime, json, os, ssl, subprocess, sys, time
from aiohttp import web, WSMsgType

CERT, KEY, VIDEOS, OUT = sys.argv[1:5]
SIM = os.environ.get("SIM", "")
os.makedirs(OUT, exist_ok=True)
now = lambda: datetime.datetime.now(datetime.timezone.utc)
iso = lambda **d: (now() + datetime.timedelta(**d)).isoformat()

# ---------------------------------------------------------------- the devices
# (entity, state, attributes, card extras, what the tile says, the call a press makes, what it says afterwards)
ON, OFF = "On", "Off"
TILES = {
    "Lights & switches": [
        ("light.floor_lamp", "on", {"friendly_name": "Floor Lamp", "brightness": 128}, {"features": [{"type": "light-brightness"}]}, "50%", "light.toggle", OFF),
        ("light.strip", "on", {"friendly_name": "Strip Light", "brightness": 255, "rgb_color": [120, 0, 255]}, {}, "100%", "light.toggle", OFF),
        ("light.plain", "off", {"friendly_name": "Ceiling Light"}, {"tap_action": {"action": "toggle"}, "icon": "mdi:ceiling-light"}, OFF, "light.toggle", ON),
        ("light.lost", "unavailable", {"friendly_name": "Lost Light"}, {}, "Unavailable", None, "Unavailable"),
        ("switch.heater", "off", {"friendly_name": "Heater"}, {"icon": "mdi:radiator", "color": "deep-orange"}, OFF, "switch.toggle", ON),
        ("input_boolean.guests", "on", {"friendly_name": "Guest mode"}, {}, ON, "input_boolean.toggle", OFF),
        ("switch.a_very_long_name", "on", {"friendly_name": "The switch behind the big bookshelf in the living room"}, {"color": "teal"}, ON, "switch.toggle", OFF),
        ("group.downstairs", "on", {"friendly_name": "Downstairs"}, {"color": "pink"}, ON, "homeassistant.toggle", OFF),
    ],
    "Scripts & scenes": [
        ("script.lights_on", "off", {"friendly_name": "Lights On"}, {"icon": "mdi:lightbulb-group", "hide_state": True}, "Run", "script.turn_on", "Run"),
        ("scene.never_used", "unknown", {"friendly_name": "Movie night"}, {}, "Activate", "scene.turn_on", "Activate"),
        ("button.never_pressed", "unknown", {"friendly_name": "Restart"}, {"tap_action": {"action": "toggle", "confirmation": {"text": "Restart the device?"}}}, "Press", "button.press", "Press"),
        ("input_button.bell", "2026-01-01T10:00:00+00:00", {"friendly_name": "Bell"}, {}, "Press", "input_button.press", "Press"),
        ("automation.night", "on", {"friendly_name": "Night lights"}, {}, ON, "automation.toggle", OFF),
        ("light.with_action", "on", {"friendly_name": "Runs a scene", "brightness": 200}, {"tap_action": {"action": "perform-action", "perform_action": "scene.turn_on", "target": {"entity_id": "scene.never_used"}, "data": {"transition": 2}}}, "78%", "scene.turn_on", "78%"),
        ("switch.nothing", "on", {"friendly_name": "No action"}, {"tap_action": {"action": "none"}}, ON, None, ON),
        ("remote.living_room", "off", {"friendly_name": "Remote"}, {}, OFF, "homeassistant.toggle", ON),
    ],
    "Doors & safety": [
        ("cover.blinds", "open", {"friendly_name": "Blinds", "current_position": 40}, {"features": [{"type": "cover-open-close"}]}, "Open · 40%", "cover.toggle", "Closed"),
        ("cover.garage", "closed", {"friendly_name": "Garage", "device_class": "garage"}, {}, "Closed", "cover.toggle", "Open"),
        ("lock.front", "locked", {"friendly_name": "Front door"}, {}, "Locked", "lock.unlock", "Unlocked"),
        ("alarm_control_panel.home", "armed_away", {"friendly_name": "Alarm"}, {"color": "red"}, "Armed away", None, "Armed away"),
        ("siren.hall", "off", {"friendly_name": "Siren"}, {}, OFF, "siren.toggle", ON),
        ("valve.garden", "closed", {"friendly_name": "Garden water"}, {}, "Closed", "valve.toggle", "Open"),
        ("binary_sensor.window", "on", {"friendly_name": "Window", "device_class": "window"}, {}, "Open", None, "Open"),
        ("binary_sensor.leak", "off", {"friendly_name": "Leak", "device_class": "moisture"}, {}, "Dry", None, "Dry"),
    ],
    "Machines": [
        ("fan.purifier", "on", {"friendly_name": "Purifier", "preset_mode": "auto", "preset_modes": ["auto", "sleep", "manual"], "percentage": 33}, {"features": [{"type": "fan-preset-modes"}]}, "Auto", "fan.toggle", OFF),
        ("humidifier.dry", "on", {"friendly_name": "Dehumidifier", "mode": "Smart", "available_modes": ["Smart", "Sleep", "Clothes Drying"]}, {"features": [{"type": "humidifier-modes"}]}, "Smart", "humidifier.toggle", OFF),
        ("climate.tile", "heat", {"friendly_name": "Bathroom", "current_temperature": 21.5, "temperature": 23, "hvac_modes": ["off", "heat"]}, {"features": [{"type": "climate-hvac-modes"}]}, "Heat · 21.5°", "climate.toggle", "Off · 21.5°"),
        ("water_heater.boiler", "eco", {"friendly_name": "Boiler", "current_temperature": 48}, {}, "Eco · 48°", "water_heater.turn_off", "Off · 48°"),
        ("vacuum.robot", "docked", {"friendly_name": "Vacuum"}, {}, "Docked", "vacuum.start", "Cleaning"),
        ("lawn_mower.robot", "docked", {"friendly_name": "Mower"}, {}, "Docked", "lawn_mower.start_mowing", "Mowing"),
        ("media_player.radio", "off", {"friendly_name": "Radio", "supported_features": 21389}, {}, OFF, "media_player.toggle", ON),
        ("timer.eggs", "idle", {"friendly_name": "Egg timer"}, {}, "Idle", "timer.start", "Active"),
    ],
    "Helpers": [
        ("select.program", "eco", {"friendly_name": "Program", "options": ["eco", "normal", "Turbo+"]}, {}, "Eco", "select.select_next", "Normal"),
        ("input_select.mood", "Work", {"friendly_name": "Mood", "options": ["Work", "Rest"]}, {}, "Work", "input_select.select_next", "Rest"),
        ("number.limit", "12.5", {"friendly_name": "Limit", "unit_of_measurement": "A"}, {}, "12.5 A", None, "12.5 A"),
        ("input_number.level", "40.0", {"friendly_name": "Level"}, {}, "40", None, "40"),
        ("input_text.note", "buy milk", {"friendly_name": "Note"}, {}, "buy milk", None, "buy milk"),
        ("counter.visits", "7", {"friendly_name": "Visits"}, {}, "7", None, "7"),
        ("update.firmware", "on", {"friendly_name": "Firmware"}, {}, "Update available", None, "Update available"),
        ("person.someone", "not_home", {"friendly_name": "Someone"}, {}, "Away", None, "Away"),
    ],
    "Sensors": [
        ("sensor.temp", "24.43", {"friendly_name": "Temperature", "unit_of_measurement": "°C", "device_class": "temperature"}, {"color": "orange"}, "24.4°C", None, "24.4°C"),
        ("sensor.broken_number", "nan", {"friendly_name": "Broken number", "unit_of_measurement": "W", "device_class": "power"}, {}, "—", None, "—"),
        ("sensor.infinite", "inf", {"friendly_name": "Infinite", "unit_of_measurement": "W"}, {}, "—", None, "—"),
        ("sensor.energy", "12345.6", {"friendly_name": "Energy", "unit_of_measurement": "kWh", "device_class": "energy"}, {}, "12,346 kWh", None, "12,346 kWh"),
        ("sensor.words", "low_battery", {"friendly_name": "Words"}, {}, "Low battery", None, "Low battery"),
        ("sensor.empty", "unknown", {"friendly_name": "Unknown"}, {}, "—", None, "—"),
        ("sensor.cold", "-3.0", {"friendly_name": "Freezer", "unit_of_measurement": "°C", "device_class": "temperature"}, {"name": "Freezer"}, "-3°C", None, "-3°C"),
        ("sensor.missing", None, {}, {"name": "Deleted sensor"}, "Not found", None, "Not found"),
        ("binary_sensor.motion", "on", {"friendly_name": "Motion", "device_class": "occupancy"}, {"icon": "mdi:motion-sensor"}, "Detected", None, "Detected"),
        ("sensor.last_seen", iso(hours=-3), {"friendly_name": "Last seen", "device_class": "timestamp"}, {}, None, None, None),
        ("light.floor_lamp", "on", None, {"name": "Floor Lamp again"}, OFF, "light.toggle", "50%"),
    ],
}
FORECAST = lambda n, step: [{"datetime": iso(hours=step * i), "condition": c, "temperature": 20 + i % 5, "templow": 11 + i % 4, "precipitation_probability": 10 * (i % 4)}
                            for i, c in zip(range(n), ["sunny", "partlycloudy", "rainy", "cloudy", "lightning-rainy", "snowy", "windy", "fog", "clear-night", "hail", "pouring", "exceptional"] * 4)]
WEATHER = {"temperature": 16.4, "apparent_temperature": 15.2, "humidity": 41, "wind_speed": 11.1, "wind_speed_unit": "km/h", "wind_bearing": -10, "pressure": 1024,
           "pressure_unit": "hPa", "uv_index": 3, "cloud_coverage": 20, "visibility": 10, "visibility_unit": "km", "dew_point": 1.1}
OTHERS = {
    "climate.ac": ("cool", {"friendly_name": "Air Conditioner (Made-Up Brand)", "hvac_modes": ["off", "auto", "dry", "cool", "fan_only"], "min_temp": 16, "max_temp": 30, "target_temp_step": 1,
                            "current_temperature": 23.5, "temperature": 22, "fan_mode": "low", "fan_modes": ["low", "LOW_MID", "medium", "MID_HIGH", "high", "diffuse"],
                            "swing_mode": "Top", "swing_modes": ["Off", "Top", "MiddleTop1", "MiddleTop2", "MiddleBottom2", "MiddleBottom1", "Bottom", "Swing", "Upper Swing", "Lower Swing"],
                            "swing_horizontal_mode": "Center", "swing_horizontal_modes": ["Off", "Left", "Center", "Right", "Swing"]}),
    "climate.range": ("heat_cool", {"friendly_name": "Whole house", "hvac_modes": ["off", "heat_cool"], "min_temp": 10, "max_temp": 32, "target_temp_step": 0.5,
                                    "current_temperature": 21, "temperature": None, "target_temp_low": 20, "target_temp_high": 24}),
    "climate.gone": ("unavailable", {"friendly_name": "Office"}),
    # (play, pause, next, previous, volume, source, on / off)
    "media_player.spotify": ("playing", {"friendly_name": "Spotify", "supported_features": 16384 + 1 + 32 + 16 + 4 + 2048, "media_title": "A Song With Quite a Long Title, Remastered", "media_artist": "The Band",
                                         "media_album_name": "The Album", "media_duration": 240, "media_position": 20, "media_content_id": "spotify:track:one", "volume_level": 0.4,
                                         "entity_picture": "/api/media_player_proxy/media_player.spotify?token=x&cache=1", "source_list": ["Kitchen", "Desk", "Desk"], "repeat": "off"}),
    "media_player.idle": ("idle", {"friendly_name": "Nothing to play", "supported_features": 2048, "source_list": ["Kitchen"]}),
    "media_player.tv": ("off", {"friendly_name": "Television", "supported_features": 89485, "source": "PC", "sound_mode": "Cinema", "volume_level": 0.1, "source_list": ["PC", "HDMI 2"]}),
    "media_player.gone": ("unavailable", {"friendly_name": "Lost speaker", "supported_features": 21389}),
    "media_player.bar": ("on", {"friendly_name": "Soundbar", "supported_features": 4 + 1024 + 128 + 256, "volume_level": 0.3}),
    "select.tv_picture": ("Filmmaker", {"friendly_name": "Picture", "options": ["Filmmaker", "Vivid"]}),
    "switch.night_sound": ("off", {"friendly_name": "Night sound"}),
    "weather.openweathermap": ("partlycloudy", {**WEATHER, "friendly_name": "Outside", "supported_features": 3}),
    "weather.nights": ("clear-night", {"friendly_name": "Day and night source", "temperature": 9, "supported_features": 4}),
    "weather.none": ("rainy", {"friendly_name": "No forecast", "temperature": 12, "humidity": 80, "supported_features": 0}),
    "weather.gone": ("unavailable", {"friendly_name": "Lost weather", "supported_features": 1}),
    "todo.missed_calls": ("2", {"friendly_name": "Missed calls"}),
    "todo.shopping": ("1", {"friendly_name": "Shopping"}),
    # what the aerials' corners show
    "sensor.h5075_e228_temperature": ("24.2", {}), "sensor.h5075_e228_humidity": ("36.6", {}), "input_boolean.iphone_alerts": ("on", {}),
    "sensor.xiaomi_lite_c0ac_device_fault": ("No faults", {}), "sensor.vital_100s_series_air_quality": ("excellent", {}),
    "sensor.vital_100s_series_filter_lifetime": ("80", {}), "sensor.air_conditioner_filter_remaining_life": ("54", {}),
    "switch.lg_tv_display_panel": ("on", {}), "media_player.lg_c5": ("on", {"source": "Apple TV"}), "select.lg_tv_input_source": ("Apple TV (HDMI1)", {}),
    "input_boolean.sleep_mode": ("off", {}),
}
MEDIA = {"type": "custom:media-hub-card", "entities": [
    {"entity": "media_player.spotify", "name": "Spotify", "icon": "mdi:spotify"}, {"entity": "media_player.idle", "name": "Idle"},
    {"entity": "media_player.tv", "name": "Television", "icon": "mdi:television", "options": [{"entity": "select.tv_picture"}], "toggles": [{"entity": "switch.night_sound"}]},
    {"entity": "media_player.gone", "name": "Lost"}, {"entity": "media_player.bar", "name": "Soundbar", "icon": "mdi:speaker"}]}
TODO0 = {"todo.missed_calls": [{"uid": "c1", "summary": "Sam", "description": "Today 10:12", "status": "needs_action"}, {"uid": "c2", "summary": "Alex", "description": "Today 9:01", "status": "needs_action"}],
         "todo.shopping": [{"uid": "s1", "summary": "Oat milk", "status": "needs_action"}, {"uid": "s2", "summary": "Bread", "status": "completed"}]}


def layout():
    s = [{"cards": [{"type": "heading", "heading": ""}, {"type": "todo-list", "entity": "todo.missed_calls", "title": "Missed calls",
                                                         "visibility": [{"condition": "numeric_state", "entity": "todo.missed_calls", "above": 0}]}]},
         {"cards": [{"type": "clock"}]}]
    for title, rows in TILES.items():
        s.append({"cards": [{"type": "heading", "heading": title}] + [{"type": "tile", "entity": r[0], **r[3]} for r in rows]})
    s += [{"cards": [{"type": "heading", "heading": "Climate"}, {"type": "thermostat", "entity": "climate.ac", "name": "Air Conditioner"}, {"type": "thermostat", "entity": "climate.range"}, {"type": "thermostat", "entity": "climate.gone"}]},
          {"cards": [{"type": "heading", "heading": "Media", "icon": "mdi:music"}, MEDIA]},
          {"cards": [{"type": "heading", "heading": "Weather"}] + [{"type": "weather-forecast", "entity": e} for e in ("weather.openweathermap", "weather.nights", "weather.none", "weather.gone")]},
          {"cards": [{"type": "heading", "heading": "Lists"}, {"type": "todo-list", "entity": "todo.shopping"},
                     {"type": "heading", "heading": "Stacks"}, {"type": "vertical-stack", "cards": [{"type": "button", "entity": "light.plain", "name": "In a stack"}, {"type": "entities", "entities": ["sensor.temp"]}]},
                     {"type": "conditional", "conditions": [{"entity": "input_boolean.guests", "state": "on"}], "card": {"type": "tile", "entity": "sensor.words", "name": "Only with guests"}}]}]
    return {"views": [{"type": "sections", "sections": s}]}


class Home:
    def reset(self):
        self.st = {}
        t = time.time() - 3600
        for rows in TILES.values():
            for e, s, a, *_ in rows:
                if s is not None and a is not None: self.st[e] = {"s": s, "a": copy.deepcopy(a), "lc": t, "lu": t}
        for e, (s, a) in OTHERS.items(): self.st[e] = {"s": s, "a": copy.deepcopy(a), "lc": t, "lu": t}
        self.st["media_player.spotify"]["a"]["media_position_updated_at"] = iso()
        for i in range(500): self.st[f"sensor.noise_{i}"] = {"s": str(i), "a": {"friendly_name": f"Noise {i}"}, "lc": t, "lu": t}
        self.todo = copy.deepcopy(TODO0)
        self.layout = layout()
        self.calls, self.fail, self.slow = [], set(), {}
        self.ambient_after = 30.0
        self.news = [{"id": f"n{i}", "kind": k, "kind_label": l, "title": f"Made-up headline number {i} that is long enough to need a second line on the screen", "source": "Example News",
                      "date": time.time() - 3600 * i, "status": "ok", "summary": "A made-up summary of the article: two short sentences. They fill about two lines."}
                     for i, (k, l) in enumerate([("us", "U.S."), ("tech", "Tech"), ("gaming", "Gaming"), ("movies", "Movies & TV")])]
        self.news_extra = {}
        self.lyrics, self.asked = {}, []
        self.queue = {"current": {"id": "one"}, "next": {"id": "two", "title": "The Next Song", "artist": "Another Band", "image": ""}}


H = Home(); H.reset()
CONNS, LOG, NOTES, LIVE = set(), [], [], [{"seq": 1, "cmd": "hello"}]
REFUSE_UNTIL = 0.0


class Conn:
    def __init__(self, ws): self.ws, self.subs = ws, {}
    async def send(self, o):
        try: await self.ws.send_str(json.dumps(o))
        except Exception: pass


async def publish(kind, make):
    for c in list(CONNS):
        for sid, k in list(c.subs.items()):
            if k == kind: await c.send({"id": sid, "type": "event", "event": make})


async def set_state(e, s=None, a=None, drop=()):
    """s: the new state, a: changed attributes, drop: attributes that go"""
    old, t = H.st.get(e), time.time()
    if old is None:
        H.st[e] = {"s": s, "a": a or {}, "lc": t, "lu": t}
        return await publish("entities", {"a": {e: H.st[e]}})
    plus = {"lu": t}
    if s is not None and s != old["s"]: plus = {"s": s, "lc": t}; old["s"], old["lc"] = s, t
    old["lu"] = t
    if a: plus["a"] = a; old["a"].update(a)
    diff = {"+": plus}
    if drop:
        diff["-"] = {"a": list(drop)}
        for k in drop: old["a"].pop(k, None)
    await publish("entities", {"c": {e: diff}})


async def todo_changed(e):
    await set_state(e, str(sum(i["status"] == "needs_action" for i in H.todo[e])))


NEEDS = {"media_play_pause": 16384 | 1, "media_next_track": 32, "media_previous_track": 16, "volume_up": 4 | 1024, "volume_down": 4 | 1024, "turn_on": 128, "turn_off": 256,
         "toggle": 128 | 256, "select_source": 2048}


async def service(domain, name, data, target):
    """what Home Assistant would do; an error text when it would refuse"""
    ids = (target or {}).get("entity_id") or data.get("entity_id") or []
    ids = [ids] if isinstance(ids, str) else ids
    H.calls.append({"call": f"{domain}.{name}", "entity": ids[0] if ids else "", "data": data})
    for e in ids:
        if e in H.slow: await asyncio.sleep(H.slow[e])
        if e in H.fail: return "Failed to perform the action"
        x = H.st.get(e)
        if x is None or x["s"] == "unavailable": continue               # accepted, nothing happens - like the real one
        d, s, a = e.split(".")[0], x["s"], x["a"]
        if domain == "media_player" and not a.get("supported_features", 0) & NEEDS.get(name, -1): return f"Entity {e} does not support this service."
        await asyncio.sleep(0.05)
        on = {"cover": ("open", "closed"), "valve": ("open", "closed"), "climate": ("heat", "off")}.get(d, ("on", "off"))
        if name == "toggle":
            isoff = s in (on[1], "standby")
            if d == "light": await (set_state(e, "on", {"brightness": 128} if e == "light.floor_lamp" else None) if isoff else set_state(e, "off", None, ("brightness", "rgb_color")))
            elif d in ("cover", "valve"): await set_state(e, on[0] if isoff else on[1], {"current_position": 100 if isoff else 0})
            else: await set_state(e, on[0] if isoff else on[1])
        elif domain == "light" and name == "turn_on": await set_state(e, "on", {"brightness": round(data.get("brightness_pct", 100) * 2.55)})
        elif domain == "cover": await set_state(e, {"open_cover": "open", "close_cover": "closed"}.get(name, s), {"current_position": {"open_cover": 100, "close_cover": 0}.get(name, 40)})
        elif domain == "lock": await set_state(e, "unlocked" if name == "unlock" else "locked")
        elif domain == "water_heater": await set_state(e, "off" if name == "turn_off" else "eco")
        elif domain == "vacuum": await set_state(e, "cleaning" if name == "start" else "returning")
        elif domain == "lawn_mower": await set_state(e, "mowing" if name == "start_mowing" else "returning")
        elif domain == "timer": await set_state(e, "active" if name == "start" else "paused")
        elif name == "select_next": o = a["options"]; await set_state(e, o[(o.index(s) + 1) % len(o)])
        elif name == "select_option": await set_state(e, data["option"])
        elif name == "set_mode": await set_state(e, None, {"mode": data["mode"]})
        elif name == "set_preset_mode": await set_state(e, None, {"preset_mode": data["preset_mode"]})
        elif name == "set_hvac_mode": await set_state(e, data["hvac_mode"])
        elif name in ("set_fan_mode", "set_swing_mode", "set_swing_horizontal_mode"): k = name[4:]; await set_state(e, None, {k: data[k]})
        elif name == "set_temperature": await set_state(e, None, {k: v for k, v in data.items() if k != "entity_id"})
        elif name == "media_play_pause":
            await set_state(e, "paused" if s == "playing" else "playing", {"media_position_updated_at": iso()})
        elif name in ("media_next_track", "media_previous_track"):
            await set_state(e, "playing", {"media_title": "Another Song", "media_artist": "Someone Else", "media_content_id": "spotify:track:two", "media_position": 0, "media_position_updated_at": iso(),
                                           "entity_picture": "/api/media_player_proxy/media_player.spotify?token=x&cache=2"})
        elif name in ("volume_up", "volume_down"): await set_state(e, None, {"volume_level": round(min(1, max(0, a.get("volume_level", 0) + (0.05 if name == "volume_up" else -0.05))), 2)})
        elif name == "select_source": await set_state(e, None, {"source": data["source"]})
        elif domain == "media_player" and name == "turn_on": await set_state(e, "on")
        elif domain == "todo":
            for i in H.todo[e]:
                if data["item"] in (i["uid"], i["summary"]): i["status"] = data["status"]
            await todo_changed(e)
    return None


# ---------------------------------------------------------------- WebSocket
async def websocket(req):
    if time.time() < REFUSE_UNTIL: raise web.HTTPServiceUnavailable()
    ws = web.WebSocketResponse(max_msg_size=0); await ws.prepare(req)
    c = Conn(ws)
    await c.send({"type": "auth_required", "ha_version": "2026.12.0"})
    m = await ws.receive_json()
    if m.get("access_token") != "simulated": await c.send({"type": "auth_invalid", "message": "Invalid"}); return ws
    await c.send({"type": "auth_ok", "ha_version": "2026.12.0"})
    CONNS.add(c); last = 0
    async def one(m):
        nonlocal last
        i, t = m["id"], m["type"]
        ok = lambda r=None: c.send({"id": i, "type": "result", "success": True, "result": r})
        no = lambda code, msg: c.send({"id": i, "type": "result", "success": False, "error": {"code": code, "message": msg}})
        if i <= last: return await no("id_reuse", "Identifier values have to increase.")
        last = i
        if t == "ping": return await c.send({"id": i, "type": "pong"})
        if t == "supported_features": return await ok()
        if t == "subscribe_entities":
            await ok(); c.subs[i] = "entities"
            return await c.send({"id": i, "type": "event", "event": {"a": H.st}})
        if t == "subscribe_events": c.subs[i] = "event:" + m["event_type"]; return await ok()
        if t == "unsubscribe_events": c.subs.pop(m["subscription"], None); return await ok()
        if t == "lovelace/config": return await ok(H.layout)
        if t == "todo/item/list": return await ok({"items": H.todo.get(m["entity_id"], [])})
        if t == "haven/notifications": c.subs[i] = "notifications"; return await ok()
        if t == "haven/news":
            await ok(); c.subs[i] = "news"
            return await c.send({"id": i, "type": "event", "event": {"items": H.news, "ai": True, **H.news_extra}})
        if t == "haven/spotify_queue": return await ok(H.queue)
        if t == "haven/lyrics": H.asked.append(m["title"]); await asyncio.sleep(0.3); return await ok(H.lyrics.get(m["title"]))
        if t == "haven/spotify_now":
            a, s = H.st["media_player.spotify"]["a"], H.st["media_player.spotify"]["s"]
            return await ok({"id": a["media_content_id"].split(":")[-1], "playing": s == "playing", "age": 0.05, "duration": a["media_duration"],
                             "pos": a["media_position"] + (time.time() - datetime.datetime.fromisoformat(a["media_position_updated_at"]).timestamp() if s == "playing" else 0)})
        if t == "weather/subscribe_forecast":
            f = H.st.get(m["entity_id"], {}).get("a", {}).get("supported_features", 0)
            if not f & {"daily": 1, "hourly": 2, "twice_daily": 4}[m["forecast_type"]]: return await no("forecast_not_supported", "The weather entity does not support this forecast")
            await ok(); c.subs[i] = "forecast"
            await asyncio.sleep(1.2)                                      # (long enough to see the skeleton)
            fc = {"daily": FORECAST(8, 24), "hourly": FORECAST(24, 1), "twice_daily": [{**x, "is_daytime": k % 2 == 0} for k, x in enumerate(FORECAST(12, 12))]}[m["forecast_type"]]
            return await c.send({"id": i, "type": "event", "event": {"type": m["forecast_type"], "forecast": fc}})
        if t == "call_service":
            err = await service(m["domain"], m["service"], m.get("service_data") or {}, m.get("target"))
            return await (no("home_assistant_error", err) if err else ok({"context": {}}))
        await no("unknown_command", "Unknown command.")
    try:
        async for msg in ws:
            if msg.type == WSMsgType.TEXT:
                o = json.loads(msg.data)
                for m in (o if isinstance(o, list) else [o]): asyncio.ensure_future(one(m))
    finally: CONNS.discard(c)
    return ws


# ---------------------------------------------------------------- REST
routes = web.RouteTableDef()

@routes.post("/api/haven/hello")
async def hello(r): return web.json_response({"ok": True})

@routes.post("/api/haven/log")
async def log(r):
    for l in (await r.json()).get("lines", []):
        LOG.append(l)
        with open(os.path.join(OUT, "app.log"), "a", encoding="utf-8") as f: f.write(time.strftime("%H:%M:%S ", time.localtime(l["t"])) + (l["level"].upper() + " " if l["level"] != "info" else "") + l["msg"] + "\n")
    return web.json_response({"ok": True})

@routes.get("/api/haven/config")
async def config(r): return web.json_response({"ambient_after_min": H.ambient_after})

@routes.get("/api/haven/live")
async def live(r):
    since, end = int(r.query.get("since", 0)), time.time() + float(r.query.get("wait", 0))
    while time.time() < end and len(LIVE) <= since: await asyncio.sleep(0.1)
    return web.json_response({"seq": len(LIVE), "messages": LIVE[since:] if since else []})

@routes.post("/api/haven/live")
async def live_post(r): return web.json_response({"ok": True})

@routes.get("/api/haven/aerials")
async def aerials(r):
    l = [{"path": f, "size": os.path.getsize(os.path.join(VIDEOS, f)), "mtime": 1, "title": f.split(".")[0].title()} for f in sorted(os.listdir(VIDEOS)) if f.endswith(".mov")]
    return web.json_response({"mounted": True, "items": l})

@routes.get("/api/haven/aerial")
async def aerial(r): return web.FileResponse(os.path.join(VIDEOS, os.path.basename(r.query["p"])))

@routes.get("/api/media_player_proxy/{e}")
async def art(r):
    from PIL import Image, ImageDraw
    import io
    im = Image.new("RGB", (600, 600), (150, 60, 90) if r.query.get("cache") == "1" else (40, 90, 150)); ImageDraw.Draw(im).ellipse((120, 120, 480, 480), fill=(240, 190, 90))
    b = io.BytesIO(); im.save(b, "JPEG"); return web.Response(body=b.getvalue(), content_type="image/jpeg")


# ---------------------------------------------------------------- the test's own controls
def shot(name):
    p = os.path.join(OUT, name + ".png")
    subprocess.run(["xcrun", "simctl", "io", SIM, "screenshot", p], capture_output=True, timeout=60)
    from PIL import Image
    im = Image.open(p).convert("RGB"); im.thumbnail((1920, 1080)); im.save(p[:-4] + ".jpg", quality=88); os.remove(p)
    return im

@routes.get("/test/{what}")
async def test(r):
    global REFUSE_UNTIL
    w, q = r.match_info["what"], r.query
    out = {}
    if w == "reset": H.reset(); LIVE.append({"seq": len(LIVE) + 1, "cmd": "reload"})
    elif w == "spec":
        seen, out = {}, []
        for title, rows in TILES.items():
            for e, s, a, card, before, call, after in rows:
                n = seen.get(e, 0); seen[e] = n + 1
                q_ = "Continue" if "confirmation" in card.get("tap_action", {}) else {"lock.front": "Unlock", "cover.garage": "Open"}.get(e, "")
                out.append({"id": e if not n else f"{e}#{n}", "entity": e, "name": card.get("name") or (a or {}).get("friendly_name") or e, "before": before or "", "call": call or "", "after": after or "", "confirm": q_})
    elif w == "calls": out, H.calls = H.calls, []
    elif w == "set": await set_state(q["e"], q.get("s"), json.loads(q["a"]) if "a" in q else None)
    elif w == "remove": H.st.pop(q["e"], None); await publish("entities", {"r": [q["e"]]})
    elif w == "state": out = H.st.get(q["e"], {})
    elif w == "fail": H.fail = set(filter(None, q.get("e", "").split(",")))
    elif w == "slow": H.slow = {q["e"]: float(q["s"])}
    elif w == "drop":
        REFUSE_UNTIL = time.time() + float(q["s"])
        for c in list(CONNS): await c.ws.close()
    elif w == "layout":                                                # someone edits the dashboard: the first control section goes / comes back
        H.layout = layout()
        if q.get("without"): H.layout["views"][0]["sections"].pop(2)
        await publish("event:lovelace_updated", {"event_type": "lovelace_updated", "data": {"url_path": "apple-tv"}})
    elif w == "notify": await publish("notifications", json.loads(q["j"]))
    elif w == "news": H.news_extra = json.loads(q.get("extra", "{}")); H.news = json.loads(q["items"]) if "items" in q else H.news; await publish("news", {"items": H.news, "ai": True, **H.news_extra})
    elif w == "ambient": H.ambient_after = float(q["min"]); LIVE.append({"seq": len(LIVE) + 1, "cmd": "reload"})
    elif w == "live": LIVE.append({"seq": len(LIVE) + 1, **json.loads(q["j"])})
    elif w == "storm":                                                 # a busy house: many sensors changing every moment
        async def storm(end, k=0):
            while time.time() < end:
                for i in range(10): k += 1; await set_state(f"sensor.noise_{k % 500}", str(k))
                await asyncio.sleep(0.05)
        asyncio.ensure_future(storm(time.time() + float(q["s"])))
    elif w == "log": out = [l["msg"] for l in LOG if q.get("has", "") in l["msg"]][-50:]
    elif w == "errors": out = [l["msg"] for l in LOG if l["level"] == "error"]
    elif w == "shot": await asyncio.to_thread(shot, q["name"])
    elif w == "moving":                                                # is the video moving? (the middle of the screen, twice)
        from PIL import ImageChops, ImageStat
        box = (600, 300, 1320, 700)
        a = await asyncio.to_thread(shot, "moving-a"); await asyncio.sleep(0.8); b = await asyncio.to_thread(shot, "moving-b")
        out = {"diff": sum(ImageStat.Stat(ImageChops.difference(a.crop(box), b.crop(box))).mean), "bright": sum(ImageStat.Stat(b.crop(box)).mean)}
    elif w == "song":                                                  # a song with made-up lyrics, `at` seconds in
        kind, title = q["kind"], q.get("title", "A Song With Quite a Long Title, Remastered")
        said = {"ar": ["كلمات تجريبية لهذا المشهد", "سطر آخر من الكلمات", "والسطر الثالث هنا"]}.get(kind, ["Made up words for a simulated song", "This line is long enough that it has to go over two rows on the television screen", "A short one", "And after the break it goes on"])
        lines, t = [], float(q.get("from", 10))
        H.queue["current"] = {"id": kind}
        for k, text in enumerate(said):
            ws, a = text.split(" "), t
            step = 4.0 / len(ws)
            lines.append({"s": a, "e": a + 4.0, "t": text, "w": [] if kind == "lines" else [[a + i * step, a + (i + 1) * step, x + (" " if i + 1 < len(ws) else "")] for i, x in enumerate(ws)]})
            t += 5.0 if k != 2 else 16.0
        H.lyrics[title] = None if kind == "none" else {"words": kind != "lines", "lines": lines}
        await set_state("media_player.spotify", q.get("state", "playing"), {"media_title": title, "media_content_id": "spotify:track:" + kind, "media_duration": int(q.get("len", 240)), "media_position": float(q["at"]), "media_position_updated_at": iso()})
    elif w == "note": NOTES.append(q["t"]); print(q["t"], flush=True); open(os.path.join(OUT, "results.txt"), "a", encoding="utf-8").write(q["t"] + "\n")
    return web.json_response(out)


def main():
    app = web.Application(); app.add_routes(routes); app.router.add_get("/api/websocket", websocket)
    s = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH); s.load_cert_chain(CERT, KEY)
    web.run_app(app, host="127.0.0.1", port=8123, ssl_context=s, print=None, access_log=None)


if __name__ == "__main__": main()
