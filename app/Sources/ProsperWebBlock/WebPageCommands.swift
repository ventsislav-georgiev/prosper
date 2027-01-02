import AppKit
import ProsperBlockCore
import ProsperControl
import WebKit

/// #2821: web.snapshot, web.click and web.type. An action looks first whether the person uses the page, then where the
/// element is, and only then sends something; nothing on the page moves before the first of these.
extension WebBlockCommands {
    func snapshot(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let max = args.number("max") ?? 500
        guard (1...2000).contains(max), max == max.rounded() else { throw ControlError("max is a whole number from 1 to 2000", code: "invalid") }
        return try await onPage(registry, args) { page in
            let answer = await page.reader.snapshot(max: Int(max))
            try self.check(page)
            try self.checkTaken(page)   // #2950: what the person types is theirs
            switch answer {
            case .success(let shown):
                try Self.checkAddress(URL(string: shown.address))   // #3621: the page that was read, should another be there again
                guard case .object(var out) = try JSONDecoder().decode(ControlJSON.self, from: JSONEncoder().encode(shown)) else {
                    throw Self.failed(.failed)
                }
                if page.owner.opener != nil { out["address"] = .string(WebAddress.origin(URL(string: shown.address))) }   // #3691: its path can be a code
                out["hidden"] = .bool(!page.isOnScreen)
                if self.blocks.isIncomplete(page.owner.id) { out["incomplete"] = .bool(true) }
                return .object(out)
            case .failure(let failure): throw Self.failed(failure, stale: ControlError.gone("the page changed while it was read: try again"))
            }
        }
    }

    func click(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        try await one(.click(args.string("ref") ?? ""), registry, args)
    }

    func type(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        try await one(.type(try Self.typing(args)), registry, args)
    }

    func one(_ action: WebAction, _ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        try await onPage(registry, args) { page in
            let stop = try await self.act(action, page)
            if case .person(let answer)? = stop { return answer }
            guard case .object(var out) = try await self.done(page) else { throw Self.failed(.failed) }
            if case .notKept? = stop {
                (out["done"], out["kept"]) = (.bool(false), .bool(false))
                out["reason"] = .string([Self.notKept, out.string("reason")].compactMap { $0 }.joined(separator: "; "))   // why there are no changes
            }
            return .object(out)
        }
    }

    /// What web.click, web.type, web.choose and each step of web.steps do (#2953). nil: all of it was sent.
    func act(_ action: WebAction, _ page: WebPage, until end: ContinuousClock.Instant? = nil) async throws -> WebStop? {
        try checkFree(page)
        try checkActs(page)
        try await asksPerson(page, for: action, until: end)   // #3622
        try await clearsFirst(page)   // #3675
        let input = page.input, documents = input.documents
        page.run.isOnPassword = false
        // The name as it was told, from before: the page can give the element another one for what was typed.
        let name = page.reader.name(of: action.ref)
        let stop: WebStop? = switch action {
        case .click(let ref): try await click(ref, page).map(WebStop.person)
        case .type(let typing): try await type(typing, page).map(WebStop.person)
        case .choose(let choice): try await choose(choice, page)
        }
        if stop == nil {   // #3224
            page.run.acted = WebActed(act: WebAct(action.verb, on: page.run.isOnPassword ? nil : name), input: input, documents: documents, given: page.given)
        }
        return stop
    }

    private func click(_ ref: String, _ page: WebPage) async throws -> ControlJSON? {
        let (point, kind) = try await locate(ref, page)
        switch kind {
        case .select, .picker, .file:
            let how = kind == .file ? "ask the person to choose" : "set a list, date, time or colour with web.choose and its own ref, which opens nothing; in a frame that cannot be read, ask the person"
            throw ControlError("a click here would open a menu or a panel on the person's screen: \(how)", code: "invalid")
        case .button, .link, .text, .password, .toggle, .other: break
        }
        try checkTaken(page)
        try checkNoWindow(page)   // it can have come while the element was looked for
        return try stopped(await page.input.click(at: point), page)
    }

    static func typing(_ args: [String: ControlJSON]) throws -> WebTyping {
        let ref = args.string("ref"), text = args.string("text"), replace = args.bool("replace") == true, asKeys = args.bool("keys") == true
        let key = args.string("key").flatMap { name in WebKey.allCases.first { "\($0)" == name } }
        if let text, text.utf8.count > WebInput.limit { throw ControlError("the text is longer than 16 KB", code: "too_large") }
        if let text, asKeys, text.utf8.count > Self.keysLimit {
            throw ControlError("with keys: true the text is at most 4 KB: send it in parts, or without keys", code: "too_large")
        }
        if replace, text == nil { throw ControlError("replace needs a text; an empty one empties the field", code: "invalid") }
        if text != nil, ref == nil { throw ControlError("text needs the ref of a field", code: "invalid") }
        if key == nil, text == nil || (text == "" && !replace) { throw ControlError("give a text, a key or both", code: "invalid") }
        return WebTyping(ref: ref, text: text, replace: replace, asKeys: asKeys, key: key)
    }

    private func type(_ typing: WebTyping, _ page: WebPage) async throws -> ControlJSON? {
        let ref = typing.ref
        if let ref, let stop = try await focus(ref, page) { return stop }
        let opensPanel: WebInput.Question = { await WebFocus.opensPanel(in: page.view) }
        if let text = typing.text {
            if let stop = try takenStop(page) { return stop }
            let result = await page.input.type(text, asKeys: typing.asKeys, replacing: typing.replace, opensPanel: opensPanel)
            if let stop = try stopped(result, page) { return stop }
            page.run.sent = text.count
        }
        if let key = typing.key {
            // A key meant for this document must not go to the next.
            if let ref, !isTaken(page) { _ = try await hasFocus(ref, page) }
            if let stop = try takenStop(page) { return stop }
            let result = await page.input.press(key, opensPanel: opensPanel)
            if let stop = try stopped(result, page, hasRef: ref != nil) { return stop }
        }
        return nil
    }

    // MARK: steps

    func checkFree(_ page: WebPage) throws {
        if page.view.realWindow == nil { throw ControlError("the page is in no window now, so it takes no clicks or keys", code: "unavailable") }
        try checkTaken(page)
        try checkNoWindow(page)   // #3263
        if page.input.isBusy { throw ControlError.busy("the person uses the page") }
    }

    /// #2950: right before something is sent: the waits before it can be longer than the 3 s in which the input itself
    /// would be busy, and the person may have taken the page and given it back meanwhile.
    private func takenStop(_ page: WebPage) throws -> ControlJSON? {
        guard let sent = page.run.sent else { try checkTaken(page); try checkNoWindow(page); return nil }
        return isTaken(page) ? Self.interrupted(sent) : nil
    }

    /// `hold`: see WebReader.locate.
    func locate(_ ref: String, _ page: WebPage, hold: Int = 0) async throws -> (NSPoint, WebElementKind) {
        page.input.agentBegins()   // #3672: it may scroll
        defer { page.input.agentEnds() }
        let place = await page.reader.locate(ref, hold: hold)
        try check(page)
        func conflict(_ why: String) -> ControlError { ControlError("\(why); nothing was sent, take a new snapshot", code: "conflict") }
        switch place {
        case .found(_, let point, let kind):
            page.run.isOnPassword = kind == .password
            return (point, kind)
        case .replaced: throw conflict("the page replaced this element")
        case .covered(let role, let label):
            let name = label.isEmpty ? "" : ", which the page calls \"\(label.prefix(80))\""
            throw conflict("the element is covered by: \(role)\(name)")
        case .hidden: throw conflict("the element is not visible")
        case .turned: throw conflict("the element is in a turned or mirrored frame, where no place is certain")
        case .moving: throw conflict("the element keeps moving")
        case .failure(let failure): throw Self.failed(failure, stale: conflict("this ref is not from one of the last two snapshots of this page"))
        }
    }

    /// The field has the focus after this, by a click when it had none; not nil: the answer when the person took over.
    private func focus(_ ref: String, _ page: WebPage) async throws -> ControlJSON? {
        let (point, kind) = try await locate(ref, page)
        switch kind {
        case .text, .password: break
        case .select, .picker: throw ControlError("this is no field for text: set it with web.choose", code: "invalid")
        case .file: throw ControlError("this is no field for text: ask the person to choose the file", code: "invalid")
        case .button, .link, .toggle, .other:
            throw ControlError("this is no field for text: click it, or give a key without a ref", code: "invalid")
        }
        try checkTaken(page)   // before the question too: a page given back has no ref of this command any more
        if try await hasFocus(ref, page) { return nil }
        try checkTaken(page)
        try checkNoWindow(page)
        let result = await page.input.click(at: point)
        if let stop = try stopped(result, page) { return stop }
        let end = ContinuousClock.now + .seconds(1)
        while true {
            if isTaken(page) { return Self.interrupted(0) }
            if try await hasFocus(ref, page) { return nil }
            if page.input.isBusy { return Self.interrupted(0) }
            if ContinuousClock.now >= end {
                throw ControlError("the field did not take the focus, so nothing was typed", code: "conflict")
            }
            await pause(.milliseconds(50))
            try check(page)
        }
    }

    /// The ref was found a moment ago, so a stale one means that the page went on to another document.
    private func hasFocus(_ ref: String, _ page: WebPage) async throws -> Bool {
        let answer = await page.reader.isFocused(ref)
        try check(page)
        switch answer {
        case .success(let yes): return yes
        case .failure(let failure): throw Self.failed(failure, stale: ControlError.gone("another page came, so nothing more was sent"))
        }
    }

    // MARK: answers

    /// #2839: what was asked for was sent. So no trouble of the page after that is an error: an agent that gets one sends it again.
    func done(_ page: WebPage) async throws -> ControlJSON {
        .object(try await told(page).merging(["done": .bool(true)]) { $1 })
    }

    /// Where the page is and what is other on it than the agent was told last, which this tells: after what was sent and after a wait (#2795).
    func told(_ page: WebPage) async throws -> [String: ControlJSON] {
        let news = await settled(page)
        // Nothing waits from here on, so what is looked at now holds for the whole answer.
        try checkRun(page)
        guard let state = blocks.state(of: page.owner.id) else { throw Self.closed(page.owner) }
        var out: [String: ControlJSON] = ["address": .string(state.address), "loading": .bool(state.isLoading)]
        func none(_ why: String) { (out["changes"], out["reason"]) = (.null, .string(why)) }
        if isTaken(page) {
            out["taken"] = .bool(true)
            return out
        }
        if state.isCrashed {
            none("the page crashed: use web.open with this block")
            return out
        }
        // #3621: what was asked for was sent, so this is no error; but nothing of this page is told.
        if let host = blocks.block(page.owner.id)?.neverHost {
            none(Self.never(host).message)
            return out
        }
        try check(page)
        if let why = page.view.guardian.block?.refusedWindow { out["window"] = .string(why) }
        if let window = opened(page.owner) { out["opened"] = window }   // #3263
        switch news {
        case .untold: break
        case .newPage:
            page.reader.tellsNew()
            out["changes"] = .object(["newPage": .bool(true)])
        case .changes(let changes, let isSettled, _):
            guard let json = Self.json(changes, isSettled) else { none("the page could not be read"); break }
            page.reader.tells(changes)
            out["changes"] = json
        case .failed(let failure): none(failure == .unresponsive ? "the page did not answer in time" : "the page could not be read")
        }
        return out
    }

    enum News {
        /// Nothing to compare with, or nobody to tell.
        case untold
        case newPage
        /// `isCut`: the look after this one got no answer before the second was over, so the page is slow or hangs (#3084).
        case changes(WebChanges, isSettled: Bool, isCut: Bool = false)
        case failed(WebReadFailure)
    }

    /// Looks until two looks in a row are the same, for 1 s at most.
    func settled(_ page: WebPage) async -> News {
        guard page.reader.hasTold else { return .untold }
        let end = ContinuousClock.now + .seconds(1), step = Duration.milliseconds(100)
        var seen: WebChanges?
        while true {
            if isTaken(page) || (try? check(page)) == nil { return .untold }
            if blocks.state(of: page.owner.id)?.isLoading == true { return .newPage }
            switch await page.reader.changes(before: seen?.snapshot, until: end) {
            case .success(let now):
                if now.isNew || blocks.state(of: page.owner.id)?.isLoading == true { return .newPage }
                if now.isSame == true { return .changes(now, isSettled: true) }
                seen = now
            case .failure(.unresponsive): return seen.map { News.changes($0, isSettled: false, isCut: true) } ?? .failed(.unresponsive)
            case .failure(.stale): return .newPage   // the document went away during the look; done() tells a crash from it
            case .failure(.failed): return .failed(.failed)
            }
            if ContinuousClock.now + step >= end { return seen.map { News.changes($0, isSettled: false) } ?? .failed(.unresponsive) }
            await pause(step)
        }
    }

    private static func json(_ changes: WebChanges, _ isSettled: Bool) -> ControlJSON? {
        guard let snapshot = changes.snapshot, let base = changes.base, let gone = changes.gone,
              let added = nodes(changes.added), let changed = nodes(changes.changed) else { return nil }
        return .object(["snapshot": .number(Double(snapshot)), "base": .number(Double(base)), "settled": .bool(isSettled),
                        "added": added, "changed": changed, "gone": .array(gone.map { .string($0) }), "truncated": .bool(changes.truncated == true)])
    }

    private static func nodes(_ nodes: [WebNode]?) -> ControlJSON? {
        nodes.flatMap { try? JSONDecoder().decode(ControlJSON.self, from: JSONEncoder().encode($0)) }
    }

    private static func interrupted(_ sent: Int) -> ControlJSON {
        .object(["done": .bool(false), "interrupted": .bool(true), "sent": .number(Double(sent))])
    }

    /// nil: go on. `before`: what this action sent so far, nil when it did nothing to the page yet; only then is
    /// the answer `busy`, which promises that.
    func stopped(_ result: WebInputResult, _ page: WebPage, hasRef: Bool = true) throws -> ControlJSON? {
        let before = page.run.sent
        switch result {   // before the check: a step that ran out of time says it too
        case .done: page.run.sent = before ?? 0
        case .interrupted(let sent), .unanswered(let sent): page.run.sent = (before ?? 0) + sent
        case .withheld(_, let sent): if before != nil || sent > 0 { page.run.sent = (before ?? 0) + sent }
        case .busy, .gone, .refused: break
        }
        try checkThere(page)   // what came after the last of it is for `told`; the next event asks again (WebInput)
        switch result {
        case .done: return nil
        case .busy:
            guard let before else {
                try checkTaken(page)
                throw ControlError.busy("the person uses the page")
            }
            return Self.interrupted(before)
        case .interrupted(let sent): return Self.interrupted((before ?? 0) + sent)
        case .gone:
            try checkActs(page)
            throw ControlError.gone("another page came or the pane was closed, so nothing more was sent")
        case .unanswered(let sent):
            // Every key counts itself before its wait, so 0 is a click.
            if sent == 0 {
                throw ControlError("the page hangs: it got a click but did not answer it, and may still act on it: take a new snapshot before you click again", code: "unresponsive")
            }
            throw ControlError("the page hangs: it did not answer a key; \((before ?? 0) + sent) letters and keys were sent", code: "unresponsive")
        case .withheld(let failure, let sent): throw Self.withheld(failure, sent: (before ?? 0) + sent, hasRef: hasRef)
        case .refused(let reason): throw ControlError("\(reason): nothing was sent", code: "conflict")
        }
    }

    /// With a ref the page or a Tab of the text moved the focus there; without one the caller sent the key there.
    static func withheld(_ failure: WebReadFailure?, sent: Int, hasRef: Bool) -> ControlError {
        let count = sent == 0 ? "" : "; \(sent) letters and keys were sent before"
        guard let failure else {
            return ControlError("the focus is on a list, a picker or a frame that cannot be read, where this key can open a menu on the person's screen: the key was not sent\(count)",
                                code: hasRef ? "conflict" : "invalid")
        }
        let error = failed(failure, stale: ControlError.gone("another page came, so the key was not sent"))
        return ControlError(error.message + count, code: error.code)
    }

    static func failed(_ failure: WebReadFailure, stale: ControlError? = nil) -> ControlError {
        switch failure {
        case .stale: stale ?? ControlError.gone("another page came")
        case .unresponsive: ControlError("the page hangs: it did not answer in time", code: "unresponsive")
        case .failed: ControlError("the page could not be read", code: "unavailable")
        }
    }
}

extension WebPage {
    /// The person can see it, as far as macOS tells.
    var isOnScreen: Bool {
        guard let window = view.realWindow, !view.isHeld else { return false }   // #3352: the holder says it is visible
        return window.isVisible && window.occlusionState.contains(.visible) && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
    }
}
