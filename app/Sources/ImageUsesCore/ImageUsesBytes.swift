import Foundation
import ProcessMemoryCore

/// The bytes of a library by address, from its file or from memory; and what its load commands say that `ImageHead` leaves out.
struct ImageUsesBytes: Sendable {
    static let page: UInt64 = 16 << 10

    let source: any ImageSource
    let head: ImageHead
    /// Nil in memory.
    let part: ImagePart?

    /// Where offsets are counted from: the first byte of the library.
    var base: UInt64 { head.segments.first { $0.name == "__TEXT" }?.address ?? 0 }

    private func fill(_ offset: UInt64, _ room: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        do throws(ReadFault) { return min(max(try source.read(offset, into: room), 0), room.count) } catch {
            if error == .targetGone { throw error }
            return 0
        }
    }

    /// Nil when they are not all there. `count` has a limit where this is called.
    private func table(_ offset: UInt64, _ count: Int) throws(ReadFault) -> [UInt8]? {
        var result = [UInt8](repeating: 0, count: count), got = 0, gone = false
        result.withUnsafeMutableBytes {
            do throws(ReadFault) { got = try fill(offset, $0) } catch { gone = true }
        }
        if gone { throw .targetGone }
        return got == count ? result : nil
    }

    /// Always `count` bytes, noughts for a page that cannot be read; `isWhole` says that there was none. The range is inside
    /// of a segment.
    func at(_ address: UInt64, _ count: Int) throws(ReadFault) -> (bytes: [UInt8], isWhole: Bool) {
        var result = [UInt8](repeating: 0, count: count), want = count, from = address, isWhole = true, gone = false
        if let part {
            guard let spot = head.spot(of: address) else { return (result, false) }
            // Behind the bytes of the file a segment is empty.
            guard spot.offset < head.segments[spot.segment].fileSize else { return (result, true) }
            guard let place = head.placeInFile(of: address) else { return (result, false) }
            want = Int(min(UInt64(count), head.segments[spot.segment].fileSize - spot.offset))
            let (sum, isOver) = part.offset.addingReportingOverflow(place)
            guard !isOver, !sum.addingReportingOverflow(UInt64(want)).overflow else { return (result, false) }
            from = sum
        }
        result.withUnsafeMutableBytes { all in
            var done = 0
            do throws(ReadFault) {
                while done < want {
                    done += try fill(from + UInt64(done), UnsafeMutableRawBufferPointer(rebasing: all[done..<want]))
                    guard done < want else { break }
                    // Over the page that is not there.
                    isWhole = false
                    let here = from + UInt64(done), next = min(Int(Self.page - here % Self.page), want - done)
                    all[done..<done + next].initializeMemory(as: UInt8.self, repeating: 0)
                    done += next
                }
            } catch { gone = true }
        }
        if gone { throw .targetGone }
        return (result, isWhole)
    }

    /// Where the functions start that have places to go on at when something is thrown, in order, from the list the system uses
    /// for that. Nil when there is such a list and it cannot be read.
    func landings() throws(ReadFault) -> [UInt64]? {
        let sections = head.segments.flatMap(\.sections).filter { $0.size > 0 }
        guard let list = sections.first(where: { $0.name == "__unwind_info" }) else {
            return sections.contains { ["__eh_frame", "__gcc_except_tab", "__compact_unwind"].contains($0.name) } ? nil : []
        }
        guard list.size <= UInt64(ImageUsesLimit.table) else { return nil }
        let (bytes, isWhole) = try at(list.address, Int(list.size))
        // An index with rows of 12 bytes; the third number of the first and of the last say where the functions stand.
        guard isWhole, bytes.number32(0) == 1, let index = bytes.number32(20), let count = bytes.number32(24), count > 0,
              let from = bytes.number32(Int(index) + 8), let to = bytes.number32(Int(index) + (Int(count) - 1) * 12 + 8),
              from <= to, Int(to) <= bytes.count, (to - from) % 8 == 0 else { return nil }
        return stride(from: Int(from), to: Int(to), by: 8).compactMap { bytes.number32($0) }.sorted().map { base &+ UInt64($0) }
    }

    // MARK: Load commands

    struct Commands {
        /// The list of the pointers that are set at the start, in a new file.
        var chains: [UInt8]?
        var hasChains = false
        /// An older file has a list of another kind; then the pointers stand there as they are.
        var hasOldList = false
        /// Data among the code, in order.
        var data: [Range<UInt64>] = []
        var isDamaged = false
    }

    func commands() throws(ReadFault) -> Commands {
        var out = Commands()
        let start = part?.offset ?? base
        guard let first = try table(start, 32), let long = first.number32(20), let count = first.number32(16), long <= ImageUsesLimit.commands,
              let bytes = try table(start &+ 32, Int(long)) else {
            out.isDamaged = true
            return out
        }
        var at = 0
        for _ in 0..<count {
            guard let command = bytes.number32(at), let size = bytes.number32(at + 4), size >= 8, Int(size) <= bytes.count - at else { break }
            let offset = bytes.number32(at + 8), length = bytes.number32(at + 12)
            switch command {
            case 0x22, 0x8000_0022: out.hasOldList = true
            case 0x8000_0034 where size >= 16 && !out.hasChains:
                out.hasChains = true
                // In memory the pointers are set already, and their list is of no more use.
                guard part != nil, let offset, let length else { break }
                out.chains = length <= ImageUsesLimit.table ? try listed(offset, length) : nil
            case 0x29 where size >= 16:
                guard let offset, let length, length > 0 else { break }
                guard length <= ImageUsesLimit.table, let list = try listed(offset, length) else {
                    out.isDamaged = true
                    break
                }
                for row in 0..<list.count / 8 {
                    guard let from = list.number32(row * 8), let long = list.number32(row * 8 + 4) else { break }
                    let place = base &+ UInt64(from)
                    if long & 0xFFFF > 0, place < .max - 0xFFFF { out.data.append(place..<place + UInt64(long & 0xFFFF)) }
                }
                out.data.sort { $0.lowerBound < $1.lowerBound }
            default: break
            }
            at += Int(size)
        }
        return out
    }

    /// A table that a command names by its place in the file. In memory it is in the segment with all tables.
    private func listed(_ offset: UInt32, _ length: UInt32) throws(ReadFault) -> [UInt8]? {
        if let part {
            guard UInt64(offset) + UInt64(length) <= part.size, part.offset < .max - UInt64(offset) else { return nil }
            return try table(part.offset + UInt64(offset), Int(length))
        }
        guard let tables = head.segments.first(where: { $0.name == "__LINKEDIT" }), UInt64(offset) >= tables.fileOffset,
              UInt64(offset) - tables.fileOffset + UInt64(length) <= tables.size else { return nil }
        return try table(tables.address + (UInt64(offset) - tables.fileOffset), Int(length))
    }
}

extension [UInt8] {
    func number16(_ at: Int) -> UInt16? {
        guard at >= 0, count >= 2, at <= count - 2 else { return nil }
        return UInt16(self[at]) | UInt16(self[at + 1]) << 8
    }

    func number32(_ at: Int) -> UInt32? {
        guard at >= 0, count >= 4, at <= count - 4 else { return nil }
        return withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
    }

    func number64(_ at: Int) -> UInt64? {
        guard at >= 0, count >= 8, at <= count - 8 else { return nil }
        return withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt64.self)) }
    }
}
