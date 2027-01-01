import Foundation
import ProsperBlockCore
import ProsperControl

/// One web.click, web.type or web.choose whose arguments are good.
enum WebAction: Sendable {
    case click(String)
    case type(WebTyping)
    case choose(WebChoice)

    /// About how long its keys take, 7.5 ms each: a text that cannot be finished in time is not begun.
    var time: Duration {
        if case .type(let typing) = self, typing.asKeys { .milliseconds(10 * (typing.text?.count ?? 0)) } else { .zero }
    }

    /// #3224: for the pane's line. A key alone goes to what has the focus, whatever ref came with it.
    var verb: WebAct.Verb {
        switch self {
        case .click: .clicked
        case .type(let typing): typing.text == nil ? .pressed : .typed
        case .choose: .set
        }
    }
    var ref: String? {
        switch self {
        case .click(let ref): ref
        case .type(let typing): typing.text == nil ? nil : typing.ref
        case .choose(let choice): choice.ref
        }
    }
}

/// Why an action that is no error is not done.
enum WebStop: Sendable {
    /// The person came in between; the answer that says so.
    case person(ControlJSON)
    /// All of it was sent, but the page put its field back or set it to something else.
    case notKept
}

struct WebTyping: Sendable {
    var ref, text: String?
    var replace, asKeys: Bool
    var key: WebKey?
}

/// #2953: web.steps, several clicks, texts and choices in one command. Each runs through the code of the single command.
extension WebBlockCommands {
    nonisolated static let stepsMost = 20
    /// The command line gives up after 70 s (ControlCLI.replyTimeout). A step that still runs after this is ended, which takes 5 s
    /// at most (WebReader.limit), and the last look 1 s.
    static let stepsLimit: Duration = .seconds(60)

    func steps(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let actions = try Self.actions(args), end = clock() + Self.stepsLimit
        return try await onPage(registry, args) { page in
            let document = page.input.documents
            var count = 0, stop: ControlError?
            for action in actions {
                page.run.sent = nil
                do {
                    if count > 0 { try await self.look(page, since: document) }
                    if self.clock() + action.time >= end { throw Self.late("this step was not begun") }
                    try await self.run(action, page, until: end)
                    count += 1
                } catch let error as ControlError {
                    try self.checkRun(page)   // closed, no longer shared, or nobody waits: the error of a single command
                    if count == 0, page.run.sent == nil { throw error }
                    stop = error
                    break
                }
            }
            guard case .object(var out) = try await self.done(page) else { throw Self.failed(.failed) }
            (out["done"], out["steps"]) = (.bool(stop == nil), .number(Double(count)))
            if let stop {
                var why: [String: ControlJSON] = ["step": .number(Double(count + 1)), "code": .string(stop.code ?? "invalid"), "message": .string(stop.message)]
                if let sent = page.run.sent { why["sent"] = .number(Double(sent)) }
                out["stopped"] = .object(why)
            }
            return .object(out)
        }
    }

    /// All of them are checked before the first is sent.
    private static func actions(_ args: [String: ControlJSON]) throws -> [WebAction] {
        guard case .array(let steps)? = args["steps"], (1...stepsMost).contains(steps.count) else {
            throw ControlError("steps is a list of 1 to \(stepsMost) steps", code: "invalid")
        }
        return try steps.enumerated().map { index, step in
            do { return try action(step) } catch let error as ControlError {
                throw ControlError("step \(index + 1): \(error.message); nothing was sent", code: "invalid")
            }
        }
    }

    private static func action(_ step: ControlJSON) throws -> WebAction {
        if case .object(let one) = step, one.count == 1 {
            if let ref = one.string("click") { return .click(ref) }
            if case .object(let args)? = one["type"] {
                // The check the registry makes for a web.type.
                try ControlCommand(name: "type", summary: "", args: typeArgs, mutates: true, run: { _, _ in .null }).validate(args)
                return .type(try typing(args))
            }
            if case .object(let args)? = one["choose"] {
                try ControlCommand(name: "choose", summary: "", args: chooseArgs, mutates: true, run: { _, _ in .null }).validate(args)
                guard let choice = try choosing(args) else { throw ControlError("choose needs options or a value") }
                return .choose(choice)
            }
        }
        throw ControlError("it is not {\"click\": ref}, {\"type\": {ref, text, replace, keys, key}} or {\"choose\": {ref, options or value}}")
    }

    /// The look after a single command, for what stops the rest. Nothing of it counts as told.
    private func look(_ page: WebPage, since document: Int) async throws {
        // With nothing told there is nothing to compare and so no wait, but a click needs a moment to open a page.
        if !page.reader.hasTold { await pause(.milliseconds(100)) }
        let news = await settled(page)
        let other = ControlError.gone("another page came or is loading, so this step was not sent")
        func checkSame() throws {
            try check(page)
            try checkTaken(page)
            if page.input.documents != document || blocks.state(of: page.owner.id)?.isLoading == true { throw other }
        }
        try checkSame()
        switch news {
        case .untold, .changes(_, _, isCut: false): break
        case .newPage: throw other
        case .changes(_, _, isCut: true):
            // Whether it answers at all; what it says does not matter.
            let answer = await page.reader.isOnToldPage(until: .now + answerLimit)
            try checkSame()
            switch answer {
            case .success: break
            case .failure(let failure): throw Self.failed(failure, stale: other)
            }
        case .failed(let failure): throw Self.failed(failure)
        }
    }

    /// Ends the step when the time is over. A caller that goes away ends it too.
    private func run(_ action: WebAction, _ page: WebPage, until end: ContinuousClock.Instant) async throws {
        let step = Task { try await self.act(action, page, until: end) }
        let watch = Task {
            while !Task.isCancelled {
                if self.clock() >= end {
                    page.run.isLate = true
                    return step.cancel()
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { watch.cancel() }
        let stop: WebStop?
        do {
            stop = try await withTaskCancellationHandler { try await step.value } onCancel: { step.cancel() }
        } catch let error as ControlError {
            throw page.run.isLate ? Self.late("this step was ended") : error
        }
        switch stop {
        case nil: break
        case .person: throw ControlError(page.owner.taking.isOn ? Self.takenWords : "the person used the page meanwhile", code: "interrupted")
        case .notKept: throw ControlError(Self.notKept, code: "not_kept")
        }
    }

    private static func late(_ what: String) -> ControlError {
        ControlError("the time of one call is over, so \(what): go on in another call", code: "deadline")
    }
}
