import Foundation
import ProsperBlockCore
import ProsperControl
import ProsperEngineKernel
import WebKit

/// #2968: one line of a page's console, or the same line several times right after itself. `text` is as the page sent it.
struct WebConsoleLine: Equatable {
    enum Level: String {
        case error, warn, info, log, debug, uncaught
        /// #3224: from WebKit, never from the page's script: what the page asked and what it wanted to download.
        case alert, confirm, prompt, download
        var isWritten: Bool { [.error, .warn, .info, .log, .debug, .uncaught].contains(self) }
    }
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
///
/// A Command key can be the app's, so it takes the page only once the page used it, and the page can write a line before our
/// side hears of that. So from the word that such a key came (before any handler of the page) to the word whether the
/// page used it, what comes is put aside: it goes in after the last of these keys, unless the page was taken by then. An answer
/// meanwhile is as if it had not come. A word that never comes, because the frame removed itself or the page hides its keys from
/// us, counts after a second as a change of the turn, and as a used key once the page answers something else (#2976).
@MainActor final class WebConsole {
    nonisolated static let most = 500, textMost = 2 * 1024, answerMost = 64 * 1024
    /// What one answer cleans at most, in UTF-16.
    nonisolated static let cleanMost = 64 * 1024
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
    /// A timer of ours ran in this document. Without scripts our start script still runs, but no timer and no listener.
    private var runsScripts = false
    private var site: [String] = []
    /// #3621: the host of this document when it is never for agents. From WebKit, so also while the address is not known yet.
    private(set) var neverHost: String?
    /// An agent may use the block and the person does not have the page.
    var isFree: @MainActor () -> Bool = { false }
    var view: @MainActor () -> WebBlockView? = { nil }
    /// Bundles that came, kept or not; for the tests.
    private(set) var came = 0
    /// Lines cleaned for an answer; for the tests.
    private(set) var cleaned = 0

    // MARK: whose lines

    /// The page is somebody else's from now on.
    func turns(keeps: Bool = false) {
        turn += 1
        aside = []
        let mine = turn
        if keeps { heard = mine }
        view()?.evaluateJavaScript("globalThis.consoleLines?.set(\(isFree() ? turn : 0), \(keeps)), 0", in: nil, in: WebPageNews.world) { [weak self] in
            if case .success = $0, let self, turn == mine { heard = mine }
        }
    }

    // MARK: what the page asked of WebKit (#3224)

    /// The turn the page has heard of. An alert, a confirm and a prompt hold the page's thread until we answer (WebKit sends them as
    /// synchronous messages), so `turns` cannot run in the page between a question and its answer: a question that comes after
    /// `heard` was asked after it. That holds only while `asked` runs in the same call as the answer: no Task, no await in between.
    private var heard = -1
    /// The turn right after this document began; nothing of the above happened since as long as it is the present one.
    private var documentTurn = -1
    /// A move of the main frame that began in no agent's time has not started yet; and the turn in which the newest one started, if
    /// it began in an agent's time. A redirect asks again without a start, so the start is what counts.
    private var isTheirMove = false, moveTurn = -1
    private var start = ContinuousClock.now
    private var isAgentsTime: Bool { !isBetween && isFree() && heard == turn }

    /// The text of an alert, a confirm or a prompt.
    func asked(_ level: WebConsoleLine.Level, _ text: String, from frame: WKFrameInfo) {
        if isAgentsTime, isOurs(frame) { tells(level, text) }
    }

    /// The main frame wants to go somewhere, or the page wants a window.
    func moves() { if !isAgentsTime { isTheirMove = true } }
    func moveStarts() { (moveTurn, isTheirMove) = (isAgentsTime && !isTheirMove ? turn : -1, false) }

    enum Download {
        /// A link says that it is one.
        case link
        /// The answer to a move of the main frame, or of another one. Of the latter WebKit tells no start, so it counts only while
        /// nobody else had the page since the document began.
        case answer, frameAnswer
    }

    /// The address as the script gives that of a part that did not load: no query, no fragment; empty for one the page made itself.
    /// WebKit does not say which frame an answer was for, and a frame of another site could write to the agent by its path: only a
    /// file of the page's own site, or of a move of the page itself, has one.
    func downloads(_ url: URL?, _ how: Download) {
        let began = switch how {
        case .link: turn
        case .answer: moveTurn
        case .frameAnswer: documentTurn
        }
        guard isAgentsTime, began == turn else { return }
        let isWeb = ["http", "https"].contains(url?.scheme?.lowercased())
        let hasPath = how == .answer || isPagesSite(url)
        tells(.download, isWeb ? WebAddress.origin(url) + (hasPath ? url?.path(percentEncoded: true) ?? "" : "") : "")
    }

    private func isPagesSite(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        return [scheme, host, "\(url.port ?? 0)"] == site
    }

    /// Cut here: the page can send any length.
    private func tells(_ level: WebConsoleLine.Level, _ text: String) {
        let all = text as NSString
        let at = (ContinuousClock.now - start) / .seconds(1)
        comes([Came(lost: 0, level: level, text: all.length > Self.textMost ? all.substring(to: Self.textMost + 1) : text, at: at, count: 1)])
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
        commandsEnd()   // the keys were the older document's
        (isBetween, runsScripts, neverHost) = (true, false, nil)
    }

    /// The main frame's document started, or came back from the history.
    func began(_ origin: WKSecurityOrigin) {
        clear()
        commandsEnd()
        (site, isBetween, runsScripts) = (Self.site(origin), false, false)
        (start, isTheirMove) = (.now, false)
        let address = URL(string: "https://\(origin.host)")
        neverHost = WebAgentHosts.kind(of: address) == .never ? address.flatMap(WebAgentHosts.host(of:)) : nil   // before `turns`, which asks `isFree`
        turns(keeps: vouched == turn)
        documentTurn = turn
    }

    /// #3691: nothing from before is told any more.
    func drops() { clear() }

    func scriptsRun() { runsScripts = true }

    /// The process ended or the block did.
    func ended() { committed() }

    private func clear() {
        (lines, aside) = ([], [])
        first = next
    }

    private static func site(_ o: WKSecurityOrigin) -> [String] { [o.protocol, o.host, "\(o.port)"] }

    // MARK: a bundle

    /// Only from the frames a snapshot reads, those of the page's own site, as WebKit says it.
    func takes(_ body: Any, from frame: WKFrameInfo) { takes(body, isOurs: isOurs(frame)) }

    private func isOurs(_ frame: WKFrameInfo) -> Bool {
        frame.isMainFrame || !frame.securityOrigin.host.isEmpty && Self.site(frame.securityOrigin) == site
    }

    func takes(_ body: Any, isOurs: Bool) {
        came += 1
        guard isOurs, !isBetween, isFree(), let parts = body as? [Any], parts.count == 3, parts[0] as? Int == turn,
              let after = parts[1] as? Double, after.isFinite, let text = parts[2] as? String, let bundle = Self.parsed(text) else { return }
        comes(bundle.lines.enumerated().map { i, new in
            Came(lost: i == 0 ? bundle.dropped : 0, level: new.level, text: new.text, at: max(0, new.at + after / 1000), count: new.count)
        })
    }

    private func comes(_ all: [Came]) {
        if commands + unheard == 0 { return goIn(all) }
        aside += all
        let over = aside.count - Self.most
        guard over > 0 else { return }
        let lost = aside[..<over].reduce(0) { $0 + $1.lost + 1 }
        aside.removeFirst(over)
        aside[0].lost += lost
    }

    /// A line without its number. `lost`: how many before it no longer fit.
    private struct Came { var lost: Int; let level: WebConsoleLine.Level, text: String, at: Double, count: Int }

    private func goIn(_ all: [Came]) {
        for new in all {
            next += new.lost
            // As NSString: letter for letter, at the cost of a comparison of memory.
            if new.lost == 0, let last = lines.last, last.n >= untold, last.level == new.level, (last.text as NSString).isEqual(to: new.text) {
                lines[lines.count - 1].count = min(last.count + new.count, Self.countMost)
            } else {
                lines.append(WebConsoleLine(n: next, level: new.level, text: new.text, at: new.at, count: new.count))
                next += 1
            }
        }
        if lines.count > Self.most { lines.removeFirst(lines.count - Self.most) }
    }

    nonisolated static let countMost = 1_000_000_000

    // MARK: a Command key of which nobody knows yet whether the page uses it

    private var aside: [Came] = []
    /// Keys the view got and of which the page said nothing yet, and those whose second word has not come.
    private var unheard = 0, commands = 0
    private var newestKey = -TimeInterval.infinity
    /// Until the end of this turn: the app tries a key that the page did not use.
    private var isBack = false
    /// The page hung since its last word.
    private var wasLate = false
    /// One for each start of the second and for its end: what an earlier one asked the page counts no more.
    private var commandRound = 0
    private var commandClock: Task<Void, Never>?
    /// The second; the tests hold or end it here.
    var commandWait: @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(1)) }

    /// WebKit is about to get such a key. One that the page did not use comes through the app again, with the time it had, and in
    /// the same call AppKit can try another in its place (Command-"+" for "="): the page gets neither. A document that runs no
    /// scripts (raw files of a code host come so) cannot use a key, and would never say so.
    func commandSent(at time: TimeInterval) {
        if isBack || !runsScripts { return }
        guard time > newestKey else {
            isBack = true
            Task { isBack = false }
            return
        }
        newestKey = time
        unheard += 1
        commandClockStarts()
    }

    /// The page gets such a key now, in whatever frame.
    func commandCame() {
        unheard = max(0, unheard - 1)
        commands += 1
        wasLate = false
        commandClockStarts()
    }

    private func commandClockStarts() {
        commandRound += 1
        commandClock?.cancel()
        let wait = commandWait, round = commandRound
        commandClock = Task { [weak self] in
            await wait()
            if !Task.isCancelled { self?.commandIsLost(round) }
        }
    }

    /// The page used the key or did not; when it did, the page was taken just before and nothing is aside any more.
    func commandEnded() {
        commands = max(0, commands - 1)
        if commands + unheard == 0 { return commandsEnd() }
        commandClockStarts()   // the page goes on, and WebKit gives it the next key only now
    }

    private func commandsEnd() {
        (unheard, commands, wasLate, commandRound) = (0, 0, false, commandRound + 1)
        commandClock?.cancel()
        let all = aside
        aside = []
        goIn(all)
    }

    /// The frame is gone, or the page hangs in its handler. In doubt left out. What comes from now on stays aside until the page
    /// answers: a page that hung says its word before that, since its timer is the older one. One that answers and still said nothing
    /// may have used the key, so the page is the person's. A page that answers late gets one more second: keys can still wait for it.
    private func commandIsLost(_ round: Int) {
        turns()
        guard let view = view() else { return commandsEnd() }
        let asked = ContinuousClock.now
        view.callAsyncJavaScript("await new Promise(done => setTimeout(done))", arguments: [:], in: nil, in: WebPageNews.world) { [weak self] _ in
            guard let self, commandRound == round else { return }
            if !wasLate, ContinuousClock.now - asked > .milliseconds(200) {
                wasLate = true
                return commandClockStarts()
            }
            view.input.surelyEdited()
            commandsEnd()
        }
    }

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
                  let level = WebConsoleLine.Level(rawValue: String(parts[0])), level.isWritten, let count = Int(parts[1]), count > 0,
                  let at = Double(parts[2]), (0...1e9).contains(at),
                  let length = Int(parts[3]), (0...textMost + 1).contains(length), length <= all.length - place else { return nil }
            lines.append((level, min(count, countMost), at, all.substring(with: NSRange(location: place, length: length))))
            place += length
        }
        return (dropped, lines)
    }

    /// Without what cannot be seen, as in a snapshot, but with its line breaks; at most 2 KB, and "…" at the end when it was cut.
    /// Slow with letters outside ASCII (500 long lines: 0.3 s), so only for what an answer tells.
    private func shown(_ text: String) -> String {
        cleaned += 1
        let textMost = Self.textMost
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
        var size = 0, read = 0, told: [ControlJSON] = []
        for line in asked.reversed() {
            // Also when nothing is left of the lines: cleaning is the cost.
            read += line.text.utf16.count
            if read > Self.cleanMost { break }
            let text = shown(line.text)
            // As JSON: some signs take two, and about 80 for the names and numbers.
            size += text.utf8.reduce(80) { $0 + ([0x0A, 0x22, 0x2F, 0x5C].contains($1) ? 2 : 1) }
            if size > Self.answerMost - 512 { break }
            told.append(.object(["n": .number(Double(line.n)), "level": .string(line.level.rawValue), "text": .string(text),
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
        let owner = try own(registry, args), view = try consolePage(owner), lines = blocks.block(owner.id)?.console() ?? owner.console
        await lines.asks(within: .milliseconds(200))
        guard try own(registry, args) === owner, try consolePage(owner) === view else { throw owner.opener == nil ? ControlError.gone("the block was closed, or opened again") : Self.closed(owner) }
        var out = lines.answer(since: since.map { Int($0) }, errors: args.bool("errors") == true)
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
