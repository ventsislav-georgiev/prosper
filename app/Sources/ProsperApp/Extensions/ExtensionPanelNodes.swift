import Foundation

// #2621 (docs/extension-api-v2.md section 8, phase 2b): the board root and the node kinds a live panel's tree may hold.
// Prosper's own small set; every field is a value or a named token (never points or colours). Decoding is the trust
// boundary: an unknown kind, a missing field or a bad token rejects the tree, and the limits (depth, node count,
// string and id length) cut it instead: the excess nodes are dropped, strings are truncated, and ExtensionPanels writes
// one line about it to the extension's log.

// MARK: - Tokens

/// The gap between children: a name, never points (the view maps it to the theme's scaled sizes).
enum PanelSpacing: String, Equatable, Sendable { case none, small, medium, large }
/// What a coloured element means; the view picks the theme's colour for it.
enum PanelTone: String, Equatable, Sendable { case neutral, positive, warning, critical }
/// How much a card stands out.
enum PanelEmphasis: String, Equatable, Sendable { case subtle, normal, strong }
enum PanelAxis: String, Equatable, Sendable { case vertical, horizontal }
/// A session's state, in dch's own words.
enum PanelState: String, Equatable, Sendable { case idle, working, blocked, done }
/// One stage of a gate.
enum PanelStageState: String, Equatable, Sendable { case pending, active, passed, failed }

// MARK: - Limits

/// #2621: one tree's limits and what decoding cut from it. Rides in the JSONDecoder's userInfo; a decode without it
/// (a v1 view command) ignores every panel node, as v1 always ignored unknown keys.
final class PanelBudget: @unchecked Sendable {   // one decode, one thread: it rides in userInfo
    static let maxDepth = 8
    static let maxNodes = 200
    static let maxString = 4_000
    static let maxID = 64
    static let key = CodingUserInfoKey(rawValue: "prosper.panelBudget")!

    /// The depth of the node being decoded; the root (list, detail, grid or board) is 1.
    var depth = 1
    /// Nodes kept so far (gate stages and detail rows count as nodes too).
    var nodes = 0
    var droppedDeep = 0
    var droppedOver = 0
    var cutStrings = 0
    var cutIDs = 0

    static func of(_ decoder: Decoder) -> PanelBudget? { decoder.userInfo[key] as? PanelBudget }

    /// `s` cut to maxString characters.
    func text(_ s: String) -> String { cut(s, Self.maxString, &cutStrings) }
    /// `s` cut to maxID characters.
    func id(_ s: String) -> String { cut(s, Self.maxID, &cutIDs) }

    // #2648: a "character" here is a Unicode scalar, not a Character (grapheme): one grapheme may carry any number of
    // combining marks, so a Character count let a single 400 KB grapheme through. A scalar cut may end a grapheme
    // early (a base letter keeps fewer marks) but never splits a scalar, and plain or CJK text counts the same.
    private func cut(_ s: String, _ limit: Int, _ counter: inout Int) -> String {
        // A string of at most `limit` UTF-8 bytes holds at most `limit` scalars: no count of a long string needed.
        if s.utf8.count <= limit || s.unicodeScalars.count <= limit { return s }
        counter += 1
        return Self.prefix(s, limit)
    }

    /// The first `limit` Unicode scalars of `s` (all of it when shorter).
    static func prefix(_ s: String, _ limit: Int) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.prefix(limit)))
    }

    /// True when the next node may be kept; else counts it as dropped (past the depth, or past the count).
    func admit() -> Bool {
        if depth >= Self.maxDepth { droppedDeep += 1; return false }
        if nodes >= Self.maxNodes { droppedOver += 1; return false }
        return true
    }

    /// The one log line for a cut tree; nil when nothing was cut.
    var summary: String? {
        var parts: [String] = []
        if droppedDeep > 0 { parts.append("\(droppedDeep) node(s) past depth \(Self.maxDepth) dropped") }
        if droppedOver > 0 { parts.append("\(droppedOver) node(s) past \(Self.maxNodes) dropped") }
        if cutStrings > 0 { parts.append("\(cutStrings) string(s) cut to \(Self.maxString) characters") }
        if cutIDs > 0 { parts.append("\(cutIDs) id(s) cut to \(Self.maxID) characters") }
        return parts.isEmpty ? nil : "tree cut to the panel limits: " + parts.joined(separator: ", ")
    }
}

// MARK: - Nodes

struct PanelStack: Equatable { let axis: PanelAxis; let spacing: PanelSpacing; let children: [PanelNode] }
struct PanelText: Equatable { let text: String; let markdown: Bool }
struct PanelValue: Equatable { let value: String; let label: String?; let tone: PanelTone }
struct PanelMeta: Equatable { let text: String }
struct PanelHeader: Equatable { let title: String; let subtitle: String? }
/// `accent` is a session name: the card's edge takes that session's accent colour.
struct PanelCard: Equatable {
    let title: String?; let emphasis: PanelEmphasis; let accent: String?; let tone: PanelTone; let children: [PanelNode]
}
struct PanelSession: Equatable { let name: String; let state: PanelState?; let detail: String? }
struct PanelBadge: Equatable { let text: String; let tone: PanelTone }
struct PanelStateNode: Equatable { let state: PanelState; let label: String? }
struct PanelStatus: Equatable { let text: String; let tone: PanelTone }
/// `url` is http or https with a host; anything else is rejected when the tree is decoded.
struct PanelLink: Equatable { let title: String; let url: URL }
struct PanelEmpty: Equatable { let title: String?; let text: String? }
struct PanelDisclosure: Equatable { let title: String; let expanded: Bool; let children: [PanelNode] }
struct PanelStage: Equatable { let title: String; let state: PanelStageState }
struct PanelGate: Equatable { let title: String?; let stages: [PanelStage] }
/// A press fires `panel.action {view, action, value?}`.
struct PanelButton: Equatable { let title: String; let action: String; let value: String?; let tone: PanelTone }
struct PanelRow: Equatable { let label: String; let value: String }
struct PanelDetail: Equatable { let rows: [PanelRow] }
struct PanelFlow: Equatable { let spacing: PanelSpacing; let children: [PanelNode] }

/// #2621: one node of a panel tree.
enum PanelNode: Equatable {
    case stack(PanelStack)
    case text(PanelText)
    case value(PanelValue)
    case meta(PanelMeta)
    case header(PanelHeader)
    case card(PanelCard)
    case session(PanelSession)
    case badge(PanelBadge)
    case state(PanelStateNode)
    case status(PanelStatus)
    case link(PanelLink)
    case empty(PanelEmpty)
    case divider
    case disclosure(PanelDisclosure)
    case gate(PanelGate)
    case button(PanelButton)
    case detail(PanelDetail)
    case flow(PanelFlow)

    /// Every kind's `type`, in the order of the docs.
    static let kinds = ["stack", "text", "value", "meta", "header", "card", "session", "badge", "state", "status",
                        "link", "empty", "divider", "disclosure", "gate", "button", "detail", "flow"]
}

/// Anything, read and thrown away (a node the limits drop is never decoded).
private struct PanelSkip: Decodable { init(from decoder: Decoder) throws {} }

private struct PanelKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// The node's fields, read through the budget: strings truncated, tokens checked.
private struct PanelFields {
    let c: KeyedDecodingContainer<PanelKey>
    let b: PanelBudget
    let kind: String

    func fail(_ why: String) -> DecodingError {
        DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "\(kind): \(why)"))
    }

    func has(_ k: String) throws -> Bool {
        guard c.contains(PanelKey(k)) else { return false }
        return try !c.decodeNil(forKey: PanelKey(k))
    }

    func string(_ k: String) throws -> String {
        guard try has(k) else { throw fail("\(k) is required") }
        return b.text(try c.decode(String.self, forKey: PanelKey(k)))
    }

    func optionalString(_ k: String) throws -> String? {
        guard try has(k) else { return nil }
        return b.text(try c.decode(String.self, forKey: PanelKey(k)))
    }

    func id(_ k: String) throws -> String {
        guard try has(k) else { throw fail("\(k) is required") }
        let s = try c.decode(String.self, forKey: PanelKey(k))
        guard !s.isEmpty else { throw fail("\(k) must not be empty") }
        return b.id(s)
    }

    func bool(_ k: String) throws -> Bool {
        guard try has(k) else { return false }
        return try c.decode(Bool.self, forKey: PanelKey(k))
    }

    /// A string, or a number written as text (a whole number without a fraction).
    func display(_ k: String) throws -> String {
        guard try has(k) else { throw fail("\(k) is required") }
        if let s = try? c.decode(String.self, forKey: PanelKey(k)) { return b.text(s) }
        let d = try c.decode(Double.self, forKey: PanelKey(k))
        guard d.isFinite else { throw fail("\(k) must be finite") }
        // Checked before Int64(d): a whole number below 1e15 converts exactly.
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        return String(d)
    }

    func token<T: RawRepresentable>(_ k: String, _ fallback: T) throws -> T where T.RawValue == String {
        guard try has(k) else { return fallback }
        let raw = try c.decode(String.self, forKey: PanelKey(k))
        guard let t = T(rawValue: raw) else {
            throw fail("\(k) \"\(PanelBudget.prefix(raw, PanelBudget.maxID))\" is not a known name")
        }
        return t
    }

    func requiredToken<T: RawRepresentable>(_ k: String, _: T.Type) throws -> T where T.RawValue == String {
        guard try has(k) else { throw fail("\(k) is required") }
        let raw = try c.decode(String.self, forKey: PanelKey(k))
        guard let t = T(rawValue: raw) else {
            throw fail("\(k) \"\(PanelBudget.prefix(raw, PanelBudget.maxID))\" is not a known name")
        }
        return t
    }

    func children(_ k: String = "children") throws -> [PanelNode] {
        guard try has(k) else { return [] }
        return try c.decode(PanelChildren.self, forKey: PanelKey(k)).nodes
    }

    /// A list of plain records (stages, rows): `{}` reads as empty (Lua's empty table); each record is one node of the
    /// budget, and those past it are dropped.
    func records<T>(_ k: String, _ one: (PanelFields) throws -> T) throws -> [T] {
        guard try has(k), !PanelChildren.isEmptyObject(c, PanelKey(k)) else { return [] }
        var u = try c.nestedUnkeyedContainer(forKey: PanelKey(k))
        var out: [T] = []
        while !u.isAtEnd {
            guard b.nodes < PanelBudget.maxNodes else {
                b.droppedOver += 1
                _ = try u.decode(PanelSkip.self)
                continue
            }
            b.nodes += 1
            let rc = try u.nestedContainer(keyedBy: PanelKey.self)
            out.append(try one(PanelFields(c: rc, b: b, kind: kind)))
        }
        return out
    }
}

extension PanelNode: Decodable {
    init(from decoder: Decoder) throws {
        guard let b = PanelBudget.of(decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "panel nodes belong in host.panel trees"))
        }
        b.nodes += 1
        b.depth += 1
        defer { b.depth -= 1 }
        let c = try decoder.container(keyedBy: PanelKey.self)
        let kind = try c.decode(String.self, forKey: PanelKey("type"))
        let f = PanelFields(c: c, b: b, kind: kind)
        switch kind {
        case "stack":
            self = .stack(PanelStack(axis: try f.token("axis", PanelAxis.vertical),
                                     spacing: try f.token("spacing", PanelSpacing.medium), children: try f.children()))
        case "text":
            self = .text(PanelText(text: try f.string("text"), markdown: try f.bool("markdown")))
        case "value":
            self = .value(PanelValue(value: try f.display("value"), label: try f.optionalString("label"),
                                     tone: try f.token("tone", PanelTone.neutral)))
        case "meta":
            self = .meta(PanelMeta(text: try f.string("text")))
        case "header":
            self = .header(PanelHeader(title: try f.string("title"), subtitle: try f.optionalString("subtitle")))
        case "card":
            self = .card(PanelCard(title: try f.optionalString("title"),
                                   emphasis: try f.token("emphasis", PanelEmphasis.normal),
                                   accent: try f.optionalString("accent"), tone: try f.token("tone", PanelTone.neutral),
                                   children: try f.children()))
        case "session":
            let state: PanelState? = try f.has("state") ? f.requiredToken("state", PanelState.self) : nil
            self = .session(PanelSession(name: try f.string("name"), state: state, detail: try f.optionalString("detail")))
        case "badge":
            self = .badge(PanelBadge(text: try f.string("text"), tone: try f.token("tone", PanelTone.neutral)))
        case "state":
            self = .state(PanelStateNode(state: try f.requiredToken("state", PanelState.self),
                                         label: try f.optionalString("label")))
        case "status":
            self = .status(PanelStatus(text: try f.string("text"), tone: try f.token("tone", PanelTone.neutral)))
        case "link":
            let raw = try f.string("url")
            guard let url = URL(string: raw), PanelLinks.allowed(url) else { throw f.fail("url must be http or https") }
            self = .link(PanelLink(title: try f.optionalString("title") ?? raw, url: url))
        case "empty":
            self = .empty(PanelEmpty(title: try f.optionalString("title"), text: try f.optionalString("text")))
        case "divider":
            self = .divider
        case "disclosure":
            self = .disclosure(PanelDisclosure(title: try f.string("title"), expanded: try f.bool("expanded"),
                                               children: try f.children()))
        case "gate":
            let stages = try f.records("stages") { r in
                PanelStage(title: try r.string("title"), state: try r.token("state", PanelStageState.pending))
            }
            self = .gate(PanelGate(title: try f.optionalString("title"), stages: stages))
        case "button":
            self = .button(PanelButton(title: try f.string("title"), action: try f.id("action"),
                                       value: try f.optionalString("value"), tone: try f.token("tone", PanelTone.neutral)))
        case "detail":
            self = .detail(PanelDetail(rows: try f.records("rows") { r in
                PanelRow(label: try r.string("label"), value: try r.display("value"))
            }))
        case "flow":
            self = .flow(PanelFlow(spacing: try f.token("spacing", PanelSpacing.small), children: try f.children()))
        default:
            throw f.fail("unknown panel node kind")
        }
    }
}

/// #2621: a list of child nodes: an array, or `{}` (Lua's empty table) for none. Past the depth or the count, the
/// remaining children are dropped (and counted) without being decoded. Without a budget (a v1 view) it is empty.
struct PanelChildren: Decodable, Equatable {
    let nodes: [PanelNode]

    init(nodes: [PanelNode]) { self.nodes = nodes }

    init(from decoder: Decoder) throws {
        guard PanelBudget.of(decoder) != nil else { nodes = []; return }
        if let keyed = try? decoder.container(keyedBy: PanelKey.self), keyed.allKeys.isEmpty { nodes = []; return }
        var u = try decoder.unkeyedContainer()
        var out: [PanelNode] = []
        while !u.isAtEnd {
            if let n = try u.decode(PanelSlot.self).node { out.append(n) }
        }
        nodes = out
    }

    static func isEmptyObject<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ k: K) -> Bool {
        (try? c.nestedContainer(keyedBy: PanelKey.self, forKey: k))?.allKeys.isEmpty == true
    }
}

/// #2621: one child node, or nil when the limits drop it (or there is no budget: a v1 view ignores it).
struct PanelSlot: Decodable, Equatable {
    let node: PanelNode?

    init(node: PanelNode?) { self.node = node }

    init(from decoder: Decoder) throws {
        guard let b = PanelBudget.of(decoder) else { node = nil; return }
        guard b.admit() else { node = nil; return }
        node = try PanelNode(from: decoder)
    }
}

// MARK: - Board

/// #2621: one cell of a board: a rectangle of the grid (x and y count from 0; w and h default to 1), an optional title
/// and an optional child.
struct BoardCell: Equatable {
    let x: Int, y: Int, w: Int, h: Int
    let title: String?
    let child: PanelNode?
}

/// #2621: the board root: a cols x rows grid of cells. A cell that leaves the grid or overlaps another rejects the tree.
struct BoardNode: Decodable, Equatable {
    static let maxSide = 12

    let title: String?
    let cols: Int
    let rows: Int
    let cells: [BoardCell]

    init(title: String?, cols: Int, rows: Int, cells: [BoardCell]) {
        self.title = title; self.cols = cols; self.rows = rows; self.cells = cells
    }

    init(from decoder: Decoder) throws {
        guard let b = PanelBudget.of(decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "a board belongs in host.panel trees"))
        }
        let c = try decoder.container(keyedBy: PanelKey.self)
        let f = PanelFields(c: c, b: b, kind: "board")
        cols = try c.decode(Int.self, forKey: PanelKey("cols"))
        rows = try c.decode(Int.self, forKey: PanelKey("rows"))
        guard (1...Self.maxSide).contains(cols), (1...Self.maxSide).contains(rows) else {
            throw f.fail("cols and rows must be 1 to \(Self.maxSide)")
        }
        title = try f.optionalString("title")
        // cols and rows are at most 12 here, so the grid has at most 144 squares; a 145th cell must overlap.
        var taken = [Bool](repeating: false, count: cols * rows)
        var out: [BoardCell] = []
        if !PanelChildren.isEmptyObject(c, PanelKey("cells")) {
            var u = try c.nestedUnkeyedContainer(forKey: PanelKey("cells"))
            while !u.isAtEnd {
                let cc = try u.nestedContainer(keyedBy: PanelKey.self)
                let cf = PanelFields(c: cc, b: b, kind: "board cell")
                let x = try cc.decode(Int.self, forKey: PanelKey("x"))
                let y = try cc.decode(Int.self, forKey: PanelKey("y"))
                let w = try cc.decodeIfPresent(Int.self, forKey: PanelKey("w")) ?? 1
                let h = try cc.decodeIfPresent(Int.self, forKey: PanelKey("h")) ?? 1
                // Each bound is checked before the subtraction and the sums below, all within 0...12.
                guard (0..<cols).contains(x), (0..<rows).contains(y),
                      (1...(cols - x)).contains(w), (1...(rows - y)).contains(h) else {
                    throw cf.fail("cell at \(x),\(y) size \(w)x\(h) is outside the \(cols)x\(rows) board")
                }
                for row in y..<(y + h) {
                    for col in x..<(x + w) {
                        guard !taken[row * cols + col] else { throw cf.fail("cell at \(x),\(y) overlaps another cell") }
                        taken[row * cols + col] = true
                    }
                }
                let child = try cf.has("child") ? cc.decode(PanelSlot.self, forKey: PanelKey("child")).node : nil
                out.append(BoardCell(x: x, y: y, w: w, h: h, title: try cf.optionalString("title"), child: child))
            }
        }
        cells = out
    }
}

// MARK: - The panel tree

/// #2621: what a panel shows: a v1 list, detail or grid (whose items and body may hold panel nodes), or a board.
enum ExtensionPanelTree: Equatable {
    case view(ExtensionViewNode)
    case board(BoardNode)

    private enum TypeKey: String, CodingKey { case type }

    /// The root, decoded under the limits.
    private struct Root: Decodable {
        let tree: ExtensionPanelTree?
        init(from decoder: Decoder) throws {
            switch try decoder.container(keyedBy: TypeKey.self).decode(String.self, forKey: .type) {
            case "board": tree = .board(try BoardNode(from: decoder))
            case "list", "detail", "grid": tree = .view(try ExtensionViewNode(from: decoder))
            default: tree = nil
            }
        }
    }

    /// The tree and the log line when the limits cut it; nil when the JSON is not a panel tree (not a list, detail,
    /// grid or board root, an unknown node kind, a missing field or a bad token).
    static func decode(json: String) -> (tree: ExtensionPanelTree, cut: String?)? {
        let budget = PanelBudget()
        let decoder = JSONDecoder()
        decoder.userInfo[PanelBudget.key] = budget
        guard let root = try? decoder.decode(Root.self, from: Data(json.utf8)), let tree = root.tree else { return nil }
        return (tree, budget.summary)
    }
}

// MARK: - Text, links, actions

/// #2621: a text node's content: plain unless it asked for markdown.
enum PanelTextContent: Equatable {
    case plain(String)
    case rich(AttributedString)
}

extension PanelText {
    var content: PanelTextContent { markdown ? .rich(PanelMarkdown.attributed(text)) : .plain(text) }
}

/// #2621: inline markdown with every link that is not http(s) taken out (its text stays).
enum PanelMarkdown {
    static func attributed(_ s: String) -> AttributedString {
        var a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
        let bad = a.runs.compactMap { run -> Range<AttributedString.Index>? in
            guard let url = run.link, !PanelLinks.allowed(url) else { return nil }
            return run.range
        }
        for r in bad { a[r].link = nil }
        return a
    }
}

/// #2621: what a panel may open: http or https with a host, nothing else.
enum PanelLinks {
    static func allowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !(url.host() ?? "").isEmpty
    }

    /// The live opener (the app's URL path, with its browser hand-off). Rows pass their own.
    static func openLive(_ url: URL) { URLServices.open(url.absoluteString, bundleID: nil) }
}

/// #2621: what a press in a panel does. The views call these; rows call them directly (no click is ever posted).
struct PanelActions {
    /// (action id, value, form values): ExtensionRenderedView's action path, which the presenter sends to
    /// ExtensionPanels.action as panel.action.
    let onAction: (_ id: String, _ value: String?, _ formValues: [String: String]) -> Void
    let openLink: (URL) -> Void

    func press(_ button: PanelButton) { onAction(button.action, button.value, [:]) }

    /// Opens `url` only when it is http(s): the decoder already refused others; this is the second check, at the click.
    func open(_ url: URL) {
        guard PanelLinks.allowed(url) else { return }
        openLink(url)
    }
}
