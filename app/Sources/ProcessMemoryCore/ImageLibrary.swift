import Foundation

/// #3505: a library that a file asks for, as one of its load commands writes it. Nothing is opened by its name.
public struct ImageLibrary: Equatable, Sendable, PointerMapPrivate {
    public struct Way: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        /// The file also runs without it.
        public static let optional = Way(rawValue: 1)
        /// Who asks for this file gets its names too.
        public static let passedOn = Way(rawValue: 2)
        /// It asks for this file as well.
        public static let mutual = Way(rawValue: 4)
        /// Only when it is first used.
        public static let late = Way(rawValue: 8)
    }
    /// A stranger's text; empty when it could not be read.
    public let name: String
    /// The version the file was made with, and the lowest it takes.
    public let wanted: ImageVersion, lowest: ImageVersion
    public let way: Way

    /// How its command says it. Nil: the command is for no library that is asked for.
    static func way(_ command: UInt32) -> Way? {
        switch command {
        case 0xC: []
        case 0x8000_0018: .optional
        case 0x8000_001F: .passedOn
        case 0x8000_0023: .mutual
        case 0x20: .late
        default: nil
        }
    }

    /// The command's newer form has more than one way at once; its marker stands where the older one has a time.
    static let marker: UInt32 = 0x1A74_1800
}

/// #3505: what the head of a file says, in plain words.
extension ImageWords {
    public static func kind(_ kind: ImageKind) -> String {
        switch kind {
        case .object: "Object file"
        case .program: "Program"
        case .core: "Memory of a crashed program"
        case .library: "Library"
        case .linker: "Loader of programs"
        case .bundle: "Plug-in"
        case .libraryStub: "Library without its code"
        case .debugFile: "File for a debugger"
        case .kernelExtension: "Kernel extension"
        case .other(let number): "Kind \(number)"
        }
    }

    public static func platform(_ platform: ImagePlatform) -> String {
        let name = switch platform.number {
        case 1: "macOS"
        case 2: "iOS"
        case 3: "tvOS"
        case 4: "watchOS"
        case 5: "bridgeOS"
        case 6: "Mac Catalyst"
        case 7: "iOS Simulator"
        case 8: "tvOS Simulator"
        case 9: "watchOS Simulator"
        case 10: "DriverKit"
        case 11: "visionOS"
        case 12: "visionOS Simulator"
        default: "Platform \(platform.number)"
        }
        return "\(name) \(platform.lowest) or later"
    }

    /// Only those a person can use.
    public static func flags(_ head: ImageHead) -> [String] {
        func has(_ flag: UInt32) -> Bool { head.flags & flag != 0 }
        return [
            has(0x20_0000) ? "May lie anywhere." : nil,
            has(0x80) ? "Asks for its libraries by name." : nil,
            has(0x100_0000) && !has(0x2_0000) ? "Stack and heap cannot run code." : nil,
            head.isInSharedCache ? "In the system\u{2019}s shared cache." : nil,
        ].compactMap { $0 }
    }

    public static func way(_ way: ImageLibrary.Way) -> [String] {
        [(ImageLibrary.Way.optional, "optional"), (.passedOn, "passed on to others"), (.mutual, "asks for this file too"), (.late, "loaded late")]
            .filter { way.contains($0.0) }.map(\.1)
    }

    /// What a section holds, by its type and marks. Nil: they do not say it.
    public static func holds(_ section: ImageSection) -> String? {
        switch section.flags & 0xFF {
        case 1, 0xC: "Zeroes"
        case 2: "Texts"
        case 3: "Numbers of 4 bytes"
        case 4: "Numbers of 8 bytes"
        case 0xE: "Numbers of 16 bytes"
        case 5: "Pointers to texts"
        case 6: "Pointers to imports"
        case 7, 0x10: "Pointers to imports, set late"
        case 8: "Code: jumps to imports"
        case 9: "Pointers to functions run first"
        case 0xA: "Pointers to functions run last"
        case 0xD: "Functions put in place of others"
        case 0x11: "Values of each thread"
        case 0x12: "Zeroes of each thread"
        case 0x13: "Variables of each thread"
        case 0x14: "Pointers to variables of threads"
        case 0x15: "Functions run for each thread"
        case 0x16: "Offsets of functions run first"
        default: section.isCode ? "Code" : section.flags & 0x200_0000 != 0 ? "Notes for a debugger" : nil
        }
    }
}

extension ImageSection {
    /// It has no bytes in the file: all begin as nought.
    public var isZeroes: Bool { [1, 0xC, 0x12].contains(flags & 0xFF) }
}
