import Foundation
import ProsperDCH
import ProsperEngineKernel

// #3292: one text file of another Mac, read for one click (`dch --host H --read-file NAME PATH --json`) and shown read-only
// in the Text Viewer. Its path is a name THERE: it is never joined with a folder of this Mac and never made a file URL, so
// nothing here can open this Mac's file of the same name. The text is held by its window alone; none of it is written.

/// A file of another Mac as the Text Viewer shows it.
struct TextViewerFar {
    /// A document's address there. Never a file URL: what reads a disk by URL refuses it.
    static let scheme = "prosper-far"

    let files: AgentFarFiles
    /// The real path there, absolute.
    let path: String
    let text: String
    /// There was more than dch reads.
    let cut: Bool
    let url: URL

    /// nil: `path` is none a window can name (relative, empty, a control or direction character, too long).
    init?(files: AgentFarFiles, path: String, text: String, cut: Bool) {
        guard path.utf8.count <= AgentFarFile.maxPath, !LinkPolicy.hasControl(path), let url = Self.url(path) else { return nil }
        (self.files, self.path, self.text, self.cut, self.url) = (files, path, text, cut, url)
    }

    static func url(_ path: String) -> URL? {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.hasSuffix("/") else { return nil }
        var c = URLComponents()
        (c.scheme, c.path) = (scheme, path)
        return c.url
    }

    /// Why it is read-only: the window's line.
    var reason: String { cut ? "Over 1 MiB: only its start is read, read-only" : "On \(files.mac): read-only here" }
    var document: TextViewerDocument {
        TextViewerDocument(text: text, encoding: .utf8, lineEnding: TextViewerDocument.lineEnding(of: text))
    }
    /// One window for one file of one Mac.
    func same(_ o: TextViewerFar) -> Bool { files.host == o.files.host && path == o.path }
}

/// The files of one session's Mac: how they are asked for, as long as that session is listed.
struct AgentFarFiles {
    let host: String
    /// Its name as the rows show it, safe to draw.
    let mac: String
    let call: @MainActor () -> Result<AgentWindowModel.FarCall, AgentWindowModel.FarRefusal>
    /// #3340: that Mac's newest entry, for a localhost link in one of its documents (RemoteWebLink); none: refused there.
    let entry: @MainActor (String) -> AgentRemoteList.Host?
    /// #3346: there is none only because the Agents window is out of sight.
    let isHidden: @MainActor () -> Bool

    init(host: String, mac: String, entry: @escaping @MainActor (String) -> AgentRemoteList.Host? = { _ in nil },
         isHidden: @escaping @MainActor () -> Bool = { false },
         call: @escaping @MainActor () -> Result<AgentWindowModel.FarCall, AgentWindowModel.FarRefusal>) {
        let shown = OutsideText.shown(mac, max: 60)
        (self.host, self.mac, self.call) = (host, shown.isEmpty ? "that Mac" : shown, call)
        (self.entry, self.isHidden) = (entry, isHidden)
    }
}

enum AgentFarFile {
    /// The first dch of this Mac with --read-file.
    static let minimum = [1, 309, 0]
    static let maxPath = 4096
    /// dch reads 1 MiB; as JSON one byte is six at most, and its envelope.
    static let maxBytes = 6 * (1 << 20) + 4096
    /// #3340: 1 MiB over a slow link takes longer than a list does (DchCommand.remoteTimeout).
    static let limit: TimeInterval = 30

    enum Problem: Equatable, Sendable { case notFound, notRegular, notText, secret, noPermission, noSession, silent, old, unreadable }
    enum Answer: Equatable, Sendable { case file(path: String, text: String, cut: Bool), problem(Problem) }

    static func answer(_ status: Int32, _ out: Data) -> Answer {
        if XrayFarWire.unreached(status) { return .problem(.silent) }
        if status == 6 { return .problem(.old) }
        guard status != DchCommand.overCap, out.count <= maxBytes,
              let o = JSONDepth.object(out) as? [String: Any] else { return .problem(.unreadable) }
        if status == 0, DchSubagent.jsonBool(o["ok"]) == true, let path = o["path"] as? String, let text = o["text"] as? String {
            return .file(path: path, text: text, cut: DchSubagent.jsonBool(o["cut"]) ?? false)
        }
        switch o["code"] as? String {
        case "not_found": return .problem(.notFound)
        case "not_regular": return .problem(.notRegular)
        case "not_text": return .problem(.notText)
        case "secret_name": return .problem(.secret)
        case "no_permission": return .problem(.noPermission)
        case "no_session": return .problem(.noSession)
        default: return .problem(.unreadable)
        }
    }

    static func words(_ p: Problem, _ name: String, on mac: String) -> String {
        switch p {
        case .notFound: "Not found on \(mac): \(name)"
        // #3340: dch says so of a folder, a pipe, a device, and a file with a second hard link.
        case .notRegular: "A folder on \(mac), or not a plain file: \(name)"
        case .notText: "Not a text file on \(mac): \(name)"
        case .secret: "Not opened from \(mac): a file named like \(name) often holds secrets"
        case .noPermission: "No permission on \(mac) to read \(name)"
        case .noSession: "\(mac) no longer has this session"
        case .silent: "\(mac) does not answer"
        case .old: "Update Prosper or dch on \(mac) to open its files here"
        case .unreadable: "\(name) on \(mac) cannot be read"
        }
    }
    static func reading(_ name: String, on mac: String) -> String { "Reading \(name) on \(mac)…" }
}

/// The reads of one place that opens files of another Mac (a terminal, a viewer window): the newest click's alone.
@MainActor
final class AgentFarFileReader {
    /// The wait before it says that it reads.
    static let quiet: TimeInterval = 0.4
    /// How many paths of the session's own X-ray are tried after a relative one that is not there.
    static let maxRefs = 2

    /// What it says: `reading` the line while it waits (nil: that line goes), `failed` why nothing opened, `show` the file.
    struct Tell {
        let reading: @MainActor (String?) -> Void, failed: @MainActor (String) -> Void, show: @MainActor (TextViewerFar) -> Void
    }
    private var ticket: XrayFarMacs.Ticket?, wait: XrayFarWait?, tell: Tell?

    /// Nothing asked is answered any more.
    func cancel() {
        ticket?.cancel()
        rest()
    }

    private func rest() {
        wait?.stop()
        tell?.reading(nil)
        (ticket, wait, tell) = (nil, nil, nil)
    }

    /// `path`: as dch takes it (AgentTerminalFileLink.farPath), nil: it cannot be one. `refs`: tried when it is not there.
    func open(_ path: String?, clicked: String, refs: [String] = [], in files: AgentFarFiles, tell: Tell) {
        cancel()
        let clicked = OutsideText.shown(clicked, max: 80)
        guard let path else { return tell.failed(AgentFarFile.words(.notFound, clicked, on: files.mac)) }
        self.tell = tell
        let macs = XrayFarMacs.shared
        wait = macs.after(Self.quiet) {
            tell.reading(AgentFarFile.reading(OutsideText.shown((path as NSString).lastPathComponent, max: 80), on: files.mac))
        }
        ask(path, clicked, Array(refs.prefix(Self.maxRefs)), files, macs)
    }

    private func ask(_ path: String, _ clicked: String, _ refs: [String], _ files: AgentFarFiles, _ macs: XrayFarMacs) {
        switch files.call() {
        case .failure(let why): fail("\(clicked) on \(files.mac) not opened: \(why.words)")
        case .success(let c):
            ticket = macs.ask(c.host, dch: c.dch, ["--read-file", c.name, path, "--json"], max: AgentFarFile.maxBytes,
                              limit: AgentFarFile.limit) { [weak self] status, out in
                let a = AgentFarFile.answer(status, out)
                return { self?.took(a, clicked, refs, files, macs) }
            }
        }
    }

    private func took(_ a: AgentFarFile.Answer, _ clicked: String, _ refs: [String], _ files: AgentFarFiles, _ macs: XrayFarMacs) {
        ticket = nil
        switch a {
        case .file(let path, let text, let cut):
            guard let far = TextViewerFar(files: files, path: path, text: text, cut: cut) else {
                return fail(AgentFarFile.words(.unreadable, clicked, on: files.mac))
            }
            let show = tell?.show
            rest()
            show?(far)
        case .problem(.notFound) where !refs.isEmpty: ask(refs[0], clicked, Array(refs.dropFirst()), files, macs)
        case .problem(let p): fail(AgentFarFile.words(p, clicked, on: files.mac))
        }
    }

    private func fail(_ words: String) {
        let failed = tell?.failed
        rest()
        failed?(words)
    }
}

extension AgentTerminalFileLink {
    /// #3292: a link's text as `dch --read-file` takes it, which joins it with the session's folder or the home THERE. No
    /// disk step. nil: none a file can have (empty, too long, a control or direction character).
    static func farPath(_ link: String) -> String? { cleaned(link).flatMap(farArgument) }

    static func farArgument(_ text: String) -> String? {
        let path = text.hasPrefix("-") ? "./" + text : text
        return (1...AgentFarFile.maxPath).contains(path.utf8.count) && !LinkPolicy.hasControl(path) ? path : nil
    }

    /// The paths of `refs` (absolute, of the session's Mac) that end with a relative link's whole names, as `candidates`
    /// finds them, but by text alone: a file URL would look at this Mac's disk.
    static func farRefs(_ link: String, refs: [String]) -> [String] {
        guard let text = farPath(link), !text.hasPrefix("/"), text != "~", !text.hasPrefix("~/") else { return [] }
        let rel = text.split(separator: "/").filter { $0 != "." }
        guard !rel.isEmpty, !rel.contains("..") else { return [] }
        var seen = Set<String>()
        return refs.filter { r in
            guard r.hasPrefix("/"), farArgument(r) == r else { return false }
            let names = r.split(separator: "/")
            return names.count > rel.count && !names.contains("..") && Array(names.suffix(rel.count)) == rel && seen.insert(r).inserted
        }
    }
}
