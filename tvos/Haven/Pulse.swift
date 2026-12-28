import os
import SwiftUI
import UIKit

/// Is SwiftUI still drawing? On 2026-12-28 Haven came back after a day and a half in the background with everything it
/// draws standing still - the clock on the minute it had left, the last song, the last headline - while the aerial (Core
/// Animation, not SwiftUI) played on and Home Assistant was connected. SwiftUI draws on a display link of its own; the one
/// from before the long sleep never fired again, and nothing in the app could tell. Leaving Haven and opening it again
/// brought it back. So: ask SwiftUI for a tiny animation now and then and see whether it really runs.
@MainActor final class Pulse: ObservableObject {
    static let shared = Pulse()
    @Published private(set) var flip = false
    func ask(_ seconds: Double = 0.3) { withAnimation(.linear(duration: seconds)) { flip.toggle() } }

    /// how many frames of it were really drawn: every one has a value of its own, in between the two ends (any thread:
    /// SwiftUI may work it out off the main one)
    nonisolated private static let drawn = OSAllocatedUnfairLock(initialState: (count: 0, last: -1.0))
    nonisolated static func beat(_ v: Double) {
        if v > 0.001 && v < 0.999 { drawn.withLock { if $0.last != v { $0 = ($0.count + 1, v) } } }
    }
    nonisolated static var beats: Int { drawn.withLock { $0.count } }
}

/// the screen's frames, counted by a display link of our own: what SwiftUI's should keep up with
@MainActor private final class Frames: NSObject {
    private(set) var count = 0
    private var link: CADisplayLink?
    override init() {
        super.init()
        link = CADisplayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }
    @objc private func tick() { count += 1 }
    func stop() -> Int { link?.invalidate(); link = nil; return count }
}

/// SwiftUI's own display link, as far as it can be seen from outside (only to write down what's wrong with it)
@MainActor enum FrameClock {
    static func link() -> (link: CADisplayLink?, about: String) {
        guard let v = Screen.window?.rootViewController?.view else { return (nil, "no view") }
        var m: Mirror? = Mirror(reflecting: v), clock: Any?
        while let x = m, clock == nil { clock = x.descendant("_base", "viewGraph", "displayLink", "some"); m = x.superclassMirror }
        guard let clock else { return (nil, "none") }
        let c = Mirror(reflecting: clock), l = c.descendant("link", "some") as? CADisplayLink
        let say = { (k: String) in "\(k) \(c.descendant(k).map { String(describing: $0) } ?? "?")" }
        let last = l.map { $0.timestamp > 0 ? String(format: "%.1f s ago", CACurrentMediaTime() - $0.timestamp) : "never" } ?? "no link"
        return (l, "last frame \(last), paused \(l?.isPaused == true), \(say("nextUpdate")), \(say("interval")), \(say("currentThread")), \(say("nextThread"))")
    }
}

/// the app's window
@MainActor enum Screen {
    static var window: UIWindow? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first }
}

/// nothing to see: one clear point that the pulse runs through
struct PulseView: View {
    @ObservedObject private var pulse = Pulse.shared
    private struct Beat: ViewModifier, Animatable {
        var v: Double
        nonisolated var animatableData: Double { get { v } set { v = newValue; Pulse.beat(newValue) } }
        func body(content: Content) -> some View { content.opacity(0.01 + 0.01 * v) }
    }
    var body: some View {
        Color.white.opacity(0.01).frame(width: 1, height: 1).modifier(Beat(v: pulse.flip ? 1 : 0))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Every second, on the second - and not at all while Haven is in the background
struct EverySecond: TimelineSchedule {
    var from = Date(timeIntervalSinceReferenceDate: 0)
    var paused = false
    var nudge = 0                         // a new value makes the timeline look at the clock again (AppModel.still)
    func entries(from start: Date, mode: Mode) -> AnyIterator<Date> {
        if paused {
            var one: Date? = start
            return AnyIterator { defer { one = nil }; return one }
        }
        var i = PeriodicTimelineSchedule(from: from, by: 1).entries(from: start, mode: mode).makeIterator()
        return AnyIterator { i.next() }
    }
}

/// While Haven is in front: checks the pulse, and when the screen stands still gets it going again - first by taking the
/// view off the window and putting it back (SwiftUI then makes a new display link), then with a new view altogether.
@MainActor final class ScreenKeeper {
    private unowned let app: AppModel
    private var task: Task<Void, Never>?
    /// the whole view was replaced: links from the Top Shelf no longer reach it, so Haven starts anew once it's out of sight
    private(set) var rebuilt = false
    var firstStep = 1                     // (the simulated test starts at 2 to try that one too)

    init(app: AppModel) { self.app = app }

    /// `back`: just opened again after being in the background - that's when it happened: one missed pulse is enough
    func start(back: Bool) {
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(back ? 0.6 : 5))
            var missed = 0, tries = 0, hurry = back
            while !Task.isCancelled {
                guard let self else { return }
                let state = await self.look()
                if state == .unknown { try? await Task.sleep(for: .seconds(1)); continue }
                if state == .moving {
                    if tries > 0 { Log.shared.add("the screen moves again") }
                    self.app.standStill(false)
                    missed = 0; tries = 0; hurry = false
                    try? await Task.sleep(for: .seconds(5))
                    continue
                }
                if Task.isCancelled { return }
                missed += 1
                if missed < 2 && !hurry { continue }
                missed = 0
                // two repairs didn't help: without animations everything still shows what's true, just without moving
                if tries == 2 { self.app.standStill(true) }
                if tries < 2 || tries % 10 == 0 { self.repair(step: self.firstStep + tries) }
                tries += 1
                try? await Task.sleep(for: .seconds(tries < 4 ? 0.5 : 30))
            }
        }
    }
    func stop() { task?.cancel(); task = nil }

    enum Look { case moving, stuck, unknown }

    /// Half a second of the pulse against half a second of the screen's own frames. A frame or two of an animation also
    /// shows up when something else on the screen changes, stuck or not: it has to keep up. And while the screen has no
    /// frames of its own (a busy moment, the TV asleep) nothing can be said.
    func look() async -> Look {
        let frames = Frames(), before = Pulse.beats
        Pulse.shared.ask(0.5)
        try? await Task.sleep(for: .milliseconds(650))
        let n = frames.stop(), b = Pulse.beats - before
        if Task.isCancelled { return .unknown }
        lastLook = "\(b) of \(n) frames"
        return Self.verdict(beats: b, frames: n)
    }
    private(set) var lastLook = ""
    nonisolated static func verdict(beats: Int, frames: Int) -> Look { frames < 6 ? .unknown : beats * 8 >= frames ? .moving : .stuck }

    private func repair(step: Int) {
        guard let w = Screen.window, let vc = w.rootViewController else { Log.shared.add("the screen stands still, and there's no window to repair", level: .warning); return }
        Log.shared.add("the screen stands still (\(lastLook)) - SwiftUI's clock: \(FrameClock.link().about)", level: .warning)
        if step == 1 {
            Log.shared.add("putting the view back in its window")
            w.rootViewController = nil
            w.rootViewController = vc
        } else {
            Log.shared.add("a new view (try \(step))")
            rebuilt = true
            w.rootViewController = UIHostingController(rootView: RootView().environmentObject(app).environmentObject(app.ha))
        }
        w.layoutIfNeeded()
        app.focusReset += 1                 // the aerials' button takes the remote again
    }
}
