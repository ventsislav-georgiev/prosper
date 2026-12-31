import Foundation
import ProcessMemoryCore

/// A result as bytes that can be kept: a head of 80 bytes, then the tables, then a sum over all. It holds places and the names
/// of imports, never a text. The lowest byte of a number comes first.
extension ImageUses {
    static let mark: UInt64 = 0x3153_4553_5547_4D49                    // IMGUSES1
    static let version: UInt32 = 2
    static let headSize = 80

    private static func processorNumber(_ processor: ImageProcessor) -> UInt32 {
        switch processor {
        case .arm64: 1
        case .arm64e: 2
        case .x86_64: 3
        case .other: 0
        }
    }

    public func kept() throws(ImageUsesFault) -> Data {
        guard let buildID else { throw .noBuildID }
        let letters = names.map { Data($0.utf8) }
        var out = Data()
        func add<T: FixedWidthInteger>(_ number: T) { withUnsafeBytes(of: number.littleEndian) { out.append(contentsOf: $0) } }
        add(Self.mark)
        add(Self.version)
        add(Self.processorNumber(processor))
        withUnsafeBytes(of: buildID.uuid) { out.append(contentsOf: $0) }
        for number in [layout.total, gaps.rawValue, UInt32(shortestText), 0] { add(number) }
        // Each under its limit, so under 2^32.
        for number in [rows.count, texts.count, slots.count, starts.count, names.count, letters.reduce(0) { $0 + $1.count }, 0, 0] { add(UInt32(number)) }
        rows.withUnsafeBytes { out.append(contentsOf: $0) }
        texts.withUnsafeBytes { out.append(contentsOf: $0) }
        slots.withUnsafeBytes { out.append(contentsOf: $0) }
        starts.withUnsafeBytes { out.append(contentsOf: $0) }
        for name in letters { add(UInt32(name.count)) }
        for name in letters { out.append(name) }
        add(Self.sum(out))
        return out
    }

    /// The build id a kept result is for, to look for one without reading it.
    public static func buildID(ofKept data: Data) -> UUID? {
        guard data.count >= headSize else { return nil }
        let head = [UInt8](data.prefix(headSize))
        guard head.number64(0) == mark, head.number32(8) == version else { return nil }
        return head[16..<32].withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// `head` is that of the library as it is now, in a file or in memory. Nothing the bytes say is used before it was looked at.
    public init(kept data: Data, for head: ImageHead) throws(ImageUsesFault) {
        guard data.count >= Self.headSize + 8 else { throw .notKept }
        let first = [UInt8](data.prefix(Self.headSize))
        guard first.number64(0) == Self.mark else { throw .notKept }
        guard first.number32(8) == Self.version else { throw .otherVersion }
        guard let own = head.buildID else { throw .noBuildID }
        guard Self.buildID(ofKept: data) == own, first.number32(12) == Self.processorNumber(head.processor) else { throw .otherLibrary }
        let layout = try ImageUsesLayout(head)
        let numbers = (0..<12).map { first.number32(32 + $0 * 4) ?? 0 }
        guard numbers[0] == layout.total else { throw .otherLibrary }
        let gaps = ImageUsesGaps(rawValue: numbers[1]), counts = numbers[4..<10].map(Int.init)
        let (rowCount, textCount, slotCount, startCount, nameCount, letterCount) = (counts[0], counts[1], counts[2], counts[3], counts[4], counts[5])
        guard rowCount <= ImageUsesSettings.mostReferences, textCount <= ImageUsesSettings.mostTexts, slotCount <= ImageUsesSettings.mostReferences,
              startCount <= ImageUsesLimit.starts, nameCount <= ImageUsesLimit.imports, letterCount <= 2 * ImageUsesLimit.nameBytes else { throw .overLimit }
        // Counts under 2^27, twelve bytes at most for each.
        guard data.count == Self.headSize + rowCount * 12 + textCount * 12 + slotCount * 8 + startCount * 4 + nameCount * 4 + letterCount + 8,
              [UInt8](data.suffix(8)).number64(0) == Self.sum(data.dropLast(8)) else { throw .damaged }
        var at = data.startIndex + Self.headSize
        func table<T: BitwiseCopyable>(_ nothing: T, _ count: Int) -> [T] {
            var result = [T](repeating: nothing, count: count)
            let end = at + count * MemoryLayout<T>.stride
            _ = result.withUnsafeMutableBytes { data.copyBytes(to: $0, from: at..<end) }
            at = end
            return result
        }
        var finds = ImageUsesFinds(gaps: gaps)
        finds.rows = table(ImageUseRow(user: 0, target: 0, kind: 0), rowCount)
        finds.texts = table(ImageTextRow(place: 0, length: 0, coding: 0), textCount)
        finds.slots = table(ImageSlotRow(place: 0, name: 0), slotCount)
        let starts = table(UInt32(0), startCount), lengths = table(UInt32(0), nameCount)
        // The sum only finds an accident: who changes the file can make a new one. So each number is looked at too.
        let total = layout.total
        guard numbers[2] >= 1, numbers[2] <= 1_024, numbers[3] == 0, numbers[10] == 0, numbers[11] == 0,
              gaps.isSubset(of: ImageUsesGaps(ImageUsesGaps.all)),
              Self.fits(finds.rows, { $0.user < total && $0.target < total && $0.kind < 5 }, { $0.user <= $1.user }),
              Self.fits(finds.texts, { $0.place < total && $0.length > 0 && $0.length <= total - $0.place && $0.coding < 3 }, { $0.place < $1.place }),
              Self.fits(finds.slots, { $0.place < total && $0.name < UInt32(nameCount) }, { $0.place <= $1.place }),
              Self.fits(starts, { $0 < total }, { $0 < $1 }),
              lengths.allSatisfy({ $0 <= UInt32(3 * ImageUsesLimit.name) }), lengths.reduce(0, { $0 + Int($1) }) == letterCount else { throw .damaged }
        var names: [String] = []
        names.reserveCapacity(nameCount)
        for length in lengths {
            names.append(String(decoding: data[at..<at + Int(length)], as: UTF8.self))
            at += Int(length)
        }
        self.init(head, layout, finds, names: names, starts: starts, ImageUsesSettings(shortestText: Int(numbers[2])))
    }

    private static func fits<T>(_ all: [T], _ isRight: (T) -> Bool, _ isInOrder: (T, T) -> Bool) -> Bool {
        all.withUnsafeBufferPointer { all in
            for index in 0..<all.count {
                guard isRight(all[index]), index == 0 || isInOrder(all[index - 1], all[index]) else { return false }
            }
            return true
        }
    }

    /// Each word changes all that comes after it.
    static func sum(_ data: Data) -> UInt64 {
        data.withUnsafeBytes { raw in
            var value: UInt64 = 0xCBF2_9CE4_8422_2325 ^ UInt64(raw.count), at = 0
            while at + 8 <= raw.count {
                value = (value ^ UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt64.self))) &* 0x100_0000_01B3
                value ^= value >> 29
                at += 8
            }
            while at < raw.count {
                value = (value ^ UInt64(raw[at])) &* 0x100_0000_01B3
                at += 1
            }
            return value
        }
    }
}
