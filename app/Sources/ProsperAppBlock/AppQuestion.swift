import Foundation
import ProsperControl
import ProsperEngineKernel
import ProtectedPrograms
import Security

/// #3152: the program an agent asks for: its file, or one start of it, which its audit token names.
package enum AppTarget: Sendable, Hashable { case file(URL), running(token: Data) }

/// A file as it is now: another one in its place, or one that was written to, has another.
package struct AppStamp: Sendable, Hashable {
    package let path: String, device: UInt64, number: UInt64, size: Int64, changed: [Int64]
    package init(path: String, device: UInt64, number: UInt64, size: Int64, changed: [Int64]) {
        (self.path, self.device, self.number, self.size, self.changed) = (path, device, number, size, changed)
    }
}

/// #3152: who an app is. Never its name: a copy with a false name is another app.
package enum AppWho: Sendable, Hashable {
    /// A maker's team vouches for the bundle id, or Apple does (`apple`, which is no team's name) for its own apps.
    case made(bundleID: String, team: String)
    /// Nobody does. `file` is its main program: the hash alone does not change with every byte of a broken signature.
    case own(path: String, bundleID: String?, hash: Data?, file: AppStamp)

    package static let apple = "apple"

    /// nil: its place is not known.
    init?(_ facts: ProgramFacts, file: AppStamp) {
        guard let path = facts.path else { return nil }
        if facts.isVouchedFor, let id = facts.bundleID, !id.isEmpty {
            self = .made(bundleID: id, team: facts.maker ?? Self.apple)
        } else {
            self = .own(path: path, bundleID: facts.bundleID, hash: facts.codeHash, file: file)
        }
    }

    package var bundleID: String? {
        switch self {
        case .made(let id, _): id
        case .own(_, let id, _, _): id
        }
    }

    /// What a Don't Allow is for: an own build that is built again is still refused, in the same place.
    var refused: String {
        switch self {
        case .made(let id, let team): "made \(team) \(id)"
        case .own(let path, _, _, _): "own \(path)"
        }
    }
}

/// Who asks. The session is the one CallerSession proved; the two names are for the text only.
package struct AppAsker: Sendable {
    package let session: CallerSession.Master, agent: String, sessionName: String
    package init(session: CallerSession.Master, agent: String, sessionName: String) {
        (self.session, self.agent, self.sessionName) = (session, agent, sessionName)
    }
}

/// #3152: everything the dialog shows. It is no way to answer: that is AppPerson's.
package struct AppQuestion: Sendable, Equatable, Identifiable {
    package let id: Int, session: CallerSession.Master, who: AppWho
    package let app: String, place: String
    /// The team, or "Apple"; nil: nobody vouches.
    package let maker: String?
    package let lines: [ProgramVerdict.Line]
    /// Our words and names from outside in turn: words, the session's name, words, the app's name, words.
    package let titleParts: [String], sentences: [String]
    package var title: String { titleParts.joined() }
    /// The text of a box that must be ticked before either Allow; nil: there is none.
    package let ownBuildBox: String?
    package let mayKeep: Bool

    init(id: Int, asker: AppAsker, who: AppWho, facts: ProgramFacts, lines: [ProgramVerdict.Line], ownBuildBox: Bool, mayKeep: Bool,
         problem: AppKeptProblem?) {
        let place = facts.path ?? "", app = AppWords.name(of: place)
        (self.id, self.session, self.who, self.lines, self.mayKeep) = (id, asker.session, who, lines, mayKeep)
        (self.app, self.place) = (app, AppWords.plain(place, most: .max))
        maker = facts.maker ?? (facts.isAppleApp ? "Apple" : nil)
        titleParts = ["\(AppWords.plain(asker.agent)) in session “", AppWords.quoted(asker.sessionName), "” wants to use “", app, "”."]
        self.ownBuildBox = ownBuildBox ? "This is my own build of “\(app)”" : nil
        let called = facts.bundleID.map { "“\(AppWords.quoted($0))”" }
        let vouched: String
        if let team = facts.maker {
            vouched = "It is signed by the maker with the team \(team)" + (called.map { ", as \($0)." } ?? ".")
        } else if facts.isAppleApp {
            vouched = "It is made by Apple."
        } else {
            vouched = "Nobody vouches for it: it has no maker's signature" + (called.map { ", and it calls itself \($0)." } ?? ".")
        }
        sentences = ["It can read everything this app shows and act in it as you.", "It is at “\(AppWords.quoted(place, most: .max))”.", vouched]
            + lines.compactMap(AppWords.sentence)
            + (mayKeep ? ["Always Allow is for every session, until you take it back in Settings."] : [])
            + (problem.map { [$0.sentence] } ?? [])
            + ["This is a rule for Prosper's own tools and no wall: an agent has a shell with your rights and can get around it."]
    }
}

package enum AppWords {
    /// Names come from files and from other programs: no line breaks, nothing invisible, nothing that turns the text around.
    static func plain(_ text: String, most: Int = 80) -> String {
        var seen = String.UnicodeScalarView()
        // What only chooses how an emoji looks (U+FE00 to U+FE0F) leaves no gap.
        for scalar in text.unicodeScalars where !(0xFE00...0xFE0F).contains(scalar.value) { seen.append(OutsideText.isUnseen(scalar) ? " " : scalar) }
        let plain = String(seen).trimmingCharacters(in: .whitespaces)
        return plain.isEmpty ? "(no name)" : plain.count > most ? plain.prefix(most) + "…" : plain
    }

    /// #3449: for a name between “ and ”: a mark of its own would end it there, and the rest would stand as our words.
    package static func quoted(_ text: String, most: Int = 80) -> String {
        let alike: Set<Unicode.Scalar> = ["\u{2033}", "\u{2036}", "\u{02BA}", "\u{02EE}", "\u{275D}", "\u{275E}", "\u{2760}"]
        return String(String.UnicodeScalarView(plain(text, most: most).unicodeScalars.map {
            ($0.properties.isQuotationMark && $0 != "’") || alike.contains($0) ? "'" : $0
        }))
    }

    /// To stand between “ and ”.
    static func name(of path: String) -> String {
        let file = (path as NSString).lastPathComponent
        return quoted(file.lowercased().hasSuffix(".app") ? String(file.dropLast(4)) : file)
    }

    /// nil: said with the maker.
    package static func sentence(_ line: ProgramVerdict.Line) -> String? {
        switch line {
        case .noMaker: nil
        case .protection: "It can switch off protection."
        case .runsCommands: "It can run commands without the agent's own checks."
        case .production: "It may be connected to production."
        case .accounts: "It is signed in to your accounts and can fill in your passwords."
        case .sends: "It can send in your name and may show sign-in codes."
        case .otherComputer: "It can control another computer."
        case .erases: "It can erase or move your data."
        case .secrets: "It holds secret keys."
        }
    }
}

/// Why an agent may not even ask.
package enum AppNever: Sendable, Equatable {
    case judged(ProgramVerdict.Reason)
    /// Its file was replaced while it runs.
    case replaced
    /// The file was another one after it was looked at.
    case changed

    package var sentence: String {
        switch self {
        case .judged(.listed(.passwords)): "Prosper never lets an agent use a password manager."
        case .judged(.listed(.authenticator)): "Prosper never lets an agent use an authenticator."
        case .judged(.listed(.wallet)): "Prosper never lets an agent use a wallet."
        case .judged(.listed(.prosper)): "Prosper never lets an agent use Prosper itself."
        case .judged(.listed(.system)): "Prosper never lets an agent use this part of macOS."
        case .judged(.listed(.agentMaker)): "Prosper never lets an agent use the app of another agent."
        case .judged(.listed(.security)): "Prosper never lets an agent use this security program."
        case .judged(.listed(.phone)): "Prosper never lets an agent use your phone through this Mac."
        case .judged(.liveSession): "This program belongs to a running agent session."
        case .judged(.otherUser): "This program runs as another user."
        case .judged(.changedCopy): "This is a changed copy of a maker's program."
        case .judged(.unreadable): "Prosper could not find out what this program is."
        case .judged(.tookTooLong): "Prosper could not look at all of this program in time."
        case .replaced: "The file of this program was replaced while it runs. Quit it and start it again."
        case .changed: "The file of this program changed while Prosper looked at it. Ask again."
        }
    }
}

/// What the rule asks the Mac. A value of closures, so that a test can answer them.
package struct AppReads: Sendable {
    /// The program and its part in a session.
    package var facts: @Sendable (AppTarget) async -> ProgramFacts
    /// Its part in a session as it is now. Asked before every use: it has to be quick.
    package var part: @Sendable (AppTarget) -> ProgramFacts.Session
    /// The real path of its main program.
    package var main: @Sendable (AppTarget) -> String?
    package var stamp: @Sendable (_ path: String) -> AppStamp?
    /// Whether that very start of the program still runs.
    package var isRunning: @Sendable (_ token: Data) -> Bool
    package var isAlive: @Sendable (CallerSession.Master) -> Bool
    /// The code hashes of the changed copies Process Lab made.
    package var notedCopies: @Sendable () -> Set<Data>

    package init(facts: @escaping @Sendable (AppTarget) async -> ProgramFacts, part: @escaping @Sendable (AppTarget) -> ProgramFacts.Session,
                 main: @escaping @Sendable (AppTarget) -> String?, stamp: @escaping @Sendable (String) -> AppStamp?,
                 isRunning: @escaping @Sendable (Data) -> Bool, isAlive: @escaping @Sendable (CallerSession.Master) -> Bool,
                 notedCopies: @escaping @Sendable () -> Set<Data>) {
        (self.facts, self.part, self.main, self.stamp) = (facts, part, main, stamp)
        (self.isRunning, self.isAlive, self.notedCopies) = (isRunning, isAlive, notedCopies)
    }

    /// The facts, and the main program's file if it was the same one before and after they were read.
    func look(_ target: AppTarget) async -> (ProgramFacts, AppStamp?) {
        let before = main(target).flatMap(stamp), facts = await facts(target), after = main(target).flatMap(stamp)
        return (facts, before == after ? before : nil)
    }

    package static func live(_ reader: ProgramReader, part: @escaping @Sendable (AppTarget) -> ProgramFacts.Session,
                             notedCopies: @escaping @Sendable () -> Set<Data>) -> AppReads {
        AppReads(facts: { target in
            switch target {
            case .file(let url): await reader.facts(file: url, session: part(target))
            case .running(let token): await reader.facts(running: token, session: part(target))
            }
        }, part: part, main: main, stamp: stamp,
        isRunning: { CallerSession.live.isRunning(.init(pid: 0, token: $0)) },   // the token alone names it
        isAlive: { session in
            CallerSession.live.entry(session.pid).flatMap { CallerSession.Master(pid: session.pid, entry: $0) } == session
        }, notedCopies: notedCopies)
    }

    @Sendable static func main(_ target: AppTarget) -> String? {
        switch target {
        case .file(let url):
            var code: SecStaticCode?, info: CFDictionary?
            guard SecStaticCodeCreateWithPath(url.resolvingSymlinksInPath() as CFURL, [], &code) == errSecSuccess, let code,
                  SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
                  let main = (info as? [String: Any])?[kSecCodeInfoMainExecutable as String] as? URL, let real = realpath(main.path, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        case .running(let bytes):
            guard bytes.count == MemoryLayout<audit_token_t>.size else { return nil }
            var token = audit_token_t(), path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            _ = withUnsafeMutableBytes(of: &token) { bytes.copyBytes(to: $0) }
            guard proc_pidpath_audittoken(&token, &path, UInt32(path.count)) > 0 else { return nil }
            return String(decoding: path.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    @Sendable static func stamp(_ path: String) -> AppStamp? {
        var file = Darwin.stat()
        guard lstat(path, &file) == 0 else { return nil }
        return AppStamp(path: path, device: UInt64(bitPattern: Int64(file.st_dev)), number: file.st_ino, size: file.st_size,
                        changed: [file.st_mtimespec.tv_sec, file.st_mtimespec.tv_nsec, file.st_ctimespec.tv_sec, file.st_ctimespec.tv_nsec].map { Int64($0) })
    }
}
