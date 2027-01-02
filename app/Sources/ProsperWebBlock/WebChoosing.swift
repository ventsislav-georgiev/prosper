import Foundation
import ProsperBlockCore
import ProsperControl

/// One web.choose whose arguments are good.
struct WebChoice: Sendable {
    /// `nth` counts from 1 among the enabled options with that label; 0: not given.
    struct Option: Equatable, Sendable { var label: String, nth = 0 }
    enum What: Equatable, Sendable { case options([Option]), value(String) }
    var ref: String, what: What
}

/// What can be chosen in a field, told as a snapshot tells it.
struct WebChoices: Codable, Sendable {
    struct Option: Codable, Sendable { var label: String, chosen, disabled: Bool, group: String? }
    var options: [Option]?
    var truncated: Bool?
    var value, min, max, step: String?
    /// Instead of all of these for a field whose value a snapshot does not tell.
    var filled: Bool?
}

/// What the script answers to either. `index`: of the option in the call that stands in the way.
struct WebChoiceAnswer: Decodable, Sendable {
    var state: String
    var told: WebChoices?
    var index: Int?
}

/// #2955: web.choose. A click on a list, a date or a colour opens a menu or a panel on the person's screen, so these are set by
/// script. No click and no key goes to the page, and the focus stays where it is: web.type gives it only by a click.
extension WebBlockCommands {
    nonisolated static let choicesMost = 50

    /// What web.choose takes besides the block; a step of web.steps too.
    nonisolated static let chooseArgs = [
        "ref": ControlArg(type: "string", required: true, summary: "the field, from web.snapshot or changes"),
        "options": ControlArg(type: "array", summary: "for a list: 1 to \(choicesMost) labels, one unless it takes several, where they replace the whole choice and [] empties it; {\"label\": .., \"nth\": 2} for one of several with the same label, counted from 1 without the disabled ones"),
        "value": ControlArg(type: "string", summary: "for a date, time, colour or slider, as HTML writes it: 2026-12-25, 14:30, 2026-12-25T14:30, #ff8800, 5"),
    ]

    func choose(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        if let choice = try Self.choosing(args) { return try await one(.choose(choice), registry, args) }
        return try await onPage(registry, args) { page in
            try self.checkNoWindow(page)   // #3263
            let answer = await page.reader.choices(args.string("ref") ?? "")
            try self.check(page)
            try self.checkTaken(page)
            switch answer {
            case .success(let answer):
                guard let told = answer.told else { throw Self.refusal(answer, nil) }
                return try JSONDecoder().decode(ControlJSON.self, from: JSONEncoder().encode(told))
            case .failure(let failure): throw Self.failed(failure, stale: Self.oldRef)
            }
        }
    }

    /// nil: neither options nor a value, which only asks what there is.
    static func choosing(_ args: [String: ControlJSON]) throws -> WebChoice? {
        let ref = args.string("ref") ?? "", value = args.string("value")
        guard case .array(let list)? = args["options"] else { return value.map { WebChoice(ref: ref, what: .value($0)) } }
        if value != nil { throw ControlError("give options or a value, not both", code: "invalid") }
        if list.count > choicesMost { throw ControlError("options is a list of at most \(choicesMost)", code: "invalid") }
        return WebChoice(ref: ref, what: .options(try list.map { one in
            switch one {
            case .string(let label): return .init(label: label)
            case .object(let o):
                if o.count == 2, let label = o.string("label"), let nth = o.number("nth"), nth == nth.rounded(), (1...100_000).contains(nth) {
                    return .init(label: label, nth: Int(nth))
                }
            case .null, .bool, .number, .array: break
            }
            throw ControlError("an option is a label or {\"label\": .., \"nth\": 2}, with nth from 1", code: "invalid")
        }))
    }

    /// nil: it is as asked for now, or nobody can tell. An error of the page or a refusal means that nothing was changed.
    func choose(_ choice: WebChoice, _ page: WebPage) async throws -> WebStop? {
        _ = try await locate(choice.ref, page)
        try checkTaken(page)
        try checkNoWindow(page)   // #3263
        var answer: Result<WebChoiceAnswer, WebReadFailure>?
        let input = page.input, reader = page.reader, document = input.documents, wasLoading = isLoading(page)
        let result = await input.change { answer = await reader.choose(choice, mark: $0) }
        guard let answer else { return try stopped(result, page).map(WebStop.person) }   // it did not begin
        let state = (try? answer.get())?.state
        // Once the change began it is made, whatever became of the page in its own code for it: gone, crashed or hanging. The script's
        // own word for it counts too: a world can have no way to tell that it began.
        let isMade = input.hasChanged || state == "done" || state == "not kept"
        if isMade { page.run.sent = 0 }
        try checkRun(page)
        if isMade {
            guard state == "not kept" else { return nil }
            return await leaves(page, since: document, wasLoading: wasLoading) ? nil : .notKept
        }
        try check(page)
        switch answer {
        case .success(let answer):
            if answer.state == "same" { return nil }
            throw Self.refusal(answer, choice)
        case .failure(let failure): throw Self.failed(failure, stale: ControlError.gone("another page came, so nothing was changed"))
        }
    }

    /// A list of links puts itself back and opens the page: that is a choice which worked.
    private func leaves(_ page: WebPage, since document: Int, wasLoading: Bool) async -> Bool {
        if wasLoading || !page.reader.hasTold { await pause(.milliseconds(100)) }   // as in `look`: a page needs a moment to open
        let news = await settled(page)
        if page.input.documents != document { return true }
        if wasLoading { return false }   // nothing tells the one load from the other
        if case .newPage = news { return true }
        return isLoading(page)
    }

    private func isLoading(_ page: WebPage) -> Bool { blocks.state(of: page.owner.id)?.isLoading == true }

    /// Never tells what the field holds now: it can be a secret one.
    static let notKept = "the page did not keep the choice: the field is not as you asked"

    private static var oldRef: ControlError {
        ControlError("this ref is not from one of the last two snapshots of this page; take a new snapshot", code: "conflict")
    }

    /// Says nothing of what the page holds but the kind of the field. A label in it is the caller's own.
    private static func refusal(_ answer: WebChoiceAnswer, _ choice: WebChoice?) -> ControlError {
        func no(_ why: String, _ code: String) -> ControlError { ControlError("\(why); nothing was changed", code: code) }
        var name = "this option", nth = 0
        if case .options(let options)? = choice?.what, let index = answer.index, options.indices.contains(index) {
            (name, nth) = ("\"\(options[index].label.prefix(80))\"", options[index].nth)
        }
        let read = "web.choose with only the block and the ref tells the options"
        switch answer.state {
        case "replaced": return no("the page replaced this element: take a new snapshot", "conflict")
        case "text": return no("this is a field for text: use web.type", "invalid")
        case "file": return no("only the person can choose a file: ask them", "invalid")
        case "drawn": return no("the page draws this list itself: open it with web.click, then click the entry that comes up", "invalid")
        case "frame": return no("this is a frame that cannot be read: ask the person", "invalid")
        case "other": return no("this is no list, date, time, colour or slider: give the ref of the field itself, or use web.click", "invalid")
        case "list": return no("a list takes options, not a value", "invalid")
        case "no list": return no("this field takes a value, not options", "invalid")
        case "disabled": return no("the field is disabled", "conflict")
        case "read-only": return no("the field is read-only", "conflict")
        case "one": return no("this list takes exactly one option", "invalid")
        case "no option": return no("the list has no option \(name): \(read)", "conflict")
        case "option off": return no("the option \(name) is disabled", "conflict")
        case "shared": return no("several options are called \(name): give {\"label\": .., \"nth\": 2} for the second of them", "conflict")
        case "too few": return no("the list has fewer than \(nth) enabled options \(name): \(read)", "conflict")
        case "changed": return no("the options called \(name) are not those you were told: \(read)", "conflict")
        case "not taken": return no("the field does not take this value as it is given: look at its form, and at min, max and step, which web.choose with only the block and the ref tells", "invalid")
        case "late": return no("the page hangs: it did not answer in time", "unresponsive")
        default: return failed(.failed)
        }
    }
}
