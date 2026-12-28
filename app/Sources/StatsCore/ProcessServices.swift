// #3135: what a port is usually for, from the Mac's own list (/etc/services). Nobody on the network is asked: getservbyport
// would ask a directory server on a Mac that belongs to one (#3160).

import Foundation

/// The file is read once, when the first name is asked for. Never ask on the main thread.
public final class ProcessServices: @unchecked Sendable {       // `names` only under the lock
    public static let live = ProcessServices {
        guard let file = FileHandle(forReadingAtPath: "/etc/services") else { return nil }
        defer { try? file.close() }
        return try? file.read(upToCount: largest)
    }
    /// From here on macOS gives a port to whoever asks for any; the list has no names for them.
    static let free: UInt16 = 49_152
    /// The Mac's own has 0.7 MB.
    static let largest = 4 << 20, longestName = 64

    struct Port: Hashable { let number: UInt16, isUDP: Bool }
    private let read: @Sendable () -> Data?
    private let lock = NSLock()
    private var names: [Port: String]?

    public init(_ read: @escaping @Sendable () -> Data?) { self.read = read }

    /// nil: the list has none.
    public func name(_ port: UInt16, isUDP: Bool) -> String? {
        guard port > 0, port < Self.free else { return nil }
        return lock.withLock {
            let all = names ?? read().map(Self.names) ?? [:]
            names = all
            return all[Port(number: port, isUDP: isUDP)]
        }
    }

    /// Lines of "name 80/tcp other names # remark". Of two for one port the first counts; any other line is passed over.
    static func names(_ text: Data) -> [Port: String] {
        var all: [Port: String] = [:]
        for line in [UInt8](text.prefix(largest)).split(separator: UInt8(ascii: "\n")) {
            let words = line.prefix { $0 != UInt8(ascii: "#") }.split(maxSplits: 2) { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
            guard words.count >= 2, words[0].count <= longestName, let slash = words[1].firstIndex(of: UInt8(ascii: "/")),
                  let number = number(words[1][..<slash]) else { continue }
            let kind = words[1][(slash + 1)...]
            let isUDP = kind.elementsEqual("udp".utf8)
            guard isUDP || kind.elementsEqual("tcp".utf8) else { continue }
            let port = Port(number: number, isUDP: isUDP)
            if all[port] == nil { all[port] = String(decoding: words[0], as: UTF8.self) }
        }
        return all
    }

    /// 1 to 65535, in digits alone.
    private static func number(_ text: ArraySlice<UInt8>) -> UInt16? {
        guard (1...5).contains(text.count), text.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        let value = text.reduce(0) { $0 * 10 + Int($1 - 0x30) }         // five digits at most
        return value > 0 ? UInt16(exactly: value) : nil
    }
}
