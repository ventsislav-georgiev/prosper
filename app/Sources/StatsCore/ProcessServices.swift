// #3135: what a port is usually for, from the Mac's own list (/etc/services). Nobody on the network is asked.

import Darwin
import Foundation

public final class ProcessServices: @unchecked Sendable {
    /// getservbyport answers in one place for the whole program, so all of Prosper asks here and nowhere else.
    public static let live = ProcessServices { port, isUDP in
        getservbyport(Int32(port.bigEndian), isUDP ? "udp" : "tcp").map { String(cString: $0.pointee.s_name) }
    }
    /// From here on macOS gives a port to whoever asks for any; the list has no names for them.
    static let free: UInt16 = 49_152

    private struct Port: Hashable { let number: UInt16, isUDP: Bool }
    private let ask: @Sendable (_ port: UInt16, _ isUDP: Bool) -> String?, most: Int
    /// Held during a question too: the next one would write over its answer.
    private let lock = NSLock()
    /// Also what has no name: a question reads the whole file (measured: 2.4 ms).
    private var kept: [Port: String?] = [:]

    public init(most: Int = 4_096, _ ask: @escaping @Sendable (_ port: UInt16, _ isUDP: Bool) -> String?) { (self.most, self.ask) = (most, ask) }

    /// nil: the list has none.
    public func name(_ port: UInt16, isUDP: Bool) -> String? {
        guard port > 0, port < Self.free else { return nil }
        let one = Port(number: port, isUDP: isUDP)
        return lock.withLock {
            if let known = kept[one] { return known }
            let name = ask(port, isUDP)
            if kept.count >= most { kept.removeAll(keepingCapacity: true) }
            kept.updateValue(name, forKey: one)
            return name
        }
    }

    var count: Int { lock.withLock { kept.count } }
}
