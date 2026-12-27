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
                guard let path = self.pictures.keep(shot.png, for: page.owner.id) else {
                    throw ControlError("the picture could not be saved in the temporary folder", code: "unavailable")
                }
                var out: [String: ControlJSON] = ["path": .string(path), "width": .number(Double(shot.width)), "height": .number(Double(shot.height)),
                                                  "scale": .number(shot.scale), "marked": .number(Double(shot.marked)), "covered": .number(Double(covered)),
                                                  "address": .string(seen.address)]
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
    struct Mark: Equatable, Sendable { let number: Int, rect: CGRect }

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

/// What WebKit drew, with everything in it. Only WebShot may read it.
struct WebRawPicture: @unchecked Sendable {   // a CGImage never changes
    let image: CGImage

    /// The visible part of the page, drawn by the page's process: also of a view in no window. In time or not at all.
    @MainActor static func taken(of view: WebBlockView, until end: ContinuousClock.Instant) async -> Result<WebRawPicture, WebReadFailure> {
        let size = view.bounds.size, longer = max(size.width, size.height)
        guard longer > 0, min(size.width, size.height) > 0 else { return .failure(.failed) }
        let set = WKSnapshotConfiguration(), dots = longer * max(view.realWindow?.backingScaleFactor ?? 1, 1)
        if dots > CGFloat(WebShot.longest) { set.snapshotWidth = NSNumber(value: Double(size.width * CGFloat(WebShot.longest) / dots)) }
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
    static let longest = 1568

    let png: Data, width: Int, height: Int
    /// Picture dots for each point of the page's view.
    let scale: Double
    let marked: Int

    init?(_ raw: WebRawPicture, of view: CGSize, covers: [CGRect], marks: [WebPlaces.Mark]) {
        let from = CGSize(width: raw.image.width, height: raw.image.height), longer = max(from.width, from.height)
        guard min(from.width, from.height) >= 1, min(view.width, view.height) > 0 else { return nil }
        let shrink = min(1, CGFloat(Self.longest) / longer)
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

        // Whole dots around all that a dot of the element is in; cut at the edge of the picture.
        let shown = marks.compactMap { mark -> WebPlaces.Mark? in
            let seen = place(mark.rect).intersection(all)
            return seen.isEmpty ? nil : WebPlaces.Mark(number: mark.number, rect: seen.integral.intersection(all))
        }
        let unit = max(1, sx), line = unit.rounded()
        let words = shown.map { NSAttributedString(string: String($0.number), attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * unit, weight: .bold), .foregroundColor: NSColor.black]) }
        // Before anything is drawn over the page: the places depend on what is there.
        guard let ground = WebGround(context) else { return nil }
        let labels = Self.labels(for: zip(shown, words).map { mark, text in
            let size = text.size()
            return (mark.rect, CGSize(width: ceil(size.width + 5 * unit), height: ceil(size.height + unit)))
        }, in: all, frame: 2 * line, on: ground)
        for mark in shown { Self.frame(mark.rect, line: line, beside: shown.map(\.rect), all, context) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        for (label, text) in zip(labels, words) {
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(label)
            context.setFillColor(CGColor(srgbRed: 1, green: 0.95, blue: 0.5, alpha: 1))
            context.fill(label.insetBy(dx: unit, dy: unit))
            text.draw(at: CGPoint(x: label.minX + 2.5 * unit, y: label.minY + unit / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let made = context.makeImage(), let png = NSBitmapImageRep(cgImage: made).representation(using: .png, properties: [:]) else { return nil }
        (self.png, scale, marked) = (png, Double(sx), shown.count)
    }

    /// White and black lines around `r`, never on it, and not on an element right beside it either.
    private static func frame(_ r: CGRect, line: CGFloat, beside marks: [CGRect], _ all: CGRect, _ context: CGContext) {
        func out(_ by: CGFloat) -> CGRect { r.insetBy(dx: -by, dy: -by) }
        context.saveGState()
        defer { context.restoreGState() }
        // Two that touch can share a dot, because both were made whole dots.
        for other in marks where other.intersects(out(2 * line)) && !other.insetBy(dx: 1, dy: 1).intersects(r) {
            context.addRects([all, other])
            context.clip(using: .evenOdd)
        }
        for (gray, inner) in [(1.0, 0), (0.0, line)] {
            context.setFillColor(CGColor(gray: gray, alpha: 1))
            context.addRects([out(inner + line), out(inner)])
            context.fillPath(using: .evenOdd)
        }
    }

    /// A place for each label, inside `all` and near the top left corner of its element or right of it, never on its frame. The first that no label has yet,
    /// that is close, on no other element and where the page shows nothing; else the one with the least text of those no label has; else over another label.
    /// `marks`: in whole dots. `frame`: how wide the frame around each is.
    static func labels(for marks: [(CGRect, CGSize)], in all: CGRect, frame: CGFloat, on ground: WebGround) -> [CGRect] {
        let rects = marks.map(\.0)
        var out: [CGRect] = []
        for (r, size) in marks {
            let w = size.width, h = size.height, o = r.insetBy(dx: -frame, dy: -frame)
            func spots(_ corners: [(CGFloat, CGFloat)]) -> [CGRect] { corners.map { CGRect(x: $0.0, y: $0.1, width: w, height: h) } }
            let beside = spots([(o.minX - w, r.minY), (r.minX, o.minY - h), (o.minX - w, o.minY - h), (r.minX + w, o.minY - h), (o.minX - w, r.minY + h), (o.maxX, r.minY), (o.minX - 2 * w, r.minY)]
                + (r.height < 2 * h ? [(r.minX, max(r.minY + h, o.maxY))] : []))
            // On the element itself last: it can be a field or a colour that looks empty.
            let within = spots([(r.minX, r.minY), (r.minX + w, r.minY), (r.minX, r.minY + h)]).filter(r.contains)
            let reach = o.insetBy(dx: -2 * w, dy: -2 * h), taken = out.filter(reach.intersects)
            // Not those it lies in, such as a card that is a link as a whole.
            let others = rects.filter { $0.intersects(reach) && !$0.contains(r) }
            let free = (beside + within).filter { spot in all.contains(spot) && !taken.contains(where: spot.intersects) }
            func isOnOther(_ spot: CGRect) -> Bool { others.contains(where: spot.intersects) }
            // The place far left only when each near one hides text: away from its element a number reads as part of the page.
            var best = free.first { $0.minX > o.minX - 2 * w && !isOnOther($0) && ground.isPlain($0) }
            if best == nil {
                var least = Int.max / 4   // twice that must fit
                for spot in free where least > 0 {
                    // Text decides; without a difference in it, rather over a line of a table than on another element.
                    let text = ground.corners(spot, atMost: least / 2 + 1), cost = 2 * text + (isOnOther(spot) ? 1 : 0)
                    if cost < least { (best, least) = (spot, cost) }
                }
            }
            out.append(best ?? CGRect(x: max(all.minX, min(r.minX, all.maxX - w)), y: max(all.minY, min(r.minY, all.maxY - h)), width: w, height: h))
        }
        return out
    }
}

/// The dots of the picture while it is drawn, first row on top. Each `spot` is in whole dots and inside the picture.
struct WebGround {
    private let context: CGContext, dots: UnsafePointer<UInt8>, row: Int

    /// nil: not four bytes for each dot, with red, green and blue first.
    init?(_ context: CGContext) {
        guard context.bitsPerPixel == 32, context.bitmapInfo.rawValue == CGImageAlphaInfo.noneSkipLast.rawValue, let data = context.data else { return nil }
        (self.context, dots, row) = (context, UnsafePointer(data.assumingMemoryBound(to: UInt8.self)), context.bytesPerRow)
    }

    private func start(_ spot: CGRect) -> (UnsafePointer<UInt8>, Int, Int)? {
        guard spot.width >= 2, spot.height >= 2, CGRect(x: 0, y: 0, width: context.width, height: context.height).contains(spot) else { return nil }
        return (dots + Int(spot.minY) * row + Int(spot.minX) * 4, Int(spot.width), Int(spot.height))
    }

    @inline(__always) private static func isNear(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>) -> Bool {
        abs(Int(a[0]) - Int(b[0])) <= 8 && abs(Int(a[1]) - Int(b[1])) <= 8 && abs(Int(a[2]) - Int(b[2])) <= 8
    }

    /// All dots have nearly the same colour.
    func isPlain(_ spot: CGRect) -> Bool {
        guard let (first, width, height) = start(spot) else { return false }
        for y in 0..<height {
            let line = first + y * row
            if !Self.isNear(line, first) { return false }
            if memcmp(line, line + 4, (width - 1) * 4) == 0 { continue }   // all the same: most rows of most pages
            for x in 1..<width where !Self.isNear(line + 4 * x, first) { return false }
        }
        return true
    }

    /// How often four dots together are neither two equal rows nor two equal columns. Text is full of that; a straight line has none.
    func corners(_ spot: CGRect, atMost most: Int) -> Int {
        guard let (first, width, height) = start(spot) else { return most }
        var n = 0
        for y in 0..<(height - 1) {
            let line = first + y * row, under = line + row
            if memcmp(line, under, width * 4) == 0 { continue }
            for x in 0..<(width - 1) {
                let a = line + 4 * x, b = under + 4 * x
                if Self.isNear(a, b) && Self.isNear(a + 4, b + 4) { continue }
                if Self.isNear(a, a + 4) && Self.isNear(b, b + 4) { continue }
                n += 1
                if n >= most { return n }
            }
        }
        return n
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
