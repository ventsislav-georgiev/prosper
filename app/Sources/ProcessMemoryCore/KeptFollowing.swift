import Foundation

/// #3488: follows pointer rows, all first pointers in one page, then all second ones, and so on: as many questions as the longest way
/// has steps. It reads nothing itself: `pieces` says what to read, `take` hears what lay there.
public struct KeptFollowing: Sendable {
    private enum Now: Sendable { case pointer(UInt64), end(KeptFollowed) }

    let paths: KeptPaths
    private var now: [Now]
    /// Where the pointers of each row lie, as far as it was followed: one for each step.
    private(set) var trails: [[UInt64]]
    private var step = 0
    /// Each place once. None: all ways are at their end.
    public private(set) var pieces: [KeptReads.Piece] = []
    private var piece: [UInt64: Int] = [:]

    public init(_ paths: KeptPaths) {
        self.paths = paths
        now = paths.items.map { .pointer($0.base) }
        trails = paths.items.map { [$0.base] }
        page()
    }

    /// One answer per piece: the bytes there, or nil.
    public mutating func take(_ answers: [[UInt8]?]) {
        for n in now.indices {
            guard case .pointer(let place) = now[n] else { continue }
            let steps = paths.items[n].path.steps, read = piece[place].flatMap { answers.indices.contains($0) ? answers[$0] : nil }
            // What stands above an address in a pointer is a signature or a mark, as for the bytes of a window.
            guard let read, step < steps.count, let to = BytePointer.address(read)?.address, to != 0,
                  let next = UInt64(exactly: Int128(to) + steps[step].value) else {
                now[n] = .end(.failed(step: step + 1))
                continue
            }
            if step + 1 == steps.count { now[n] = .end(.at(next)) } else {
                now[n] = .pointer(next)
                trails[n].append(next)
            }
        }
        step += 1
        page()
    }

    private mutating func page() {
        (pieces, piece) = ([], [:])
        for n in now.indices {
            guard case .pointer(let place) = now[n] else { continue }
            // Its eight bytes would lead past the last address.
            guard place <= UInt64.max - 7 else {
                now[n] = .end(.failed(step: step + 1))
                continue
            }
            if piece[place] == nil {
                piece[place] = pieces.count
                pieces.append(KeptReads.Piece(address: place, size: 8))
            }
        }
    }

    /// For `KeptList.take`. A way that is not at its end counts as broken where it stands.
    var answers: [KeptFollowed] { now.map { if case .end(let end) = $0 { end } else { .failed(step: step + 1) } } }
}

/// #3488: one round of following: rows that count from a pointer row come after it, each way once. It ends also for a list that is
/// another one each time.
public struct KeptFollowRound: Sendable {
    private var done: Set<KeptPaths.Item> = []
    private(set) var passes = 0

    public init() {}

    /// These have to be followed once more.
    public mutating func again(_ paths: KeptPaths) { done.subtract(paths.items) }

    /// Nil: nothing new. Not once more than rows can lie in one another.
    public mutating func next(in list: KeptList, for ids: [KeptID]) -> KeptPaths? {
        guard passes < max(list.limits.depth, 1) else { return nil }
        var paths = list.paths(for: ids)
        paths.items.removeAll { done.contains($0) }
        guard !paths.items.isEmpty else { return nil }
        passes += 1
        done.formUnion(paths.items)
        return paths
    }
}

/// #3488: what decides where a row stands that is a pointer row or counts from one: its own place and steps, and those of the rows above
/// that it counts from.
public struct KeptWay: Equatable, Sendable {
    struct Part: Equatable, Sendable { let place: KeptPlace, path: KeptPath? }
    let parts: [Part]
}

extension KeptList {
    /// #3547: where the first pointer on the way to this row is looked for. Nil: no pointer decides where it stands.
    package func root(of id: KeptID) -> UInt64? {
        guard way(of: id) != nil else { return nil }
        var top = id
        while self[top]?.data?.place.base == .parent, let above = parent(of: top) { top = above }
        return base(of: top)
    }
}

public extension KeptList {
    /// Nil: no pointer decides where this row stands.
    func way(of id: KeptID) -> KeptWay? {
        var parts: [KeptWay.Part] = [], next: KeptID? = id
        while let row = next, let data = self[row]?.data {
            parts.append(KeptWay.Part(place: data.place, path: data.path))
            next = data.place.base == .parent ? parent(of: row) : nil
        }
        return parts.contains { $0.path != nil } ? KeptWay(parts: parts) : nil
    }

    /// As it was last followed: where the pointer of each step lies. Fewer than steps when it broke. Empty: not followed.
    func trail(of id: KeptID) -> [UInt64] {
        guard let path = self[id]?.data?.path, let base = base(of: id), let found = found[id], found.base == base, found.path == path else { return [] }
        return found.trail
    }

    mutating func take(_ following: KeptFollowing) { take(following.answers, for: following.paths, trails: following.trails) }

    /// Reads the fields of the steps, in their order.
    static func path(_ texts: [String]) throws(KeptPathFault) -> KeptPath {
        var steps: [PlaceDistance] = []
        for (n, text) in texts.enumerated() {
            do throws(PlaceRefusal) { steps.append(try PlaceReader.distance(text)) } catch { throw .step(n + 1, error.reason) }
        }
        guard let path = KeptPath(steps) else { throw .count }
        return path
    }

    /// Where each typed step leads by what was last followed: nil where nobody knows yet, or where the text is none. Behind a step that
    /// is another one than the row's own nothing is known, since other pointers lie there.
    func leads(of id: KeptID, place: KeptPlace?, steps texts: [String]) -> [UInt64?] {
        guard let data = self[id]?.data, data.place == place, let path = data.path else { return texts.map { _ in nil } }
        var ends = trail(of: id).dropFirst().map { Optional($0) }
        if ends.count + 1 == path.steps.count, case .at(let address) = foundState(of: id) { ends.append(address) }
        var isSame = true
        return texts.enumerated().map { n, text in
            guard isSame, n < path.steps.count, let step = try? PlaceReader.distance(text) else {
                isSame = false
                return nil
            }
            isSame = step == path.steps[n]
            return n < ends.count ? ends[n].flatMap { UInt64(exactly: Int128($0) - path.steps[n].value + step.value) } : nil
        }
    }

    /// The step that led nowhere, 1 for the first, as long as it and those before it are still typed as the row has them.
    func brokenStep(of id: KeptID, place: KeptPlace?, steps texts: [String]) -> Int? {
        guard let data = self[id]?.data, data.place == place, let path = data.path, case .nowhere(.step(let step))? = address(of: id), !trail(of: id).isEmpty,
              step <= texts.count, step <= path.steps.count else { return nil }
        return zip(texts, path.steps).prefix(step).allSatisfy { (try? PlaceReader.distance($0)) == $1 } ? step : nil
    }

    private func foundState(of id: KeptID) -> PlaceState? { found[id]?.state }
}

public enum KeptPathFault: Error, Equatable, Sendable {
    /// 1 for the first.
    case step(Int, PlaceRefusal.Reason)
    /// None, or more than `KeptPath.limit`.
    case count
}

public extension PlaceWords {
    static func fault(_ fault: KeptPathFault, locale: Locale) -> String {
        switch fault {
        case .step(let step, .empty): "Step \(step): Type a number, or 0 to go on where the pointer leads."
        // A step names no library: what is no number is only that.
        case .step(let step, .unknownName), .step(let step, .severalLibraries): "Step \(step): " + refusal(.notANumber, locale: locale)
        case .step(let step, let reason): "Step \(step): " + refusal(reason, locale: locale)
        case .count: "There can be 1 to \(KeptPath.limit) steps."
        }
    }

    /// What VoiceOver reads for the way of a pointer row.
    static func spoken(_ data: KeptData) -> String {
        guard let path = data.path else { return spoken(data.place) }
        let steps = path.steps.map { step in
            step == .zero ? "" : (step.value < 0 ? " minus " : " plus ") + String(step.value.magnitude, radix: 16, uppercase: true)
        }
        return "pointer at " + spoken(data.place) + steps.map { ", then where it leads" + $0 }.joined()
    }
}

public extension PlaceText {
    /// The steps of a pointer row, each as it is typed.
    static func steps(_ data: KeptData) -> [String] { data.path?.words ?? [] }

    /// The way of a pointer row as it was last followed, a line for each step: "Step 1: +F0, from the pointer at 1000 to 20F0".
    /// The middle of a long one is left out.
    static func trail(of id: KeptID, in list: KeptList) -> [String] {
        guard let path = list[id]?.data?.path else { return [] }
        let places = list.trail(of: id), address: UInt64? = if case .at(let at)? = list.address(of: id) { at } else { nil }
        let lines = places.enumerated().compactMap { n, place -> String? in
            guard n < path.steps.count else { return nil }
            let to = n + 1 < places.count ? places[n + 1] : address
            return "Step \(n + 1): \(signed(path.steps[n])), from the pointer at \(hex(place)) to \(to.map(hex) ?? "nowhere")"
        }
        return lines.count <= 16 ? lines : lines.prefix(8) + ["\u{2026}"] + lines.suffix(7)
    }
}
