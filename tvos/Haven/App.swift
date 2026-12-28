import SwiftUI
import UIKit

@main
struct HavenApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    init() {
        Log.installCrashHandlers()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.ha)
                .onAppear { model.launch() }
        }
        .onChange(of: phase) { _, p in model.scenePhase(p) }
    }
}

/// a short message at the top of the screen: something is being done, it worked, it didn't, or a word from Home Assistant
struct Toast: Equatable {
    enum Kind { case info, busy, done, failed }
    var kind = Kind.info
    let text: String
}

/// Everything the app is doing: pairing or connected, which screen is up, the toast from the PC.
@MainActor
final class AppModel: ObservableObject {
    enum Screen: String { case pairing, home, ambient, dashboard }
    /// Haven opens on the aerials, always (the user's choice, 2026-12-23): any press on the remote brings the dashboard
    @Published var screen: Screen = Settings().paired ? .ambient : .pairing {
        didSet { if screen != oldValue { screenAt = Date(); Log.shared.add("screen: \(screen.rawValue)") } }
    }
    private var screenAt = Date()
    @Published var toast: Toast? { didSet { if toast != nil { toastClear() } } }

    let settings = Settings()
    lazy var ha = HAConnection(settings: settings)
    lazy var rest = HAREST(settings: settings)
    lazy var remote = Remote(rest: rest, app: self)
    let discovery = Discovery()
    lazy var pairing = Pairing(settings: settings)
    lazy var alerts = Alerts(ha: ha, rest: rest)
    lazy var aerials = AerialLibrary(rest: rest)
    lazy var dashboard = DashboardModel(ha: ha)
    lazy var upNext = UpNextModel(ha: ha)
    lazy var news = NewsModel(ha: ha)
    lazy var lyrics: LyricsModel = {
        let m = LyricsModel(ha: ha)
        m.wanted = { [weak self] in self.map { $0.screen == .ambient && !$0.resting } ?? false }
        return m
    }()
    private var topShelf: TopShelfWriter?
    lazy var keeper = ScreenKeeper(app: self)
    /// in the background: nothing ticks and nothing animates (an animation running as Haven leaves is what got stuck)
    @Published private(set) var resting = false
    /// just back: everything goes straight to what's true now - no rolling digits, no text sliding into place
    @Published private(set) var settling = false
    /// the screen can't animate (ScreenKeeper): everything shows at once instead, looked at anew every second
    @Published private(set) var still = false
    @Published private(set) var nudge = 0
    private var stillTimer: Timer?
    func standStill(_ on: Bool) {
        guard on != still else { return }
        still = on
        stillTimer?.invalidate(); stillTimer = nil
        if on {
            Log.shared.add("the screen can't move - showing everything without animations", level: .warning)
            stillTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.nudge += 1 } }
        }
    }
    /// the last remote press - the dashboard goes back to the ambient screen after `ambientAfter` without one
    private(set) var lastInput = Date()
    var ambientAfter: TimeInterval = 120              // Home Assistant's setting (ambient_after_min, now 2) wins
    func touch() { lastInput = Date() }
    /// someone at the TV used Haven (a press, the focus moved on the dashboard, Haven opened) - not Haven moving itself
    private(set) var usedAt = Date.distantPast
    func focusMoved() { if screen == .dashboard, Date().timeIntervalSince(screenAt) > 3 { usedAt = Date() } }

    /// any press or swipe on the remote while the aerials show: back to the dashboard
    func wake() {
        touch(); usedAt = Date()
        if screen == .ambient { Log.shared.add("woken by the remote"); wokeAt = Date(); screen = .dashboard }
    }
    /// the press that woke the aerials ends on the dashboard a moment later - it must not also press whatever got the focus
    private(set) var wokeAt = Date.distantPast
    var pressesOK: Bool { Date().timeIntervalSince(wokeAt) > 0.5 }
    /// bumped whenever the dashboard should put the focus back on its first tile (shown again, Haven back in front)
    @Published var focusReset = 0
    /// Make tvOS look for a focus again. It picks one once; if nothing was focusable at that moment (at launch the tiles
    /// are still loading from Home Assistant) it stays on nothing, and every press goes nowhere - the dashboard and the
    /// aerials never reacted to the remote until build 33. Set by the window watcher.
    var refocusHook: (() -> Void)?
    func refocus() { if let h = refocusHook { h() } else { Log.shared.add("refocus: no hook yet") } }
    var whereHook: (() -> String)?
    private var launched = false

    func launch() {
        guard !launched else { return }
        launched = true
        Log.shared.add("Haven \(Remote.version) started")
        Log.shared.add("signing: \(SharedStore.diagnosis)")
        applyAwake()                                             // stays on - except by the rules in keepAwake
        if settings.paired { connect() } else { startPairing() }
    }

    /// Haven keeps the Apple TV (and so the TV) awake, except in Sleep mode. Away from the room, Home Assistant turns just the TV's screen off and the Apple TV stays on (the
    /// user's choice, 2026-11-09 - it used to let the Apple TV sleep after an hour away).
    var keepAwake: Bool {
        ha.state("input_boolean.sleep_mode")?.state != "on"
    }
    private var awakeShown: Bool?
    private var awakeTimer: Timer?

    func applyAwake() {
        let k = keepAwake
        UIApplication.shared.isIdleTimerDisabled = k
        if awakeShown != k {
            if awakeShown != nil { Log.shared.add(k ? "keeping the Apple TV awake again" : "letting the Apple TV sleep (sleep mode)") }
            awakeShown = k
        }
    }

    private func connect() {
        screen = .ambient
        touch()
        aerials.start()
        _ = news                                                // headlines + AI summaries, from Home Assistant (news.py)
        Task { await loadConfig() }
        awakeTimer?.invalidate()
        awakeTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        ha.findAgain = {
            let d = Discovery()
            d.start()
            for i in 1...20 {                                  // 20 s of Bonjour, then the network scan
                if let f = d.found.first { d.stop(); return (host: f.host, port: f.port) }
                try? await Task.sleep(for: .seconds(1))
                if i == 15 { await d.scan() }
            }
            d.stop()
            return d.found.first.map { (host: $0.host, port: $0.port) }
        }
        _ = alerts                                              // subscribes on every (re)connect
        _ = dashboard                                           // reads the Apple TV dashboard on every (re)connect
        if topShelf == nil { topShelf = TopShelfWriter(model: self) }
        ha.start()
        remote.start()
    }

    private func startPairing() {
        screen = .pairing
        discovery.start()
        Task {
            // the first Home Assistant found on the network (there's one); no Bonjour answer in 15 s -> scan the network
            var waited = 0
            while discovery.found.isEmpty {
                try? await Task.sleep(for: .seconds(1)); waited += 1
                if waited == 15 || waited % 120 == 0 { await discovery.scan() }
            }
            pairing.begin(with: discovery.found[0])
            while pairing.phase != .done {
                try? await Task.sleep(for: .seconds(1))
                if case .failed = pairing.phase { return }
            }
            discovery.stop()
            connect()
        }
    }

    func scenePhase(_ p: ScenePhase) {
        switch p {
        case .active:
            Log.shared.add("app in front")
            applyAwake()
            let back = resting
            if back {
                settling = true; resting = false
                lyrics.refresh()
                Task { try? await Task.sleep(for: .milliseconds(500)); settling = false }
            }
            keeper.start(back: back)
            if settings.paired {
                Task { await remote.hello(foreground: true) }
                usedAt = Date()
                focusReset += 1
                touch()
                ha.resume()
            }
        case .background:
            Log.shared.add("app in background")
            keeper.stop()
            standStill(false)
            resting = true
            // opened again = the aerials. Changed now, while nobody's looking: the picture tvOS keeps of the app is already
            // the aerials, and a Top Shelf link that opens it can still ask for something else. (Siri or a system dialog
            // over Haven only make it "inactive": it stays where it was.)
            if settings.paired { screen = .ambient }
            if settings.paired { Task { await remote.hello(foreground: false) } }
            let anew = keeper.rebuilt
            Task {
                await Log.shared.flush()
                if anew, resting { exit(0) }                    // its view had to be replaced: the next opening starts clean
            }
            ha.suspend()
        default: break
        }
    }

    private func tick() {
        applyAwake()
        if (screen == .dashboard || screen == .home), Date().timeIntervalSince(lastInput) > ambientAfter {
            Log.shared.add("idle \(Int(ambientAfter / 60)) min - back to the ambient screen")
            screen = .ambient
        }
    }

    /// Haven's settings in Home Assistant (haven/save_config): how long the dashboard waits before the ambient screen
    func loadConfig() async {
        guard let o = try? await rest.json("api/haven/config", method: "GET") else { return }
        if let m = (o["ambient_after_min"] as? NSNumber)?.doubleValue, m >= 0.5 { ambientAfter = m * 60 }
    }

    func reloadConfig() async { Log.shared.add("reload requested"); await loadConfig() }

    /// a haven:// link (the Top Shelf): haven://ambient, haven://dashboard, haven://run?entity=script.lights_on
    func open(_ url: URL) {
        guard url.scheme == "haven" else { return }
        Log.shared.add("opened from the Top Shelf: \(url.host ?? "")")
        touch()
        switch url.host {
        case "ambient": screen = .ambient
        case "dashboard": screen = .dashboard
        case "run":
            let e = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "entity" }?.value ?? ""
            guard e.contains(".") else { return }
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            run(e, name: q?.first { $0.name == "name" }?.value)
        default: break
        }
    }

    private func run(_ entity: String, name given: String?) {
        let domain = String(entity.split(separator: ".").first ?? "")
        let service: (String, String)
        switch domain {
        case "script": service = ("script", "turn_on")
        case "scene": service = ("scene", "turn_on")
        case "button", "input_button": service = (domain, "press")
        default: service = (domain, "toggle")
        }
        let name = given ?? ha.state(entity)?.name ?? entity
        Log.shared.add("top shelf: \(service.0).\(service.1) \(entity)")
        toast = Toast(kind: .busy, text: name)
        Task {
            // done only once Home Assistant has confirmed it (call() first makes sure the connection is really alive)
            let ok = await ha.call(service.0, service.1, target: ["entity_id": entity])
            toast = ok ? Toast(kind: .done, text: name) : Toast(kind: .failed, text: "\(name) didn't go through")
            await topShelf?.write()
        }
    }

    /// a control on the dashboard: done, or a message saying it wasn't
    @discardableResult
    func act(_ name: String, _ domain: String, _ service: String, data: [String: Any] = [:], entity: String, target: [String: Any]? = nil) async -> Bool {
        let t = target ?? ["entity_id": entity]
        let ok = await ha.call(domain, service, data: data, target: t.isEmpty ? nil : t)
        if !ok { toast = Toast(kind: .failed, text: "\(name) didn't go through") }
        return ok
    }

    /// Play/Pause on the remote: whatever the ambient screen shows as playing
    func playPause() {
        guard let np = NowPlaying.pick(ha) else { return }
        Log.shared.add("play/pause \(np.entity)")
        Task {
            if await !ha.call("media_player", "media_play_pause", target: ["entity_id": np.entity]) {
                toast = Toast(kind: .failed, text: np.paused ? "Couldn't play" : "Couldn't pause")
            }
        }
    }

    private var toastTask: Task<Void, Never>?
    private func toastClear() {
        toastTask?.cancel()
        let seconds: Double = toast?.kind == .busy ? 40 : (toast?.kind == .done ? 2.5 : 6)      // (a busy one is replaced by its result)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}
