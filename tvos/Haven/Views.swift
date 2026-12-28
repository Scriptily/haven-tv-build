import SwiftUI
import UIKit

/// The look: near-black with a faint warm-violet depth (made for a 4K OLED - true blacks, nothing harsh), large
/// tracking-tightened type, frosted materials for anything that floats.
enum Theme {
    static let ink = Color(red: 0.04, green: 0.04, blue: 0.055)
    static let text = Color.white.opacity(0.92)
    static let muted = Color.white.opacity(0.55)
    static let faint = Color.white.opacity(0.28)
    static let accent = Color(red: 0.62, green: 0.56, blue: 1.0)
    static let good = Color(red: 0.45, green: 0.86, blue: 0.62)
    static let warn = Color(red: 1.0, green: 0.72, blue: 0.36)
    /// critically damped by default (response 0.35): nothing bounces unless it was flung
    static let spring = Animation.spring(response: 0.35, dampingFraction: 1.0)
    static let soft = Animation.spring(response: 0.4, dampingFraction: 1.0)
    /// Haven's motion, in one place. Something comes: `enter`; something goes, always quicker: `leave`; one text or value
    /// takes another's place: `swap`. Anything that moves with the focus is quicker still (GlassButton).
    static let enter = Animation.spring(response: 0.3, dampingFraction: 1.0)
    static let leave = Animation.easeOut(duration: 0.16)
    static let swap = Animation.easeInOut(duration: 0.25)

    static var backdrop: some View {
        ZStack {
            ink
            RadialGradient(colors: [Color(red: 0.17, green: 0.12, blue: 0.26).opacity(0.9), .clear], center: UnitPoint(x: 0.12, y: -0.05),
                           startRadius: 0, endRadius: 1300)
            RadialGradient(colors: [Color(red: 0.23, green: 0.12, blue: 0.19).opacity(0.7), .clear], center: UnitPoint(x: 1.0, y: 0.0),
                           startRadius: 0, endRadius: 1200)
        }
        .ignoresSafeArea()
    }
}

/// A long-press menu left open: tvOS keeps it up over whatever comes, so it stayed over the aerials (2026-12-23)
@MainActor enum OpenMenus {
    static func close() {
        for s in UIApplication.shared.connectedScenes { for w in (s as? UIWindowScene)?.windows ?? [] { close(in: w) } }
    }
    private static func close(in v: UIView) {
        for i in v.interactions { (i as? UIContextMenuInteraction)?.dismissMenu() }
        for s in v.subviews { close(in: s) }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    /// the dashboard is in (it fades over the aerials)
    @State private var dashUp = false
    /// ... and all the way in: nothing of the aerials can be seen, so they stop drawing and playing
    @State private var covered = false

    /// One thing moves: the dashboard, over aerials that keep playing. (Both used to fade against each other for half a
    /// second, the video frozen from the first frame, with a dark dip in the middle.)
    private func go(_ s: AppModel.Screen) {
        if s == .dashboard {
            withAnimation(Theme.enter, completionCriteria: .removed) { dashUp = true } completion: { if model.screen == .dashboard { covered = true } }
        } else {
            OpenMenus.close()
            covered = false
            withAnimation(.easeInOut(duration: 0.35)) { dashUp = false }
        }
    }

    var body: some View {
        ZStack {
            Theme.backdrop
            if model.screen == .pairing {
                PairingView(pairing: model.pairing).transition(.opacity)
            } else {
                // both stay loaded: the aerial is always there under the dashboard, which fades over it
                AmbientHost(library: model.aerials, showing: model.screen == .ambient, playing: !covered)
                    .opacity(covered ? 0 : 1)
                    .disabled(model.screen != .ambient)
                DashboardScreen(dash: model.dashboard, shown: dashUp)
                    .opacity(dashUp ? 1 : 0)
                    .disabled(model.screen != .dashboard)
                if model.screen == .home {
                    HomeStatusView().focusable().onExitCommand { model.screen = .dashboard }.transition(.opacity)
                }
            }
            if model.screen != .pairing { AlertsOverlay(alerts: model.alerts, toast: model.toast) }
        }
        .animation(Theme.enter, value: model.screen)
        .onChange(of: model.screen, initial: true) { _, s in go(s) }
        .transaction { if model.resting || model.settling || model.still { $0.animation = nil; $0.disablesAnimations = true } }
        .overlay(alignment: .topLeading) { PulseView() }
        .background(RemoteWatcher(model: model))
        .onMoveCommand { _ in model.wake() }                                  // anywhere: arrows wake the aerials
        .onPlayPauseCommand { model.touch(); model.playPause() }              // anywhere: play / pause what's playing
        .onOpenURL { model.open($0) }
        .preferredColorScheme(.dark)
    }
}

// MARK: pairing

struct PairingView: View {
    @ObservedObject var pairing: Pairing
    var body: some View {
        VStack(spacing: 48) {
            Text("Haven").font(.system(size: 76, weight: .semibold, design: .rounded)).tracking(-1.5).foregroundStyle(Theme.text)
            switch pairing.phase {
            case .searching:
                VStack(spacing: 20) {
                    ProgressView().scaleEffect(1.4)
                    Text("Looking for Home Assistant on your network…").font(.title3).foregroundStyle(Theme.muted)
                }
            case .waiting(let code, let ha):
                VStack(spacing: 28) {
                    Text("Pairing with \(ha)").font(.title3).foregroundStyle(Theme.muted)
                    HStack(spacing: 18) {
                        ForEach(Array(code.enumerated()), id: \.offset) { _, ch in
                            Text(String(ch))
                                .font(.system(size: 96, weight: .medium, design: .rounded).monospacedDigit())
                                .foregroundStyle(Theme.text)
                                .frame(width: 110, height: 150)
                                .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.ultraThinMaterial))
                        }
                    }
                    Text("Approve this code in Home Assistant").font(.headline).foregroundStyle(Theme.faint)
                }
            case .failed(let why):
                Text(why).font(.title3).foregroundStyle(Theme.warn).multilineTextAlignment(.center)
            case .done:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 90)).foregroundStyle(Theme.good)
            }
        }
        .animation(Theme.soft, value: pairing.phase)
    }
}

// MARK: connected (phase 1: proves the link; the ambient screen replaces it)

struct HomeStatusView: View {
    @EnvironmentObject var ha: HAConnection
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            VStack(alignment: .leading, spacing: 0) {
                Text(ctx.date, format: .dateTime.hour().minute())
                    .font(.system(size: 64, weight: .light, design: .rounded)).tracking(-1).foregroundStyle(Theme.text)
                Text(ctx.date, format: .dateTime.weekday(.wide).month(.wide).day())
                    .font(.title3).foregroundStyle(Theme.muted)
                Spacer()
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 14) {
                        Circle().fill(dot).frame(width: 14, height: 14)
                        Text(statusText).font(.title2.weight(.medium)).foregroundStyle(Theme.text)
                    }
                    Text("\(ha.states.count) entities\(ha.latency.map { " · \($0) ms" } ?? "") · Haven \(Remote.version)")
                        .font(.headline).foregroundStyle(Theme.muted)
                    if let np = nowPlaying {
                        Label(np, systemImage: "music.note").font(.title3).foregroundStyle(Theme.text).lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 90).padding(.vertical, 70)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var dot: Color {
        switch ha.status { case .connected: return Theme.good; case .connecting: return Theme.accent; default: return Theme.warn }
    }
    private var statusText: String {
        switch ha.status {
        case .connected: return "Connected to Home Assistant \(ha.haVersion)"
        case .connecting: return "Connecting…"
        case .authFailed: return "Home Assistant refused the key - pair again"
        case .offline(let why): return "Reconnecting (\(why))"
        case .idle: return "Not connected"
        }
    }
    private var nowPlaying: String? {
        guard let e = ha.states.values.first(where: { $0.state == "playing" && $0.attributes["media_title"] != nil }) else { return nil }
        let t: String = e.attr("media_title") ?? ""
        let a: String = e.attr("media_artist") ?? ""
        return a.isEmpty ? t : "\(t) — \(a)"
    }
}

/// The aerials with the remote's way back: a full-screen button nothing can be seen of. It takes the focus whenever the
/// aerials show, so Select, Menu and swipes reach it (RemoteWatcher catches the same at the window level, as a second net).
struct AmbientHost: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var library: AerialLibrary
    /// it's the current screen (it has the remote)
    let showing: Bool
    /// some of it can be seen (still under the dashboard as that fades in): the video runs
    let playing: Bool
    @FocusState private var focused: Bool

    /// The focus is what makes the remote reach the aerials. Only once the button is enabled again (it's disabled while
    /// the dashboard shows - focus set in the same instant was ignored), and again if it didn't take.
    private func grab() {
        for t in [0.05, 0.3, 0.8, 1.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { if model.screen == .ambient && !focused { focused = true; model.refocus() } }
        }
    }

    var body: some View {
        Button { model.wake() } label: { AmbientView(library: library, showing: playing) }
            .buttonStyle(Bare())                    // invisible (.plain drew it as an inset card with the dashboard's edges around)
            .focused($focused)
            .onPlayPauseCommand { model.touch(); model.playPause() }
            .onMoveCommand { _ in model.wake() }
            .onExitCommand { model.wake() }
            .onChange(of: showing) { _, s in
                focused = false
                if s { grab() }
            }
            .onChange(of: model.focusReset) { _, _ in if showing { grab() } }         // Haven is back in front
            .onChange(of: focused) { _, f in Log.shared.add("aerials button focused: \(f)") }
            .onAppear { if showing { grab() } }
    }
}

/// Keeps the idle timer honest without touching the remote's input: it only listens for the focus moving (any arrow or
/// swipe on the dashboard moves it; a press is recorded by the control itself; the aerials wake through their own
/// button and commands). Until 1.1 (27) this was a tap + pan recognizer on the whole window - it claimed every arrow and
/// Select press (delaysTouchesEnded left on) and the dashboard got none of them (2026-11-07: Right / Down on the real TV
/// moved nothing).
struct RemoteWatcher: UIViewRepresentable {
    let model: AppModel
    func makeUIView(context: Context) -> WatcherView { WatcherView(model: model) }
    func updateUIView(_ v: WatcherView, context: Context) {}

    final class WatcherView: UIView {
        private let model: AppModel
        private var token: NSObjectProtocol?
        private var lastLog = Date.distantPast
        init(model: AppModel) {
            self.model = model
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            token = NotificationCenter.default.addObserver(forName: UIFocusSystem.didUpdateNotification, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.model.touch()
                    self.model.focusMoved()
                    if Date().timeIntervalSince(self.lastLog) > 1 {
                        self.lastLog = Date()
                        let to = (n.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext)?.nextFocusedItem
                        var where_ = ""
                        if let v = to as? UIView, let w = v.window {      // where on screen (the "Home" anchor is 60x50 at the top left)
                            let f = v.convert(v.bounds, to: w)
                            where_ = " \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))"
                        }
                        Log.shared.add("focus: \(to.map { String(describing: type(of: $0)) } ?? "nothing")\(where_)")
                    }
                }
            }
        }
        required init?(coder: NSCoder) { fatalError() }
        deinit { if let token { NotificationCenter.default.removeObserver(token) } }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            MainActor.assumeIsolated {
                model.refocusHook = { [weak self] in
                    guard let w = self?.window, let vc = w.rootViewController else { Log.shared.add("refocus: no window"); return }
                    let before = FocusProbe.describe(w)
                    vc.setNeedsFocusUpdate()
                    vc.updateFocusIfNeeded()
                    Log.shared.add("refocus: \(before) -> \(FocusProbe.describe(w)) | key window \(w.isKeyWindow)")
                }
                model.whereHook = { [weak self] in
                    guard let w = self?.window else { return "no window" }
                    return FocusProbe.describe(w) + " | key window \(w.isKeyWindow)"
                }
            }
        }
    }
}

/// what has the focus, in words (diagnosis)
@MainActor enum FocusProbe {
    static func describe(_ w: UIWindow) -> String {
        guard let sys = w.windowScene?.focusSystem ?? UIFocusSystem.focusSystem(for: w) else { return "no focus system" }
        guard let item = sys.focusedItem else { return "nothing" }
        var s = String(describing: type(of: item))
        if let v = item as? UIView { s += " \(Int(v.frame.minX)),\(Int(v.frame.minY)) \(Int(v.frame.width))x\(Int(v.frame.height))" }
        return s
    }
}

/// a button that looks like nothing - no focus lift, no highlight (the ambient screen)
struct Bare: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// a message at the top: a spinner while it's being done, then a check (or what went wrong, with a shake) in its place
struct ToastView: View {
    let toast: Toast
    var body: some View {
        HStack(spacing: 16) {
            if toast.kind != .info {
                ZStack {
                    switch toast.kind {
                    case .busy: ProgressView().scaleEffect(0.7).transition(.focus)
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good).transition(.focus)
                    case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warn).transition(.focus)
                    case .info: EmptyView()
                    }
                }
                .font(.system(size: 30, weight: .medium))
                .frame(width: 38, height: 38)
            }
            Text(toast.text).font(.system(size: 28, weight: .medium)).foregroundStyle(Theme.text).lineLimit(2)
                .contentTransition(.opacity)
        }
        .padding(.leading, toast.kind == .info ? 34 : 26).padding(.trailing, 34).padding(.vertical, 18)
        .havenGlass(38)
        .shake(on: toast.kind == .failed)
    }
}

extension AnyTransition {
    /// one icon taking another's place: the old one blurs out as the new one comes into focus
    static var focus: AnyTransition {
        .modifier(active: Drift(blur: 6, scale: 0.8, opacity: 0), identity: Drift.rest)
    }
}

/// no: a quick sideways shake that dies out
struct Shake: ViewModifier {
    let on: Bool
    @State private var count = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: CGFloat(0), trigger: count) { v, x in v.offset(x: x) } keyframes: { _ in
                KeyframeTrack {
                    CubicKeyframe(-10, duration: 0.06)
                    CubicKeyframe(10, duration: 0.07)
                    CubicKeyframe(-6, duration: 0.07)
                    CubicKeyframe(6, duration: 0.06)
                    CubicKeyframe(-3, duration: 0.05)
                    CubicKeyframe(0, duration: 0.05)
                }
            }
            .onAppear { if on && !reduceMotion { count += 1 } }
            .onChange(of: on) { _, now in if now && !reduceMotion { count += 1 } }
    }
}
extension View { func shake(on: Bool) -> some View { modifier(Shake(on: on)) } }

/// words for something being worked on: a soft, wide highlight passes over them
struct Shimmer: ViewModifier {
    let active: Bool
    @State private var across = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.overlay {
            if active && !reduceMotion {
                GeometryReader { g in
                    LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white.opacity(0.35), location: 0.3),
                                           .init(color: .white.opacity(0.6), location: 0.5), .init(color: .white.opacity(0.35), location: 0.7),
                                           .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
                        .frame(width: max(160, g.size.width * 0.7))
                        .offset(x: across ? g.size.width * 1.1 : -max(160, g.size.width * 0.7))
                }
                .mask(content)
                .onAppear {
                    across = false
                    withAnimation(.easeInOut(duration: 2.2).delay(0.4).repeatForever(autoreverses: false)) { across = true }
                }
                .transition(.opacity)
            }
        }
    }
}
extension View { func shimmer(_ active: Bool) -> some View { modifier(Shimmer(active: active)) } }
