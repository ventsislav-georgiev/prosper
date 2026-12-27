import ApplicationServices
import Carbon.HIToolbox
import Darwin
import ProsperAppStageCore

/// #3107: clicks, scrolling, keys and the activation records, each to ONE process and never into the stream of the Mac's
/// own mouse and keyboard (AppBlockTargetTests). Fields, flags and records are those of our trial (#3044). No test and no
/// worker runs it; `--try-app` with `--type-and-click` does, by hand.
extension StageRealRunner {
    /// Private calls, looked up by name. A missing one takes away the kinds that need it.
    private enum Call {
        private static func find<T>(_ name: String, _ type: T.Type) -> T? {
            _ = skyLight
            return dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
        }
        nonisolated(unsafe) private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        static let setPlace = find("CGEventSetWindowLocation", (@convention(c) (CGEvent, CGPoint) -> Void).self)
        static let setField = find("SLEventSetIntegerValueField", (@convention(c) (CGEvent, UInt32, Int64) -> Void).self)
        static let post = find("SLEventPostToPid", (@convention(c) (pid_t, CGEvent) -> Void).self)
        static let connection = find("CGSMainConnectionID", (@convention(c) () -> UInt32).self)
        static let owner = find("SLSGetWindowOwner", (@convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32).self)
        static let process = find("SLSGetConnectionPSN", (@convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32).self)
        static let pid = find("GetProcessPID", (@convention(c) (UnsafeRawPointer, UnsafeMutablePointer<pid_t>) -> Int32).self)
        static let postRecord = find("SLPSPostEventRecordTo", (@convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> Int32).self)
        static let front = find("_SLPSGetFrontProcess", (@convention(c) (UnsafeMutableRawPointer) -> Int32).self)
        /// The same as in ProcessFactsReader (StatsCore), which this small program does not link.
        static let responsible = find("responsibility_get_pid_responsible_for_pid", (@convention(c) (pid_t) -> pid_t).self)
    }
    /// macOS' other name for a process.
    private struct Serial { var high: UInt32 = 0, low: UInt32 = 0 }
    nonisolated(unsafe) private static let source = CGEventSource(stateID: .privateState)

    func canSend(_ need: StageInput.Need) -> Bool {
        guard Self.source != nil, Call.setField != nil, Call.post != nil else { return false }
        return switch need {
        case .keys: true
        case .wheel: Call.setPlace != nil
        case .button: Call.setPlace != nil && Call.connection != nil && Call.owner != nil && Call.process != nil && Call.pid != nil && Call.postRecord != nil
        }
    }

    func isSecure() -> Bool { IsSecureEventInputEnabled() }

    /// The key is there only while secure input is on.
    func secureHolder() -> Int32? {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["kCGSSessionSecureInputPID"] as? Int32).flatMap { $0 > 0 ? $0 : nil }
    }

    /// -1 for a process that has ended or that macOS does not tell of.
    func responsible(for pid: Int32) -> Int32? { Call.responsible.map { $0(pid) }.flatMap { $0 > 0 ? $0 : nil } }

    /// Asked from the window server at once; NSWorkspace hears of a change only when the run loop turns.
    static func frontNow() -> Int32? {
        var serial = Serial(), pid: pid_t = 0
        guard let front = Call.front, let ask = Call.pid, front(&serial) == 0, ask(&serial, &pid) == 0, pid > 0 else { return nil }
        return pid
    }

    func owner(of window: UInt32) -> Int32? { Self.holder(of: window)?.pid }

    private static func holder(of window: UInt32) -> (serial: Serial, pid: Int32)? {
        var connection: UInt32 = 0, serial = Serial(), pid: pid_t = 0
        guard let me = Call.connection, let owner = Call.owner, let process = Call.process, let ask = Call.pid,
              owner(me(), window, &connection) == 0, connection != 0, process(connection, &serial) == 0, ask(&serial, &pid) == 0 else { return nil }
        return (serial, pid)
    }

    func post(_ event: StageEvent, to app: StageAppID, window: UInt32, at rect: StageRect) -> Bool {
        func place(_ p: StagePoint) -> CGPoint { CGPoint(x: rect.x + p.x, y: rect.y + p.y) }   // both bounded: StageRect.far
        /// Stamped with window, process and, for the mouse, the place in the window.
        func send(_ event: CGEvent?, _ p: StagePoint?, _ fields: [(UInt32, Int64)] = []) -> Bool {
            guard let event, let set = Call.setField, let post = Call.post else { return false }
            if let p {
                guard let setPlace = Call.setPlace else { return false }
                setPlace(event, CGPoint(x: p.x, y: p.y))
                for field in [91, 92] as [UInt32] { set(event, field, Int64(window)) }
            }
            for (field, value) in [(51, Int64(window)), (40, Int64(app.pid))] + fields { set(event, field, value) }
            post(app.pid, event)
            return true
        }
        switch event {
        case .active: return record([0x0D], to: app, window) { $0[0x8A] = 1 }
        case .focus:
            return record([1, 2], to: app, window) { bytes in   // a pair in one call, so there is never half of it
                bytes[0x3A] = 0x10
                for i in 0x20..<0x30 { bytes[i] = 0xFF }
            }
        case .mouse(let what, let p, let clicks, let isDrag):
            let type: CGEventType = switch what {
            case .move: .mouseMoved
            case .down: .leftMouseDown
            case .drag: .leftMouseDragged
            case .up: .leftMouseUp
            }
            let made = CGEvent(mouseEventSource: Self.source, mouseType: type, mouseCursorPosition: place(p), mouseButton: .left)
            made?.flags = []
            return send(made, p, [(1, Int64(clicks)), (3, 0), (7, isDrag ? 0 : 3)])
        case .wheel(let p, let down, let right):   // above zero is up and left for macOS
            let made = CGEvent(scrollWheelEvent2Source: Self.source, units: .line, wheelCount: 2, wheel1: -Int32(down), wheel2: -Int32(right), wheel3: 0)
            made?.flags = []
            made?.location = place(p)
            return send(made, p)
        case .press(let key), .lift(let key):
            let made = CGEvent(keyboardEventSource: Self.source, virtualKey: CGKeyCode(key.code), keyDown: event.isPress)
            made?.flags = key.modifiers.flags
            if let text = key.text {
                let units = Array(text.string.utf16)
                made?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            return send(made, nil)
        }
    }

    /// Only to the process that owns the window, asked here once more because the record goes by its answer.
    private func record(_ kinds: [UInt8], to app: StageAppID, _ window: UInt32, _ fill: (inout [UInt8]) -> Void) -> Bool {
        guard let post = Call.postRecord, let holder = Self.holder(of: window), holder.pid == app.pid else { return false }
        var serial = holder.serial
        return kinds.allSatisfy { kind in
            var bytes = [UInt8](repeating: 0, count: 0xF8)
            (bytes[4], bytes[8]) = (0xF8, kind)
            withUnsafeBytes(of: window.littleEndian) { bytes.replaceSubrange(0x3C..<0x40, with: $0) }
            fill(&bytes)
            return post(&serial, bytes) == 0
        }
    }
}

private extension StageModifiers {
    var flags: CGEventFlags {
        var flags: CGEventFlags = []
        if contains(.shift) { flags.insert(.maskShift) }
        if contains(.control) { flags.insert(.maskControl) }
        if contains(.option) { flags.insert(.maskAlternate) }
        if contains(.command) { flags.insert(.maskCommand) }
        return flags
    }
}
