import Foundation
import ProsperBlockCore
import ProsperControl

/// #2795: web.wait: one call instead of snapshot after snapshot. It looks at the page from here, so the slow timers of a hidden
/// page do not matter, and puts nothing into it. Nothing it sees is told but by the code that tells what a click changed.
enum WebWaitFor: Equatable, Sendable {
    case text(String), gone(String), loaded, given
    /// Anything other than the agent was told last.
    case anything
}

extension WebBlockCommands {
    nonisolated static let waitTextMost = 200
    /// The command line gives up after 70 s (ControlCLI.replyTimeout); the last look takes 1 s at most and so does what is told after it.
    nonisolated static let waitTimes = 1.0...60.0

    nonisolated static let waitArgs = [
        "text": ControlArg(type: "string", summary: "until one node of a snapshot would show this in its label, text or value: at most 200 characters; capitals do not count, and spaces and line breaks count as one space"),
        "gone": ControlArg(type: "string", summary: "a ref, such as s7:e12: until this element is no longer shown, also because another page came"),
        "loaded": ControlArg(type: "boolean", summary: "true: until another page than the one you were told last has loaded; met at once when it is so already"),
        "given": ControlArg(type: "boolean", summary: "true: until the person gives the page back; the reply is then only {met, waited}"),
        "timeout": ControlArg(type: "number", summary: "seconds, 1 to 60; default 20"),
    ]

    func wait(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let what = try Self.waitFor(args), seconds = args.number("timeout") ?? 20
        guard Self.waitTimes.contains(seconds) else { throw ControlError("timeout is 1 to 60 seconds", code: "invalid") }
        if what == .given { return try await waitForGiven(registry, args, .seconds(seconds)) }
        return try await onPage(registry, args, isWait: true) { page in
            let start = self.clock(), end = start + .seconds(seconds), document = page.input.documents
            if what == .anything, !page.reader.hasTold {
                throw ControlError("there is nothing to compare the page with: take a snapshot first, or give text, gone, loaded or given", code: "invalid")
            }
            var isFirst = true
            while true {
                if self.isTaken(page) { return Self.waitTaken(self.clock() - start) }
                let began = ContinuousClock.now, left = end - self.clock()
                let isMet = try await self.isMet(what, page, since: document, isFirst: isFirst, until: began + min(max(left, .seconds(1)), page.reader.limit))
                try self.check(page)
                if self.isTaken(page) { return Self.waitTaken(self.clock() - start) }   // before the answer is used: it can be of what they typed
                let now = self.clock()
                if isMet || now >= end {
                    var out = try await self.told(page)
                    (out["met"], out["waited"]) = (.bool(isMet), Self.waited(now - start))
                    return .object(out)
                }
                isFirst = false
                let next = min(now + Self.waitGap(after: ContinuousClock.now - began), end)
                while self.clock() < next {
                    await self.pause(min(.milliseconds(100), next - self.clock()))
                    try self.check(page)
                    if self.isTaken(page) { return Self.waitTaken(self.clock() - start) }
                }
            }
        }
    }

    /// Between two looks: so long that a page on which they take long still has 19 parts of 20 of its time for itself, up to 2 s.
    nonisolated static func waitGap(after look: Duration) -> Duration { min(max(look * 20, .milliseconds(500)), .seconds(2)) }

    /// The only one that runs while the person has the page, so it reads nothing of it.
    private func waitForGiven(_ registry: ControlRegistry, _ args: [String: ControlJSON], _ limit: Duration) async throws -> ControlJSON {
        let owner = try own(registry, args), run = WebRun()
        if owner.running != nil { throw ControlError.busy("another command runs on this block") }
        run.isWait = true
        return try await owner.runs.run(run) {
            let start = self.clock(), end = start + limit
            while owner.taking.isOn, self.clock() < end {
                await self.pause(min(.milliseconds(100), end - self.clock()))
                try owner.runs.check(run)
            }
            return .object(["met": .bool(!owner.taking.isOn), "waited": Self.waited(self.clock() - start)])
        }
    }

    /// One look. A page that does not answer, or whose document goes away under the look, is just not there yet.
    private func isMet(_ what: WebWaitFor, _ page: WebPage, since document: Int, isFirst: Bool, until end: ContinuousClock.Instant) async throws -> Bool {
        switch what {
        case .given: return false
        case .text(let text): return (try? await page.reader.shows(text, until: end).get()) == true
        case .loaded:
            if blocks.state(of: page.owner.id)?.isLoading != false { return false }
            return (try? await page.reader.isOnToldPage(until: end).get()) == false
        case .anything:
            guard case .success(let now) = await page.reader.changes(before: nil, until: end) else { return false }
            return now.isNew || now.added?.isEmpty == false || now.changed?.isEmpty == false || now.gone?.isEmpty == false
        case .gone(let ref):
            switch await page.reader.isListed(ref, until: end) {
            case .success(let isListed): return !isListed
            case .failure(.stale):
                try check(page)
                if page.input.documents != document { return true }
                if isFirst { throw ControlError("this ref is not from one of the last two snapshots of this page: take a new snapshot", code: "conflict") }
                return false
            case .failure: return false
            }
        }
    }

    private static func waitFor(_ args: [String: ControlJSON]) throws -> WebWaitFor {
        let given = ["text", "gone", "loaded", "given"].filter { args[$0] != nil }
        if given.count > 1 { throw ControlError("give one of text, gone, loaded and given, or none", code: "invalid") }
        switch given.first {
        case "text":
            let text = args.string("text") ?? ""
            if text.count > waitTextMost { throw ControlError("text is at most \(waitTextMost) characters", code: "too_large") }
            if text.allSatisfy(\.isWhitespace) { throw ControlError("text is empty", code: "invalid") }
            return .text(text)
        case "gone": return .gone(args.string("gone") ?? "")
        case let name?:
            guard args.bool(name) == true else { throw ControlError("\(name) can only be true", code: "invalid") }
            return name == "loaded" ? .loaded : .given
        case nil: return .anything
        }
    }

    private static func waitTaken(_ time: Duration) -> ControlJSON {
        .object(["met": .bool(false), "taken": .bool(true), "waited": waited(time)])
    }

    /// Seconds, with one decimal.
    private static func waited(_ time: Duration) -> ControlJSON { .number((time / .seconds(1) * 10).rounded() / 10) }
}
