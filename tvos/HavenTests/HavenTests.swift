import UIKit
import XCTest
@testable import Haven

final class HavenTests: XCTestCase {

    /// subscribe_entities: the first event adds everything, later ones change, remove attributes, remove entities
    func testEntityDiff() {
        var s: [String: EntityState] = [:]
        EntityDiff.apply(["a": [
            "light.desk": ["s": "on", "a": ["friendly_name": "Desk", "brightness": 200], "lc": 100.0],
            "sensor.temp": ["s": "22.5", "a": ["unit_of_measurement": "°C"], "lc": 50.0, "lu": 60.0],
        ]], to: &s)
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s["light.desk"]?.state, "on")
        XCTAssertEqual(s["light.desk"]?.lastUpdated, 100)
        XCTAssertEqual(s["sensor.temp"]?.lastUpdated, 60)
        XCTAssertEqual(s["sensor.temp"]?.number, 22.5)

        EntityDiff.apply(["c": ["light.desk": ["+": ["s": "off", "lc": 200.0, "a": ["color_mode": "onoff"]], "-": ["a": ["brightness"]]]]], to: &s)
        XCTAssertEqual(s["light.desk"]?.state, "off")
        XCTAssertNil(s["light.desk"]?.attributes["brightness"])
        XCTAssertEqual(s["light.desk"]?.attributes["color_mode"] as? String, "onoff")
        XCTAssertEqual(s["light.desk"]?.name, "Desk")
        XCTAssertEqual(s["light.desk"]?.lastChanged, 200)

        // only lu moves (an attribute update): last changed stays
        EntityDiff.apply(["c": ["light.desk": ["+": ["lu": 250.0]]]], to: &s)
        XCTAssertEqual(s["light.desk"]?.lastChanged, 200)
        XCTAssertEqual(s["light.desk"]?.lastUpdated, 250)

        // a change for an entity it doesn't know is ignored, removal removes
        EntityDiff.apply(["c": ["switch.ghost": ["+": ["s": "on"]]], "r": ["sensor.temp"]], to: &s)
        XCTAssertNil(s["switch.ghost"])
        XCTAssertNil(s["sensor.temp"])
        XCTAssertEqual(s.count, 1)
    }

    @MainActor
    func testPairingCodeIsSixDigits() {
        let p = Pairing(settings: Settings())
        XCTAssertEqual(p.code.count, 6)
        XCTAssertTrue(p.code.allSatisfy(\.isNumber))
    }

    @MainActor
    func testVersionString() {
        XCTAssertTrue(Remote.version.contains("("))
    }

    // MARK: the aerials

    private func video(_ n: Int, gb: Double = 0.5) -> AerialLibrary.Item {
        AerialLibrary.Item(path: "v\(n).mov", size: Int64(gb * 1e9), mtime: n, title: "Video \(n)")
    }

    /// fills what fits, then stops: it used to delete and download forever once the storage was full (2026-12-23)
    func testAerialsFillThenStop() {
        let all = (0..<71).map { video($0) }
        var ready: [AerialLibrary.Item] = [], downloads = 0, free = Int64(25e9)
        for _ in 0..<500 {
            let used = ready.reduce(Int64(0)) { $0 + $1.size }
            let step = AerialPlan.step(missing: all.filter { !ready.contains($0) }, ready: ready, used: used, free: free, swappable: ready, canSwap: false)
            guard case .get(let i) = step else { XCTAssertEqual(step, .full); break }
            ready.append(i); free -= i.size; downloads += 1
        }
        XCTAssertEqual(downloads, 26)                     // 25 GB free, 12 stay free: 13 GB of 0.5 GB videos
        XCTAssertGreaterThanOrEqual(free, AerialPlan.keepFree)
    }

    func testAerialsSwapOneAtATime() {
        let ready = (0..<10).map { video($0) }, new = video(50)
        let full = AerialPlan.keepFree + 100
        // full, and not time yet: nothing moves
        XCTAssertEqual(AerialPlan.step(missing: [new], ready: ready, used: 5_000_000_000, free: full, swappable: ready, canSwap: false), .full)
        // time: the first of the swappable ones (the least recently shown) goes
        XCTAssertEqual(AerialPlan.step(missing: [new], ready: ready, used: 5_000_000_000, free: full, swappable: [ready[4], ready[2]], canSwap: true), .swap(ready[4], new))
        // nothing has been shown yet, or only a few are here: they stay
        XCTAssertEqual(AerialPlan.step(missing: [new], ready: ready, used: 5_000_000_000, free: full, swappable: [], canSwap: true), .full)
        XCTAssertEqual(AerialPlan.step(missing: [new], ready: Array(ready.prefix(3)), used: 1_500_000_000, free: full, swappable: ready, canSwap: true), .full)
        // one that wouldn't fit even then isn't downloaded for nothing
        XCTAssertEqual(AerialPlan.step(missing: [video(60, gb: 3)], ready: ready, used: 5_000_000_000, free: full, swappable: ready, canSwap: true), .full)
        XCTAssertEqual(AerialPlan.step(missing: [], ready: ready, used: 0, free: 0, swappable: [], canSwap: true), .done)
    }

    /// the NAS restarting must not empty the Apple TV
    func testAerialListTrust() {
        XCTAssertFalse(AerialPlan.trust(count: 0, known: 71, mounted: false, lastSuspicious: nil))
        XCTAssertFalse(AerialPlan.trust(count: 0, known: 71, mounted: true, lastSuspicious: nil))
        XCTAssertTrue(AerialPlan.trust(count: 0, known: 71, mounted: true, lastSuspicious: 0))
        XCTAssertTrue(AerialPlan.trust(count: 70, known: 71, mounted: true, lastSuspicious: nil))
        XCTAssertTrue(AerialPlan.trust(count: 71, known: 0, mounted: true, lastSuspicious: nil))
    }

    /// a frozen picture is played again, then replaced; a moving one is left alone
    func testPlaybackWatch() {
        var w = PlaybackWatch(), t = 0.0
        for _ in 0..<200 { t += 0.5; XCTAssertEqual(w.look(time: t, dt: 0.5), .fine) }
        var seen: [PlaybackWatch.Verdict] = []
        for _ in 0..<14 { seen.append(w.look(time: t, dt: 0.5)) }
        XCTAssertEqual(seen.filter { $0 == .nudge }.count, 1)
        XCTAssertEqual(seen.filter { $0 == .replace }.count, 1)
        XCTAssertLessThan(seen.firstIndex(of: .nudge)!, seen.firstIndex(of: .replace)!)
        // it moves again after the nudge: all forgiven
        w = PlaybackWatch()
        for _ in 0..<6 { _ = w.look(time: 10, dt: 0.5) }
        XCTAssertEqual(w.look(time: 10.5, dt: 0.5), .fine)
        XCTAssertEqual(w.look(time: 10.5, dt: 0.5), .fine)
        // one look long after the last (the app was frozen) proves nothing
        w = PlaybackWatch(); _ = w.look(time: 5, dt: 0.5)
        XCTAssertEqual(w.look(time: 5, dt: 3600), .fine)
        XCTAssertEqual(PlaybackWatch().lookOnce(.nan), .fine)
    }

    /// the aerial pauses while the TV shows something else - but never because of a report older than the last button press
    @MainActor
    func testUnseen() {
        let at = Date(timeIntervalSince1970: 1000)
        let tv = { (id: String, s: String, changed: Double) -> (String) -> EntityState? in
            { $0 == id ? EntityState(state: s, attributes: [:], lastChanged: changed, lastUpdated: changed) : nil }
        }
        XCTAssertFalse(AmbientView.unseen(usedAt: at) { _ in nil })
        XCTAssertTrue(AmbientView.unseen(usedAt: at, tv("select.lg_tv_input_source", "PC (HDMI3)", 1200)))
        XCTAssertFalse(AmbientView.unseen(usedAt: at, tv("select.lg_tv_input_source", "PC (HDMI3)", 900)))
        XCTAssertFalse(AmbientView.unseen(usedAt: at, tv("select.lg_tv_input_source", "Apple TV (HDMI1)", 1200)))
        XCTAssertFalse(AmbientView.unseen(usedAt: at, tv("select.lg_tv_input_source", "unavailable", 1200)))
        XCTAssertTrue(AmbientView.unseen(usedAt: at, tv("media_player.lg_c5", "off", 1200)))
        XCTAssertTrue(AmbientView.unseen(usedAt: at, tv("switch.lg_tv_display_panel", "off", 1200)))
    }

    // MARK: the thermostat

    @MainActor
    func testTargetNudge() {
        let a: [String: Any] = ["min_temp": 18, "max_temp": 30, "target_temp_step": 0.5]
        XCTAssertEqual(TargetNudge.next(from: 24, dir: 1, attributes: a), 24.5)
        XCTAssertEqual(TargetNudge.next(from: 30, dir: 1, attributes: a), 30)
        XCTAssertEqual(TargetNudge.next(from: 18, dir: -1, attributes: a), 18)
        XCTAssertEqual(TargetNudge.next(from: 24, dir: -1, attributes: [:]), 23)
    }

    /// a range (heat / cool) is one thing to set: both ends move
    @MainActor
    func testTargetRange() {
        let n = TargetNudge()
        XCTAssertEqual(n.goal(["target_temp_low": 20, "target_temp_high": 24]), "20-24°")
        XCTAssertEqual(n.goal(["temperature": 22.5, "target_temp_low": 20, "target_temp_high": 24]), "22.5°")
        XCTAssertNil(n.goal(["temperature": NSNull()]))
        XCTAssertEqual(ClimateView.status("cool", "22°"), "Cooling to 22°")
        XCTAssertEqual(ClimateView.status("fan_only", nil), "Fan only")
        XCTAssertEqual(ClimateView.status("unavailable", "22°"), "Unavailable")
    }

    // MARK: entities in words

    private func text(_ id: String, _ state: String, _ a: [String: Any] = [:]) -> String {
        Look.stateText(EntityState(state: state, attributes: a, lastChanged: 0, lastUpdated: 0), domain: String(id.split(separator: ".")[0]))
    }

    /// Home Assistant passes on "nan", "inf" and absurd values: they used to stop the app
    func testNumbersNeverCrash() {
        for v in ["nan", "NaN", "inf", "-inf", "Infinity", "1e300", "-1e300", "99999999999999999999999"] {
            _ = text("sensor.x", v, ["unit_of_measurement": "W"])
            _ = Double(v)!.whole
        }
        XCTAssertEqual(text("sensor.x", "nan", ["unit_of_measurement": "°C"]), "—")
        XCTAssertNil(EntityState(state: "nan", attributes: [:], lastChanged: 0, lastUpdated: 0).number)
        XCTAssertEqual(Double.nan.whole, 0)
        XCTAssertEqual(WeatherDetailView.compass(-10), " N"); XCTAssertEqual(WeatherDetailView.compass(.nan), " N"); XCTAssertEqual(WeatherDetailView.compass(314), " NW")
    }

    func testStateText() {
        XCTAssertEqual(text("sensor.t", "24.43", ["unit_of_measurement": "°C"]), "24.4°C")
        XCTAssertEqual(text("sensor.t", "24.0", ["unit_of_measurement": "°C"]), "24°C")
        XCTAssertEqual(text("sensor.t", "-0.001", ["unit_of_measurement": "°C"]), "0°C")
        XCTAssertEqual(text("sensor.e", "0.046", ["unit_of_measurement": "kWh"]), "0.05 kWh")
        XCTAssertEqual(text("sensor.q", "excellent"), "Excellent")
        XCTAssertEqual(text("sensor.q", "LTE"), "LTE")
        XCTAssertEqual(text("sensor.q", "unknown"), "—")
        XCTAssertEqual(text("scene.a", "unknown"), "Activate"); XCTAssertEqual(text("button.a", "unknown"), "Press")
        XCTAssertEqual(text("button.a", "2026-12-23T10:00:00+00:00"), "Press"); XCTAssertEqual(text("scene.a", "unavailable"), "Unavailable")
        XCTAssertEqual(text("binary_sensor.d", "on", ["device_class": "garage_door"]), "Open")
        XCTAssertEqual(text("binary_sensor.d", "off", ["device_class": "moisture"]), "Dry")
        XCTAssertEqual(text("light.l", "on", ["brightness": 128]), "50%"); XCTAssertEqual(text("light.l", "on", ["brightness": 1]), "1%")
        XCTAssertEqual(text("fan.f", "on", ["percentage": 40]), "40%"); XCTAssertEqual(text("fan.f", "on", ["preset_mode": "auto"]), "Auto")
        XCTAssertEqual(text("climate.c", "cool", ["current_temperature": 23.5]), "Cool · 23.5°")
        XCTAssertEqual(text("cover.c", "open", ["current_position": 40]), "Open · 40%"); XCTAssertEqual(text("cover.c", "closing"), "Closing")
        XCTAssertEqual(text("person.p", "not_home"), "Away"); XCTAssertEqual(text("update.u", "off"), "Up to date")
        XCTAssertEqual(text("alarm_control_panel.a", "armed_away"), "Armed away")
        XCTAssertEqual(text("weather.w", "partlycloudy"), "Partly cloudy")
        XCTAssertNotEqual(text("sensor.b", "2026-12-23T10:00:00+00:00", ["device_class": "timestamp"]), "2026-12-23T10:00:00+00:00")
        XCTAssertEqual(Look.stateText(nil, domain: "light"), "Not found")
        XCTAssertFalse(Look.isOn(domain: "climate", state: "unavailable")); XCTAssertTrue(Look.isOn(domain: "climate", state: "heat"))
        XCTAssertFalse(Look.isOn(domain: "cover", state: "closed")); XCTAssertTrue(Look.isOn(domain: "alarm_control_panel", state: "armed_home"))
    }

    /// a misspelled SF Symbol draws nothing: every one in the tables must exist
    func testSymbolsExist() {
        var all = Set(Icons.mdi.values).union(Icons.domains.values).union(Icons.sensors.values).union(Icons.others)
        for p in Icons.binary.values { all.insert(p.0); all.insert(p.1) }
        for m in ["off", "cool", "heat", "dry", "fan_only", "auto", "x"] { all.insert(ClimateView.modeSymbol(m)) }
        for w in ["clear-night", "sunny", "partlycloudy", "cloudy", "fog", "rainy", "pouring", "lightning", "snowy", "windy", "hail", "exceptional"] { all.insert(InfoChips.weatherSymbol(w)) }
        let facts = ["apparent_temperature", "humidity", "dew_point", "wind_speed", "pressure", "uv_index", "cloud_coverage", "visibility"]
        for f in WeatherDetailView.facts(Dictionary(uniqueKeysWithValues: facts.map { ($0, 1.0) })) { all.insert(f.0) }
        XCTAssertEqual(all.filter { UIImage(systemName: $0) == nil }.sorted(), [])
    }

    // MARK: the dashboard's layout

    @MainActor
    func testDashboardLayout() {
        let tile = { (e: String) -> [String: Any] in ["type": "tile", "entity": e] }
        let cfg: [String: Any] = ["views": [["sections": [
            ["cards": [["type": "heading", "heading": "One"], tile("light.a"), ["type": "heading", "heading": "Two"], tile("light.a"),
                       ["type": "horizontal-stack", "cards": [tile("light.b"), ["type": "clock"]]],
                       ["type": "conditional", "conditions": [["entity": "sun.sun", "state": "x"]], "card": tile("light.c")],
                       ["type": "entities", "title": "List", "entities": ["sensor.a", ["entity": "sensor.b", "name": "B"]]]]],
            ["cards": [["type": "heading", "heading": ""]]],
            ["visibility": [["condition": "state", "entity": "sun.sun", "state": "y"]], "cards": [tile("light.d")]],
        ]]]]
        let s = DashboardModel.sections(cfg)
        XCTAssertEqual(s.map(\.title), ["One", "Two", "List", nil]); XCTAssertEqual(s.map(\.cards.count), [1, 3, 2, 1])
        XCTAssertEqual(Set(s.map(\.id)).count, 4)
        let ids = s.flatMap(\.cards).compactMap { c -> String? in if case .tile(let t) = c.card { return t.focusID } else { return nil } }
        XCTAssertEqual(ids, ["light.a", "light.a#1", "light.b", "light.c", "sensor.a", "sensor.b", "light.d"])
        XCTAssertEqual(s[1].cards[2].visibleWhen.count, 1); XCTAssertEqual(s[3].cards[0].visibleWhen.count, 1)
    }

    @MainActor
    func testConditions() {
        let st = { (id: String) -> String? in ["a.n": "5", "a.s": "on", "a.limit": "4"][id] }
        let met = { (d: [String: Any]) -> Bool in DashboardModel.conditions([d]).allSatisfy { DashboardModel.met($0, st) } }
        XCTAssertTrue(met(["condition": "numeric_state", "entity": "a.n", "above": 4])); XCTAssertFalse(met(["condition": "numeric_state", "entity": "a.n", "above": 5]))
        XCTAssertTrue(met(["condition": "numeric_state", "entity": "a.n", "above": "a.limit", "below": 10])); XCTAssertFalse(met(["condition": "numeric_state", "entity": "a.none", "above": 0]))
        XCTAssertTrue(met(["condition": "state", "entity": "a.s", "state": ["off", "on"]])); XCTAssertFalse(met(["condition": "state", "entity": "a.s", "state_not": "on"]))
        XCTAssertTrue(met(["condition": "or", "conditions": [["entity": "a.s", "state": "off"], ["entity": "a.n", "state": "5"]]]))
        XCTAssertFalse(met(["condition": "not", "conditions": [["entity": "a.s", "state": "on"]]]))
        XCTAssertTrue(met(["condition": "screen", "media_query": "(min-width: 1px)"]))
    }

    func testPlayerFeatures() {
        let e = { (f: Int) in EntityState(state: "idle", attributes: ["supported_features": f], lastChanged: 0, lastUpdated: 0) }
        XCTAssertFalse(Player.can(e(2048), Player.play | Player.pause)); XCTAssertTrue(Player.can(e(16384), Player.play | Player.pause))
        XCTAssertTrue(Player.can(EntityState(state: "idle", attributes: [:], lastChanged: 0, lastUpdated: 0), Player.play))
    }

    /// which way a notification's text reads
    func testReadingDirection() {
        for t in ["تذكير بالموعد", "موعدك غدًا الساعة الخامسة مساءً، يرجى الحضور.", "موعدك في Dental Clinic الساعة 5:00", "تم"] { XCTAssertTrue(t.readsRightToLeft, t) }
        for t in ["Dinner at eight?", "غ 🫧 posted a new video", "غ 🫧", "Sam: تمام", "", "5:00 · 12"] { XCTAssertFalse(t.readsRightToLeft, t) }
    }

    func testNowPlaying() {
        let e = EntityState(state: "playing", attributes: ["media_title": "Song", "media_artist": "Artist", "media_duration": 200, "media_position": 50], lastChanged: 0, lastUpdated: 0)
        let np = NowPlaying.of("media_player.x", e)
        XCTAssertEqual(np?.title, "Song"); XCTAssertEqual(np?.hasTime, true)
        XCTAssertEqual(np?.elapsed(at: Date()), 50)
        XCTAssertEqual(NowPlaying.clock(3725), "1:02:05"); XCTAssertEqual(NowPlaying.clock(65), "1:05")
    }
}

private extension PlaybackWatch {
    func lookOnce(_ t: Double) -> Verdict { var w = self; return w.look(time: t, dt: 0.5) }
}
