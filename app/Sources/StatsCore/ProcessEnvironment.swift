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
