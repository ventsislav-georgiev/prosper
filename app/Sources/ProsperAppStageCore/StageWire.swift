import Darwin
import Foundation

/// #3061: what Prosper and its helper ProsperAppStage say to each other, over one socket pair made at the start. A frame
/// is 4 bytes of length (big endian, of what follows), 1 byte of version, 1 byte of kind and the kind's own bytes.
package enum StageMessage: Equatable, Sendable {
    /// The helper's first word, once it has proven Prosper. Whatever Prosper says before it is refused.
    case ask
    /// Prosper to the helper, once asked and once it has proven the helper: make the display, with this serial number.
    case hello(serial: UInt32)
    case ready(StageReady)
    case stop
    case stopped
    /// The reason, in words for a person.
    case failed(String)

    /// Still counts from a process that is gone. Anything else tells of something that went with it.
    var isLastWord: Bool {
        switch self {
        case .failed, .stopped: true
        case .ask, .hello, .ready, .stop: false
        }
    }
}

package struct StageReady: Equatable, Sendable {
    package let display: UInt32, width: UInt32, height: UInt32
    package init(display: UInt32, width: UInt32, height: UInt32) { (self.display, self.width, self.height) = (display, width, height) }
}

package enum StageWire {
    /// 2: the helper asks first (#3068).
    package static let version: UInt8 = 2
    /// The longest frame, without its 4 bytes of length.
    package static let longest = 1024
    /// The longest reason, in bytes of UTF-8.
    package static let longestReason = 500

    package static func frame(_ message: StageMessage) -> [UInt8] {
        var body: [UInt8] = [version]
        switch message {
        case .hello(let serial): body.append(1); body += bytes(serial)
        case .ready(let r): body.append(2); body += bytes(r.display) + bytes(r.width) + bytes(r.height)
        case .stop: body.append(3)
        case .stopped: body.append(4)
        case .failed(let reason): body.append(5); body += cut(reason)
        case .ask: body.append(6)
        }
        return bytes(UInt32(body.count)) + body
    }

    fileprivate static func number(_ bytes: ArraySlice<UInt8>) -> UInt32 { bytes.reduce(0) { $0 << 8 | UInt32($1) } }
    private static func bytes(_ n: UInt32) -> [UInt8] { withUnsafeBytes(of: n.bigEndian) { Array($0) } }

    /// Whole characters only, so a cut reason stays valid text.
    private static func cut(_ reason: String) -> [UInt8] {
        var out: [UInt8] = []
        for character in reason {
            let next = Array(String(character).utf8)
            guard out.count + next.count <= longestReason else { break }
            out += next
        }
        return out
    }
}

/// Takes any bytes in any pieces. After the first problem it stays broken: there is no way to find the next frame.
package struct StageDecoder: Sendable {
    package enum Problem: Error, Equatable, Sendable { case length, version, kind, payload }
    private var kept: [UInt8] = []
    private var problem: Problem?
    /// Set by StageProven.hand: every other message is left out.
    var onlyLastWords = false

    package init() {}

    /// Nothing is kept, not even a part of a frame.
    package var isEmpty: Bool { kept.isEmpty }

    package mutating func push(_ bytes: [UInt8]) {
        if problem == nil { kept += bytes }
    }

    /// The next whole message, nil while its bytes are not all there.
    package mutating func next() throws(Problem) -> StageMessage? {
        if let problem { throw problem }
        do throws(Problem) {
            while let message = try read() {
                if !onlyLastWords || message.isLastWord { return message }
            }
            return nil
        } catch {
            problem = error
            kept = []
            throw error
        }
    }

    private mutating func read() throws(Problem) -> StageMessage? {
        guard kept.count >= 4 else { return nil }
        let said = StageWire.number(kept[0..<4])
        guard said >= 2, said <= UInt32(StageWire.longest) else { throw .length }
        let length = Int(said)   // 2 to 1024 by the line above
        guard kept.count - 4 >= length else { return nil }
        let body = Array(kept[4..<(4 + length)])
        kept.removeFirst(4 + length)
        guard body[0] == StageWire.version else { throw .version }
        let rest = body[2...]
        func number(_ i: Int) -> UInt32 { StageWire.number(rest.dropFirst(i * 4).prefix(4)) }
        func size(_ n: Int) throws(Problem) { guard rest.count == n else { throw .payload } }
        switch body[1] {
        case 1: try size(4); return .hello(serial: number(0))
        case 2: try size(12); return .ready(StageReady(display: number(0), width: number(1), height: number(2)))
        case 3: try size(0); return .stop
        case 4: try size(0); return .stopped
        case 5:
            guard rest.count <= StageWire.longestReason, let reason = String(bytes: rest, encoding: .utf8) else { throw .payload }
            return .failed(reason)
        case 6: try size(0); return .ask
        default: throw .kind
        }
    }
}

/// The socket pair. No file, no port, no name: only the two who hold an end can speak.
package enum StagePipe {
    /// The helper's end is this file number in the helper.
    package static let helperEnd: Int32 = 3

    package static func pair() -> (prosper: Int32, helper: Int32)? {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { return nil }
        ends.forEach(prepare)
        return (ends[0], ends[1])
    }

    /// Not passed on to a child, and a write to a closed other end is an error, never a signal.
    package static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Never waits: a frame that does not fit at once counts as a broken pipe (each side sends a few small frames only).
    package static func send(_ message: StageMessage, to fd: Int32) -> Bool {
        let bytes = StageWire.frame(message)
        return Darwin.send(fd, bytes, bytes.count, MSG_DONTWAIT) == bytes.count
    }

    /// Something lies in the pipe; it stays there. A pipe that cannot be read counts as one that holds something.
    package static func holdsBytes(_ fd: Int32) -> Bool {
        let n = peek(fd)
        return n > 0 || (n < 0 && errno != EAGAIN)
    }

    /// The other end is closed and everything it said was read. Waits a moment for that: a process that ends has no token
    /// any more shortly before its files are closed (measured: one in four).
    package static func isAtEnd(_ fd: Int32, within milliseconds: Int32 = 200) -> Bool {
        var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        _ = poll(&wait, 1, milliseconds)
        return peek(fd) == 0
    }

    private static func peek(_ fd: Int32) -> Int {
        var one: UInt8 = 0
        return recv(fd, &one, 1, MSG_PEEK | MSG_DONTWAIT)
    }

    package enum Got: Equatable { case bytes([UInt8]), nothing, end }

    package static func receive(_ fd: Int32) -> Got {
        var chunk = [UInt8](repeating: 0, count: 2048)
        let n = recv(fd, &chunk, chunk.count, MSG_DONTWAIT)
        if n > 0 { return .bytes(Array(chunk.prefix(n))) }
        return n < 0 && (errno == EAGAIN || errno == EINTR) ? .nothing : .end
    }
}
