import CryptoKit
import Foundation
import ImageIO
import ProsperBlockCore
import UniformTypeIdentifiers
import WebKit

/// #3519: one picture of a page for a device of the person: no covers and no numbers, because the person is looking. It lives in memory
/// alone: no file, no log. It prints as sizes.
package struct WebDevicePicture: Sendable, PasskeyPrivate {
    package enum Form: UInt8, Sendable { case jpeg = 1, png = 2 }

    /// Another one for each picture that was sent; never 0.
    package let number: UInt32
    package let form: Form
    package let width: Int, height: Int
    /// Picture dots for each point of the page's view.
    package let scale: Double
    /// How far the page is scrolled, in points of its view.
    package let scroll: CGPoint
    /// Another one for each document.
    package let page: UInt32
    package let bytes: Data

    package static let version: UInt8 = 1
    package static let headSize = 30
    package var sizes: KeyValuePairs<String, Int> { ["width": width, "height": height, "bytes": bytes.count] }

    /// What goes into the frame: the head (docs/protocol/remote-frames.md, 0x3b), then the picture. Big-endian.
    package var payload: Data {
        var out = Data(capacity: Self.headSize + bytes.count)
        func put(_ n: UInt32) { withUnsafeBytes(of: n.bigEndian) { out.append(contentsOf: $0) } }
        func points(_ n: CGFloat) -> UInt32 { UInt32(bitPattern: n.isFinite ? Int32(max(-1e9, min(1e9, n.rounded()))) : 0) }
        out.append(Self.version)
        put(number)
        out.append(form.rawValue)
        put(UInt32(clamping: width))
        put(UInt32(clamping: height))
        put(scale.isFinite ? UInt32(max(0, min(65_535, scale)) * 65_536) : 0)
        put(points(scroll.x))
        put(points(scroll.y))
        put(page)
        out.append(bytes)
        return out
    }
}

/// #3672: how the page stood when a picture of it was made. A tap on that picture is pressed only while this holds.
package struct WebDeviceStood: Equatable, Sendable {
    /// So far the page may have moved, in points of its view.
    static let slack = 8.0

    let view: CGSize, zoom: CGFloat, scroll: CGPoint
    /// `WebInput.agentsMark` when the drawing began; nil: an agent acted right then.
    let acts: Int?
    /// #3681: `WebInput.scrollsMark` when the drawing began; nil: a scroll was on its way right then.
    let scrolls: Int?

    func isPlace(of view: CGSize, zoom: CGFloat, scroll: CGPoint) -> Bool {
        view == self.view && zoom == self.zoom && abs(scroll.x - self.scroll.x) <= Self.slack && abs(scroll.y - self.scroll.y) <= Self.slack
    }
}

/// What WebKit drew of a page for a device, and where the page stood.
package struct WebDeviceDrawn: Sendable, PasskeyPrivate {
    let raw: WebRawPicture, view: CGSize, scroll: CGPoint
    /// Which view it was, and which of its documents.
    let of: ObjectIdentifier, document: Int
    let stood: WebDeviceStood

    package var sizes: KeyValuePairs<String, Int> { ["width": raw.image.width, "height": raw.image.height] }

    init(_ image: CGImage, view: CGSize, scroll: CGPoint = .zero, of: ObjectIdentifier, document: Int = 0, zoom: CGFloat = 1, acts: Int? = 0, scrolls: Int? = 0) {
        (raw, self.view, self.scroll, self.of, self.document) = (WebRawPicture(image: image), view, scroll, of, document)
        stood = WebDeviceStood(view: view, zoom: zoom, scroll: scroll, acts: acts, scrolls: scrolls)
    }

    /// Asks the page for nothing but its scroll place, in a world of our own: no snapshot, no refs, and the agent is told nothing.
    @MainActor package static func taken(of view: WebBlockView, until end: ContinuousClock.Instant) async -> Result<WebDeviceDrawn, WebReadFailure> {
        let size = view.bounds.size, document = view.input.documents, place = Place(), zoom = view.pageZoom, acts = view.input.agentsMark
        let scrolls = view.input.scrollsMark
        view.evaluateJavaScript("[scrollX, scrollY]", in: nil, in: WebPageNews.world) { place.came((try? $0.get()) as? [Double]) }
        let raw = await WebRawPicture.taken(of: view, until: end)
        guard case .success(let picture) = raw else { return .failure(raw.failure ?? .failed) }
        while !place.isHere, !WebEndedViews.has(view) {
            if ContinuousClock.now >= end { return .failure(.unresponsive) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard !WebEndedViews.has(view), view.input.documents == document, view.bounds.size == size, view.pageZoom == zoom, let at = place.at, at.count == 2 else { return .failure(.stale) }
        let scroll = CGPoint(x: at[0] * zoom, y: at[1] * zoom)
        return .success(WebDeviceDrawn(picture.image, view: size, scroll: scroll, of: ObjectIdentifier(view), document: document, zoom: zoom, acts: acts, scrolls: scrolls))
    }

    @MainActor private final class Place {
        private(set) var at: [Double]?, isHere = false
        func came(_ at: [Double]?) { (self.at, isHere) = (at, true) }
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let why) = self { why } else { nil } }
}

/// The drawn dots, in one form whatever WebKit gave, so that two can be compared. Never on the main thread.
struct WebDeviceDots: @unchecked Sendable {   // a CGImage never changes
    static let mostBytes = 4 << 20
    static let qualities = [0.7, 0.4, 0.15]

    let image: CGImage, width: Int, height: Int, scale: Double
    /// Of the dots: this is all that is kept of a picture that was sent.
    let digest: SHA256Digest

    init?(_ drawn: WebDeviceDrawn) {
        let from = drawn.raw.image, longer = CGFloat(max(from.width, from.height))
        guard min(from.width, from.height) >= 1, drawn.view.width > 0 else { return nil }
        let shrink = min(1, CGFloat(BlockMarks.longest) / longer)
        (width, height) = (max(1, Int(CGFloat(from.width) * shrink)), max(1, Int(CGFloat(from.height) * shrink)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let all = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(all)
        context.interpolationQuality = .high
        context.draw(from, in: all)
        guard let dots = context.data, let made = context.makeImage() else { return nil }
        digest = SHA256.hash(data: UnsafeRawBufferPointer(start: dots, count: width * 4 * height))
        (image, scale) = (made, Double(width) / drawn.view.width)
    }

    /// nil: over the limit, or not made.
    func png(most: Int = mostBytes) -> Data? { packed(.png, [:], most) }

    func jpeg(most: Int = mostBytes) -> Data? {
        for quality in Self.qualities {
            if let data = packed(.jpeg, [kCGImageDestinationLossyCompressionQuality: quality], most) { return data }
        }
        return nil
    }

    private func packed(_ type: UTType, _ how: [CFString: Any], _ most: Int) -> Data? {
        let out = NSMutableData()
        guard let to = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, image, how as CFDictionary)
        return CGImageDestinationFinalize(to) && out.length <= most ? out as Data : nil
    }
}

/// #3519: the devices that look at pages. While a request waits its page is drawn 4 times a second and right after a
/// command of an agent; without one nothing is drawn and no timer runs. One drawing serves every request for a page.
///
/// Of what was sent only numbers stay, a digest of its dots and how the page stood (#3672), for each device and page (under 2 KB), and they
/// count for `keeps`.
@MainActor package final class WebDeviceLooks {
    package enum Answer: Sendable {
        case picture(WebDevicePicture)
        /// Nothing changed in `waits`, or a newer request of the same device took its place.
        case same
        /// The caller's check failed, or the caller left.
        case ended
        /// The page was not drawn.
        case noAnswer
    }
    package typealias Draw = @MainActor (_ until: ContinuousClock.Instant) async -> Result<WebDeviceDrawn, WebReadFailure>

    package static let waits = Duration.seconds(20), drawTime = Duration.seconds(5), keeps = Duration.seconds(60)
    /// #3672: of so many pictures it is known how the page stood. One that moves sends 4 a second, so these are the last 4 s.
    static let standsMost = 16
    static let tick = Duration.milliseconds(250), still = Duration.milliseconds(500)

    /// A request for a page begins or ends.
    package var tells: @MainActor (_ block: String, _ begins: Bool) -> Void = { _, _ in }
    // The rows replace these.
    var clock: @MainActor () -> ContinuousClock.Instant = { .now }
    var nap: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    var most = WebDeviceDots.mostBytes

    package init() {}

    private struct Key: Hashable { let block: String, device: String }
    /// The size and the zoom too: with the same dots the picture would have another scale.
    private struct State: Equatable { let digest: SHA256Digest, scroll: CGPoint, page: UInt32, view: CGSize, zoom: CGFloat }
    /// What a device was sent last.
    private struct Sent {
        let number: UInt32, state: State
        /// The first picture of this document it was sent (#3520).
        let first: UInt32
        /// Of this document, the newest last: that is `number`.
        var stood: [(number: UInt32, at: WebDeviceStood)]
        /// Since when the page looked like this.
        let since: ContinuousClock.Instant
        /// No sharper one will follow.
        var isLast: Bool
        var asked: ContinuousClock.Instant
    }
    private struct Waiter {
        let id: Int, device: String, after: UInt32, end: ContinuousClock.Instant
        let draw: Draw, fits: @MainActor () -> Bool, answer: CheckedContinuation<Answer, Never>
    }
    /// The requests for one page.
    private final class Looking {
        /// `isHurried`: the next look is due now.
        var waiters: [Waiter] = [], isHurried = false, rest: Task<Void, Never>?, failing: ContinuousClock.Instant?
    }
    /// What is known of a page between two requests, as long as something of it is in `sent`.
    private struct Page {
        var of: ObjectIdentifier?, document = 0, number: UInt32 = 0
        var drawn: ContinuousClock.Instant?
    }
    private var looking: [String: Looking] = [:]
    private var sent: [Key: Sent] = [:]
    private var pages: [String: Page] = [:]
    private var count = 0, number: UInt32 = 0, pageNumber: UInt32 = 0

    /// For the rows: requests that wait, and what is kept.
    var waiting: Int { looking.values.reduce(0) { $0 + $1.waiters.count } }
    var kept: Int { sent.count }

    /// `after`: the number of the picture the device has; 0: none. `fits`: whether the device may still see the page, asked all the while.
    package func look(_ block: String, device: String, after: UInt32, draw: @escaping Draw, fits: @escaping @MainActor () -> Bool) async -> Answer {
        count += 1
        let id = count
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                let now = clock()
                forget(now)
                let here = looking[block] ?? Looking(), isNew = looking[block] == nil
                looking[block] = here
                let new = Waiter(id: id, device: device, after: after, end: now + Self.waits, draw: draw, fits: fits, answer: answer)
                tells(block, true)   // before the older one ends, so the page is held throughout
                if let old = here.waiters.first(where: { $0.device == device }) { end(old, in: block, .same) }
                here.waiters.append(new)
                if isNew { Task { await self.run(block, here) } }
            }
        } onCancel: {
            Task { @MainActor in self.leaves(id, block) }
        }
    }

    /// An agent's command on the page ended.
    package func acted(_ block: String) {
        looking[block]?.isHurried = true
        looking[block]?.rest?.cancel()
    }

    private func leaves(_ id: Int, _ block: String) {
        guard let here = looking[block], let one = here.waiters.first(where: { $0.id == id }) else { return }
        end(one, in: block, .ended)
        here.rest?.cancel()
    }

    private func end(_ one: Waiter, in block: String, _ answer: Answer) {
        guard let here = looking[block], let at = here.waiters.firstIndex(where: { $0.id == one.id }) else { return }
        here.waiters.remove(at: at)
        sent[Key(block: block, device: one.device)]?.asked = clock()
        tells(block, false)
        one.answer.resume(returning: answer)
    }

    private func forget(_ now: ContinuousClock.Instant) {
        sent = sent.filter { key, one in
            one.asked.duration(to: now) < Self.keeps || looking[key.block]?.waiters.contains { $0.device == key.device } == true
        }
        let there = Set(sent.keys.map(\.block))
        pages = pages.filter { there.contains($0.key) || looking[$0.key] != nil }
    }

    /// Until nobody waits for the page.
    private func run(_ block: String, _ here: Looking) async {
        while true {
            sweep(block, here)
            guard let first = here.waiters.first else { break }
            // Also a device that asks again at once gets no more than 4 a second.
            let now = clock(), left = pages[block]?.drawn.map { now.duration(to: $0 + Self.tick) } ?? .zero
            if here.isHurried || left <= .zero {
                here.isHurried = false
                pages[block, default: Page()].drawn = now
                await draws(block, here, first.draw)
                continue
            }
            let rest = Task { await nap(left) }
            here.rest = rest
            await rest.value
            here.rest = nil
        }
        looking[block] = nil
    }

    /// Ends what may not go on and what waited long enough.
    private func sweep(_ block: String, _ here: Looking) {
        let now = clock()
        for one in here.waiters {
            if !one.fits() { end(one, in: block, .ended) } else if now >= one.end { end(one, in: block, here.failing == nil ? .same : .noAnswer) }
        }
    }

    private func draws(_ block: String, _ here: Looking, _ draw: Draw) async {
        let began = clock(), result = await draw(.now + Self.drawTime)
        sweep(block, here)
        guard !here.waiters.isEmpty else { return }
        guard case .success(let drawn) = result, let dots = await Task.detached(operation: { WebDeviceDots(drawn) }).value else {
            // Another page just came, or nothing can be drawn: that is only known after a while.
            let since = here.failing ?? began
            here.failing = since
            var isOver = since.duration(to: clock()) >= Self.drawTime
            if case .failure(.unresponsive) = result { isOver = true }
            if isOver { here.waiters.forEach { end($0, in: block, .noAnswer) } }
            return
        }
        here.failing = nil
        let now = clock(), state = State(digest: dots.digest, scroll: drawn.scroll, page: page(block, drawn), view: drawn.view, zoom: drawn.stood.zoom)

        /// What each request gets: nil is nothing yet.
        var wants: [Int: (isSharp: Bool, has: Bool, since: ContinuousClock.Instant)] = [:]
        for one in here.waiters {
            let before = sent[Key(block: block, device: one.device)], isSame = before?.state == state
            let since = isSame ? before?.since ?? now : now, isStill = since.duration(to: now) >= Self.still
            let has = isSame && one.after != 0 && before?.number == one.after
            // #3672: it looks as it did, so that picture is as good as one made now. No new one comes, and what an agent did or a scroll before would count for good.
            if has, let last = before?.stood.indices.last { sent[Key(block: block, device: one.device)]?.stood[last].at = drawn.stood }
            if has, before?.isLast == true || !isStill { continue }
            wants[one.id] = (isStill, has, since)
        }
        guard !wants.isEmpty else { return }
        let most = most, isSharp = wants.values.contains { $0.isSharp }, isQuick = wants.values.contains { !$0.isSharp }
        let (png, jpeg) = await Task.detached { () -> (Data?, Data?) in
            let png = isSharp ? dots.png(most: most) : nil
            return (png, isQuick || isSharp && png == nil ? dots.jpeg(most: most) : nil)
        }.value
        sweep(block, here)
        for one in here.waiters {
            guard let want = wants[one.id] else { continue }
            let key = Key(block: block, device: one.device), sharp = want.isSharp ? png : nil
            if want.has, sharp == nil {   // too large: the one it has stays
                sent[key]?.isLast = true
                continue
            }
            guard let bytes = sharp ?? jpeg else {
                end(one, in: block, .noAnswer)
                continue
            }
            number = Self.next(number, not: one.after)
            let before = sent[key].flatMap { $0.state.page == state.page ? $0 : nil }
            let stood = ((before?.stood ?? []) + [(number, drawn.stood)]).suffix(Self.standsMost)
            sent[key] = Sent(number: number, state: state, first: before?.first ?? number, stood: Array(stood), since: want.since, isLast: want.isSharp, asked: clock())
            end(one, in: block, .picture(WebDevicePicture(number: number, form: sharp == nil ? .jpeg : .png, width: dots.width, height: dots.height,
                                                         scale: dots.scale, scroll: drawn.scroll, page: state.page, bytes: bytes)))
        }
    }

    /// #3520: the document of the picture `number` that the device was sent, when it is the one in `view` now. Any picture of it counts, not
    /// only the newest: a page that moves is always one further than what the person saw.
    package func document(of number: UInt32, _ block: String, device: String, in view: WebBlockView) -> Int? {
        document(of: number, block, device: device, in: ObjectIdentifier(view), document: view.input.documents)
    }

    func document(of number: UInt32, _ block: String, device: String, in view: ObjectIdentifier, document: Int) -> Int? {
        guard let last = sent[Key(block: block, device: device)], let page = pages[block], page.number == last.state.page,
              page.of == view, page.document == document, (min(last.first, last.number)...last.number).contains(number) else { return nil }
        return document
    }

    /// #3672: how the page stood in that picture; nil: that is not known any more.
    package func stood(in number: UInt32, _ block: String, device: String, of view: WebBlockView) -> WebDeviceStood? {
        stood(in: number, block, device: device, of: ObjectIdentifier(view), document: view.input.documents)
    }

    func stood(in number: UInt32, _ block: String, device: String, of view: ObjectIdentifier, document: Int) -> WebDeviceStood? {
        guard self.document(of: number, block, device: device, in: view, document: document) != nil else { return nil }
        return sent[Key(block: block, device: device)]?.stood.last { $0.number == number }?.at
    }

    /// Never 0, and never the one the device says it has.
    static func next(_ number: UInt32, not other: UInt32) -> UInt32 {
        var next = number &+ 1
        while next == 0 || next == other { next &+= 1 }
        return next
    }

    private func page(_ block: String, _ drawn: WebDeviceDrawn) -> UInt32 {
        if let known = pages[block], known.of == drawn.of, known.document == drawn.document { return known.number }
        pageNumber = Self.next(pageNumber, not: 0)
        let number = pageNumber
        pages[block, default: Page()].of = drawn.of
        pages[block, default: Page()].document = drawn.document
        pages[block, default: Page()].number = number
        return number
    }
}
