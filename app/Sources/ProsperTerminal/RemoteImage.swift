import AppKit
import ImageIO
import ProsperDCH
import ProsperEngineKernel
import UniformTypeIdentifiers

// #3173: an image pasted or dropped into a session of another Mac: its bytes go onto that Mac's clipboard
// (DchPutImage), then ^V to the session, which reads it there. Nothing of the image (bytes, size, name) is logged.

package enum RemoteImage {
    /// What a paste or drop holds, before anything is read from disk or decoded.
    package enum Source: Equatable, Sendable {
        case file(URL)
        case bytes(Data)
        /// An image is promised and no bytes came.
        case unreadable
    }

    /// The image a paste or a drop of `pb` sends to the other Mac; nil: not one image, so as before. The file comes
    /// first (Finder puts its name beside it as text); several files, or one that is no image: nil. Text beside an image
    /// is a paste of the text, as in a local session; a drop takes the picture (libghostty's rule for a browser's image).
    @MainActor
    package static func source(_ pb: NSPasteboard, dropped: Bool = false) -> Source? {
        if dropped, (pb.pasteboardItems?.count ?? 0) > 1 { return nil }
        let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if let file = files.first { return files.count == 1 && isImage(file) ? .file(file) : nil }
        if !dropped, pb.string(forType: .string) != nil { return nil }
        guard pb.canReadItem(withDataConformingToTypes: [UTType.image.identifier]) else { return nil }
        let types = pb.types ?? []
        let sentAsIs = [NSPasteboard.PasteboardType.png, .init(UTType.jpeg.identifier)].filter(types.contains)
        let others = types.filter { UTType($0.rawValue)?.conforms(to: .image) == true && !sentAsIs.contains($0) }
        for t in sentAsIs + others {
            if let d = pb.data(forType: t), !d.isEmpty { return .bytes(d) }
        }
        return .unreadable
    }

    /// By the name's extension (no disk read on main); a name without one asks the file.
    private static func isImage(_ file: URL) -> Bool {
        let type = file.pathExtension.isEmpty ? try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
            : UTType(filenameExtension: file.pathExtension)
        return type?.conforms(to: .image) == true
    }

    /// The largest file read, and the largest picture decoded for a PNG. shortcut: fixed; past either the PNG would be
    /// over the 32 MB too, but for a drawing in few colours. Upgrade to a streamed encode if one is ever refused.
    static let sourceMax = 512 << 20, pixelsMax = 200_000_000

    /// The bytes to send: PNG and JPEG as they are, any other image as a PNG. Off main: it reads and decodes.
    package static func ready(_ s: Source) -> Result<Data, DchPutImage.Outcome> {
        switch s {
        case .unreadable: return .failure(.unreadable)
        case .bytes(let d): return ready(d)
        case .file(let url):
            let file = url.resolvingSymlinksInPath()
            // A regular file only: a pipe would hold this thread.
            guard let v = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true
            else { return .failure(.unreadable) }
            guard (v.fileSize ?? 0) <= sourceMax else { return .failure(.tooLarge) }
            guard let d = try? Data(contentsOf: file) else { return .failure(.unreadable) }
            return ready(d)
        }
    }

    private static func ready(_ d: Data) -> Result<Data, DchPutImage.Outcome> {
        guard let src = CGImageSourceCreateWithData(d as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0, let type = CGImageSourceGetType(src) as String? else { return .failure(.unreadable) }
        let at = CGImageSourceGetPrimaryImageIndex(src)
        guard let p = CGImageSourceCopyPropertiesAtIndex(src, at, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
        else { return .failure(.unreadable) }
        if type == UTType.png.identifier || type == UTType.jpeg.identifier {
            return CGImageSourceCreateImageAtIndex(src, at, nil) == nil ? .failure(.unreadable) : .success(d)
        }
        let (pixels, over) = w.multipliedReportingOverflow(by: h)
        guard !over, pixels <= pixelsMax else { return .failure(.tooLarge) }
        // A PNG's reader may not turn it, so a turned photo (HEIC) is drawn upright.
        let turned = (p[kCGImagePropertyOrientation] as? Int ?? 1) != 1
        let upright = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: max(w, h)] as [CFString: Any]
        let out = NSMutableData()
        guard let image = turned ? CGImageSourceCreateThumbnailAtIndex(src, at, upright as CFDictionary)
                : CGImageSourceCreateImageAtIndex(src, at, nil),
              let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
        else { return .failure(.unreadable) }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? .success(out as Data) : .failure(.unreadable)
    }

    // MARK: The words

    /// `stops`: the image's own session is shown, so Escape is the image's.
    package static func sending(_ mac: String, stops: Bool = true) -> String {
        "Sending the image to \(mac)." + (stops ? " Escape stops it." : "")
    }
    package static func busy(_ mac: String, stops: Bool = true) -> String {
        "An image is still on its way to \(mac)." + (stops ? " Escape stops it." : "")
    }
    package static func stopped(_ mac: String) -> String { "Stopped sending the image to \(mac). It may have arrived." }
    package static func waiting(_ mac: String) -> String { "The image is on the clipboard of \(mac). Control-V pastes it there." }

    /// Why no ^V followed; nil for `.sent`.
    package static func words(_ o: DchPutImage.Outcome, mac: String) -> String? {
        func with(_ why: String) -> String { why.isEmpty ? "." : ": \(why)" }
        switch o {
        case .sent: return nil
        case .needsDch:
            return "Sending an image to \(mac) needs dch \(DchCommand.versionString(DchPutImage.minimumDch)) or later on this Mac."
        case .unreadable: return "This could not be read as an image, so nothing was sent."
        case .tooLarge: return "The image is too large to send (over 32 MB)."
        // dch sends to every Prosper, old ones too: exit 6 is a Mac that answers with `dch serve`.
        case .unsupported: return "\(mac) takes no images. It needs Prosper with Remote Terminal on."
        case .refused(let why): return "\(mac) refused the image" + with(why)
        case .lost: return "\(mac) was not reached or the connection was lost. The image may have arrived."
        case .interrupted: return "Sending the image to \(mac) was interrupted. It may have arrived."
        case .failed(let why): return "Sending the image to \(mac) failed" + with(why)
        }
    }
}

/// #3173: what one terminal sends to another Mac, an image or files (#3309): one at a time, ^V or the paths only to the
/// client they were meant for.
@MainActor
package final class RemoteImageSender {
    package struct Job: Sendable {
        package let host: String
        package let source: RemoteImage.Source
        /// Its dch, for the stop.
        package let child: XrayChild
        let version: @Sendable (String) -> [Int]?
    }

    /// The transfer under way.
    private struct Way {
        let id: Int, mac: String, key: AgentSessionKey
        /// How many files; nil: an image.
        let files: Int?
        /// The file it is at, from 1.
        var at = 1

        func sending(_ stops: Bool) -> String {
            files.map { RemoteFiles.sending(at, of: $0, mac, stops: stops) } ?? RemoteImage.sending(mac, stops: stops)
        }
        func busy(_ stops: Bool) -> String {
            files.map { RemoteFiles.busy($0, mac, stops: stops) } ?? RemoteImage.busy(mac, stops: stops)
        }
        var stopped: String { files.map { RemoteFiles.stopped($0, mac) } ?? RemoteImage.stopped(mac) }
    }

    /// The line shows once a transfer takes this long.
    package static let quietFor: TimeInterval = 0.5
    /// How long the last word stays.
    package static let wordsFor: TimeInterval = 8

    /// Reads, converts and sends off main, then answers from any thread; rows hand in their own.
    package var send: (Job, @escaping @Sendable (DchPutImage.Outcome) -> Void) -> Void = RemoteImageSender.offMain
    /// #3309: as `send`, for files; the first closure hears the number of each file before it goes.
    package var sendFiles: (RemoteFiles.Job, @escaping @Sendable (Int) -> Void, @escaping @Sendable (RemoteFiles.End) -> Void) -> Void
        = RemoteImageSender.offMain
    /// Types a text into the terminal as one paste; false: it has no surface for it. The host fills it.
    package var paste: (String) -> Bool = { _ in false }
    /// The line of the terminal's own area; nil takes it away.
    package var line: (String?) -> Void = { _ in }

    private weak var core: AgentTerminalCore?
    private var travelling: Way?
    private weak var client: AgentTerminalChild?
    /// Ends its dch.
    private var cancel: (@Sendable () -> Void)?
    private var ids = 0, lines = 0
    /// This transfer has had a line (a second paste's), so the quiet one is not needed.
    private var told = false
    /// The line on show is about the transfer under way.
    private var onWay = false
    private var text: String?

    package init(core: AgentTerminalCore) { self.core = core }

    deinit { cancel?() }   // the terminal went: its dch ends

    /// No client, so nothing would take the ^V: nothing, as before.
    package func start(_ source: RemoteImage.Source) {
        let child = XrayChild()
        guard let (id, host, version) = begin(files: nil, cancel: { child.cancel() }) else { return }
        send(Job(host: host, source: source, child: child, version: version)) { [weak self] outcome in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(id, outcome) } }
        }
    }

    /// #3309: files, all or none typed; a promised one and a link are only answered with a line.
    package func start(_ source: RemoteFiles.Source) {
        guard case .files(let files) = source else {
            if travelling == nil { say(source == .link ? RemoteFiles.link : RemoteFiles.promise, for: Self.wordsFor) } else { _ = begin(files: nil, cancel: {}) }
            return
        }
        let stop = RemoteFiles.Stop()
        guard let (id, host, version) = begin(files: files.count, cancel: { stop.stop() }) else { return }
        sendFiles(RemoteFiles.Job(host: host, files: files, stop: stop, version: version), { [weak self] n in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.reached(id, n) } }
        }, { [weak self] end in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(id, end) } }
        })
    }

    /// The new transfer's place; nil: no client, or one is on its way (then the line says so).
    private func begin(files: Int?, cancel: @escaping @Sendable () -> Void) -> (Int, String, @Sendable (String) -> [Int]?)? {
        guard let core, let key = core.key, let host = core.remoteHost, let client = core.child else { return nil }
        if let t = travelling { say(t.busy(shown)); onWay = true; return nil }
        ids += 1
        let id = ids
        travelling = Way(id: id, mac: OutsideText.shown(host), key: key, files: files)
        self.client = client
        self.cancel = cancel
        say(nil)   // the last one's words
        told = false
        core.after(Self.quietFor) { [weak self] in
            if let self, let t = self.travelling, t.id == id, !self.told { self.say(t.sending(self.shown)); self.onWay = true }
        }
        return (id, host, core.clientVersion)
    }

    private func ended(_ id: Int, _ outcome: DchPutImage.Outcome) {
        guard let t = travelling, t.id == id else { return }   // stopped, or its terminal went
        let client = client
        forget()
        if let why = RemoteImage.words(outcome, mac: t.mac) { return say(why, for: Self.wordsFor) }
        guard let core = still(t, client) else { return say(RemoteImage.waiting(t.mac), for: Self.wordsFor) }
        say(nil)
        core.input([0x16])
    }

    private func ended(_ id: Int, _ end: RemoteFiles.End) {
        guard let t = travelling, t.id == id else { return }
        let client = client
        forget()
        guard case .arrived(let paths) = end else { return say(RemoteFiles.words(end, mac: t.mac), for: Self.wordsFor) }
        guard still(t, client) != nil, paste(RemoteFiles.typed(paths)) else {
            return say(RemoteFiles.waiting(paths, t.mac), for: Self.wordsFor)
        }
        say(nil)
    }

    /// The next file goes; a line on show counts along.
    private func reached(_ id: Int, _ n: Int) {
        guard travelling?.id == id else { return }
        travelling?.at = n
        sessionChanged()
    }

    /// The core, while it still shows the session of `t` with the client it was meant for.
    private func still(_ t: Way, _ client: AgentTerminalChild?) -> AgentTerminalCore? {
        guard let core, core.key == t.key, let client, core.child === client else { return nil }
        return core
    }

    /// The transfer's own session is the one shown: in another one Escape is that session's.
    private var shown: Bool { travelling.map { core?.key == $0.key } ?? false }

    /// The terminal shows another session, or the transfer's again: the line says what Escape does now.
    package func sessionChanged() {
        guard let t = travelling, onWay else { return }
        let now = t.sending(shown)
        if now != text { say(now); onWay = true }
    }

    /// Escape: true when this session's transfer was on its way (the key goes no further).
    package func stop() -> Bool {
        guard let t = travelling, shown else { return false }
        cancel?()
        forget()
        say(t.stopped, for: Self.wordsFor)
        return true
    }

    /// The terminal goes: its dch ends, no word.
    package func drop() {
        guard travelling != nil else { return }
        cancel?()
        forget()
        say(nil)
    }

    private func forget() { travelling = nil; client = nil; cancel = nil }

    private func say(_ text: String?, for time: TimeInterval? = nil) {
        lines += 1
        told = true
        onWay = false
        self.text = text
        let shown = lines
        line(text)
        guard let time else { return }
        core?.after(time) { [weak self] in if self?.lines == shown { self?.line(nil) } }
    }

    nonisolated static func offMain(_ job: Job, _ done: @escaping @Sendable (DchPutImage.Outcome) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { done(run(job)) }
    }

    nonisolated static func offMain(_ job: RemoteFiles.Job, _ at: @escaping @Sendable (Int) -> Void,
                                    _ done: @escaping @Sendable (RemoteFiles.End) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { done(RemoteFiles.run(job, at: at)) }
    }

    /// The version first (the cached probe the attach made): below the gate nothing is read or converted.
    nonisolated static func run(_ job: Job, dch: String = DchCommand.dchPath) -> DchPutImage.Outcome {
        let version = job.version(dch)
        guard version.map({ DchCommand.isAtLeast($0, DchPutImage.minimumDch) }) == true else { return .needsDch }
        switch RemoteImage.ready(job.source) {
        case .failure(let why): return why
        case .success(let d): return DchPutImage.run(host: job.host, image: d, dch: dch, version: version, child: job.child)
        }
    }
}
