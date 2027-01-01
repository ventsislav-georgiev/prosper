import AppKit
import ProcessMemoryCore
import ProsperClipboard

/// #3461: bytes that a person typed, pasted or filled in, one behind the other, and what lay there when they did. Nothing of it is
/// written yet.
struct ByteTyped: Equatable, Sendable, SizesOnly {
    /// What became of a write.
    enum End: Equatable, Sendable, SizesOnly {
        case written
        /// Nothing was written, and it can be tried once more over these bytes.
        case again(over: [UInt8])
        case refused
        var sizes: String {
            switch self {
            case .written: "written"
            case .again(let now): "again over \(now.count) bytes"
            case .refused: "refused"
            }
        }
    }
    /// As many as the tool writes in one go.
    static let most = MemoryChange.longest

    let start: UInt64
    private(set) var bytes: [UInt8] = [], seen: [UInt8] = []
    /// The last byte has one typed digit; the other one is still that of the program.
    private(set) var isHalf = false
    var sizes: String { "\(bytes.count) bytes, seen \(seen.count)" }

    init(start: UInt64) { self.start = start }
    /// As many of both.
    init(start: UInt64, bytes: [UInt8], seen: [UInt8]) { (self.start, self.bytes, self.seen) = (start, bytes, seen) }

    /// nil: nothing is typed.
    var range: ClosedRange<UInt64>? { bytes.isEmpty ? nil : start...start + UInt64(bytes.count - 1) }
    /// Where the next digit or letter goes. nil: behind the last address.
    var next: UInt64? {
        let (end, over) = start.addingReportingOverflow(UInt64(isHalf ? bytes.count - 1 : bytes.count))
        return over ? nil : end
    }
    func has(_ address: UInt64) -> Bool { range?.contains(address) == true }

    mutating func add(_ byte: UInt8, over old: UInt8) {
        isHalf = false
        bytes.append(byte)
        seen.append(old)
    }
    /// 0 to 15; the first one is the higher half.
    mutating func add(digit: UInt8, over old: UInt8) {
        if isHalf, let last = bytes.popLast() {
            bytes.append(last & 0xF0 | digit)
            isHalf = false
        } else {
            add(digit << 4 | old & 0x0F, over: old)
            isHalf = true
        }
    }
    mutating func removeLast() {
        _ = (bytes.popLast(), seen.popLast())
        isHalf = false
    }
    func over(_ now: [UInt8]) -> ByteTyped { ByteTyped(start: start, bytes: bytes, seen: now) }

    /// "1F 20 7A", at most this many.
    static func text(_ bytes: [UInt8], most: Int = .max) -> String {
        bytes.prefix(most).map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16, uppercase: true) }.joined(separator: " ") + (bytes.count > most ? " \u{2026}" : "")
    }
}

/// #3461: more was pasted than is chosen.
struct ByteTooMany: Equatable, Sendable, SizesOnly {
    let bytes: [UInt8], start: UInt64, chosen: UInt64
    var sizes: String { "\(bytes.count) bytes over \(chosen)" }
}

/// #3461: typing over bytes. What is typed stands in the view with a frame until Return, or the caret put elsewhere in this view by
/// hand, writes it in one go. Nothing else writes it: other ways to another place, a split and the end of the view drop it, and it
/// waits while the keys are elsewhere. Only with `mayType`, which the window of the bytes sets; without it the view is for reading.
extension ByteViewModel {
    /// What the rows show: the bytes of the program, and over them what is typed.
    var shownBytes: SeenBytes {
        (going + [typed].compactMap { $0 }).reduce(seen) { $0.renewed(by: SeenBytes(start: $1.start, bytes: $1.bytes.map(Optional.some))) }
    }
    func isTyped(_ address: UInt64) -> Bool { typed?.has(address) == true || going.contains { $0.has(address) } }

    var typedWords: String? {
        if let typed, !typed.bytes.isEmpty { return "\(count(typed.bytes.count)) typed, not written yet. Return writes, Escape drops." }
        return going.isEmpty ? nil : "Writing\u{2026}"
    }
    func count(_ bytes: Int) -> String { bytes == 1 ? "1 byte" : "\(bytes.formatted(.number.locale(locale))) bytes" }

    // MARK: keys

    /// false: the key is not for typing.
    func typeIn(_ text: String) -> Bool {
        guard let mayType, !text.isEmpty, !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || (0xF700...0xF8FF).contains($0.value) }) else { return false }
        let digits = text.unicodeScalars.compactMap { one -> UInt8? in one.isASCII ? Character(one).hexDigitValue.flatMap(UInt8.init(exactly:)) : nil }
        if !isText, digits.count != text.unicodeScalars.count { return false }
        guard mayType() else { return true }
        problem = nil
        guard isText || way == .hex1 else {
            problem = "Digits can be typed while single bytes are shown in hex."
            return true
        }
        guard typed != nil || selection != nil else {
            problem = "Choose the byte to begin at."
            return true
        }
        var new = typed ?? ByteTyped(start: selection?.range.lowerBound ?? 0)
        if isText {
            guard let bytes = ByteCopy.bytes(text: text, code: code) else {
                problem = "\(code.title) has no such character."
                return true
            }
            for byte in bytes { guard let old = byteBelow(new) else { return true }; new.add(byte, over: old) }
        } else {
            for digit in digits { guard let old = byteBelow(new) else { return true }; new.add(digit: digit, over: old) }
        }
        take(new)
        return true
    }

    /// What lies where the next byte goes; nil, and why: none can go there.
    private func byteBelow(_ piece: ByteTyped) -> UInt8? {
        guard let at = piece.next, span.contains(at) else { problem = "Here the addresses end."; return nil }
        guard piece.bytes.count < ByteTyped.most else { problem = tooMany; return nil }
        guard !going.contains(where: { $0.has(at) }) else { problem = "The bytes before are still being written."; return nil }
        guard case .value(let byte) = seen[at] else {
            problem = "What lies at \(PlaceText.hex(at)) cannot be read, so it cannot be changed."
            return nil
        }
        return byte
    }
    private var tooMany: String { "At most \(count(ByteTyped.most)) can be changed at once." }

    /// The caret goes behind it.
    private func take(_ new: ByteTyped) {
        // What was pasted before it, and is still being read or asked about, does not come over it.
        putting?.cancel()
        (putting, question, typed) = (nil, nil, new)
        moveCaret(to: min(new.next ?? span.upperBound, span.upperBound))
    }

    /// Delete takes back the last digit or byte.
    func deleteTyped() -> Bool {
        guard var new = typed else { return false }
        problem = nil
        new.removeLast()
        if new.bytes.isEmpty { return dropTyped() }
        take(new)
        return true
    }

    /// Escape. false: there was nothing to drop.
    @discardableResult func dropTyped() -> Bool {
        guard typed != nil || question != nil || putting != nil else { return false }
        putting?.cancel()
        (putting, question) = (nil, nil)
        if let start = typed?.start {
            typed = nil
            moveCaret(to: start)
        }
        return true
    }

    /// #3545: the person is at work on bytes here: typed, pasted, asked about or on their way.
    var isBeingTyped: Bool { typed != nil || putting != nil || question != nil || !going.isEmpty }

    /// The view goes to another place, and not by the caret: nothing is written. The words for it; nil: nothing was typed.
    func letTypedGo() -> String? {
        putting?.cancel()
        let count = typed?.bytes.count ?? 0
        (putting, question, typed) = (nil, nil, nil)
        return count == 0 ? nil : "\(self.count(count)) typed \(count == 1 ? "was" : "were") not written."
    }

    /// Return, or the caret goes elsewhere: writes it. `stays`: after a no it is there to be tried again.
    func writeTyped(stays: Bool = false) {
        guard let piece = typed else { return }
        typed = nil
        guard !piece.bytes.isEmpty, let write else { return onChange() }
        going.append(piece)
        onChange()
        write(piece) { [weak self] end in
            guard let self else { return }
            going.removeAll { $0 == piece }
            if stays, typed == nil, !isEnded, case .again(let now) = end, now.count == piece.bytes.count { typed = piece.over(now) }
            onChange()
        }
    }

    /// The tool has written these.
    func wrote(_ bytes: [UInt8], at address: UInt64) { renew(SeenBytes(start: address, bytes: bytes.map(Optional.some))) }

    // MARK: paste and fill

    /// Neither writes what is typed, nor drops it.
    private func isStillTyped() -> Bool {
        if typed != nil { problem = "First write what is typed with Return, or drop it with Escape." }
        return typed != nil
    }

    /// Hex, or numbers as they are shown, or text: as the side of the caret has it.
    func paste() {
        guard let mayType, mayType(), selection != nil, !isStillTyped() else { return }
        guard let text = Pasteboard.general.string(forType: .string), !text.isEmpty else { return problem = "There is no text on the clipboard." }
        let bytes: [UInt8?]
        if isText {
            guard let all = ByteCopy.bytes(text: text, code: code) else { return problem = "\(code.title) does not have all of these characters." }
            bytes = all.map(Optional.some)
        } else {
            do throws(BytePasteFault) {
                bytes = way == .hex1 ? try ByteCopy.bytes(hex: text) : try ByteCopy.bytes(numbers: text, way: way, locale: locale)
            } catch {
                problem = switch error {
                case .empty: "There is no text on the clipboard."
                case .word(let number): "Word \(number.formatted(.number.locale(locale))) of the clipboard is not \(way.title)."
                case .tooLong: tooMany
                }
                return
            }
        }
        let known = bytes.compactMap { $0 }
        guard known.count == bytes.count else { return problem = "The clipboard has bytes that could not be read (??)." }
        put(known)
    }
    func fill(_ byte: UInt8) {
        guard let mayType, mayType(), let chosen = selection?.count, !isStillTyped() else { return }
        guard chosen <= UInt64(ByteTyped.most) else { return problem = tooMany }
        put([UInt8](repeating: byte, count: Int(chosen)))
    }

    /// Over the selection, and past its end only after a question.
    private func put(_ bytes: [UInt8]) {
        problem = nil
        guard let range = selection?.range else { return }
        guard bytes.count <= ByteTyped.most else { return problem = tooMany }
        let chosen = selection?.count ?? .max
        guard UInt64(bytes.count) <= chosen else { return question = ByteTooMany(bytes: bytes, start: range.lowerBound, chosen: chosen) }
        put(bytes, at: range.lowerBound)
    }
    func answer(_ isYes: Bool) {
        guard let asked = question else { return }
        question = nil
        if isYes { put(asked.bytes, at: asked.start) }
    }
    var questionWords: String? {
        question.map { "\(count($0.bytes.count)) are on the clipboard and \($0.chosen == 1 ? "1 is" : "\($0.chosen.formatted(.number.locale(locale))) are") selected. Paste past the selection?" }
    }

    /// What lies there now is read first where it is not all on screen.
    private func put(_ bytes: [UInt8], at start: UInt64) {
        guard !bytes.isEmpty, UInt64(bytes.count - 1) <= span.upperBound - min(start, span.upperBound) else { return problem = "It does not fit before the last address." }
        let range = start...start + UInt64(bytes.count - 1)
        guard !going.contains(where: { $0.range?.overlaps(range) == true }) else { return problem = "The bytes before are still being written." }
        if seen.covers(range) { return put(bytes, over: seen.over(range)) }
        // #3477: the person may be in another field by the time it is read; the keys stay there then.
        let source = source, isStillThere = watchKeys()
        putting?.cancel()
        putting = Task { [weak self] in
            let found = await Self.away { await source.read(range) }
            guard let self, !Task.isCancelled else { return }
            putting = nil
            guard let found else { return }      // the program ended: the next reading says so
            put(bytes, over: found.over(range), takesKeys: isStillThere())
        }
    }
    private func put(_ bytes: [UInt8], over old: SeenBytes, takesKeys: Bool = true) {
        let known = old.bytes.compactMap { $0 }
        guard known.count == bytes.count else { return problem = "Not all of these \(count(bytes.count)) can be read, so they cannot be changed." }
        take(ByteTyped(start: old.start, bytes: bytes, seen: known))
        if takesKeys { takeKeys() }
    }
}
