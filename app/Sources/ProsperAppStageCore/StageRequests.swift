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
    /// #3107: a click, a drag, scrolling, a key or text for one window.
    case input(StageHand, StageInput)
    /// #3110: ends the pause of a program that came to the front twice; `.done(0)`, also when it was not paused. Only a
    /// person's press may send it, never an agent: the pause is there because the person may be using the program.
    case resume(StageAppID)
    /// #3243: the person takes the program. What an agent is sending ends at once (`.partly` or `.refused` with `.takenOver`): the
    /// button or key that is down comes up where it is, the rest is thrown away. Then `.done(0)`, and until `.giveBack` only
    /// `.personInput` goes in. Both only for a person's press, never for an agent.
    case takeOver(StageAppID)
    case giveBack(StageAppID)
    /// #3243: `.input` of the person, only after `.takeOver`.
    case personInput(StageHand, StageInput)
    /// #3109: a picture of one window as it is, these places of it painted over. Which places is for Prosper to know; here
    /// nothing is judged but their number and that each lies in the window.
    case picture(StageHand, StageCovers)

    /// Not nil: it cannot be sent.
    package var refusal: StageRefusal? {
        switch self {
        case .open(let bundle, let file): StageWire.isPath(bundle) && file.map(StageWire.isPath) ?? true ? nil : .badPath
        case .input(let hand, let input), .personInput(let hand, let input): input.refusal(in: hand.rect)
        case .picture(let hand, let covers): covers.refusal(in: hand.rect)
        case .windows, .bringHome, .quit, .resume, .takeOver, .giveBack: nil
        }
    }

    /// #3108: it changes nothing on a display, so it is answered while the Mac is locked or its screen is off.
    var goesWhileAway: Bool {
        switch self {
        case .windows, .resume, .takeOver, .giveBack: true
        case .open, .bringHome, .quit, .input, .personInput, .picture: false
        }
    }

    /// Whether `answer` can belong to it.
    package func accepts(_ answer: StageAnswer) -> Bool {
        switch (self, answer) {
        case (_, .refused), (.open, .opened), (.open, .alreadyOpen), (.windows, .windows), (.bringHome, .home), (.bringHome, .ended),
             (.quit, .ended), (.quit, .stillOpen), (.input, .done), (.input, .partly), (.resume, .done), (.picture, .picture),
             (.takeOver, .done), (.giveBack, .done), (.personInput, .done), (.personInput, .partly): true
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
    /// All of it went out: so many clicks, keys or characters; a drag and a scroll are one.
    case done(UInt32)
    /// It ended in the middle, after so many whole ones. Something went out even with 0.
    case partly(UInt32, StageRefusal)
    /// #3109. The only answer that can be longer than StageWire.longest.
    case picture(StagePicture)
    /// Nothing was sent, nothing was done.
    case refused(StageRefusal)
}

package enum StageRefusal: UInt8, CaseIterable, Sendable {
    case noDisplay = 1, noRight, tooMany, badPath, notStarted, endedEarly, notOurs, busy
    // #3107
    case noWindow, moved, notInside, outside, inFront, secureInput, badText, outOfRange, missingCall, notSent, tooSlow
    // #3110
    case tookFront, paused
    // #3108
    case away
    // #3114
    case focusUnknown, otherWindow
    // #3121
    case notAnswering
    // #3109
    case cannotSee, badCovers, noPicture, wrongPicture, tooLarge
    // #3243
    case takenOver, notTaken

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
        case .noWindow: "This window is not there any more."
        case .moved: "The window has moved or changed its size. Look at it again first."
        case .notInside: "The window is not on the invisible display for app blocks."
        case .outside: "The point is not in the window."
        case .inFront: "The app is in front, where you may be using it, so Prosper sends it nothing."
        case .secureInput: "The cursor is in a password field."
        case .badText: "The text holds a character that cannot be typed."
        case .outOfRange: "That is more than one request can ask for: 2 clicks, 50 lines, or 500 characters of text."
        case .missingCall: "This version of macOS cannot do this for a window in the background."
        case .notSent: "macOS did not take the event."
        case .tooSlow: "It took too long, so Prosper stopped in the middle."
        case .tookFront: "The app came to the front while Prosper worked in it, so Prosper stopped."
        case .paused: "The app came to the front twice while Prosper worked in it, so Prosper waits until you let it go on."
        case .away: "The Mac is locked or its screen is off, so app blocks wait."
        case .focusUnknown: "Prosper cannot tell whether the cursor is in a password field."
        case .otherWindow: "The cursor is in another window of the app."
        case .notAnswering: "The app is not answering."
        case .cannotSee: "Prosper may not take pictures of windows. Allow Prosper in System Settings, Privacy & Security, Screen & System Audio Recording."
        case .badCovers: "The places to cover in the picture are missing, more than 64, or not in the window."
        case .noPicture: "macOS did not give a picture of the window."
        case .wrongPicture: "The picture is not as large as the window, so Prosper threw it away."
        case .tooLarge: "The picture of the window is too large."
        case .takenOver: "Stopped by the person, who has taken over this app."
        case .notTaken: "Take over the app first."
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
    /// #3112: the request to open with this number was refused with `.notStarted`, and macOS started the app after all. It is
    /// on the main display and not ours: never moved, never asked to quit.
    case openedLate(UInt32)
    /// #3110: it came to the front while Prosper worked in it or just after. The program before got the front back, if it
    /// still runs. `isPaused`: the second time in 10 s; the front stays, and nothing is sent until `.resume`.
    case tookFront(StageAppID, isPaused: Bool)
    /// #3108: the Mac is locked or its screen is off (true), or it is back and the display is right again (false). Once for
    /// each change. Until false every request but `.windows`, `.resume`, `.takeOver` and `.giveBack` is refused with `.away`.
    /// Before `ready` only true comes: the helper then makes no display and ends.
    case away(Bool)
}

/// #3112: one app has one path here, whatever links lead to it.
package enum StageBundle {
    /// All links followed, in the spelling of the disk. A path that leads nowhere stays, without a slash at its end: macOS
    /// refuses to start it.
    package static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        defer { free(real) }
        let path = String(cString: real)   // a folder has a second path through /System/Volumes/Data, which is no link
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? path
    }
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

    mutating func side() throws(Problem) -> Int { Int(Int32(bitPattern: try number())) }
    mutating func rect() throws(Problem) -> StageRect {
        let x = try side(), y = try side(), width = try side(), height = try side()
        guard let rect = StageRect(x: x, y: y, width: width, height: height) else { throw .payload }
        return rect
    }
    mutating func point() throws(Problem) -> StagePoint {
        let x = try side(), y = try side()
        guard (0...StageRect.far).contains(x), (0...StageRect.far).contains(y) else { throw .payload }
        return StagePoint(x: x, y: y)
    }
    /// Its content is judged later (StageInput.refusal): a character that cannot be typed is no broken pipe.
    mutating func text() throws(Problem) -> StageText {
        let count = Int(StageWire.number(try take(2)))   // two bytes, so at most 65,535
        guard count <= StageText.mostBytes, let string = String(bytes: try take(count), encoding: .utf8) else { throw .payload }
        return StageText(string)
    }
    mutating func input() throws(Problem) -> StageInput {
        let input: StageInput
        switch try byte() {
        case 1: input = .click(try point(), clicks: try byte())
        case 2: input = .drag(from: try point(), to: try point())
        case 3: input = .scroll(try point(), down: Int8(bitPattern: try byte()), right: Int8(bitPattern: try byte()))
        case 4: input = .key(try byte(), StageModifiers(rawValue: try byte()))
        case 5: input = .text(try text())
        default: throw .payload
        }
        guard input.isInRange else { throw .payload }
        return input
    }

    mutating func window() throws(Problem) -> StageWindow {
        let id = try number(), app = try app(), rect = try rect()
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
        case 5: return .input(StageHand(app: try app(), window: try number(), rect: try rect()), try input())
        case 6: return .resume(try app())
        case 7: return .picture(StageHand(app: try app(), window: try number(), rect: try rect()), try covers())
        case 8: return .takeOver(try app())
        case 9: return .giveBack(try app())
        case 10: return .personInput(StageHand(app: try app(), window: try number(), rect: try rect()), try input())
        default: throw .payload
        }
    }

    /// A list of none is read as one, and refused in words (StageCovers.refusal).
    mutating func covers() throws(Problem) -> StageCovers {
        switch try byte() {
        case 1: return .nothing
        case 2:
            let count = Int(try byte())
            guard count <= StageCovers.most else { throw .payload }
            var places: [StageCover] = []
            for _ in 0..<count {
                guard let place = StageCover(x: try fraction(), y: try fraction(), width: try fraction(), height: try fraction()) else { throw .payload }
                places.append(place)
            }
            return .places(places)
        default: throw .payload
        }
    }
    mutating func fraction() throws(Problem) -> Double { Double(bitPattern: UInt64(try number()) << 32 | UInt64(try number())) }

    /// All that is left. With a mark other than 0 the picture was withdrawn while it was on its way.
    mutating func picture() throws(Problem) -> StageAnswer {
        let width = Int(try number()), height = Int(try number()), scale = Int(try byte())
        guard rest.count > 1, let mark = rest.last, let picture = StagePicture(png: Data(rest.dropLast()), width: width, height: height, scale: scale) else { throw .payload }
        rest = []
        if mark == 0 { return .picture(picture) }
        guard let why = StageRefusal(rawValue: mark) else { throw .payload }
        return .refused(why)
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
        case 8: return .done(try number())
        case 9:
            let count = try number()
            guard let why = StageRefusal(rawValue: try byte()) else { throw .payload }
            return .partly(count, why)
        default: throw .payload
        }
    }

    mutating func news() throws(Problem) -> StageNews {
        switch try byte() {
        case 1: return .windows(try app(), count: try number(), staying: try number())
        case 2: return .ended(try app())
        case 3: return .left(windows: try number())
        case 4: return .openedLate(try number())
        case 5:
            let app = try app(), mark = try byte()
            guard mark <= 1 else { throw .payload }
            return .tookFront(app, isPaused: mark == 1)
        case 6:
            let mark = try byte()
            guard mark <= 1 else { throw .payload }
            return .away(mark == 1)
        default: throw .payload
        }
    }
}
