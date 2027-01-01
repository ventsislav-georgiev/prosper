import AppKit
import ProsperClipboard
import ProsperControl
import ProsperEngineKernel

/// #3632: one question to the person that an agent cannot answer for itself: who asks, what for, and what may come of it.
/// Who asks it hands over words and gets a yes or not; nothing here knows what is done after a yes.
struct PersonAsk: Equatable {
    /// Who asks, as Prosper found it. What a caller says of itself is nowhere in here.
    enum Caller: Equatable {
        /// `name`: as the lists of sessions show it; `dch`: the name of its socket, when that is another one.
        case session(name: String, dch: String?, CallerSession.Master)
        /// On this Mac, in no session that Prosper can name.
        case program
        /// Not started at this Mac, or nobody can tell.
        case elsewhere
    }

    /// "wants to end", then the name from outside, then the rest, such as " at full speed again".
    let wants: String, subject: String
    var after = ""
    let facts: [String]
    /// A path: one line, cut in the middle.
    var place: String?
    let warning: String
    /// The act itself, for the button.
    let yes: String

    enum Answer: Equatable { case yes, no, unanswered, notAsked(Why) }
    /// Why nobody was asked.
    enum Why: Equatable, CaseIterable {
        case elsewhere, away, busy, worn

        var error: ControlError {
            switch self {
            case .elsewhere: ControlError("the person is asked only for a program that was started at this Mac, and this call came from elsewhere: nothing was done", code: "denied")
            case .away: ControlError("the screen is locked or nobody can see it, so nobody was asked and nothing was done", code: "denied")
            case .busy: ControlError("a question is open already: nothing was done; try again when the person has answered it", code: "busy")
            case .worn: ControlError("two questions of this session were denied within ten minutes, so the person is not asked again for ten minutes: nothing was done", code: "denied")
            }
        }
    }
}

enum PersonAskWords {
    static let no = "Deny", program = "A program on this Mac"
    static let covered = "Something lies over this window. Move it away to answer yes."
    static func left(_ seconds: Int) -> String { "Denied in \(seconds == 1 ? "1 second" : "\(seconds) seconds")." }

    /// In turn our words and names from outside, as AppAskWords.title takes them.
    static func parts(_ ask: PersonAsk, _ caller: PersonAsk.Caller) -> [String] {
        let rest = [name(ask.subject), "”\(ask.after)"]
        if case .session(let who, _, _) = caller { return ["“", name(who), "” \(ask.wants) “"] + rest }
        return ["", program, " \(ask.wants) “"] + rest
    }
    static func facts(_ ask: PersonAsk, _ caller: PersonAsk.Caller) -> [String] {
        guard case .session(_, let dch?, _) = caller else { return ask.facts }
        return ["The session's own name is “\(name(dch))”."] + ask.facts
    }

    /// Between “ and ”: a mark of its own would end it there, and the rest would stand as our words.
    static func name(_ text: String, most: Int = 80) -> String {
        let alike: Set<Unicode.Scalar> = ["\u{2033}", "\u{2036}", "\u{02BA}", "\u{02EE}", "\u{275D}", "\u{275E}", "\u{2760}"]
        var out = String.UnicodeScalarView()
        for scalar in ProcessText.shown(text).unicodeScalars where !(0xFE00...0xFE0F).contains(scalar.value) {
            out.append(OutsideText.isUnseen(scalar) ? " " : (scalar.properties.isQuotationMark && scalar != "’") || alike.contains(scalar) ? "'" : scalar)
        }
        let plain = String(out).trimmingCharacters(in: .whitespaces)
        return plain.isEmpty ? "(no name)" : plain.count > most ? plain.prefix(most) + "…" : plain
    }
}

/// What a question asks the Mac beside its window. Rows answer all of it.
@MainActor struct PersonAskMac {
    /// Locked, asleep, or another person's login is on the screen. Under XCTest always, so that no row can ask the real person.
    var isAway: () -> Bool = {
        guard NSClassFromString("XCTestCase") == nil else { return true }
        return ScreenGate.current().hidden || (CGSessionCopyCurrentDictionary() as? [String: Any]).map(isElsewhere) ?? true
    }
    /// Whether the caller was started by the person who sits at this Mac.
    var isHere: (CallerSession.Caller) -> Bool = { PersonAskMac.isHere($0) }

    nonisolated static func isElsewhere(_ session: [String: Any]) -> Bool { session[kCGSessionOnConsoleKey as String] as? Bool != true }

    /// In the same login session as Prosper, and below no program that lets somebody in over the network. Not told counts as no.
    static func isHere(_ caller: CallerSession.Caller, own: UInt32? = ownLogin, entry: (pid_t) -> CallerSession.Entry? = CallerSession.live.entry,
                       name: (pid_t) -> String? = { KillProcessSupport.processName($0) }) -> Bool {
        guard let own, caller.login == own else { return false }
        var at = caller.pid, seen: Set<pid_t> = []
        while at > 1 {
            guard seen.insert(at).inserted, let now = entry(at) else { return false }
            if name(at)?.split(separator: "/").last?.hasPrefix("sshd") == true { return false }
            at = now.parent
        }
        return true
    }

    private static var ownLogin: UInt32? {
        var token = audit_token_t(), count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let answer = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        return answer == KERN_SUCCESS ? token.val.6 : nil
    }
}

extension PersonAsk.Caller {
    /// Of a command with `namesCaller`. Without a socket nobody can tell where the call came from.
    @MainActor init(_ registry: ControlRegistry, _ mac: PersonAskMac) {
        guard let process = registry.process, mac.isHere(process) else { self = .elsewhere; return }
        guard let dch = registry.from, let master = registry.fromMaster else { self = .program; return }
        let name = registry.sender ?? dch
        self = .session(name: name, dch: name == dch ? nil : dch, master)
    }
}
