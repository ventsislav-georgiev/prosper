// #3132: the variables that one program was started with. They hold passwords: whoever has these values neither keeps, nor
// logs, nor prints them.

import Darwin
import Foundation

public struct ProcessVariable: Sendable, Equatable {
    /// What stands before the first "=" after the first character: "=C:" is a name too.
    public let name: String
    /// nil: a line without "=".
    public let value: String?
    public init(_ name: String, _ value: String?) { (self.name, self.value) = (name, value) }
}

/// Says only how many there are, also in a log, a crash text or a failed assertion.
public struct ProcessEnvironmentReading: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// As the kernel gives them. The same name can be there twice.
    public let variables: [ProcessVariable]
    /// The kernel's answer ended inside a variable. That one is left out: half a value could be half a password.
    public let isCut: Bool
    public init(_ variables: [ProcessVariable] = [], isCut: Bool = false) { (self.variables, self.isCut) = (variables, isCut) }

    public var description: String { "\(variables.count) variables" + (isCut ? ", cut" : "") }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }

    /// Behind the variables the kernel writes texts of its own for the program's start, in the same shape and without a mark
    /// between. Some are secret: a pointer's key, the stack's guard.
    static let apples: Set<String> = ["ptr_munge", "main_stack", "executable_file", "dyld_file", "executable_cdhash", "executable_boothash", "th_port",
                                      "security_config", "stack_guard", "malloc_entropy", "executable_path", "arm64e_abi", "pfz", "dyld_flags",
                                      "subsystem_root_path", "has_hardened_heap", "dyld_hw_tpro", "dyld_hw_tpro_pagers", "HasSecTransition"]
    /// A started program wipes `stack_guard` and `malloc_entropy`: more zeros than this in a row are no empty variables.
    static let mostEmpty = 32

    /// `bytes` from the end of the last argument. The kernel does not say where the variables end.
    /// shortcut: a program that has a variable named as one of `apples` shows none from that one on.
    static func parse(_ bytes: UnsafeRawBufferPointer.SubSequence) -> ProcessEnvironmentReading {
        var all: [ProcessVariable] = [], at = bytes.startIndex, empty = 0
        while at < bytes.endIndex {
            guard let end = bytes[at...].firstIndex(of: 0) else { return ProcessEnvironmentReading(all, isCut: true) }
            defer { at = end + 1 }
            guard end > at else {
                empty += 1
                if empty > mostEmpty { break }
                continue
            }
            empty = 0
            let equals = bytes[(at + 1)..<end].firstIndex(of: UInt8(ascii: "="))
            let name = String(decoding: bytes[at..<(equals ?? end)], as: UTF8.self)
            if equals != nil, apples.contains(name) { break }
            all.append(ProcessVariable(name, equals.map { String(decoding: bytes[($0 + 1)..<end], as: UTF8.self) }))
        }
        return ProcessEnvironmentReading(all)
    }

    /// The whole answer of KERN_PROCARGS2. nil: this is not such an answer.
    static func parse(whole bytes: UnsafeRawBufferPointer) -> ProcessEnvironmentReading? {
        guard let (arguments, end) = ProcessArguments.split(bytes) else { return nil }
        return arguments.isCut || end >= bytes.count ? ProcessEnvironmentReading(isCut: arguments.isCut) : parse(bytes[end...])
    }

    /// What macOS gives each program of this login: what it gave this one, when launchd started it. nil: something else did,
    /// so nothing is known. No program is run to find it.
    @Sendable static func liveLogin() -> [String: String]? {
        guard getppid() == 1 else { return nil }
        return ProcessInfo.processInfo.environment.filter { !["XPC_SERVICE_NAME", "__CFBundleIdentifier"].contains($0.key) }     // its own
    }
}

// MARK: - The one value that names a session

/// #3197: what a program says about the dch session it was started in: its variable DCH_SESSION and no other. A program can
/// say anything there, so this is a label and never a proof. No other variable is copied, kept or given out.
public enum ProcessSessionLabel {
    static let key = Array("DCH_SESSION=".utf8), longest = 64

    /// nil: none, one that is no session's name, or macOS does not tell. The kernel's answer is wiped.
    @Sendable public static func read(_ pid: Int32) -> String? { ProcessDetailSource.liveStart(pid, parse) }

    /// Looks through the answer of KERN_PROCARGS2 where it lies. Exactly as many texts as it has arguments are passed over
    /// first: an argument may look like the variable.
    static func parse(_ bytes: UnsafeRawBufferPointer) -> String? {
        let head = MemoryLayout<Int32>.size
        guard bytes.count > head else { return nil }
        let count = bytes.loadUnaligned(as: Int32.self)
        guard count >= 0, let pathEnd = bytes[head...].firstIndex(of: 0) else { return nil }
        // Zeros up to a multiple of 8 from the path's start, as in ProcessArguments.split.
        var at = head + (pathEnd - head + 8) / 8 * 8, left = count
        while at < bytes.count {
            guard let end = bytes[at...].firstIndex(of: 0) else { return nil }   // cut short
            let text = bytes[at..<end]
            at = end + 1
            if left > 0 { left -= 1; continue }
            guard text.starts(with: key) else { continue }
            let value = text.dropFirst(key.count)
            guard (1...longest).contains(value.count), value.allSatisfy(isAllowed) else { return nil }
            return String(decoding: value, as: UTF8.self)
        }
        return nil
    }

    private static func isAllowed(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"): true
        default: false
        }
    }
}
