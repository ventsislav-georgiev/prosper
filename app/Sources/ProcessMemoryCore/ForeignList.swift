import Foundation

public struct ForeignListLimits: Equatable, Sendable {
    /// Of the whole file.
    public var bytes = 50_000_000
    /// Rows, groups too. Our own list may take fewer; it says so itself when they are handed to it.
    public var rows = 100_000
    /// Rows one inside the other.
    public var depth = 64
    /// Parts of the XML, whatever they are.
    public var parts = 4_000_000
    /// Of one part.
    public var attributes = 64
    /// Bytes of one text that is kept.
    public var text = KeptFrame.notesLimit
    /// Steps of one pointer.
    public var steps = 64
    /// Parts one inside the other: two for each row, and room for what a row holds.
    var nesting: Int { 16 + 2 * max(0, min(depth, 100)) }

    public init() {}
}

/// Why a list of another program was not read. Carries nothing of its text.
public struct ForeignListFault: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        /// No XML: something else, or a protected or packed list. Neither is unpacked.
        case notReadable
        /// XML of something else.
        case notAList
        case encoding
        /// It has a document type, or a sign with a name of its own.
        case declares
        case damaged, twice, afterEnd
        case tooLarge(limit: Int)
        case nested(limit: Int)
        case tooManyParts(limit: Int)
        case tooManyAttributes(limit: Int)
        case tooLong(limit: Int)
        case tooManyRows(limit: Int)
        case tooDeep(limit: Int)
    }

    /// 1 for the first; nil when it is about all of the file.
    public let line: Int?
    public let reason: Reason
}

/// What a row's value is in the other program.
public enum ForeignKind: Equatable, Sendable {
    case group
    case number(ValueType)
    case text(length: Int?, isWide: Bool, isEnded: Bool, hasCodePage: Bool)
    case bytes(length: Int?)
    case bits(start: Int?, length: Int?)
    /// The address of something else.
    case address
    /// Made by a script; only its name.
    case custom(String)
    case every, grouped, script, unknown
}

/// Where a row's value lies. What the file says instead of an address or a step is not kept: it could be script.
public enum ForeignPlace: Equatable, Sendable {
    /// A group or a script has none.
    case none
    case missing
    case holdsScript
    case at(KeptPlace)
    /// From the base to the value; the last step gives the value's own address.
    case pointer(KeptPlace, steps: [PlaceDistance])
}

/// Why a row comes without a value of its own, or what has to be looked at in one that has it.
public enum ForeignMark: String, CaseIterable, Sendable {
    /// Of a row in our own file.
    static let field = "marks"

    case holdsScript, noAddress, pointer
    case text, bytes, bits, address, custom, every, grouped, script, unknown
    /// #3495: the row has its bits, but nobody has proven from which end the other program counts the first one.
    case whichBits

    /// About the address and not about the type.
    public var isAboutPlace: Bool { self == .holdsScript || self == .noAddress || self == .pointer }
}

public struct ForeignRow: Equatable, Sendable {
    /// 0 for the topmost.
    public let depth: Int
    public internal(set) var name = ""
    public internal(set) var kind = ForeignKind.unknown
    public internal(set) var place = ForeignPlace.none
    /// Red, green, blue, one byte each. Nil: none that is a colour of its own.
    public internal(set) var rgb: UInt32?
    public internal(set) var show = KeptShow.usual
    public internal(set) var choices: [KeptChoice] = []
    /// #3508: what it does to the rows below it.
    public internal(set) var below: KeptBelow = []

    public var marks: [ForeignMark] {
        let place: ForeignMark? = switch self.place {
        case .none, .at: nil
        case .missing: .noAddress
        case .holdsScript: .holdsScript
        case .pointer(_, let steps): KeptPath(steps) == nil ? .pointer : nil
        }
        let kind: ForeignMark? = switch self.kind {
        case .group, .number: nil
        case .text: ownKind == nil ? .text : nil
        case .bytes: ownKind == nil ? .bytes : nil
        case .bits: ownKind == nil ? .bits : ownPlace == nil ? nil : .whichBits
        case .address: .address
        case .custom: .custom
        case .every: .every
        case .grouped: .grouped
        case .script: .script
        case .unknown: .unknown
        }
        return [place, kind].compactMap(\.self)
    }

    /// Nil for what our list cannot hold: also a text in signs of one country, or without a length.
    private var ownKind: KeptKind? {
        switch kind {
        case .number(let type): return .number(type)
        case .text(let length?, let isWide, let isEnded, hasCodePage: false):
            // Their length counts signs, of two bytes each in a wide text. NOT PROVEN with a file of that program.
            let (bytes, isOver) = length.multipliedReportingOverflow(by: isWide ? 2 : 1)
            guard !isOver else { return nil }
            return KeptLength(bytes).map { .text(isWide ? .utf16 : .utf8, $0, isEnded: isEnded) }
        case .bytes(let length?): return KeptLength(length).map { .bytes($0) }
        // Their first bit counts from the lowest one, as ours. NOT PROVEN with a file of that program, so the row says it (`whichBits`).
        case .bits(let start?, let length?): return KeptBits(first: start, count: length).map { .bits($0) }
        default: return nil
        }
    }

    private var ownPlace: (KeptPlace, KeptPath?)? {
        switch place {
        case .at(let place): (place, nil)
        case .pointer(let base, let steps): KeptPath(steps).map { (base, $0) }
        case .none, .missing, .holdsScript: nil
        }
    }

    /// The row for our own list. One that our list cannot hold comes with its name and colour only, and its marks as a field
    /// that also goes into our own file.
    var content: KeptContent {
        var row = KeptContent(name: name, data: nil, color: rgb.flatMap(ForeignColor.nearest))
        if let kind = ownKind, let (place, path) = ownPlace {
            row.data = KeptData(place: place, kind: kind, show: show, choices: choices, path: path)
        }
        row.below = below
        if !marks.isEmpty { row.extra.fields[ForeignMark.field] = .array(marks.map { .text($0.rawValue) }) }
        return row
    }
}

extension KeptContent {
    /// #3495: the bits came from a list of another program and nobody has said yet that they are the right ones. It stands with the
    /// other marks of the row, so our file carries it, and older readers keep it as a field they do not know.
    public internal(set) var asksWhichBits: Bool {
        get {
            guard case .bits? = data?.kind, case .array(let marks)? = extra.fields[ForeignMark.field] else { return false }
            return marks.contains(.text(ForeignMark.whichBits.rawValue))
        }
        set {
            var marks: [KeptJSON] = []
            if case .array(let now)? = extra.fields[ForeignMark.field] { marks = now } else if !newValue { return }
            marks.removeAll { $0 == .text(ForeignMark.whichBits.rawValue) }
            if newValue { marks.append(.text(ForeignMark.whichBits.rawValue)) }
            extra.fields[ForeignMark.field] = marks.isEmpty ? nil : .array(marks)
        }
    }
}

/// Text to look at. Nothing here can run it.
public struct ForeignText: Equatable, Sendable {
    /// Of the row it belongs to, in `rows`; nil when it belongs to the whole list.
    public let row: Int?
    public let title: String
    public let text: String
}

/// Keys that did something in the other program. Words to look at; no key does anything.
public struct ForeignKeys: Equatable, Sendable {
    /// In `rows`.
    public let row: Int
    public let keys: [String]
    public let title: String
}

/// What a list can hold beside its rows and what is not taken over.
public enum ForeignPart: String, CaseIterable, Sendable {
    case script, tableScript, form, file, signature, code, ownName, structure, comment
    case keys, sound, savedValue, option, choice
}

/// What the reader has counted, for the question before the rows are taken over.
public struct ForeignSummary: Equatable, Sendable {
    public static let namesLimit = 20

    public struct Unknown: Equatable, Sendable {
        public let name: String
        public internal(set) var count: Int
    }

    /// All, groups too.
    public internal(set) var rows = 0
    public internal(set) var groups = 0
    /// Those that come with an address and a type.
    public internal(set) var whole = 0
    /// How many rows have each mark; a row can have two.
    public internal(set) var marks: [ForeignMark: Int] = [:]
    public internal(set) var parts: [ForeignPart: Int] = [:]
    /// In the order of the file, `namesLimit` at most.
    public internal(set) var unknown: [Unknown] = []
    /// Unknown parts with still other names.
    public internal(set) var moreUnknown = 0
    /// The file says it is of a later version than this reader was made for.
    public internal(set) var isNewer = false

    public var pointers: Int { marks[.pointer] ?? 0 }

    mutating func add(_ part: ForeignPart, _ count: Int = 1) {
        if count > 0 { parts[part, default: 0] += count }
    }

    mutating func add(unknown name: String) {
        if let at = unknown.firstIndex(where: { $0.name == name }) {
            unknown[at].count += 1
        } else if unknown.count < Self.namesLimit {
            unknown.append(Unknown(name: name, count: 1))
        } else {
            moreUnknown += 1
        }
    }
}

/// #3399: a list of another program, read once to be taken into an own one. A plain value: it knows no program, looks nothing up,
/// runs nothing and cannot be written. No row is held and no key does anything; there is no place here to say so.
public struct ForeignList: Equatable, Sendable {
    /// With the rows inside of others, in the order of the file.
    public internal(set) var rows: [ForeignRow] = []
    public internal(set) var notes = ""
    public internal(set) var scripts: [ForeignText] = []
    public internal(set) var keys: [ForeignKeys] = []
    public internal(set) var summary = ForeignSummary()

    init() {}

    /// All or nothing.
    public init(reading bytes: [UInt8], limits: ForeignListLimits = ForeignListLimits()) throws(ForeignListFault) {
        self = try ForeignListReader.read(bytes, limits: limits)
    }

    /// What `KeptList` opens and merges.
    ///
    /// - Parameter chosen: numbers in `rows`; each comes with the rows above it, but not with those inside of it, and the notes
    ///   stay behind. Nil: all rows and the notes.
    /// - Parameter notes: what comes in place of the notes; nil: they come as the file has them.
    /// - Parameter scripts: text for the end of the notes, only to look at.
    public func file(taking chosen: Set<Int>? = nil, notes: String? = nil, scripts: String = "") -> KeptFile {
        var file = KeptFile(KeptList())
        guard let chosen else {
            file.lines = rows.map { KeptLine(depth: $0.depth, content: $0.content) }
            file.frame.notes = KeptFrame.joined(notes ?? self.notes, scripts)
            return file
        }
        // From the end: a row above another one is the first that stands less far to the right.
        var lines: [KeptLine] = [], needed = 0
        for at in rows.indices.reversed() where chosen.contains(at) || rows[at].depth < needed {
            needed = rows[at].depth
            lines.append(KeptLine(depth: needed, content: rows[at].content))
        }
        file.lines = lines.reversed()
        file.frame.notes = scripts
        return file
    }
}
