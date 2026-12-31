import Foundation

/// #3480: which rows missed, a few of each library: rows at even distances, so they stand for all. At most 1,024 libraries
/// with 256 numbers each, 2 MB.
struct PointerCheckMissed: PointerMapPrivate {
    static let libraries = 1024, sample = 256

    struct Some: PointerMapPrivate {
        var count = 0
        var every = 1
        var rows: [Int] = []
    }

    private(set) var some: [Some]

    init(libraries: Int) { some = Array(repeating: Some(), count: min(libraries, Self.libraries)) }

    mutating func take(_ row: Int, of library: Int) {
        guard some.indices.contains(library) else { return }
        defer { some[library].count += 1 }
        guard some[library].count % some[library].every == 0 else { return }
        if some[library].rows.count == Self.sample {
            some[library].rows = some[library].rows.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
            some[library].every *= 2
        }
        // The sample is even, so this one is a multiple of the new distance too.
        some[library].rows.append(row)
    }
}

/// After an update the data of a library often lies a bit further on: then most of its paths miss by the same distance.
extension PointerCheck {
    /// Fewer paths say too little.
    static let fewestMissed = 20
    /// Libraries that are tried, those with the most missed paths first.
    private static let mostLibraries = 32
    /// Paths that are followed from every possible start, and distances that are then tried with all of the sample.
    private static let voters = 8, candidates = 8

    func moves(for missed: PointerCheckMissed, _ follower: PointerCheckFollower) throws(PointerCheckStop) -> [PointerCheckMove] {
        let libraries = missed.some.indices.filter { missed.some[$0].count >= Self.fewestMissed && moved[$0] == 0 }
            .sorted { (missed.some[$1].count, $0) < (missed.some[$0].count, $1) }
        var moves: [PointerCheckMove] = []
        for library in libraries.prefix(Self.mostLibraries) {
            let paths = missed.some[library].rows.compactMap(results.row)
            if let move = try move(results.libraries[library].path, paths, follower) { moves.append(move) }
        }
        return moves
    }

    private func move(_ library: String, _ paths: [PointerResultsPath], _ follower: PointerCheckFollower)
        throws(PointerCheckStop) -> PointerCheckMove? {
        let reach = Int(PointerCheckMove.farthest / PointerCheckMove.step)
        func distance(_ number: Int) -> Int64 { Int64(number - reach) * PointerCheckMove.step }
        var votes = [UInt8](repeating: 0, count: 2 * reach + 1)
        for voter in 0..<Self.voters {
            let path = paths[voter * paths.count / Self.voters]
            // The others would be no starts.
            guard let length = length(of: path) else { continue }
            let first = max(0, Int(clamping: Int128(reach) - Int128(path.offset) / Int128(PointerCheckMove.step)))
            let end = min(votes.count, Int(clamping: Int128(reach) + 1 + (Int128(length) - Int128(path.offset)) / Int128(PointerCheckMove.step)))
            var low = first
            while low < end {
                let numbers = low..<min(low + piece, end)
                let starts = numbers.map { start(of: path, movedBy: distance($0)) }
                let right = try follower.right(try follower.ends(of: starts) { _ in path.offsets }, wish.goal)
                for (number, isRight) in zip(numbers, right) where isRight { votes[number] += 1 }
                low = numbers.upperBound
            }
        }
        votes[reach] = 0
        let found = votes.indices.filter { votes[$0] > 0 }
            .sorted { (votes[$1], abs($0 - reach), $0) < (votes[$0], abs($1 - reach), $1) }
        var best: PointerCheckMove?
        for number in found.prefix(Self.candidates) {
            let starts = paths.map { start(of: $0, movedBy: distance(number)) }
            let right = try follower.right(try follower.ends(of: starts) { paths[$0].offsets }, wish.goal).count { $0 }
            if right * 2 > paths.count, right > best?.right ?? 0 {
                best = PointerCheckMove(library: library, distance: distance(number), right: right, tried: paths.count)
            }
        }
        return best
    }
}
