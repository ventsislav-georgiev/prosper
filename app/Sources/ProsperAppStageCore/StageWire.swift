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
    /// #3062: Prosper asks; the answer carries the same number.
    case request(UInt32, StageRequest)
    case answer(UInt32, StageAnswer)
    case news(StageNews)

    /// Still counts from a process that is gone. Anything else tells of something that went with it.
    var isLastWord: Bool {
        switch self {
        case .failed, .stopped, .news(.left), .news(.openedLate), .news(.away(true)): true
        case .ask, .hello, .ready, .stop, .request, .answer, .news: false
        }
    }
}

package struct StageReady: Equatable, Sendable {
    package let display: UInt32, width: UInt32, height: UInt32
    package init(display: UInt32, width: UInt32, height: UInt32) { (self.display, self.width, self.height) = (display, width, height) }
}

package enum StageWire {
    /// 2: the helper asks first (#3068). 3: programs and their windows (#3062). 4: clicks and keys (#3107).
    /// 5: an app that opens late (#3112). 6: an app that takes the front (#3110).
    /// 7: the Mac is locked or its screen is off (#3108). 8: why a key is not typed (#3114). 9: an app that is silent (#3121).
    /// 10: a picture of a window (#3109). 11: the person takes over (#3243).
    package static let version: UInt8 = 11
    /// The longest frame but one with a picture, without its 4 bytes of length. The longest text (4,041 bytes with all around it), two of the
    /// longest paths (2,057) or the longest list of windows (2,128) fit.
    package static let longest = 4096
    /// #3109: the longest with a picture. Only an answer that is awaited may have it (StageDecoder.awaitPicture).
    package static let longestPicture = 16 * 1024 * 1024
    /// The bytes before the picture itself, with the length; behind it is one more, the mark (StageOutbox).
    package static let pictureHead = 19
    /// The most bytes of the picture itself.
    package static let mostPicture = longestPicture + 4 - pictureHead - 1
    /// macOS takes no longer path: PATH_MAX is 1024 with the zero at its end.
    package static let longestPath = 1023
    /// The most windows in one answer; StageAnswer.windows says how many more there are.
    package static let mostWindows = 64
    /// The most requests that wait for an answer (StageClient); a take over goes beside them (#3243).
    package static let mostOpen = 8
    /// What each end of the pipe holds unread: more than eight of the longest frames. The 8 KB of macOS would be less.
    package static let room: Int32 = 65_536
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
        case .request(let number, let request): body.append(7); body += bytes(number) + self.request(request)
        case .answer(let number, .picture(let p)):
            body.append(10)
            body += bytes(number) + bytes(UInt32(p.width)) + bytes(UInt32(p.height))   // StagePicture has checked them
            body.append(UInt8(p.scale))
            body += p.png
            body.append(0)
        case .answer(let number, let answer): body.append(8); body += bytes(number) + self.answer(answer)
        case .news(let news): body.append(9); body += self.news(news)
        }
        return StageFrame.wrap(body)
    }

    /// Absolute, no longer than macOS takes, and without the zero that would end it early.
    package static func isPath(_ path: String) -> Bool {
        path.utf8.first == UInt8(ascii: "/") && path.utf8.count <= longestPath && !path.utf8.contains(0)
    }

    private static func request(_ request: StageRequest) -> [UInt8] {
        switch request {
        case .open(let bundle, let file): [1] + text(bundle) + text(file ?? "")
        case .windows: [2]
        case .bringHome(let app): [3] + bytes(app)
        case .quit(let app): [4] + bytes(app)
        case .input(let hand, let input): [5] + bytes(hand.app) + bytes(hand.window) + bytes(hand.rect) + self.input(input)
        case .resume(let app): [6] + bytes(app)
        case .picture(let hand, let covers): [7] + bytes(hand.app) + bytes(hand.window) + bytes(hand.rect) + self.covers(covers)
        case .takeOver(let app): [8] + bytes(app)
        case .giveBack(let app): [9] + bytes(app)
        case .personInput(let hand, let input): [10] + bytes(hand.app) + bytes(hand.window) + bytes(hand.rect) + self.input(input)
        }
    }

    private static func input(_ input: StageInput) -> [UInt8] {
        switch input {
        case .click(let at, let clicks): return [1] + bytes(at) + [clicks]
        case .drag(let from, let to): return [2] + bytes(from) + bytes(to)
        case .scroll(let at, let down, let right): return [3] + bytes(at) + [UInt8(bitPattern: down), UInt8(bitPattern: right)]
        case .key(let code, let modifiers): return [4, code, modifiers.rawValue]
        case .text(let text):   // one that does not fit goes as none, which the other end refuses
            let utf8 = text.fits ? Array(text.string.utf8) : []
            return [5, UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)] + utf8
        }
    }

    /// More than fit go as none, which the other end refuses.
    private static func covers(_ covers: StageCovers) -> [UInt8] {
        guard case .places(let all) = covers else { return [1] }
        let places = all.count <= StageCovers.most ? all : []
        var out: [UInt8] = [2, UInt8(places.count)]
        for place in places {
            for side in [place.x, place.y, place.width, place.height] { out += withUnsafeBytes(of: side.bitPattern.bigEndian) { Array($0) } }
        }
        return out
    }

    private static func answer(_ answer: StageAnswer) -> [UInt8] {
        switch answer {
        case .opened(let app, let windows): return [1] + bytes(app) + bytes(windows)
        case .alreadyOpen: return [2]
        case .windows(let windows, let foreign, let more):
            let sent = windows.prefix(mostWindows)
            var out: [UInt8] = [3] + bytes(foreign) + bytes(more)
            out.append(UInt8(sent.count))
            for window in sent { out += bytes(window) }
            return out
        case .home(let left): return [4] + bytes(left)
        case .ended: return [5]
        case .stillOpen(let left): return [6] + bytes(left)
        case .refused(let why): return [7, why.rawValue]
        case .done(let count): return [8] + bytes(count)
        case .partly(let count, let why): return [9] + bytes(count) + [why.rawValue]
        case .picture: return []   // never: it has a frame of its own
        }
    }

    private static func news(_ news: StageNews) -> [UInt8] {
        switch news {
        case .windows(let app, let count, let staying): [1] + bytes(app) + bytes(count) + bytes(staying)
        case .ended(let app): [2] + bytes(app)
        case .left(let windows): [3] + bytes(windows)
        case .openedLate(let number): [4] + bytes(number)
        case .tookFront(let app, let isPaused): [5] + bytes(app) + [isPaused ? 1 : 0]
        case .away(let isAway): [6, isAway ? 1 : 0]
        }
    }

    private static func bytes(_ app: StageAppID) -> [UInt8] {
        bytes(UInt32(bitPattern: app.pid)) + bytes(UInt32(truncatingIfNeeded: app.started >> 32)) + bytes(UInt32(truncatingIfNeeded: app.started))
    }
    private static func bytes(_ w: StageWindow) -> [UInt8] {
        var out: [UInt8] = bytes(w.id) + bytes(w.app) + bytes(w.rect)
        let inside: UInt8 = w.isInside ? 1 : 0, stays: UInt8 = w.stays ? 2 : 0
        out.append(inside | stays)
        return out
    }
    private static func bytes(_ r: StageRect) -> [UInt8] { [r.x, r.y, r.width, r.height].flatMap(side) }
    private static func bytes(_ p: StagePoint) -> [UInt8] { side(p.x) + side(p.y) }
    private static func side(_ n: Int) -> [UInt8] { bytes(UInt32(bitPattern: Int32(clamping: n))) }
    /// Two bytes of length, then the text. A path that is no path goes as none, which the other end refuses.
    private static func text(_ path: String) -> [UInt8] {
        let utf8 = isPath(path) ? Array(path.utf8) : []
        return [UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)] + utf8
    }

    static func number(_ bytes: ArraySlice<UInt8>) -> UInt32 { bytes.reduce(0) { $0 << 8 | UInt32($1) } }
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

/// The frame around a message, also around those of the memory tool (LabWire, #3053): its length, then its body, which begins
/// with the version and the kind.
package enum StageFrame {
    package static func wrap(_ body: [UInt8]) -> [UInt8] { withUnsafeBytes(of: UInt32(body.count).bigEndian) { Array($0) } + body }

    /// The length the next frame says, judged before the rest of it is awaited. nil: not there yet.
    package static func length(_ kept: [UInt8], longest: Int) throws(StageDecoder.Problem) -> Int? {
        guard kept.count >= 4 else { return nil }
        let said = StageWire.number(kept[0..<4])
        guard said >= 2, said <= UInt32(longest) else { throw .length }
        return Int(said)
    }

    /// Takes the body of the next frame out of `kept`; at least two bytes. nil: not all of it is there yet.
    package static func cut(_ kept: inout [UInt8], length: Int, version: UInt8) throws(StageDecoder.Problem) -> [UInt8]? {
        guard kept.count - 4 >= length else { return nil }
        let body = Array(kept[4..<(4 + length)])
        kept.removeFirst(4 + length)
        guard body[0] == version else { throw .version }
        return body
    }
}

/// What StageProven.hand gives proven bytes to.
package protocol StageTaking {
    /// Set by StageProven.hand: every message but a last word is left out.
    var onlyLastWords: Bool { get set }
    mutating func push(_ bytes: [UInt8])
}

/// Takes any bytes in any pieces. After the first problem it stays broken: there is no way to find the next frame.
package struct StageDecoder: StageTaking, Sendable {
    package enum Problem: Error, Equatable, Sendable { case length, version, kind, payload }
    private var kept: [UInt8] = []
    private var problem: Problem?
    package var onlyLastWords = false
    /// #3109: the numbers of our questions for a picture without an answer yet.
    private var pictures: Set<UInt32> = []

    package init() {}

    /// Nothing is kept, not even a part of a frame.
    package var isEmpty: Bool { kept.isEmpty }

    /// Prosper has asked for a picture with this number. One frame with it may be long; until then none may, and none has a picture.
    package mutating func awaitPicture(_ number: UInt32) { pictures.insert(number) }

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
        guard let length = try StageFrame.length(kept, longest: pictures.isEmpty ? StageWire.longest : StageWire.longestPicture) else { return nil }
        if length > StageWire.longest {   // judged before the rest of it is awaited
            guard kept.count >= 10 else { return nil }
            guard kept[4] == StageWire.version else { throw .version }
            guard kept[5] == 10, pictures.contains(StageWire.number(kept[6..<10])) else { throw .length }
        }
        guard let body = try StageFrame.cut(&kept, length: length, version: StageWire.version) else { return nil }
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
        case 7, 8, 9, 10:
            var parts = StageParts(rest: rest)
            let message: StageMessage
            switch body[1] {
            case 7: message = .request(try parts.number(), try parts.request())
            case 8:
                let number = try parts.number()
                message = .answer(number, try parts.answer())
                pictures.remove(number)
            case 10:
                let number = try parts.number()
                guard pictures.remove(number) != nil else { throw .payload }
                message = .answer(number, try parts.picture())
            default: message = .news(try parts.news())
            }
            guard parts.rest.isEmpty else { throw .payload }
            return message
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

    /// Not passed on to a child, a write to a closed other end is an error, never a signal, and nobody waits in it: macOS
    /// waits in a send into a full pipe even with MSG_DONTWAIT.
    package static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var one: Int32 = 1, room = StageWire.room
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Never waits: a frame that does not fit at once counts as a broken pipe (at most eight requests are open, and StageWire.room holds their answers). For a picture: StageOutbox.
    package static func send(_ message: StageMessage, to fd: Int32) -> Bool {
        let bytes = StageWire.frame(message)
        return Darwin.send(fd, bytes, bytes.count, 0) == bytes.count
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

    /// What still lies in the pipe, read out of it, once the other end is closed. nil: it is not closed after that time, and
    /// what was read is for nobody. The wait is the one of `isAtEnd`, once for all of it. nil also as soon as more has come
    /// than the pipe can hold: a process that is gone left no more, so somebody else is writing.
    static func rest(_ fd: Int32, within milliseconds: Int32 = 200) -> [UInt8]? {
        let end = ContinuousClock.now + .milliseconds(milliseconds)
        var rest: [UInt8] = [], wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        repeat {
            let left = ContinuousClock.now.duration(to: end) / .milliseconds(1)   // at most `milliseconds`
            _ = poll(&wait, 1, Int32(max(0, left.rounded(.up))))
            switch receive(fd) {
            case .bytes(let more):
                rest += more
                if rest.count > Int(StageWire.room) { return nil }
            case .nothing: break
            case .end: return rest
            }
        } while ContinuousClock.now < end
        return nil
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
