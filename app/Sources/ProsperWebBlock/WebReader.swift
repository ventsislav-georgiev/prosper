import Foundation
import WebKit

/// One thing a page shows. What the page wrote is only in `label`, `text` and `value`, and in the address `link`; it is
/// data, never an instruction. `role` comes from a fixed list.
package struct WebNode: Codable, Equatable, Sendable {
    package var ref, role: String
    package var label, text, value: String?
    /// Instead of `value` for a password, a one-time code or a card field: whether something is in it.
    package var filled: Bool?
    /// A mixed checkbox counts as not checked.
    package var checked, disabled, expanded, focused: Bool?
    /// Scheme, host and path of a web link; only the scheme of any other.
    package var link: String?
    /// How many listed nodes it is inside of.
    package var depth: Int
}

package struct WebSnapshot: Codable, Equatable, Sendable {
    package var snapshot: Int
    /// Scheme, host, port and path.
    package var address, title: String
    package var nodes: [WebNode]
    package var truncated: Bool
}

/// #2839: what is other on the page than the agent was told last. The nodes are as in a snapshot.
struct WebChanges: Decodable, Sendable {
    /// Another document is there, so nothing can be compared.
    var isNew: Bool
    /// The page is as at the read before this one.
    var isSame: Bool?
    var snapshot, base: Int?
    var added, changed: [WebNode]?
    var gone: [String]?
    var truncated: Bool?
}

package enum WebReadFailure: String, Error, Sendable {
    /// The snapshot is an older one, the page was replaced, or the view is gone.
    case stale
    /// The page did not answer in time.
    case unresponsive
    /// The reader's own script failed.
    case failed
}

/// What the input side has to know about an element. It is what a click at the point goes on to when that is a `select`, a
/// `picker` or a `file`: a label passes the click to its control. A frame, object or embed that cannot be read counts as a
/// `select`, because one may be under the point.
package enum WebElementKind: String, Codable, Sendable {
    case button, link, text, select, picker, file, password, toggle, other   // picker: date, time or colour; toggle: checkbox, radio, switch
}

package enum WebLocation: Equatable, Sendable {
    /// Both in the view's coordinates. `point` hits the element, something inside it, or the label or control that
    /// belongs to it; the middle of `rect` may not. For a checkbox or radio that only its label shows, `rect` is the
    /// box of that label and `point` is on it.
    case found(rect: CGRect, point: CGPoint, kind: WebElementKind)
    case replaced
    case covered(role: String, label: String)
    case hidden
    /// Its frame is turned, mirrored or skewed, so no place in it can be trusted.
    case turned
    case moving
    case failure(WebReadFailure)
}

/// #2878: what the person has selected, bounded but not cleaned: WebPick does that.
package enum WebSelection: Equatable, Sendable {
    /// `isCut`: there was more. `number` names the element around it, nil when none was found.
    case text(String, isCut: Bool, link: String?, address: String, title: String, number: Int?)
    case none
    /// It is in a field that is never read out. Nothing more is said.
    case secret
}

/// #2883: what is at a point. The rectangles are of the view and can be larger than it.
package enum WebSpot: Equatable, Sendable {
    /// `role` is of the snapshots' list, or `text` for a block and `image` for any picture. `taken` only for a pick.
    case element(CGRect, role: String, label: String, taken: WebTaken?)
    /// A frame of another site, an object or an embed: one whole that is not read.
    case otherSite(CGRect)
    /// A frame that is turned, mirrored or skewed, so no place in it can be trusted.
    case turned(CGRect)
    /// Outside the page.
    case none
}

/// The element of a pick, bounded but not cleaned: WebPick does that. `text` is empty for a secret; `isLeftOut`: there was one.
package struct WebTaken: Equatable, Sendable {
    package let text: String, isLeftOut: Bool, isCut: Bool, link: String?, address: String, title: String, number: Int
}

/// #2823: reads the page of one web view: what it shows, and where an element of a snapshot is now. One reader per view.
/// Its script (WebReaderScript) runs in a world of its own, so the page sees neither the script nor a ref, and never
/// changes the page but for the scroll in `locate` and what `choose` is asked to set (#2955). Nothing of a page is logged here.
@MainActor package final class WebReader {
    package static let byteLimit = 256 * 1024
    static let world = WebWorld("prosper-web-reader")
    /// One count for all views, so a ref of another block or of an earlier reader is never taken for one of this.
    private static var count = 0

    /// How long one call may take in all.
    package var limit: Duration = .seconds(5)
    /// The wait between the two measurements. Not a page timer: a hidden page's timers are slow.
    package var pause: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(50)) }

    /// A row sets the one of macOS 15 to 26.
    var world = WebReader.world

    private weak var view: WKWebView?
    /// The snapshots whose refs are valid, and the `changes` told after the older of them.
    private var recent: [Int] = [], later: [Int] = []
    /// What the agent was told last of this page. `count`: how many nodes of it; nil: all.
    private var last: (number: Int, count: Int?)?
    /// #2795: the last of `last` whose page is the one the agent was told of; it stays when only the coming of another was told.
    private var toldPage: Int?
    /// How often the script was run: rows count the looks at a page.
    private(set) var calls = 0
    /// Goes up when the person took the page: a read from before is not told any more.
    private var life = 0
    /// #2878: the elements of picks: those the agent has refs of, and the last selections, of which one may still be offered.
    var offered: [Int] = []
    private var selected: [Int] = []
    /// #2840: the elements an agent points at or is about to. They are kept as picks are, but no ref names them, so they outlive `forget`.
    private var held: [Int] = []
    private var keep: [Int] { offered + selected + held }

    package init(_ view: WKWebView) { self.view = view }

    package func snapshot(max: Int = 500) async -> Result<WebSnapshot, WebReadFailure> {
        Self.count += 1
        let number = Self.count, life = self.life
        let answer: Result<WebSnapshot, WebReadFailure> = await run(known(["op": "snapshot", "snapshot": number, "max": min(Swift.max(max, 1), 2000)]),
                                                                    until: .now + limit)
        guard case .success(let snapshot) = answer else { return answer }
        let shown = Self.fitted(snapshot)
        guard life == self.life else { return .success(shown) }
        recent = Array((recent + [number]).sorted().suffix(2))
        later.removeAll { $0 < recent[0] }
        if number > last?.number ?? 0 { (last, toldPage) = ((number, shown.nodes.count), number) }
        keepNames(shown.nodes, number)
        return .success(shown)
    }

    /// #3224: the labels the agent was told, by snapshot and ref, as long as the refs are good.
    private var names: [Int: [String: String]] = [:]

    /// None of a field that is never read out, nor one that holds what is in the field.
    private func keepNames(_ nodes: [WebNode], _ number: Int) {
        names = names.filter { recent.contains($0.key) || later.contains($0.key) }
        var new: [String: String] = [:]
        for node in nodes where node.filled == nil {
            guard let label = node.label, !label.isEmpty else { continue }
            if let value = node.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, label.contains(value) { continue }
            new[node.ref] = label
        }
        names[number] = new
    }

    /// What the page called the element when the agent was told of it; nil: nothing to say.
    func name(of ref: String?) -> String? {
        guard let ref, target(ref) != nil else { return nil }
        return names.filter { $0.value[ref] != nil }.max { $0.key < $1.key }?.value[ref]   // the newest it was told by
    }

    /// #2839: the agent was told something of this page.
    var hasTold: Bool { last != nil }

    /// One look at what is other than the agent was told last; `before`: the look before this one. Nothing counts as told by it.
    func changes(before: Int?, until end: ContinuousClock.Instant) async -> Result<WebChanges, WebReadFailure> {
        Self.count += 1
        return await run(known(["op": "changes", "snapshot": Self.count, "before": before ?? 0]), until: min(end, .now + limit))
    }

    /// The agent gets these: their refs are good, and the next changes are compared with them. The oldest go after 20.
    func tells(_ changes: WebChanges) {
        guard let number = changes.snapshot else { return }
        (last, toldPage) = ((number, nil), number)
        if changes.added?.isEmpty == false || changes.changed?.isEmpty == false {
            later = (later + [number]).suffix(20)
            keepNames((changes.added ?? []) + (changes.changed ?? []), number)
        }
    }

    /// The agent was told that another page came: there is nothing to compare with before its next snapshot.
    func tellsNew() { last = nil }

    /// #2795: a node that a snapshot would tell shows `text` now: in its label, text or value, in any case and with any spaces.
    func shows(_ text: String, until end: ContinuousClock.Instant) async -> Result<Bool, WebReadFailure> {
        await asks(["op": "shows", "wanted": text], until: end)
    }

    /// Whether a snapshot would tell of the element, whatever it says now. `stale`: the ref is not good, or its document is gone.
    func isListed(_ ref: String, until end: ContinuousClock.Instant) async -> Result<Bool, WebReadFailure> {
        guard let target = target(ref) else { return .failure(.stale) }
        return await asks(target.merging(["op": "listed"]) { $1 }, until: end)
    }

    /// The document is the one the agent was told of last. False when it was told of none.
    func isOnToldPage(until end: ContinuousClock.Instant) async -> Result<Bool, WebReadFailure> {
        guard let toldPage else { return .success(false) }
        return await asks(["op": "known", "since": toldPage], until: end)
    }

    private func asks(_ question: [String: Any], until end: ContinuousClock.Instant) async -> Result<Bool, WebReadFailure> {
        let answer: Result<Found, WebReadFailure> = await run(["snapshot": 0].merging(question) { $1 }, until: end)
        return answer.map { $0.state == "yes" }
    }

    /// What the script has to know of the state here.
    private func known(_ arguments: [String: Any]) -> [String: Any] {
        ["refs": recent + later, "since": last?.number ?? 0, "sinceCount": (last?.count as Any?) ?? NSNull(), "before": 0].merging(arguments) { $1 }
    }

    /// #2878: what is selected where the person is on the page now. Read in one go, and nothing on the page changes.
    package func selection() async -> Result<WebSelection, WebReadFailure> {
        let number = nextPick()
        // Enough for a pick whose blanks and marks are dropped.
        let answer: Result<Selected, WebReadFailure> = await run(["op": "selection", "snapshot": number, "max": 8 * WebPick.textLimit,
                                                                  "seesClosedRoots": world.seesClosedRoots, "keep": keep],
                                                                 until: .now + limit)
        switch answer {
        case .failure(let failure): return .failure(failure)
        case .success(let s):
            switch s.state {
            case "none": return .success(.none)
            case "secret": return .success(.secret)
            default:
                guard let text = s.text, let address = s.address, let title = s.title else { return .failure(.failed) }
                return .success(.text(text, isCut: s.isCut == true, link: s.link, address: address, title: title, number: s.isPlaced == true ? number : nil))
            }
        }
    }

    /// #2883: the element at a point of the view. Nothing is stored and nothing on the page changes.
    package func point(_ point: CGPoint, within: Duration = .seconds(1)) async -> Result<WebSpot, WebReadFailure> {
        await spot(at: point, ["op": "point"], number: nil, until: .now + min(limit, within))
    }

    /// The same element, read and stored in the one call that finds it, so the page cannot change it in between.
    package func pick(_ point: CGPoint) async -> Result<WebSpot, WebReadFailure> {
        let number = nextPick()
        return await spot(at: point, ["op": "pick", "snapshot": number, "keep": keep, "max": 8 * WebPick.textLimit], number: number, until: .now + limit)
    }

    /// #2881: a step of the keyboard to the next part of the page, the one before or the one around, from `point` or from where the last
    /// step ended. It is scrolled into view; the present part is kept in the script and nothing else is.
    package func step(_ step: WebStep, from point: CGPoint?, within: Duration = .seconds(1)) async -> Result<WebSpot, WebReadFailure> {
        let time = min(limit, within), end = ContinuousClock.now + time
        // After `by` the page must not move any more: the person was told that there was no answer.
        let by = (Date().timeIntervalSince1970 + Double(time.components.seconds) + Double(time.components.attoseconds) / 1e18) * 1000
        let place = point.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
        return await spot(at: place ?? .zero, ["op": "step", "to": step.rawValue, "by": by, "hasPlace": place != nil], number: nil, until: end)
    }

    /// Takes the part the last step ended on, as `pick` does at a point; `none` when it is gone.
    package func pickPresent() async -> Result<WebSpot, WebReadFailure> {
        let number = nextPick()
        return await spot(at: .zero, ["op": "pick present", "snapshot": number, "keep": keep, "max": 8 * WebPick.textLimit], number: number, until: .now + limit)
    }

    /// Scrolls the element into view when no point of it can be hit, and answers once two measurements agree. `hold`: a number
    /// of `holds`, under which an element that is found stays known.
    package func locate(_ ref: String, hold: Int = 0) async -> WebLocation {
        guard let target = target(ref) else { return .failure(.stale) }
        let end = ContinuousClock.now + limit
        for _ in 0..<5 {
            let first = await measure(target, scroll: true, hold: hold, until: end)
            switch first {
            case .replaced, .failure: return first
            default: break
            }
            await pause()
            let second = await measure(target, scroll: false, hold: hold, until: end)
            if Self.agree(first, second) { return second }
            switch second {
            case .replaced, .failure: return second
            default: break
            }
        }
        return .moving
    }

    /// #2840: a number for `locate` to hold an element under, until `releases`.
    func holds() -> Int {
        Self.count += 1
        held.append(Self.count)
        return Self.count
    }

    func releases(_ number: Int) { held.removeAll { $0 == number } }

    /// The last snapshot whose refs are good.
    var newest: Int? { recent.last }

    /// #2957: what a picture of the page must cover now and, with `number`, where the controls of that snapshot are. One look, and
    /// nothing scrolls. `stale`: the snapshot is of another document.
    func places(marks number: Int?) async -> Result<WebPlaces, WebReadFailure> {
        guard let zoom = view?.pageZoom, zoom > 0 else { return .failure(.stale) }
        let answer: Result<WebPlaces.Told, WebReadFailure> = await run(["op": "places", "snapshot": number ?? 0, "most": number == nil ? 0 : WebPlaces.most,
                                                                       "seesClosedRoots": world.seesClosedRoots], until: .now + limit)
        return answer.flatMap { told in WebPlaces(told, zoom: zoom).map { .success($0) } ?? .failure(.failed) }
    }

    /// Where a held element is now: one look within a second, and nothing scrolls. `stale`: the document it was in is gone.
    func place(of number: Int) async -> WebLocation {
        await measure(["snapshot": number, "element": 1], scroll: false, until: .now + min(limit, .seconds(1)))
    }

    /// Whether the element, or something inside it, is the page's focused element. False for one that is gone.
    package func isFocused(_ ref: String) async -> Result<Bool, WebReadFailure> {
        guard let target = target(ref) else { return .failure(.stale) }
        let answer: Result<Found, WebReadFailure> = await run(target.merging(["op": "focused"]) { $1 }, until: .now + limit)
        return answer.map { $0.state == "focused" }
    }

    /// #2955: what can be chosen in a list or set in a date, time, colour or slider. Nothing on the page changes, nor scrolls.
    func choices(_ ref: String) async -> Result<WebChoiceAnswer, WebReadFailure> {
        guard let target = target(ref) else { return .failure(.stale) }
        return await run(target.merging(["op": "choices"]) { $1 }, until: .now + limit)
    }

    /// Sets it and lets the page hear of it. The script looks and changes in one go. It begins none in the last half second
    /// of the time or later, so a call that got no answer and no `mark` changed nothing and will not.
    func choose(_ choice: WebChoice, mark: Int) async -> Result<WebChoiceAnswer, WebReadFailure> {
        guard let target = target(choice.ref) else { return .failure(.stale) }
        let end = ContinuousClock.now + limit, time = limit.components
        let by = (Date().timeIntervalSince1970 + Double(time.seconds) + Double(time.attoseconds) / 1e18 - 0.5) * 1000
        let what: [String: Any] = switch choice.what {
        case .options(let options): ["options": options.map { ["label": $0.label, "nth": $0.nth] as [String: Any] }]
        case .value(let value): ["value": value]
        }
        return await run(target.merging(["op": "choose", "choice": what, "mark": mark, "by": by]) { $1 }, until: end)
    }

    // MARK: -

    private struct Found: Decodable, Sendable {
        var state: String
        var x, y, width, height, pointX, pointY: Double?
        var kind: WebElementKind?
        var role, label: String?
    }

    private struct Selected: Decodable, Sendable {
        var state: String
        var text, link, address, title: String?
        var isCut, isPlaced: Bool?
    }

    private struct Spot: Decodable, Sendable {
        var state: String
        var x, y, width, height: Double?
        var role, label, text, link, address, title: String?
        var isCut, isLeftOut: Bool?
    }

    private func nextPick() -> Int {
        Self.count += 1
        selected = (selected + [Self.count]).suffix(4)
        return Self.count
    }

    private func spot(at point: CGPoint, _ arguments: [String: Any], number: Int?, until end: ContinuousClock.Instant) async -> Result<WebSpot, WebReadFailure> {
        guard point.x.isFinite, point.y.isFinite else { return .success(.none) }
        // One zoom for the way in and the way back.
        guard let zoom = view?.pageZoom, zoom > 0 else { return .failure(.stale) }
        let place: [String: Any] = ["x": Double(point.x / zoom), "y": Double(point.y / zoom)]
        let answer: Result<Spot, WebReadFailure> = await run(arguments.merging(place) { $1 }, until: end)
        switch answer {
        case .failure(let failure): return .failure(failure)
        case .success(let s):
            if s.state == "none" { return .success(.none) }
            guard let x = s.x, let y = s.y, let width = s.width, let height = s.height else { return .failure(.failed) }
            let rect = CGRect(x: x * zoom, y: y * zoom, width: width * zoom, height: height * zoom)
            switch s.state {
            case "turned": return .success(.turned(rect))
            case "other site": return .success(.otherSite(rect))
            default:
                guard let role = s.role, let label = s.label else { return .failure(.failed) }
                guard let number else { return .success(.element(rect, role: role, label: label, taken: nil)) }
                guard let text = s.text, let address = s.address, let title = s.title else { return .failure(.failed) }
                return .success(.element(rect, role: role, label: label, taken: WebTaken(text: text, isLeftOut: s.isLeftOut == true, isCut: s.isCut == true, link: s.link, address: address,
                                                                                              title: title, number: number)))
            }
        }
    }

    /// #2950: the refs of the snapshots and changes so far are over, as when another page came; those of `offered` stay.
    func forget() {
        (recent, later, last, toldPage, names) = ([], [], nil, nil, [:])
        life += 1
    }

    /// The parts of "s7:e12"; nil when that snapshot is no longer one of the last two, no `changes` after them and no pick the agent has.
    private func target(_ ref: String) -> [String: Any]? {
        guard let parts = ref.wholeMatch(of: /s([0-9]{1,9}):e([0-9]{1,9})/), let snapshot = Int(parts.1), let element = Int(parts.2),
              recent.contains(snapshot) || later.contains(snapshot) || offered.contains(snapshot) else { return nil }
        return ["snapshot": snapshot, "element": element]
    }

    private func measure(_ target: [String: Any], scroll: Bool, hold: Int = 0, until end: ContinuousClock.Instant) async -> WebLocation {
        let answer: Result<Found, WebReadFailure> = await run(target.merging(["op": "locate", "scroll": scroll, "hold": hold, "keep": keep]) { $1 }, until: end)
        switch answer {
        case .failure(let failure): return .failure(failure)
        case .success(let f):
            switch f.state {
            case "found":
                guard let zoom = view?.pageZoom else { return .failure(.stale) }
                guard let x = f.x, let y = f.y, let width = f.width, let height = f.height, let pointX = f.pointX, let pointY = f.pointY,
                      let kind = f.kind else { return .failure(.failed) }
                return .found(rect: CGRect(x: x * zoom, y: y * zoom, width: width * zoom, height: height * zoom),
                              point: CGPoint(x: pointX * zoom, y: pointY * zoom), kind: kind)
            case "covered": return .covered(role: f.role ?? "", label: f.label ?? "")
            case "replaced": return .replaced
            case "hidden": return .hidden
            case "turned": return .turned
            default: return .failure(.failed)
            }
        }
    }

    private static func agree(_ a: WebLocation, _ b: WebLocation) -> Bool {
        guard case .found(let r, let p, let k) = a, case .found(let s, let q, let l) = b else { return a == b }
        return k == l && zip([r.minX, r.minY, r.maxX, r.maxY, p.x, p.y], [s.minX, s.minY, s.maxX, s.maxY, q.x, q.y]).allSatisfy { abs($0 - $1) < 1 }
    }

    /// Cuts the nodes at the end so that the whole is at most `byteLimit` as JSON.
    private static func fitted(_ snapshot: WebSnapshot) -> WebSnapshot {
        let encoder = JSONEncoder()
        func size(_ value: some Encodable) -> Int { (try? encoder.encode(value).count) ?? byteLimit }
        var out = snapshot
        out.nodes = []
        var left = byteLimit - size(out)
        for node in snapshot.nodes {
            left -= size(node) + 1
            guard left >= 0 else { out.truncated = true; break }
            out.nodes.append(node)
        }
        return out
    }

    /// The first answer counts; WebKit's late one has nobody to go to.
    @MainActor private final class Once {
        private var waiting: CheckedContinuation<Result<String, WebReadFailure>, Never>?
        init(_ waiting: CheckedContinuation<Result<String, WebReadFailure>, Never>) { self.waiting = waiting }
        func answer(_ result: Result<String, WebReadFailure>) {
            waiting?.resume(returning: result)
            waiting = nil
        }
    }

    /// Runs the script once. The view is held only while the call is handed over, so it can go away during it.
    private func run<T: Decodable & Sendable>(_ arguments: [String: Any], until end: ContinuousClock.Instant) async -> Result<T, WebReadFailure> {
        let text: Result<String, WebReadFailure> = await withCheckedContinuation { waiting in
            let once = Once(waiting)
            guard let view, !WebEndedViews.has(view) else { return once.answer(.failure(.stale)) }
            let clock = Task { [weak view] in
                while !Task.isCancelled {
                    // An ended view is still there for a while (#2843).
                    if view.map(WebEndedViews.has) ?? true { return once.answer(.failure(.stale)) }
                    if ContinuousClock.now >= end { return once.answer(.failure(.unresponsive)) }
                    try? await Task.sleep(until: min(end, .now + .milliseconds(100)))
                }
            }
            calls += 1
            let all = arguments.merging(["keepsTyped": (view as? WebBlockView)?.keepsTyped == true]) { $1 }   // #3691
            view.callAsyncJavaScript(WebReaderScript.source, arguments: all, in: nil, in: world.world) { result in
                clock.cancel()
                // The script catches its own errors, so one from WebKit means the page or its process went away.
                guard case .success(let value) = result else { return once.answer(.failure(.stale)) }
                once.answer((value as? String).map { .success($0) } ?? .failure(.failed))
            }
        }
        switch text {
        case .failure(let failure): return .failure(failure)
        case .success("stale"): return .failure(.stale)
        case .success(let json):
            guard let value = try? JSONDecoder().decode(T.self, from: Data(json.utf8)) else { return .failure(.failed) }
            return .success(value)
        }
    }
}
