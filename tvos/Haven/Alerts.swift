import SwiftUI
import UIKit

/// iPhone notifications + calls on the TV - the same stream the tablet gets (the ANCS bridge), filtered in Home
/// Assistant by the Apple TV's own toggles (Alerts / Message Previews).
///
/// Haven's look, not the tablet's: notes are lit glass cards that drift in at the top-right with a light spine in the
/// app's color; a call is a small glass capsule at the top (a pulsing dot
/// while it rings); answered, it runs a timer. Nothing takes focus - the remote keeps doing what it was doing.
@MainActor
final class Alerts: ObservableObject {
    struct Note: Identifiable, Equatable {
        let id: String
        let uid: String
        let appID: String
        let app: String
        let symbol: String
        let tint: Color
        let title: String
        let subtitle: String
        let message: String
        var received: Date
        var life: Double
    }
    struct Call: Equatable {
        enum Phase { case ringing, onCall }
        var uid: String
        var phase: Phase
        let caller: String
        let app: String
        var since: Date
    }

    @Published private(set) var notes: [Note] = []         // newest first
    /// a burst: what didn't fit (3 on screen) waits its turn, oldest first - nothing is pushed off unread
    @Published private(set) var waiting: [Note] = []
    @Published private(set) var call: Call?
    @Published private(set) var icons: [String: UIImage] = [:]

    /// 9 s each; 6 s while others are waiting, so a burst keeps moving
    static let noteSeconds = 9.0, busySeconds = 6.0, ringMax = 75.0, onCallMax = 4 * 3600.0, maxShown = 3

    /// uid + text of what was shown lately: an exact resend (ANCS, or the bridge's catch-up after a reconnect) is skipped
    private var lately: [String: Date] = [:]
    /// on a call when another one rang: it comes back if that one ends without being answered
    private var heldCall: Call?

    private let ha: HAConnection
    private let rest: HAREST
    private var timers: [String: Task<Void, Never>] = [:]
    private var callTimer: Task<Void, Never>?
    private var storeNames: [String: String] = [:]
    private var iconTried: Set<String> = []

    init(ha: HAConnection, rest: HAREST) {
        self.ha = ha; self.rest = rest
        ha.onConnected.append { [weak self] in self?.subscribe() }
        if ha.status == .connected { subscribe() }
    }

    private func subscribe() {
        if call != nil {
            Log.shared.add("call card removed after a reconnect (its end may have been missed meanwhile)")
            callTimer?.cancel()
            withAnimation(Haven.leave) { call = nil }
        }
        heldCall = nil
        ha.subscribe(["type": "haven/notifications"]) { [weak self] ev in self?.handle(ev) }
        Log.shared.add("listening for iPhone notifications")
        if storeNames.isEmpty { Task { await loadStoreNames() } }
    }

    // MARK: the stream (same rules as the tablet's banners)

    func handle(_ d: [String: Any]) {
        let s = { (k: String) in d[k] as? String ?? "" }
        let kind = s("kind"), uid = s("uid")
        switch kind {
        case "notification":
            let key = "n:\(uid)"
            // the very same notification again (same uid, same words): already shown - skip it
            let sig = [uid, s("title"), s("subtitle"), s("message")].joined(separator: "\u{1}")
            lately = lately.filter { Date().timeIntervalSince($0.value) < 600 }
            if !uid.isEmpty, lately[sig] != nil { Log.shared.add("alert: uid \(uid) again, unchanged - skipped"); return }
            lately[sig] = Date()
            let info = AppInfo.of(s("app_id"), category: s("category"), storeNames: storeNames)
            let n = Note(id: uid.isEmpty ? UUID().uuidString : key, uid: uid, appID: s("app_id"), app: info.name, symbol: info.symbol, tint: info.tint,
                         title: s("title"), subtitle: s("subtitle"), message: s("message"), received: Date(), life: Self.noteSeconds)
            loadIcon(n.appID)
            // same uid, new words (a message edited, a count going up): the card it has is updated where it is
            if let i = notes.firstIndex(where: { $0.id == n.id }) {
                var u = n; u.life = notes[i].life
                withAnimation(Haven.arrive) { notes[i] = u }
                schedule(u.id, after: u.life)
                Log.shared.add("alert: \(info.name) (uid \(uid)) updated")
                return
            }
            if let i = waiting.firstIndex(where: { $0.id == n.id }) { waiting[i] = n; return }
            if notes.count < Self.maxShown && waiting.isEmpty {           // (nothing jumps the line)
                show(n)
            } else {
                withAnimation(Haven.arrive) { waiting.append(n) }
                Log.shared.add("alert: \(info.name) (uid \(uid)) waits its turn (\(waiting.count) waiting)")
            }
        case "call":
            if call?.uid == uid { return }
            if let c = call, c.phase == .onCall { heldCall = c }          // a second call while on one: keep the first
            let info = AppInfo.of(s("app_id"), category: "incoming_call", storeNames: storeNames)
            withAnimation(Haven.arrive) { call = Call(uid: uid, phase: .ringing, caller: s("title"), app: info.name, since: Date()) }
            callTimer?.cancel()
            callTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.ringMax))
                guard !Task.isCancelled, self?.call?.phase == .ringing else { return }
                Log.shared.add("call card: ringing for \(Int(Self.ringMax)) s with no end - removed")
                self?.afterCall()
            }
            Log.shared.add("call card: ringing (uid \(uid))")
        case "call_active":
            callTimer?.cancel()
            if heldCall?.uid == uid { heldCall = nil }                   // the held call is the one going on again
            if var c = call {
                if c.phase == .onCall && c.uid == uid { return }
                c.uid = uid
                if c.phase == .ringing { c.phase = .onCall; c.since = Date() }
                withAnimation(Haven.arrive) { call = c }
                capOnCall()
                Log.shared.add("call card: answered (uid \(uid)) - on-call timer")
            } else {
                let info = AppInfo.of(s("app_id"), category: "incoming_call", storeNames: storeNames)
                withAnimation(Haven.arrive) { call = Call(uid: uid, phase: .onCall, caller: s("title"), app: info.name, since: Date()) }
                capOnCall()
                Log.shared.add("call card: outgoing / connected (uid \(uid)) - on-call timer")
            }
        case "call_ended":
            if let h = heldCall, h.uid == uid { heldCall = nil; Log.shared.add("call card: the held call ended (uid \(uid))"); return }
            guard let c = call, c.uid == uid || uid.isEmpty else { return }
            // iOS can hand an answered call to a new notification a moment later (call_active): wait for that first
            callTimer?.cancel()
            callTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(c.phase == .ringing ? 2.5 : 0.4))
                guard !Task.isCancelled, let self, let now = self.call, now.uid == c.uid else { return }
                Log.shared.add("call card: \(now.phase == .ringing ? "missed or declined" : "call ended") (uid \(c.uid)) - removed")
                self.afterCall()
            }
        default:
            Log.shared.add("alert: unknown kind \(kind)", level: .warning)
        }
    }

    /// a call card goes: back to the call that was going on before it rang, if there is one
    private func afterCall() {
        if let h = heldCall {
            heldCall = nil
            Log.shared.add("call card: back to the call in progress (uid \(h.uid))")
            withAnimation(Haven.arrive) { call = h }
            capOnCall()
        } else {
            withAnimation(Haven.leave) { call = nil }
        }
    }

    /// a note goes on screen with its full time from now (shorter while others wait)
    private func show(_ note: Note) {
        var n = note
        n.received = Date()
        n.life = waiting.isEmpty ? Self.noteSeconds : Self.busySeconds
        withAnimation(Haven.arrive) { notes.insert(n, at: 0) }
        schedule(n.id, after: n.life)
        Log.shared.add("alert: \(n.app) (uid \(n.uid))\(n.message.isEmpty ? " title only" : "")\(waiting.isEmpty ? "" : " - \(waiting.count) waiting")")
    }

    /// if the iPhone's "call ended" is ever lost, the on-call capsule still goes away
    private func capOnCall() {
        callTimer?.cancel()
        callTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.onCallMax))
            guard !Task.isCancelled, self?.call?.phase == .onCall else { return }
            Log.shared.add("call card: on a call for 4 h with no end from the iPhone - removed", level: .warning)
            withAnimation(Haven.leave) { self?.call = nil }
        }
    }

    func dismiss(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        withAnimation(Haven.leave) { notes.removeAll { $0.id == id } }
        // the next one waiting takes the free place, a beat after this one has gone
        guard !waiting.isEmpty else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(260))
            guard let self, self.notes.count < Self.maxShown, !self.waiting.isEmpty else { return }
            var next: Note!
            withAnimation(Haven.arrive) { next = self.waiting.removeFirst() }
            self.show(next)
        }
    }

    private func schedule(_ id: String, after s: Double) {
        timers[id]?.cancel()
        timers[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(s))
            guard !Task.isCancelled else { return }
            self?.dismiss(id)
        }
    }

    // MARK: real app icons + names (the same files the tablet uses, served by Home Assistant)

    private func loadIcon(_ id: String) {
        guard !id.isEmpty, icons[id] == nil, !iconTried.contains(id),
              id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{2,150}$"#, options: .regularExpression) != nil else { return }
        iconTried.insert(id)
        Task {
            for attempt in 0..<2 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(2.5)) }       // a new app's icon arrives within seconds
                if let (d, code) = try? await rest.request("/local/app-icons/\(id).png", method: "GET", timeout: 8), code == 200,
                   let img = UIImage(data: d) {
                    withAnimation(Theme.soft) { icons[id] = img }
                    return
                }
            }
        }
    }

    private func loadStoreNames() async {
        guard let (d, code) = try? await rest.request("/local/app-icons/index.json", method: "GET", timeout: 10), code == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        for (id, v) in o {
            guard let n = (v as? [String: Any])?["name"] as? String else { continue }
            let short = n.components(separatedBy: CharacterSet(charactersIn: "-–—:|")).first?.trimmingCharacters(in: .whitespaces) ?? n
            if !short.isEmpty && short.count <= 24 { storeNames[id] = short }
        }
    }
}

/// Haven's motion: arrivals settle with a touch of give (they come from somewhere), departures are quick and clean.
enum Haven {
    static let arrive = Animation.spring(response: 0.38, dampingFraction: 0.9)
    static let leave = Animation.spring(response: 0.22, dampingFraction: 1.0)
    static let green = Color(red: 0.42, green: 0.90, blue: 0.62)
}

struct AppInfo {
    let name: String, symbol: String, tint: Color

    private static func hex(_ h: UInt32) -> Color {
        Color(red: Double(h >> 16 & 0xff) / 255, green: Double(h >> 8 & 0xff) / 255, blue: Double(h & 0xff) / 255)
    }
    private static let apps: [String: (String, String, UInt32)] = [
        "com.apple.MobileSMS": ("Messages", "message.fill", 0x34c759), "com.apple.mobilephone": ("Phone", "phone.fill", 0x34c759),
        "com.apple.facetime": ("FaceTime", "video.fill", 0x34c759), "com.apple.mobilemail": ("Mail", "envelope.fill", 0x0a84ff),
        "com.apple.mobilecal": ("Calendar", "calendar", 0xff453a), "com.apple.reminders": ("Reminders", "checklist", 0xff9f0a),
        "com.apple.Passbook": ("Wallet", "wallet.pass.fill", 0x8e8e93), "com.apple.Health": ("Health", "heart.fill", 0xff2d55),
        "net.whatsapp.WhatsApp": ("WhatsApp", "bubble.left.fill", 0x25d366), "ph.telegra.Telegraph": ("Telegram", "paperplane.fill", 0x2aabee),
        "com.facebook.Messenger": ("Messenger", "bubble.left.fill", 0x0a7cff), "com.burbn.instagram": ("Instagram", "camera.fill", 0xd62976),
        "com.toyopagroup.picaboo": ("Snapchat", "bubble.left.fill", 0xe6c800), "com.atebits.Tweetie2": ("X", "text.bubble.fill", 0x9a9aa0),
        "com.hammerandchisel.discord": ("Discord", "gamecontroller.fill", 0x5865f2), "com.tinyspeck.chatlyio": ("Slack", "number", 0xb07cc6),
        "com.google.Gmail": ("Gmail", "envelope.fill", 0xea4335), "com.microsoft.Office.Outlook": ("Outlook", "envelope.fill", 0x0078d4),
        "com.microsoft.skype.teams": ("Teams", "person.2.fill", 0x7b7fe0), "com.google.ios.youtube": ("YouTube", "play.rectangle.fill", 0xff3030),
        "com.spotify.client": ("Spotify", "music.note", 0x1db954), "io.robbie.HomeAssistant": ("Home Assistant", "house.fill", 0x18bcf2),
        "com.amazon.Amazon": ("Amazon", "shippingbox.fill", 0xff9900), "com.plexapp.plex": ("Plex", "play.circle.fill", 0xe5a00d),
    ]
    private static let categories: [String: (String, UInt32)] = [
        "incoming_call": ("phone.arrow.down.left.fill", 0x34c759), "missed_call": ("phone.down.fill", 0xff453a),
        "voicemail": ("recordingtape", 0xff453a), "social": ("person.2.fill", 0x8f7cff), "schedule": ("calendar", 0xff453a),
        "email": ("envelope.fill", 0x0a84ff), "news": ("newspaper.fill", 0xff9f0a), "health_fitness": ("heart.fill", 0xff2d55),
        "business_finance": ("dollarsign.circle.fill", 0x30d158), "location": ("location.fill", 0x0a84ff),
        "entertainment": ("play.circle.fill", 0xbf5af2),
    ]

    static func of(_ id: String, category: String, storeNames: [String: String]) -> AppInfo {
        let cat = categories[category]
        if let a = apps[id] {
            // a missed call / voicemail keeps its own red symbol even from Phone
            if category == "missed_call" || category == "voicemail", let c = cat { return AppInfo(name: a.0, symbol: c.0, tint: hex(c.1)) }
            return AppInfo(name: a.0, symbol: a.1, tint: hex(a.2))
        }
        let tail = id.split(separator: ".").last.map(String.init) ?? ""
        let name = storeNames[id] ?? (tail.isEmpty ? "Notification" : tail.prefix(1).uppercased() + tail.dropFirst())
        return AppInfo(name: name, symbol: cat?.0 ?? "bell.fill", tint: cat.map { hex($0.1) } ?? Theme.accent)
    }
}

// MARK: - the overlay (above every screen, never focusable)

struct AlertsOverlay: View {
    @ObservedObject var alerts: Alerts
    var toast: Toast?
    /// how wide the call / message in the middle is: with notes on the right it moves over, so they never touch
    @State private var middle: CGFloat = 0
    @State private var full: CGFloat = 1760             // this layer's own width: the screen without its safe area
    /// (the notes: 640 wide, 80 from the right; 28 between them)
    private var aside: CGFloat { alerts.notes.isEmpty ? 0 : min(0, full - 80 - 640 - 28 - (full + middle) / 2) }

    var body: some View {
        ZStack {
            // notes: a top-right column of glass cards (newest on top)
            VStack(alignment: .trailing, spacing: 18) {
                ForEach(Array(alerts.notes.enumerated()), id: \.element.id) { i, n in
                    NoteCard(note: n, icon: alerts.icons[n.appID], depth: i)
                        .transition(.asymmetric(insertion: .modifier(active: Drift(x: 60, blur: 10, scale: 0.97, opacity: 0), identity: Drift.rest),
                                                removal: .modifier(active: Drift(x: 30, blur: 10, scale: 0.97, opacity: 0), identity: Drift.rest)))
                }
                if !alerts.waiting.isEmpty {
                    MorePill(count: alerts.waiting.count)
                        .transition(.modifier(active: Drift(y: -8, blur: 6, scale: 0.97, opacity: 0), identity: Drift.rest))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(.top, 60).padding(.trailing, 80)

            // top center, clear of the headline (top-left) and the notes (top-right): a call, a message under it.
            // One capsule for the whole call: answered, "Incoming call" becomes the timer in the same capsule
            VStack(spacing: 16) {
                if let c = alerts.call {
                    CallCapsule(call: c)
                        .transition(.modifier(active: Drift(y: -40, blur: 12, scale: 0.97, opacity: 0), identity: Drift.rest))
                }
                if let toast {
                    ToastView(toast: toast)
                        .transition(.asymmetric(insertion: .modifier(active: Drift(y: -30, blur: 10, scale: 0.97, opacity: 0), identity: Drift.rest),
                                                removal: .modifier(active: Drift(y: -14, blur: 8, scale: 0.98, opacity: 0), identity: Drift.rest)
                                                    .animation(.easeOut(duration: 0.18))))
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { middle = $0 }
            .offset(x: aside)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, 54)
            .animation(Theme.spring, value: toast)
            .animation(Theme.spring, value: aside)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { full = $0 }
        // (never .focusable(false) here: a full-screen layer with it kept the remote from moving on the AC and player pages)
        .allowsHitTesting(false)
    }
}

/// "+3 more": how many notifications are waiting for a place (the count rolls as they come and go)
struct MorePill: View {
    let count: Int
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.stack.fill").font(.system(size: 17, weight: .semibold))
            Text("+\(count) more").font(.system(size: 20, weight: .semibold)).monospacedDigit()
                .contentTransition(.numericText(value: Double(count)))
        }
        .foregroundStyle(Theme.text.opacity(0.85))
        .padding(.horizontal, 20).padding(.vertical, 11)
        .havenGlass(24)
        .animation(.smooth(duration: 0.3), value: count)
    }
}

/// The full-screen views (the AC, the player, the weather) cover the app's own overlay: they carry one of their own, so
/// notifications, calls and messages show there too.
struct WithAlerts: ViewModifier {
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content.overlay { AlertsOverlay(alerts: model.alerts, toast: model.toast) }
    }
}
extension View { func withAlerts() -> some View { modifier(WithAlerts()) } }

/// offset + blur + scale + opacity in one: Haven's enter/leave (things come into focus, like the camera finding them)
struct Drift: ViewModifier {
    var x: CGFloat, y: CGFloat, blur: CGFloat, scale: CGFloat, opacity: Double
    init(x: CGFloat = 0, y: CGFloat = 0, blur: CGFloat, scale: CGFloat, opacity: Double) {
        self.x = x; self.y = y; self.blur = blur; self.scale = scale; self.opacity = opacity
    }
    static let rest = Drift(blur: 0, scale: 1, opacity: 1)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion         // on: just the fade
    func body(content: Content) -> some View {
        content.offset(x: reduceMotion ? 0 : x, y: reduceMotion ? 0 : y).blur(radius: blur)
            .scaleEffect(reduceMotion ? 1 : scale).opacity(opacity)
    }
}

/// Haven's glass: a dark frosted material, a faint inner rim lit from the top-left, a soft ink shadow
struct Glass: ViewModifier {
    var radius: CGFloat
    var tint: Color = .clear
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Color(red: 0.05, green: 0.05, blue: 0.08).opacity(0.42))
                    shape.fill(RadialGradient(colors: [tint.opacity(0.22), .clear], center: .leading, startRadius: 0, endRadius: 420))
                }
            }
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.04), .white.opacity(0.08)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.2))
            .clipShape(shape)
            .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
    }
}

extension View { func havenGlass(_ r: CGFloat, tint: Color = .clear) -> some View { modifier(Glass(radius: r, tint: tint)) } }

struct AppMark: View {
    let symbol: String, tint: Color, icon: UIImage?, size: CGFloat
    var body: some View {
        ZStack {
            if let icon {
                Image(uiImage: icon).resizable().interpolation(.high).scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(LinearGradient(colors: [tint.opacity(0.95), tint.opacity(0.62)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: symbol).font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }
}

extension String {
    /// Arabic (or Hebrew) text, or a sentence that starts in it with a few English words inside. A name with one such letter in
    /// an English line stays left to right. (The tablet's banners follow the same rule: bodyDir in tablet-notify.)
    var readsRightToLeft: Bool {
        var rtl = 0, latin = 0, letters = 0, first: Bool?, last: Bool?
        for u in unicodeScalars {
            let r: Bool? = switch u.value {
            case 0x590...0x8FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: true
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x370...0x4FF: false
            default: nil
            }
            if let r {
                if r { letters += 1 }
                if first == nil { first = r }
                if last != r { if r { rtl += 1 } else { latin += 1 } }         // a new word
            }
            last = r
        }
        return letters >= 2 && first == true && (latin == 0 || rtl > latin)
    }
}

/// a compact note: top-right, glass, with a light spine in the app's color and a hairline that drains over its life
struct NoteCard: View {
    let note: Alerts.Note
    let icon: UIImage?
    let depth: Int

    var body: some View {
        HStack(alignment: .top, spacing: 22) {
            AppMark(symbol: note.symbol, tint: note.tint, icon: icon, size: 66)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(note.app.uppercased()).font(.system(size: 19, weight: .semibold)).tracking(1.4).foregroundStyle(note.tint.opacity(0.95))
                    Spacer(minLength: 12)
                    Text("now").font(.system(size: 19, weight: .medium)).foregroundStyle(Theme.faint)
                }
                let line = [note.subtitle, note.message].filter { !$0.isEmpty }.joined(separator: " · ")
                // the card itself never mirrors; Arabic text is a block under the name, and an Arabic title starts at its right edge too
                VStack(alignment: note.title.readsRightToLeft && line.readsRightToLeft ? .trailing : .leading, spacing: 6) {
                    if !note.title.isEmpty {
                        Text(note.title).font(.system(size: 29, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                            .environment(\.layoutDirection, note.title.readsRightToLeft ? .rightToLeft : .leftToRight)
                    }
                    if !line.isEmpty {
                        Text(line).font(.system(size: 25)).foregroundStyle(Theme.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            .environment(\.layoutDirection, line.readsRightToLeft ? .rightToLeft : .leftToRight)
                    }
                }
            }
        }
        .padding(.leading, 34).padding(.trailing, 30).padding(.vertical, 24)
        .frame(width: 640, alignment: .leading)
        .overlay(alignment: .leading) {
            Capsule().fill(note.tint).frame(width: 5).padding(.vertical, 22).padding(.leading, 12)
                .shadow(color: note.tint.opacity(0.9), radius: 10)
        }
        .overlay(alignment: .bottom) {
            DrainLine(life: note.life, tint: note.tint).id(note.received)          // updated: its time starts again, and the line too
                .padding(.horizontal, 30).padding(.bottom, 9)
        }
        .opacity(1 - Double(depth) * 0.16)              // the words, not the glass: a see-through card showed the page's text through it
        .havenGlass(32, tint: note.tint)
        .scaleEffect(1 - CGFloat(depth) * 0.035, anchor: .topTrailing)
    }
}

/// how long a note still has, as a hairline that empties
struct DrainLine: View {
    let life: Double, tint: Color
    @State private var empty = false
    var body: some View {
        Capsule().fill(tint.opacity(0.55)).frame(height: 2)
            .scaleEffect(x: empty ? 0 : 1, anchor: .leading)
            .onAppear { withAnimation(.linear(duration: life)) { empty = true } }
    }
}

/// a ringing call's dot: rings leave it and fade
struct RingPulse: View {
    @State private var out = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Circle().stroke(Haven.green, lineWidth: 2).frame(width: 40, height: 40)
            .scaleEffect(out ? 1 : 0.35).opacity(out || reduceMotion ? 0 : 0.8)
            .onAppear { withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { out = true } }
    }
}

/// a ringing call, or any call in progress: a small capsule; on a call it runs a timer
struct CallCapsule: View {
    let call: Alerts.Call

    var body: some View {
        HStack(spacing: 18) {
            ZStack {
                Circle().fill(Haven.green).frame(width: 14, height: 14)
                if call.phase == .ringing { RingPulse().transition(.opacity) }
            }
            .frame(width: 30, height: 30)
            Group {
                if call.phase == .onCall {
                    TimelineView(.periodic(from: call.since, by: 1)) { ctx in
                        let t = Self.clock(ctx.date.timeIntervalSince(call.since))
                        Text("On call · \(t)").contentTransition(.numericText()).animation(.smooth(duration: 0.3), value: t)
                    }
                    .transition(.modifier(active: Drift(blur: 6, scale: 0.97, opacity: 0), identity: Drift.rest))
                } else {
                    Text("Incoming call").transition(.modifier(active: Drift(blur: 6, scale: 0.97, opacity: 0), identity: Drift.rest))
                }
            }
            .font(.system(size: 26, weight: .semibold).monospacedDigit()).foregroundStyle(Haven.green)
            if !call.caller.isEmpty {
                Text(call.caller).font(.system(size: 26, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1)
            }
        }
        .padding(.horizontal, 30).padding(.vertical, 18)
        .havenGlass(36, tint: Haven.green)
    }

    static func clock(_ s: TimeInterval) -> String {
        let t = max(0, Int(s))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}
