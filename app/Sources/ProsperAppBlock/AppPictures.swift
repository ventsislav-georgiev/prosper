import CoreGraphics
import Foundation
import ProsperAppStageCore
import ProsperBlockCore

/// What AppPictures needs of StageClient; tests have a made-up one.
package protocol AppPictureStage: Sendable {
    /// From the front to the back.
    func windows() async -> StageClient.Reply
    func picture(_ hand: StageHand, covers: StageCovers) async -> Result<StagePicture, StageTrouble>
}
extension StageClient: AppPictureStage {}

/// #3125: still pictures of the app of one block. The windows are read for password fields, each is taken alone with these painted
/// over, and then all are read again: only when nothing of this has changed is there a picture. What cannot be checked is left
/// out and named. Nothing in Prosper uses it yet, and nothing here is logged.
///
/// Known limit: the helper lists no menus and tooltips on a layer of their own and no very small windows (StageListed.counts). So
/// these are neither shown nor named; the picture shows what is below them.
package actor AppPictures<Tree: AppTree> {
    /// Tries, each with two looks.
    package static var tries: Int { 3 }

    private enum Verdict: Equatable { case show(StageCovers, sheets: [Int?]), left(AppPictureReason) }
    /// `windows`: from the front to the back. `numbers`: those of AppReader.
    private struct Look { var windows: [StageWindow] = [], more = 0, verdicts: [UInt32: Verdict] = [:], numbers: [UInt32: Int] = [:], marks: AppMarks? }
    /// Of which snapshot a look wants the marks. `any`: of the last one, or of a new one when there is none with good refs.
    private enum Wanted { case none, any, of(Int) }
    private struct Joined { var layers: [AppPictureJoiner.Layer], page: CGRect, scale: Int, windows: [AppPicture.Shown], left: [AppPicture.Left], sheets: [AppPicture.Sheet], more: Int, snapshot: Int?, marks: [BlockMark] }

    /// The windows that the person lets an agent see although Prosper cannot check them. Always empty: whether a person may
    /// allow that, per program and block, is not decided (#3125). Never for an agent to fill.
    private let allowedUnchecked: Set<UInt32> = []

    private let app: StageAppID, reader: AppReader<Tree>, stage: any AppPictureStage
    private let turn = AppPictureTurn()
    private var folder: AppPictureFolder, isReady = false, isTaking = false

    /// `folder`: of this block alone, in a folder that is there. It is made by `start`.
    package init(app: StageAppID, reader: AppReader<Tree>, stage: any AppPictureStage, folder: URL) {
        self.init(app: app, reader: reader, stage: stage, files: AppPictureFolder(folder))
    }
    init(app: StageAppID, reader: AppReader<Tree>, stage: any AppPictureStage, files: AppPictureFolder) {
        (self.app, self.reader, self.stage, folder) = (app, reader, stage, files)
    }

    // MARK: the block

    /// With the block: deletes the pictures that a crash left. `take` does it too when nobody did.
    package func start() throws(AppPictureFailure) {
        _ = try turn.begin()
        guard !isReady else { return }
        try folder.prepare()
        isReady = true
    }

    /// The person takes the app: what is on its way is thrown away at once, and the files are deleted. No picture until
    /// `giveBack`. False: a file could not be deleted.
    @discardableResult package nonisolated func takeOver() async -> Bool { await over(.person) }
    package nonisolated func giveBack() { turn.giveBack() }
    /// The app quits or has ended. The files stay until the block closes.
    package nonisolated func appEnded() { turn.end(.appEnded) }
    /// For good. False: a file could not be deleted.
    @discardableResult package nonisolated func close() async -> Bool { await over(.closed) }

    /// The first half waits for nothing, also not for a picture that is just being written.
    nonisolated func end(_ why: AppPictureEnd) { turn.end(why) }
    private nonisolated func over(_ why: AppPictureEnd) async -> Bool {
        end(why)
        return await wipe()
    }
    private func wipe() -> Bool { !isReady || folder.wipe() }

    // MARK: a picture

    /// `marks`: with the numbers of the last snapshot at its elements; when there is none, or its refs are over, it takes a new one. An element
    /// has none when it moved while the picture was taken, or when nothing of it is to be seen. A program that gives no snapshot
    /// has a picture without numbers.
    package func take(marks: Bool = false) async throws(AppPictureFailure) -> AppPicture {
        let mine = try turn.begin()
        guard !isTaking else { throw .busy }
        isTaking = true
        defer { isTaking = false }
        try start()
        for number in 1...Self.tries {
            guard let joined = try await round(mine, marks: marks, isLast: number == Self.tries) else { continue }
            guard let made = AppPictureJoiner.png(joined.layers, page: joined.page, scale: joined.scale, marks: joined.marks) else { throw .tooLarge }
            try check(mine)
            let file = try folder.save(made.png)
            do { try check(mine) } catch {   // the end came while it was written
                folder.dropLast()
                throw error
            }
            return AppPicture(png: made.png, file: file, width: made.width, height: made.height, scale: made.scale, snapshot: joined.snapshot, marked: made.marked,
                              windows: joined.windows, left: joined.left, sheets: joined.sheets, more: joined.more)
        }
        throw .changing
    }

    /// After every step that waits.
    private func check(_ mine: Int) throws(AppPictureFailure) {
        if let why = turn.over(mine) { throw .over(why) }
        if Task.isCancelled { throw .cancelled }
    }

    /// nil: something changed meanwhile.
    private func round(_ mine: Int, marks: Bool, isLast: Bool) async throws(AppPictureFailure) -> Joined? {
        let first = try await look(mine, marks ? .any : .none)
        var images: [UInt32: CGImage] = [:], scale = 1
        for window in first.windows.reversed() {
            guard case .show(let covers, _)? = first.verdicts[window.id] else { continue }
            let answer = await stage.picture(StageHand(app: app, window: window.id, rect: window.rect), covers: covers)
            try check(mine)
            switch answer {
            case .success(let picture):
                guard let image = AppPictureJoiner.image(picture, of: window.rect) else { continue }
                images[window.id] = image
                scale = max(scale, picture.scale)
            case .failure(.refused(.moved)), .failure(.refused(.noWindow)), .failure(.refused(.notInside)): return nil
            case .failure(.refused(.noPicture)), .failure(.refused(.wrongPicture)), .failure(.refused(.tooLarge)), .failure(.refused(.tooSlow)), .failure(.refused(.badCovers)): continue   // of this window only
            case .failure(.refused(.notOurs)): throw .over(.appEnded)
            case .failure(let trouble): throw .refused(trouble)
            }
        }
        guard !images.isEmpty else { return try nothing(first) }
        let second = try await look(mine, first.marks.map { .of($0.snapshot) } ?? .none)
        guard agree(first, second, isLast: isLast) else { return nil }
        return join(first, second, images, scale)
    }

    private func nothing(_ look: Look) throws(AppPictureFailure) -> Joined? {
        throw .nothing(join(look, look, [:], 1).left)
    }

    /// Whether what was taken after `first` is still right. Where a window is does not count, nor what a window that is left out
    /// both times is like. One that could not be checked and now can is worth another try, but not a refusal of the others.
    private func agree(_ first: Look, _ second: Look, isLast: Bool) -> Bool {
        guard isLast || (first.marks == nil) == (second.marks == nil) else { return false }   // its refs are over: another snapshot came
        let before = Dictionary(first.windows.map { ($0.id, $0.rect) }, uniquingKeysWith: { a, _ in a })
        guard before.count == second.windows.count else { return false }
        return second.windows.allSatisfy { window in
            guard let old = before[window.id], let was = first.verdicts[window.id], let now = second.verdicts[window.id] else { return false }
            return switch (was, now) {
            case (.show, .show): was == now && old.width == window.rect.width && old.height == window.rect.height
            case (.left, .left): true
            case (.left, .show): isLast
            case (.show, .left): false
            }
        }
    }

    private func join(_ first: Look, _ second: Look, _ images: [UInt32: CGImage], _ scale: Int) -> Joined {
        let page = second.windows.filter(\.isInside).map(\.rect.frame).reduce(CGRect.null) { $0.union($1) }
        let corner = page.isNull ? CGPoint.zero : page.origin
        var out = Joined(layers: [], page: page.isNull ? .zero : page, scale: scale, windows: [], left: [], sheets: [], more: second.more, snapshot: second.marks?.snapshot, marks: [])
        for window in second.windows.reversed() {
            let box = window.rect.frame.offsetBy(dx: -corner.x, dy: -corner.y), number = second.numbers[window.id], image = images[window.id]
            var covers: [StageCover] = [], sheets: [Int?] = []
            if case .show(let all, let open)? = second.verdicts[window.id] {
                sheets = open
                if case .places(let places) = all { covers = places }
            }
            out.layers.append(.init(rect: window.rect, image: image, covers: image == nil ? [] : covers))
            if image != nil, let number {
                out.sheets += sheets.map { .init(parent: number, window: $0, isShown: false) }
                out.marks += seen(first.marks, second.marks, in: window, number, covers, below: second.windows.prefix { $0.id != window.id }.map(\.rect.frame))
                    .map { BlockMark(number: $0.number, rect: $0.rect.offsetBy(dx: box.minX, dy: box.minY)) }
                out.windows.append(.init(window: number, hand: StageHand(app: app, window: window.id, rect: window.rect), box: box))
                continue
            }
            var reason = AppPictureReason.noPicture
            if case .left(let why)? = first.verdicts[window.id] { reason = why }
            if case .left(let why)? = second.verdicts[window.id] { reason = why }
            out.left.append(.init(id: window.id, window: number, reason: reason, box: box))
        }
        out.sheets = out.sheets.map { sheet in .init(parent: sheet.parent, window: sheet.window, isShown: out.windows.contains { $0.window == sheet.window }) }
        return out
    }

    /// The numbers for one window, in points from its corner: of the elements that both looks found at the same place, each where some of it is to
    /// be seen. `below`: the windows in front of this one.
    private func seen(_ first: AppMarks?, _ second: AppMarks?, in window: StageWindow, _ number: Int, _ covers: [StageCover], below: [CGRect]) -> [BlockMark] {
        guard let first, let second else { return [] }
        let above = below.map { $0.offsetBy(dx: -window.rect.frame.minX, dy: -window.rect.frame.minY) }, covers = covers.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        return second.marks.filter { $0.window == number && first.marks.contains($0) }.compactMap { mark in
            var part = mark.box.intersection(CGRect(x: 0, y: 0, width: window.rect.width, height: window.rect.height))
            for other in above { part = Self.rest(of: part, under: other) }
            guard !part.isNull, part.width >= 1, part.height >= 1, !covers.contains(where: { $0.contains(part) }) else { return nil }
            return BlockMark(number: mark.number, rect: part)
        }
    }

    /// The largest part beside `other`; null: there is none.
    private static func rest(of part: CGRect, under other: CGRect) -> CGRect {
        guard part.intersects(other) else { return part }
        let far = CGFloat(StageRect.far)
        return [CGRect(x: -far, y: -far, width: other.minX + far, height: 2 * far), CGRect(x: other.maxX, y: -far, width: far, height: 2 * far),
                CGRect(x: -far, y: -far, width: 2 * far, height: other.minY + far), CGRect(x: -far, y: other.maxY, width: 2 * far, height: far)]
            .map(part.intersection).filter { !$0.isEmpty }.max { $0.width * $0.height < $1.width * $1.height } ?? .null
    }

    // MARK: a look

    private func look(_ mine: Int, _ wanted: Wanted) async throws(AppPictureFailure) -> Look {
        var look = Look()
        let answer = await stage.windows()
        try check(mine)
        switch answer {
        case .success(.windows(let all, _, let more)): (look.windows, look.more) = (all.filter { $0.app == app }, Int(more))
        case .success: throw .refused(.refused(.noPicture))   // never: StageClient takes no other answer
        case .failure(let trouble): throw .refused(trouble)
        }
        let known: [UInt32: [Int]]
        do { known = try await reader.numbersByID() } catch { throw failure(error) }
        try check(mine)
        for window in look.windows {
            look.verdicts[window.id] = try await verdict(window, known[window.id] ?? [])
            look.numbers[window.id] = known[window.id]?.first
            try check(mine)
        }
        look.marks = try await marks(wanted)
        try check(mine)
        return look
    }

    /// nil: no numbers.
    private func marks(_ wanted: Wanted) async throws(AppPictureFailure) -> AppMarks? {
        var marks: AppMarks?
        do {
            switch wanted {
            case .none: break
            case .of(let snapshot): marks = try await reader.marks(of: snapshot)
            case .any:
                marks = try await reader.marks()
                if marks == nil {
                    let new = try await reader.snapshot()
                    marks = try await reader.marks(of: new.snapshot)
                }
            }
        } catch {
            switch error {
            case .ended, .cancelled, .denied: throw failure(error)
            default: return nil   // it hangs or has no window for a snapshot; what can be seen is still shown
            }
        }
        return marks.map { found in
            AppMarks(snapshot: found.snapshot, marks: found.marks.map { .init(number: $0.number, window: $0.window, box: Self.eighths($0.box)) })
        }
    }

    private func failure(_ why: AppReadFailure) -> AppPictureFailure {
        switch why {
        case .ended: .over(.appEnded)
        case .cancelled: .cancelled
        default: .unreadable(why)
        }
    }

    private func verdict(_ window: StageWindow, _ numbers: [Int]) async throws(AppPictureFailure) -> Verdict {
        guard window.isInside else { return .left(.notInside) }
        guard let number = numbers.first else { return .left(.unknown) }
        guard numbers.count == 1 else { return .left(.cannotCheck) }   // two elements say that they are this window
        do {
            let secrets = try await reader.secrets(window: number)
            return verdict(window, secrets)
        } catch {
            switch error {
            case .ended, .cancelled, .denied: throw failure(error)
            default: return .left(.cannotCheck)   // this window hangs, is gone or does not come to rest
            }
        }
    }

    private func verdict(_ window: StageWindow, _ secrets: AppSecrets) -> Verdict {
        guard secrets.isEnough || allowedUnchecked.contains(window.id) else { return .left(.cannotCheck) }
        // The helper's numbers are whole ones, the program's need not be. More than that is another window or another size.
        guard let size = secrets.size, abs(size.width - CGFloat(window.rect.width)) < 1, abs(size.height - CGFloat(window.rect.height)) < 1 else { return .left(.cannotCheck) }
        let inside = CGRect(x: 0, y: 0, width: window.rect.width, height: window.rect.height)
        var covers: [StageCover] = []
        for case .at(let place) in secrets.places {
            guard place.width > 0, place.height > 0 else { return .left(.cannotCheck) }   // a field is there, and this is no place
            // A point more on each side, for what was rounded. In eighths, or a window that only moved would have other places.
            let seen = Self.eighths(place).insetBy(dx: -1, dy: -1).intersection(inside)
            guard !seen.isNull, seen.width > 0, seen.height > 0 else { continue }   // scrolled out of the window
            guard let cover = StageCover(x: seen.minX, y: seen.minY, width: seen.width, height: seen.height) else { return .left(.cannotCheck) }
            covers.append(cover)
        }
        guard covers.count <= StageCovers.most else { return .left(.tooMany) }
        // The fields of a sheet are covered at their places here too, should macOS ever draw it into this window.
        return .show(covers.isEmpty ? .nothing : .places(covers), sheets: secrets.hasSheet && secrets.sheets.isEmpty ? [nil] : secrets.sheets)
    }

    private static func eighths(_ rect: CGRect) -> CGRect {
        func eighth(_ number: CGFloat) -> CGFloat { (number * 8).rounded() / 8 }
        return CGRect(x: eighth(rect.minX), y: eighth(rect.minY), width: eighth(rect.width), height: eighth(rect.height))
    }
}

/// Whether a picture may still be given. Asked and told from everywhere, so that an end never waits for the picture it ends.
final class AppPictureTurn: @unchecked Sendable {
    private let lock = NSLock()
    private var life = 0, why: AppPictureEnd?, last = AppPictureEnd.person

    /// The number of this life.
    func begin() throws(AppPictureFailure) -> Int {
        let (life, why) = lock.withLock { (self.life, self.why) }
        if let why { throw .over(why) }
        return life
    }
    /// Not nil: it is over. Also after `giveBack`.
    func over(_ mine: Int) -> AppPictureEnd? { lock.withLock { life == mine ? nil : last } }
    func end(_ new: AppPictureEnd) {
        lock.withLock {
            life += 1
            if why == nil || why == .person || new == .closed { why = new }   // only what the person took can be given back
            last = why ?? new
        }
    }
    func giveBack() { lock.withLock { if why == .person { why = nil } } }
}
