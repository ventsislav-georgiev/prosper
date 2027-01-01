import CryptoKit
import Foundation
import ProcessMemoryCore

/// #3497: what a person chose for a search for ways, as typed. Any text can stand in it; `read` says what is wrong, at its field.
struct ProcessLabPathsForm: Codable, Equatable {
    enum Field: Hashable { case depth, largest, each, starts, step, known, difference, lowest, highest, most }

    var depth = 5, largest = "800", each = "3", step = 8
    var inProgram = true, inOwn = true, inApple = false, goesBack = false, stopsAtStart = true
    /// What the offsets of a way end with, in the order one follows it: "+10, -8".
    var known = "", difference = "0"
    /// Addresses the start lies between. Empty: anywhere.
    var lowest = "", highest = ""
    var most = "1000000"
    /// Of the value where a way leads, a ValueType.
    var type = ValueType.int32.rawValue
    var showsMore = false

    var valueType: ValueType { ValueType(rawValue: type) ?? .int32 }

    /// What the settings keep: nothing that is an address or an offset of the program.
    var kept: ProcessLabPathsForm {
        var new = self
        (new.known, new.lowest, new.highest) = ("", "", "")
        return new
    }

    struct Read: Equatable {
        var settings = PointerSearchSettings(), wrong: [Field: String] = [:]
    }

    /// Each fault once, at its field. Offsets and addresses are in hex, "#" before a decimal number, as everywhere in the lab.
    func read(_ locale: Locale) -> Read {
        var read = Read()
        func number(_ text: String, _ field: Field, empty: UInt64? = nil) -> UInt64? {
            if text.allSatisfy(\.isWhitespace), let empty { return empty }
            switch Self.number(text, locale) {
            case .success(let number): return number
            case .failure(let why):
                read.wrong[field] = why.words
                return nil
            }
        }
        func count(_ text: String, _ field: Field, _ otherwise: String) -> Int? {
            // #3625: the sign that the locale writes, only where it parts thousands: "1.5" is not 15.
            let own = 1_000_000.formatted(.number.locale(locale)).first { !$0.isNumber }.map { String($0) } ?? ",", parts = text.trimmingCharacters(in: .whitespaces).components(separatedBy: own)
            let isParted = parts.count > 1 && (1...3).contains(parts[0].count) && parts.dropFirst().allSatisfy { $0.count == 3 }
            let digits = (isParted ? parts.joined() : text).filter { !$0.isWhitespace && $0 != "," }
            if digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits) { return number }
            read.wrong[field] = otherwise
            return nil
        }
        (read.settings.depth, read.settings.step, read.settings.negativeOffsets, read.settings.stopsAtStart) = (depth, step, goesBack, stopsAtStart)
        (read.settings.startsInProgram, read.settings.startsInOwnLibraries, read.settings.startsInAppleLibraries) = (inProgram, inOwn, inApple)
        if let found = number(largest, .largest) { read.settings.largestOffset = found }
        if each.allSatisfy(\.isWhitespace) { read.settings.offsetsPerStep = nil } else if let found = count(each, .each, "Type a number, or nothing for all offsets.") { read.settings.offsetsPerStep = found }
        if let found = number(difference, .difference, empty: 0) { read.settings.lastOffsetDifference = found }
        if let found = number(lowest, .lowest, empty: 0) { read.settings.lowestStart = found }
        if let found = number(highest, .highest, empty: .max) { read.settings.highestStart = found }
        if let found = count(most, .most, "Type how many ways are enough.") { read.settings.mostPaths = found }
        for part in known.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            let isBack = part.first == "-" || part.first == "\u{2212}"
            guard let found = number(String(isBack || part.first == "+" ? part.dropFirst() : part), .known) else { break }
            guard let offset = Int64(exactly: found) else {
                read.wrong[.known] = PointerSearchWords.fault(.lastOffset)
                break
            }
            read.settings.lastOffsets.append(isBack ? -offset : offset)
        }
        for fault in read.settings.faults {
            let field = Self.field(fault)
            if read.wrong[field] == nil { read.wrong[field] = PointerSearchWords.fault(fault) }
        }
        if read.wrong[.most] == nil, read.settings.mostPaths > MemoryPathsWish.mostPaths {
            read.wrong[.most] = "At most \(MemoryPathsWish.mostPaths.formatted(.number.locale(locale))) ways can be found."
        }
        return read
    }

    private struct Wrong: Error { let words: String }
    private static func number(_ text: String, _ locale: Locale) -> Result<UInt64, Wrong> {
        do throws(PlaceRefusal) {
            let place = try PlaceReader(libraries: nil, hasParent: false).read(text).place
            guard case .number = place.base else { return .failure(Wrong(words: noNumber)) }        // "program"
            switch place.workedOut(in: nil, parent: nil) {
            case .at(let number): return .success(number)
            case .nowhere(let fault): return .failure(Wrong(words: PlaceWords.fault(fault)))
            }
        } catch {
            // Any other word is read as the name of a library, and there are none here.
            return .failure(Wrong(words: error.reason == .unknownName ? noNumber : PlaceWords.refusal(error.reason, locale: locale)))
        }
    }
    private static let noNumber = "Type a number in hex, or # and a decimal number."

    private static func field(_ fault: PointerSearchFault) -> Field {
        switch fault {
        case .depth, .newer, .unreadable, .foreignBranch: .depth
        case .largestOffset: .largest
        case .offsetsPerStep: .each
        case .step: .step
        case .noStart: .starts
        case .tooManyLastOffsets, .lastOffset, .lastOffsetOffStep: .known
        case .lastOffsetDifference: .difference
        case .startRange: .lowest
        case .mostPaths: .most
        }
    }
}

/// Where the choices are kept, for each program. Its name and path are not in there: only a sum over them, to find them again.
struct ProcessLabPathsMemory {
    var load: () -> [Data] = { [] }, save: ([Data]) -> Void = { _ in }
    static let most = 50, mostBytes = 4096

    private struct Entry: Codable { let program: String, form: ProcessLabPathsForm }

    static func key(_ program: ProcessLabChoice) -> String {
        SHA256.hash(data: Data((program.bundleID ?? program.path).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private var entries: [Entry] { load().prefix(Self.most).filter { $0.count <= Self.mostBytes }.compactMap { try? JSONDecoder().decode(Entry.self, from: $0) } }

    func form(_ program: ProcessLabChoice) -> ProcessLabPathsForm? {
        let key = Self.key(program)
        return entries.first { $0.program == key }?.form.kept
    }
    /// The newest first; the oldest go.
    func keep(_ form: ProcessLabPathsForm, _ program: ProcessLabChoice) {
        let key = Self.key(program)
        save(([Entry(program: key, form: form.kept)] + entries.filter { $0.program != key }).prefix(Self.most).compactMap { try? JSONEncoder().encode($0) })
    }
}
