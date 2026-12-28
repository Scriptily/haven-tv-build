import XCTest

/// The simulated live test: Haven in Apple's TV simulator, connected to a stand-in Home Assistant (tvos/Sim/fake_ha.py) with
/// made-up devices, driven by the remote's own buttons. Every tile is pressed; what it says before and after and what was
/// really sent to Home Assistant are checked. A failed check is written down and the test goes on, so one run shows it all.
final class SimulatedTests: XCTestCase {
    private static let app = XCUIApplication()
    private var app: XCUIApplication { Self.app }
    private let remote = XCUIRemote.shared
    private static var started = false

    // MARK: getting around

    override func setUpWithError() throws {
        continueAfterFailure = true
        Self.neverWaitForIdle()
        if !Self.started || app.state != .runningForeground {
            app.launchArguments = ["-haHost", "127.0.0.1", "-haTLSName", "fake.local", "-haTokenCopy", "simulated"]
            app.launch()
            Self.started = true
            wait(3)
        }
    }

    /// XCUITest waits until nothing in the app moves before it does anything - with a video playing, that's never
    private static var swizzled = false
    private static func neverWaitForIdle() {
        guard !swizzled, let c = NSClassFromString("XCUIApplicationProcess") else { return }
        swizzled = true
        let one: @convention(block) (AnyObject, Bool) -> Void = { _, _ in }
        let two: @convention(block) (AnyObject, Bool, Bool) -> Void = { _, _, _ in }
        for (name, imp) in [("waitForQuiescenceIncludingAnimationsIdle:", imp_implementationWithBlock(one)),
                            ("waitForQuiescenceIncludingAnimationsIdle:isPreEvent:", imp_implementationWithBlock(two))] {
            if let m = class_getInstanceMethod(c, NSSelectorFromString(name)) { method_setImplementation(m, imp); print("no idle waits: \(name)") }
        }
    }

    private func wait(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

    /// ask the stand-in Home Assistant something, or tell it to do something
    @discardableResult
    private func ha(_ what: String, _ q: [String: String] = [:]) -> Any? {
        var u = URLComponents(string: "https://127.0.0.1:8123/test/\(what)")!
        u.queryItems = q.map { URLQueryItem(name: $0.key, value: $0.value) }
        u.percentEncodedQuery = u.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var out: Any?
        let done = expectation(description: what)
        URLSession.shared.dataTask(with: u.url!) { d, _, e in
            if let e { print("stand-in: \(what): \(e.localizedDescription)") }
            out = d.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 90)
        return out
    }
    private func shot(_ name: String) { ha("shot", ["name": name]) }
    private func note(_ t: String) { ha("note", ["t": t]) }
    private func json(_ o: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)! }
    private func calls() -> [String] {
        (ha("calls") as? [[String: Any]] ?? []).map { "\($0["call"] as? String ?? "") \($0["entity"] as? String ?? "")" }
    }
    private func check(_ ok: Bool, _ what: String) {
        note((ok ? "ok    " : "FAIL  ") + what)
        if !ok { XCTFail(what) }
    }

    private func press(_ b: XCUIRemote.Button, _ settle: Double = 0.45) { remote.press(b); wait(settle) }
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    private func value(_ id: String) -> String { let e = element(id); return e.exists ? e.value as? String ?? "" : "(not there)" }

    /// what has the focus: its id and place
    private func focus() -> (id: String, frame: CGRect) {
        let q = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true"))
        for e in q.allElementsBoundByIndex.reversed() where e.exists { return (e.identifier.isEmpty ? e.label : e.identifier, e.frame) }
        return ("", .zero)
    }

    /// moves the focus to a control with the arrows, as a person would
    @discardableResult
    private func go(_ id: String, steps: Int = 60) -> Bool {
        var stuck = 0
        for _ in 0..<steps {
            let f = focus()
            if f.id == id { return true }
            let t = element(id)
            guard t.exists else { return false }
            let r = t.frame, dy = r.midY - f.frame.midY, dx = r.midX - f.frame.midX
            let vertical = abs(dy) > min(r.height, max(f.frame.height, 1)) / 2
            var b: XCUIRemote.Button = vertical ? (dy > 0 ? .down : .up) : (dx > 0 ? .right : .left)
            if stuck > 0 { b = vertical ? (stuck % 2 == 1 ? (dx > 0 ? .right : .left) : b) : (stuck % 2 == 1 ? .down : .up) }
            press(b, 0.3)
            stuck = focus().id == f.id ? stuck + 1 : 0
            if stuck > 5 { return false }
        }
        return focus().id == id
    }

    /// the screen Haven is on, by its own log (which arrives every few seconds)
    private func onScreen(_ s: String) -> Bool {
        for _ in 0..<16 { if (ha("log", ["has": "screen:"]) as? [String])?.last == "screen: \(s)" { return true }; wait(0.5) }
        return false
    }

    private func dashboard() {
        ha("live", ["j": json(["cmd": "screen", "screen": "dashboard", "name": "dashboard"])])
        wait(1.5)
    }
    private func aerials() { ha("live", ["j": json(["cmd": "screen", "screen": "ambient", "name": "ambient"])]); wait(2) }
    private func fresh() { ha("reset"); wait(0.5); ha("drop", ["s": "0"]); wait(4); dashboard() }      // (reconnected: every state anew)

    // MARK: the aerials

    func test01_OpensOnTheAerials() {
        wait(6)
        shot("01-first-screen")
        let log = ha("log", ["has": "screen:"]) as? [String] ?? []
        check(!log.contains("screen: dashboard"), "opens on the aerials")
        var moving = 0.0
        for _ in 0..<25 { moving = ((ha("moving") as? [String: Any])?["diff"] as? NSNumber)?.doubleValue ?? 0; if moving > 0.3 { break }; wait(2) }
        check(moving > 0.3, "the aerial video plays (change between two pictures: \(moving))")
        shot("02-aerials")
    }

    func test02_AnyPressBringsTheDashboard() {
        for (name, b) in [("Select", XCUIRemote.Button.select), ("Menu", .menu), ("Up", .up), ("Right", .right)] {
            aerials(); _ = calls()
            press(b, 1.6)
            check(onScreen("dashboard"), "\(name) on the aerials opens the dashboard")
            check(calls().isEmpty, "... and presses nothing on it")
            let f = focus().id
            check(!f.isEmpty && f != "__home", "... with a control ready (\(f))")
        }
        shot("03-dashboard-top")
    }

    // MARK: every tile

    func test03_EveryTile() {
        fresh()
        let spec = ha("spec") as? [[String: Any]] ?? []
        check(spec.count > 45, "\(spec.count) kinds of tile")
        for (i, t) in spec.enumerated() {
            let s = { (k: String) in t[k] as? String ?? "" }
            let id = s("id"), name = s("name")
            guard go(id) else { check(false, "\(id): the remote couldn't reach it (focus on \(focus().id))"); continue }
            let before = value(id)
            if !s("before").isEmpty { check(before == s("before"), "\(id) says \"\(before)\" (expected \"\(s("before"))\")") }
            check(element(id).label == name, "\(id) is named \"\(element(id).label)\"")
            if i % 8 == 0 { wait(0.4); shot(String(format: "10-tiles-%02d", i)) }
            _ = calls()
            press(.select, 0.7)
            if !s("confirm").isEmpty {
                check(calls().isEmpty, "\(id): asks first")
                shot("11-asks-\(id)")
                let yes = app.buttons[s("confirm")].firstMatch
                check(yes.waitForExistence(timeout: 3), "\(id): the question has \"\(s("confirm"))\"")
                for _ in 0..<4 where focus().id != s("confirm") { press(.up, 0.3) }
                for _ in 0..<4 where focus().id != s("confirm") { press(.left, 0.3) }
                press(.select, 1.0)
            }
            let sent = calls().map { String($0.split(separator: " ")[0]) }
            let want = s("call").isEmpty ? [] : [s("call")]
            check(sent == want, "\(id): a press sends \(sent) (expected \(want))")
            if !s("after").isEmpty {
                var after = value(id)
                for _ in 0..<8 where after != s("after") { wait(0.3); after = value(id) }
                check(after == s("after"), "\(id) then says \"\(after)\" (expected \"\(s("after"))\")")
            }
            check(focus().id == id, "\(id) keeps the focus (\(focus().id))")
        }
        shot("12-tiles-end")
    }

    /// the press and hold menus
    func test04_Menus() {
        fresh()
        for (id, pick, call) in [("fan.purifier", "Sleep", "fan.set_preset_mode"), ("humidifier.dry", "Clothes Drying", "humidifier.set_mode"),
                                 ("light.floor_lamp", "75%", "light.turn_on"), ("cover.blinds", "Close", "cover.close_cover"),
                                 ("select.program", "Turbo+", "select.select_option"), ("climate.tile", "Off", "climate.set_hvac_mode")] {
            guard go(id) else { check(false, "\(id): not reached"); continue }
            _ = calls()
            remote.press(.select, forDuration: 1.2); wait(1.0)
            shot("20-menu-\(id)")
            let picked = { self.app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true AND label == %@", pick)).firstMatch.exists }
            for _ in 0..<8 where !picked() { press(.down, 0.3) }
            press(.select, 1.0)
            let sent = calls()
            check(sent == ["\(call) \(id)"], "\(id): \"\(pick)\" sends \(sent)")
            wait(0.5)
            check(focus().id == id, "\(id): the focus is back on it after the menu (\(focus().id))")
        }
        // nothing to choose: a long press must neither open an empty menu nor leave the tile pressed in
        if go("sensor.temp") {
            remote.press(.select, forDuration: 1.2); wait(0.8); shot("21-long-press-sensor")
            press(.right, 0.5); check(focus().id != "sensor.temp", "a long press on a sensor doesn't get stuck")
        }
    }

    // MARK: the cards

    func test05_Thermostats() {
        fresh()
        check(go("thermostat+:climate.ac"), "the AC's plus is reached")
        shot("30-thermostats")
        _ = calls()
        for _ in 0..<3 { press(.select, 0.15) }
        wait(1.8)
        check(calls() == ["climate.set_temperature climate.ac"], "three quick presses on plus are one call")
        check(element("thermostat:climate.ac").label == "Air Conditioner", "it has the dashboard's own name (\(element("thermostat:climate.ac").label))")
        check(value("thermostat:climate.ac") == "Cooling to 25°", "it says \(value("thermostat:climate.ac"))")
        check(go("thermostat+:climate.range"), "the range's plus is reached")
        press(.select, 1.8)
        check(value("thermostat:climate.range") == "Auto · 20.5-24.5°", "a range moves as one: \(value("thermostat:climate.range"))")
        check(go("thermostat:climate.gone"), "the unavailable one is reached"); _ = calls()
        press(.select, 0.8); shot("31-thermostat-unavailable")
        check(!element("done").exists, "an unavailable thermostat opens nothing")
        check(value("thermostat:climate.gone") == "Unavailable", "it says \(value("thermostat:climate.gone"))")

        ha("fail", ["e": "climate.ac"])
        go("thermostat+:climate.ac"); press(.select, 1.8); shot("34-ac-refused"); ha("fail"); wait(1)
        check(value("thermostat:climate.ac").contains("25°"), "a refused change goes back: \(value("thermostat:climate.ac"))")

        // the AC's own page
        check(go("thermostat:climate.ac"), "the AC card is reached")
        press(.select, 1.2); shot("32-ac-page")
        check(element("done").exists, "the AC's page opens")
        for chip in ["hvac_mode:dry", "fan_mode:diffuse", "swing_mode:Lower Swing", "swing_horizontal_mode:Swing"] {
            _ = calls()
            let there = go(chip); wait(0.3)
            shot("33-ac-\(chip.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: " ", with: ""))")
            check(there, "\(chip) is reached (\(focus().id))")
            press(.select, 1.0)
            check(value(chip) == "Selected", "\(chip) is lit"); check(calls().count == 1, "\(chip): one call")
        }
        press(.menu, 1.2)
        check(focus().id == "thermostat:climate.ac", "Back returns to the card (\(focus().id))")
    }

    func test06_Media() {
        fresh()
        for (id, call, after) in [("media:media_player.spotify", "media_player.media_play_pause", "paused"), ("media:media_player.tv", "media_player.turn_on", ""),
                                  ("media:media_player.gone", "", "")] {
            check(go(id), "\(id) is reached"); _ = calls(); wait(0.4)
            shot("40-\(id.replacingOccurrences(of: ":", with: "-"))")
            press(.select, 1.0)
            let sent = calls()
            check(sent.map { String($0.split(separator: " ")[0]) } == (call.isEmpty ? [] : [call]), "\(id): a press sends \(sent)")
            if !after.isEmpty { check((ha("state", ["e": String(id.dropFirst(6))]) as? [String: Any])?["s"] as? String == after, "\(id) is \(after)") }
        }
        check(go("media:media_player.idle"), "the idle player is reached"); _ = calls()
        press(.select, 1.2); shot("41-idle-player-page")
        check(element("done").exists && calls().isEmpty, "a player with nothing to play opens its page")
        check(!element("next").exists && !element("volumeup").exists, "... without buttons it can't do")
        press(.menu, 1.0)
        // the page, by press and hold
        go("media:media_player.spotify"); remote.press(.select, forDuration: 1.2); wait(1.0); shot("42-media-menu")
        press(.select, 1.4); shot("43-player-page")
        check(element("done").exists, "the first menu item opens the player's page")
        if element("done").exists {
            _ = calls()
            check(focus().id == "playpause", "play has the focus (\(focus().id))")
            press(.right, 0.4); press(.select, 1.5); shot("44-next-song")
            check(calls().first?.hasPrefix("media_player.media_next_track") ?? false, "next sends the next song")
            check(app.staticTexts["Another Song"].exists, "the new song shows")
            press(.right, 0.4); press(.right, 0.4); press(.select, 0.8)
            check(calls().first?.hasPrefix("media_player.volume_up") ?? false, "volume up")
            press(.menu, 1.0)
        }
        check(focus().id == "media:media_player.spotify", "Back returns to the player (\(focus().id))")
        press(.playPause, 0.8)
        check(calls().last?.hasPrefix("media_player.media_play_pause") ?? false, "the remote's play / pause works anywhere")
    }

    func test07_Weather() {
        fresh()
        check(go("weather:weather.gone"), "the unavailable weather is reached"); press(.select, 1)
        check(!element("done").exists, "it opens nothing")
        ha("set", ["e": "weather.gone", "s": "sunny", "a": json(["supported_features": 1, "temperature": 21])]); wait(2.5)
        shot("54-weather-came-back")
        for (i, e) in ["openweathermap", "nights", "none"].enumerated() {
            check(go("weather:weather.\(e)"), "weather.\(e) is reached"); wait(1.5)
            shot("50-weather-\(i)-\(e)")
            press(.select, 0.4); if i == 0 { shot("51-weather-page-loading") }
            wait(2.2); shot("52-weather-page-\(e)")
            check(element("done").exists, "weather.\(e): its page opens")
            press(.menu, 1.0)
            check(focus().id == "weather:weather.\(e)", "Back returns to it (\(focus().id))")
        }
        wait(9); shot("53-weather-no-forecast")
    }

    func test08_Lists() {
        fresh()
        check(go("todo:c1"), "the first missed call is reached"); shot("60-missed-calls"); _ = calls()
        press(.select, 0.25); shot("61-check"); wait(1.5)
        check(calls() == ["todo.update_item todo.missed_calls"], "a press marks it done")
        check(!element("todo:c1").exists, "it leaves the list")
        check(focus().id == "todo:c2", "the focus goes to the next one (\(focus().id))")
        press(.select, 2.5); shot("62-calls-done")
        check(!element("todo:c2").exists, "the last one goes, with its card")
        let f = focus().id
        check(!f.isEmpty && f != "__home", "the focus is on something (\(f))")
        press(.down, 0.4); check(focus().id != f, "and moves on")
        check(go("todo:s1"), "the shopping list is reached"); shot("63-lists-and-stacks")
        check(element("sensor.words#1").exists, "a card shown only with guests is there")
        ha("set", ["e": "input_boolean.guests", "s": "off"]); wait(1)
        check(!element("sensor.words#1").exists, "... and goes when they do")
    }

    // MARK: things going wrong

    func test09_TroublesAtHome() {
        fresh()
        // refused
        go("switch.heater"); ha("fail", ["e": "switch.heater"]); press(.select, 0.35); shot("70-refused"); wait(0.8); shot("71-refused-message")
        check(value("switch.heater") == "Off", "a refused press leaves the tile as it was"); ha("fail")
        // slow
        ha("slow", ["e": "switch.heater", "s": "3"]); press(.select, 1.2); shot("72-slow-ring"); wait(3)
        check(value("switch.heater") == "On", "a slow one gets there")
        ha("slow", ["e": "switch.heater", "s": "0"])
        // gone, back, removed for good
        ha("set", ["e": "switch.heater", "s": "unavailable"]); wait(0.6); shot("73-gone")
        check(value("switch.heater") == "Unavailable", "it says so when a device drops off")
        ha("set", ["e": "switch.heater", "s": "off"]); wait(0.6); check(value("switch.heater") == "Off", "and when it's back")
        // the dashboard edited while it's open
        ha("layout", ["without": "1"]); wait(2); shot("74-section-removed")
        check(!element("switch.heater").exists, "a section taken off the dashboard goes")
        check(!focus().id.isEmpty && focus().id != "__home", "the focus is on something (\(focus().id))")
        ha("layout"); wait(2); check(element("switch.heater").exists, "and comes back")
        // a busy house
        go("light.plain"); ha("storm", ["s": "12"]); wait(1)
        remote.press(.select, forDuration: 0.1); wait(1); check(value("light.plain") == "On", "a press works while hundreds of sensors change")
        press(.right); press(.down); press(.left); check(app.state == .runningForeground, "still running")
        wait(8)
        // Home Assistant restarts
        ha("drop", ["s": "10"]); wait(5); shot("75-reconnecting")
        check(app.staticTexts["Reconnecting"].exists || app.descendants(matching: .any)["Reconnecting"].exists, "it says it's reconnecting")
        ha("set", ["e": "light.plain", "s": "off"]); wait(22); shot("76-back")
        check(value("light.plain") == "Off", "after a restart it shows what changed meanwhile")
        go("light.plain"); press(.select, 1.2); check(value("light.plain") == "On", "and controls work again")
    }

    func test10_NotificationsAndCalls() {
        fresh()
        let n = { (i: Int, t: String, m: String) in self.ha("notify", ["j": self.json(["kind": "notification", "uid": "\(i)", "app_id": "com.apple.MobileSMS", "title": t, "subtitle": "", "message": m, "category": "social"])]) }
        aerials()
        _ = n(1, "Sam", "Dinner at eight?"); wait(1.2); shot("80-note-aerials")
        for i in 2...7 { _ = n(i, "Alex", "Message number \(i)") }
        wait(1.5); shot("81-notes-many")
        fresh(); aerials()
        _ = n(20, "تذكير بالموعد", "موعدك غدًا الساعة الخامسة مساءً، يرجى الحضور قبل الموعد بعشر دقائق."); _ = n(21, "Sam", "موعدك في Dental Clinic الساعة 5:00")
        _ = n(22, "تذكير بالموعد", "تم"); wait(1.5); shot("85-notes-arabic")
        ha("notify", ["j": json(["kind": "call", "uid": "90", "app_id": "com.apple.mobilephone", "title": "Sam", "message": "Incoming Call"])]); wait(1.3); shot("82-call-aerials")
        dashboard(); shot("83-call-dashboard")
        ha("notify", ["j": json(["kind": "call_ended", "uid": "90"])]); wait(3.6); shot("84-call-ended")
        check(!app.staticTexts["Incoming call"].exists, "the call pill is gone after the call ended")
        check(app.state == .runningForeground, "still running after a burst of notifications")
    }

    func test11_News() {
        fresh(); aerials(); wait(2); shot("90-news")
        let item = { (status: String, title: String) -> [String: Any] in ["id": status, "kind": "tech", "kind_label": "Tech", "title": title, "source": "Example", "date": Date().timeIntervalSince1970 - 600, "status": status, "summary": status == "ok" ? String(repeating: "A very long summary that goes on and on. ", count: 14) : ""] }
        ha("news", ["items": json([item("summarizing", "One being summarized")])]); wait(1.5); shot("91-news-generating")
        ha("news", ["items": json([item("ok", String(repeating: "A headline that never seems to end, ", count: 8))])]); wait(1.5); shot("92-news-long")
        ha("news", ["items": json([item("no_content", "An article nobody can read")])]); wait(1.5); shot("93-news-no-content")
        ha("news", ["items": "[]"]); wait(1.5); shot("94-news-none")
    }

    // MARK: coming and going

    func test12_IdleAndBackground() {
        fresh()
        // left alone with something open: the aerials, with nothing left lying over them
        ha("ambient", ["min": "0.5"]); wait(1)
        go("fan.purifier"); remote.press(.select, forDuration: 1.2); wait(40); shot("a0-idle-with-menu")
        check(onScreen("ambient"), "a menu left open: the aerials come after a while")
        check(!app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Manual'")).firstMatch.exists, "and the menu is gone")
        dashboard(); shot("a1-after-idle-menu")
        check(!focus().id.isEmpty, "and the dashboard still works (\(focus().id))")
        check(go("lock.front"), "the lock is reached"); press(.select, 1); wait(40); shot("a2-idle-with-question")
        check(onScreen("ambient") && !app.buttons["Unlock"].exists, "a question left open is gone with the aerials")
        dashboard()
        check(go("thermostat:climate.ac"), "the AC is reached"); press(.select, 1.2); wait(40); shot("a3-idle-with-page")
        check(onScreen("ambient") && !element("done").exists, "a page left open is gone too")
        let moving = ((ha("moving") as? [String: Any])?["diff"] as? NSNumber)?.doubleValue ?? 0
        check(moving > 0.3, "and the aerial plays (\(moving))")
        ha("ambient", ["min": "30"])
        // out of the app and back
        dashboard(); remote.press(.home); wait(4); app.activate(); wait(5); shot("a4-back-in-front")
        check(onScreen("ambient"), "opened again: the aerials")
        let again = ((ha("moving") as? [String: Any])?["diff"] as? NSNumber)?.doubleValue ?? 0
        check(again > 0.3, "playing (\(again))")
        press(.select, 1.5); check(onScreen("dashboard"), "and one press brings the dashboard")
        check((ha("errors") as? [String] ?? []).isEmpty, "no errors in Haven's log: \(ha("errors") ?? [])")
    }

    /// the song's words: filling in, line by line, a break, paused, right to left, making room for "up next", and none
    func test15_Lyrics() {
        app.terminate(); app.launch(); wait(3)              // (not in the app that test14 stopped the clock of)
        fresh(); aerials()
        let stuck = (ha("log", ["has": "stands still"]) as? [String])?.count ?? 0
        func song(_ kind: String, _ at: Double, _ name: String, _ after: Double = 1.6, _ more: [String: String] = [:]) {
            ha("song", ["kind": kind, "at": "\(at)"].merging(more) { $1 }); wait(after); shot(name)
        }
        song("words", 2, "l0-intro-dots", 3)
        for (i, at) in [10.5, 15.5, 20.5].enumerated() { song("words", at, "l\(i + 1)-words", 1) }
        song("words2", 13.5, "l5-long-line", 3)
        song("words3", 27, "l6-break", 3)
        song("words", 17, "l7-paused", 2, ["state": "paused"])
        press(.playPause, 1.5)
        song("lines", 13, "l8-line-by-line", 3)
        song("ar", 9, "l9-arabic", 3)
        song("words4", 41.5, "la-up-next", 2.5, ["len": "52", "from": "42.5"])
        song("none", 12, "lb-none", 2, ["title": "No Lyrics Here, But a Title That Is Quite Long All the Same, Remastered"])
        var log: [String] = []
        for _ in 0..<10 { log = ha("log", ["has": "lyrics:"]) as? [String] ?? []; if log.last == "lyrics: none for this song" { break }; wait(1) }
        check(log.contains { $0.contains("word by word") } && log.contains { $0.contains("line by line") } && log.last == "lyrics: none for this song", "found, by word and by line, and none: \(log.suffix(8))")
        check(((ha("log", ["has": "stands still"]) as? [String])?.count ?? 0) == stuck, "the screen kept moving all along")
        check((ha("errors") as? [String] ?? []).isEmpty, "no errors in Haven's log")
    }

    /// SwiftUI's own clock dies (as it did after a long sleep, 2026-12-28): Haven notices and gets the screen going again
    func test14_StuckScreen() {
        for step in [1, 2] {
            aerials(); shot("s\(step)-before")
            let had = (ha("log", ["has": "the screen moves again"]) as? [String])?.count ?? 0
            ha("live", ["j": json(["cmd": "freeze", "step": step, "name": "freeze"])])
            var again = false
            for _ in 0..<40 { wait(0.5); if ((ha("log", ["has": "the screen moves again"]) as? [String])?.count ?? 0) > had { again = true; break } }
            let sim = ha("log", ["has": "sim: "]) as? [String] ?? [], still = ha("log", ["has": "stands still"]) as? [String] ?? []
            note("      \(sim.suffix(2)) \(still)")
            check(sim.suffix(2).first?.hasPrefix("sim: before: moving") == true && sim.last?.hasPrefix("sim: after: stuck") == true, "step \(step): the screen really stood still")
            check(again, "step \(step): it moves again")
            wait(1); shot("s\(step)-after")
            let moving = ((ha("moving") as? [String: Any])?["diff"] as? NSNumber)?.doubleValue ?? 0
            check(moving > 0.3, "step \(step): the aerial plays (\(moving))")
            press(.select, 1.6)
            check(onScreen("dashboard"), "step \(step): a press brings the dashboard")
            check(!focus().id.isEmpty && focus().id != "__home", "step \(step): with a control ready (\(focus().id))")
            shot("s\(step)-dashboard")
        }
    }

    /// for the eye: the big moves, one after the other (recorded by the workflow)
    func test13_Transitions() {
        fresh(); aerials(); wait(2); note("transitions start")
        for _ in 0..<3 { press(.select, 2); aerials() }
        press(.select, 1.5); for _ in 0..<8 { press(.down, 0.5) }; for _ in 0..<8 { press(.up, 0.5) }
        note("transitions end")
    }
}
