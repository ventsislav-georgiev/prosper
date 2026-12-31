import Foundation

/// From where the shared cache counts the names of its methods. No part of an image says it, but the running system uses it:
/// for a method of its own it gives the name, and at the method stands how far that is from the place looked for.
enum ImageSelectorBase {
    /// Nil when it is not certain. The same in each program that has the same cache at the same place.
    static let ours: UInt64? = {
        var count: UInt32 = 0
        guard let list = class_copyMethodList(NSObject.self, &count) else { return nil }
        defer { free(list) }
        let memory = ProgramOwnCache.OwnMemory()
        return certain((0..<Int(count)).compactMap { number in
            let method = UInt64(UInt(bitPattern: list[number]))
            // The short kind of method, which has this mark at its address.
            guard method & 3 == 1 else { return nil }
            var bytes = [UInt8](repeating: 0, count: 4)
            let got = bytes.withUnsafeMutableBytes { try? memory.read(method & ImageClassReader.places & ~3, into: $0) }
            guard got == 4, let far = bytes.image32(0) else { return nil }
            let name = UInt64(UInt(bitPattern: sel_getName(method_getName(list[number]))))
            return name &- UInt64(bitPattern: Int64(Int32(bitPattern: far)))
        })
    }()

    /// Methods that count from one place all lead back to it. Those a library outside of the cache added count from
    /// themselves and give a different number each.
    static func certain(_ found: [UInt64]) -> UInt64? {
        let often = Dictionary(found.map { ($0, 1) }, uniquingKeysWith: +).filter { $0.value >= 16 }
        return often.count == 1 ? often.first?.key : nil
    }
}
