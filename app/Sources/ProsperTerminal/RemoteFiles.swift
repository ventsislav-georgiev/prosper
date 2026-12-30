import AppKit
import ProsperDCH
import ProsperEngineKernel

// #3309 (before: #3280, a refusal): files dropped or pasted into a session of another Mac: their bytes go into a private
// folder there (DchPutFile), then their paths there are typed as one paste, as a local drop types a local path. One image
// alone keeps its way over that Mac's clipboard (RemoteImage). No path of this Mac is sent; no name and no path is logged.

package enum RemoteFiles {
    /// The types that say a file is promised by its app: it has no bytes yet.
    package static let promised = [
        "Apple files promise pasteboard type", "com.apple.pasteboard.promised-file-url",
        "com.apple.pasteboard.promised-file-content-type",
    ] + NSFilePromiseReceiver.readableDraggedTypes
    private static let names = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    /// The types that say a file is here: its address, the old list of names, and a promised one.
    static let types = Set([NSPasteboard.PasteboardType.fileURL.rawValue, names.rawValue] + promised)

    /// What a drop or a paste holds, before anything is read from disk.
    package enum Source: Equatable, Sendable {
        /// In the pasteboard's order.
        case files([URL])
        /// At least one is only promised by its app.
        case promised
        /// At least one is only a link that names a file, which any web page can make: never read, never sent.
        case link
    }

    /// `pb` holds a file or a folder in any of its items. A web link or a text is none.
    @MainActor
    package static func isIn(_ pb: NSPasteboard) -> Bool {
        let items = pb.pasteboardItems ?? []
        let held = (pb.types ?? []) + items.flatMap(\.types)
        if held.contains(where: { types.contains($0.rawValue) }) { return true }
        let read = pb.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []   // any link: one to a file gets its line
        return read.contains(where: \.isFileURL) || items.contains(where: isLink)
    }

    /// The files of `pb`, whatever else lies beside them (as libghostty's own drop); nil: none (isIn).
    @MainActor
    package static func source(_ pb: NSPasteboard) -> Source? {
        guard isIn(pb) else { return nil }
        let items = pb.pasteboardItems ?? []
        if items.contains(where: isLink) { return .link }
        let bare = items.contains { i in address(i) == nil && i.types.contains { promised.contains($0.rawValue) } }
        var files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if files.isEmpty { files = items.compactMap(address) }
        let listed = (pb.propertyList(forType: names) as? [String] ?? []).filter { $0.hasPrefix("/") }
        if listed.count > files.count { files = listed.map { URL(fileURLWithPath: $0) } }
        if bare { return .promised }
        guard files.isEmpty else { return .files(files) }
        return (pb.types ?? []).contains { promised.contains($0.rawValue) } ? .promised : .link
    }

    /// The file an item is, as Finder writes it.
    @MainActor
    private static func address(_ item: NSPasteboardItem) -> URL? { fileURL(item.string(forType: .fileURL)) }
    /// An item that has a file's address only as a link has it.
    @MainActor
    private static func isLink(_ item: NSPasteboardItem) -> Bool {
        !item.types.contains(.fileURL) && fileURL(item.string(forType: .URL)) != nil
    }
    private static func fileURL(_ s: String?) -> URL? { s.flatMap(URL.init(string:)).flatMap { $0.isFileURL ? $0 : nil } }

    // MARK: The files, checked before any is sent

    /// At most this many at once.
    package static let maxCount = 20

    /// The first file that cannot go, by its name; none is sent then.
    package enum Bad: Equatable, Sendable, Error {
        case tooMany(Int)
        case folder(String), missing(String), unreadable(String), empty(String), tooLarge(String)
        /// A device, a pipe or a socket.
        case noFile(String)
    }

    /// A checked file, held open: what is sent is what was checked, also when its name goes meanwhile.
    final class Opened: Sendable {
        let shown: String, name: String
        private let fd: Int32
        fileprivate init(_ fd: Int32, _ raw: String) { (self.fd, shown, name) = (fd, raw, RemoteFiles.name(raw)) }
        deinit { close(fd) }

        /// Its bytes, at most one past the limit (it may have grown); nil: a read failed.
        func read() -> Data? {
            let chunk = 1 << 20
            var out = Data(), buffer = [UInt8](repeating: 0, count: chunk)
            while out.count <= DchPutFile.maxBytes {
                let n = Darwin.read(fd, &buffer, min(chunk, DchPutFile.maxBytes + 1 - out.count))
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { return nil }
                if n == 0 { break }
                out.append(contentsOf: buffer[0..<n])
            }
            return out
        }
    }

    /// Off main. A link is followed; a pipe is opened without waiting for its other end and then refused.
    static func open(_ files: [URL]) -> Result<[Opened], Bad> {
        guard files.count <= maxCount else { return .failure(.tooMany(files.count)) }
        var out: [Opened] = []
        for url in files {
            let file = (url as NSURL).filePathURL ?? url, name = file.lastPathComponent
            let fd = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
            guard fd >= 0 else {
                switch errno {
                case ENOENT, ENOTDIR: return .failure(.missing(name))
                case EOPNOTSUPP, ENXIO: return .failure(.noFile(name))   // a socket, a device with nothing behind it
                default: return .failure(.unreadable(name))
                }
            }
            let one = Opened(fd, name)   // closes it on every way out
            var st = stat()
            guard fstat(fd, &st) == 0 else { return .failure(.unreadable(name)) }
            switch st.st_mode & S_IFMT {
            case S_IFREG: break
            case S_IFDIR: return .failure(.folder(name))
            default: return .failure(.noFile(name))
            }
            guard st.st_size > 0 else { return .failure(.empty(name)) }
            guard st.st_size <= off_t(DchPutFile.maxBytes) else { return .failure(.tooLarge(name)) }
            out.append(one)
        }
        return .success(out)
    }

    /// `raw` as dch takes it, and as the answer's check lets it back (DchPutFile): white space is a space, every other
    /// unseen scalar goes, a "-" in front is "_", at most 255 bytes cut at a whole character with the extension kept.
    package static func name(_ raw: String) -> String {
        var s = String.UnicodeScalarView()
        for u in raw.unicodeScalars where u != "/" {
            if u.properties.isWhitespace { s.append(" ") } else if !OutsideText.isUnseen(u) { s.append(u) }
        }
        if s.first == "-" { s.replaceSubrange(s.startIndex...s.startIndex, with: ["_"]) }
        let clean = String(s)
        if clean.allSatisfy({ $0 == " " }) || clean == "." || clean == ".." { return "file" }
        // Foundation may hand an argument over decomposed, which is longer: both forms fit.
        func bytes(_ t: String) -> Int { max(t.utf8.count, t.decomposedStringWithCanonicalMapping.utf8.count) }
        guard bytes(clean) > DchPutFile.maxName else { return clean }
        let dot = clean.lastIndex(of: ".").flatMap { $0 > clean.startIndex && bytes(String(clean[$0...])) <= 64 ? $0 : nil }
        let end = dot.map { String(clean[$0...]) } ?? ""
        var stem = String(clean[..<(dot ?? clean.endIndex)])
        while !stem.isEmpty, bytes(stem + end) > DchPutFile.maxName { stem.removeLast() }
        return (stem.isEmpty ? "file" : stem) + end
    }

    // MARK: Sending

    /// Ends the dch that runs and lets no other start.
    package final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false, child: XrayChild?
        package init() {}
        package var isStopped: Bool { lock.withLock { stopped } }
        package func stop() { lock.withLock { stopped = true; child?.cancel() } }
        /// The next file's dch; nil once stopped.
        func next() -> XrayChild? {
            lock.withLock {
                if stopped { return nil }
                child = XrayChild()
                return child
            }
        }
    }

    package struct Job: Sendable {
        package let host: String
        package let files: [URL]
        package let stop: Stop
        let version: @Sendable (String) -> [Int]?
    }

    package enum End: Equatable, Sendable {
        case needsDch
        /// None was sent.
        case bad(Bad)
        /// All are there: their paths there, in order.
        case arrived([String])
        /// `name` did not arrive (or no one knows); the ones before it are there.
        case failed(String, DchPutFile.Outcome, before: [String])
    }

    /// #3293: the images of a new session's first prompt, all or none counted; blocks until they are there. `version`: this
    /// Mac's dch, as the caller knows it.
    package static func send(_ files: [URL], to host: String, stop: Stop, version: [Int]) -> End {
        run(Job(host: host, files: files, stop: stop, version: { _ in version }), at: { _ in })
    }

    /// Off main: the version first (nothing is opened below the gate), then every file is checked, then one dch after
    /// another; `at` hears each one's number before its dch starts.
    static func run(_ job: Job, dch: String = DchCommand.dchPath, at: (Int) -> Void) -> End {
        let version = job.version(dch)
        guard version.map({ DchCommand.isAtLeast($0, DchPutFile.minimumDch) }) == true else { return .needsDch }
        let files: [Opened]
        switch open(job.files) {
        case .failure(let bad): return .bad(bad)
        case .success(let all): files = all
        }
        var paths: [String] = []
        for file in files {
            guard let child = job.stop.next() else { return .failed(file.shown, .interrupted, before: paths) }
            at(paths.count + 1)
            guard let bytes = file.read() else { return .failed(file.shown, .failed("it could not be read"), before: paths) }
            let end = DchPutFile.run(host: job.host, name: file.name, bytes: bytes, dch: dch, version: version, child: child)
            guard case .arrived(let path) = end else { return .failed(file.shown, end, before: paths) }
            paths.append(path)
        }
        return .arrived(paths)
    }

    // MARK: The paste

    /// libghostty's own set (GhosttyTerminal TerminalShellEscape, internal there): a row compares the two.
    private static let escaped = Set("\\ ()[]{}<>\"'`!#$&;|*?\t".unicodeScalars)

    /// The paths as a local drop types them: each escaped, one space between, none after, never a Return.
    static func typed(_ paths: [String]) -> String {
        paths.map { path in
            var out = String.UnicodeScalarView()
            for u in path.unicodeScalars {
                if escaped.contains(u) { out.append("\\") }
                out.append(u)
            }
            return String(out)
        }.joined(separator: " ")
    }

    // MARK: The words

    private static func them(_ n: Int) -> String { n == 1 ? "the file" : "the files" }
    private static func quoted(_ name: String) -> String { "\u{201C}\(OutsideText.shown(name, max: 60))\u{201D}" }
    /// The folder a path there lies in, for a line: the path was checked when it came (DchPutFile).
    private static func folder(_ path: String) -> String {
        OutsideText.shown((path as NSString).deletingLastPathComponent, max: 300)
    }

    /// `stops`: the files' own session is shown, so Escape is theirs.
    package static func sending(_ at: Int, of n: Int, _ mac: String, stops: Bool = true) -> String {
        "Sending \(n == 1 ? "the file" : "\(at) of \(n)") to \(mac)." + (stops ? " Escape stops it." : "")
    }
    package static func busy(_ n: Int, _ mac: String, stops: Bool = true) -> String {
        (n == 1 ? "A file is still on its" : "Files are still on their") + " way to \(mac)." + (stops ? " Escape stops it." : "")
    }
    package static func stopped(_ n: Int, _ mac: String) -> String {
        "Stopped sending \(them(n)) to \(mac). " + (n == 1 ? "It may have arrived." : "Some may have arrived.")
    }
    package static let promise = "This file is only promised by its app. Save it first, then use the saved file. Nothing was sent."
    package static let link = "This is only a link to a file. Drag or copy the file itself, from Finder. Nothing was sent."

    /// All arrived, and the session they were for is not here any more.
    package static func waiting(_ paths: [String], _ mac: String) -> String {
        (paths.count == 1 ? "The file is on \(mac), in " : "The \(paths.count) files are on \(mac), the first in ")
            + folder(paths.first ?? "") + ". Nothing was typed."
    }

    package static func words(_ bad: Bad) -> String {
        let why = switch bad {
        case .tooMany(let n): "At most \(maxCount) files can be sent at once, and these are \(n)"
        case .folder(let n): "\(quoted(n)) is a folder, and only files can be sent"
        case .missing(let n): "\(quoted(n)) is not there any more"
        case .unreadable(let n): "\(quoted(n)) could not be read"
        case .empty(let n): "\(quoted(n)) is empty"
        case .tooLarge(let n): "\(quoted(n)) is too large to send (over 32 MB)"
        case .noFile(let n): "\(quoted(n)) is no ordinary file"
        }
        return why + ". Nothing was sent."
    }

    /// Why nothing was typed; nil for `.arrived`.
    package static func words(_ end: End, mac: String) -> String? {
        switch end {
        case .arrived: return nil
        case .needsDch:
            return "Sending a file to \(mac) needs dch \(DchCommand.versionString(DchPutFile.minimumDch)) or later on this Mac."
        case .bad(let bad): return words(bad)
        case .failed(let name, let why, let before):
            let there = switch before.count {
            case 0: ""
            case 1: " The one before it is there, in \(folder(before.first ?? ""))."
            default: " The \(before.count) before it are there, the first in \(folder(before.first ?? ""))."
            }
            return words(why, quoted(name), mac) + there + " Nothing was typed."
        }
    }

    private static func words(_ o: DchPutFile.Outcome, _ file: String, _ mac: String) -> String {
        func with(_ why: String) -> String { why.isEmpty ? "." : ": \(why)" + (why.hasSuffix(".") ? "" : ".") }
        let needs = DchCommand.versionString(DchPutFile.minimumDch)
        switch o {
        case .arrived: return "\(file) is on \(mac)."
        case .needsDch: return "Sending a file to \(mac) needs dch \(needs) or later on this Mac."
        case .empty: return "\(file) is empty."
        case .tooLarge: return "\(file) is too large to send (over 32 MB)."
        case .cut: return "Only a part of \(file) reached \(mac), and it was not kept."
        case .full: return "\(mac) has no room for \(file): it holds 256 MB of sent files, or its disk is full."
        case .busy: return "\(mac) is busy with other files, so \(file) was not taken. Try again in a moment."
        case .noPermission: return "\(mac) may not write its folder for sent files, so \(file) was not taken."
        case .unsupported: return "\(mac) takes no files. It needs a newer Prosper, or dch \(needs) or later, there."
        case .refused(let why): return "\(mac) refused \(file)" + with(why)
        case .lost: return "\(mac) was not reached or the connection was lost. \(file) may have arrived."
        case .interrupted: return "Sending \(file) to \(mac) was interrupted. It may have arrived."
        case .failed(let why): return "Sending \(file) to \(mac) failed" + with(why)
        }
    }
}
