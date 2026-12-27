import Foundation

/// #3062: a program in the helper's hands. A pid alone can be given to another program later, a pid with its start time cannot.
package struct StageAppID: Hashable, Sendable {
    package let pid: Int32
    /// proc_pidinfo's start time in microseconds.
    package let started: UInt64
    package init(pid: Int32, started: UInt64) { (self.pid, self.started) = (pid, started) }
}

/// Points, with the origin of the window list (top left of the main display). Bounded, so that sums and areas cannot overflow.
package struct StageRect: Equatable, Sendable {
    package static let far = 1_000_000
    package let x: Int, y: Int, width: Int, height: Int

    /// nil: outside of what a window can be.
    package init?(x: Int, y: Int, width: Int, height: Int) {
        guard (-Self.far...Self.far).contains(x), (-Self.far...Self.far).contains(y), (0...Self.far).contains(width), (0...Self.far).contains(height) else { return nil }
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
    }

    var area: Int { width * height }
    /// `other` lies wholly in it, with one point of rounding.
    func holds(_ other: StageRect) -> Bool {
        other.x >= x - 1 && other.y >= y - 1 && other.x + other.width <= x + width + 1 && other.y + other.height <= y + height + 1
    }
    func holdsMiddle(of other: StageRect) -> Bool {
        let mx = other.x + other.width / 2, my = other.y + other.height / 2
        return mx >= x && mx < x + width && my >= y && my < y + height
    }
    func touches(_ other: StageRect) -> Bool {
        other.x < x + width && x < other.x + other.width && other.y < y + height && y < other.y + other.height
    }
}

/// One window as Prosper hears of it. Never its title.
package struct StageWindow: Equatable, Sendable {
    package let id: UInt32, app: StageAppID, rect: StageRect
    /// Wholly on the invisible display.
    package let isInside: Bool
    /// It would not come, or went away too often: the helper moves it no more.
    package let stays: Bool
    package init(id: UInt32, app: StageAppID, rect: StageRect, isInside: Bool, stays: Bool) {
        (self.id, self.app, self.rect, self.isInside, self.stays) = (id, app, rect, isInside, stays)
    }
}

package enum StageRequest: Equatable, Sendable {
    /// Paths are absolute.
    case open(bundle: String, file: String?)
    case windows
    /// Its windows go to the middle of the main display and stay there. The program is still ours.
    case bringHome(StageAppID)
    case quit(StageAppID)

    /// Not nil: it cannot be sent.
    package var refusal: StageRefusal? {
        guard case .open(let bundle, let file) = self else { return nil }
        return StageWire.isPath(bundle) && file.map(StageWire.isPath) ?? true ? nil : .badPath
    }

    /// Whether `answer` can belong to it.
    package func accepts(_ answer: StageAnswer) -> Bool {
        switch (self, answer) {
        case (_, .refused), (.open, .opened), (.open, .alreadyOpen), (.windows, .windows), (.bringHome, .home), (.bringHome, .ended),
             (.quit, .ended), (.quit, .stillOpen): true
        default: false
        }
    }
}

package enum StageAnswer: Equatable, Sendable {
    /// `windows` is 0 when none came in the time a start has.
    case opened(StageAppID, windows: UInt32)
    /// It runs already. No second copy was started, and the running one was not touched.
    case alreadyOpen
    /// `foreign`: windows of other programs on the invisible display. `more`: ours that did not fit in the answer.
    case windows([StageWindow], foreign: UInt32, more: UInt32)
    /// `left`: windows that could not be brought home.
    case home(left: UInt32)
    case ended
    /// It did not end; it may ask about unsaved work. Its windows are on the main display, and it is no longer ours.
    case stillOpen(left: UInt32)
    case refused(StageRefusal)
}

package enum StageRefusal: UInt8, CaseIterable, Sendable {
    case noDisplay = 1, noRight, tooMany, badPath, notStarted, endedEarly, notOurs, busy

    package var words: String {
        switch self {
        case .noDisplay: "The invisible display for app blocks is not there."
        case .noRight: "Prosper may not move windows, so no app was started. Allow Prosper in System Settings, Privacy & Security, Accessibility."
        case .tooMany: "Four apps are open in app blocks already. Close one first."
        case .badPath: "The path of the app or the file is not usable."
        case .notStarted: "macOS did not start the app."
        case .endedEarly: "The app ended before it showed a window."
        case .notOurs: "This app is not in an app block any more."
        case .busy: "Prosper is still busy with the last request for this app."
        }
    }
}

/// What the helper says unasked.
package enum StageNews: Equatable, Sendable {
    /// `staying`: how many of them the helper does not move any more (StageWindow.stays).
    case windows(StageAppID, count: UInt32, staying: UInt32)
    case ended(StageAppID)
    /// The display goes, and so many windows could not be brought home before.
    case left(windows: UInt32)
}

/// The bytes of a request, an answer or a piece of news. Reads one part after the other and never past the end.
struct StageParts {
    typealias Problem = StageDecoder.Problem
    var rest: ArraySlice<UInt8>

    mutating func take(_ n: Int) throws(Problem) -> ArraySlice<UInt8> {
        guard n <= rest.count else { throw .payload }
        let part = rest.prefix(n)
        rest = rest.dropFirst(n)
        return part
    }
    mutating func byte() throws(Problem) -> UInt8 {
        guard let first = try take(1).first else { throw .payload }
        return first
    }
    mutating func number() throws(Problem) -> UInt32 { StageWire.number(try take(4)) }

    mutating func app() throws(Problem) -> StageAppID {
        let pid = Int32(bitPattern: try number()), high = try number(), low = try number()
        guard pid > 1 else { throw .payload }
        return StageAppID(pid: pid, started: UInt64(high) << 32 | UInt64(low))
    }

    /// nil: an empty one.
    mutating func path() throws(Problem) -> String? {
        let count = Int(StageWire.number(try take(2)))   // two bytes, so at most 65,535
        guard count > 0 else { return nil }
        guard count <= StageWire.longestPath, let path = String(bytes: try take(count), encoding: .utf8), StageWire.isPath(path) else { throw .payload }
        return path
    }

    mutating func window() throws(Problem) -> StageWindow {
        let id = try number(), app = try app()
        func side(_ n: UInt32) -> Int { Int(Int32(bitPattern: n)) }
        let x = side(try number()), y = side(try number()), width = side(try number()), height = side(try number())
        guard let rect = StageRect(x: x, y: y, width: width, height: height) else { throw .payload }
        let marks = try byte()
        guard marks <= 3 else { throw .payload }
        return StageWindow(id: id, app: app, rect: rect, isInside: marks & 1 != 0, stays: marks & 2 != 0)
    }

    mutating func request() throws(Problem) -> StageRequest {
        switch try byte() {
        case 1:
            guard let bundle = try path() else { throw .payload }
            return .open(bundle: bundle, file: try path())
        case 2: return .windows
        case 3: return .bringHome(try app())
        case 4: return .quit(try app())
        default: throw .payload
        }
    }

    mutating func answer() throws(Problem) -> StageAnswer {
        switch try byte() {
        case 1: return .opened(try app(), windows: try number())
        case 2: return .alreadyOpen
        case 3:
            let foreign = try number(), more = try number(), count = Int(try byte())
            guard count <= StageWire.mostWindows else { throw .payload }
            var windows: [StageWindow] = []
            for _ in 0..<count { windows.append(try window()) }
            return .windows(windows, foreign: foreign, more: more)
        case 4: return .home(left: try number())
        case 5: return .ended
        case 6: return .stillOpen(left: try number())
        case 7:
            guard let why = StageRefusal(rawValue: try byte()) else { throw .payload }
            return .refused(why)
        default: throw .payload
        }
    }

    mutating func news() throws(Problem) -> StageNews {
        switch try byte() {
        case 1: return .windows(try app(), count: try number(), staying: try number())
        case 2: return .ended(try app())
        case 3: return .left(windows: try number())
        default: throw .payload
        }
    }
}
