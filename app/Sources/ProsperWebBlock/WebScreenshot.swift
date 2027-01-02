import AppKit
import Darwin
import ProsperBlockCore
import ProsperControl
import WebKit

/// #2957: web.screenshot. WebKit draws the page itself, so nothing is recorded from the screen and macOS asks nobody. The page
/// gets no event and nothing in it changes: the numbers and the grey areas are drawn on the picture.
///
/// The picture shows no more secrets than a snapshot tells (WebReaderScript.takeCovers). Where these are is asked right before and
/// right after it is taken; only when both answers are the same is it used. A limit: something that jumped away and back to exactly the same place in
/// between is not noticed.
extension WebBlockCommands {
    func screenshot(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let marks = args.bool("marks") ?? true
        return try await onPage(registry, args) { page in
            for last in [false, false, true] {
                guard let (shot, covered, seen) = try await self.shot(page, marks: marks, isLast: last) else {
                    await self.pause(.milliseconds(100))
                    try self.still(page)
                    continue
                }
                // Nothing waits from the last look at the block to here, so the page is not the person's.
                guard let path = self.pictures.keep(shot.png, for: page.owner.opener?.id ?? page.owner.id) else {
                    throw ControlError("the picture could not be saved in the temporary folder", code: "unavailable")
                }
                var out: [String: ControlJSON] = ["path": .string(path), "width": .number(Double(shot.width)), "height": .number(Double(shot.height)),
                                                  "scale": .number(shot.scale), "marked": .number(Double(shot.marked)), "covered": .number(Double(covered)),
                                                  "address": .string(page.owner.opener == nil ? seen.address : WebAddress.origin(URL(string: seen.address)))]
                if let number = seen.number { out["snapshot"] = .string("s\(number)") }
                return .object(out)
            }
            throw ControlError("the page kept changing or moving, so what must not be seen could not be covered for sure and there is no picture: try again, or use web.snapshot",
                               code: "unresponsive")
        }
    }

    private func still(_ page: WebPage) throws {
        try check(page)
        try checkTaken(page)
    }

    /// One try. nil: the page changed meanwhile, and the picture is gone. `isLast`: what only has a number may move, and then gets none.
    private func shot(_ page: WebPage, marks: Bool, isLast: Bool) async throws -> (WebShot, covered: Int, (number: Int?, address: String))? {
        guard let (before, number) = try await places(page, marks: marks) else { return nil }
        let bounds = page.view.bounds
        let raw = await shoots(page.view, .now + page.reader.limit)
        try still(page)
        let picture: WebRawPicture
        switch raw {
        case .success(let taken): picture = taken
        case .failure(.stale): return nil
        case .failure(let failure): throw Self.failed(failure)
        }
        let after = await page.reader.places(marks: number)
        try still(page)
        switch after {
        case .failure(.stale): return nil
        case .failure(let failure): throw Self.failed(failure)
        case .success(let after):
            guard after.hides(as: before), page.view.bounds == bounds, isLast || after.marks == before.marks else { return nil }
            let kept = after.marks.filter(before.marks.contains)
            let shot = await Task.detached { WebShot(picture, of: bounds.size, covers: after.covers.map(\.rect), marks: kept) }.value
            try still(page)
            guard let shot else { throw Self.failed(.failed) }
            return (shot, Set(after.covers.filter { $0.rect.intersects(bounds) }.map(\.id)).count, (number, after.address))
        }
    }

    /// With the number of the snapshot the marks are of: the last one, or a new one when there is none of this document. nil: another page came.
    private func places(_ page: WebPage, marks: Bool) async throws -> (WebPlaces, Int?)? {
        func look(_ number: Int?) async throws -> WebPlaces? {
            let places = await page.reader.places(marks: number)
            try still(page)
            switch places {
            case .success(let places): return places
            case .failure(.stale): return nil
            case .failure(let failure): throw Self.failed(failure)
            }
        }
        guard marks else { return try await look(nil).map { ($0, nil) } }
        if let number = page.reader.newest, let known = try await look(number) { return (known, number) }
        let answer = await page.reader.snapshot()
        try still(page)
        switch answer {
        case .success(let new): return try await look(new.snapshot).map { ($0, new.snapshot) }
        case .failure(.stale): return nil
        case .failure(let failure): throw Self.failed(failure)
        }
    }
}

/// Where things are on the page, in the view's coordinates.
struct WebPlaces: Equatable, Sendable {
    static let most = 150

    struct Told: Decodable, Sendable {
        var page, address: String?
        var width, height: Double?
        var covers, marks: [[Double]]?
    }
    /// `id`: one for each thing that is covered; it can have several.
    struct Cover: Equatable, Sendable { let id: Int, rect: CGRect }
    typealias Mark = BlockMark

    /// Another one for every document.
    let page: String
    let size: CGSize, covers: [Cover], marks: [Mark], address: String

    /// nil: not all of it could be read, so nothing is known.
    init?(_ told: Told, zoom: CGFloat) {
        guard let page = told.page, let address = told.address, let width = told.width, let height = told.height, let covers = told.covers, let marks = told.marks else { return nil }
        func part(_ n: [Double]) -> (Int, CGRect)? {
            guard n.count == 5, let id = Int(exactly: n[0]), n.allSatisfy(\.isFinite) else { return nil }
            return (id, CGRect(x: n[1] * zoom, y: n[2] * zoom, width: n[3] * zoom, height: n[4] * zoom))
        }
        let areas = covers.compactMap(part), places = marks.compactMap(part)
        guard areas.count == covers.count, places.count == marks.count else { return nil }
        (self.page, self.address, size) = (page, address, CGSize(width: width, height: height))
        self.covers = areas.map { Cover(id: $0.0, rect: $0.1) }
        self.marks = places.map { Mark(number: $0.0, rect: $0.1) }
    }

    /// The same document, and the same to cover at the same places.
    func hides(as other: WebPlaces) -> Bool { page == other.page && size == other.size && covers == other.covers }
}

/// What WebKit drew, with everything in it. Only WebShot may read it, and WebDeviceDots for the person (#3519).
struct WebRawPicture: @unchecked Sendable {   // a CGImage never changes
    let image: CGImage

    /// The visible part of the page, drawn by the page's process: also of a view in no window. In time or not at all.
    @MainActor static func taken(of view: WebBlockView, until end: ContinuousClock.Instant) async -> Result<WebRawPicture, WebReadFailure> {
        let size = view.bounds.size, longer = max(size.width, size.height)
        guard longer > 0, min(size.width, size.height) > 0 else { return .failure(.failed) }
        let set = WKSnapshotConfiguration(), dots = longer * max(view.realWindow?.backingScaleFactor ?? 1, 1)
        if dots > CGFloat(BlockMarks.longest) { set.snapshotWidth = NSNumber(value: Double(size.width * CGFloat(BlockMarks.longest) / dots)) }
        return await withCheckedContinuation { waiting in
            let first = First(waiting)
            let clock = Task { [weak view] in
                while !Task.isCancelled {
                    if view.map(WebEndedViews.has) ?? true { return first.answer(.failure(.stale)) }
                    if ContinuousClock.now >= end { return first.answer(.failure(.unresponsive)) }
                    try? await Task.sleep(until: min(end, .now + .milliseconds(100)))
                }
            }
            view.takeSnapshot(with: set) { image, _ in
                clock.cancel()
                let drawn = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                first.answer(drawn.map { .success(WebRawPicture(image: $0)) } ?? .failure(.stale))
            }
        }
    }

    /// WebKit's late answer has nobody to go to.
    @MainActor private final class First {
        private var waiting: CheckedContinuation<Result<WebRawPicture, WebReadFailure>, Never>?
        init(_ waiting: CheckedContinuation<Result<WebRawPicture, WebReadFailure>, Never>) { self.waiting = waiting }
        func answer(_ result: Result<WebRawPicture, WebReadFailure>) {
            waiting?.resume(returning: result)
            waiting = nil
        }
    }
}

/// The picture an agent gets: covered first, then the numbers.
struct WebShot: Sendable {
    let png: Data, width: Int, height: Int
    /// Picture dots for each point of the page's view.
    let scale: Double
    let marked: Int

    init?(_ raw: WebRawPicture, of view: CGSize, covers: [CGRect], marks: [WebPlaces.Mark]) {
        let from = CGSize(width: raw.image.width, height: raw.image.height), longer = max(from.width, from.height)
        guard min(from.width, from.height) >= 1, min(view.width, view.height) > 0 else { return nil }
        let shrink = min(1, CGFloat(BlockMarks.longest) / longer)
        (width, height) = (max(1, Int(from.width * shrink)), max(1, Int(from.height * shrink)))
        let all = CGRect(x: 0, y: 0, width: width, height: height), sx = all.width / view.width, sy = all.height / view.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(all)
        context.interpolationQuality = .high
        context.draw(raw.image, in: all)
        // From here on y goes down, as in the view.
        context.translateBy(x: 0, y: all.height)
        context.scaleBy(x: 1, y: -1)
        func place(_ r: CGRect) -> CGRect { CGRect(x: r.minX * sx, y: r.minY * sy, width: r.width * sx, height: r.height * sy) }
        context.setFillColor(CGColor(srgbRed: 0.6, green: 0.6, blue: 0.6, alpha: 1))
        // Wider than the thing: its edge is mixed into the dots around it.
        for r in covers { context.fill(place(r).insetBy(dx: -3, dy: -3).integral.intersection(all)) }

        guard let drawn = BlockMarks.draw(marks.map { BlockMark(number: $0.number, rect: place($0.rect)) }, on: context, unit: max(1, sx)),
              let made = context.makeImage(), let png = NSBitmapImageRep(cgImage: made).representation(using: .png, properties: [:]) else { return nil }
        (self.png, scale, marked) = (png, Double(sx), drawn)
    }
}

/// The files of the pictures, for the sessions that asked for them: in a folder only this user can read, at most 5 for each block. Neither a path nor an address
/// is ever logged.
///
/// Each name is in a list on disk before its file is made, so what a run of Prosper left can go at the first use of a later one: only
/// files of such a list go, never what else is in the folder. A list is locked as long as its Prosper runs, so two that run at once keep their own.
@MainActor final class WebPictures {
    static let most = 5, folder = "prosper-web-pictures"

    /// A row sets its own.
    var root = FileManager.default.temporaryDirectory
    private var files: [String: [String]] = [:]
    private var place: Place?

    private final class Place {
        let folder: Int32, list: Int32, path: String
        init(folder: Int32, list: Int32, path: String) { (self.folder, self.list, self.path) = (folder, list, path) }
        deinit { close(list); close(folder) }
        /// The path still leads to this folder.
        var isThere: Bool {
            var open = stat(), named = stat()
            return fstat(folder, &open) == 0 && lstat(path, &named) == 0 && open.st_ino == named.st_ino && open.st_dev == named.st_dev
        }
    }

    /// The path; nil: it could not be written, and nothing is left of it.
    func keep(_ png: Data, for block: String) -> String? {
        // The system empties the temporary folder now and then: then a new one.
        if let place, !place.isThere { (self.place, files) = (nil, [:]) }
        guard let at = place ?? Self.open(in: root) else { return nil }
        place = at
        guard let name = Self.write(png, at) else { return nil }
        files[block, default: []].append(name)
        while let first = files[block]?.first, files[block, default: []].count > Self.most {
            Self.discard(first, at.folder)
            files[block]?.removeFirst()
        }
        return at.path + "/" + name
    }

    /// The block is closed, is the person's again or is not shared any more.
    func drop(_ block: String) {
        guard let names = files.removeValue(forKey: block), let place else { return }
        for name in names { Self.discard(name, place.folder) }
        if files.isEmpty { ftruncate(place.list, 0) }
    }

    // MARK: on disk

    private static func open(in root: URL) -> Place? {
        let path = root.appendingPathComponent(folder).path
        mkdir(path, 0o700)
        let dir = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        var kind = stat()
        guard fstat(dir, &kind) == 0, kind.st_uid == getuid(), fchmod(dir, 0o700) == 0 else { close(dir); return nil }
        var mine: Int32?
        for n in 1...8 {
            // Only the first free one is made; the others are looked at for what is left.
            let list = openat(dir, "list-\(n)", O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (mine == nil ? O_CREAT : 0), 0o600)
            guard list >= 0 else { continue }
            guard fstat(list, &kind) == 0, kind.st_mode & S_IFMT == S_IFREG, kind.st_uid == getuid(), flock(list, LOCK_EX | LOCK_NB) == 0 else { close(list); continue }
            for name in names(in: list, size: Int(clamping: kind.st_size)) { discard(name, dir) }
            ftruncate(list, 0)
            if mine == nil { mine = list } else { close(list) }
        }
        guard let mine else { close(dir); return nil }
        return Place(folder: dir, list: mine, path: path)
    }

    /// Only names as `write` makes them.
    private static func names(in list: Int32, size: Int) -> [String] {
        guard size > 0, size <= 1 << 20 else { return [] }
        var bytes = [UInt8](repeating: 0, count: size)
        let got = pread(list, &bytes, size, 0)
        guard got > 0 else { return [] }
        return String(decoding: bytes.prefix(got), as: UTF8.self).split(separator: "\n").map(String.init).filter { $0.wholeMatch(of: /[0-9a-f-]{36}\.png/) != nil }
    }

    private static func write(_ png: Data, _ at: Place) -> String? {
        let name = UUID().uuidString.lowercased() + ".png"
        guard put(Data((name + "\n").utf8), at.list) else { return nil }
        let file = openat(at.folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return nil }
        let isWhole = put(png, file)
        close(file)
        if !isWhole { discard(name, at.folder) }
        return isWhole ? name : nil
    }

    private static func put(_ data: Data, _ file: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let n = Darwin.write(file, bytes.baseAddress?.advanced(by: done), bytes.count - done)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
    }

    /// `unlinkat` takes the name itself, never what a link of that name leads to, and no folder.
    private static func discard(_ name: String, _ folder: Int32) { unlinkat(folder, name, 0) }
}
