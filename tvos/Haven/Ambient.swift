import AVFoundation
import CoreImage
import SwiftUI
import UIKit

// MARK: - the videos

/// The ambient screen's videos: the NAS folder HomeAssistant\AppleTV (Apple's aerials + your own), listed and served by
/// Home Assistant. Each is downloaded once into the Apple TV's own storage and played from there - full 4K HDR, never
/// streamed, so the network can't make it stutter. As many as fit are kept (`AerialPlan`); once full, one is swapped for
/// a new one every couple of hours. A video removed from the NAS is removed here too. The list is checked again every 10
/// minutes - a new video simply appears - and kept here, so the videos play before Home Assistant has even answered.
@MainActor
final class AerialLibrary: ObservableObject {
    struct Item: Equatable, Hashable, Codable {
        let path: String, size: Int64, mtime: Int, title: String
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var ready: [Item] = []
    @Published private(set) var downloading: Item?
    /// the one on screen
    @Published private(set) var current: Item?
    @Published private(set) var listed = false

    private let rest: HAREST
    private let dir: URL
    private var running = false
    private var recent: [String] = []
    /// shown since they were downloaded: only those may be swapped for new ones
    private var shown: Set<String>
    private var full = false
    private var suspiciousCount: Int?

    private static let listKey = "aerials.list", shownKey = "aerials.shown", swapKey = "aerials.lastSwap"

    init(rest: HAREST) {
        self.rest = rest
        shown = Set(UserDefaults.standard.stringArray(forKey: Self.shownKey) ?? [])
        dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("aerials", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = UserDefaults.standard.data(forKey: Self.listKey), let saved = try? JSONDecoder().decode([Item].self, from: d) {
            items = saved
            ready = saved.filter(cached)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheck() }
        }
    }

    func start() {
        guard !running else { return }
        running = true
        sweep()
        Task { await loop() }
    }

    private func loop() async {
        while running {
            await refresh()
            await fill()
            try? await Task.sleep(for: .seconds(listed && (ready.count >= 3 || items.isEmpty) ? 600 : 60))
        }
    }

    func file(_ i: Item) -> URL {
        let safe = i.path.replacingOccurrences(of: "/", with: "__")
        return dir.appendingPathComponent("\(i.mtime)-\(safe)")
    }

    private func cached(_ i: Item) -> Bool {
        let a = try? FileManager.default.attributesOfItem(atPath: file(i).path)
        return (a?[.size] as? NSNumber)?.int64Value == i.size
    }

    /// what's really on the disk now: tvOS empties an app's caches on its own when the Apple TV runs low on storage
    func recheck() {
        let now = items.filter(cached)
        guard now != ready else { return }
        if now.count < ready.count { Log.shared.add("aerials: \(ready.count - now.count) no longer on this Apple TV (tvOS freed the space)", level: .warning) }
        ready = now
    }

    private func refresh() async {
        do {
            let o = try await rest.json("api/haven/aerials", method: "GET", timeout: 60)
            let mounted = o["mounted"] as? Bool ?? true
            let arr = o["items"] as? [[String: Any]] ?? []
            let list: [Item] = arr.compactMap { d in
                guard let p = d["path"] as? String, let s = (d["size"] as? NSNumber)?.int64Value else { return nil }
                return Item(path: p, size: s, mtime: (d["mtime"] as? NSNumber)?.intValue ?? 0, title: d["title"] as? String ?? "")
            }
            // an unmounted folder (the NAS restarting) or a list that suddenly lost most of its videos is not a clean-up:
            // keep what's here. A list that stays that short is believed the second time.
            guard AerialPlan.trust(count: list.count, known: items.count, mounted: mounted, lastSuspicious: suspiciousCount) else {
                if suspiciousCount != list.count {
                    Log.shared.add("aerials: the NAS lists \(list.count) of \(items.count) videos\(mounted ? "" : " (the folder isn't mounted in Home Assistant)") - keeping what's here", level: .warning)
                }
                suspiciousCount = mounted ? list.count : nil
                listed = true
                recheck()
                return
            }
            suspiciousCount = nil
            let have = list.filter(cached)
            if !listed || have != ready || list.count != items.count {
                Log.shared.add("aerials: \(list.count) on the NAS, \(have.count) on this Apple TV")
            }
            if list != items {
                items = list
                full = false
                if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: Self.listKey) }
            }
            listed = true
            prune()
            if have != ready { ready = have }
        } catch {
            Log.shared.add("aerials: couldn't list them (\(error.localizedDescription)) - again in a minute", level: .warning)
        }
    }

    /// files here that are no longer on the NAS (or were replaced by a newer copy) go
    private func prune() {
        guard !items.isEmpty else { return }
        let keep = Set(items.map { file($0).lastPathComponent })
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where !keep.contains(f) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// What broken downloads leave behind: tvOS keeps the part it had in the app's temporary folder, for good. 137 of them
    /// took 74 GB (2026-12-28). Only called while nothing is being downloaded; nothing else in Haven downloads to a file.
    private func sweep() {
        let r = Self.sweep(FileManager.default.temporaryDirectory)
        if r.files > 0 { Log.shared.add(String(format: "aerials: cleared %d broken downloads (%.1f GB)", r.files, Double(r.bytes) / 1e9)) }
    }
    nonisolated static func sweep(_ dir: URL) -> (files: Int, bytes: Int64) {
        var n = 0, bytes: Int64 = 0
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("CFNetworkDownload_") && f.hasSuffix(".tmp") {
            let u = dir.appendingPathComponent(f)
            let size = ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value ?? 0
            if (try? FileManager.default.removeItem(at: u)) != nil { n += 1; bytes += size }
        }
        return (n, bytes)
    }

    /// Free space right now. A new URL each time: a URL remembers its resource values, so asking the same one again
    /// kept saying "full" after files were deleted - which deleted nearly every video, over and over (2026-12-23).
    private var freeBytes: Int64 {
        let v = try? URL(fileURLWithPath: dir.path, isDirectory: true).resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(v?.volumeAvailableCapacity ?? 0)
    }

    /// download what's missing, one at a time, until everything that fits is here
    private func fill() async {
        while running {
            // in the background tvOS stops the app in the middle of it, and the download breaks off
            guard UIApplication.shared.applicationState != .background else { return }
            recheck()
            let missing = items.filter { i in !ready.contains(i) }
            let used = ready.reduce(Int64(0)) { $0 + $1.size }
            let last = UserDefaults.standard.object(forKey: Self.swapKey) as? Date ?? .distantPast
            let next: Item
            switch AerialPlan.step(missing: missing, ready: ready, used: used, free: freeBytes,
                                   swappable: swappable(), canSwap: Date().timeIntervalSince(last) > AerialPlan.swapEvery) {
            case .done:
                return
            case .full:
                if !full { full = true; Log.shared.add(String(format: "aerials: \(ready.count) of \(items.count) here, as many as fit (%.0f GB) - one is swapped now and then", Double(used) / 1e9)) }
                return
            case .get(let i):
                next = i
            case .swap(let old, let new):
                try? FileManager.default.removeItem(at: file(old))
                ready.removeAll { $0 == old }
                unmark(old)
                UserDefaults.standard.set(Date(), forKey: Self.swapKey)
                Log.shared.add("aerials: \(old.path) makes room for \(new.path)")
                next = new
            }
            downloading = next
            let t0 = Date()
            do {
                try await rest.download("api/haven/aerial", query: ["p": next.path], to: file(next))
                guard cached(next) else { throw URLError(.cannotDecodeContentData) }      // cut short, or replaced on the NAS meanwhile
                unmark(next)
                Log.shared.add(String(format: "aerials: got %@ (%.0f MB in %.0f s)", next.path, Double(next.size) / 1e6, Date().timeIntervalSince(t0)))
            } catch {
                Log.shared.add("aerials: \(next.path) didn't download (\(error.localizedDescription))", level: .warning)
                try? FileManager.default.removeItem(at: file(next))
                sweep()
                downloading = nil
                return                                       // the loop comes back to it
            }
            downloading = nil
            recheck()
        }
    }

    /// what may go for a new one, the least recently shown first: shown at least once, not on screen or just before
    private func swappable() -> [Item] {
        let protected = Set([current?.path].compactMap { $0 } + recent.suffix(3))
        let date = { (i: Item) -> Date in
            ((try? FileManager.default.attributesOfItem(atPath: self.file(i).path))?[.modificationDate] as? Date) ?? .distantPast
        }
        return ready.filter { shown.contains($0.path) && !protected.contains($0.path) }
            .map { ($0, date($0)) }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private func unmark(_ i: Item) {
        if shown.remove(i.path) != nil { UserDefaults.standard.set(Array(shown), forKey: Self.shownKey) }
    }

    /// the next one to play: at random, none of the last ones, and really there
    func next() -> Item? {
        recheck()
        guard !ready.isEmpty else { return nil }
        let avoid = Set(recent.suffix(min(ready.count - 1, max(1, ready.count * 2 / 3))))
        guard let pick = ready.filter({ !avoid.contains($0.path) }).randomElement() ?? ready.randomElement() else { return nil }
        recent.append(pick.path)
        if recent.count > 80 { recent.removeFirst(recent.count - 80) }
        return pick
    }

    /// it's on screen now
    func showing(_ i: Item) {
        current = i
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file(i).path)       // recency
        if shown.insert(i.path).inserted { UserDefaults.standard.set(Array(shown), forKey: Self.shownKey) }
    }

    /// it wouldn't play twice: a damaged copy - fetched again later
    func discard(_ i: Item) {
        guard ready.count > 1 else { return }
        try? FileManager.default.removeItem(at: file(i))
        unmark(i)
        recheck()
    }
}

/// What to download next (pure, so it's tested): fill the space there is, then swap one video at a time, rarely.
enum AerialPlan {
    /// how much of the Apple TV's storage the videos may use, and what must stay free
    static let budget: Int64 = 10 * 1_000_000_000, keepFree: Int64 = 12 * 1_000_000_000
    static let swapEvery: TimeInterval = 2 * 3600

    enum Step: Equatable {
        case done, full, get(AerialLibrary.Item), swap(AerialLibrary.Item, AerialLibrary.Item)
    }

    /// `swappable`: what may be deleted for a new one, the best to go first
    static func step(missing: [AerialLibrary.Item], ready: [AerialLibrary.Item], used: Int64, free: Int64,
                     swappable: [AerialLibrary.Item], canSwap: Bool) -> Step {
        guard !missing.isEmpty else { return .done }
        let room = min(budget - used, free - keepFree)
        let fits = missing.filter { $0.size <= room }
        // the very first is the smallest (something to show quickly), then at random
        if let i = ready.isEmpty ? fits.min(by: { $0.size < $1.size }) : fits.randomElement() { return .get(i) }
        guard canSwap, ready.count > 3 else { return .full }
        for old in swappable {
            if let new = missing.filter({ $0.size <= room + old.size }).randomElement() { return .swap(old, new) }
        }
        return .full
    }

    /// is this list to be believed? Not while the folder isn't mounted, nor when most of it vanished at once - unless it
    /// says the same the next time
    static func trust(count: Int, known: Int, mounted: Bool, lastSuspicious: Int?) -> Bool {
        if !mounted { return known == 0 }
        if known >= 4 && count * 2 < known { return lastSuspicious == count }
        return true
    }
}

// MARK: - the player: two layers, a slow crossfade between videos

struct AerialPlayer: UIViewRepresentable {
    @ObservedObject var library: AerialLibrary
    let showing: Bool
    func makeUIView(context: Context) -> AerialPlayerView { AerialPlayerView(library: library) }
    func updateUIView(_ v: AerialPlayerView, context: Context) { v.showing = showing; v.prepare() }
    static func dismantleUIView(_ v: AerialPlayerView, coordinator: ()) { v.stop() }
}

/// Is a playing video really moving? (pure, so it's tested) A player can stop without an error or a notification - after
/// the Apple TV slept, when the video hardware was taken away during a crossfade - and then nothing ever happens again:
/// the next video used to wait for this one to reach its end, so one frame stayed up for an hour (2026-12-22).
struct PlaybackWatch {
    enum Verdict: Equatable { case fine, nudge, replace }
    private var lastTime = -1.0
    private var stillFor = 0.0
    private var nudged = false
    static let nudgeAfter = 2.5, replaceAfter = 6.0

    /// `time`: the video's position, `dt`: seconds since the last look
    mutating func look(time: Double, dt: Double) -> Verdict {
        if time.isFinite, abs(time - lastTime) > 0.01 { lastTime = time; stillFor = 0; nudged = false; return .fine }
        stillFor += min(dt, 1)                                      // (a look long after the last one proves nothing)
        if stillFor >= Self.replaceAfter { stillFor = 0; nudged = false; return .replace }
        if stillFor >= Self.nudgeAfter && !nudged { nudged = true; return .nudge }
        return .fine
    }
}

/// Plays the aerials. Nothing here waits for a single event that may never come: twice a second it looks at what's
/// really happening and does the next thing - start one, fade it in once its picture is there, start the next near the
/// end, wake a stopped one, replace one that won't move. In the background everything is let go (the system takes the
/// video hardware anyway) and it starts fresh when Haven is back.
final class AerialPlayerView: UIView {
    private struct Slot {
        let item: AerialLibrary.Item, player: AVPlayer, layer: Int
        var since = Date()
        var duration = 0.0
        var watch = PlaybackWatch()
    }

    private let library: AerialLibrary
    private var layers: [AVPlayerLayer] = []
    private var front: Slot?
    private var coming: Slot?
    private var clock: Timer?
    private var lastLook = Date()
    private var inBackground = false
    /// in a row: players that never showed a moving picture
    private var misses = 0
    private var holdUntil = Date.distantPast
    private var failed: [String: Int] = [:]
    static let fade: Double = 3.0
    /// the next one starts loading this long before the crossfade
    private static let headStart = 2.0

    /// on screen? Hidden under the dashboard the video stays loaded but paused, so it's there at once for the crossfade
    var showing = false {
        didSet {
            guard showing != oldValue else { return }
            if showing { resume() } else { pause() }
        }
    }

    init(library: AerialLibrary) {
        self.library = library
        super.init(frame: .zero)
        backgroundColor = .clear
        makeLayers()
        let n = NotificationCenter.default
        n.addObserver(self, selector: #selector(wentBack), name: UIApplication.didEnterBackgroundNotification, object: nil)
        n.addObserver(self, selector: #selector(cameFront), name: UIApplication.didBecomeActiveNotification, object: nil)
        n.addObserver(self, selector: #selector(mediaReset), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func makeLayers() {
        layers.forEach { $0.player = nil; $0.removeFromSuperlayer() }
        layers = [AVPlayerLayer(), AVPlayerLayer()]
        for l in layers {
            l.videoGravity = .resizeAspectFill
            l.opacity = 0
            l.frame = bounds
            layer.addSublayer(l)
        }
    }

    /// taken off the window for good (its view was replaced): let the video go. Only off and on again: it plays on
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window == nil else { return }
            self.clock?.invalidate(); self.clock = nil; self.release()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layers.forEach { $0.frame = bounds }
        CATransaction.commit()
    }

    // MARK: coming and going

    @objc private func wentBack() {
        inBackground = true
        clock?.invalidate(); clock = nil
        release()
    }

    @objc private func cameFront() {
        guard inBackground else { if showing { resume() }; return }
        inBackground = false
        if showing { resume() }
    }

    @objc nonisolated private func mediaReset() {                // (comes on any thread)
        Task { @MainActor [weak self] in
            guard let self else { return }
            Log.shared.add("ambient: tvOS restarted its media service - starting the video again", level: .warning)
            self.release(); self.makeLayers(); self.setNeedsLayout()
            if self.showing { self.resume() }
        }
    }

    private func resume() {
        guard !inBackground else { return }
        front?.watch = PlaybackWatch(); coming?.watch = PlaybackWatch(); coming?.since = Date()
        front?.player.play(); coming?.player.play()
        lastLook = Date()
        if clock == nil {
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
            RunLoop.main.add(t, forMode: .common)
            clock = t
        }
        look()
    }

    /// under the dashboard: the first video already loaded (not playing), so the aerials are there at once
    func prepare() {
        guard !showing, !inBackground, window != nil, front == nil, coming == nil else { return }
        begin(play: false)
    }

    private func pause() {
        clock?.invalidate(); clock = nil
        layers.forEach { $0.player?.pause() }
    }

    /// let every player go; the picture is empty until the next one is ready
    private func release() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layers.forEach { $0.player?.pause(); $0.player?.replaceCurrentItem(with: nil); $0.player = nil; $0.removeAllAnimations(); $0.opacity = 0 }
        CATransaction.commit()
        front = nil; coming = nil
    }

    func stop() {
        clock?.invalidate(); clock = nil
        NotificationCenter.default.removeObserver(self)
        release()
    }

    // MARK: twice a second

    private func look() {
        let now = Date(), dt = now.timeIntervalSince(lastLook)
        lastLook = now
        guard showing, !inBackground, window != nil else { return }

        if var c = coming {
            let it = c.player.currentItem
            let t = c.player.currentTime().seconds
            if it?.status == .failed {
                coming = nil
                missed(c, "failed: \(it?.error?.localizedDescription ?? "?")")
            } else if it?.status == .readyToPlay, t > 0.05, layers[c.layer].isReadyForDisplay || now.timeIntervalSince(c.since) > 3 {
                fadeIn(c)
            } else if now.timeIntervalSince(c.since) > 8 {
                coming = nil
                missed(c, "no moving picture after 8 s: \(Self.describe(c.player))")
            } else {
                if c.watch.look(time: t, dt: dt) == .nudge { c.player.play() }
                coming = c
            }
            return
        }

        guard var f = front else { begin(); return }
        let t = f.player.currentTime().seconds
        if f.duration > 0, t >= f.duration - Self.fade - Self.headStart { begin(); return }
        switch f.watch.look(time: t, dt: dt) {
        case .fine: break
        case .nudge:
            Log.shared.add("ambient: \(f.item.title) stopped at \(t.whole) s (\(Self.describe(f.player))) - playing it again", level: .warning)
            f.player.play()
        case .replace:
            Log.shared.add("ambient: \(f.item.title) won't move - on to the next video", level: .warning)
            front = f
            begin()
            return
        }
        front = f
    }

    /// load the next one, hidden; it's faded in once its picture moves (`look`)
    private func begin(play: Bool = true) {
        guard coming == nil, Date() >= holdUntil, let item = library.next() else { return }
        let i = front.map { 1 - $0.layer } ?? 0
        let it = AVPlayerItem(url: library.file(item))
        let p = AVPlayer(playerItem: it)
        p.isMuted = true
        p.preventsDisplaySleepDuringVideoPlayback = false        // Haven decides about sleep (keepAwake)
        p.actionAtItemEnd = .pause
        p.automaticallyWaitsToMinimizeStalling = false           // a local file: nothing to wait for
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layers[i].removeAllAnimations()
        layers[i].player?.pause()
        layers[i].player = p
        layers[i].opacity = 0
        CATransaction.commit()
        coming = Slot(item: item, player: p, layer: i)
        if play { p.play() }
    }

    private func fadeIn(_ slot: Slot) {
        var c = slot
        let d = c.player.currentItem?.duration.seconds ?? 0
        c.duration = d.isFinite ? d : 0
        c.watch = PlaybackWatch()
        let old = front
        // (no preferredDisplayCriteria: setting it raised an exception and killed the app on 2026-11-03; the Apple TV's
        // own Match Content settings decide the TV's picture mode)
        // the new one fades in on top while the old one stays whole under it: fading both dips to black in the middle
        layers[c.layer].zPosition = 1
        if let old { layers[old.layer].zPosition = 0 }
        CATransaction.begin()
        CATransaction.setAnimationDuration(old == nil ? 0.6 : Self.fade)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        layers[c.layer].opacity = 1
        CATransaction.commit()
        if let old {
            let l = layers[old.layer]
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.fade + 0.2) {
                guard l.player === old.player else { return }          // already reused, or let go
                old.player.pause()
                CATransaction.begin(); CATransaction.setDisableActions(true)
                l.opacity = 0; l.player = nil
                CATransaction.commit()
            }
        }
        misses = 0
        failed[c.item.path] = nil
        coming = nil
        front = c
        library.showing(c.item)
        let s = c.player.currentItem?.presentationSize ?? .zero
        Log.shared.add("ambient: \(c.item.title) (\(c.item.path)) \(Int(s.width))x\(Int(s.height)), ready in \(String(format: "%.1f", Date().timeIntervalSince(c.since))) s")
    }

    /// one that never showed a moving picture: the next one gets its turn; several in a row - new layers, then a pause
    private func missed(_ s: Slot, _ why: String) {
        Log.shared.add("ambient: \(s.item.title) (\(s.item.path)) didn't start - \(why)", level: .warning)
        s.player.pause()
        layers[s.layer].player = nil
        misses += 1
        failed[s.item.path, default: 0] += 1
        // the others play and this one doesn't: its copy is damaged
        if failed[s.item.path] ?? 0 >= 2, front != nil { failed[s.item.path] = nil; library.discard(s.item) }
        if misses == 2 {
            Log.shared.add("ambient: two in a row - rebuilding the player", level: .warning)
            release(); makeLayers(); setNeedsLayout()
        } else if misses > 2 {
            holdUntil = Date().addingTimeInterval(min(60, 5 * Double(misses)))
        }
    }

    /// what a stopped player says about itself (for the log)
    private static func describe(_ p: AVPlayer) -> String {
        let state = ["paused", "waiting", "playing"][min(2, max(0, p.timeControlStatus.rawValue))]
        let it = p.currentItem
        let item = ["unknown", "ready", "failed"][min(2, max(0, it?.status.rawValue ?? 0))]
        return "player \(state)\(p.reasonForWaitingToPlay.map { " (\($0.rawValue))" } ?? ""), item \(item), rate \(p.rate)"
            + ((p.error ?? it?.error).map { ", \($0.localizedDescription)" } ?? "")
    }
}

// MARK: - the ambient screen

struct AmbientView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ha: HAConnection
    @ObservedObject var library: AerialLibrary
    let showing: Bool

    nonisolated static let tvEntities: Set<String> = ["switch.lg_tv_display_panel", "media_player.lg_c5", "select.lg_tv_input_source"]
    /// nobody can see the aerial: the TV's screen off, the TV off, or the TV on another input - the video pauses then
    static func unseen(usedAt: Date, _ state: (String) -> EntityState?) -> Bool {
        // Believed only while nobody used Haven after it was reported: whoever presses a button in Haven is looking at it,
        // so Home Assistant's TV is late or stuck - the video must never stay a still frame because of that
        func says(_ id: String, _ hidden: (String) -> Bool) -> Bool {
            guard let e = state(id), hidden(e.state) else { return false }
            return e.lastChanged > usedAt.timeIntervalSince1970
        }
        return says("switch.lg_tv_display_panel") { $0 == "off" }
            || says("media_player.lg_c5") { ["off", "standby"].contains($0) }
            || says("select.lg_tv_input_source") { !["unknown", "unavailable"].contains($0) && !$0.lowercased().contains("apple tv") }
    }

    var body: some View {
        let unseen = Self.unseen(usedAt: model.usedAt) { ha.state($0) }
        ZStack {
            Theme.backdrop
            AerialPlayer(library: library, showing: showing && !unseen).ignoresSafeArea()
            // just enough shade at the edges for the text to read over any sky
            VStack {
                LinearGradient(colors: [.black.opacity(0.38), .clear], startPoint: .top, endPoint: .bottom).frame(height: 260)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom).frame(height: 360)
            }
            .ignoresSafeArea()
            // the corner shade: full screen, centered on the real screen corners, and NOT drifting with the text (as the
            // text layer's background it stopped at the safe area and slid with the drift - visible hard edges)
            AmbientScrims(alerts: model.alerts, news: model.news, lyrics: model.lyrics, bottomRight: NowPlaying.pick(ha) != nil, reconnecting: ha.away)
                .ignoresSafeArea()
            // OLED care: everything drawn over the video wanders a few pixels, too slowly to see
            let chrome = AmbientChrome(library: library, upNext: model.upNext, alerts: model.alerts, news: model.news)
            TimelineView(Wander(paused: model.resting)) { chrome.offset(Wander.offset(at: $0.date)) }
        }
        .onChange(of: unseen, initial: true) { was, now in
            if was || now { Log.shared.add(now ? "ambient: the TV is off or on another input - the video waits" : "ambient: the TV shows Haven again") }
        }
    }
}

/// Where the drawing over the video stands, worked out from the time alone: every minute and a half it's on its way to
/// another place nearby, for a minute, less than a tenth of a pixel at a time. It was an animation of SwiftUI's, but those
/// belong to whatever changes with them: once it dragged the place's name along for 12 s, and in builds 74 and 75 it wasn't
/// played at all, so everything jumped to its new place at once (2026-12-28).
struct Wander: TimelineSchedule {
    var paused = false
    static let every = 90.0, takes = 60.0, step = 1.0 / 15, far = CGSize(width: 22, height: 14)

    /// the `k`th place: as good as random, but always the same one
    private static func place(_ k: Int) -> CGSize {
        func part(_ salt: UInt64) -> Double {                                 // SplitMix64, -1...1
            var z = (UInt64(bitPattern: Int64(k)) &* 2 &+ salt) &* 0x9E37_79B9_7F4A_7C15
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 52) - 1
        }
        return CGSize(width: far.width * part(0), height: far.height * part(1))
    }
    static func offset(at date: Date) -> CGSize {
        let t = date.timeIntervalSinceReferenceDate / every, k = Int(t.rounded(.down))
        let p = min(1, (t - Double(k)) * every / takes), e = p * p * (3 - 2 * p), a = place(k - 1), b = place(k)
        return CGSize(width: a.width + (b.width - a.width) * e, height: a.height + (b.height - a.height) * e)
    }

    /// looked at again while it's on its way, and not at all while it rests
    func entries(from start: Date, mode: Mode) -> AnyIterator<Date> {
        var next: Date? = start
        return AnyIterator {
            guard let now = next else { return nil }
            let into = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.every)
            next = paused ? nil : now.addingTimeInterval(into < Self.takes ? Self.step : Self.every - into + 0.001)
            return now
        }
    }
}

/// A number on the aerials (the time, the temperatures). When it changes, only the digits that changed roll: the old one up
/// and out, the new one in from below, left to right. Not tvOS's own number transition: under the slow drift (`offset`)
/// it drew the whole text a few pixels off for a moment - at the minute the time jumped left, the next time down and to
/// the right, and back (2026-12-28). Both are whole texts, laid out as they stand, so every digit keeps its exact place.
struct RollingText: View {
    let text: String
    @State private var shown = ""
    @State private var old = ""
    @State private var turn = 0.0
    @State private var to = 0.0

    /// which characters differ, matched from the right (9:59 -> 10:00)
    nonisolated static func changed(_ a: String, _ b: String) -> Set<Int> {
        let x = Array(a), y = Array(b)
        return Set(y.indices.filter { i in let j = i + x.count - y.count; return j < 0 || x[j] != y[i] })
    }

    private struct Roll: TextRenderer {
        var turn: Double
        let to: Double, moving: Set<Int>, coming: Bool
        var animatableData: Double { get { turn } set { turn = newValue } }
        var displayPadding: EdgeInsets { EdgeInsets(top: 30, leading: 4, bottom: 30, trailing: 4) }
        func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
            let t = min(1, max(0, turn - (to - 1)))
            var i = 0, k = 0.0
            for row in layout { for run in row { for glyph in run {
                defer { i += 1 }
                guard moving.contains(i) else { if coming { ctx.draw(glyph) }; continue }
                let p = min(1, max(0, t * (1 + 0.08 * Double(moving.count - 1)) - 0.08 * k)), out = 1 - p
                k += 1
                if coming && p >= 1 { ctx.draw(glyph); continue }
                var c = ctx
                let far = row.typographicBounds.ascent * 0.32, soft = min(5, far * 0.3)
                c.opacity = coming ? p : max(0, 1 - p * 1.6)
                c.translateBy(x: 0, y: coming ? far * out : -far * p)
                c.addFilter(.blur(radius: coming ? soft * out : soft * p))
                c.draw(glyph)
            } } }
        }
    }

    var body: some View {
        Text(verbatim: shown.isEmpty ? text : shown).contentTransition(.identity)
            .textRenderer(Roll(turn: turn, to: to, moving: old.isEmpty ? [] : Self.changed(old, shown), coming: true))
            .overlay(alignment: .trailing) {                       // (takes no room of its own)
                if !old.isEmpty {
                    Text(verbatim: old).contentTransition(.identity).fixedSize().accessibilityHidden(true)
                        .textRenderer(Roll(turn: turn, to: to, moving: Self.changed(shown, old), coming: false))
                }
            }
        .onChange(of: text, initial: true) { _, new in
            guard new != shown else { return }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { old = shown; shown = new; to += 1 }
            withAnimation(.smooth(duration: 0.45)) { turn = to }
        }
    }
}

/// One line that never takes more than `width`: longer, it glides to its end, rests, glides back and rests, like the tablet
/// clock's lines (standby.html `fit`: the same pace, pauses and fades). Only an edge with more behind it fades.
struct Marquee: View {
    let text: Text
    let width: CGFloat
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var full: CGFloat = 0
    @State private var x: CGFloat = 0

    init(_ text: Text, width: CGFloat) { self.text = text; self.width = width }

    static let rest = 2.4, pace = 67.0                      // seconds at each end, points a second
    nonisolated static func over(_ full: CGFloat, in width: CGFloat) -> CGFloat { full - width > 2 ? (full - width).rounded(.up) : 0 }

    /// as wide as the text, up to `width`; the text itself is laid out whole
    private struct Window: Layout {
        var width: CGFloat
        var animatableData: CGFloat { get { width } set { width = newValue } }
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
            let s = subviews.first?.sizeThatFits(.unspecified) ?? .zero
            return CGSize(width: min(width, s.width), height: s.height)
        }
        func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
            subviews.first?.place(at: b.origin, proposal: .unspecified)
        }
    }
    private struct Edges: ViewModifier, Animatable {
        var x: CGFloat
        let over: CGFloat
        nonisolated var animatableData: CGFloat { get { x } set { x = newValue } }
        func body(content: Content) -> some View {
            let l = min(22, max(0, x)), r = min(22, max(0, over - x))
            content.mask {
                if over > 0 {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: l)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: r)
                    }
                    .padding(.vertical, -8)
                } else {
                    Color.black.padding(-8)
                }
            }
        }
    }
    private struct Run: Equatable { let over: CGFloat, still: Bool }

    var body: some View {
        let over = Self.over(full, in: width)
        Window(width: width) {
            text.lineLimit(1).fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { full = $0 }
                .offset(x: -x)
        }
        .modifier(Edges(x: x, over: over))
        .animation(.smooth(duration: 0.4), value: width)
        .task(id: Run(over: over, still: model.resting || model.still || reduceMotion)) {
            if x != 0 { withAnimation(.smooth(duration: 0.4)) { x = 0 } }
            guard over > 0, !model.resting, !model.still, !reduceMotion else { return }
            let travel = max(1.4, Double(over) / Self.pace)
            while !Task.isCancelled {
                for end in [over, 0] {
                    do { try await Task.sleep(for: .seconds(Self.rest)) } catch { return }
                    withAnimation(.easeInOut(duration: travel)) { x = end }
                    do { try await Task.sleep(for: .seconds(travel)) } catch { return }
                }
            }
        }
    }
}

/// what's drawn over the video - small, quiet, in the corners: the time (not the star), the place, what's playing
/// (and what's next), the weather and the room, and anything that needs attention. Everything that comes and goes
/// does it the same way: a slight scale from its own corner with a fade (`.pop`).
struct AmbientChrome: View {
    @EnvironmentObject var ha: HAConnection
    @EnvironmentObject var model: AppModel
    @ObservedObject var library: AerialLibrary
    @ObservedObject var upNext: UpNextModel
    @ObservedObject var alerts: Alerts
    @ObservedObject var news: NewsModel

    var body: some View {
        TimelineView(EverySecond(paused: model.resting, nudge: model.nudge)) { ctx in       // on the second: the minute turns on time
            let np = NowPlaying.pick(ha)
            let up = upNext.shown(np, at: ctx.date)
            ZStack {
                // bottom-left: time · date · place
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        RollingText(text: Self.hm.string(from: ctx.date).trimmingCharacters(in: .whitespaces))       // the minute rolls over
                            .font(.system(size: 84, weight: .thin)).monospacedDigit().tracking(-2)
                            .foregroundStyle(.white.opacity(0.94))
                        Text(Self.ampm.string(from: ctx.date))
                            .font(.system(size: 26, weight: .regular)).tracking(0.5)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    Text(ctx.date, format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.system(size: 27, weight: .regular)).tracking(0.1)
                        .foregroundStyle(.white.opacity(0.80))
                        .padding(.top, -2)
                    if let place = library.current?.title, !place.isEmpty {
                        HStack(spacing: 9) {
                            Image(systemName: "location.fill").font(.system(size: 15, weight: .semibold))
                            Text(place.uppercased()).font(.system(size: 18, weight: .semibold)).tracking(2.6)
                        }
                        .foregroundStyle(.white.opacity(0.62))
                        .padding(.top, 14)
                        .id(place)
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.4).delay(0.2)),
                                                removal: .opacity.animation(.easeOut(duration: 0.2))))
                    }
                    if library.ready.isEmpty {
                        Text(library.listed ? (library.items.isEmpty ? "No videos in HomeAssistant -> AppleTV yet" : "Bringing the first aerial over from your NAS…")
                                            : "Looking for your aerials…")
                            .font(.system(size: 20)).foregroundStyle(.white.opacity(0.55)).padding(.top, 10)
                            .transition(.pop(.bottomLeading))
                    }
                }
                .legible()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

                // bottom-right: what's next (the last seconds of a Spotify track), what's playing
                VStack(alignment: .trailing, spacing: 18) {
                    if let up {
                        UpNextCard(lyrics: model.lyrics, track: up, art: upNext.art[up.id], seconds: upNext.remaining(np, at: ctx.date))
                            .id("next-" + up.id)
                            .transition(.pop(.bottomTrailing))
                    }
                    if let np {
                        NowPlayingChip(lyrics: model.lyrics, np: np, now: ctx.date)
                            .id("np-" + np.entity)
                            .transition(.pop(.bottomTrailing))
                    }
                }
                .legible()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)

                // bottom center: the song's words, in the same band as the time and the song and between the two (their
                // long titles scroll), so the rest of the aerial stays clear
                LyricsView(model: model.lyrics).legible()
                    .padding(.bottom, 72)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

                // top-right: weather + room, then what needs attention - out of the way while a notification shows
                InfoChips().legible()
                    .opacity(alerts.notes.isEmpty ? 1 : 0)
                    .scaleEffect(alerts.notes.isEmpty ? 1 : 0.96, anchor: .topTrailing)
                    .animation(Theme.swap, value: alerts.notes.isEmpty)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)

                // top-left: "Reconnecting" while Home Assistant is away (it all keeps playing meanwhile), then today's
                // headline - out of the way while a call shows (the call sits top center)
                VStack(alignment: .leading, spacing: 22) {
                    if ha.away {
                        HStack(spacing: 10) {
                            Circle().fill(Theme.warn).frame(width: 10, height: 10)
                            Text("Reconnecting to Home Assistant").font(.system(size: 20, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                        }
                        .transition(.pop(.topLeading))
                    }
                    if let n = news.current {
                        NewsCorner(item: n, now: ctx.date, aiOn: news.aiOn, retryAt: news.retryAt, waitReason: news.waitReason)
                            .opacity(alerts.call == nil ? 1 : 0)
                            .scaleEffect(alerts.call == nil ? 1 : 0.97, anchor: .topLeading)
                            .animation(Theme.swap, value: alerts.call == nil)
                            .transition(.pop(.topLeading))
                    }
                }
                .legible()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .animation(Theme.enter, value: np?.entity)
            .animation(Theme.enter, value: up?.id)
            .animation(Theme.enter, value: ha.away)
            .animation(Theme.enter, value: news.any)
            .padding(.horizontal, 100).padding(.vertical, 66)
        }
    }

    static let hm: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("hmm"); f.amSymbol = ""; f.pmSymbol = ""; return f }()
    static let ampm: DateFormatter = { let f = DateFormatter(); f.dateFormat = "a"; return f }()
}

extension View {
    /// text over any sky (with AmbientScrims behind it). One soft shadow per corner, as small as its text: three of them
    /// around the whole 4K screen were worked out again for every frame of any motion here, and made it stutter
    func legible() -> some View { shadow(color: .black.opacity(0.55), radius: 5, y: 1) }
}

extension AnyTransition {
    /// Haven's way in and out for anything on the ambient screen: a slight scale from its own corner, with a fade -
    /// and it leaves faster than it came
    static func pop(_ anchor: UnitPoint) -> AnyTransition {
        .asymmetric(insertion: .scale(scale: 0.97, anchor: anchor).combined(with: .opacity),
                    removal: .scale(scale: 0.98, anchor: anchor).combined(with: .opacity).animation(Theme.leave))
    }
}

struct NowPlaying: Equatable {
    let entity: String, title: String, subtitle: String, paused: Bool, picture: String
    let duration: Double?, position: Double?, updatedAt: Date?, contentID: String, repeatMode: String

    var spotify: Bool { entity == "media_player.spotify" || contentID.hasPrefix("spotify:") }
    var hasTime: Bool { (duration ?? 0) > 0 && position != nil }

    /// where it is now: Home Assistant reports the position with the moment it was read; while playing it runs on
    func elapsed(at now: Date) -> Double {
        guard var t = position else { return 0 }
        if !paused, let u = updatedAt { t += now.timeIntervalSince(u) }
        return min(max(0, t), duration ?? t)
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    /// the same choice as the tablet's clock: playing beats paused, then Spotify, Apple TV, LG C5, soundbar, then others
    @MainActor static func pick(_ ha: HAConnection) -> NowPlaying? {
        // asked by several views on every redraw: worked out once per change from Home Assistant
        if let m = memo, m.rev == ha.revision { return m.np }
        let np = choose(ha)
        memo = (ha.revision, np)
        return np
    }
    @MainActor private static var memo: (rev: Int, np: NowPlaying?)?

    @MainActor private static func choose(_ ha: HAConnection) -> NowPlaying? {
        let order = ["media_player.spotify", "media_player.bedroom_tv", "media_player.lg_c5", "media_player.192_168_50_90"]
        let rank = ["playing": 5, "paused": 4, "buffering": 4]
        let others = ha.states.keys.filter { $0.hasPrefix("media_player.") && !order.contains($0) }.sorted()
        var best: (String, Int)?
        for id in order + others {
            guard let e = ha.state(id), let r = rank[e.state] else { continue }
            let title: String = e.attr("media_title") ?? ""
            let app: String = e.attr("app_name") ?? ""
            if title.isEmpty && app.isEmpty { continue }
            if best == nil || r > best!.1 { best = (id, r) }
        }
        guard let (id, _) = best, let e = ha.state(id) else { return nil }
        return of(id, e)
    }

    /// one player's state, whatever it is
    static func of(_ id: String, _ e: EntityState) -> NowPlaying? {
        let title = e.first("media_title", "app_name"), artist = e.first("media_artist", "media_series_title")
        let app: String = e.attr("app_name") ?? ""
        let num = { (k: String) -> Double? in (e.attributes[k] as? NSNumber)?.doubleValue }
        let upd: String = e.attr("media_position_updated_at") ?? ""
        return NowPlaying(entity: id, title: title, subtitle: artist.isEmpty ? app : artist, paused: e.state != "playing",
                          picture: e.attr("entity_picture") ?? "", duration: num("media_duration"), position: num("media_position"),
                          updatedAt: iso.date(from: upd) ?? isoPlain.date(from: upd), contentID: e.attr("media_content_id") ?? "",
                          repeatMode: e.attr("repeat") ?? "off")
    }

    static func clock(_ s: Double) -> String {
        let t = max(0, s.rounded(.down).whole)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Where the media is, smoothly: anchored to Home Assistant's report, then running on the TV's own clock. A new report
/// only moves it when it's really different (a seek, a skip, a pause, a drift over 1.5 s) - the reports are whole
/// seconds, so taking each as-is made the counter jump.
@MainActor
final class PlaybackClock {
    static let shared = PlaybackClock()
    private var key = ""
    private var anchorPos = 0.0
    private var anchorAt = Date()
    private var running = false

    /// the position now, in seconds
    func position(_ np: NowPlaying, at now: Date = Date()) -> Double {
        let k = np.entity + "|" + np.contentID + "|" + np.title
        let reported = np.elapsed(at: now)
        let estimate = running ? anchorPos + now.timeIntervalSince(anchorAt) : anchorPos
        if k != key || running == np.paused || abs(reported - estimate) > 1.5 {
            key = k; running = !np.paused; anchorPos = reported; anchorAt = now
            return reported
        }
        return min(estimate, np.duration ?? estimate)
    }

    /// the moment the counter's next second begins (so the display ticks on the song's seconds, not the wall clock's)
    func tickAnchor() -> Date { anchorAt.addingTimeInterval(-anchorPos.truncatingRemainder(dividingBy: 1)) }
}

struct NowPlayingChip: View {
    /// how long the song's names may get before they scroll: next to the words being sung only this much, without lyrics
    /// as far as the date
    static func room(_ beside: Bool) -> CGFloat { beside ? 300 : 1000 }
    @EnvironmentObject var model: AppModel
    @ObservedObject var lyrics: LyricsModel
    let np: NowPlaying
    let now: Date

    /// one song (or show): a new one crossfades its words in, and its bar starts over without sliding back
    private var track: String { np.entity + "|" + np.contentID + "|" + np.title }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 9) {
                    if np.paused {
                        Image(systemName: "pause.fill").font(.system(size: 17)).foregroundStyle(.white.opacity(0.62))
                            .transition(.scale(scale: 0.5).combined(with: .opacity))
                    }
                    // the old title and the new one in the same place while they cross (in a VStack they'd stack up)
                    ZStack(alignment: .trailing) {
                        Marquee(Text(np.title).font(.system(size: 27, weight: .regular)).foregroundStyle(.white.opacity(0.92)), width: Self.room(lyrics.beside) - (np.paused ? 26 : 0))
                            .id("t-" + np.title).transition(.songText)
                    }
                }
                if !np.subtitle.isEmpty {
                    ZStack(alignment: .trailing) {
                        Marquee(Text(np.subtitle).font(.system(size: 23, weight: .light)).foregroundStyle(.white.opacity(0.70)), width: Self.room(lyrics.beside))
                            .id("s-" + np.subtitle).transition(.songText)
                    }
                    .transition(.opacity)
                }
                if np.hasTime, let d = np.duration {
                    let clock = PlaybackClock.shared
                    let _ = clock.position(np)                                       // re-anchor on a new report
                    TimelineView(EverySecond(from: clock.tickAnchor(), paused: model.resting, nudge: model.nudge)) { _ in
                        let el = clock.position(np)
                        HStack(spacing: 12) {
                            Text("\(NowPlaying.clock(el)) / \(NowPlaying.clock(d))")
                                .font(.system(size: 19, weight: .regular)).monospacedDigit().foregroundStyle(.white.opacity(0.66))
                            SeekBar(elapsed: el, duration: d, running: !np.paused, track: track)
                                .frame(width: 170, height: 4)
                        }
                    }
                    .padding(.top, 7)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: 1000, alignment: .trailing)
            .animation(.spring(response: 0.4, dampingFraction: 1), value: np.paused)
            .animation(Theme.swap, value: np.title)
            .animation(Theme.swap, value: np.subtitle)
            // the cover's place is kept from the start (nothing slides when it arrives); paused, it sinks back a little
            CoverArt(picture: np.picture) {
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.white.opacity(0.10))
                Image(systemName: "music.note").font(.system(size: 38, weight: .medium)).foregroundStyle(.white.opacity(0.35))
            }
            .frame(width: 120, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))
            .scaleEffect(np.paused ? 0.84 : 1)
            .opacity(np.paused ? 0.72 : 1)
            .animation(Theme.enter, value: np.paused)
        }
    }
}

extension AnyTransition {
    /// a song's title / artist changing: the old one rises out as the new one rises in
    static var songText: AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: 10)).animation(.easeOut(duration: 0.28).delay(0.06)),
                    removal: .opacity.combined(with: .offset(y: -10)).animation(Theme.leave))
    }
}

/// The song's progress. It runs on smoothly second by second; a seek or a pause settles it quickly; a new song starts it
/// over at once with a short fade - it used to slide all the way back over a second (2026-11-10).
struct SeekBar: View {
    let elapsed: Double, duration: Double, running: Bool, track: String
    @State private var shown = 0.0
    @State private var shownTrack = ""
    @State private var fill = 1.0

    var body: some View {
        GeometryReader { g in
            // the filled part slides inside the track (a transform), rather than changing its width every frame
            let w = g.size.width, x = max(g.size.height, w * CGFloat(min(1, max(0, shown / max(duration, 1)))))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22))
                Capsule().fill(.white.opacity(0.85 * fill)).offset(x: x - w)
            }
            .clipShape(Capsule())
        }
        .onAppear { shown = elapsed; shownTrack = track }
        .onChange(of: track) { _, _ in restart() }
        .onChange(of: elapsed) { old, new in
            if track != shownTrack { restart(); return }
            let step = new - old
            if running && step > 0 && step < 1.6 {
                withAnimation(.linear(duration: max(0.2, min(1, step)))) { shown = new }      // the normal tick
            } else {
                withAnimation(.spring(response: 0.4, dampingFraction: 1)) { shown = new }     // a seek, a pause
            }
        }
    }

    /// a new song: the bar starts over where it is now, fading in - no slide back
    private func restart() {
        guard shownTrack != track else { return }
        shownTrack = track
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { shown = elapsed; fill = 0 }
        withAnimation(.easeOut(duration: 0.5)) { fill = 1 }
    }
}

/// Cover art from a media player's entity_picture (a path on Home Assistant with its own token), fetched with the app's
/// TLS check and kept for a while (the dashboard panel and its player share it); a new cover crossfades over the old one.
@MainActor enum ArtCache {
    /// the player's soft backdrop: the cover, small and blurred once - blurring it live behind the whole screen cost more
    /// than everything else there together
    static func glow(_ pic: String, rest: HAREST) async -> UIImage? {
        let key = "glow|" + pic
        if let i = images[key] { return i }
        guard let art = await load(pic, rest: rest) else { return nil }
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let ci = CIImage(image: art), ci.extent.width > 0 else { return nil }
            let s = 120 / ci.extent.width
            let small = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let soft = small.clampedToExtent().applyingGaussianBlur(sigma: 12).cropped(to: small.extent)
            return CIContext().createCGImage(soft, from: small.extent).map { UIImage(cgImage: $0) }
        }.value
        if let img { keep(key, img) }
        return img
    }
    private static func keep(_ key: String, _ img: UIImage) {
        images[key] = img
        order.removeAll { $0 == key }
        order.append(key)
        if order.count > 32 { images[order.removeFirst()] = nil }
    }
    private static var images: [String: UIImage] = [:]
    private static var order: [String] = []
    static func load(_ pic: String, rest: HAREST) async -> UIImage? {
        if let i = images[pic] { return i }
        var path = pic, query: [String: String] = [:]
        if let c = URLComponents(string: pic) { path = c.path; for q in c.queryItems ?? [] { query[q.name] = q.value ?? "" } }
        guard let (d, code) = try? await rest.request(path, method: "GET", query: query, timeout: 15), code == 200,
              let raw = UIImage(data: d) else { return nil }
        let img = await raw.byPreparingForDisplay() ?? raw        // decoded here, off the main thread: no hitch when it's drawn
        keep(pic, img)
        return img
    }
}

struct CoverArt<Placeholder: View>: View {
    let picture: String
    var fade: Double = 0.3
    /// the blurred backdrop instead of the cover itself
    var glow = false
    @ViewBuilder var placeholder: () -> Placeholder
    @EnvironmentObject var model: AppModel
    @State private var img: UIImage?
    @State private var key = ""

    var body: some View {
        ZStack {
            placeholder()
            if let img { Image(uiImage: img).resizable().scaledToFill().id(key).transition(.opacity) }
        }
        .task(id: picture) {
            guard !picture.isEmpty else { withAnimation(.easeInOut(duration: fade)) { img = nil; key = "" }; return }
            guard picture != key else { return }
            let get = { () async -> UIImage? in glow ? await ArtCache.glow(picture, rest: model.rest) : await ArtCache.load(picture, rest: model.rest) }
            var i = await get()
            if i == nil {                                                // one more try, then the placeholder - never the last song's cover
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                i = await get()
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: fade)) { img = i; key = picture }
        }
    }
}

// MARK: - up next (Spotify)

/// What Spotify plays next, shown in a track's last 10 seconds. Asked fresh from Spotify's own queue near the end of
/// each track (25 s before, and again inside the last 11 s), so a skip, a seek, songs added or removed, a reshuffle or a
/// new playlist all show what will really play. Nothing when the queue's empty, on repeat-one, or paused.
@MainActor
final class UpNextModel: ObservableObject {
    struct Track: Equatable { let id: String, title: String, artist: String, image: String }
    @Published private(set) var next: Track?
    @Published private(set) var art: [String: UIImage] = [:]
    private var forTrack = ""          // the playing track the answer belongs to
    private var lastAsk = Date.distantPast
    private var asking = false
    private let ha: HAConnection
    private var timer: Timer?

    init(ha: HAConnection) {
        self.ha = ha
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
    }

    private static func trackID(_ np: NowPlaying) -> String {
        np.contentID.components(separatedBy: ":").last ?? np.contentID
    }

    func remaining(_ np: NowPlaying?, at now: Date) -> Int {
        guard let np, let d = np.duration else { return 0 }
        return max(0, (d - PlaybackClock.shared.position(np, at: now)).rounded(.up).whole)
    }

    private func tick() {
        guard ha.status == .connected, let np = NowPlaying.pick(ha), np.spotify, np.hasTime, !np.paused, let d = np.duration else { return }
        let left = d - np.elapsed(at: Date())
        let id = Self.trackID(np)
        let since = Date().timeIntervalSince(lastAsk)
        let first = left <= 25 && forTrack != id && since > 4                     // the first ask for this track
        let fresh = left <= 11 && left > 2 && since > 12                          // again at the end: a queue edited meanwhile
        if (first || fresh) && !asking { ask(for: id) }
    }

    private func ask(for id: String) {
        asking = true
        lastAsk = Date()
        Task {
            defer { asking = false }
            guard let r = try? await ha.command(["type": "haven/spotify_queue"]) as? [String: Any] else { return }
            let cur = (r["current"] as? [String: Any])?["id"] as? String
            guard cur == id else { forTrack = ""; return }                       // Spotify hasn't caught up yet: ask again
            forTrack = id
            if let n = r["next"] as? [String: Any], let nid = n["id"] as? String {
                let t = Track(id: nid, title: n["title"] as? String ?? "", artist: n["artist"] as? String ?? "", image: n["image"] as? String ?? "")
                if t != next { Log.shared.add("up next: \(t.title) - \(t.artist)") }
                next = t
                loadArt(t)
            } else {
                next = nil
            }
        }
    }

    private func loadArt(_ t: Track) {
        guard art[t.id] == nil, let u = URL(string: t.image), u.scheme == "https" else { return }
        Task {
            if let (d, r) = try? await URLSession.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200, let img = UIImage(data: d) {
                art[t.id] = img
                if art.count > 20 { art = art.filter { $0.key == t.id } }
            }
        }
    }

    /// the card to show now, if any: Spotify, playing, the last 10 s, and the answer is about this very track
    func shown(_ np: NowPlaying?, at now: Date) -> Track? {
        guard let np, np.spotify, !np.paused, np.hasTime, np.repeatMode != "one", let next, forTrack == Self.trackID(np),
              let d = np.duration else { return nil }
        let left = d - PlaybackClock.shared.position(np, at: now)
        return left <= 10 && left > 0.3 ? next : nil
    }
}

struct UpNextCard: View {
    @ObservedObject var lyrics: LyricsModel
    let track: UpNextModel.Track
    let art: UIImage?
    let seconds: Int
    private var room: CGFloat { min(560, NowPlayingChip.room(lyrics.beside)) }

    var body: some View {
        // mirrors the media chip under it: text right-aligned, the cover on the right edge
        HStack(spacing: 16) {
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 8) {
                    RollingText(text: "in \(seconds) s").font(.system(size: 14, weight: .medium)).monospacedDigit().opacity(0.7)
                    Text("UP NEXT").font(.system(size: 14, weight: .semibold)).tracking(2.6)
                }
                .foregroundStyle(.white.opacity(0.6))
                Marquee(Text(track.title).font(.system(size: 23, weight: .regular)).foregroundStyle(.white.opacity(0.92)), width: room)
                if !track.artist.isEmpty {
                    Marquee(Text(track.artist).font(.system(size: 19, weight: .light)).foregroundStyle(.white.opacity(0.68)), width: room)
                }
            }
            .frame(maxWidth: room, alignment: .trailing)
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.1))
                Image(systemName: "music.note").font(.system(size: 20)).foregroundStyle(.white.opacity(0.35))
                if let art { Image(uiImage: art).resizable().scaledToFill().transition(.opacity) }
            }
            .frame(width: 62, height: 62)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(14).padding(.leading, 14)
        .fixedSize(horizontal: true, vertical: false)
        .background {
            let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)          // 24 - 14 padding = the cover's 10
            ZStack { shape.fill(.ultraThinMaterial); shape.fill(.black.opacity(0.28)) }
                .overlay(shape.strokeBorder(.white.opacity(0.13), lineWidth: 1))
        }
        .animation(Theme.swap, value: art != nil)
    }
}

/// top-right, one quiet line or two: outside · inside, then what needs attention (missed calls, the air, filters)
/// Soft dark light behind the corners that carry text, so it stays readable on any aerial - the sun right behind the
/// weather made it unreadable (2026-11-07). Wide and gentle: it reads as a deeper corner, not a box.
struct AmbientScrims: View {
    @ObservedObject var alerts: Alerts
    @ObservedObject var news: NewsModel
    @ObservedObject var lyrics: LyricsModel
    let bottomRight: Bool
    let reconnecting: Bool
    private var topRight: Bool { alerts.notes.isEmpty }       // the weather steps aside while a notification shows
    /// the headline (or "Reconnecting") in the top-left corner
    private var topLeft: Bool { reconnecting || (news.any && alerts.call == nil) }
    var body: some View {
        ZStack {
            RadialGradient(colors: [.black.opacity(0.5), .black.opacity(0.2), .clear], center: .bottomLeading, startRadius: 0, endRadius: 820)
            RadialGradient(colors: [.black.opacity(topRight ? 0.55 : 0), .black.opacity(topRight ? 0.2 : 0), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 780)
            RadialGradient(colors: [.black.opacity(bottomRight ? 0.45 : 0), .black.opacity(bottomRight ? 0.15 : 0), .clear],
                           center: .bottomTrailing, startRadius: 0, endRadius: 760)
            // behind the song's words, between the two corners: no more than they need
            EllipticalGradient(colors: [.black.opacity(0.42), .black.opacity(0.2), .clear], center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
                .frame(width: 1050, height: 360).position(x: 960, y: 885)
                .opacity(lyrics.lyrics == nil ? 0 : 1)
                .animation(Theme.swap, value: lyrics.lyrics == nil)
            RadialGradient(colors: [.black.opacity(topLeft ? 0.5 : 0), .black.opacity(topLeft ? 0.18 : 0), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 820)
        }
        .allowsHitTesting(false)
        .animation(Theme.swap, value: topLeft)
        .animation(Theme.swap, value: topRight)
        .animation(Theme.swap, value: bottomRight)
    }
}

struct InfoChips: View {
    nonisolated static let entities: Set<String> = [
        "sensor.h5075_e228_temperature", "sensor.h5075_e228_humidity", "input_boolean.iphone_alerts", "sensor.xiaomi_lite_c0ac_device_fault",
        "sensor.vital_100s_series_air_quality", "sensor.vital_100s_series_filter_lifetime", "sensor.air_conditioner_filter_remaining_life",
    ]
    @EnvironmentObject var ha: HAConnection

    var body: some View {
        VStack(alignment: .trailing, spacing: 14) {
            HStack(spacing: 30) {
                if let w = ha.state("weather.openweathermap"), let t: Double = num(w.attributes["temperature"]) {
                    Reading(symbol: Self.weatherSymbol(w.state), multicolor: true, temp: t, humidity: num(w.attributes["humidity"]), label: "Outside")
                }
                if let t = ha.state("sensor.h5075_e228_temperature")?.number {
                    Reading(symbol: "house.fill", multicolor: false, temp: t,
                            humidity: ha.state("sensor.h5075_e228_humidity")?.number, label: "Inside")
                }
            }
            ForEach(attention, id: \.self) { a in
                Text(a.text).font(.system(size: 19, weight: .semibold)).foregroundStyle(a.red ? Color(red: 1, green: 0.55, blue: 0.52) : Theme.warn)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(.black.opacity(0.28)))
                    .transition(.pop(.topTrailing))
            }
        }
        .animation(Theme.enter, value: attention)
    }

    struct Note: Hashable { let text: String; let red: Bool }

    /// one reading: icon, temperature (the figure), humidity beside it, a small caption under
    struct Reading: View {
        let symbol: String, multicolor: Bool, temp: Double, humidity: Double?, label: String
        var body: some View {
            VStack(alignment: .center, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: symbol)
                        .symbolRenderingMode(multicolor ? .multicolor : .hierarchical)
                        .font(.system(size: 26, weight: .medium)).foregroundStyle(.white.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace))
                        .animation(.smooth, value: symbol)
                    RollingText(text: "\(temp.whole)°").font(.system(size: 34, weight: .light)).monospacedDigit().foregroundStyle(.white.opacity(0.94))
                    if let h = humidity {
                        HStack(spacing: 3) {
                            Image(systemName: "drop.fill").font(.system(size: 14, weight: .semibold))
                            RollingText(text: "\(h.whole)%").font(.system(size: 21, weight: .medium)).monospacedDigit()
                        }
                        .foregroundStyle(.white.opacity(0.68))
                    }
                }
                .animation(.smooth(duration: 0.35), value: temp.rounded())
                .animation(.smooth(duration: 0.35), value: humidity?.rounded())
                Text(label.uppercased()).font(.system(size: 14, weight: .semibold)).tracking(2.2).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    /// only things that need attention, like the clock's chips
    private var attention: [Note] {
        var out: [Note] = []
        let bad: Set<String> = ["unknown", "unavailable", "none", ""]
        if ha.state("input_boolean.iphone_alerts")?.state == "on", let n = ha.state("todo.missed_calls")?.number?.whole, n > 0 {
            out.append(Note(text: n == 1 ? "1 missed call" : "\(n) missed calls", red: true))
        }
        let f = ha.state("sensor.xiaomi_lite_c0ac_device_fault")?.state ?? ""
        if !bad.contains(f.lowercased()) && !["no faults", "no fault"].contains(f.lowercased()) { out.append(Note(text: "Dehumidifier: \(f)", red: true)) }
        let q = ha.state("sensor.vital_100s_series_air_quality")?.state ?? ""
        if !bad.contains(q.lowercased()) && !["excellent", "good"].contains(q.lowercased()) { out.append(Note(text: "Air \(q.lowercased())", red: false)) }
        if let l = ha.state("sensor.vital_100s_series_filter_lifetime")?.number?.whole, l <= 10 { out.append(Note(text: "Purifier filter \(l)%", red: false)) }
        if let l = ha.state("sensor.air_conditioner_filter_remaining_life")?.number?.whole, l <= 10 { out.append(Note(text: "AC filter \(l)%", red: false)) }
        return out
    }

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }

    static func weatherSymbol(_ s: String) -> String {
        switch s {
        case "clear-night": return "moon.stars.fill"
        case "sunny": return "sun.max.fill"
        case "partlycloudy": return "cloud.sun.fill"
        case "cloudy": return "cloud.fill"
        case "fog": return "cloud.fog.fill"
        case "rainy": return "cloud.rain.fill"
        case "pouring": return "cloud.heavyrain.fill"
        case "lightning", "lightning-rainy": return "cloud.bolt.rain.fill"
        case "snowy", "snowy-rainy": return "cloud.snow.fill"
        case "windy", "windy-variant": return "wind"
        case "hail": return "cloud.hail.fill"
        default: return "cloud.fill"
        }
    }
}
