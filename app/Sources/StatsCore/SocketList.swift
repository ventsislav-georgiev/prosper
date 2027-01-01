// #3650: the TCP connections of all users as the root helper gives them: of each one the kernel's own records, whole, as
// net.inet.tcp.pcblist_n has them. That list is not in the SDK. What stands where was measured on macOS 27.3.1 with pairs of a
// process' own (a plain user gets those of the asking process): IPv4, IPv6, link-local, listening, 10,000 bytes one way and
// 3,000 back. SocketListTests does it again with each run.
//
// Every byte may be wrong: a connection with anything out of its place is left out and counted, and nothing is read past an
// end. Another macOS may change a record: then its length is another one, and all are left out.

import Darwin
import Foundation

/// One connection, or a socket that waits for one. Whose it is, is only a number here.
struct SocketRecord: Sendable, Equatable {
    /// Another one for each socket, as long as the Mac runs.
    let generation: UInt64
    /// The program that used it last, and the user it was made for.
    let pid: Int32, userID: UInt32
    let socket: ProcessSocket
    /// Bytes since it began. `received`: nil: more than 4 GB, and then only how it grows is known.
    let received: UInt64?, sent: UInt64
    /// The same modulo 2^32: two of them that are less than 4 GB apart give what came in between.
    let receivedLow: UInt32
}

struct SocketList: Sendable, Equatable {
    var all: [SocketRecord] = []
    /// Left out: cut, of an unknown kind or length, twice there, or with a number that cannot be.
    var wrong = 0

    /// The kinds of the records with their lengths. 2 and 4 are its buffers, of which nothing is used.
    private enum Kind: UInt32, CaseIterable {
        case owner = 1, receiving = 2, sending = 4, traffic = 8, ends = 16, tcp = 32
        var length: Int {
            switch self {
            case .owner, .ends: 104
            case .receiving, .sending: 32
            case .traffic: 136
            case .tcp: 204
            }
        }
    }

    init(_ entries: [Data]) {
        var seen: Set<UInt64> = []
        all.reserveCapacity(entries.count)
        for entry in entries {
            guard let one = Self.decoded([UInt8](entry)), seen.insert(one.generation).inserted else {
                wrong += 1
                continue
            }
            all.append(one)
        }
    }

    /// Made of single bytes, so nothing has to stand at a multiple of its size. The caller has looked at the length.
    private static func number(_ bytes: ArraySlice<UInt8>, _ at: Int, _ size: Int) -> UInt64 {
        bytes.dropFirst(at).prefix(size).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// Each record begins with its length and its kind, 4 bytes each, and the next one stands at a multiple of 8.
    private static func decoded(_ entry: [UInt8]) -> SocketRecord? {
        guard !entry.isEmpty, entry.count % 8 == 0 else { return nil }
        var parts: [Kind: ArraySlice<UInt8>] = [:], at = 0
        while at < entry.count {
            // At least 8 bytes are left: both `at` and the count are multiples of 8.
            guard let kind = Kind(rawValue: UInt32(number(entry[at...], 4, 4))), number(entry[at...], 0, 4) == UInt64(kind.length),
                  kind.length <= entry.count - at, parts[kind] == nil, at > 0 || kind == .ends else { return nil }
            parts[kind] = entry[at..<at + kind.length]
            at += (kind.length + 7) / 8 * 8
        }
        guard let ends = parts[.ends], let owner = parts[.owner], let traffic = parts[.traffic], let tcp = parts[.tcp] else { return nil }

        let generation = number(owner, 76, 8), versions = number(ends, 44, 1)
        guard generation != 0, let pid = Int32(exactly: number(owner, 68, 4)), number(owner, 36, 4) == UInt64(IPPROTO_TCP), (1...3).contains(versions & 3),
              let state = Int32(exactly: number(tcp, 36, 4)), (TSI_S_CLOSED...TSI_S_TIME_WAIT).contains(state) else { return nil }

        // Both bits: an IPv6 socket that takes IPv4 too.
        let isIPv4 = versions & 3 == 1
        func end(_ address: Int, _ port: Int) -> (ProcessSocket.Address?, isFour: Bool) {
            var six = in6_addr()
            withUnsafeMutableBytes(of: &six) { $0.copyBytes(from: ends.dropFirst(address).prefix(16)) }
            let found = ProcessSocket.host(six, isIPv4: isIPv4), port = UInt16(truncatingIfNeeded: number(ends, port, 2)).byteSwapped
            return (found.isAny && port == 0 ? nil : .init(host: found.text, port: port, isAny: found.isAny, zone: found.zone), found.isFour)
        }
        let far = end(48, 16), near = end(64, 18)
        var socket = ProcessSocket(family: near.isFour || far.isFour ? .ipv4 : .ipv6, kind: .tcp, state: .init(tcp: state), local: near.0, remote: far.0)
        (socket.tcp, socket.generation, socket.connectionID) = (.init(state), generation, number(ends, 28, 8))

        // Four kinds of network traffic: packets in, bytes in, packets out, bytes out.
        var counted: UInt64 = 0, sent: UInt64 = 0
        for group in 0..<4 {
            let (into, isIntoOver) = counted.addingReportingOverflow(number(traffic, 16 + group * 32, 8))
            let (out, isOutOver) = sent.addingReportingOverflow(number(traffic, 32 + group * 32, 8))
            guard !isIntoOver, !isOutOver else { return nil }
            (counted, sent) = (into, out)
        }
        // The bytes in are counted twice there, once with the heads of the packets (6,052 for 3,000). So they only say that fewer than
        // 4 GB came; how many is the way from the first number of the other end to the next one that is expected from it. Both the
        // beginning and the end of a connection take one number, and are no bytes.
        let way = UInt32(truncatingIfNeeded: number(tcp, 80, 4)) &- UInt32(truncatingIfNeeded: number(tcp, 76, 4))
        let hasEnded = [TSI_S__CLOSE_WAIT, TSI_S_CLOSING, TSI_S_LAST_ACK, TSI_S_TIME_WAIT].contains(state)
        let isSmall = counted <= UInt64(UInt32.max), marks: UInt32 = hasEnded ? 2 : 1
        let low = isSmall && way < marks ? 0 : way &- marks
        return SocketRecord(generation: generation, pid: pid, userID: UInt32(truncatingIfNeeded: number(owner, 64, 4)), socket: socket,
                            received: isSmall ? UInt64(low) : nil, sent: sent, receivedLow: low)
    }
}
