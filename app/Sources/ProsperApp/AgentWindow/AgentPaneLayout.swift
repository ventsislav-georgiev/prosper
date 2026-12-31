import AppKit
import ProsperDCH
import ProsperEngineKernel
import Foundation

// #831 Phase A: split panes and saved layouts in the Agent Sessions window, the pure model (spec v3.1
// §3, §4.1-4.1a, §7.1, §8.1-8.2, §12, §15.0). No view, no window, no defaults, no file access; AppKit only for
// the NSEvent PaneKeys reads. Geometry is top-left origin, y growing down (SwiftUI's), in ·s points the
// caller has already scaled with sz(). Phase A2 wires one in-memory layout into the window model; PaneKeys is
// not routed before B2.

// MARK: - 3.1 Types

/// What a pane shows. A pane stores a target, never a session (4.1). Equality and hashing ignore a
/// History target's `seen` (3.1).
enum PaneTarget: Hashable {
    /// A local session, its AgentSessionKey.
    case session(dir: String, name: String)
    /// A History record by its `id` (#714: the aside file, else the name) and its lastSeen when targeted.
    case history(dir: String, id: String, seen: TimeInterval?)
    /// #822 P3: a remote session (Terminal only).
    case remote(host: String, name: String)

    /// #2848: the browser pane of a local session, its pages as tabs. The pages live outside the layout, never saved here.
    /// Not a session: nothing that asks for a session (its state, a terminal, X-ray, a sidebar row) reads this one.
    case web(dir: String, name: String)

    /// The session a target stands for, for the no-duplicates rule (3.2): `.session(d, n)` and the name's
    /// own `.history(d, n)` are one session (#580: that record's id equals the live key). #2848: a session's browser pane is
    /// its own, so both can be in one layout.
    enum Identity: Hashable {
        case local(dir: String, name: String)
        case web(dir: String, name: String)
        case remote(host: String, name: String)
    }

    var identity: Identity {
        switch self {
        case let .session(d, n): .local(dir: d, name: n)
        // #3289: as here, a session of another Mac and its own record are one thing to a layout.
        case let .history(d, n, _): d.hasPrefix("@") ? .remote(host: String(d.dropFirst()), name: n) : .local(dir: d, name: n)
        case let .remote(h, n): .remote(host: h, name: n)
        case let .web(d, n): .web(dir: d, name: n)
        }
    }

    private var fields: [String] {
        switch self {
        case let .session(d, n): ["session", d, n]
        case let .history(d, id, _): ["history", d, id]
        case let .remote(h, n): ["remote", h, n]
        case let .web(d, n): ["web", d, n]
        }
    }

    /// #2848: the session whose browser pane this is; nil for every other target.
    var webOwner: AgentSessionKey? {
        if case let .web(d, n) = self { AgentSessionKey(dir: d, name: n) } else { nil }
    }

    static func == (a: PaneTarget, b: PaneTarget) -> Bool { a.fields == b.fields }
    func hash(into h: inout Hasher) { h.combine(fields) }
}

struct Pane: Hashable {
    /// Stable for the pane's life.
    let id: UUID
    /// nil = an empty pane ("Pick a session from the list").
    var target: PaneTarget?
}

indirect enum PaneNode: Hashable {
    case leaf(Pane)
    /// `first` is left (columns) or top (rows).
    case split(Axis, ratio: Double, PaneNode, PaneNode)

    /// columns = side by side.
    enum Axis: String, Codable { case columns, rows }
}

struct PaneLayout: Hashable, Codable, Identifiable {
    let id: UUID
    /// nil = automatic (the pane titles joined, 8.1).
    var name: String?
    var tree: PaneNode
    /// A pane id of this tree.
    var focused: UUID
    /// A pane id, or nil.
    var zoomed: UUID?
    /// #2792: the browser panes the person hid, each with its place; none of them is in the tree.
    var hidden: [HiddenPane] = []
    /// Pane ids, most recently focused first: `neighbour` ties and the focus after a close (QA D3).
    /// Runtime only: not saved, not compared.
    var recent: [UUID] = []

    private enum CodingKeys: String, CodingKey { case id, name, tree, focused, zoomed, hidden }

    static func == (a: PaneLayout, b: PaneLayout) -> Bool {
        a.id == b.id && a.name == b.name && a.tree == b.tree && a.focused == b.focused && a.zoomed == b.zoomed && a.hidden == b.hidden
    }

    func hash(into h: inout Hasher) {
        h.combine(id); h.combine(name); h.combine(tree); h.combine(focused); h.combine(zoomed); h.combine(hidden)
    }

    /// One pane, focused: the default layout (8.1) and a New Layout.
    static func single(_ target: PaneTarget? = nil, id: UUID = UUID()) -> PaneLayout {
        let pane = Pane(id: UUID(), target: target)
        return PaneLayout(id: id, name: nil, tree: .leaf(pane), focused: pane.id, zoomed: nil)
    }

    /// 8.1 Duplicate: the same tree, targets, ratios, focus and zoom under a fresh layout id and fresh pane ids (sights
    /// and runtimes are keyed by pane id: a copy never shares one with its source).
    func duplicated(name: String?) -> PaneLayout {
        var fresh: [UUID: UUID] = [:]
        func copy(_ n: PaneNode) -> PaneNode {
            switch n {
            case let .leaf(p):
                let id = UUID()
                fresh[p.id] = id
                return .leaf(Pane(id: id, target: p.target))
            case let .split(axis, ratio, a, b):
                return .split(axis, ratio: ratio, copy(a), copy(b))
            }
        }
        var out = PaneLayout(id: UUID(), name: name, tree: copy(tree), focused: focused, zoomed: nil)
        out.focused = fresh[focused] ?? out.order.first ?? out.focused
        out.zoomed = zoomed.flatMap { fresh[$0] }
        out.hidden = hidden.map { h in
            var h = h
            (h.pane, h.beside) = (Pane(id: UUID(), target: h.pane.target), h.beside.compactMap { fresh[$0] })
            return h
        }
        return out
    }
}

/// #2792: a browser pane out of the tree, and the split it was in: which side it had, and the panes of the other one.
struct HiddenPane: Hashable, Codable {
    var pane: Pane
    var axis: PaneNode.Axis
    var ratio: Double
    var isFirst: Bool
    var beside: [UUID]
}

extension PaneLayout {
    /// As the compiler writes them, but for `hidden`: no key without a hidden pane, and an entry that does not read costs only itself.
    init(from decoder: Decoder) throws {
        struct Entry: Decodable {
            let value: HiddenPane?
            init(from decoder: Decoder) throws { value = try? HiddenPane(from: decoder) }
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), name: try c.decodeIfPresent(String.self, forKey: .name),
                  tree: try c.decode(PaneNode.self, forKey: .tree), focused: try c.decode(UUID.self, forKey: .focused),
                  zoomed: try c.decodeIfPresent(UUID.self, forKey: .zoomed),
                  hidden: ((try? c.decode([Entry].self, forKey: .hidden)) ?? []).compactMap(\.value))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(tree, forKey: .tree)
        try c.encode(focused, forKey: .focused)
        try c.encodeIfPresent(zoomed, forKey: .zoomed)
        if !hidden.isEmpty { try c.encode(hidden, forKey: .hidden) }
    }
}

/// A refused operation. `notice` is the pane notice line's text (3.3), returned as data: nothing is drawn here.
enum PaneRefusal: Error, Equatable {
    /// The 7th pane (3.3).
    case cap
    /// A split that would leave a pane below the minimum, or a layout already too small for its panes.
    case noRoom
    /// Close of the only pane: the window closes instead (7.3).
    case lastPane
    /// The target is already shown in this pane of the layout (no duplicates, 3.2).
    case shown(UUID)
    case noSuchPane
    case noSuchSplit
    /// The 10th layout (8.1).
    case layoutCap
    /// Delete of the only layout (8.1).
    case lastLayout
    case noSuchLayout
    /// A layout whose id the store already holds (QA 794 rider 2).
    case layoutExists
    /// #901 B3 step 1: New, Rename or Duplicate with the split gate off (15.0): nothing made, renamed or written.
    case layoutsOff
    /// #2853: the person's browser pane has no place, in words.
    case web(String)

    var notice: String? {
        switch self {
        case .web(let words): words
        case .cap: "6 panes is the most a layout holds"
        case .layoutCap: "9 layouts is the most a window holds"   // #1700: a split of the single-pane view makes one
        case .noRoom: "No room for another pane here. Widen the window or hide the sidebar (⌃⌘S)."
        default: nil
        }
    }

    /// Appended to a disabled menu item's title: "Split Right (6 panes max)", "New Layout (9 layouts max)".
    var menuSuffix: String? {
        switch self {
        case .cap: "(6 panes max)"
        case .layoutCap: "(9 layouts max)"
        default: nil
        }
    }
}

// MARK: - 8.2 The blob's leaf and split shapes

extension Pane: Codable {
    private enum Key: String, CodingKey { case pane, session, history, remote, web }
    private struct Local: Codable { var dir: String; var name: String }
    private struct Record: Codable { var dir: String; var id: String; var seen: TimeInterval? }
    private struct Remote: Codable { var host: String; var name: String }

    /// {"pane": id, "session"|"history"|"remote"|"web": {...}}. No target key, an unknown kind, or a known kind
    /// this build cannot read is an empty pane (8.2).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        id = try c.decode(UUID.self, forKey: .pane)
        if let s = try? c.decode(Local.self, forKey: .session) {
            target = .session(dir: s.dir, name: s.name)
        } else if let r = try? c.decode(Record.self, forKey: .history) {
            target = .history(dir: r.dir, id: r.id, seen: r.seen)
        } else if let r = try? c.decode(Remote.self, forKey: .remote) {
            target = .remote(host: r.host, name: r.name)
        } else if let w = try? c.decode(Local.self, forKey: .web) {
            target = .web(dir: w.dir, name: w.name)   // #2848: an older build does not know the key and reads an empty pane
        } else {
            target = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(id, forKey: .pane)
        switch target {
        case let .session(d, n)?: try c.encode(Local(dir: d, name: n), forKey: .session)
        case let .history(d, id, seen)?: try c.encode(Record(dir: d, id: id, seen: seen), forKey: .history)
        case let .remote(h, n)?: try c.encode(Remote(host: h, name: n), forKey: .remote)
        case let .web(d, n)?: try c.encode(Local(dir: d, name: n), forKey: .web)
        case nil: break
        }
    }
}

extension PaneNode: Codable {
    private enum Key: String, CodingKey { case split, ratio, first, second }

    /// A split is {"split": axis, "ratio", "first", "second"}; anything else is a leaf.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        guard c.contains(.split) else {
            self = .leaf(try Pane(from: decoder))
            return
        }
        // shortcut: an axis this build does not know reads as columns; a newer schema is flagged by "v" (8.2).
        let axis = Axis(rawValue: try c.decode(String.self, forKey: .split)) ?? .columns
        // A missing ratio is 0.5; an out-of-range one is clamped by repair (3.2).
        let ratio = try c.decodeIfPresent(Double.self, forKey: .ratio) ?? 0.5
        self = .split(axis, ratio: ratio, try c.decode(PaneNode.self, forKey: .first),
                      try c.decode(PaneNode.self, forKey: .second))
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case let .leaf(pane):
            try pane.encode(to: encoder)
        case let .split(axis, ratio, a, b):
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(axis, forKey: .split)
            try c.encode(ratio, forKey: .ratio)
            try c.encode(a, forKey: .first)
            try c.encode(b, forKey: .second)
        }
    }
}

// MARK: - 3.1 Tree helpers

extension PaneNode {
    /// Tree order: depth first, first before second.
    var panes: [Pane] {
        switch self {
        case let .leaf(p): [p]
        case let .split(_, _, a, b): a.panes + b.panes
        }
    }

    func mapPanes(_ f: (Pane) -> Pane) -> PaneNode {
        switch self {
        case let .leaf(p): .leaf(f(p))
        case let .split(axis, ratio, a, b): .split(axis, ratio: ratio, a.mapPanes(f), b.mapPanes(f))
        }
    }

    func mapRatios(_ f: (Double) -> Double) -> PaneNode {
        switch self {
        case .leaf: self
        case let .split(axis, ratio, a, b): .split(axis, ratio: f(ratio), a.mapRatios(f), b.mapRatios(f))
        }
    }

    /// The leaf `id` swapped for `f(pane)`.
    func replacing(_ id: UUID, _ f: (Pane) -> PaneNode) -> PaneNode {
        switch self {
        case let .leaf(p): p.id == id ? f(p) : self
        case let .split(axis, ratio, a, b): .split(axis, ratio: ratio, a.replacing(id, f), b.replacing(id, f))
        }
    }

    /// The tree without the leaf `id`: its sibling takes the parent's place. nil when this is that leaf.
    func removing(_ id: UUID) -> PaneNode? {
        switch self {
        case let .leaf(p):
            return p.id == id ? nil : self
        case let .split(axis, ratio, a, b):
            guard let a2 = a.removing(id) else { return b }
            guard let b2 = b.removing(id) else { return a }
            return .split(axis, ratio: ratio, a2, b2)
        }
    }

    /// The first `budget` leaves in tree order, in one pass that stops descending once the budget is spent:
    /// a split left with one side becomes that side (as `removing` does). nil when `budget` starts at 0.
    func keepingFirst(_ budget: inout Int) -> PaneNode? {
        guard budget > 0 else { return nil }
        switch self {
        case .leaf:
            budget -= 1
            return self
        case let .split(axis, ratio, a, b):
            let a2 = a.keepingFirst(&budget)
            let b2 = b.keepingFirst(&budget)
            guard let a2 else { return b2 }
            guard let b2 else { return a2 }
            return .split(axis, ratio: ratio, a2, b2)
        }
    }

    /// The subtree that takes the space when the leaf `id` closes.
    func sibling(of id: UUID) -> PaneNode? {
        guard case let .split(_, _, a, b) = self else { return nil }
        if case let .leaf(p) = a, p.id == id { return b }
        if case let .leaf(p) = b, p.id == id { return a }
        return a.sibling(of: id) ?? b.sibling(of: id)
    }

    /// #2792: the split the leaf `id` is a side of, for `inserting`.
    func place(of id: UUID) -> (axis: Axis, ratio: Double, isFirst: Bool, beside: [UUID])? {
        guard case let .split(axis, ratio, a, b) = self else { return nil }
        if case let .leaf(p) = a, p.id == id { return (axis, ratio, true, b.panes.map(\.id)) }
        if case let .leaf(p) = b, p.id == id { return (axis, ratio, false, a.panes.map(\.id)) }
        return a.place(of: id) ?? b.place(of: id)
    }

    /// `h` back at the side of the part of the tree that has the panes `ids` and no other; nil: there is none.
    func inserting(_ h: HiddenPane, beside ids: Set<UUID>) -> PaneNode? {
        if Set(panes.map(\.id)) == ids { return .split(h.axis, ratio: h.ratio, h.isFirst ? .leaf(h.pane) : self, h.isFirst ? self : .leaf(h.pane)) }
        guard case let .split(axis, ratio, a, b) = self else { return nil }
        if let a2 = a.inserting(h, beside: ids) { return .split(axis, ratio: ratio, a2, b) }
        return b.inserting(h, beside: ids).map { .split(axis, ratio: ratio, a, $0) }
    }

    /// The node at `path` (0 = first, 1 = second, from the root) and its rect in `r`.
    func locate(_ path: ArraySlice<Int>, in r: CGRect) -> (node: PaneNode, rect: CGRect)? {
        guard let i = path.first else { return (self, r) }
        guard case let .split(axis, ratio, a, b) = self, i == 0 || i == 1 else { return nil }
        let (x, y) = Self.divide(r, axis, ratio)
        return i == 0 ? a.locate(path.dropFirst(), in: x) : b.locate(path.dropFirst(), in: y)
    }

    /// `f` applied to the node at `path` (a path `locate` found).
    func updating(_ path: ArraySlice<Int>, _ f: (PaneNode) -> PaneNode) -> PaneNode {
        guard let i = path.first, case let .split(axis, ratio, a, b) = self else { return f(self) }
        return i == 0 ? .split(axis, ratio: ratio, a.updating(path.dropFirst(), f), b)
                      : .split(axis, ratio: ratio, a, b.updating(path.dropFirst(), f))
    }

    /// QA D1: ratio = leaves(first) / leaves(both); `deep` also equalizes every split below.
    func equalized(deep: Bool) -> PaneNode {
        guard case let .split(axis, _, a, b) = self else { return self }
        let (na, nb) = (a.panes.count, b.panes.count)
        return .split(axis, ratio: Double(na) / Double(na + nb),
                      deep ? a.equalized(deep: true) : a, deep ? b.equalized(deep: true) : b)
    }

    /// The smallest size that keeps every leaf at `m` with this tree's ratios.
    func minSize(_ m: CGSize) -> CGSize {
        guard case let .split(axis, ratio, a, b) = self else { return m }
        let (x, y) = (a.minSize(m), b.minSize(m))
        return axis == .columns
            ? CGSize(width: max(x.width / ratio, y.width / (1 - ratio)), height: max(x.height, y.height))
            : CGSize(width: max(x.width, y.width), height: max(x.height / ratio, y.height / (1 - ratio)))
    }

    func tile(_ r: CGRect, into out: inout [UUID: CGRect]) {
        switch self {
        case let .leaf(p):
            out[p.id] = r
        case let .split(axis, ratio, a, b):
            let (x, y) = Self.divide(r, axis, ratio)
            a.tile(x, into: &out)
            b.tile(y, into: &out)
        }
    }

    static func divide(_ r: CGRect, _ axis: Axis, _ ratio: Double) -> (CGRect, CGRect) {
        if axis == .columns {
            let w = r.width * ratio
            return (CGRect(x: r.minX, y: r.minY, width: w, height: r.height),
                    CGRect(x: r.minX + w, y: r.minY, width: r.width - w, height: r.height))
        }
        let h = r.height * ratio
        return (CGRect(x: r.minX, y: r.minY, width: r.width, height: h),
                CGRect(x: r.minX, y: r.minY + h, width: r.width, height: r.height - h))
    }
}

// MARK: - 3.1 Operations, 3.3 cap and minimum, 3.4 frames

extension PaneLayout {
    /// 3.3: at most 6 panes per layout.
    static let maxPanes = 6
    /// 3.3: the minimum pane, in ·s units (the caller scales it with sz()).
    static let minimumPane = CGSize(width: 300, height: 200)
    /// 3.2: every ratio stays in [0.1, 0.9].
    static let ratioRange = 0.1...0.9

    enum Direction { case left, right, up, down }

    /// 3.4: `.tiled` gives every visible pane's frame; `.tooSmall` shows the focused pane alone.
    enum Frames: Equatable {
        case tiled([UUID: CGRect])
        case tooSmall(UUID)
    }

    var panes: [Pane] { tree.panes }
    var order: [UUID] { panes.map(\.id) }

    /// The pane already showing `target`'s session, by identity (3.2).
    func pane(showing target: PaneTarget) -> UUID? {
        panes.first { $0.target?.identity == target.identity }?.id
    }

    /// Splits the focused pane: the new pane (empty, or `target`) goes right or below (#1492: left or above when
    /// `before`) and takes focus. Refused at the cap, for a target already shown, and when the result does not fit `area` (3.3).
    func split(axis: PaneNode.Axis, target: PaneTarget? = nil, before: Bool = false, minimum: CGSize,
               in area: CGRect) -> Result<PaneLayout, PaneRefusal> {
        // A dangling focus would otherwise "split" nothing and focus a pane that is not in the tree.
        guard order.contains(focused) else { return .failure(.noSuchPane) }
        if panes.count >= Self.maxPanes { return .failure(.cap) }
        if let target, let shown = pane(showing: target) { return .failure(.shown(shown)) }
        let new = Pane(id: UUID(), target: target)
        var out = self
        out.zoomed = nil   // 7.3: a split while zoomed unzooms first
        out.tree = tree.replacing(focused) { before ? .split(axis, ratio: 0.5, .leaf(new), .leaf($0)) : .split(axis, ratio: 0.5, .leaf($0), .leaf(new)) }
        guard case .tiled = out.frames(in: area, minimum: minimum, splitsEnabled: true) else { return .failure(.noRoom) }
        out.setFocus(new.id)
        return .success(out)
    }

    /// Closes a pane: its sibling subtree takes the space and, when it was focused, the focus goes to the
    /// sibling's most recently focused pane, else its first in tree order (7.3). The last pane is refused.
    func close(_ id: UUID) -> Result<PaneLayout, PaneRefusal> {
        guard order.contains(id) else { return .failure(.noSuchPane) }
        guard panes.count > 1, let rest = tree.removing(id), let sibling = tree.sibling(of: id) else {
            return .failure(.lastPane)
        }
        var out = self
        out.tree = rest
        out.zoomed = nil   // 7.3: a close while zoomed unzooms first
        out.recent.removeAll { $0 == id }
        if focused == id {
            let ids = sibling.panes.map(\.id)
            if let next = out.recent.first(where: ids.contains) ?? ids.first { out.setFocus(next) }
        }
        return .success(out)
    }

    /// #2848: the layout without the pane that shows `target`, a zoom on another pane kept (as closeBeside, #2807); the
    /// only pane goes empty instead. nil: no pane shows it.
    func without(_ target: PaneTarget) -> PaneLayout? {
        if hides(target) {   // #2792
            var out = self
            out.hidden.removeAll { $0.pane.target == target }
            return out
        }
        guard let id = pane(showing: target) else { return nil }
        guard case var .success(l) = close(id) else { return try? replace(id, target: nil).get() }
        if l.panes.count > 1, zoomed == l.focused { l.zoomed = l.focused }
        return l
    }

    // MARK: a hidden browser pane (#2792)

    func hides(_ target: PaneTarget) -> Bool { hidden.contains { $0.pane.target == target } }

    /// The pane of session `key` itself, or of its own record.
    func sessionPane(_ key: AgentSessionKey) -> UUID? { pane(showing: .session(dir: key.dir, name: key.name)) }

    /// `web` out of the tree, its place kept, and the focus on its session. A zoom on another pane stays, with the focus there.
    /// nil: it is not here, or without its session it would be out of reach. So the only pane never hides.
    func hiding(_ web: PaneTarget) -> PaneLayout? {
        guard let key = web.webOwner, let id = pane(showing: web), let session = sessionPane(key), let place = tree.place(of: id),
              case var .success(out) = close(id) else { return nil }
        if let zoomed, zoomed != id { out.zoomed = zoomed } else { out.setFocus(session) }
        out.hidden.append(HiddenPane(pane: Pane(id: id, target: web), axis: place.axis, ratio: place.ratio, isFirst: place.isFirst, beside: place.beside))
        return out
    }

    /// Back where it was, beside what is left of the panes it was beside; else beside its session, as a new one. The same pane, any
    /// zoom ended, the focus on the session. Refused as `split` is.
    func showing(_ web: PaneTarget, minimum: CGSize, in area: CGRect) -> Result<PaneLayout, PaneRefusal> {
        guard let key = web.webOwner, let h = hidden.first(where: { $0.pane.target == web }), let session = sessionPane(key) else { return .failure(.noSuchPane) }
        if panes.count >= Self.maxPanes { return .failure(.cap) }
        var out = self
        out.hidden.removeAll { $0.pane.target == web }
        out.zoomed = nil
        out.setFocus(session)
        if let back = tree.inserting(h, beside: Set(h.beside).intersection(order)) {
            var there = out
            there.tree = back
            if case .tiled = there.frames(in: area, minimum: minimum, splitsEnabled: true) { return .success(there) }
        }
        return out.beside(session, target: web, minimum: minimum, in: area).map {
            var l = $0
            l.tree = l.tree.mapPanes { $0.target == web ? h.pane : $0 }
            return l
        }
    }

    /// Focuses a pane. While zoomed the zoom moves to it (7.4, OQ-2).
    func focus(_ id: UUID) -> Result<PaneLayout, PaneRefusal> {
        guard order.contains(id) else { return .failure(.noSuchPane) }
        var out = self
        out.setFocus(id)
        return .success(out)
    }

    private mutating func setFocus(_ id: UUID) {
        focused = id
        recent = [id] + recent.filter { $0 != id }
        if zoomed != nil { zoomed = id }
    }

    /// The nearest pane in `direction` from `id` that overlaps it on the other axis; ties go to the most
    /// recently focused, then tree order (QA D3). nil when there is none.
    func neighbour(of id: UUID, direction: Direction, frames: [UUID: CGRect]) -> UUID? {
        guard let from = frames[id] else { return nil }
        let tol: CGFloat = 0.5
        let rank = { (p: UUID) in recent.firstIndex(of: p) ?? recent.count }
        var best: (gap: CGFloat, rank: Int, id: UUID)?
        for p in order where p != id {
            guard let r = frames[p] else { continue }
            let rows = r.minY < from.maxY - tol && r.maxY > from.minY + tol
            let cols = r.minX < from.maxX - tol && r.maxX > from.minX + tol
            let edge: (gap: CGFloat, overlaps: Bool) = switch direction {
            case .left: (from.minX - r.maxX, rows)
            case .right: (r.minX - from.maxX, rows)
            case .up: (from.minY - r.maxY, cols)
            case .down: (r.minY - from.maxY, cols)
            }
            let gap = edge.gap
            guard edge.overlaps, gap > -tol else { continue }
            if let b = best, gap > b.gap - tol, !(abs(gap - b.gap) <= tol && rank(p) < b.rank) { continue }
            best = (gap, rank(p), p)
        }
        return best?.id
    }

    /// ⌘] / ⌘[: the next or previous pane in tree order, wrapping (12.1).
    var next: UUID { cycled(1) }
    var previous: UUID { cycled(-1) }

    private func cycled(_ step: Int) -> UUID {
        let ids = order
        guard let i = ids.firstIndex(of: focused) else { return ids.first ?? focused }
        return ids[(i + step + ids.count) % ids.count]
    }

    /// A divider's ratio: kept in [0.1, 0.9] and, where `area` leaves room, with both sides at or above the
    /// minimum (3.3: a drag clamps at it). `path` names the split (0 = first, 1 = second, from the root).
    func setRatio(path: [Int], _ ratio: Double, minimum: CGSize, in area: CGRect) -> Result<PaneLayout, PaneRefusal> {
        guard let found = tree.locate(path[...], in: area), case let .split(axis, _, a, b) = found.node else {
            return .failure(.noSuchSplit)
        }
        var r = Self.clampRatio(ratio)
        let length = axis == .columns ? found.rect.width : found.rect.height
        if length > 0 {
            let lo = (axis == .columns ? a.minSize(minimum).width : a.minSize(minimum).height) / length
            let hi = 1 - (axis == .columns ? b.minSize(minimum).width : b.minSize(minimum).height) / length
            if lo <= hi { r = Self.clampRatio(min(max(r, lo), hi)) }
        }
        var out = self
        out.tree = tree.updating(path[...]) { _ in .split(axis, ratio: r, a, b) }
        return .success(out)
    }

    /// Equalizes the split at `path` (a divider's double-click); `deep` also every split below it
    /// ("Equalize" in "⋯" is `path: []`, `deep: true`). Ratio = leaves(first) / leaves(both) (QA D1).
    func equalize(path: [Int], deep: Bool = false) -> Result<PaneLayout, PaneRefusal> {
        guard case .split? = tree.locate(path[...], in: .zero)?.node else { return .failure(.noSuchSplit) }
        var out = self
        out.tree = tree.updating(path[...]) { $0.equalized(deep: deep) }
        return .success(out)
    }

    /// ⇧⌘Return: zoom the focused pane, or unzoom. One pane, or a focus on no pane, has nothing to zoom.
    func toggleZoom() -> PaneLayout {
        var out = self
        out.zoomed = zoomed == nil && panes.count > 1 && order.contains(focused) ? focused : nil
        return out
    }

    /// Sets a pane's target (nil empties it). Refused when another pane already shows that session.
    func replace(_ id: UUID, target: PaneTarget?) -> Result<PaneLayout, PaneRefusal> {
        guard order.contains(id) else { return .failure(.noSuchPane) }
        if let target, let shown = pane(showing: target), shown != id { return .failure(.shown(shown)) }
        var out = self
        out.tree = tree.replacing(id) { .leaf(Pane(id: $0.id, target: target)) }
        return .success(out)
    }

    /// #1491: the pane title's switcher: `target` goes into pane `id` (focused or not; the focus is not moved here). A pane
    /// that already shows its session takes `id`'s target in exchange (a swap, so a session is never shown twice);
    /// `id` already showing exactly `target`: unchanged.
    func put(_ target: PaneTarget, in id: UUID) -> Result<PaneLayout, PaneRefusal> {
        guard order.contains(id) else { return .failure(.noSuchPane) }
        let mine = panes.first { $0.id == id }?.target
        if mine == target { return .success(self) }
        var out = self
        if let other = pane(showing: target), other != id {
            out.tree = out.tree.replacing(other) { .leaf(Pane(id: $0.id, target: mine)) }
        }
        out.tree = out.tree.replacing(id) { .leaf(Pane(id: $0.id, target: target)) }
        return .success(out)
    }

    /// #2294: a centre drop of `target` on pane `id`: put, except that on an EMPTY pane a session shown in another pane
    /// MOVES there and its old pane closes (no empty pane is left where it was), as an edge drop's move does.
    func fill(_ target: PaneTarget, in id: UUID) -> Result<PaneLayout, PaneRefusal> {
        guard order.contains(id), panes.first(where: { $0.id == id })?.target == nil,
              let other = pane(showing: target), other != id else { return put(target, in: id) }
        return put(target, in: id).flatMap { $0.close(other) }
    }

    /// Every pane's frame in `area`, or `.tooSmall(focused)` when a pane would fall below `minimum` (3.4).
    /// Zoom is not applied here: the zoomed pane is drawn over the whole area and the tiling stays the
    /// geometry `neighbour` moves the zoom over (7.4). 15.0: with the split gate off a multi-pane layout
    /// shows its focused pane alone, with no chip; the tree is kept as it is.
    func frames(in area: CGRect, minimum: CGSize, splitsEnabled: Bool) -> Frames {
        if !splitsEnabled, panes.count > 1 { return .tiled([focused: area]) }
        var out: [UUID: CGRect] = [:]
        tree.tile(area, into: &out)
        let fits = out.values.allSatisfy { Self.atLeast($0.width, minimum.width) && Self.atLeast($0.height, minimum.height) }
        return fits || panes.count == 1 ? .tiled(out) : .tooSmall(focused)
    }

    /// `v >= m` to a thousandth of a point, so a pane exactly at the minimum fits despite float division.
    static func atLeast(_ v: CGFloat, _ m: CGFloat) -> Bool { (v * 1000).rounded() >= (m * 1000).rounded() }

    static func clampRatio(_ r: Double) -> Double {
        r.isFinite ? min(max(r, ratioRange.lowerBound), ratioRange.upperBound) : 0.5
    }
}

// MARK: - 3.2 Invariants and repair

/// One repair, for the caller to log once. No paths, names or ids in it (QA R6.10).
enum PaneRepair: Equatable {
    case duplicatePaneID, tooManyPanes, duplicateTarget, ratioClamped, danglingFocus, danglingZoom
    /// The zoom is a leaf but not the focused one (keys would go to a hidden pane).
    case zoomNotFocused
    case corruptBlob, noLayouts, tooManyLayouts, duplicateLayoutID, danglingActive, mru
    /// #901 B3 step 2 (R901-s1-a): a stored layout name that `PaneLayoutStore.cleanName` changes.
    case layoutName
    /// #2792: a hidden pane that is no browser pane, doubled, in the tree too or without its session here, or a bad place.
    case hiddenPane
}

extension PaneLayout {
    /// 3.2: 1 to 6 leaves, unique pane ids, no session twice, ratios in [0.1, 0.9], focus on a leaf, zoom nil
    /// or the focused leaf.
    func validate() -> Bool { repaired().repairs.isEmpty }

    /// Repair, never drop (3.2): a later duplicate pane id gets a fresh UUID; leaves beyond 6 go from the
    /// end of tree order in one pass (their sibling takes the space); a later duplicate target becomes an
    /// empty pane; ratios clamp; a dangling focus moves to the first leaf; then a zoom that is not on a
    /// leaf, or not on the (repaired) focus, clears.
    func repaired() -> (layout: PaneLayout, repairs: [PaneRepair]) {
        var out = self, repairs: [PaneRepair] = []
        var ids = Set<UUID>(), dupID = false
        out.tree = out.tree.mapPanes { p in
            if !ids.insert(p.id).inserted { dupID = true; return Pane(id: UUID(), target: p.target) }
            return p
        }
        if dupID { repairs.append(.duplicatePaneID) }
        if out.panes.count > Self.maxPanes {
            var budget = Self.maxPanes
            if let kept = out.tree.keepingFirst(&budget) { out.tree = kept }
            repairs.append(.tooManyPanes)
        }
        var shown = Set<PaneTarget.Identity>(), dupTarget = false
        out.tree = out.tree.mapPanes { p in
            if let t = p.target, !shown.insert(t.identity).inserted { dupTarget = true; return Pane(id: p.id, target: nil) }
            return p
        }
        if dupTarget { repairs.append(.duplicateTarget) }
        var clamped = false
        out.tree = out.tree.mapRatios { r in
            let c = Self.clampRatio(r)
            if c != r { clamped = true }
            return c
        }
        if clamped { repairs.append(.ratioClamped) }
        let leaves = out.order
        if !leaves.contains(out.focused), let first = leaves.first {
            out.focused = first
            repairs.append(.danglingFocus)
        }
        if let z = out.zoomed, !leaves.contains(z) {
            out.zoomed = nil
            repairs.append(.danglingZoom)
        } else if let z = out.zoomed, z != out.focused {
            // 7.4: every operation keeps zoomed == focused; a saved blob need not. Compared with the
            // focus as repaired above, so a zoom on the first leaf survives a focus moved there.
            out.zoomed = nil
            repairs.append(.zoomNotFocused)
        }
        out.recent = out.recent.filter(leaves.contains)
        var taken = Set(leaves), owners = Set<AgentSessionKey>()   // #2792
        let kept = out.hidden.compactMap { h -> HiddenPane? in
            guard let t = h.pane.target, let key = t.webOwner, out.sessionPane(key) != nil, out.pane(showing: t) == nil,
                  owners.insert(key).inserted, taken.insert(h.pane.id).inserted else { return nil }
            var h = h
            h.ratio = Self.clampRatio(h.ratio)
            h.beside = Array(h.beside.prefix(Self.maxPanes))
            return h
        }
        if kept != out.hidden {
            out.hidden = kept
            repairs.append(.hiddenPane)
        }
        return (out, repairs)
    }
}

// MARK: - 4.1 resolve, 4.1a the lastLive map, 15.0 the split gate

/// What a pane's target resolves to right now (4.1).
enum PaneContent: Equatable {
    case live(AgentSession)
    case history(DchHistoryRecord)
    case notRunning(AgentSessionKey)
    case removed(PaneTarget)
    /// #2848: the browser pane of a session, running or not.
    case web(AgentSessionKey)
}

/// The last live sight of a pane's `.session` target (4.1a). Never persisted.
struct LastLive: Hashable {
    /// The store poll's time of the publish that listed it live.
    var at: TimeInterval
    /// AgentSession.claudeSessionID at that publish; "" when none.
    var claudeSessionID: String
}

enum AgentPaneLayout {
    /// 15.0: split creation (Go > Split Right / Split Down). #1477 (Phase C): on for everyone, now that terminal panes
    /// work in splits. Not user facing: no defaults key; rows set it and restore it.
    @MainActor static var splitsEnabled = true

    /// AgentWindowModel.recordSlack (65 s): that one is @MainActor-isolated, so a nonisolated default
    /// argument cannot read it. A test pins the two equal.
    static let recordSlack: TimeInterval = 65

    /// 4.1a, QA 669 INFO-N7: a pane of a layout. Pane ids are unique per layout only (a Duplicate may copy them), so
    /// the lastLive map is keyed by the layout and the pane (#831 A2).
    struct PaneSlot: Hashable {
        var layout: UUID
        var pane: UUID
    }

    /// 4.1a: the window model's [layout and pane: LastLive].
    typealias LastLiveMap = [PaneSlot: LastLive]

    /// 4.1. Pure: reads no file, runs nothing. `lastLive` is this pane's entry in the map, nil when none.
    static func resolve(_ target: PaneTarget, sessions: [AgentSession], history: [DchHistoryRecord],
                        lastLive: LastLive?, slack: TimeInterval = AgentPaneLayout.recordSlack,
                        farListed: Bool = false) -> PaneContent {
        switch target {
        case let .session(dir, name):
            let key = AgentSessionKey(dir: dir, name: name)
            if let s = sessions.first(where: { $0.key == key }) { return .live(s) }
            // Only a pane that saw this instance live can tell which record is its own (QA #669 F1).
            if let l = lastLive,
               let r = history.filter({ $0.key == key && matches($0, l, slack: slack) }).max(by: { $0.lastSeen < $1.lastSeen }) {
                return .history(r)
            }
            return .notRunning(key)
        case let .history(dir, id, seen):
            let rid = AgentSessionKey(dir: dir, name: id)
            if let r = history.first(where: { $0.id == rid && (seen == nil || $0.lastSeen == seen) }) { return .history(r) }
            // QA INFO-14: a cold start under the name moved the name's own record aside to <name>.<ended>.
            if let seen, let r = history.first(where: { $0.key == rid && $0.isAside && $0.lastSeen == seen }) {
                return .history(r)
            }
            return .removed(target)
        case let .remote(host, name):
            // #3289: a listed one is drawn by its row (AgentWindowModel.focusedRemote, paneRemote); one that left the list
            // shows its own record, found by the rule of a session here.
            let key = AgentSessionKey(dir: "@" + host, name: name)
            if !farListed, let l = lastLive,
               let r = history.filter({ $0.key == key && matches($0, l, slack: slack) }).max(by: { $0.lastSeen < $1.lastSeen }) {
                return .history(r)
            }
            return .notRunning(key)
        case let .web(dir, name):
            return .web(AgentSessionKey(dir: dir, name: name))   // whatever became of the session: its pages stay
        }
    }

    /// 4.1 `matches` (QA #669 INFO-N8): the record was last seen within `slack` of the last live sight AND,
    /// when both Claude session ids are set, they are equal. One id unset: the time rule alone. The time
    /// rule always holds for the instance's own record, so a hand `claude --resume <id>` that leaves an
    /// older aside record with the same id cannot bind that record.
    static func matches(_ r: DchHistoryRecord, _ l: LastLive, slack: TimeInterval = AgentPaneLayout.recordSlack) -> Bool {
        guard r.lastSeen >= l.at - slack else { return false }
        if let sid = r.agent?.sessionID, !sid.isEmpty, !l.claudeSessionID.isEmpty { return sid == l.claudeSessionID }
        return true
    }

    /// 4.1a: stamps every visible pane of `layout` whose `.session` target is live in this publish, with the store
    /// poll's time `at` (never a later refresh's).
    static func stamp(_ map: LastLiveMap, layout: UUID, panes: [Pane], visible: Set<UUID>, sessions: [AgentSession],
                      at: TimeInterval) -> LastLiveMap {
        var out = map
        for p in panes where visible.contains(p.id) {
            guard case let .session(dir, name)? = p.target,
                  let s = sessions.first(where: { $0.key == AgentSessionKey(dir: dir, name: name) }) else { continue }
            out[PaneSlot(layout: layout, pane: p.id)] = LastLive(at: at, claudeSessionID: s.claudeSessionID ?? "")
        }
        return out
    }

    /// #3289: `stamp` for the panes on a session of another Mac, by a list that came. A stale row is no sight of it; the
    /// list says no Claude session id, so the time alone tells its record. `fresh`: only panes with no sight yet.
    static func stampFar(_ map: LastLiveMap, layout: UUID, panes: [Pane], visible: Set<UUID>, sessions: [AgentSidebar.Remote],
                         at: TimeInterval, fresh: Bool = false) -> LastLiveMap {
        var out = map
        for p in panes where visible.contains(p.id) {
            let slot = PaneSlot(layout: layout, pane: p.id)
            guard case let .remote(host, name)? = p.target, !(fresh && out[slot] != nil),
                  sessions.contains(where: { $0.host == host && $0.name == name && !$0.stale }) else { continue }
            out[slot] = LastLive(at: at, claudeSessionID: "")
        }
        return out
    }

    /// 4.1a: entries for panes in no layout are dropped (store load, layout or pane delete).
    static func pruned(_ map: LastLiveMap, keeping store: PaneLayoutStore) -> LastLiveMap {
        let slots = Set(store.layouts.flatMap { l in l.order.map { PaneSlot(layout: l.id, pane: $0) } })
        return map.filter { slots.contains($0.key) }
    }

    /// 4.1a, QA 794 rider 3: `old` became `new`; a pane of it that closed or now has another target loses its entry
    /// (a new target has no last sight). Other layouts' entries, and panes `old` does not hold, are kept.
    static func retargeted(_ map: LastLiveMap, from old: PaneLayout, to new: PaneLayout) -> LastLiveMap {
        let was = Dictionary(old.panes.map { ($0.id, $0.target) }, uniquingKeysWith: { a, _ in a })
        let now = Dictionary(new.panes.map { ($0.id, $0.target) }, uniquingKeysWith: { a, _ in a })
        return map.filter { slot, _ in
            guard slot.layout == old.id, let before = was[slot.pane] else { return true }
            return now[slot.pane] == .some(before)
        }
    }
}

// MARK: - 7.1 The browse rule

extension PaneLayout {
    enum Placement { case focused, side }

    /// `show(row, placement)`: (1) a session or record already shown focuses its pane; (2) `.focused` puts it
    /// in the focused pane; (3) `.side` splits the focused pane along its longer side (a tie gives columns),
    /// refused at the cap or below the minimum. With the split gate off `.side` acts as `.focused` (15.0).
    func show(_ target: PaneTarget, placement: Placement, minimum: CGSize, in area: CGRect,
              splitsEnabled: Bool) -> Result<PaneLayout, PaneRefusal> {
        let plain = placement == .focused || !splitsEnabled
        // #580: a plain click may swap the focused pane between a session and the name's own record (#831 A2: the
        // window's follow-to-History does); anywhere else, or to the side, the pane already showing it takes focus.
        if let shown = pane(showing: target), shown != focused || !plain { return focus(shown) }
        guard !plain else { return replace(focused, target: target) }
        var r = area
        if case let .tiled(f) = frames(in: area, minimum: minimum, splitsEnabled: true), let mine = f[focused] { r = mine }
        return split(axis: r.width >= r.height ? .columns : .rows, target: target, minimum: minimum, in: area)
    }

    /// #2789 (ctl layout.beside): `target` in a new pane after pane `id`, split along `id`'s longer side by `show`'s own
    /// `.side` rule, with the focus and the recency as they were (the new pane was never focused, so it is in no
    /// `recent`). A target already shown changes nothing. Refused as `split` is.
    func beside(_ id: UUID, target: PaneTarget, minimum: CGSize, in area: CGRect) -> Result<PaneLayout, PaneRefusal> {
        guard pane(showing: target) == nil else { return .success(self) }
        return focus(id).flatMap { $0.show(target, placement: .side, minimum: minimum, in: area, splitsEnabled: true) }.map {
            var out = $0
            out.focused = focused
            out.recent = recent
            return out
        }
    }

    /// Walking the list (7.1, OQ-1): the next navigable row after the focused pane's (before it when
    /// `down` is false), skipping rows shown in ANOTHER pane. nil = the step is a no-op: never a wrap.
    /// A focused pane showing no row starts before the first (after the last) row.
    func walk(_ rows: [PaneTarget], down: Bool) -> PaneTarget? {
        let mine = panes.first { $0.id == focused }?.target?.identity
        let elsewhere = Set(panes.filter { $0.id != focused }.compactMap { $0.target?.identity })
        let ids = rows.map(\.identity)
        var i = mine.flatMap { ids.firstIndex(of: $0) } ?? (down ? -1 : ids.count)
        for _ in ids.indices {
            i += down ? 1 : -1
            guard ids.indices.contains(i) else { return nil }
            if !elsewhere.contains(ids[i]) { return rows[i] }
        }
        return nil
    }
}

// MARK: - #1492 A sidebar row dropped on a pane

extension PaneNode {
    /// #2275: the same shape, axes, ratios and targets as `o`, pane ids aside.
    func looksLike(_ o: PaneNode) -> Bool {
        switch (self, o) {
        case let (.leaf(a), .leaf(b)): a.target == b.target
        case let (.split(x, r, a1, a2), .split(y, q, b1, b2)): x == y && r == q && a1.looksLike(b1) && a2.looksLike(b2)
        default: false
        }
    }
}

/// Where a drop lands in a pane: the centre (replace) or an edge band (split on that side).
enum PaneDropZone: Hashable {
    case centre
    case edge(PaneLayout.Direction)
}

extension PaneLayout {
    /// The edge band's depth: a third of the pane's side, no cap, so the centre is the middle third (#2148, operator: the
    /// centre took ~80% of a large pane and an edge drop needed the far side).
    static func dropBand(_ side: CGFloat) -> CGFloat { side / 3 }

    /// The zone of point `p` in a pane of `size` (top-left origin). A corner, inside two bands, goes to the edge it is
    /// deeper into relative to that band (the smaller distance / band); an exact tie goes left or right before up or down.
    static func dropZone(at p: CGPoint, in size: CGSize) -> PaneDropZone {
        let bw = dropBand(size.width), bh = dropBand(size.height)
        guard bw > 0, bh > 0, p.x.isFinite, p.y.isFinite else { return .centre }
        let depth: [(Direction, CGFloat)] = [(.left, p.x / bw), (.right, (size.width - p.x) / bw),
                                             (.up, p.y / bh), (.down, (size.height - p.y) / bh)]
        guard let near = depth.filter({ $0.1 < 1 }).min(by: { $0.1 < $1.1 }) else { return .centre }
        return .edge(near.0)
    }

    /// The indicator's rect for `zone` in a pane of `size`: the edge band, or the pane inside the four bands.
    static func dropRect(_ zone: PaneDropZone, in size: CGSize) -> CGRect {
        let bw = dropBand(size.width), bh = dropBand(size.height)
        switch zone {
        case .centre: return CGRect(origin: .zero, size: size).insetBy(dx: bw, dy: bh)
        case .edge(.left): return CGRect(x: 0, y: 0, width: bw, height: size.height)
        case .edge(.right): return CGRect(x: size.width - bw, y: 0, width: bw, height: size.height)
        case .edge(.up): return CGRect(x: 0, y: 0, width: size.width, height: bh)
        case .edge(.down): return CGRect(x: 0, y: size.height - bh, width: size.width, height: bh)
        }
    }

    /// #2275: the same panes on screen as `o`: the tree's shape, axes, ratios and targets, and which pane (by place) is
    /// zoomed; pane ids, the focus and the name aside (a drop that only focuses changes nothing the person sees).
    func looksLike(_ o: PaneLayout) -> Bool {
        tree.looksLike(o.tree) && zoomed.flatMap { order.firstIndex(of: $0) } == o.zoomed.flatMap { o.order.firstIndex(of: $0) }
    }

    /// An edge drop of `target` on pane `id`: `id` splits on `side` with `target` in the new pane, which takes focus.
    /// A session already shown in another pane MOVES (#1492): that pane is closed first, on a copy, so a refused split
    /// (the cap cannot refuse it: the close frees the slot; no room can) refuses the whole drop and changes nothing. Dropped
    /// on an edge of its own pane it only focuses it. Refused as `split` is. (Open to the Side, `show`, still only focuses.)
    func split(_ id: UUID, side: Direction, target: PaneTarget, minimum: CGSize, in area: CGRect) -> Result<PaneLayout, PaneRefusal> {
        split(id, side: side, target: target, moving: pane(showing: target), minimum: minimum, in: area)
    }

    /// #1927: the same with the pane that moves named: the one showing `target`, or an empty pane dragged by its header
    /// (`target` nil: the new pane is empty too).
    func split(_ id: UUID, side: Direction, target: PaneTarget?, moving: UUID?, minimum: CGSize, in area: CGRect) -> Result<PaneLayout, PaneRefusal> {
        var rest = self
        if let shown = moving {
            if shown == id { return focus(id) }
            switch close(shown) {
            case let .success(closed): rest = closed
            case let .failure(r): return .failure(r)
            }
        }
        guard case let .success(base) = rest.focus(id) else { return .failure(.noSuchPane) }
        return base.split(axis: side == .left || side == .right ? .columns : .rows, target: target,
                          before: side == .left || side == .up, minimum: minimum, in: area)
    }
}

// MARK: - 8.1 / 8.2 The layout store

/// Every layout of the window, as one versioned blob: {"v", "active", "mru", "layouts"} (8.2).
struct PaneLayoutStore: Hashable {
    static let version = 1
    /// 8.1: at most 9 (⌘1..9).
    static let maxLayouts = 9

    /// The ⌘1..9 order.
    var layouts: [PaneLayout]
    var active: UUID
    /// Layout ids, most recently active first (⌃Tab switches to the second).
    var mru: [UUID]

    /// 8.1: one layout of one empty pane that follows the sidebar.
    static func makeDefault() -> PaneLayoutStore {
        let l = PaneLayout.single()
        return PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id])
    }

    /// ⌃Tab's target: the layout active before this one.
    var previous: UUID? { mru.dropFirst().first }

    /// A switch: `id` becomes active and the front of the MRU.
    func activate(_ id: UUID) -> Result<PaneLayoutStore, PaneRefusal> {
        guard layouts.contains(where: { $0.id == id }) else { return .failure(.noSuchLayout) }
        var out = self
        out.active = id
        out.mru = [id] + mru.filter { $0 != id }
        return .success(out)
    }

    /// New / Duplicate: refused at 9 layouts, and for a layout id the store already holds (QA 794 rider 2).
    func adding(_ layout: PaneLayout) -> Result<PaneLayoutStore, PaneRefusal> {
        guard layouts.count < Self.maxLayouts else { return .failure(.layoutCap) }
        guard !layouts.contains(where: { $0.id == layout.id }) else { return .failure(.layoutExists) }
        var out = self
        out.layouts.append(layout)
        return .success(out)
    }

    /// Delete: refused on the last layout. A deleted active layout hands over to the MRU's next.
    func deleting(_ id: UUID) -> Result<PaneLayoutStore, PaneRefusal> {
        guard layouts.contains(where: { $0.id == id }) else { return .failure(.noSuchLayout) }
        guard layouts.count > 1 else { return .failure(.lastLayout) }
        var out = self
        out.layouts.removeAll { $0.id == id }
        out.mru.removeAll { $0 == id }
        if active == id, let next = out.mru.first ?? out.layouts.first?.id {
            out.active = next
            out.mru = [next] + out.mru.filter { $0 != next }
        }
        return .success(out)
    }

    /// 8.1 autosave: the store with `l` saved as the active layout: replaced in place when the store holds its id,
    /// else added. nil at the 9-layout cap (nowhere to save it).
    func storing(_ l: PaneLayout) -> PaneLayoutStore? {
        var out = self
        if let i = layouts.firstIndex(where: { $0.id == l.id }) {
            out.layouts[i] = l
        } else {
            guard case let .success(added) = adding(l) else { return nil }
            out = added
        }
        guard case let .success(active) = out.activate(l.id) else { return nil }
        return active
    }

    /// The active layout (decode() and every operation keep `active` among `layouts`; the first as a fallback).
    var activeLayout: PaneLayout? { layouts.first { $0.id == active } ?? layouts.first }

    /// #2848: the sessions with a browser pane in any layout; #2792: hidden or not.
    var webOwners: Set<AgentSessionKey> { Set(layouts.flatMap { $0.panes + $0.hidden.map(\.pane) }.compactMap { $0.target?.webOwner }) }

    /// #901 B3 step 1: the longest layout name, in characters (8.1 is silent; a Layouts row and the band show it).
    static let maxNameLength = 64

    /// 8.1 Rename: a name is outside data. Whitespace runs (line breaks included) become one space; every scalar
    /// `OutsideText.isUnseen` refuses goes (fillers such as U+3164 and U+2800 too), except a ZWJ or VS16 inside an
    /// emoji (`keepsJoiner`, Theme.cleanLabel's rule); combining marks are capped per base (`OutsideText.capMarks`); the
    /// ends are trimmed, at most `maxNameLength` characters; empty is nil (automatic). Bounded work on any input: at
    /// most 16 scalars per kept character are read. decode() cleans every stored name with it (R901-s1-a).
    static func cleanName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var scalars = String.UnicodeScalarView(), space = false
        var it = raw.unicodeScalars.prefix(maxNameLength * 16).makeIterator()
        var next = it.next()
        while let s = next {
            next = it.next()
            if s.properties.isWhitespace { space = !scalars.isEmpty; continue }
            guard keepsJoiner(s, after: space ? " " : scalars.last, before: next) else { continue }
            if space { scalars.append(" "); space = false }
            scalars.append(s)
        }
        // capped after the drop, as OutsideText.shown does: a dropped scalar between two groups of marks joins them
        // R901-s2-q1: one Character (a ZWJ chain, a jamo run) keeps at most Theme's per-Character scalar cap; a cut
        // chain keeps no dangling joiner. The second cap stops at a Character the cut pieces could still re-join into.
        var cut = String.UnicodeScalarView()
        for ch in OutsideText.capMarks(String(scalars)) {
            var s = ch.unicodeScalars.prefix(ThemeVariant.labelCharScalarMax)
            while s.last == "\u{200D}" { s = s.dropLast() }
            cut.append(contentsOf: s)
        }
        let capped = String(cut).prefix { $0.unicodeScalars.count <= ThemeVariant.labelCharScalarMax }
        let name = String(capped.prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// R901-s1-q1: Theme.keeps (private there) in the same form: a ZWJ only between two emoji, a VS16 only where it
    /// changes the look; every other scalar kept unless `OutsideText.isUnseen`. Two names never differ by an unseen joiner.
    private static func keepsJoiner(_ c: Unicode.Scalar, after prev: Unicode.Scalar?, before next: Unicode.Scalar?) -> Bool {
        func pictograph(_ s: Unicode.Scalar?) -> Bool { s.map { $0.properties.isEmoji && !$0.isASCII } ?? false }
        switch c {
        case "\u{200D}":
            return (pictograph(prev) || prev == "\u{FE0F}") && pictograph(next)
        case "\u{FE0F}":
            guard let p = prev, p.properties.isEmoji else { return false }
            return p.isASCII ? next == "\u{20E3}" : !p.properties.isEmojiPresentation
        default:
            return !OutsideText.isUnseen(c)
        }
    }

    /// 8.1: a nil name is automatic: the pane titles joined with " + ", middle-truncated to `maxNameLength`.
    static func automaticName(_ titles: [String]) -> String {
        let joined = titles.compactMap(cleanName).joined(separator: " + ")
        guard joined.count > maxNameLength else { return joined }
        let head = (maxNameLength - 1) / 2
        return String(joined.prefix(head)) + "…" + String(joined.suffix(maxNameLength - 1 - head))
    }

    /// Duplicate's name (8.1 is silent; B3 step 1's choice): automatic stays automatic; a set name gets " 2", or the
    /// first free number, so two layouts never share a set name. 9 layouts hold at most 8 others: 2...10 has a free one.
    func duplicateName(of name: String?) -> String? {
        guard let name else { return nil }
        let taken = Set(layouts.compactMap(\.name))
        for n in 2...(Self.maxLayouts + 1) {
            let suffix = " \(n)"
            let c = String(name.prefix(Self.maxNameLength - suffix.count)).trimmingCharacters(in: .whitespaces) + suffix
            if !taken.contains(c) { return c }
        }
        return nil
    }

    private struct Blob: Codable {
        var v: Int?
        var active: UUID?
        var mru: [UUID]?
        var layouts: [PaneLayout]
    }

    private struct Probe: Decodable { var v: Int? }

    /// The largest blob decoded. A full store (9 layouts of 6 panes with long paths) is a few tens of KB;
    /// anything over this is corrupt, refused before any JSON work.
    static let maxBlobBytes = 1 << 20

    /// QA 794 rider 1: the deepest `{`/`[` nesting decoded. A full layout sits about 10 deep (6 panes, every split on
    /// one side) and repair cuts leaves past 6, so 64 leaves room for a blob it repairs; anything deeper is corrupt,
    /// refused before the JSON parser or the tree decoder recurses into it.
    static let maxNesting = 64

    /// The deepest `{`/`[` nesting of `data` outside strings, in one iterative pass: no recursion, whatever the bytes.
    static func nesting(_ data: Data) -> Int {
        var depth = 0, deepest = 0, inString = false, escaped = false
        for b in data {
            if inString {
                if escaped { escaped = false } else if b == 0x5C { escaped = true } else if b == 0x22 { inString = false }
            } else if b == 0x22 {
                inString = true
            } else if b == 0x7B || b == 0x5B {
                depth += 1
                deepest = max(deepest, depth)
            } else if b == 0x7D || b == 0x5D {
                depth -= 1
            }
        }
        return deepest
    }

    /// The blob's "v" is newer than this build's (8.2: kept in the backup key before this build writes). False for a
    /// blob over the size or nesting cap, or holding a NUL byte (R899-1): those are read as nothing, never parsed.
    static func isNewer(_ data: Data) -> Bool {
        guard data.count <= maxBlobBytes, !data.contains(0), nesting(data) <= maxNesting else { return false }
        return ((try? JSONDecoder().decode(Probe.self, from: data))?.v ?? 0) > version
    }

    /// Tolerant decode (8.2): unknown fields ignored, missing optional ones nil, every layout repaired (3.2),
    /// never dropped. nil data is the default store; a corrupt, oversized or too deeply nested blob is the default
    /// store with `.corruptBlob`. `needsBackup`: the caller copies the raw bytes once to the backup key before its
    /// first write. True for a blob whose "v" is newer than this build's, and for any non-empty blob that
    /// does not decode (or is over `maxBlobBytes` or `maxNesting`), so one bad field never costs the user their
    /// layouts. nil and empty data: false (nothing to keep).
    static func decode(_ data: Data?) -> (store: PaneLayoutStore, repairs: [PaneRepair], needsBackup: Bool) {
        guard let data else { return (makeDefault(), [], false) }
        if data.count > maxBlobBytes { return (makeDefault(), [.corruptBlob], true) }
        // R899-1: UTF-8 JSON never holds a raw NUL; UTF-16/32 (which JSONDecoder reads) do, and fool the byte scan.
        if data.contains(0) { return (makeDefault(), [.corruptBlob], true) }
        if nesting(data) > maxNesting { return (makeDefault(), [.corruptBlob], true) }
        let needsBackup = isNewer(data)
        guard let blob = try? JSONDecoder().decode(Blob.self, from: data) else {
            return (makeDefault(), [.corruptBlob], !data.isEmpty)
        }
        var repairs: [PaneRepair] = [], layouts: [PaneLayout] = [], ids = Set<UUID>()
        if blob.layouts.count > maxLayouts { repairs.append(.tooManyLayouts) }
        for decoded in blob.layouts.prefix(maxLayouts) {
            let fixed = decoded.repaired()
            var l = fixed.layout
            repairs += fixed.repairs
            // R901-s1-a: a stored name is outside data (a hand-edited or older blob): cleaned like a Rename.
            let name = cleanName(l.name)
            if name != l.name {
                l.name = name
                repairs.append(.layoutName)
            }
            if !ids.insert(l.id).inserted {
                l = PaneLayout(id: UUID(), name: l.name, tree: l.tree, focused: l.focused, zoomed: l.zoomed, hidden: l.hidden)
                ids.insert(l.id)
                repairs.append(.duplicateLayoutID)
            }
            layouts.append(l)
        }
        guard let first = layouts.first else { return (makeDefault(), [.noLayouts], needsBackup) }
        var active = first.id
        if let a = blob.active, ids.contains(a) { active = a } else if blob.active != nil { repairs.append(.danglingActive) }
        var seen = Set<UUID>()
        let mru = ([active] + (blob.mru ?? []).filter(ids.contains)).filter { seen.insert($0).inserted }
        if let m = blob.mru, m != mru { repairs.append(.mru) }
        return (PaneLayoutStore(layouts: layouts, active: active, mru: mru), repairs, needsBackup)
    }

    /// The blob (8.2), keys sorted. Throws only on a value JSON cannot hold; the caller then writes nothing.
    func encode() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(Blob(v: Self.version, active: active, mru: mru, layouts: layouts))
    }
}

// MARK: - 12 Keys (pure; Phase B2 routes them)

/// What a pane key asks for (12.1). Data only: the window acts on it.
enum PaneAction: Equatable {
    /// ⌘D: `.columns` (the new pane to the right); ⇧⌘D: `.rows` (below).
    case split(PaneNode.Axis)
    /// ⌥⌘arrows: the neighbour that way (a zoom moves with it, 7.4).
    case focus(PaneLayout.Direction)
    /// ⌘] (+1) and ⌘[ (-1): the next or previous pane in tree order, wrapping.
    case cycle(Int)
    /// ⌘W with more than one pane (with one, ⌘W closes the window as before #831).
    case closePane
    /// ⇧⌘Return.
    case zoom
    /// ⌃1…⌃9: layout N.
    case layout(Int)
    /// ⌃Tab: the MRU pair.
    case previousLayout
    /// ⌘J: the next session that needs you.
    case nextNeedsYou
    /// ⌃⌘S.
    case toggleSidebar
    /// Plain arrows and Return for the sidebar walk (7.1).
    case sidebar
}

/// 12: every new pane key through one pure function, shaped like `AgentsNSWindow.route`. nil: not a pane
/// key here, so the key behaves as before #831 (the window's own route, the first responder).
enum PaneKeys {
    /// 7.2: which side takes the plain keys (B1 replaces `sidebarFocused` with it).
    enum KeyFocus { case sidebar, pane }

    struct Context {
        var responder: AgentsNSWindow.ResponderKind
        var keyFocus: KeyFocus
        /// The active layout's pane count.
        var panes: Int
        /// 15.0: the caller passes `AgentPaneLayout.splitsEnabled`.
        var splitsEnabled: Bool
    }

    /// The letters follow #882's chord rule (`AgentsNSWindow.chordLetter`: the Command-modified Latin letter on a
    /// Cyrillic or Greek layout, the typed letter on Dvorak, never the key position); digits and arrows go by key
    /// code, as #1110's Command-1...9 do. Modifiers must match exactly, so Option-Command-1 (#1470: row 10) is never Command-1.
    @MainActor
    static func action(for event: NSEvent, context c: Context) -> PaneAction? {
        guard event.type == .keyDown else { return nil }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = AgentsNSWindow.chordLetter(event)
        let many = c.panes > 1
        switch mods {
        case [.command]:
            switch key {
            case "d": return c.splitsEnabled ? .split(.columns) : nil
            case "w": return many ? .closePane : nil
            case "]": return many ? .cycle(1) : nil
            case "[": return many ? .cycle(-1) : nil
            case "j": return .nextNeedsYou
            default: return nil
            }
        case [.command, .shift]:
            if event.keyCode == 36 || event.keyCode == 76 { return many ? .zoom : nil }
            switch key {
            case "d": return c.splitsEnabled ? .split(.rows) : nil
            default: return nil
            }
        case [.command, .option]:
            let d: [UInt16: PaneLayout.Direction] = [123: .left, 124: .right, 125: .down, 126: .up]
            return many ? d[event.keyCode].map(PaneAction.focus) : nil
        case [.control]:
            // #901 B3 step 3 (OQ-128 default): ⌃1…⌃9 and ⌃Tab; ⌘1…⌘9 stay #1110's row jump. Gate off: nil, as today.
            guard c.splitsEnabled else { return nil }
            if let n = AgentsNSWindow.digit(event.keyCode) { return .layout(n) }
            return event.keyCode == 48 ? .previousLayout : nil
        case [.control, .command]:
            // R900-1: ⌃ turns `characters` into a control character, so on a Cyrillic or Greek layout the letter rule
            // only sees the layout's own letter; the S key's code (kVK_ANSI_S) decides then, never over a Latin letter.
            return key == "s" || (event.keyCode == 1 && key?.allSatisfy(\.isASCII) != true) ? .toggleSidebar : nil
        case []:
            guard c.keyFocus == .sidebar, c.responder == .other, [126, 125, 123, 124, 36, 76].contains(event.keyCode) else {
                return nil
            }
            return .sidebar
        default:
            return nil
        }
    }

    /// #900 B2 step 1: the tree keys the window acts on (split, close, focus by direction and by order, zoom). 15.0: with
    /// the split gate off nil before the event is read, so every chord stays what it was before #831. The rename field
    /// (#829 G4) keeps today's routes too: ⌘W there closes the window, as before. The New session form (#887) keeps
    /// them for every key but ⌘W: #1658, with several panes ⌘W closes the focused pane, the form with it.
    /// Step 4: ⌃⌘S (the sidebar) joins, behind the same gate; ⌃1…9 and ⌃Tab (sendEvent), ⌘J in B3; ⇧⌘T in C.
    @MainActor
    static func treeAction(for event: NSEvent, context c: Context, renaming: Bool, form: Bool) -> PaneAction? {
        guard c.splitsEnabled, !renaming else { return nil }
        switch action(for: event, context: c) {
        case .closePane?: return .closePane
        case let a? where !form && (a.isTreeEdit || a == .toggleSidebar): return a
        default: return nil
        }
    }
}

extension PaneAction {
    var isTreeEdit: Bool {
        switch self {
        case .split, .closePane, .focus, .cycle, .zoom: true
        default: false
        }
    }
}
