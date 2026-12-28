import SwiftUI

/// A song's timed lyrics as the screen shows them: sung lines, and the breaks between them.
struct SongLyrics: Equatable {
    struct Word: Equatable { let start: Double, end: Double, text: String }
    enum Kind: Equatable { case sung, rest, over }
    struct Line: Equatable, Identifiable {
        let id: Int
        /// when it takes the stage, and when its singing (or the break) ends
        let start: Double, end: Double
        let text: String, words: [Word], kind: Kind
    }
    let lines: [Line]
    /// the words have times: a line fills in as it's sung
    let words: Bool

    /// a gap shorter than this is a breath, not a break: the sung line stays
    static let breakAtLeast = 4.0, settle = 0.8

    init(lines: [Line], words: Bool) { self.lines = lines; self.words = words }

    /// from Home Assistant (lyrics.py): {"words": bool, "lines": [{s, e, t, w: [[start, end, text]]}]}. Breaks become
    /// lines of their own (the dots), and after the last line there's nothing.
    init?(_ o: Any?) {
        guard let o = o as? [String: Any], let raw = o["lines"] as? [[String: Any]] else { return nil }
        let num = { (v: Any?) -> Double? in (v as? NSNumber)?.doubleValue }
        var out: [Line] = [], sungTo = 0.0
        func add(_ s: Double, _ e: Double, _ t: String = "", _ w: [Word] = [], kind k: Kind) {
            out.append(Line(id: out.count, start: s, end: max(s, e), text: t, words: w, kind: k))
        }
        for l in raw {
            guard let s = num(l["s"]), let t = l["t"] as? String, !t.isEmpty else { continue }
            let e = num(l["e"]) ?? s
            if s - sungTo >= Self.breakAtLeast { add(out.isEmpty ? 0 : sungTo + Self.settle, s, kind: .rest) }
            let ws = (l["w"] as? [[Any]] ?? []).compactMap { w -> Word? in
                guard w.count == 3, let a = num(w[0]), let b = num(w[1]), let x = w[2] as? String else { return nil }
                return Word(start: a, end: b, text: x)
            }
            add(s, e, t, ws, kind: .sung)
            sungTo = max(sungTo, e)
        }
        guard out.contains(where: { $0.kind == .sung }) else { return nil }
        add(sungTo + 1.5, sungTo + 1.5, kind: .over)
        self.init(lines: out, words: o["words"] as? Bool ?? false)
    }

    /// the line on stage at `t`: -1 before the first
    func at(_ t: Double) -> Int {
        var lo = 0, hi = lines.count - 1, r = -1
        while lo <= hi { let m = (lo + hi) / 2; if lines[m].start <= t { r = m; lo = m + 1 } else { hi = m - 1 } }
        return r
    }

    /// a line starts moving up this long before its first word, so it's in place when the singing starts
    static let lead = 0.35

    /// where the column is at `t`, as one number: 3 = line 3 on stage, 2.4 = on the way there from line 2. Worked out from
    /// the song's position alone, so a seek, a late start or a skipped frame can't leave it in between.
    func stage(_ t: Double, still: Bool = false) -> Double {
        let i = at(t + Self.lead)
        guard i >= 0 else { return -1 }
        let since = t + Self.lead - lines[i].start
        // critically damped, about half a second; quicker when lines come faster than that
        let room = i + 1 < lines.count ? lines[i + 1].start - lines[i].start : 9
        let w = max(12, 7 / max(0.1, room)) * since
        return still || w > 9 ? Double(i) : Double(i) - (1 + w) * exp(-w)
    }

    /// how far a word has been sung, 0...1
    static func sung(_ start: Double, _ end: Double, at t: Double) -> Double {
        t >= end ? 1 : t <= start ? 0 : (t - start) / max(0.001, end - start)
    }
}

/// The song's position for the lyrics. Home Assistant's is in whole seconds - far too coarse for words - so for Spotify
/// it's read exactly (haven/spotify_now) and runs on by itself. A small correction glides in; it never runs backwards.
struct LyricClock {
    private(set) var running = false
    /// from Spotify itself, not Home Assistant's whole seconds
    private(set) var exact = false
    private var pos = 0.0, since = 0.0, off = 0.0, offSince = 0.0

    func at(_ t: Double) -> Double {
        guard running else { return pos }
        return pos + (t - since) + off * exp(-(t - offSince) * 0.8)
    }

    mutating func set(_ p: Double, now: Double, running r: Bool, exact x: Bool) {
        let d = at(now) - p
        // (0.8 a second of at most 1.2 s: the glide is always slower than the song)
        off = r && running && exact && abs(d) < 1.2 ? d : 0
        offSince = now
        pos = p; since = now; running = r; exact = x
    }

    /// paused or playing again: it holds, or goes on, from where it is
    mutating func run(_ r: Bool, now: Double) {
        guard r != running else { return }
        pos = at(now); since = now; off = 0; running = r
    }
}

/// Finds the lyrics for the song playing and keeps their clock. Only for music, only while the aerials show.
@MainActor
final class LyricsModel: ObservableObject {
    @Published private(set) var lyrics: SongLyrics?
    @Published private(set) var paused = false
    /// the words are on screen, so the song's title makes room for them. While the next song's are being looked up it stays
    /// as it was: a long title doesn't go wide and narrow again between two songs with lyrics
    @Published private(set) var beside = false
    private(set) var clock = LyricClock()
    /// the aerials are on screen
    var wanted: () -> Bool = { false }

    static let toggle = "input_boolean.haven_lyrics"
    private let ha: HAConnection
    private var timer: Timer?
    private var song = "", songAt = 0.0
    /// Home Assistant's last report that was looked at: an old one says nothing about a seek since
    private var heard: Date?
    private var looked = false, looking = false, lookAt = 0.0
    private var fixing = false, fixAt = -99.0, fixAgain = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(ha: HAConnection) {
        self.ha = ha
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
    }

    /// back in front: whatever the clock said may be long past
    func refresh() { fixAt = -99; clock = LyricClock(); tick() }

    /// a song: Spotify's tracks (not its podcasts), and whatever else calls itself music and names an album
    static func isMusic(_ np: NowPlaying, _ e: EntityState) -> Bool {
        guard np.hasTime, !np.title.isEmpty, !e.first("media_artist").isEmpty else { return false }
        if np.spotify { return !np.contentID.contains(":episode:") && !np.contentID.contains(":show:") }
        return e.first("media_content_type") == "music" && !e.first("media_album_name").isEmpty
    }

    private func clear() {
        if lyrics != nil { withAnimation(Theme.enter) { lyrics = nil } }
        if beside { beside = false }
        song = ""
    }

    private func tick() {
        guard ha.status == .connected else { return }                      // (a short drop: the lyrics go on by their own clock)
        guard ha.state(Self.toggle)?.state != "off", let np = NowPlaying.pick(ha), let e = ha.state(np.entity), Self.isMusic(np, e) else { return clear() }
        guard wanted() else { return }
        let t = now, artist = e.first("media_artist"), album = e.first("media_album_name"), length = np.duration ?? 0
        let key = [np.entity, np.contentID, np.title, artist].joined(separator: "|")
        if key != song {
            if lyrics != nil { withAnimation(Theme.enter) { lyrics = nil } }
            song = key; songAt = t; looked = false; lookAt = 0; fixAt = -99; fixAgain = 0; heard = nil
            clock = LyricClock()
        }
        // the clock: Home Assistant's word at first and when it's plainly somewhere else (a seek), Spotify's own as soon as it answers
        let said = np.elapsed(at: Date()) + (np.spotify ? 0.5 : 0)          // (whole seconds, cut off: half a second more on average)
        let news = np.updatedAt != heard
        heard = np.updatedAt
        if !clock.exact || news && !np.paused && abs(clock.at(t) - said) > 2.5 {
            clock.set(said, now: t, running: !np.paused, exact: false); fixAt = min(fixAt, t - 60)
        }
        if np.paused == clock.running { clock.run(!np.paused, now: t); fixAt = -99 }
        if paused != np.paused { paused = np.paused }
        if np.spotify, !fixing, t >= fixAgain, !np.paused {
            // soon after a song starts, every half minute, and when the song must be over but Home Assistant hasn't noticed
            let over = clock.at(t) > length + 0.4
            if t - fixAt > 30 || over { fix(key, id: np.contentID.components(separatedBy: ":").last ?? "") }
        }
        // the words: not while someone skips through songs
        if !looked, !looking, t - songAt > 0.4, t >= lookAt { look(key, np.title, artist, album, length) }
    }

    private func fix(_ key: String, id: String) {
        fixing = true; fixAgain = now + 3
        Task {
            defer { fixing = false }
            guard let r = try? await ha.command(["type": "haven/spotify_now"]) as? [String: Any], song == key,
                  r["id"] as? String == id, let pos = (r["pos"] as? NSNumber)?.doubleValue else { return }      // (another song: Home Assistant is told, and will say so)
            let age = (r["age"] as? NSNumber)?.doubleValue ?? 0, playing = r["playing"] as? Bool ?? true, t = now
            clock.set(pos + (playing ? age : 0), now: t, running: playing, exact: true)
            fixAt = t
        }
    }

    private func look(_ key: String, _ title: String, _ artist: String, _ album: String, _ length: Double) {
        looking = true
        Task {
            defer { looking = false }
            do {
                let r = try await ha.command(["type": "haven/lyrics", "title": title, "artist": artist, "album": album, "duration": length], timeout: 40)
                guard song == key else { return }
                looked = true
                let l = SongLyrics(r)
                // the log says whether there were lyrics, not what they are
                Log.shared.add("lyrics: \(l.map { "\($0.lines.filter { $0.kind == .sung }.count) lines, \($0.words ? "word by word" : "line by line")" } ?? "none for this song")")
                withAnimation(Theme.enter) { lyrics = l }
                if beside != (l != nil) { beside = l != nil }
            } catch {
                guard song == key else { return }
                if beside { beside = false }
                lookAt = now + 61                                          // (Home Assistant asks LRCLIB again after a minute)
                Log.shared.add("lyrics: couldn't look them up - \(error.localizedDescription)", level: .warning)
            }
        }
    }
}

// MARK: - on screen

/// a word's time, carried by its letters
struct SungTime: TextAttribute { let start: Double, end: Double }

/// Draws a line as far as it's been sung: a soft lit edge crosses each word in the time it takes to sing it (from the
/// right in Arabic); a word too quick for that to read fades in. Works on the letters as laid out, over as many rows as
/// the line takes.
struct SungText: TextRenderer {
    var pos: Double
    /// 0 waiting its turn, 1 on stage
    var stage: Double
    static let sweepAtLeast = 0.16, waiting = 0.42, unsung = 0.38
    var displayPadding: EdgeInsets { EdgeInsets(top: 22, leading: 22, bottom: 22, trailing: 22) }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        var dim = ctx
        dim.opacity = Self.waiting + (Self.unsung - Self.waiting) * stage
        for row in layout { for run in row { dim.draw(run) } }
        guard stage > 0.01 else { return }
        var lit = ctx
        lit.opacity = 0.97 * stage
        lit.addFilter(.shadow(color: .white.opacity(0.32), radius: 11))
        lit.drawLayer { l in
            for row in layout {
                for run in row {
                    guard let w = run[SungTime.self] else { l.draw(run); continue }          // no word times: lit whole
                    let p = SongLyrics.sung(w.start, w.end, at: pos)
                    if p <= 0 { continue }
                    if p >= 1 { l.draw(run); continue }
                    var one = l
                    if w.end - w.start < Self.sweepAtLeast { one.opacity = 1 - pow(1 - p, 3); one.draw(run); continue }
                    let r = run.typographicBounds.rect, soft = min(r.width * 0.6, 30) + 2, edge = (r.width + soft) * p
                    let rtl = run.layoutDirection == .rightToLeft
                    let from = rtl ? r.maxX - edge + soft : r.minX + edge - soft, to = rtl ? r.maxX - edge : r.minX + edge
                    one.clipToLayer { m in
                        m.fill(Path(r.insetBy(dx: -3, dy: -10)),
                               with: .linearGradient(Gradient(colors: [.white, .clear]), startPoint: CGPoint(x: from, y: 0), endPoint: CGPoint(x: to, y: 0)))
                    }
                    one.draw(run)
                }
            }
        }
    }
}

/// Where the lines stand. The one on stage has its feet on the floor (a longer one grows upwards), the next hangs just
/// under it, the sung one is above. On the way every line moves straight from its place in one arrangement to its place
/// in the next, so they can't run into each other, however many rows each has.
struct LyricColumn: Layout {
    let stage: Double
    static let gap: CGFloat = 12, nextScale: CGFloat = 0.68
    struct Place: LayoutValueKey { static let defaultValue = 0 }

    /// the top of line `j` over the floor while line `k` is on stage
    static func top(_ j: Int, on k: Int, height h: (Int) -> CGFloat, scale: CGFloat = nextScale) -> CGFloat {
        switch j - k {
        case ..<0: return -h(k) - gap - h(j)
        case 0: return -h(j)
        case 1: return gap
        default: return gap + h(k + 1) * scale + gap * 0.75
        }
    }
    static func top(_ j: Int, at stage: Double, height h: (Int) -> CGFloat) -> CGFloat {
        let k = Int(stage.rounded(.down)), f = stage - Double(k), a = top(j, on: k, height: h)
        return f == 0 ? a : a + (top(j, on: k + 1, height: h) - a) * f
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize { proposal.replacingUnspecifiedDimensions() }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        let fit = ProposedViewSize(width: b.width, height: nil)
        var tall: [Int: CGFloat] = [:]
        for v in subviews { tall[v[Place.self]] = v.sizeThatFits(fit).height }
        for v in subviews {
            v.place(at: CGPoint(x: b.midX, y: b.maxY + Self.top(v[Place.self], at: stage) { tall[$0] ?? 42 }), anchor: .top, proposal: fit)
        }
    }
}

/// One line at its place in the column. `rank`: 0 on stage, 1 next, 2 after that, below 0 sung and leaving. Every line is
/// laid out the same wherever it is (so it wraps the same) and only drawn smaller while it waits.
struct LyricLine: View, Equatable {
    let line: SongLyrics.Line
    let words: Bool
    let rank: Double
    /// only what this line can show of it, so a line that isn't changing isn't drawn again
    let pos: Double
    static let size: CGFloat = 34

    private var text: Text {
        guard words, !line.words.isEmpty else { return Text(verbatim: line.text) }
        return line.words.reduce(Text(verbatim: "")) { $0 + Text(verbatim: $1.text).customAttribute(SungTime(start: $1.start, end: $1.end)) }
    }

    var body: some View {
        let r = rank
        let alpha = r < 0 ? max(0, 1 + r * 1.35) : r <= 1 ? 1 : max(0, 2 - r)
        Group {
            if line.kind == .rest {
                RestDots(p: SongLyrics.sung(line.start, line.end, at: pos), breath: pos).opacity(r > 0 ? max(0, 1 - r) : 1)
            } else {
                text.font(.system(size: Self.size, weight: .semibold)).tracking(-0.3).lineSpacing(3)
                    .foregroundStyle(.white).multilineTextAlignment(.center).lineLimit(3)
                    .textRenderer(SungText(pos: pos, stage: r < 0 ? 1 : max(0, 1 - r)))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .opacity(alpha)
        .scaleEffect(r <= 0 ? 1 : 1 - (1 - LyricColumn.nextScale) * CGFloat(min(1, r)), anchor: .top)
    }
}

/// a break in the singing: three dots that fill one after the other as it passes, breathing gently
private struct RestDots: View {
    let p: Double, breath: Double
    var body: some View {
        HStack(spacing: 13) {
            ForEach(0..<3, id: \.self) { i in
                let f = min(1, max(0, p * 3 - Double(i)))
                Circle().fill(.white.opacity(0.3 + 0.62 * f)).frame(width: 11, height: 11)
                    .scaleEffect(1 + 0.16 * sin(breath * 2.6 - Double(i) * 0.7))
            }
        }
        .frame(height: 41)
    }
}

/// The song's words, bottom center between the clock and the player: the line being sung, filling in, and the next one
/// small under it. Nothing at all for a song without lyrics.
struct LyricsView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var model: LyricsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if let l = model.lyrics {
                TimelineView(.animation(minimumInterval: nil, paused: model.paused || app.resting || app.still)) { _ in
                    column(l, model.clock.at(ProcessInfo.processInfo.systemUptime))
                }
                .id(app.nudge)                                    // (the screen can't animate: looked at anew every second)
                .opacity(model.paused ? 0.45 : 1)
                .animation(Theme.swap, value: model.paused)
                .transition(.pop(.bottom))
            }
        }
        .frame(width: 600, height: 130, alignment: .bottom)
        .accessibilityHidden(true)
    }

    private func column(_ l: SongLyrics, _ t: Double) -> some View {
        let s = l.stage(t, still: reduceMotion || app.still), first = max(0, Int(s.rounded(.up)) - 1)
        return LyricColumn(stage: s) {
            ForEach(l.lines[min(first, l.lines.count)..<min(l.lines.count, first + 4)]) { x in
                let rank = Double(x.id) - s
                if x.kind != .over, rank > -1, rank < 2 {
                    LyricLine(line: x, words: l.words, rank: rank,
                              pos: x.kind == .rest ? t : x.words.isEmpty ? 0 : min(x.words.last!.end, max(x.words[0].start, t)))
                        .equatable()
                        .layoutValue(key: LyricColumn.Place.self, value: x.id)
                }
            }
        }
    }
}
