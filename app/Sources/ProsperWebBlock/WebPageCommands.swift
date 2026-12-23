import AppKit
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
            switch answer {
            case .success(let shown):
                guard case .object(var out) = try JSONDecoder().decode(ControlJSON.self, from: JSONEncoder().encode(shown)) else {
                    throw Self.failed(.failed)
                }
                out["hidden"] = .bool(!page.isOnScreen)
                return .object(out)
            case .failure(let failure): throw Self.failed(failure, stale: Self.gone("the page changed while it was read: try again"))
            }
        }
    }

    func click(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let ref = args.string("ref") ?? ""
        return try await onPage(registry, args) { page in
            try self.checkFree(page)
            let (point, kind) = try await self.locate(ref, page)
            switch kind {
            case .select, .picker, .file:
                throw ControlError("a click here would open a menu or a panel on the person's screen: ask the person to choose", code: "invalid")
            case .button, .link, .text, .password, .toggle, .other: break
            }
            let result = await page.input.click(at: point)
            if let stop = try self.stopped(result, page, before: nil) { return stop }
            return try self.done(page)
        }
    }

    func type(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let ref = args.string("ref"), text = args.string("text"), replace = args.bool("replace") == true, asKeys = args.bool("keys") == true
        let key = args.string("key").flatMap { name in WebKey.allCases.first { "\($0)" == name } }
        if let text, text.utf8.count > WebInput.limit { throw ControlError("the text is longer than 16 KB", code: "too_large") }
        if let text, asKeys, text.utf8.count > Self.keysLimit {
            throw ControlError("with keys: true the text is at most 4 KB: send it in parts, or without keys", code: "too_large")
        }
        if replace, text == nil { throw ControlError("replace needs a text; an empty one empties the field", code: "invalid") }
        if text != nil, ref == nil { throw ControlError("text needs the ref of a field", code: "invalid") }
        if key == nil, text == nil || (text == "" && !replace) { throw ControlError("give a text, a key or both", code: "invalid") }
        return try await onPage(registry, args) { page in
            try self.checkFree(page)
            var sent: Int?
            if let ref {
                let (stop, clicked) = try await self.focus(ref, page)
                if let stop { return stop }
                if clicked { sent = 0 }
            }
            let opensPanel: WebInput.Question = { await WebFocus.opensPanel(in: page.view) }
            if let text {
                let result = await page.input.type(text, asKeys: asKeys, replacing: replace, opensPanel: opensPanel)
                if let stop = try self.stopped(result, page, before: sent) { return stop }
                sent = text.count
            }
            if let key {
                // A key meant for this document must not go to the next.
                if let ref { _ = try await self.hasFocus(ref, page) }
                let result = await page.input.press(key, opensPanel: opensPanel)
                if let stop = try self.stopped(result, page, before: sent, hasRef: ref != nil) { return stop }
            }
            return try self.done(page)
        }
    }

    // MARK: steps

    private func checkFree(_ page: WebPage) throws {
        if page.view.window == nil { throw ControlError("the page is in no window now, so it takes no clicks or keys", code: "unavailable") }
        if page.input.isBusy { throw Self.busy("the person uses the page") }
    }

    private func locate(_ ref: String, _ page: WebPage) async throws -> (NSPoint, WebElementKind) {
        let place = await page.reader.locate(ref)
        try check(page)
        func conflict(_ why: String) -> ControlError { ControlError("\(why); nothing was sent, take a new snapshot", code: "conflict") }
        switch place {
        case .found(_, let point, let kind): return (point, kind)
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

    /// The field has the focus after this, by a click when it had none. `stop`: the answer when the person took over.
    private func focus(_ ref: String, _ page: WebPage) async throws -> (stop: ControlJSON?, clicked: Bool) {
        let (point, kind) = try await locate(ref, page)
        switch kind {
        case .text, .password: break
        case .button, .link, .select, .picker, .file, .toggle, .other:
            throw ControlError("this is no field for text: click it, or give a key without a ref", code: "invalid")
        }
        if try await hasFocus(ref, page) { return (nil, false) }
        let result = await page.input.click(at: point)
        if let stop = try stopped(result, page, before: nil) { return (stop, false) }
        let end = ContinuousClock.now + .seconds(1)
        while true {
            if try await hasFocus(ref, page) { return (nil, true) }
            if page.input.isBusy { return (Self.interrupted(0), true) }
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
        case .failure(let failure): throw Self.failed(failure, stale: Self.gone("another page came, so nothing more was sent"))
        }
    }

    // MARK: answers

    private func done(_ page: WebPage) throws -> ControlJSON {
        guard let state = blocks.state(of: page.owner.id) else { throw Self.gone("the block was closed") }
        return .object(["done": .bool(true), "address": .string(state.address), "loading": .bool(state.isLoading)])
    }

    private static func interrupted(_ sent: Int) -> ControlJSON {
        .object(["done": .bool(false), "interrupted": .bool(true), "sent": .number(Double(sent))])
    }

    /// nil: go on. `before`: the letters this command sent so far, nil when it did nothing to the page yet; only then is
    /// the answer `busy`, which promises that.
    private func stopped(_ result: WebInputResult, _ page: WebPage, before: Int?, hasRef: Bool = true) throws -> ControlJSON? {
        try check(page)
        switch result {
        case .done: return nil
        case .busy:
            guard let before else { throw Self.busy("the person uses the page") }
            return Self.interrupted(before)
        case .interrupted(let sent): return Self.interrupted((before ?? 0) + sent)
        case .gone: throw Self.gone("another page came or the pane was closed, so nothing more was sent")
        case .unanswered(let sent):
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
        let error = failed(failure, stale: gone("another page came, so the key was not sent"))
        return ControlError(error.message + count, code: error.code)
    }

    private static func failed(_ failure: WebReadFailure, stale: ControlError? = nil) -> ControlError {
        switch failure {
        case .stale: stale ?? gone("another page came")
        case .unresponsive: ControlError("the page hangs: it did not answer in time", code: "unresponsive")
        case .failed: ControlError("the page could not be read", code: "unavailable")
        }
    }
}

extension WebPage {
    /// The person can see it, as far as macOS tells.
    var isOnScreen: Bool {
        guard let window = view.window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible) && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
    }
}

/// Asks the page, in a world of its own, whether a key on what has the focus can open a system menu or panel.
@MainActor enum WebFocus {
    private static let world = WKContentWorld.world(name: "prosper-web-focus")
    /// The getters come from the prototypes: an element's name can stand in for a property. They work on a frame's nodes too.
    private static let source = """
    const get = (type, name, on) => Object.getOwnPropertyDescriptor(type.prototype, name).get.call(on);
    try {
      let el = get(Document, 'activeElement', document);
      while (el) {
        const name = get(Element, 'localName', el), root = get(Element, 'shadowRoot', el);
        if (name === 'select') return true;
        if (name === 'input') {
          return ['date', 'time', 'datetime-local', 'month', 'week', 'color', 'file'].includes(get(HTMLInputElement, 'type', el));
        }
        if (name === 'iframe' || name === 'frame') {
          const inner = get(name === 'frame' ? HTMLFrameElement : HTMLIFrameElement, 'contentDocument', el);
          if (!inner) return true;
          el = get(Document, 'activeElement', inner);
        } else {
          el = root && get(ShadowRoot, 'activeElement', root);
        }
      }
      return false;
    } catch { return true; }
    """

    @MainActor private final class Once {
        var waiting: CheckedContinuation<Result<Bool, WebReadFailure>, Never>?
        init(_ waiting: CheckedContinuation<Result<Bool, WebReadFailure>, Never>) { self.waiting = waiting }
        func answer(_ result: Result<Bool, WebReadFailure>) {
            waiting?.resume(returning: result)
            waiting = nil
        }
    }

    static func opensPanel(in view: WKWebView) async -> Result<Bool, WebReadFailure> {
        await withCheckedContinuation { waiting in
            let once = Once(waiting)
            let clock = Task {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { once.answer(.failure(.unresponsive)) }
            }
            view.callAsyncJavaScript(source, arguments: [:], in: nil, in: world) { result in
                clock.cancel()
                switch result {
                case .success(let value): once.answer((value as? Bool).map { .success($0) } ?? .failure(.failed))
                case .failure: once.answer(.failure(.stale))
                }
            }
        }
    }
}
