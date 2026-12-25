import Foundation
import ProsperControl
import ProsperEngineKernel
import WebKit

/// #2968: one line of a page's console, or the same line several times right after itself.
struct WebConsoleLine: Equatable {
    enum Level: String { case error, warn, info, log, debug, uncaught }
    let n: Int, level: Level, text: String
    /// Seconds since the page began.
    let at: Double
    var count: Int
}

/// #2968: what the page of one block wrote to its console, for the agents of its session. It belongs to the block's owner and is
/// nowhere else: not in a log, not in a file.
///
/// Whose lines: `turn` goes up when the person takes the page, lets go of it or gives it back, when they share it or stop,
/// and with every document. The page's script gets the new number, forgets what it holds and puts that number on every
/// bundle; one with another number is dropped. So a line from the person's time never comes in, however late: its page was
/// told no number then, and gets the next one only after it forgot the line. In doubt a line is left out.
///
/// A new document holds its first lines until it has a number. They count only when nothing of the above happened
/// since the app let the document's reply in (`replyComes`), which is before any of its code ran.
@MainActor final class WebConsole {
    nonisolated static let most = 500, textMost = 2 * 1024, answerMost = 64 * 1024
    /// A bundle, in UTF-16: `most` lines, each with its text and its numbers.
    nonisolated static let bundleMost = most * (textMost + 100)

    private(set) var lines: [WebConsoleLine] = []
    /// The number of the next line. It goes on over pages, so a `since` from an older page hides nothing of a newer one.
    private(set) var next = 1
    /// The first number of this page, and the first one no agent was told of.
    private var first = 1, untold = 1
    private(set) var turn = 0
    private var vouched = -1
    /// From a commit until the document tells of itself: what comes then can still be of the page before.
    private var isBetween = true
    private var site: [String] = []
    /// An agent may use the block and the person does not have the page.
    var isFree: @MainActor () -> Bool = { false }
    var view: @MainActor () -> WebBlockView? = { nil }
    /// Bundles that came, kept or not; for the tests.
    private(set) var came = 0

    // MARK: whose lines

    /// The page is somebody else's from now on.
    func turns(keeps: Bool = false) {
        turn += 1
        view()?.evaluateJavaScript("globalThis.consoleLines?.set(\(isFree() ? turn : 0), \(keeps))", in: nil, in: WebPageNews.world) { _ in }
    }

    /// The person shares the page or stops: nothing from before is kept, and new pages know how to start.
    func sharingChanged(to isShared: Bool) {
        clear()
        if let view = view() { view.configuration.userContentController.addUserScript(WebConsoleScript.starts(isShared)) }
        turns()
    }

    /// The app lets the reply of a new page in.
    func replyComes() { vouched = turn }

    func committed() {
        clear()
        isBetween = true
    }

    /// The main frame's document started, or came back from the history.
    func began(_ origin: WKSecurityOrigin) {
        clear()
        (site, isBetween) = (Self.site(origin), false)
        turns(keeps: vouched == turn)
    }

    /// The process ended or the block did.
    func ended() { committed() }

    private func clear() {
        lines = []
        first = next
    }

    private static func site(_ o: WKSecurityOrigin) -> [String] { [o.protocol, o.host, "\(o.port)"] }

    // MARK: a bundle

    /// Only from the frames a snapshot reads, those of the page's own site, as WebKit says it.
    func takes(_ body: Any, from frame: WKFrameInfo) {
        takes(body, isOurs: frame.isMainFrame || !frame.securityOrigin.host.isEmpty && Self.site(frame.securityOrigin) == site)
    }

    func takes(_ body: Any, isOurs: Bool) {
        came += 1
        guard isOurs, !isBetween, isFree(), let parts = body as? [Any], parts.count == 3, parts[0] as? Int == turn,
              let after = parts[1] as? Double, after.isFinite, let text = parts[2] as? String, let bundle = Self.parsed(text) else { return }
        next += bundle.dropped
        for (i, new) in bundle.lines.enumerated() {
            if i > 0 || bundle.dropped == 0, let last = lines.last, last.n >= untold, last.level == new.level, last.text == new.text {
                lines[lines.count - 1].count = min(last.count + new.count, Self.countMost)
            } else {
                lines.append(WebConsoleLine(n: next, level: new.level, text: new.text, at: max(0, new.at + after / 1000), count: new.count))
                next += 1
            }
        }
        if lines.count > Self.most { lines.removeFirst(lines.count - Self.most) }
    }

    nonisolated static let countMost = 1_000_000_000

    /// `dropped:` and then for each line `level count at length:text`, the length in UTF-16. nil: anything else, and nothing of it is kept.
    nonisolated static func parsed(_ body: String) -> (dropped: Int, lines: [(level: WebConsoleLine.Level, count: Int, at: Double, text: String)])? {
        let all = body as NSString
        guard all.length <= bundleMost else { return nil }
        var place = 0
        func head() -> String? {
            let end = all.range(of: ":", options: .literal, range: NSRange(location: place, length: min(100, all.length - place)))
            guard end.location != NSNotFound else { return nil }
            defer { place = end.location + 1 }
            return all.substring(with: NSRange(location: place, length: end.location - place))
        }
        guard let dropped = head().flatMap({ Int($0) }), (0...countMost).contains(dropped) else { return nil }
        var lines: [(level: WebConsoleLine.Level, count: Int, at: Double, text: String)] = []
        while place < all.length {
            guard lines.count < most, let parts = head()?.split(separator: " ", omittingEmptySubsequences: false), parts.count == 4,
                  let level = WebConsoleLine.Level(rawValue: String(parts[0])), let count = Int(parts[1]), count > 0,
                  let at = Double(parts[2]), (0...1e9).contains(at),
                  let length = Int(parts[3]), (0...textMost + 1).contains(length), length <= all.length - place else { return nil }
            lines.append((level, min(count, countMost), at, shown(all.substring(with: NSRange(location: place, length: length)))))
            place += length
        }
        return (dropped, lines)
    }

    /// Without what cannot be seen, as in a snapshot, but with its line breaks; at most 2 KB, and "…" at the end when it was cut.
    private nonisolated static func shown(_ text: String) -> String {
        var work = OutsideText.Work()
        let clean = OutsideText.clean(text.replacing("\t", with: " "), newlines: true, work: &work)
        guard text.utf16.count > textMost || clean.utf8.count > textMost else { return clean }
        var out = "", size = 0
        for c in clean {
            size += c.utf8.count
            if size > textMost - 3 { break }
            out.append(c)
        }
        return out + "…"
    }

    // MARK: the answer

    @MainActor private final class Wait {
        var answer: CheckedContinuation<Void, Never>?
        func ends() {
            answer?.resume()
            answer = nil
        }
    }

    /// Asks the page for what it still holds. A page that hangs does not answer.
    func asks(within limit: Duration) async {
        guard let view = view() else { return }
        let wait = Wait()
        await withCheckedContinuation {
            wait.answer = $0
            view.evaluateJavaScript("globalThis.consoleLines?.all()", in: nil, in: WebPageNews.world) { _ in wait.ends() }
            Task {
                try? await Task.sleep(for: limit)
                wait.ends()
            }
        }
    }

    /// From number `since` on. The newest have the place.
    func answer(since: Int?, errors: Bool) -> [String: ControlJSON] {
        let from = max(since ?? first, first)
        let asked = lines.filter { $0.n >= from && (!errors || $0.level == .error || $0.level == .uncaught) }
        var size = 0, told: [ControlJSON] = []
        for line in asked.reversed() {
            // As JSON: some signs take two, and about 80 for the names and numbers.
            size += line.text.utf8.reduce(80) { $0 + ([0x0A, 0x22, 0x2F, 0x5C].contains($1) ? 2 : 1) }
            if size > Self.answerMost - 512 { break }
            told.append(.object(["n": .number(Double(line.n)), "level": .string(line.level.rawValue), "text": .string(line.text),
                                 "at": .number((line.at * 1000).rounded() / 1000), "count": .number(Double(line.count))]))
        }
        untold = next
        return ["entries": .array(told.reversed()), "next": .number(Double(next)), "dropped": .number(Double(max(0, (lines.first?.n ?? next) - from))),
                "truncated": .bool(told.count < asked.count)]
    }
}

extension WebBlockCommands {
    nonisolated static let consoleArgs = [
        "since": ControlArg(type: "number", summary: "next of your last web.console, to read only what is new; absent: all that is kept of this page"),
        "errors": ControlArg(type: "boolean", summary: "true: only error and uncaught"),
    ]

    /// Not a command on the page: it takes no turn, and what runs there goes on.
    func console(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let since = args.number("since")
        if let since, !(0...9e15).contains(since) || since != since.rounded() { throw ControlError("since is a whole number, next of your last web.console", code: "invalid") }
        let owner = try own(registry, args), view = try consolePage(owner)
        await owner.console.asks(within: .milliseconds(200))
        guard try own(registry, args) === owner, try consolePage(owner) === view else { throw Self.gone("the block was closed, or opened again") }
        var out = owner.console.answer(since: since.map { Int($0) }, errors: args.bool("errors") == true)
        out["address"] = .string(blocks.state(of: owner.id)?.address ?? "")
        return .object(out)
    }

    /// The page of a block the person does not have.
    private func consolePage(_ owner: WebOwner) throws -> WebBlockView {
        if owner.taking.isOn { throw Self.personHas }
        if owner.moving != nil, blocks.state(of: owner.id) == nil { throw Self.personOpens }
        return try pageView(of: owner)
    }
}
