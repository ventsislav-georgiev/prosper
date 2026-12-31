import Foundation

/// #3480: follows many paths at once: the first pointers of all are read together, then the second ones. In each round a
/// page is read once, however many of the places lie in it. For one thread.
final class PointerCheckFollower: PointerMapPrivate {
    private struct Place: PointerMapPrivate { let address: UInt64, slot: Int }

    private static let widest = 8

    private let ground: PointerCheckGround
    private let page: UInt64
    /// A page, and behind it a value that lies over the border of two.
    private let room: UnsafeMutableRawBufferPointer
    private let check: () throws(PointerCheckStop) -> Void

    /// `check` is asked before each page, and throws to end the work.
    init(_ ground: PointerCheckGround, check: @escaping () throws(PointerCheckStop) -> Void) {
        (self.ground, self.check) = (ground, check)
        let size = if case .program(let memory, _, _) = ground.kind { min(max(Self.widest, memory.pageSize), 1 << 16) } else { Self.widest }
        page = UInt64(size)
        room = .allocate(byteCount: size + Self.widest, alignment: 16)
    }

    deinit { room.deallocate() }

    /// Where each path ends: at its start, for each offset the value there and the offset added. Nil: it has no start, a
    /// step cannot be read, or a sum is no address.
    func ends(of starts: [UInt64?], by offsets: (Int) -> [Int64]) throws(PointerCheckStop) -> [UInt64?] {
        var at = starts, step = 0
        while true {
            var places: [Place] = []
            for (slot, address) in at.enumerated() {
                guard let address, offsets(slot).count > step else { continue }
                places.append(Place(address: address, slot: slot))
                // Until it is read.
                at[slot] = nil
            }
            guard !places.isEmpty else { return at }
            try pointers(&places) { slot, value in at[slot] = Self.sum(value, offsets(slot)[step]) }
            step += 1
        }
    }

    static func sum(_ address: UInt64, _ offset: Int64) -> UInt64? { UInt64(exactly: Int128(address) + Int128(offset)) }

    func right(_ ends: [UInt64?], _ goal: PointerCheckGoal) throws(PointerCheckStop) -> [Bool] {
        if case .address(let address) = goal { return ends.map { $0 == address } }
        var right = [Bool](repeating: false, count: ends.count), places: [Place] = []
        for (slot, end) in ends.enumerated() { if let end { places.append(Place(address: end, slot: slot)) } }
        switch (goal, ground.kind) {
        case (.value(let value), .program(let memory, _, _)):
            try read(&places, width: value.type.size, memory) { slot, held in right[slot] = Self.isRight(held, value) }
        case (.readable, .program(let memory, _, _)):
            try read(&places, width: 1, memory) { slot, _ in right[slot] = true }
        case (.readable, .map(let map)):
            for place in places { right[place.slot] = map.region(of: place.address) != nil }
        case (.value, .map): throw .needsProgram
        case (.address, _): break
        }
        return right
    }

    /// `held`: as many bytes as the type has.
    private static func isRight(_ held: UInt64, _ value: TypedValue) -> Bool {
        switch value.number {
        case .whole(let number):
            let bits = UInt64(truncatingIfNeeded: number)
            return held == (value.type.size == 4 ? bits & 0xFFFF_FFFF : bits)
        case .decimal(_, let finds):
            let number = value.type == .float ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: held))) : Double(bitPattern: held)
            return number >= finds.low && number < finds.high
        }
    }

    // MARK: Reading

    /// `found` for each place that holds an address, cut as in the map.
    private func pointers(_ places: inout [Place], _ found: (Int, UInt64) -> Void) throws(PointerCheckStop) {
        switch ground.kind {
        case .program(let memory, let mask, let barred):
            try read(&places, width: Self.widest, memory) { slot, held in if held & barred == 0 { found(slot, held & mask) } }
        case .map(let map):
            for (number, place) in places.enumerated() {
                if number % 4096 == 0 { try check() }
                if let value = map.value(at: place.address) { found(place.slot, value) }
            }
        }
    }

    /// `found` for each place whose bytes can all be read.
    private func read(_ places: inout [Place], width: Int, _ memory: any TargetMemory,
                      _ found: (Int, UInt64) -> Void) throws(PointerCheckStop) {
        places.sort { $0.address < $1.address }
        var at = 0
        while at < places.count {
            try check()
            let start = places[at].address - places[at].address % page
            // The last page there is may be a short one.
            let length = Int(min(page - 1, .max - start)) + 1
            let good = try bytes(start, UnsafeMutableRawBufferPointer(rebasing: room[..<length]), memory)
            while at < places.count, places[at].address - start < page {
                let place = places[at], offset = Int(place.address - start)
                at += 1
                if offset + width <= length {
                    if offset + width <= good { found(place.slot, value(offset, width)) }
                } else if !place.address.addingReportingOverflow(UInt64(width - 1)).overflow {
                    let behind = UnsafeMutableRawBufferPointer(rebasing: room[Int(page)..<Int(page) + width])
                    if try bytes(place.address, behind, memory) == width { found(place.slot, value(Int(page), width)) }
                }
            }
        }
    }

    /// How many could be read, from the front.
    private func bytes(_ address: UInt64, _ into: UnsafeMutableRawBufferPointer, _ memory: any TargetMemory) throws(PointerCheckStop) -> Int {
        do throws(ReadFault) {
            return min(max(0, try memory.read(address, into: into)), into.count)
        } catch {
            if error == .targetGone { throw .targetGone }
            return 0
        }
    }

    private func value(_ at: Int, _ width: Int) -> UInt64 {
        switch width {
        case 8: UInt64(littleEndian: room.loadUnaligned(fromByteOffset: at, as: UInt64.self))
        case 4: UInt64(UInt32(littleEndian: room.loadUnaligned(fromByteOffset: at, as: UInt32.self)))
        default: UInt64(room[at])
        }
    }
}
