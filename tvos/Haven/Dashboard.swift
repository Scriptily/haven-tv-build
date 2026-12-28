import Combine
import SwiftUI
import UIKit

// MARK: - the layout, from Home Assistant

/// The "Apple TV" dashboard (url apple-tv) as Home Assistant stores it - edited there (sidebar -> Apple TV), drawn
/// natively here: headings, tiles, the thermostat, the media hub, the weather forecast, the missed-calls list. It's
/// read again whenever it's saved in Home Assistant (lovelace_updated) and every 10 minutes.
@MainActor
final class DashboardModel: ObservableObject {
    /// a tap action that runs something of its own (perform-action), instead of the entity's usual one
    struct Perform: Hashable { let domain: String, service: String, data: String, target: String }          // (data, target: JSON)
    struct Tile: Hashable {
        let entity: String, name: String?, icon: String?, color: String?, hideState: Bool, action: String?, features: [String]
        var perform: Perform? = nil
        /// asked before it runs (tap_action's confirmation)
        var confirm: String? = nil
        /// the same entity's 2nd, 3rd... tile on the page: each needs a focus of its own
        var copy = 0
        var focusID: String { copy == 0 ? entity : "\(entity)#\(copy)" }
    }
    struct MediaEntry: Hashable {
        let entity: String, name: String?, icon: String?, options: [String], toggles: [String]
    }
    enum Card: Hashable {
        case tile(Tile)
        case thermostat(String, name: String?)
        case media([MediaEntry])
        case weather(String)
        case todo(entity: String, title: String?)
    }
    struct Shown: Hashable { let card: Card; let visibleWhen: [Condition] }
    indirect enum Condition: Hashable {
        case state(String, any: [String]), notState(String, any: [String]), above(String, String), below(String, String)
        case all([Condition]), any([Condition]), none([Condition])
        var entities: [String] {
            switch self {
            case .state(let e, _), .notState(let e, _): return [e]
            case .above(let e, let x), .below(let e, let x): return x.contains(".") && Double(x) == nil ? [e, x] : [e]      // (the limit may be an entity)
            case .all(let c), .any(let c), .none(let c): return c.flatMap(\.entities)
            }
        }
    }
    struct Section: Identifiable, Hashable { let id: Int; let title: String?; let icon: String?; let cards: [Shown] }

    static let path = "apple-tv"
    @Published private(set) var sections: [Section] = []
    /// the PC asks to see a section (tv.py dashshots): its index in the list, scrolled to the top
    @Published var scrollTarget: Int?
    @Published private(set) var problem: String?
    /// which cards show right now, by their conditions (missed calls only while there are some) - followed live
    @Published private(set) var showing: [Bool] = []
    private let ha: HAConnection
    private var loading = false
    private var watched: EntityGroup?
    private var watching: AnyCancellable?

    init(ha: HAConnection) {
        self.ha = ha
        ha.onConnected.append { [weak self] in
            guard let self else { return }
            Task { await self.load() }
            self.ha.subscribe(["type": "subscribe_events", "event_type": "lovelace_updated"]) { [weak self] ev in
                let p = (ev["data"] as? [String: Any])?["url_path"] as? String
                if p == nil || p == Self.path { Task { await self?.load() } }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in Task { @MainActor in await self?.load() } }
    }

    func load() async {
        guard !loading, ha.status == .connected else { return }
        loading = true
        defer { loading = false }
        do {
            let cfg = try await ha.command(["type": "lovelace/config", "url_path": Self.path]) as? [String: Any] ?? [:]
            let out = Self.sections(cfg)
            if out != sections { sections = out; follow(); Log.shared.add("dashboard: \(out.count) sections, \(out.reduce(0) { $0 + $1.cards.count }) cards") }
            problem = nil
        } catch {
            problem = "The Apple TV dashboard couldn't be read: \(error.localizedDescription)"
            Log.shared.add("dashboard: \(error.localizedDescription)", level: .warning)
            // nothing on screen yet: soon again (with tiles up, the 10 minute round is soon enough)
            if sections.isEmpty { Task { try? await Task.sleep(for: .seconds(10)); await self.load() } }
        }
    }

    /// watch what the cards' conditions depend on - only those, not every state change in Home Assistant
    private func follow() {
        let ids = Set(sections.flatMap(\.cards).flatMap(\.visibleWhen).flatMap(\.entities))
        let g = EntityGroup(ids.map { ha.box($0) })
        watched = g
        // (objectWillChange comes just before the change: look a moment later)
        watching = g.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.recount() } }
        recount()
    }
    private func recount() {
        let now = sections.flatMap(\.cards).map(visible)
        if now != showing { showing = now }
    }

    /// The first view's sections. A heading starts a new one (a section may have several); stacks, grids and conditional
    /// cards are opened up; what a card or its section is shown for goes with each card.
    static func sections(_ cfg: [String: Any]) -> [Section] {
        let view = (cfg["views"] as? [[String: Any]])?.first ?? [:]
        let list = (view["sections"] as? [[String: Any]]) ?? [["cards": view["cards"] ?? []]]
        var out: [Section] = [], seen: [String: Int] = [:]
        for s in list {
            var title: String?, icon: String?, cards: [Shown] = []
            func close() {
                if !cards.isEmpty { out.append(Section(id: out.count, title: title, icon: icon, cards: cards)) }
                cards = []; title = nil; icon = nil
            }
            for (c, when) in flat(s["cards"] as? [[String: Any]] ?? [], conditions(s["visibility"])) {
                if c["type"] as? String == "heading" {
                    close()
                    title = (c["heading"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    icon = (c["icon"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    continue
                }
                guard var card = parse(c) else { continue }
                if case .tile(var t) = card { t.copy = seen[t.entity, default: 0]; seen[t.entity] = t.copy + 1; card = .tile(t) }
                cards.append(Shown(card: card, visibleWhen: when))
            }
            close()
        }
        return out
    }

    private static func flat(_ cards: [[String: Any]], _ outer: [Condition]) -> [([String: Any], [Condition])] {
        cards.flatMap { c -> [([String: Any], [Condition])] in
            let when = outer + conditions(c["visibility"])
            switch c["type"] as? String ?? "" {
            case "vertical-stack", "horizontal-stack", "grid": return flat(c["cards"] as? [[String: Any]] ?? [], when)
            case "conditional": return flat([c["card"] as? [String: Any] ?? [:]], when + conditions(c["conditions"]))
            case "entities", "glance":
                let rows = (c["entities"] as? [Any] ?? []).compactMap { r -> [String: Any]? in
                    var d = r as? [String: Any] ?? ["entity": r as? String ?? ""]
                    guard let e = d["entity"] as? String, !e.isEmpty else { return nil }
                    d["type"] = "tile"
                    return d
                }
                let head: [[String: Any]] = (c["title"] as? String).map { [["type": "heading", "heading": $0]] } ?? []
                return (head + rows).map { ($0, when) }
            default: return [(c, when)]
            }
        }
    }

    private static func json(_ v: Any?) -> String {
        guard let v = v as? [String: Any], !v.isEmpty, let d = try? JSONSerialization.data(withJSONObject: v, options: .sortedKeys) else { return "" }
        return String(data: d, encoding: .utf8) ?? ""
    }

    private static func parse(_ c: [String: Any]) -> Card? {
        let e = c["entity"] as? String ?? ""
        switch c["type"] as? String ?? "" {
        case "tile", "button", "entity", "sensor", "gauge", "light", "humidifier":
            guard !e.isEmpty else { return nil }
            let tap = c["tap_action"] as? [String: Any] ?? [:]
            var t = Tile(entity: e, name: c["name"] as? String, icon: c["icon"] as? String, color: c["color"] as? String,
                         hideState: c["hide_state"] as? Bool ?? false, action: tap["action"] as? String,
                         features: (c["features"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String })
            if ["perform-action", "call-service"].contains(t.action ?? ""), let s = (tap["perform_action"] ?? tap["service"]) as? String {
                let p = s.split(separator: ".", maxSplits: 1).map(String.init)
                if p.count == 2 { t.perform = Perform(domain: p[0], service: p[1], data: json(tap["data"] ?? tap["service_data"]), target: json(tap["target"])) }
            }
            if let q = tap["confirmation"] as? [String: Any] { t.confirm = q["text"] as? String ?? "" } else if tap["confirmation"] as? Bool == true { t.confirm = "" }
            return .tile(t)
        case "media-control": return e.isEmpty ? nil : .media([MediaEntry(entity: e, name: c["name"] as? String, icon: nil, options: [], toggles: [])])
        case "thermostat": return .thermostat(e, name: c["name"] as? String)
        case "weather-forecast": return .weather(e)
        case "todo-list": return .todo(entity: e, title: c["title"] as? String)
        case "custom:media-hub-card":
            let list = (c["entities"] as? [[String: Any]] ?? []).compactMap { m -> MediaEntry? in
                guard let id = m["entity"] as? String else { return nil }
                return MediaEntry(entity: id, name: m["name"] as? String, icon: m["icon"] as? String,
                                  options: (m["options"] as? [[String: Any]] ?? []).compactMap { $0["entity"] as? String },
                                  toggles: (m["toggles"] as? [[String: Any]] ?? []).compactMap { $0["entity"] as? String })
            }
            return list.isEmpty ? nil : .media(list)
        default: return nil                 // clock (the top bar has one), anything unknown
        }
    }

    /// (conditions on the screen's size, the user or the time aren't about this TV: those count as met)
    static func conditions(_ v: Any?) -> [Condition] {
        (v as? [[String: Any]] ?? []).flatMap { d -> [Condition] in
            switch d["condition"] as? String ?? "" {
            case "and": return [.all(conditions(d["conditions"]))]
            case "or": return [.any(conditions(d["conditions"]))]
            case "not": return [.none(conditions(d["conditions"]))]
            default: break
            }
            guard let e = d["entity"] as? String else { return [] }
            let words = { (k: String) -> [String]? in (d[k] as? [Any])?.map { "\($0)" } ?? d[k].map { ["\($0)"] } }
            var out: [Condition] = []
            if let s = words("state") { out.append(.state(e, any: s)) }
            if let s = words("state_not") { out.append(.notState(e, any: s)) }
            if let x = d["above"] { out.append(.above(e, "\(x)")) }
            if let x = d["below"] { out.append(.below(e, "\(x)")) }
            return out
        }
    }

    static func met(_ c: Condition, _ state: (String) -> String?) -> Bool {
        func limit(_ x: String) -> Double? { Double(x) ?? state(x).flatMap(Double.init) }
        switch c {
        case .state(let e, let any): return any.contains(state(e) ?? "unavailable")
        case .notState(let e, let any): return !any.contains(state(e) ?? "unavailable")
        case .above(let e, let x): if let n = state(e).flatMap(Double.init), let m = limit(x) { return n > m }; return false
        case .below(let e, let x): if let n = state(e).flatMap(Double.init), let m = limit(x) { return n < m }; return false
        case .all(let l): return l.allSatisfy { met($0, state) }
        case .any(let l): return l.contains { met($0, state) }
        case .none(let l): return !l.contains { met($0, state) }
        }
    }
    func visible(_ s: Shown) -> Bool { s.visibleWhen.allSatisfy { Self.met($0) { ha.state($0)?.state } } }
}

// MARK: - the screen

/// The dashboard's focus: tvOS had nowhere to put it when the aerials (whose button had it) handed over, so every press
/// went nowhere (2026-11-05 12:24: woken, then 3 min without one registered press). Now the first tile is the default and
/// the focus is put back there whenever the dashboard comes up.
private struct HavenFocusNSKey: EnvironmentKey { static let defaultValue: Namespace.ID? = nil }
private struct HavenFirstTileKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    var havenFocusNS: Namespace.ID? { get { self[HavenFocusNSKey.self] } set { self[HavenFocusNSKey.self] = newValue } }
    var havenFirstTile: String? { get { self[HavenFirstTileKey.self] } set { self[HavenFirstTileKey.self] = newValue } }
}
struct DefaultFocusHere: ViewModifier {
    let on: Bool
    @Environment(\.havenFocusNS) private var ns
    func body(content: Content) -> some View {
        if let ns { content.prefersDefaultFocus(on, in: ns) } else { content }
    }
}

/// the dashboard's focus, handed to every tile (and "Home") through the environment - nil in the screenshot renderer
private struct HavenTileFocusKey: EnvironmentKey { static let defaultValue: FocusState<String?>.Binding? = nil }
extension EnvironmentValues {
    var havenTileFocus: FocusState<String?>.Binding? { get { self[HavenTileFocusKey.self] } set { self[HavenTileFocusKey.self] = newValue } }
}
struct TileFocus: ViewModifier {
    let id: String
    @Environment(\.havenTileFocus) private var focus
    func body(content: Content) -> some View {
        if let focus {
            content.focused(focus, equals: id).environment(\.havenFocused, focus.wrappedValue == id).accessibilityIdentifier(id)
        } else {
            content.accessibilityIdentifier(id)
        }
    }
}

struct DashboardScreen: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var dash: DashboardModel
    /// in: the page grows its last 3% as it fades over the aerials (the backdrop doesn't, so no edge shows)
    let shown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: String?
    @State private var lastFocus: String?
    @State private var anchorOn = true
    @State private var scrollY = 0

    /// the first row of tiles (the first 4 of the first section that starts with tiles): focus there = the page's top
    private var firstRow: Set<String> {
        for s in dash.sections {
            let tiles = s.cards.filter { dash.visible($0) }.compactMap { c -> String? in if case .tile(let t) = c.card { return t.focusID } else { return nil } }
            if !tiles.isEmpty { return Set(tiles.prefix(4)) }
        }
        return []
    }
    /// The first tile of the first section that starts with tiles; a page without any: its first card. (It gave up at the
    /// first section that starts with something else: with missed calls on top, nothing got the focus on opening.)
    private var firstTile: String? {
        var card: String?
        for s in dash.sections {
            guard let c = s.cards.first(where: { dash.visible($0) }) else { continue }
            switch c.card {
            case .tile(let t): return t.focusID
            case .thermostat(let e, _): card = card ?? "thermostat:\(e)"
            case .weather(let e): card = card ?? "weather:\(e)"
            case .media(let m): card = card ?? m.first.map { "media:\($0.entity)" }
            case .todo: break
            }
        }
        return card
    }
    private func focusFirst() {
        guard model.screen == .dashboard else { return }
        anchorOn = true                                  // the invisible anchor, in case nothing has the focus
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            focus = lastFocus ?? firstTile ?? "__home"   // where you were, else the first tile (the anchor makes it take)
        }
        // and again until a tile really has it: back from the background, tvOS sometimes put it on the anchor ("Home"
        // looked selected, 2026-11-10) - or that control is gone (a to-do done...): the first tile
        for t in [0.25, 0.7, 1.2, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { offAnchor() }
        }
    }
    /// the focus is on the anchor (or nowhere) while there are tiles: on to where you were
    private func offAnchor() {
        guard model.screen == .dashboard, focus == nil || focus == "__home", let to = lastFocus ?? firstTile else { return }
        Log.shared.add("focus: off the anchor, to \(to)")
        focus = to
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard model.screen == .dashboard, focus == nil || focus == "__home" else { return }
            focus = firstTile
            model.refocus()                              // (after the screen was rebuilt, asking alone did nothing)
        }
    }

    var body: some View {
        ZStack {
            Theme.backdrop
            ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                DashboardContent(dash: dash)
            }
            .environment(\.havenTileFocus, $focus)
            .environment(\.havenAnchorOn, anchorOn)
            .defaultFocus($focus, firstTile ?? "__home")
            .onChange(of: focus) { _, f in
                // tvOS scrolls only as far as the focused tile: back on the first row, show the whole top (as on opening)
                if let f, firstRow.contains(f) { withAnimation(Theme.enter) { proxy.scrollTo("dash-top", anchor: .top) } }
            }
            .onChange(of: dash.scrollTarget) { _, i in
                guard let i, i >= 0, i < dash.sections.count else { return }
                withAnimation(Theme.soft) { proxy.scrollTo(dash.sections[i].id, anchor: .top) }
            }
            .onScrollGeometryChange(for: Int.self) { Int(($0.contentOffset.y + $0.contentInsets.top).rounded()) } action: { _, y in scrollY = y }
            .onScrollPhaseChange { _, p in if p == .idle { Log.shared.add("scroll: \(scrollY)") } }
            }
            .scaleEffect(shown || reduceMotion ? 1 : 0.97)
        }
        .onAppear { Task { await dash.load() }; focusFirst() }
        .onChange(of: focus) { _, f in
            if let f, f != "__home" { lastFocus = f; anchorOn = false }   // a tile has it: the anchor switches off
            Log.shared.add("focus: \(f ?? "nothing")")
            if f == "__home", !dash.sections.isEmpty, lastFocus != nil {   // it never stays on the anchor once there are tiles
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { offAnchor() }
            }
        }
        .onChange(of: model.screen) { _, s in if s == .dashboard { focusFirst() } }
        .onChange(of: model.focusReset) { _, _ in focusFirst() }
        .onChange(of: dash.sections.isEmpty) { _, empty in if !empty { focusFirst() } }   // the tiles just arrived
    }
}

/// the whole page: top bar + every visible section, full width
struct DashboardContent: View {
    @ObservedObject var dash: DashboardModel
    var body: some View {
        // "dash-top" is the page's real top, above the margin: scrolled to the top bar itself, the page stopped 56 points
        // short of the top - back on the first row it slid down a little after tvOS had already shown the top (build 58)
        VStack(alignment: .leading, spacing: 0) {
        Color.clear.frame(height: 0).id("dash-top")
        VStack(alignment: .leading, spacing: 64) {
            DashTopBar()
            if let p = dash.problem, dash.sections.isEmpty {
                Text(p).font(.title3).foregroundStyle(Theme.warn)
            } else if dash.sections.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            }
            ForEach(dash.sections) { s in
                let shown = s.cards.filter { dash.visible($0) }
                if !shown.isEmpty { SectionView(section: s, cards: shown.map(\.card)).id(s.id).transition(.opacity) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 90).padding(.top, 56).padding(.bottom, 120)
        }
        .animation(Theme.spring, value: dash.sections)
        .animation(Theme.spring, value: dash.showing)
    }
}

/// tvOS only picks a system button as the very first focus, and the tiles load a moment after the dashboard appears - so
/// this invisible one is there from the first frame to take it, and the dashboard moves the focus on to a tile at once.
/// It switches off as soon as a tile has the focus (you can't land on it, and .plain's white platter never shows).
private struct HavenAnchorOnKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var havenAnchorOn: Bool { get { self[HavenAnchorOnKey.self] } set { self[HavenAnchorOnKey.self] = newValue } }
}
struct FocusAnchor: View {
    @Environment(\.havenAnchorOn) private var on
    var body: some View {
        Button {} label: { Color.white.frame(width: 60, height: 50) }
            .buttonStyle(.plain).focusEffectDisabled().hoverEffectDisabled()
            .modifier(TileFocus(id: "__home"))
            .opacity(0.02)                              // invisible, but still a focus target
            .disabled(!on)
    }
}

struct DashTopBar: View {
    @EnvironmentObject var ha: HAConnection
    @EnvironmentObject var model: AppModel
    var body: some View {
        TimelineView(.everyMinute) { ctx in
            HStack(alignment: .firstTextBaseline) {
                Text("Home").font(.system(size: 54, weight: .semibold, design: .rounded)).tracking(-0.8).foregroundStyle(Theme.text)
                    .overlay(alignment: .leading) { FocusAnchor() }
                Spacer()
                if ha.away {
                    Label("Reconnecting", systemImage: "wifi.exclamationmark").font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.warn)
                        .padding(.trailing, 24).transition(.pop(.trailing))
                }
                Text(ctx.date, format: .dateTime.weekday(.wide).hour().minute())
                    .font(.system(size: 26, weight: .medium)).monospacedDigit().foregroundStyle(Theme.muted)
                    .contentTransition(.numericText())
                    .animation(.smooth(duration: 0.35), value: ctx.date.formatted(.dateTime.hour().minute()))
            }
            .animation(Theme.spring, value: ha.away)
        }
    }
}

struct SectionView: View {
    let section: DashboardModel.Section
    let cards: [DashboardModel.Card]

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            if let t = section.title {
                HStack(spacing: 14) {
                    if let i = section.icon { Image(systemName: Icons.sf(i, domain: "")).font(.system(size: 24, weight: .semibold)) }
                    Text(t.uppercased()).font(.system(size: 22, weight: .semibold)).tracking(2.4)
                }
                .foregroundStyle(Theme.muted)
            }
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                switch b {
                case .tiles(let tiles):
                    // plain rows of 4, not a LazyVGrid: SwiftUI never found a first focus inside the lazy grid (cells made on
                    // demand), so with the tiles first on the page Haven had no focus at all (build 32 vs 31-39)
                    VStack(alignment: .leading, spacing: 30) {
                        ForEach(Array(stride(from: 0, to: tiles.count, by: 4)), id: \.self) { i in
                            HStack(spacing: 30) {
                                ForEach(Array(tiles[i..<min(i + 4, tiles.count)]), id: \.self) { TileView(tile: $0).frame(maxWidth: .infinity) }
                                ForEach(0..<(4 - min(4, tiles.count - i)), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                            }
                        }
                    }
                case .wide(let c):
                    switch c {
                    case .thermostat(let e, let n): ThermostatCard(entity: e, name: n)
                    case .media(let m): MediaHub(entries: m)
                    case .weather(let e): WeatherCard(entity: e)
                    case .todo(let e, let title): TodoCard(entity: e, title: title)
                    case .tile: EmptyView()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // (no .focusSection(): tvOS never chose a first focus inside one - with every control in a section, Haven had none)
    }

    enum Block { case tiles([DashboardModel.Tile]), wide(DashboardModel.Card) }
    /// runs of tiles become a grid; the big cards get a row each
    private var blocks: [Block] {
        var out: [Block] = [], run: [DashboardModel.Tile] = []
        for c in cards {
            if case .tile(let t) = c { run.append(t); continue }
            if !run.isEmpty { out.append(.tiles(run)); run = [] }
            out.append(.wide(c))
        }
        if !run.isEmpty { out.append(.tiles(run)) }
        return out
    }
}

// MARK: - focus look (Haven's glass, lifted and lit when focused)

/// SwiftUI's isFocused doesn't reliably reach a custom ButtonStyle on tvOS, so each control tracks its own focus with
/// @FocusState and hands it down: the glass lifts on it, and the log says where the focus is ("focus: Lights On").
private struct HavenFocusedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var havenFocused: Bool { get { self[HavenFocusedKey.self] } set { self[HavenFocusedKey.self] = newValue } }
}
@MainActor enum FocusLog {
    static var last = Date.distantPast
    static func note(_ name: String) {
        guard Date().timeIntervalSince(last) > 0.5 else { return }
        last = Date()
        Log.shared.add("focus: \(name)")
    }
}
struct FocusLift: ViewModifier {
    let name: String
    @FocusState private var focused: Bool
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .focused($focused)
            .environment(\.havenFocused, focused)
            .onChange(of: focused) { _, f in if f { model.touch(); FocusLog.note(name) } }
    }
}

/// Haven's glass. Every glass control joins the dashboard's one focus binding under an id (TileFocus): the glass lifts when
/// it has the focus, and after the aerials the focus goes back to the same control (the page stays where it was). tvOS
/// never picks one of these as the very first focus - "Home" (a .plain button) takes that, then the dashboard moves it.
extension View {
    /// `lift`: how much it grows with the focus - a card as wide as the page moves as far with 2% as a tile with 6%
    func glassButton(_ id: String, radius: CGFloat = 30, tint: Color = .clear, on: Bool = false, lift: CGFloat = 1.06) -> some View {
        self.buttonStyle(GlassButton(radius: radius, tint: tint, on: on, lift: lift)).modifier(TileFocus(id: id))
    }
}
struct GlassButton: ButtonStyle {
    var radius: CGFloat = 30
    var tint: Color = .clear
    var on = false
    var lift: CGFloat = 1.06
    func makeBody(configuration: Configuration) -> some View { Chrome(configuration: configuration, radius: radius, tint: tint, on: on, lift: lift) }

    struct Chrome: View {
        let configuration: Configuration
        let radius: CGFloat, tint: Color, on: Bool, lift: CGFloat
        @Environment(\.isFocused) private var systemFocused
        @Environment(\.havenFocused) private var ownFocused
        private var focused: Bool { systemFocused || ownFocused }
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            configuration.label
                .background {
                    ZStack {
                        // a plain lighter surface: what's behind a card never changes, so frosted glass looked the same
                        // here and cost a live blur per card - 41 of them for every frame of a fade or a scroll
                        shape.fill(.white.opacity(0.055))
                        shape.fill(Color(red: 0.21, green: 0.19, blue: 0.27)).opacity(focused ? 1 : 0)
                        if on { shape.fill(RadialGradient(colors: [tint.opacity(0.32), tint.opacity(0.06)], center: .topLeading, startRadius: 0, endRadius: 520)) }
                    }
                }
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(focused ? 0.5 : 0.16), .white.opacity(0.04)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: focused ? 2 : 1))
                .clipShape(shape)
                // only the card with the focus stands off the page
                .background { shape.fill(.black.opacity(0.55)).blur(radius: 24).offset(y: 18).opacity(focused ? 1 : 0) }
                // pressed only while it also has the focus: a long press with no menu to open left isPressed stuck on
                // until the next press (2026-11-10, the AC energy tile)
                .scaleEffect(configuration.isPressed && focused ? min(1, lift * 0.97) : (focused ? lift : 1))
                .animation(.spring(response: 0.24, dampingFraction: 1), value: focused)       // used all the time: quick, no bounce
                .animation(.spring(response: 0.2, dampingFraction: 0.9), value: configuration.isPressed)
                .animation(Theme.swap, value: on)
        }
    }
}

/// a long-press menu only when there's something in it: an empty .contextMenu still took the long press, opened
/// nothing, and the tile stayed pressed in until the next press (2026-11-10, the sensor tiles)
struct MenuIfAny<Items: View>: ViewModifier {
    let any: Bool
    @ViewBuilder let items: () -> Items
    func body(content: Content) -> some View {
        if any { content.contextMenu { items() } } else { content }
    }
}

// MARK: - tiles

struct TileView: View {
    let tile: DashboardModel.Tile
    @EnvironmentObject var model: AppModel
    var body: some View { TileBody(tile: tile, ha: model.ha) }
}

/// redraws when its own entity changes - not on every state change in HA (that rebuilt a held long-press menu constantly)
struct TileBody: View {
    let tile: DashboardModel.Tile
    let ha: HAConnection
    @StateObject private var watch: EntityGroup
    @EnvironmentObject var model: AppModel
    /// a call that takes a moment: a ring runs around the icon; one that fails shakes the tile
    @State private var busy = false
    @State private var failed = false
    /// a question before it runs
    @State private var asking = false
    init(tile: DashboardModel.Tile, ha: HAConnection) {
        self.tile = tile; self.ha = ha
        _watch = StateObject(wrappedValue: EntityGroup([ha.box(tile.entity)]))
    }

    private var domain: String { String(tile.entity.split(separator: ".").first ?? "") }
    private var name: String {
        if let n = tile.name, !n.isEmpty { return n }
        let n = ha.state(tile.entity)?.name ?? ""
        return n.isEmpty ? tile.entity : n
    }

    var body: some View {
        let e = ha.state(tile.entity)
        let gone = Look.gone(e)
        let on = Look.isOn(domain: domain, state: e?.state ?? "")
        let tint = Look.color(tile.color, domain: domain, e)
        let items = menu(e)
        let state = Look.stateText(e, domain: domain)
        Button { act() } label: {
            HStack(spacing: 22) {
                ZStack {
                    Circle().fill(on ? tint.opacity(0.28) : .white.opacity(0.08))
                    Text(Image(systemName: Icons.sf(tile.icon ?? (e?.attr("icon") ?? ""), domain: domain, deviceClass: e?.attr("device_class"), state: e?.state ?? "")))   // as text: a borderless button blows up an Image
                        .font(.system(size: 28, weight: .semibold)).foregroundStyle(on ? tint : .white.opacity(0.8))
                        .contentTransition(.symbolEffect(.replace))
                }
                .frame(width: 64, height: 64)
                .overlay { if busy { BusyRing(tint: on ? tint : .white.opacity(0.7)).transition(.opacity) } }
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.system(size: 25, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(2)
                        .minimumScaleFactor(0.85).fixedSize(horizontal: false, vertical: true)
                    if !tile.hideState || gone {                 // (one that can't be used says so even when its state is hidden)
                        Text(state).font(.system(size: 21)).foregroundStyle(Theme.muted).lineLimit(1)
                            .contentTransition(domain == "sensor" ? .numericText() : .opacity)
                    }
                }
                Spacer(minLength: 0)
                if !items.isEmpty {
                    Image(systemName: "ellipsis").font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.faint)
                }
            }
            .opacity(gone ? 0.5 : 1)
            .padding(.horizontal, 24).frame(height: 116).frame(maxWidth: .infinity, alignment: .leading)
            .shake(on: failed)
        }
        .glassButton(tile.focusID, tint: tint, on: on)
        .accessibilityLabel(name).accessibilityValue(state)
        .modifier(MenuIfAny(any: !items.isEmpty) {
            ForEach(items) { m in
                Button { Log.shared.add("dashboard: \(m.service) \(m.label) \(tile.entity)"); run(Call(domain: m.domain, service: m.service, data: m.data)) } label: {
                    if m.current { Label(m.label, systemImage: "checkmark") } else { Text(m.label) }
                }
            }
        })
        .alert(question?.text ?? "Are you sure?", isPresented: $asking) {
            Button(question?.yes ?? "Continue") { model.touch(); if let c = call(domain) { run(c) } }
            Button("Cancel", role: .cancel) { model.touch() }
        }
        .onChange(of: model.screen) { _, s in if s != .dashboard { asking = false } }   // idle: the aerials, not this
        .animation(Theme.swap, value: e?.state)
        .animation(Theme.swap, value: gone)
    }

    // MARK: what it does

    private struct Call { let domain: String, service: String; var data: [String: Any] = [:]; var target: [String: Any]? = nil }

    /// what Select does: the tile's own action, a toggle, or what fits the entity (nil: nothing, it only shows something)
    private func call(_ domain: String) -> Call? {
        if let p = tile.perform { return Call(domain: p.domain, service: p.service, data: Self.dict(p.data), target: Self.dict(p.target)) }
        let st = ha.state(tile.entity)?.state ?? ""
        switch domain {
        case "script", "scene": return Call(domain: domain, service: "turn_on")
        case "button", "input_button": return Call(domain: domain, service: "press")
        case "light", "switch", "input_boolean", "fan", "humidifier", "media_player", "automation", "cover", "valve", "climate", "siren":
            return Call(domain: domain, service: "toggle")
        case "group", "remote": return Call(domain: "homeassistant", service: "toggle")
        case "water_heater": return Call(domain: domain, service: st == "off" ? "turn_on" : "turn_off")
        case "lock": return Call(domain: domain, service: st == "locked" ? "unlock" : "lock")
        case "vacuum": return Call(domain: domain, service: st == "cleaning" ? "return_to_base" : "start")
        case "lawn_mower": return Call(domain: domain, service: st == "mowing" ? "dock" : "start_mowing")
        case "timer": return Call(domain: domain, service: st == "active" ? "pause" : "start")
        case "select", "input_select": return Call(domain: domain, service: "select_next", data: ["cycle": true])
        default: return nil
        }
    }
    private static func dict(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    /// asked first: what the dashboard says to confirm, and always before a door is unlocked or opened
    private var question: (text: String, yes: String)? {
        if let q = tile.confirm { return (q.isEmpty ? "\(name): are you sure?" : q, "Continue") }
        guard tile.perform == nil, let e = ha.state(tile.entity) else { return nil }
        if domain == "lock", e.state == "locked" { return ("Unlock \(name)?", "Unlock") }
        let dc: String = e.attr("device_class") ?? ""
        if domain == "cover", e.state == "closed", ["garage", "gate", "door"].contains(dc) { return ("Open \(name)?", "Open") }
        return nil
    }

    private func act() {
        model.touch()
        guard model.pressesOK else { Log.shared.add("dashboard: the press that woke the aerials - not a tap"); return }
        guard tile.action != "none", let c = call(domain) else { return }
        if tile.perform == nil, Look.gone(ha.state(tile.entity)) {
            Log.shared.add("dashboard: \(tile.entity) isn't available")          // (Home Assistant would accept it and do nothing)
            no()
            return
        }
        if question != nil { asking = true } else { run(c) }
    }

    private func run(_ c: Call) {
        model.touch()
        Log.shared.add("dashboard: \(c.domain).\(c.service) \(tile.entity)")
        Task {
            let ring = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { withAnimation(.easeOut(duration: 0.2)) { busy = true } }
            }
            let ok = await model.act(name, c.domain, c.service, data: c.data, entity: tile.entity, target: c.target)
            ring.cancel()
            withAnimation(.easeOut(duration: 0.15)) { busy = false }
            if !ok { no() }
        }
    }
    /// a shake: that didn't work
    private func no() {
        failed = true
        Task { try? await Task.sleep(for: .milliseconds(500)); failed = false }
    }

    // MARK: the long-press menu

    private struct Item: Identifiable { let id: Int, label: String, current: Bool, domain: String, service: String, data: [String: Any] }

    private func menu(_ e: EntityState?) -> [Item] {
        guard let e, !Look.gone(e) else { return [] }
        var out: [Item] = []
        func add(_ options: [String], _ now: String?, _ service: String, _ field: String, prefix: String = "", raw: Bool = false) {
            for o in options {
                out.append(Item(id: out.count, label: prefix + (raw ? o.prefix(1).uppercased() + o.dropFirst() : ThermostatBody.pretty(o)), current: o == now, domain: domain, service: service, data: [field: o]))
            }
        }
        func percent(_ service: String, _ field: String, _ now: Int?) {
            for v in [100, 75, 50, 25] {
                out.append(Item(id: out.count, label: "\(v)%", current: now == v, domain: domain, service: service, data: [field: v]))
            }
        }
        let has = { (f: String) in tile.features.contains(f) }
        switch domain {
        case "humidifier": if has("humidifier-modes") { add(e.attr("available_modes") ?? [], e.attr("mode"), "set_mode", "mode") }
        case "fan":
            if has("fan-preset-modes") { add(e.attr("preset_modes") ?? [], e.attr("preset_mode"), "set_preset_mode", "preset_mode") }
            if has("fan-speed") { percent("set_percentage", "percentage", (e.attributes["percentage"] as? NSNumber)?.intValue) }
        case "climate":
            if has("climate-hvac-modes") { add(e.attr("hvac_modes") ?? [], e.state, "set_hvac_mode", "hvac_mode") }
            if has("climate-preset-modes") { add(e.attr("preset_modes") ?? [], e.attr("preset_mode"), "set_preset_mode", "preset_mode") }
            if has("climate-fan-modes") { add(e.attr("fan_modes") ?? [], e.attr("fan_mode"), "set_fan_mode", "fan_mode", prefix: "Fan: ") }
        case "select", "input_select": add(e.attr("options") ?? [], e.state, "select_option", "option", raw: true)
        case "light":
            if has("light-brightness") {
                percent("turn_on", "brightness_pct", (e.attributes["brightness"] as? NSNumber).map { ($0.doubleValue / 255 * 100).whole })
            }
        case "cover":
            if has("cover-open-close") {
                for (l, v) in [("Open", "open_cover"), ("Stop", "stop_cover"), ("Close", "close_cover")] {
                    out.append(Item(id: out.count, label: l, current: false, domain: domain, service: v, data: [:]))
                }
            }
        default: break
        }
        return out
    }
}

/// a quarter ring running around an icon: working on it
struct BusyRing: View {
    let tint: Color
    @State private var turn = false
    var body: some View {
        Circle().trim(from: 0, to: 0.28).stroke(tint, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
            .rotationEffect(.degrees(turn ? 360 : 0))
            .onAppear { withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { turn = true } }
    }
}

/// more behind it: the chevron leans forward when its card has the focus
struct Chevron: View {
    @Environment(\.havenFocused) private var focused
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 18, weight: .bold))
            .foregroundStyle(.white.opacity(focused ? 0.7 : 0.28)).offset(x: focused ? 5 : 0)
            .animation(.spring(response: 0.3, dampingFraction: 1), value: focused)
    }
}

/// A check that draws itself: the disc fills, then the mark runs from its short stroke into the long one; cleared, it
/// unwinds quickly.
struct DrawnCheck: View {
    let on: Bool
    var size: CGFloat = 34
    var body: some View {
        ZStack {
            Circle().strokeBorder(.white.opacity(0.3), lineWidth: 2.5).opacity(on ? 0 : 1)
            Circle().fill(Theme.good).scaleEffect(on ? 1 : 0.9).opacity(on ? 1 : 0)
            Mark().trim(from: 0, to: on ? 1 : 0)
                .stroke(.black.opacity(0.8), style: StrokeStyle(lineWidth: size * 0.1, lineCap: .round, lineJoin: .round))
                .frame(width: size * 0.44, height: size * 0.32)
                .animation(on ? .easeInOut(duration: 0.24).delay(0.1) : .easeOut(duration: 0.1), value: on)
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.16), value: on)
    }
    struct Mark: Shape {
        func path(in r: CGRect) -> Path {
            Path { p in
                p.move(to: CGPoint(x: r.minX, y: r.midY))
                p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY))
                p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            }
        }
    }
}

// MARK: - thermostat

/// Minus / plus on a target temperature: shown at once, sent once the presses stop (three quick presses = one change of
/// three steps), back to what Home Assistant says if it's never confirmed. The card and the full controls share it.
@MainActor final class TargetNudge: ObservableObject {
    @Published private(set) var pending: Double?
    private var sending: Task<Void, Never>?

    /// what there is to set: one temperature, or a range (heat / cool) that moves as one by its lower end
    static func base(_ a: [String: Any]) -> Double? {
        ((a["temperature"] as? NSNumber) ?? (a["target_temp_low"] as? NSNumber))?.doubleValue
    }
    private static func span(_ a: [String: Any]) -> Double? {
        guard !(a["temperature"] is NSNumber), let l = a["target_temp_low"] as? NSNumber, let h = a["target_temp_high"] as? NSNumber else { return nil }
        return h.doubleValue - l.doubleValue
    }
    /// "22°", "20-24°"
    func goal(_ a: [String: Any]) -> String? {
        guard let t = pending ?? Self.base(a) else { return nil }
        if let s = Self.span(a) { return "\(ThermostatBody.fmt(t))-\(ThermostatBody.fmt(t + s))°" }
        return "\(ThermostatBody.fmt(t))°"
    }

    static func next(from base: Double, dir: Double, attributes a: [String: Any]) -> Double {
        let num = { (k: String) -> Double? in (a[k] as? NSNumber)?.doubleValue }
        return min(num("max_temp") ?? 30, max(num("min_temp") ?? 16, base + dir * (num("target_temp_step") ?? 1)))
    }

    func nudge(_ dir: Double, _ a: [String: Any], entity: String, name: String, model: AppModel) {
        guard let base = pending ?? Self.base(a) else { return }
        let span = Self.span(a)
        let t = Self.next(from: base, dir: dir, attributes: a)
        pending = t
        sending?.cancel()
        sending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            Log.shared.add("climate: set_temperature \(t) \(entity)")
            let data: [String: Any] = span.map { ["target_temp_low": t, "target_temp_high": t + $0] } ?? ["temperature": t]
            let ok = await model.act(name, "climate", "set_temperature", data: data, entity: entity)
            if ok { try? await Task.sleep(for: .seconds(10)) }
            guard let self, !Task.isCancelled, self.pending == t else { return }
            self.pending = nil
        }
    }

    /// what Home Assistant reports now
    func confirm(_ t: Double?) { if let p = pending, p == t { pending = nil } }
}

struct ThermostatCard: View {
    let entity: String, name: String?              // the name the dashboard gives it, if any
    @EnvironmentObject var model: AppModel
    var body: some View { ThermostatBody(entity: entity, name: name, ha: model.ha) }
}

/// redraws when its climate entity changes - nothing else (its Mode menu stays put while open)
struct ThermostatBody: View {
    let entity: String, name: String?
    let ha: HAConnection
    @StateObject private var watch: EntityGroup
    @EnvironmentObject var model: AppModel
    @State private var open = false
    @State private var failed = false
    @StateObject private var nudge = TargetNudge()
    @Environment(\.havenTileFocus) private var tileFocus
    init(entity: String, name: String?, ha: HAConnection) {
        self.entity = entity; self.name = name; self.ha = ha
        _watch = StateObject(wrappedValue: EntityGroup([ha.box(entity)]))
    }

    var body: some View {
        let e = ha.state(entity)
        let cur: Double? = (e?.attributes["current_temperature"] as? NSNumber)?.doubleValue
        let a = e?.attributes ?? [:]
        let reported = TargetNudge.base(a)
        let target = nudge.pending ?? reported
        let mode = e?.state ?? "unavailable"
        let gone = Look.gone(e)
        let on = Look.isOn(domain: "climate", state: mode)
        // off, a new target still shows - or minus and plus would seem to do nothing
        let words = !on && nudge.pending != nil ? "\(ClimateView.status(mode, nil)) · set to \(nudge.goal(a) ?? "—")" : ClimateView.status(mode, nudge.goal(a))
        HStack(spacing: 40) {
            // the card's own control: Select opens the AC's full controls (mode, fan speed, vanes) - it used to switch the
            // AC on / off, too easy to do by accident (2026-11-10). It's also where Down lands from the left column.
            Button {
                model.touch()
                guard model.pressesOK else { return }
                if gone { failed = true; Task { try? await Task.sleep(for: .milliseconds(500)); failed = false } } else { open = true }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Text(name ?? e?.name ?? "Thermostat").font(.system(size: 25, weight: .semibold)).foregroundStyle(Theme.text)
                        Chevron()
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 18) {
                        Text(cur.map { "\(Self.fmt($0))°" } ?? "—").font(.system(size: 72, weight: .light, design: .rounded)).foregroundStyle(Theme.text)
                            .contentTransition(.numericText(value: cur ?? 0))
                        Text(words)
                            .font(.system(size: 26, weight: .medium)).foregroundStyle(on ? Look.color(nil, domain: "climate") : Theme.muted)
                            .contentTransition(.numericText(value: target ?? 0))
                    }
                    if on, let fan: String = e?.attr("fan_mode") {
                        let v: String = e?.attr("swing_mode") ?? "", h: String = e?.attr("swing_horizontal_mode") ?? ""
                        // the vane arrows as symbols: "↕" drew as a blue emoji box (2026-11-10)
                        let vT = v.isEmpty ? Text(verbatim: "") : Text("  ·  \(Image(systemName: "arrow.up.and.down")) \(Self.pretty(v))")
                        let hT = h.isEmpty ? Text(verbatim: "") : Text("  ·  \(Image(systemName: "arrow.left.and.right")) \(Self.pretty(h))")
                        Text("Fan \(Self.pretty(fan))\(vT)\(hT)")
                            .font(.system(size: 20, weight: .medium)).foregroundStyle(Theme.muted)
                            .transition(.opacity)
                    }
                }
                .opacity(gone ? 0.5 : 1)
                .padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .shake(on: failed)
                .animation(Theme.swap, value: mode)
                .animation(Theme.swap, value: target)
                .animation(Theme.swap, value: cur)
            }
            .glassButton("thermostat:\(entity)", radius: 22, tint: Look.color(nil, domain: "climate"), on: on, lift: 1.02)     // 34 - 12 inset
            .accessibilityLabel(name ?? e?.name ?? "Thermostat").accessibilityValue(words)
            // (no Mode button: it's in the full controls)
            Group {
                Button { set(-1) } label: { Image(systemName: "minus").font(.system(size: 30, weight: .bold)).frame(width: 92, height: 92) }.glassButton("thermostat-:\(entity)", radius: 46).accessibilityLabel("Cooler")
                Button { set(1) } label: { Image(systemName: "plus").font(.system(size: 30, weight: .bold)).frame(width: 92, height: 92) }.glassButton("thermostat+:\(entity)", radius: 46).accessibilityLabel("Warmer")
            }
            .foregroundStyle(Theme.text)
            .opacity(gone || target == nil ? 0.4 : 1)            // (some modes have no target)
        }
        .padding(.leading, 12).padding(.vertical, 12).padding(.trailing, 34)
        .background(RoundedRectangle(cornerRadius: 34, style: .continuous).fill(.white.opacity(0.05)))
        .onChange(of: reported) { _, t in nudge.confirm(t) }
        .havenCover($open) {
            ClimateView(entity: entity, name: name, ha: ha, close: {
                open = false
                let id = "thermostat:\(entity)"           // back on the card (tvOS would pick the nearest tile)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { tileFocus?.wrappedValue = id }
            }).withAlerts().environmentObject(model)
        }
        .onChange(of: model.screen) { _, s in if s != .dashboard { open = false } }   // idle: the aerials, not this
    }
    /// "MiddleTop1" -> "Middle Top 1", "LOW_MID" -> "Low Mid", "fan_only" -> "Fan Only"
    static func pretty(_ s: String) -> String {
        var out = ""
        let chars = Array(s.replacingOccurrences(of: "_", with: " "))
        for (i, c) in chars.enumerated() {
            if i > 0, c != " ", chars[i - 1] != " " {
                let p = chars[i - 1]
                if (c.isUppercase && p.isLowercase) || (c.isNumber && !p.isNumber) || (!c.isNumber && p.isNumber) { out.append(" ") }
            }
            out.append(c)
        }
        return out.lowercased().split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    private func set(_ dir: Double) {
        model.touch()
        guard model.pressesOK, let e = ha.state(entity), !Look.gone(e) else { return }
        nudge.nudge(dir, e.attributes, entity: entity, name: e.name, model: model)
    }
    static func fmt(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
}

// MARK: - media hub

struct MediaHub: View {
    let entries: [DashboardModel.MediaEntry]
    var body: some View {
        FadingRow(spacing: 30, inset: 26) { ForEach(entries, id: \.self) { MediaPanel(entry: $0) } }
    }
}

/// A row as wide as the page whose neighbors run on into the side margins and fade there. tvOS alone scrolls it: just far
/// enough that what has the focus is inside the row's own frame - so the frame is the page's width and the fades lie outside
/// it (with a wider frame and content margins, a focused panel stopped half in the fade). A side fades only while the
/// visible part hasn't reached that end (measured, not guessed from the focus).
struct FadingRow<Items: View>: View {
    var spacing: CGFloat = 16
    /// room above and below for what the focus lifts
    var inset: CGFloat = 14
    @ViewBuilder let items: () -> Items
    @State private var atStart = true
    @State private var atEnd = true
    private let margin: CGFloat = 90

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: spacing) { items() }.padding(.vertical, inset)
        }
        .scrollClipDisabled()
        .onScrollGeometryChange(for: [Bool].self) { g in
            [g.visibleRect.minX <= -g.contentInsets.leading + 1, g.visibleRect.maxX >= g.contentSize.width + g.contentInsets.trailing - 1]
        } action: { _, v in
            atStart = v[0]; atEnd = v[1]
        }
        // the mask itself reaches out over the margins (one the row's own size clipped every panel at the page margins)
        .mask {
            GeometryReader { geo in
                let f = (margin - 16) / max(geo.size.width, 1)          // (16: the focus makes a panel a little bigger)
                LinearGradient(stops: [.init(color: atStart ? .black : .clear, location: 0), .init(color: .black, location: f),
                                       .init(color: .black, location: 1 - f), .init(color: atEnd ? .black : .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            }
            .padding(.horizontal, -margin)
            .padding(.vertical, -60)            // the lift and shadow of the one with the focus aren't cut off above / below
        }
        .animation(.easeInOut(duration: 0.25), value: atStart)
        .animation(.easeInOut(duration: 0.25), value: atEnd)
    }
}

struct MediaPanel: View {
    let entry: DashboardModel.MediaEntry
    @EnvironmentObject var model: AppModel
    var body: some View { MediaPanelBody(entry: entry, ha: model.ha) }
}

/// redraws when the player, its option selects or its toggles change - nothing else
struct MediaPanelBody: View {
    let entry: DashboardModel.MediaEntry
    let ha: HAConnection
    @StateObject private var watch: EntityGroup
    @EnvironmentObject var model: AppModel
    init(entry: DashboardModel.MediaEntry, ha: HAConnection) {
        self.entry = entry; self.ha = ha
        _watch = StateObject(wrappedValue: EntityGroup(([entry.entity] + entry.options + entry.toggles).map { ha.box($0) }))
    }
    @State private var open = false
    @State private var failed = false
    @Environment(\.havenTileFocus) private var tileFocus

    var body: some View {
        let e = ha.state(entry.entity)
        let st = e?.state ?? "unavailable"
        let gone = Look.gone(e)
        let resting = gone || ["off", "standby"].contains(st)            // (some keep their last input or song while off)
        let title = resting ? "" : (e?.first("media_title", "app_name", "source") ?? "")
        let who = resting ? "" : (e?.first("media_artist", "media_series_title") ?? "")
        let artist = who.isEmpty && !resting ? tvModes(e) : who
        let playing = st == "playing"
        let line1 = title.isEmpty ? Look.stateText(e, domain: "media_player") : title
        let line2 = artist.isEmpty ? (title.isEmpty ? " " : Look.stateText(e, domain: "media_player")) : artist
        Button { playPause() } label: {
            HStack(spacing: 22) {
                CoverArt(picture: e?.attr("entity_picture") ?? "") {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.08))
                    Image(systemName: Icons.sf(entry.icon ?? "", domain: "media_player")).font(.system(size: 40)).foregroundStyle(.white.opacity(0.7))
                }
                .frame(width: 128, height: 128)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))        // the panel's 34 - 20 padding
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(entry.name ?? e?.name ?? entry.entity).font(.system(size: 19, weight: .semibold)).tracking(1.4).textCase(.uppercase)
                            .foregroundStyle(playing ? Look.color(nil, domain: "media_player") : Theme.muted)
                        if playing {
                            Image(systemName: "waveform").font(.system(size: 17, weight: .bold)).foregroundStyle(Look.color(nil, domain: "media_player"))
                                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: playing)
                                .transition(.scale(scale: 0.5).combined(with: .opacity))
                        }
                    }
                    ZStack(alignment: .leading) {
                        Text(line1).font(.system(size: 27, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                            .id("t-" + line1).transition(.songText)
                    }
                    ZStack(alignment: .leading) {
                        Text(line2).font(.system(size: 21)).foregroundStyle(Theme.muted).lineLimit(1)
                            .id("s-" + line2).transition(.songText)
                    }
                }
                .frame(width: 314, alignment: .leading)          // (three panels are exactly the page wide)
                .animation(Theme.swap, value: line1)
                .animation(Theme.swap, value: line2)
                .animation(Theme.enter, value: playing)
            }
            .opacity(gone ? 0.5 : 1)
            .padding(20)
            .shake(on: failed)
        }
        .glassButton("media:\(entry.entity)", radius: 34, tint: Look.color(nil, domain: "media_player"), on: playing, lift: 1.04)
        .accessibilityLabel(entry.name ?? e?.name ?? entry.entity).accessibilityValue(line2 == " " ? line1 : line1 + ", " + line2)
        .modifier(MenuIfAny(any: !gone) { menu(e) })
        .havenCover($open) {
            MediaPlayerView(entry: entry, ha: ha, close: {
                open = false
                // back on this panel (tvOS would pick the nearest tile)
                let id = "media:\(entry.entity)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { tileFocus?.wrappedValue = id }
            }).withAlerts().environmentObject(model)
        }
        .onChange(of: model.screen) { _, s in if s != .dashboard { open = false } }   // idle: the aerials, not this
    }

    @ViewBuilder private func menu(_ e: EntityState?) -> some View {
        Button { model.touch(); open = true } label: { Label("Open player", systemImage: "arrow.up.left.and.arrow.down.right") }
        // only what this player can do: Home Assistant refuses the rest
        if Player.can(e, Player.next) { Button { svc("media_next_track") } label: { Label("Next", systemImage: "forward.fill") } }
        if Player.can(e, Player.previous) { Button { svc("media_previous_track") } label: { Label("Previous", systemImage: "backward.fill") } }
        if Player.can(e, Player.volumeSet | Player.volumeStep) {
            Button { svc("volume_up") } label: { Label("Volume up", systemImage: "speaker.plus.fill") }
            Button { svc("volume_down") } label: { Label("Volume down", systemImage: "speaker.minus.fill") }
        }
        let sources = Self.unique(e?.attr("source_list") ?? [])
        if !sources.isEmpty, Player.can(e, Player.source) {
            Menu("Open / Source") {
                ForEach(sources, id: \.self) { s in Button(s) { svc("select_source", ["source": s]) } }
            }
        }
        ForEach(entry.options, id: \.self) { sel in
            let o = ha.state(sel)
            let opts: [String] = o?.attr("options") ?? []
            if !opts.isEmpty {
                Menu("\(o?.name ?? sel): \(o?.state ?? "")") {
                    ForEach(opts, id: \.self) { v in
                        Button(v) { Task { await model.act(o?.name ?? sel, "select", "select_option", data: ["option": v], entity: sel) } }
                    }
                }
            }
        }
        ForEach(entry.toggles, id: \.self) { t in
            let o = ha.state(t)
            Button { Task { await model.act(o?.name ?? t, "homeassistant", "toggle", entity: t) } } label: {
                Label("\(o?.name ?? t): \(o?.state == "on" ? "On" : "Off")", systemImage: "power")
            }
        }
        if Player.can(e, Player.turnOn | Player.turnOff) {
            Button { svc("toggle") } label: { Label(["off", "standby"].contains(e?.state ?? "") ? "Turn on" : "Turn off", systemImage: "power") }
        }
    }
    /// (two apps on an Apple TV may share a name)
    static func unique(_ l: [String]) -> [String] { var seen = Set<String>(); return l.filter { seen.insert($0).inserted } }

    /// a TV's picture + sound modes, each named: "Filmmaker picture · Cinema sound"
    private func tvModes(_ e: EntityState?) -> String {
        let pic = entry.options.first { $0.contains("picture") }.flatMap { ha.state($0)?.state }.flatMap { ["unknown", "unavailable"].contains($0) ? nil : $0 }
        let snd: String = e?.attr("sound_mode") ?? ""
        return [pic.map { "\($0) picture" }, snd.isEmpty ? nil : "\(snd) sound"].compactMap { $0 }.joined(separator: " · ")
    }

    private func playPause() {
        model.touch()
        guard model.pressesOK else { return }
        let e = ha.state(entry.entity)
        guard !Look.gone(e) else {
            failed = true
            Task { try? await Task.sleep(for: .milliseconds(500)); failed = false }
            return
        }
        let off = ["off", "standby"].contains(e?.state ?? "")
        // nothing it could play or turn on (Spotify with nothing open): its page opens instead of a "didn't go through"
        if Player.can(e, off ? Player.turnOn : Player.play | Player.pause) { svc(off ? "turn_on" : "media_play_pause") } else { open = true }
    }
    private func svc(_ s: String, _ data: [String: Any] = [:]) {
        Log.shared.add("dashboard: media_player.\(s) \(entry.entity)")
        Task { await model.act(entry.name ?? ha.state(entry.entity)?.name ?? entry.entity, "media_player", s, data: data, entity: entry.entity) }
    }
}

// MARK: - weather

struct WeatherCard: View {
    let entity: String
    @EnvironmentObject var ha: HAConnection
    @State private var days: [[String: Any]] = []
    @State private var noDays = false                    // this weather source has no forecast by day
    @State private var sub: Int?
    @State private var open = false
    @State private var failed = false
    @EnvironmentObject var model: AppModel
    @Environment(\.havenTileFocus) private var tileFocus

    var body: some View {
        let e = ha.state(entity)
        let gone = Look.gone(e)
        let t = (e?.attributes["temperature"] as? NSNumber)?.doubleValue
        let h = (e?.attributes["humidity"] as? NSNumber)?.doubleValue
        Button {
            model.touch()
            guard model.pressesOK else { return }
            if gone { failed = true; Task { try? await Task.sleep(for: .milliseconds(500)); failed = false } } else { open = true }
        } label: {
            HStack(spacing: 46) {
                HStack(spacing: 22) {
                    Image(systemName: InfoChips.weatherSymbol(e?.state ?? "")).symbolRenderingMode(.multicolor).font(.system(size: 64)).frame(width: 96)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.map { "\($0.whole)°" } ?? "—").font(.system(size: 64, weight: .light, design: .rounded)).foregroundStyle(Theme.text)
                            .contentTransition(.numericText(value: t ?? 0)).animation(.smooth(duration: 0.35), value: t)
                        Text("\(Look.condition(e?.state ?? ""))\(h.map { " · \($0.whole)%" } ?? "")")
                            .font(.system(size: 21)).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 0)
                if days.isEmpty && !noDays { SkeletonColumns(count: 6, width: 92).transition(.sharpen) }
                ForEach(Array(days.prefix(6).enumerated()), id: \.offset) { _, d in
                    VStack(spacing: 10) {
                        Text(Self.day(d["datetime"] as? String)).font(.system(size: 19, weight: .semibold)).foregroundStyle(Theme.muted)
                        Image(systemName: InfoChips.weatherSymbol((d["condition"] as? String ?? "").replacingOccurrences(of: "clear-night", with: "sunny"))).symbolRenderingMode(.multicolor).font(.system(size: 34)).frame(height: 42)      // (one height, or the columns step up and down)
                        Text((d["temperature"] as? NSNumber).map { "\($0.doubleValue.whole)°" } ?? "")
                            .font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.text)
                        Text((d["templow"] as? NSNumber).map { "\($0.doubleValue.whole)°" } ?? "")
                            .font(.system(size: 19)).foregroundStyle(Theme.faint)
                    }
                    .frame(width: 92)
                    .transition(.sharpen)
                }
            }
            .frame(minHeight: 134)
            .opacity(gone ? 0.5 : 1)
            .padding(34)
            .shake(on: failed)
            .animation(.easeInOut(duration: 0.2), value: days.count)
            .animation(.easeInOut(duration: 0.2), value: noDays)
        }
        .glassButton("weather:\(entity)", radius: 34, lift: 1.02)
        .accessibilityLabel(e?.name ?? "Weather").accessibilityValue("\(t.map { "\($0.whole)°" } ?? "—"), \(Look.condition(e?.state ?? ""))")
        .task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled, days.isEmpty { noDays = true }
        }
        .havenCover($open) { WeatherDetailView(entity: entity, days: days, close: {
            open = false
            let id = "weather:\(entity)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { tileFocus?.wrappedValue = id }
        }).withAlerts().environmentObject(ha).environmentObject(model) }
        .onAppear(perform: subscribe)
        .onChange(of: gone) { _, g in if !g { if let s = sub { ha.unsubscribe(s) }; sub = nil; subscribe() } }     // its forecast, now that it's there (one asked for while it was away may have been refused)
        .onChange(of: model.screen) { _, s in if s != .dashboard { open = false } }   // idle: the aerials, not this
        .onDisappear { if let s = sub { ha.unsubscribe(s) }; sub = nil }
        .onChange(of: ha.status) { _, s in if s == .connected { sub = nil; subscribe() } }   // a reconnect drops subscriptions
    }

    private func subscribe() {
        guard sub == nil, ha.status == .connected, !Look.gone(ha.state(entity)) else { return }
        noDays = false
        // by day; a source that only has day and night (4, without 1) gives its days
        let can = (ha.state(entity)?.attributes["supported_features"] as? NSNumber)?.intValue ?? 1
        let halves = can & 1 == 0 && can & 4 != 0
        if can & 5 == 0 { noDays = true; return }
        sub = ha.subscribe(["type": "weather/subscribe_forecast", "entity_id": entity, "forecast_type": halves ? "twice_daily" : "daily"]) { ev in
            let l = ev["forecast"] as? [[String: Any]] ?? []
            days = halves ? l.filter { $0["is_daytime"] as? Bool ?? true } : l
        }
    }
    static func day(_ iso: String?) -> String {
        guard let d = Look.date(iso) else { return "" }
        return Calendar.current.isDateInToday(d) ? "Today" : d.formatted(.dateTime.weekday(.abbreviated))
    }
}

// MARK: - to-do (the missed calls)

struct TodoCard: View {
    let entity: String, title: String?
    @EnvironmentObject var ha: HAConnection
    @EnvironmentObject var model: AppModel
    @State private var items: [[String: Any]] = []
    @State private var loaded = false
    @State private var checked: Set<String> = []          // just marked done: the check draws, then the row leaves

    var body: some View {
        let open = items.filter { ($0["status"] as? String) == "needs_action" }
        let calls = entity.contains("call")
        let tint: Color = calls ? .oklch(0.74, 0.16, 25) : Theme.accent
        VStack(alignment: .leading, spacing: 18) {
            Text((title ?? ha.state(entity)?.name ?? "To-do").uppercased()).font(.system(size: 20, weight: .semibold)).tracking(2)
                .foregroundStyle(tint)
            // keyed by the item, so the one marked done is the one that leaves
            ForEach(open.map { (key: ($0["uid"] as? String) ?? ($0["summary"] as? String ?? ""), it: $0) }, id: \.key) { row in
                let it = row.it
                Button { done(it) } label: {
                    HStack(spacing: 18) {
                        Image(systemName: calls ? "phone.down.fill" : "circle.dotted").foregroundStyle(tint)
                        Text(it["summary"] as? String ?? "").font(.system(size: 25, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                        Spacer()
                        Text(it["description"] as? String ?? "").font(.system(size: 21)).foregroundStyle(Theme.muted).lineLimit(1)
                        DrawnCheck(on: checked.contains(row.key))
                    }
                    .padding(.horizontal, 26).frame(height: 84)
                    .opacity(checked.contains(row.key) ? 0.6 : 1).animation(.easeOut(duration: 0.2), value: checked)
                }
                .glassButton("todo:\(row.key)", radius: 24, lift: 1.02)
                .accessibilityLabel(it["summary"] as? String ?? "")
                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: -10)), removal: .opacity.combined(with: .scale(scale: 0.97)).animation(.easeOut(duration: 0.18))))
            }
            if loaded && open.isEmpty { Text("Nothing on the list").font(.system(size: 24)).foregroundStyle(Theme.muted).transition(.opacity) }
        }
        .animation(Theme.soft, value: open.map { $0["uid"] as? String ?? "" })
        .task(id: ha.state(entity)?.lastUpdated ?? 0) { await load() }
    }

    private func load() async {
        let r = try? await ha.command(["type": "todo/item/list", "entity_id": entity]) as? [String: Any]
        if let list = r?["items"] as? [[String: Any]] { items = list; loaded = true }          // (no answer: what's shown stays)
    }
    private func done(_ it: [String: Any]) {
        model.touch()
        guard let uid = (it["uid"] ?? it["summary"]) as? String, model.pressesOK, !checked.contains(uid) else { return }     // (either names it)
        Log.shared.add("dashboard: \(entity) item marked done")
        checked.insert(uid)
        Task {
            let t0 = Date()
            let ok = await model.act(it["summary"] as? String ?? "That", "todo", "update_item", data: ["item": uid, "status": "completed"], entity: entity)
            if ok {
                try? await Task.sleep(for: .seconds(max(0, 0.45 - Date().timeIntervalSince(t0))))          // the check is seen
                await load()
            }
            checked.remove(uid)
        }
    }
}

// MARK: - full-screen views (standard bordered buttons: tvOS gives them the focus as the view opens, and they read on
// anything - focused they turn white with a dark symbol, the tvOS player look)

/// The AC opened up (Select on its card): the room and the target temperature, then each setting it has as a row of
/// choices with the current one lit - mode (Off is one of them), fan speed, the up / down and the left / right vanes.
/// A choice shows at once and is confirmed by Home Assistant a moment later (it goes back if it never is). Back or Done
/// closes it; it opens on the current mode, so a stray Select changes nothing.
struct ClimateView: View {
    let entity: String, name: String?
    let ha: HAConnection
    let close: () -> Void
    @StateObject private var watch: EntityGroup
    @EnvironmentObject var model: AppModel
    @FocusState private var focus: String?
    @State private var pending: [String: String] = [:]          // attribute -> what was just chosen
    @StateObject private var nudge = TargetNudge()
    init(entity: String, name: String?, ha: HAConnection, close: @escaping () -> Void) {
        self.entity = entity; self.name = name; self.ha = ha; self.close = close
        _watch = StateObject(wrappedValue: EntityGroup([ha.box(entity)]))
    }

    struct Row: Identifiable {
        let key: String, title: String, service: String, field: String, options: [String]
        var id: String { key }
    }

    var body: some View {
        let e = ha.state(entity)
        let a = e?.attributes ?? [:]
        let num = { (k: String) -> Double? in (a[k] as? NSNumber)?.doubleValue }
        let mode = value("hvac_mode", e)
        let on = Look.isOn(domain: "climate", state: mode)
        let cur = num("current_temperature")
        let target = nudge.pending ?? TargetNudge.base(a)
        let tint = Look.color(nil, domain: "climate")
        ZStack {
            Theme.backdrop.ignoresSafeArea()
            RadialGradient(colors: [tint.opacity(on ? 0.20 : 0), .clear], center: .topLeading, startRadius: 0, endRadius: 1200)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 34) {
                HStack(alignment: .center, spacing: 56) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text((name ?? e?.name ?? "Air conditioner").uppercased()).font(.system(size: 24, weight: .semibold)).tracking(2).foregroundStyle(tint)
                        HStack(alignment: .firstTextBaseline, spacing: 16) {
                            Text(cur.map { "\(ThermostatBody.fmt($0))°" } ?? "—").font(.system(size: 120, weight: .thin, design: .rounded))
                                .foregroundStyle(Theme.text).contentTransition(.numericText(value: cur ?? 0))
                            Text("in the room").font(.system(size: 28, weight: .medium)).foregroundStyle(Theme.muted)
                        }
                        Text(Self.status(mode, nudge.goal(a))).font(.system(size: 30, weight: .medium)).foregroundStyle(on ? tint : Theme.muted)
                            .contentTransition(.opacity)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 34) {
                        Button { step(-1, a) } label: { Image(systemName: "minus").font(.system(size: 34, weight: .bold)).frame(width: 84, height: 84) }
                            .focused($focus, equals: "minus").accessibilityLabel("Cooler").accessibilityIdentifier("minus")
                        VStack(spacing: 0) {
                            Text(nudge.goal(a) ?? "—").font(.system(size: 96, weight: .light, design: .rounded)).lineLimit(1).minimumScaleFactor(0.6)
                                .monospacedDigit().foregroundStyle(Theme.text).contentTransition(.numericText(value: target ?? 0))
                            Text("TARGET").font(.system(size: 18, weight: .semibold)).tracking(2.4).foregroundStyle(Theme.muted)
                        }
                        .frame(minWidth: 210)
                        Button { step(1, a) } label: { Image(systemName: "plus").font(.system(size: 34, weight: .bold)).frame(width: 84, height: 84) }
                            .focused($focus, equals: "plus").accessibilityLabel("Warmer").accessibilityIdentifier("plus")
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.circle)
                    .opacity(on && target != nil ? 1 : 0.5)
                    Button("Done", action: close).buttonStyle(.bordered).focused($focus, equals: "done").accessibilityIdentifier("done")
                }
                ForEach(rows(a)) { r in
                    let live = r.key == "hvac_mode" || on
                    VStack(alignment: .leading, spacing: 14) {
                        Text(r.title.uppercased()).font(.system(size: 19, weight: .semibold)).tracking(2.2).foregroundStyle(Theme.muted).opacity(live ? 1 : 0.45)
                        chips(r, e, tint, live: live)
                        .padding(.vertical, -14)
                    }
                    // dimmed, never disabled: buttons that came back from .disabled while the view was open couldn't be
                    // focused again - the whole view froze when a script turned the AC on (2026-11-28)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 90).padding(.vertical, 60)
            .coverContent()
        }
        .animation(Theme.swap, value: mode)
        .animation(Theme.swap, value: target)
        .animation(Theme.swap, value: cur)
        .onExitCommand(perform: close)
        .defaultFocus($focus, "hvac_mode:\(e?.state ?? "off")")
        .onAppear {
            for t in [0.05, 0.3] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { if focus == nil { focus = "hvac_mode:\(e?.state ?? "off")" } } }
        }
        .onChange(of: snapshot(e)) { _, _ in
            // confirmed by Home Assistant: no longer pending
            for (k, v) in pending where actual(k, ha.state(entity)) == v { pending[k] = nil }
            nudge.confirm(TargetNudge.base(ha.state(entity)?.attributes ?? [:]))
        }
        .onChange(of: focus) { _, f in if let f { model.touch(); FocusLog.note("climate " + f) } }
        // the AC changed under us (a script, another remote): if the focus fell off the controls, back to the current mode
        .onChange(of: e?.state) { _, st in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { if focus == nil { focus = "hvac_mode:\(st ?? "off")" } }
        }
    }

    /// one setting's choices, the current one lit
    private func chips(_ r: Row, _ e: EntityState?, _ tint: Color, live: Bool) -> some View {
        FadingRow {
            ForEach(r.options, id: \.self) { o in
                let id = "\(r.key):\(o)"
                Button { choose(r, o, e) } label: {
                    HStack(spacing: 10) {
                        if r.key == "hvac_mode" { Image(systemName: Self.modeSymbol(o)).font(.system(size: 22, weight: .semibold)) }
                        Text(ThermostatBody.pretty(o)).font(.system(size: 23, weight: .semibold)).lineLimit(1)
                    }
                    .padding(.horizontal, 26).frame(height: 64)
                }
                .buttonStyle(ChipStyle(selected: value(r.key, e) == o, focused: focus == id, tint: tint))
                .opacity(live || focus == id ? 1 : 0.45)            // (the one with the focus stays readable)
                .focused($focus, equals: id)
                .accessibilityIdentifier(id).accessibilityValue(value(r.key, e) == o ? "Selected" : "")
            }
        }
    }

    private func rows(_ a: [String: Any]) -> [Row] {
        let list = { (k: String) -> [String] in a[k] as? [String] ?? [] }
        return [Row(key: "hvac_mode", title: "Mode", service: "set_hvac_mode", field: "hvac_mode", options: list("hvac_modes")),
                Row(key: "fan_mode", title: "Fan speed", service: "set_fan_mode", field: "fan_mode", options: list("fan_modes")),
                Row(key: "swing_mode", title: "Up / down", service: "set_swing_mode", field: "swing_mode", options: list("swing_modes")),
                Row(key: "swing_horizontal_mode", title: "Left / right", service: "set_swing_horizontal_mode", field: "swing_horizontal_mode",
                    options: list("swing_horizontal_modes"))]
            .filter { !$0.options.isEmpty }
    }
    private func actual(_ key: String, _ e: EntityState?) -> String {
        key == "hvac_mode" ? (e?.state ?? "off") : (e?.attr(key) ?? "")
    }
    private func value(_ key: String, _ e: EntityState?) -> String { pending[key] ?? actual(key, e) }
    private func snapshot(_ e: EntityState?) -> [String] {
        ["hvac_mode", "fan_mode", "swing_mode", "swing_horizontal_mode"].map { actual($0, e) }
            + [TargetNudge.base(e?.attributes ?? [:]).map { "\($0)" } ?? ""]
    }

    private func choose(_ r: Row, _ o: String, _ e: EntityState?) {
        model.touch()
        guard model.pressesOK, value(r.key, e) != o else { return }
        withAnimation(.easeInOut(duration: 0.25)) { pending[r.key] = o }
        Log.shared.add("climate: \(r.service) \(o) \(entity)")
        Task {
            let ok = await model.act(r.title, "climate", r.service, data: [r.field: o], entity: entity)
            if !ok { withAnimation { if pending[r.key] == o { pending[r.key] = nil } } }
        }
        // never confirmed (the AC didn't take it): back to what Home Assistant says
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { withAnimation { if pending[r.key] == o { pending[r.key] = nil } } }
    }

    private func step(_ dir: Double, _ a: [String: Any]) {
        model.touch()
        guard model.pressesOK else { return }
        nudge.nudge(dir, a, entity: entity, name: ha.state(entity)?.name ?? "The AC", model: model)
    }

    static func status(_ mode: String, _ goal: String?) -> String {
        let t = goal.map { " · \($0)" } ?? ""
        switch mode {
        case "off": return "Off"
        case "", "unavailable", "unknown": return "Unavailable"
        case "cool": return goal.map { "Cooling to \($0)" } ?? "Cooling"
        case "heat": return goal.map { "Heating to \($0)" } ?? "Heating"
        case "dry": return "Drying" + t
        case "fan_only": return "Fan only"
        case "auto", "heat_cool": return "Auto" + t
        default: return ThermostatBody.pretty(mode) + t
        }
    }
    static func modeSymbol(_ m: String) -> String {
        switch m {
        case "off": return "power"
        case "cool": return "snowflake"
        case "heat": return "sun.max.fill"
        case "dry": return "drop.fill"
        case "fan_only": return "fan.fill"
        case "auto", "heat_cool": return "arrow.triangle.2.circlepath"
        default: return "circle"
        }
    }
}

/// a choice in a row (the AC's settings): lit in the AC's color when it's the current one; focused it turns white with
/// dark text and lifts - the tvOS look. The focus is handed in (isFocused doesn't reliably reach a ButtonStyle here).
struct ChipStyle: ButtonStyle {
    let selected: Bool, focused: Bool, tint: Color
    func makeBody(configuration: Configuration) -> some View {
        let shape = Capsule()
        configuration.label
            .foregroundStyle(focused ? (selected ? tint.mix(with: .black, by: 0.35) : Color.black.opacity(0.85)) : .white.opacity(selected ? 1 : 0.85))
            .background {
                ZStack {
                    shape.fill(.white.opacity(0.08))
                    if selected { shape.fill(tint.opacity(0.38)) }
                    if focused { shape.fill(.white.opacity(0.96)) }
                }
            }
            .overlay(shape.strokeBorder(selected && !focused ? tint.opacity(0.85) : .white.opacity(focused ? 0 : 0.12), lineWidth: selected ? 2 : 1))
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 20, weight: .bold)).foregroundStyle(.white, tint)
                        .offset(x: 6, y: -6).transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }
            .scaleEffect(configuration.isPressed && focused ? 0.96 : (focused ? 1.08 : 1))
            .shadow(color: .black.opacity(focused ? 0.45 : 0), radius: 18, y: 10)
            .animation(.spring(response: 0.24, dampingFraction: 1), value: focused)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selected)
            .animation(.spring(response: 0.2, dampingFraction: 0.9), value: configuration.isPressed)
    }
}

/// a media panel opened up: big artwork, what's playing, the controls - Back or Done closes it
struct MediaPlayerView: View {
    let entry: DashboardModel.MediaEntry
    let ha: HAConnection
    let close: () -> Void
    @StateObject private var watch: EntityGroup
    @EnvironmentObject var model: AppModel
    @FocusState private var onPlay: Bool
    @FocusState private var onDone: Bool
    /// its own clock: the ambient screen's follows whatever plays, this one only this player
    @State private var clock = PlaybackClock()
    init(entry: DashboardModel.MediaEntry, ha: HAConnection, close: @escaping () -> Void) {
        self.entry = entry; self.ha = ha; self.close = close
        _watch = StateObject(wrappedValue: EntityGroup([ha.box(entry.entity)]))
    }

    var body: some View {
        let e = ha.state(entry.entity)
        let st = e?.state ?? "unavailable"
        let resting = Look.gone(e) || ["off", "standby"].contains(st)
        let now = resting ? "" : (e?.first("media_title", "app_name", "source") ?? "")
        let title = now.isEmpty ? Look.stateText(e, domain: "media_player") : now
        let artist = resting ? "" : (e?.first("media_artist", "media_series_title") ?? "")
        let album: String = e?.attr("media_album_name") ?? ""
        let vol = (e?.attributes["volume_level"] as? NSNumber)?.doubleValue
        let pic: String = e?.attr("entity_picture") ?? ""
        ZStack {
            Theme.backdrop.ignoresSafeArea()
            CoverArt(picture: pic, fade: 0.4, glow: true) { Color.clear }.opacity(0.45).ignoresSafeArea()
            HStack(spacing: 80) {
                CoverArt(picture: pic) {
                    RoundedRectangle(cornerRadius: 36, style: .continuous).fill(.white.opacity(0.08))
                    Image(systemName: Icons.sf(entry.icon ?? "", domain: "media_player")).font(.system(size: 120)).foregroundStyle(.white.opacity(0.7))
                }
                .frame(width: 560, height: 560)
                .clipShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 28, y: 16)
                .scaleEffect(st == "playing" ? 1 : 0.94)
                .animation(Theme.enter, value: st)
                VStack(alignment: .leading, spacing: 18) {
                    Text(entry.name ?? e?.name ?? entry.entity).font(.system(size: 24, weight: .semibold)).tracking(2).textCase(.uppercase)
                        .foregroundStyle(Look.color(nil, domain: "media_player"))
                    // what's playing: a new song's words cross over the old ones (one block, so nothing below jumps)
                    ZStack(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 18) {
                            Text(title).font(.system(size: 60, weight: .bold)).foregroundStyle(Theme.text).lineLimit(2)
                            if !artist.isEmpty { Text(artist).font(.system(size: 34, weight: .medium)).foregroundStyle(Theme.text.opacity(0.8)).lineLimit(1) }
                            if !album.isEmpty { Text(album).font(.system(size: 26)).foregroundStyle(Theme.muted).lineLimit(1) }
                        }
                        .id(title + "|" + artist + "|" + album)
                        .transition(.songText)
                    }
                    .animation(Theme.swap, value: title + "|" + artist + "|" + album)
                    if let e, let np = NowPlaying.of(entry.entity, e), np.hasTime, let d = np.duration {
                        let _ = clock.position(np)                                       // re-anchor on a new report
                        TimelineView(EverySecond(from: clock.tickAnchor(), paused: model.resting, nudge: model.nudge)) { _ in
                            let el = clock.position(np)
                            HStack(spacing: 18) {
                                Text(NowPlaying.clock(el))
                                SeekBar(elapsed: el, duration: d, running: !np.paused, track: np.contentID + "|" + np.title).frame(width: 480, height: 6)
                                Text(NowPlaying.clock(d))
                            }
                            .font(.system(size: 22, weight: .medium)).monospacedDigit().foregroundStyle(Theme.muted)
                        }
                        .padding(.top, 8)
                        .transition(.opacity)
                    }
                    controls(e, st)
                    .buttonStyle(.bordered).buttonBorderShape(.circle)
                    .padding(.top, 30)
                    if let vol, !resting {
                        Text("Volume \((vol * 100).whole)%").font(.system(size: 22)).monospacedDigit().foregroundStyle(Theme.muted)
                            .contentTransition(.numericText(value: vol)).animation(.smooth(duration: 0.3), value: vol)
                    }
                    Button("Done", action: close).buttonStyle(.bordered).focused($onDone).accessibilityIdentifier("done").padding(.top, 20)
                }
                .frame(maxWidth: 900, alignment: .leading)
            }
            .padding(90)
            .coverContent()
        }
        .onExitCommand(perform: close)
        .defaultFocus($onPlay, true)
        .onAppear {
            for t in [0.05, 0.3] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { if canPlay(ha.state(entry.entity)) { onPlay = true } else { onDone = true } }
            }
        }
    }

    private func controls(_ e: EntityState?, _ st: String) -> some View {
        HStack(spacing: 30) {
            // only what this player can do
            if Player.can(e, Player.previous) {
                Button { svc("media_previous_track") } label: { Image(systemName: "backward.fill").font(.system(size: 34)).frame(width: 70, height: 70) }
                    .accessibilityLabel("Previous").accessibilityIdentifier("previous")
            }
            if canPlay(e) {
                Button { svc(st == "off" || st == "standby" ? "turn_on" : "media_play_pause") } label: {
                    Image(systemName: st == "off" || st == "standby" ? "power" : (st == "playing" ? "pause.fill" : "play.fill"))
                        .font(.system(size: 44)).frame(width: 96, height: 96).contentTransition(.symbolEffect(.replace))
                }
                .focused($onPlay).accessibilityLabel(st == "playing" ? "Pause" : "Play").accessibilityIdentifier("playpause")
            }
            if Player.can(e, Player.next) {
                Button { svc("media_next_track") } label: { Image(systemName: "forward.fill").font(.system(size: 34)).frame(width: 70, height: 70) }
                    .accessibilityLabel("Next").accessibilityIdentifier("next")
            }
            if Player.can(e, Player.volumeSet | Player.volumeStep) {
                Spacer().frame(width: 24)
                Button { svc("volume_down") } label: { Image(systemName: "speaker.minus.fill").font(.system(size: 28)).frame(width: 64, height: 64) }
                    .accessibilityLabel("Volume down").accessibilityIdentifier("volumedown")
                Button { svc("volume_up") } label: { Image(systemName: "speaker.plus.fill").font(.system(size: 28)).frame(width: 64, height: 64) }
                    .accessibilityLabel("Volume up").accessibilityIdentifier("volumeup")
            }
        }
    }
    private func canPlay(_ e: EntityState?) -> Bool {
        !Look.gone(e) && Player.can(e, ["off", "standby"].contains(e?.state ?? "") ? Player.turnOn : Player.play | Player.pause)
    }
    private func svc(_ s: String) {
        model.touch()
        Log.shared.add("player: media_player.\(s) \(entry.entity)")
        Task { await model.act(entry.name ?? ha.state(entry.entity)?.name ?? entry.entity, "media_player", s, entity: entry.entity) }
    }
}

/// the weather card opened up: now (whatever the weather source reports), the next hours, the coming days
struct WeatherDetailView: View {
    let entity: String
    let days: [[String: Any]]
    let close: () -> Void
    @EnvironmentObject var ha: HAConnection
    @State private var hours: [[String: Any]] = []
    @State private var sub: Int?
    @State private var noHours = false                    // the weather source has no hourly forecast

    var body: some View {
        let e = ha.state(entity)
        let a = e?.attributes ?? [:]
        let facts = Self.facts(a)
        let num = { (k: String) -> Double? in (a[k] as? NSNumber)?.doubleValue }
        ZStack {
            Theme.backdrop.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 46) {
                HStack(alignment: .center, spacing: 34) {
                    Image(systemName: InfoChips.weatherSymbol(e?.state ?? "")).symbolRenderingMode(.multicolor).font(.system(size: 110)).frame(height: 130)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(num("temperature").map { "\($0.whole)°" } ?? "—").font(.system(size: 110, weight: .thin, design: .rounded)).foregroundStyle(Theme.text)
                        Text(Look.condition(e?.state ?? "")).font(.system(size: 32, weight: .medium)).foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Button("Done", action: close).buttonStyle(.bordered).accessibilityIdentifier("done")
                }
                // now
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 4), alignment: .leading, spacing: 24) {
                    ForEach(facts, id: \.1) { f in
                        HStack(spacing: 16) {
                            Image(systemName: f.0).font(.system(size: 26)).foregroundStyle(Theme.muted).frame(width: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.1).font(.system(size: 19, weight: .semibold)).foregroundStyle(Theme.muted)
                                Text(f.2).font(.system(size: 28, weight: .semibold)).foregroundStyle(Theme.text)
                            }
                        }
                    }
                }
                // the next hours
                if hours.isEmpty && !noHours {
                    SkeletonColumns(count: 12, width: nil)
                        .padding(.vertical, 24)
                        .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(.white.opacity(0.05)))
                        .transition(.sharpen)
                } else if !hours.isEmpty {
                    HStack(spacing: 0) {
                        ForEach(Array(hours.prefix(12).enumerated()), id: \.offset) { _, h in
                            VStack(spacing: 12) {
                                Text(Self.hour(h["datetime"] as? String)).font(.system(size: 19, weight: .semibold)).foregroundStyle(Theme.muted)
                                Image(systemName: InfoChips.weatherSymbol(Self.byHour(h["condition"] as? String ?? "", h["datetime"] as? String))).symbolRenderingMode(.multicolor).font(.system(size: 32)).frame(height: 40)
                                Text((h["temperature"] as? NSNumber).map { "\($0.doubleValue.whole)°" } ?? "").font(.system(size: 24, weight: .semibold)).foregroundStyle(Theme.text)
                                Text((h["precipitation_probability"] as? NSNumber).map { $0.intValue > 0 ? "\($0.intValue)%" : " " } ?? " ")
                                    .font(.system(size: 17)).foregroundStyle(Color(red: 0.45, green: 0.75, blue: 1))
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.vertical, 24)
                    .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(.white.opacity(0.05)))
                    .transition(.sharpen)
                }
                // the coming days
                if !days.isEmpty { HStack(spacing: 0) {
                    ForEach(Array(days.prefix(7).enumerated()), id: \.offset) { _, d in
                        VStack(spacing: 12) {
                            Text(WeatherCard.day(d["datetime"] as? String)).font(.system(size: 21, weight: .semibold)).foregroundStyle(Theme.muted)
                            Image(systemName: InfoChips.weatherSymbol((d["condition"] as? String ?? "").replacingOccurrences(of: "clear-night", with: "sunny")))
                                .symbolRenderingMode(.multicolor).font(.system(size: 38)).frame(height: 46)
                            Text((d["temperature"] as? NSNumber).map { "\($0.doubleValue.whole)°" } ?? "").font(.system(size: 28, weight: .semibold)).foregroundStyle(Theme.text)
                            Text((d["templow"] as? NSNumber).map { "\($0.doubleValue.whole)°" } ?? "").font(.system(size: 22)).foregroundStyle(Theme.faint)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 24)
                .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(.white.opacity(0.05))) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 90).padding(.vertical, 60)
            .coverContent()
            .animation(.easeInOut(duration: 0.2), value: hours.isEmpty)
            .animation(.easeInOut(duration: 0.2), value: noHours)
        }
        .onExitCommand(perform: close)
        .onAppear {
            subscribe()
        }
        .task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled, hours.isEmpty { noHours = true }
        }
        .onChange(of: ha.status) { _, s in if s == .connected { sub = nil; subscribe() } }          // a reconnect drops subscriptions
        .onDisappear { if let s = sub { ha.unsubscribe(s) }; sub = nil }
    }
    private func subscribe() {
        guard sub == nil, ha.status == .connected else { return }
        if let can = (ha.state(entity)?.attributes["supported_features"] as? NSNumber)?.intValue, can & 2 == 0 { noHours = true; return }
        sub = ha.subscribe(["type": "weather/subscribe_forecast", "entity_id": entity, "forecast_type": "hourly"]) { ev in
            hours = ev["forecast"] as? [[String: Any]] ?? []
        }
    }

    /// what the weather source reports right now, as (symbol, name, value) - only the ones it has
    static func facts(_ a: [String: Any]) -> [(String, String, String)] {
        func num(_ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
        func unit(_ k: String) -> String { a[k] as? String ?? "" }
        func whole(_ v: Double) -> String { String(v.whole) }
        var out: [(String, String, String)] = []
        if let v = num("apparent_temperature") { out.append(("thermometer.medium", "Feels like", whole(v) + "°")) }
        if let v = num("humidity") { out.append(("humidity.fill", "Humidity", whole(v) + "%")) }
        if let v = num("dew_point") { out.append(("drop.degreesign", "Dew point", whole(v) + "°")) }
        if let v = num("wind_speed") {
            let dir: String = compass(num("wind_bearing"))
            out.append(("wind", "Wind", whole(v) + " " + unit("wind_speed_unit") + dir))
        }
        if let v = num("pressure") { out.append(("gauge.with.dots.needle.50percent", "Pressure", whole(v) + " " + unit("pressure_unit"))) }
        if let v = num("uv_index") { out.append(("sun.max.fill", "UV index", String(format: "%.0f", v))) }
        if let v = num("cloud_coverage") { out.append(("cloud.fill", "Clouds", whole(v) + "%")) }
        if let v = num("visibility") { out.append(("eye.fill", "Visibility", whole(v) + " " + unit("visibility_unit"))) }
        return out
    }
    /// sun or moon by the hour itself (the source called every hour "clear-night" before sunrise)
    static func byHour(_ condition: String, _ iso: String?) -> String {
        guard let d = Look.date(iso) else { return condition }
        let h = Calendar.current.component(.hour, from: d)
        let day = (6..<18).contains(h)
        if day && condition == "clear-night" { return "sunny" }
        if !day && condition == "sunny" { return "clear-night" }
        return condition
    }
    static func hour(_ iso: String?) -> String {
        guard let d = Look.date(iso) else { return "" }
        return d.formatted(.dateTime.hour())
    }
    static func compass(_ deg: Double?) -> String {
        guard let deg else { return "" }
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return " " + names[((deg / 45).whole % 8 + 8) % 8]
    }
}

// MARK: - opening one of them

/// A full-screen view over the dashboard: it fades in over it while its content grows the last 3%, and leaves the same way,
/// quicker. The system's own cover animation is off - it ran first and the content's fade after it, about a second in all.
struct HavenCover<C: View>: ViewModifier {
    @Binding var open: Bool
    @ViewBuilder let cover: () -> C
    @State private var up = false
    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $up, onDismiss: { open = false }) {
                Fade(open: $open, gone: { present(false) }, content: cover).presentationBackground(.clear)
            }
            .onChange(of: open) { _, o in if o { present(true) } }
    }
    private func present(_ on: Bool) {
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { up = on }
    }

    struct Fade: View {
        @Binding var open: Bool
        let gone: () -> Void
        @ViewBuilder let content: () -> C
        @State private var shown = false
        var body: some View {
            content()
                .environment(\.coverShown, shown)
                .opacity(shown ? 1 : 0)
                .onAppear { withAnimation(Theme.enter) { shown = true } }
                .onChange(of: open) { _, o in
                    if o { withAnimation(Theme.enter) { shown = true } }
                    else { withAnimation(Theme.leave) { shown = false } completion: { if !open { gone() } } }
                }
        }
    }
}
private struct CoverShownKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var coverShown: Bool { get { self[CoverShownKey.self] } set { self[CoverShownKey.self] = newValue } }
}
struct CoverContent: ViewModifier {
    @Environment(\.coverShown) private var shown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View { content.scaleEffect(shown || reduceMotion ? 1 : 0.97) }
}
extension View {
    func havenCover<C: View>(_ open: Binding<Bool>, @ViewBuilder _ cover: @escaping () -> C) -> some View { modifier(HavenCover(open: open, cover: cover)) }
    func coverContent() -> some View { modifier(CoverContent()) }
}

// MARK: - skeletons

/// a forecast that hasn't come yet: the shape of its columns, softly breathing
struct SkeletonColumns: View {
    let count: Int, width: CGFloat?
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: width == nil ? 0 : 46) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(spacing: 14) {
                    Capsule().frame(width: 44, height: 14)
                    Circle().frame(width: 36, height: 36)
                    Capsule().frame(width: 36, height: 16)
                    Capsule().frame(width: 28, height: 12)
                }
                .foregroundStyle(.white.opacity(0.10))
                .frame(width: width).frame(maxWidth: width == nil ? .infinity : nil)
            }
        }
        .opacity(dim ? 0.5 : 1)
        .onAppear { if !reduceMotion { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true } } }
    }
}

extension AnyTransition {
    /// a skeleton and what replaces it: one comes into focus as the other goes out of it
    static var sharpen: AnyTransition { .modifier(active: Drift(blur: 4, scale: 1, opacity: 0), identity: Drift.rest) }
}
