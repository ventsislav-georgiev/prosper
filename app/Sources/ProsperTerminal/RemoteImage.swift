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

/// #3173: one terminal's image on its way to another Mac: one at a time, ^V only to the client it was pasted for.
@MainActor
package final class RemoteImageSender {
    package struct Job: Sendable {
        package let host: String
        package let source: RemoteImage.Source
        /// Its dch, for the stop.
        package let child: XrayChild
        let version: @Sendable (String) -> [Int]?
    }

    /// The line shows once a transfer takes this long.
    package static let quietFor: TimeInterval = 0.5
    /// How long the last word stays.
    package static let wordsFor: TimeInterval = 8

    /// Reads, converts and sends off main, then answers from any thread; rows hand in their own.
    package var send: (Job, @escaping @Sendable (DchPutImage.Outcome) -> Void) -> Void = RemoteImageSender.offMain
    /// The line of the terminal's own area; nil takes it away.
    package var line: (String?) -> Void = { _ in }

    private weak var core: AgentTerminalCore?
    private var travelling: (id: Int, mac: String, key: AgentSessionKey)?
    private weak var client: AgentTerminalChild?
    private var child: XrayChild?
    private var ids = 0, lines = 0
    /// This transfer has had a line (a second paste's), so the quiet one is not needed.
    private var told = false
    /// The line on show is about the transfer under way.
    private var onWay = false
    private var text: String?

    package init(core: AgentTerminalCore) { self.core = core }

    deinit { child?.cancel() }   // the terminal went: its dch ends

    /// No client, so nothing would take the ^V: nothing, as before.
    package func start(_ source: RemoteImage.Source) {
        guard let core, let key = core.key, let host = core.remoteHost, let client = core.child else { return }
        if let t = travelling { say(RemoteImage.busy(t.mac, stops: shown)); onWay = true; return }
        ids += 1
        let id = ids, mac = OutsideText.shown(host), child = XrayChild()
        travelling = (id, mac, key)
        self.client = client
        self.child = child
        say(nil)   // the last one's words
        told = false
        core.after(Self.quietFor) { [weak self] in
            if let self, self.travelling?.id == id, !self.told { self.say(RemoteImage.sending(mac, stops: self.shown)); self.onWay = true }
        }
        send(Job(host: host, source: source, child: child, version: core.clientVersion)) { [weak self] outcome in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(id, outcome) } }
        }
    }

    private func ended(_ id: Int, _ outcome: DchPutImage.Outcome) {
        guard let t = travelling, t.id == id else { return }   // stopped, or its terminal went
        let client = client
        forget()
        if let why = RemoteImage.words(outcome, mac: t.mac) { return say(why, for: Self.wordsFor) }
        guard let core, core.key == t.key, let client, core.child === client else {
            return say(RemoteImage.waiting(t.mac), for: Self.wordsFor)
        }
        say(nil)
        core.input([0x16])
    }

    /// The image's own session is the one shown: in another one Escape is that session's.
    private var shown: Bool { travelling.map { core?.key == $0.key } ?? false }

    /// The terminal shows another session, or the image's again: the line says what Escape does now.
    package func sessionChanged() {
        guard let t = travelling, onWay else { return }
        let now = RemoteImage.sending(t.mac, stops: shown)
        if now != text { say(now); onWay = true }
    }

    /// Escape: true when this session's image was on its way (the key goes no further).
    package func stop() -> Bool {
        guard let t = travelling, shown else { return false }
        child?.cancel()
        forget()
        say(RemoteImage.stopped(t.mac), for: Self.wordsFor)
        return true
    }

    /// The terminal goes: its dch ends, no word.
    package func drop() {
        guard travelling != nil else { return }
        child?.cancel()
        forget()
        say(nil)
    }

    private func forget() { travelling = nil; client = nil; child = nil }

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
