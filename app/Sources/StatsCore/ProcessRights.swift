// #3145: what one program may do: as whom it runs, its groups, its sandbox, how it is protected, and its entitlements.
// All of it is what the kernel says of the RUNNING program. No file is opened.

import Darwin
import Foundation

/// A user or a group.
public struct ProcessAccount: Sendable, Equatable {
    public let id: UInt32
    /// nil: this Mac has no name for it.
    public let name: String?
    public init(_ id: UInt32, _ name: String?) { (self.id, self.name) = (id, name) }
}

public struct ProcessWho: Sendable, Equatable {
    /// The kernel gives this many groups of a program and no more.
    public static let mostGroups = 16
    /// Who started it, and with whose rights it runs.
    public let realUser: ProcessAccount, user: ProcessAccount
    public let realGroup: ProcessAccount
    /// Each once; the first is the one it runs with.
    public let groups: [ProcessAccount]
    public let mayHaveMore: Bool

    public init(realUser: ProcessAccount, user: ProcessAccount, realGroup: ProcessAccount, groups: [ProcessAccount], mayHaveMore: Bool = false) {
        (self.realUser, self.user, self.realGroup, self.groups, self.mayHaveMore) = (realUser, user, realGroup, groups, mayHaveMore)
    }

    init(_ info: kinfo_proc, userName: (UInt32) -> String?, groupName: (UInt32) -> String?) {
        let now = info.kp_eproc.e_ucred, real = info.kp_eproc.e_pcred
        let count = max(0, min(Self.mostGroups, Int(now.cr_ngroups)))
        var seen = Set<UInt32>()
        let numbers = withUnsafeBytes(of: now.cr_groups) { Array($0.bindMemory(to: gid_t.self).prefix(count)) }.filter { seen.insert($0).inserted }
        let user = ProcessAccount(now.cr_uid, userName(now.cr_uid))
        self.init(realUser: real.p_ruid == now.cr_uid ? user : ProcessAccount(real.p_ruid, userName(real.p_ruid)), user: user,
                  realGroup: ProcessAccount(real.p_rgid, groupName(real.p_rgid)), groups: numbers.map { ProcessAccount($0, groupName($0)) },
                  mayHaveMore: count == Self.mostGroups)
    }

    static func read(_ pid: Int32) -> ProcessWho? {
        (try? ProcessDetailSource.kernelInfo(pid).get()).map { ProcessWho($0, userName: ProcessSource.liveUserName, groupName: liveGroupName) }
    }

    private static func liveGroupName(_ id: UInt32) -> String? {
        var entry = group()
        var found: UnsafeMutablePointer<group>?
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 65_536) { buffer in
            guard getgrgid_r(id, &entry, buffer.baseAddress, buffer.count, &found) == 0, let name = found?.pointee.gr_name else { return nil }
            return String(cString: name)
        }
    }
}

public struct ProcessEntitlement: Sendable, Equatable {
    public enum Value: Sendable, Equatable { case flag(Bool), list([String]), text(String) }
    public let key: String, value: Value
    public init(_ key: String, _ value: Value) { (self.key, self.value) = (key, value) }

    init(_ key: String, any value: Any) {
        self.key = key
        if let flag = Self.flag(value) {
            self.value = .flag(flag)
        } else if let list = value as? [Any] {
            self.value = .list(list.map(Self.text))
        } else {
            self.value = .text(Self.text(value))
        }
    }

    private static func flag(_ value: Any) -> Bool? {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() ? value as? Bool : nil
    }

    /// One inside another is written out: {name: a, b}.
    private static func text(_ value: Any) -> String {
        if let flag = flag(value) { return flag ? "On" : "Off" }
        return switch value {
        case let text as String: text
        case let number as NSNumber: number.stringValue
        case let list as [Any]: "[" + list.map(text).joined(separator: ", ") + "]"
        case let all as [String: Any]: "{" + all.sorted { $0.key < $1.key }.map { "\($0.key): \(text($0.value))" }.joined(separator: ", ") + "}"
        case let data as Data: "\(data.count) bytes"
        case let date as Date: date.formatted(.iso8601)
        default: "?"
        }
    }
}

/// Why nothing is known of its entitlements. To have none is something else: an empty list.
public enum ProcessEntitlementsFault: Sendable, Equatable {
    /// `missing`: this macOS does not have the call.
    case missing, refused
    /// The kernel's answer is not what it should be: its length, its mark, or the list in it.
    case unreadable
    /// The program has them only in the newer, packed form (DER).
    case packed
}

public enum ProcessEntitlements: Sendable, Equatable {
    case given([ProcessEntitlement]), not(ProcessEntitlementsFault)
    public var list: [ProcessEntitlement]? { if case .given(let list) = self { list } else { nil } }

    static let largest = 1 << 20, deepest = 64
    private static let head = 8, mark: UInt32 = 0xFADE_7171     // CSMAGIC_EMBEDDED_ENTITLEMENTS

    /// `ask` is csops for one program: which question, and where the answer goes; it gives back 0 or the error's number.
    /// With room for the first eight bytes only, the kernel says ERANGE and how long the whole is; for a program without
    /// entitlements it says 0 and leaves zeros (both seen on macOS 27).
    static func read(_ ask: (_ question: UInt32, _ room: UnsafeMutableRawBufferPointer) -> Int32) -> ProcessEntitlements {
        func word(_ bytes: [UInt8], _ at: Int) -> UInt32 { bytes[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
        /// The length that the kernel tells; 0: there is none. nil: refused.
        func length(_ question: UInt32) -> UInt32? {
            var first = [UInt8](repeating: 0, count: head)
            let error = first.withUnsafeMutableBytes { ask(question, $0) }
            return error == 0 || error == ERANGE ? word(first, 4) : nil
        }
        guard let long = length(7 /* CS_OPS_ENTITLEMENTS_BLOB */) else { return .not(.refused) }
        guard long > 0 else {
            return (length(16 /* CS_OPS_DER_ENTITLEMENTS_BLOB */) ?? 0) > UInt32(head) ? .not(.packed) : .given([])
        }
        guard long >= UInt32(head), long <= UInt32(largest) else { return .not(.unreadable) }
        var blob = [UInt8](repeating: 0, count: Int(long))
        guard blob.withUnsafeMutableBytes({ ask(7, $0) }) == 0 else { return .not(.refused) }
        guard word(blob, 0) == mark, word(blob, 4) == long else { return .not(.unreadable) }
        return parse(blob[head...]).map { .given($0) } ?? .not(.unreadable)
    }

    /// nil: this is no list of entitlements.
    static func parse(_ bytes: ArraySlice<UInt8>) -> [ProcessEntitlement]? {
        // The kernel's answer ends with a 0.
        let end = bytes.lastIndex { $0 > 0x20 }.map { $0 + 1 } ?? bytes.startIndex
        let text = bytes[..<end].drop { $0 <= 0x20 }
        guard !text.isEmpty else { return [] }
        // Only XML: the reader of property lists takes older forms too. And not too deep: on macOS 27 it refuses a text with some
        // hundred lists in each other, which an older one need not do, and `ProcessEntitlement.text` goes as deep as the lists.
        guard text.first == UInt8(ascii: "<"), isShallow(text),
              let all = (try? PropertyListSerialization.propertyList(from: Data(text), format: nil)) as? [String: Any] else { return nil }
        return all.sorted { $0.key < $1.key }.map { ProcessEntitlement($0.key, any: $0.value) }
    }

    /// Lists inside lists, no deeper than `deepest`.
    private static func isShallow(_ text: ArraySlice<UInt8>) -> Bool {
        var rest = text, depth = 0
        func starts(_ word: StaticString) -> Bool { rest.starts(with: UnsafeBufferPointer(start: word.utf8Start, count: word.utf8CodeUnitCount)) }
        while let open = rest.firstIndex(of: UInt8(ascii: "<")) {
            rest = rest[open...]
            if starts("<!--") || starts("<![CDATA[") {
                let last: [UInt8] = Array(starts("<!--") ? "-->".utf8 : "]]>".utf8)
                rest = rest.dropFirst(4)
                while !rest.isEmpty, !rest.starts(with: last) { rest = rest.dropFirst() }
                continue
            }
            guard let close = rest.firstIndex(of: UInt8(ascii: ">")) else { return true }      // it is broken, and the reader says so
            if starts("</array") || starts("</dict") {
                depth -= 1
            } else if starts("<array") || starts("<dict"), rest[close - 1] != UInt8(ascii: "/") {
                depth += 1
                if depth > deepest { return false }
            }
            rest = rest[(close + 1)...]
        }
        return true
    }
}

public struct ProcessRightsReading: Sendable, Equatable {
    /// nil: not told.
    public var who: ProcessWho?
    public var signing: ProcessAnswer<ProcessSigning>, isSandboxed: ProcessAnswer<Bool>
    public var entitlements: ProcessEntitlements

    public init(who: ProcessWho? = nil, signing: ProcessAnswer<ProcessSigning> = .refused, isSandboxed: ProcessAnswer<Bool> = .refused,
                entitlements: ProcessEntitlements = .not(.refused)) {
        (self.who, self.signing, self.isSandboxed, self.entitlements) = (who, signing, isSandboxed, entitlements)
    }

    static func read(_ pid: Int32, _ calls: LiveProcessFacts) -> ProcessRightsReading {
        let signing = calls.signing(pid)
        return ProcessRightsReading(who: ProcessWho.read(pid), signing: signing, isSandboxed: calls.isSandboxed(pid), entitlements: entitlements(pid, calls.csops, signing))
    }

    /// Without a signature there is nothing that could hold entitlements; the kernel answers with an error then.
    static func entitlements(_ pid: Int32, _ csops: LiveProcessFacts.CSOps?, _ signing: ProcessAnswer<ProcessSigning>) -> ProcessEntitlements {
        guard let csops else { return .not(.missing) }
        if signing.value?.isSigned == false { return .given([]) }
        return ProcessEntitlements.read { question, room in csops(pid, question, room.baseAddress, room.count) == 0 ? 0 : errno }
    }
}
