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
        var ready: [AerialLibrary.Item] = [], downloads = 0, free = Int64(20e9)
        for _ in 0..<500 {
            let used = ready.reduce(Int64(0)) { $0 + $1.size }
            let step = AerialPlan.step(missing: all.filter { !ready.contains($0) }, ready: ready, used: used, free: free, swappable: ready, canSwap: false)
            guard case .get(let i) = step else { XCTAssertEqual(step, .full); break }
            ready.append(i); free -= i.size; downloads += 1
        }
        XCTAssertEqual(downloads, 16)                     // 20 GB free, 12 stay free: 8 GB of 0.5 GB videos
        XCTAssertGreaterThanOrEqual(free, AerialPlan.keepFree)
        // and with all the space in the world, never more than its share
        let share = Array(all.prefix(Int(AerialPlan.budget / 500_000_000)))
        XCTAssertEqual(AerialPlan.step(missing: [video(70)], ready: share, used: AerialPlan.budget, free: Int64(100e9), swappable: [], canSwap: false), .full)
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

    /// lyrics: breaks become lines, the column follows the song's position alone, and the clock never runs backwards
    func testLyrics() {
        let l = SongLyrics(["words": true, "lines": [
            ["s": 10.0, "e": 12.0, "t": "One two", "w": [[10.0, 11.0, "One "], [11.0, 12.0, "two"]]],
            ["s": 13.0, "e": 14.0, "t": "Three", "w": []], ["s": 14.0, "e": 14.0, "t": "", "w": []], ["s": 30.0, "e": 31.0, "t": "Four", "w": []]]] as [String: Any])!
        XCTAssertEqual(l.lines.map(\.kind), [.rest, .sung, .sung, .rest, .sung, .over])
        XCTAssertEqual(l.lines[3].start, 14.8, accuracy: 0.001); XCTAssertEqual(l.lines[3].end, 30)
        XCTAssertEqual(l.lines.map(\.id), Array(0..<6))
        XCTAssertNil(SongLyrics(nil)); XCTAssertNil(SongLyrics(["lines": []])); XCTAssertNil(SongLyrics(NSNull()))
        XCTAssertEqual(l.at(9.9), 0); XCTAssertEqual(l.at(10), 1); XCTAssertEqual(l.at(99), 5)
        XCTAssertEqual(l.stage(9.65), 0, accuracy: 0.001)                  // starts to move ahead of the words...
        XCTAssertGreaterThan(l.stage(10), 0.9)                             // ... and is there as they start
        XCTAssertEqual(l.stage(11.5), 1)
        XCTAssertEqual(l.stage(9.7, still: true), 1)
        var last = -1.0
        for i in 0..<4000 { let s = l.stage(Double(i) * 0.01); XCTAssertGreaterThanOrEqual(s, last - 0.001); last = s }
        XCTAssertEqual(SongLyrics.sung(10, 11, at: 10.25), 0.25, accuracy: 0.001)

        var c = LyricClock()
        c.set(20.5, now: 100, running: true, exact: false)
        XCTAssertEqual(c.at(101), 21.5, accuracy: 0.001)
        c.set(21.1, now: 101, running: true, exact: true); XCTAssertEqual(c.at(101), 21.1, accuracy: 0.001)      // the first exact one: at once
        c.set(30, now: 111, running: true, exact: true); XCTAssertEqual(c.at(111), 31.1, accuracy: 0.001)       // a later one glides in...
        var was = c.at(111)
        for i in 1...100 { let p = c.at(111 + Double(i) * 0.05); XCTAssertGreaterThan(p, was); was = p }        // ... never backwards
        XCTAssertEqual(c.at(121), 40, accuracy: 0.01)
        c.run(false, now: 121); XCTAssertEqual(c.at(150), 40, accuracy: 0.01)
        c.run(true, now: 150); XCTAssertEqual(c.at(151), 41, accuracy: 0.01)
        c.set(100, now: 151, running: true, exact: true); XCTAssertEqual(c.at(151), 100)                          // a seek: at once
    }

    @MainActor func testWhatHasLyrics() {
        func np(_ id: String, _ a: [String: Any]) -> Bool {
            let e = EntityState(state: "playing", attributes: a, lastChanged: 0, lastUpdated: 0)
            return NowPlaying.of(id, e).map { LyricsModel.isMusic($0, e) } ?? false
        }
        let song: [String: Any] = ["media_title": "A", "media_artist": "B", "media_duration": 200, "media_position": 3]
        XCTAssertTrue(np("media_player.spotify", song.merging(["media_content_id": "spotify:track:x"]) { $1 }))
        XCTAssertFalse(np("media_player.spotify", song.merging(["media_content_id": "spotify:episode:x"]) { $1 }))
        XCTAssertTrue(np("media_player.other", song.merging(["media_content_type": "music", "media_album_name": "C"]) { $1 }))
        XCTAssertFalse(np("media_player.other", song.merging(["media_content_type": "video"]) { $1 }))
        XCTAssertFalse(np("media_player.spotify", ["media_title": "A", "media_duration": 200, "media_position": 3]))
    }

    /// the time: only the digits that changed move
    func testRollingText() {
        XCTAssertEqual(RollingText.changed("4:32", "4:33"), [3])
        XCTAssertEqual(RollingText.changed("4:39", "4:40"), [2, 3])
        XCTAssertEqual(RollingText.changed("9:59", "10:00"), [0, 1, 3, 4])
        XCTAssertEqual(RollingText.changed("12:59", "1:00"), [0, 2, 3])
    }

    /// drawing or not: the pulse has to keep up with the screen's frames
    func testScreenVerdict() {
        XCTAssertEqual(ScreenKeeper.verdict(beats: 29, frames: 38), .moving)
        XCTAssertEqual(ScreenKeeper.verdict(beats: 2, frames: 38), .stuck)       // (a change elsewhere draws a frame or two)
        XCTAssertEqual(ScreenKeeper.verdict(beats: 0, frames: 38), .stuck)
        XCTAssertEqual(ScreenKeeper.verdict(beats: 0, frames: 3), .unknown)      // the screen had no frames either
    }

    /// broken downloads are cleared, and nothing else is
    func testSweep() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        for f in ["CFNetworkDownload_a1.tmp", "CFNetworkDownload_b2.tmp", "keep.mov", "other.tmp"] { try Data(count: 1000).write(to: d.appendingPathComponent(f)) }
        let r = AerialLibrary.sweep(d)
        XCTAssertEqual(r.files, 2); XCTAssertEqual(r.bytes, 2000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: d.path).sorted(), ["keep.mov", "other.tmp"])
        XCTAssertEqual(AerialLibrary.sweep(d).files, 0)
    }

    /// the slow wandering: never a visible step, never far, and it does get around
    func testWander() {
        var last = Wander.offset(at: Date(timeIntervalSinceReferenceDate: 820_000_000)), lo = last, hi = last
        for i in 1...60_000 {                                                 // over an hour, 15 times a second
            let o = Wander.offset(at: Date(timeIntervalSinceReferenceDate: 820_000_000 + Double(i) * Wander.step))
            XCTAssertLessThan(max(abs(o.width - last.width), abs(o.height - last.height)), 0.1)
            lo = CGSize(width: min(lo.width, o.width), height: min(lo.height, o.height)); hi = CGSize(width: max(hi.width, o.width), height: max(hi.height, o.height)); last = o
        }
        XCTAssertLessThanOrEqual(max(-lo.width, hi.width), 22); XCTAssertLessThanOrEqual(max(-lo.height, hi.height), 14)
        XCTAssertGreaterThan(hi.width - lo.width, 25); XCTAssertGreaterThan(hi.height - lo.height, 15)
        // it's looked at often on its way and not while it rests
        let from = Date(timeIntervalSinceReferenceDate: 90 * 9_000_000 + 50)
        var n = 0
        for d in Wander().entries(from: from, mode: .normal) { if d.timeIntervalSince(from) > 40.5 { break }; n += 1; if n > 2000 { break } }
        XCTAssertTrue((150...170).contains(n), "\(n)")
    }

    /// a title that fits (or nearly) stays put; a longer one has that much to glide
    func testMarquee() {
        XCTAssertEqual(Marquee.over(200, in: 300), 0); XCTAssertEqual(Marquee.over(301.5, in: 300), 0)
        XCTAssertEqual(Marquee.over(420.2, in: 300), 121)
    }

    /// the lyrics' lines never overlap on the way, whatever number of rows each has
    func testLyricsNeverOverlap() {
        let all: [[CGFloat]] = [[50, 100, 50, 50], [100, 50, 150, 50], [50, 50, 50, 50], [150, 150, 50, 100]]
        for tall in all {
            let h = { (j: Int) -> CGFloat in tall.indices.contains(j) ? tall[j] : 50 }
            for i in 0...300 {
                let s = Double(i) / 100
                let lines = (0..<4).filter { Double($0) - s > -1 && Double($0) - s < 2 }
                for (a, b) in zip(lines, lines.dropFirst()) {
                    let r = Double(a) - s, scale: CGFloat = r <= 0 ? 1 : 1 - (1 - LyricColumn.nextScale) * CGFloat(min(1, r))
                    XCTAssertGreaterThan(LyricColumn.top(b, at: s, height: h), LyricColumn.top(a, at: s, height: h) + h(a) * scale, "lines \(a), \(b) at \(s) of \(tall)")
                }
            }
            XCTAssertEqual(LyricColumn.top(1, at: 1, height: h), -tall[1])
        }
    }
}

private extension PlaybackWatch {
    func lookOnce(_ t: Double) -> Verdict { var w = self; return w.look(time: t, dt: 0.5) }
}
