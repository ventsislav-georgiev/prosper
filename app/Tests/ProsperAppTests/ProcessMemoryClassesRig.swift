import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3424: classes, categories and their methods as they lie in a program's memory, made byte by byte.
struct ClassMaker {
    enum Form: CaseIterable { case plain, near, shared }
    /// Not used yet; used, with the system's own record; used, with a further record behind it.
    enum Use: CaseIterable { case no, once, further }

    /// Code offsets from the start of the image.
    typealias Methods = [(name: String, code: UInt64)]

    static let room: UInt64 = 0x1000          // of the data segment before our own
    var slide: UInt64 = ImageRig.slide
    var cpu = ImageMaker.arm
    /// Put on each pointer, as a processor that signs them does.
    var sign: UInt64 = 0
    private(set) var bytes: [UInt8] = []
    var classes: [UInt64] = [], categories: [UInt64] = []
    /// The second list is one of classes too, which are read early.
    var isEarly = false
    var dataSize: UInt64 = 0x10_0000
    /// Instead of the number of classes.
    var listed: UInt64?

    var start: UInt64 { ImageMaker.data + Self.room + slide }
    /// From where shared names count: no place of anything.
    var selectors: UInt64 { start - 0x4_0000 }

    private func raw<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    private func far(_ to: UInt64, _ from: UInt64) -> [UInt8] { raw(Int32(truncatingIfNeeded: Int64(bitPattern: to &- from))) }
    private func pointer(_ to: UInt64) -> [UInt8] { raw(to == 0 ? 0 : to | sign) }

    mutating func place(_ new: [UInt8]) -> UInt64 {
        while bytes.count % 8 != 0 { bytes.append(0) }
        defer { bytes += new }
        return start + UInt64(bytes.count)
    }

    mutating func text(_ text: String) -> UInt64 { place(Array(text.utf8) + [0]) }

    mutating func put(_ value: UInt64, at address: UInt64) {
        let at = Int(address - start)
        bytes.replaceSubrange(at..<at + 8, with: raw(value))
    }

    mutating func put32(_ value: UInt32, at address: UInt64) {
        let at = Int(address - start)
        bytes.replaceSubrange(at..<at + 4, with: raw(value))
    }

    /// Nought when there are none.
    mutating func list(_ methods: Methods, _ form: Form) -> UInt64 {
        guard !methods.isEmpty else { return 0 }
        let image = ImageMaker.base + slide, names = methods.map { text($0.name) }
        let slots = form == .near ? names.map { place(pointer($0)) } : names, types = text("v16@0:8")
        let word: UInt32 = form == .plain ? 24 : form == .near ? 0x8000_000C : 0xE000_000C
        let at = place(raw(word | (form == .plain ? 3 : 0)) + raw(UInt32(methods.count)))
        for (number, one) in methods.enumerated() {
            let here = at + 8 + UInt64(number) * (form == .plain ? 24 : 12)
            switch form {
            case .plain: bytes += pointer(names[number]) + pointer(types) + pointer(image + one.code)
            case .near: bytes += far(slots[number], here) + far(types, here + 4) + far(image + one.code, here + 8)
            case .shared: bytes += far(names[number], selectors) + far(types, here + 4) + far(image + one.code, here + 8)
            }
        }
        return at
    }

    /// Lists of several libraries, joined; what a class then has in place of its own list.
    mutating func joined(_ lists: [UInt64]) -> UInt64 {
        let at = place(raw(UInt32(8)) + raw(UInt32(lists.count)))
        for (number, list) in lists.enumerated() {
            bytes += raw(UInt64(bitPattern: Int64(bitPattern: list &- (at + 8 + UInt64(number) * 8)) << 16) | UInt64(number + 1))
        }
        return at | 1
    }

    /// A class or metaclass whose methods stand at `list`.
    mutating func half(_ name: UInt64, isMeta: Bool, list: UInt64, isa: UInt64, use: Use) -> UInt64 {
        let part = place(raw(UInt32(isMeta ? 1 : 0)) + raw(UInt32(8)) + raw(UInt32(8)) + raw(UInt32(0)) + pointer(0) + pointer(name)
            + pointer(list) + [UInt8](repeating: 0, count: 32))
        var data = part
        if use != .no {
            let next = use == .once ? part : place(pointer(part) + [UInt8](repeating: 0, count: 24))
            data = place(raw(UInt32(0x8008_0000)) + raw(UInt32(0)) + pointer(use == .once ? next : next | 1) + [UInt8](repeating: 0, count: 16))
        }
        // The first word has marks around the address, and that of the data has some below.
        return place(raw(isa == 0 ? 0 : isa | 1 | 0x0100_0000_0000_0000) + pointer(0) + [UInt8](repeating: 0, count: 16)
            + raw(data | 2 | sign | (use == .no ? 0 : 1 << 63)))
    }

    @discardableResult
    mutating func type(_ name: String, _ own: Methods = [], _ others: Methods = [], form: Form = .plain, use: Use = .no) -> UInt64 {
        let list = list(own, form)
        return type(name, list: list, others, form: form, use: use)
    }

    @discardableResult
    mutating func type(_ name: String, list: UInt64, _ others: Methods = [], form: Form = .plain, use: Use = .no) -> UInt64 {
        let letters = text(name), other = self.list(others, form)
        let meta = half(letters, isMeta: true, list: other, isa: 0, use: use)
        classes.append(half(letters, isMeta: false, list: list, isa: meta, use: use))
        return classes.last ?? 0
    }

    /// The list of its own methods.
    @discardableResult
    mutating func category(_ name: String, of type: UInt64, _ own: Methods = [], _ others: Methods = [], form: Form = .plain) -> UInt64 {
        let letters = text(name), first = list(own, form), second = list(others, form)
        categories.append(place(pointer(letters) + pointer(type) + pointer(first) + pointer(second) + [UInt8](repeating: 0, count: 24)))
        return first
    }

    // MARK: The image

    /// What the classes lead to, and the list of them behind it.
    var inside: [UInt8] { bytes + [UInt8](repeating: 0, count: (8 - bytes.count % 8) % 8) }
    var whole: [UInt8] { inside + classes.flatMap { raw($0) } }

    /// An `ImageMaker`'s file, two of whose sections become the lists.
    var patch: @Sendable ([UInt8]) -> [UInt8] {
        let listAt = start - slide + UInt64((bytes.count + 7) / 8 * 8), count = listed ?? UInt64(classes.count)
        let (categories, dataSize, isEarly) = (categories, dataSize, isEarly)
        return { file in
            var file = file
            func field(_ text: String) -> [UInt8] { Array(text.utf8) + [UInt8](repeating: 0, count: 16 - text.utf8.count) }
            func put(_ value: UInt64, _ at: Int) { file.replaceSubrange(at..<at + 8, with: withUnsafeBytes(of: value.littleEndian) { Array($0) }) }
            if let at = file.firstRange(of: field("__DATA"))?.lowerBound { put(dataSize, at + 24) }
            if let at = file.firstRange(of: field("__data") + field("__DATA"))?.lowerBound {
                file.replaceSubrange(at..<at + 16, with: field("__objc_classlist"))
                put(listAt, at + 32)
                put(count * 8, at + 40)
            }
            if !categories.isEmpty, let at = file.firstRange(of: field("__const") + field("__TEXT"))?.lowerBound {
                file.replaceSubrange(at..<at + 16, with: field(isEarly ? "__objc_nlclslist" : "__objc_catlist"))
                put(UInt64(categories.count) * 8, at + 40)
                for (number, one) in categories.enumerated() { put(one, 0x640 + number * 8) }
            }
            return file
        }
    }

    func file() -> [UInt8] {
        var maker = ImageMaker()
        maker.cpu = cpu
        return patch(maker.build())
    }

    /// `own`: in place of what the classes lead to; the list of them stays, unless it is in it too.
    func memory(_ own: [UInt8]? = nil) -> FakeTarget {
        let file = file()
        let target = FakeTarget([
            (ImageMaker.base + slide, Array(file.prefix(ImageMaker.textSize))),
            (ImageMaker.data + slide, Array(file.dropFirst(ImageMaker.textSize).prefix(ImageMaker.dataSize))),
            (start, own ?? whole),
            (start + UInt64(inside.count), classes.flatMap { raw($0) }),
        ])
        target.isShort = true
        return target
    }

    func head() throws -> ImageHead { try ImageHead(memory: ImageMemory(memory()), at: ImageMaker.base + slide) }

    func read(shared: Bool = true) throws -> ImageClasses {
        try ImageClasses(head(), from: ImageMemory(memory()), selectors: shared ? selectors : nil)
    }

    /// Code offset and name.
    func rows(_ found: ImageClasses) -> [String] {
        found.entries.enumerated().map { "\(String($1.address &- slide &- ImageMaker.base, radix: 16)) \(found.name($0) ?? "?")" }
    }

    /// For a made-up program.
    func module(_ path: String, id: UInt8, isMain: Bool = false, isCached: Bool = false) -> NamesRig.Module {
        NamesRig.Module(path: path, slide: slide, isMain: isMain, id: id, isCached: isCached, damage: patch, extra: [(start, whole)])
    }
}
