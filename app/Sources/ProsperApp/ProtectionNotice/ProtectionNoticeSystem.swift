import AppKit
import Combine
import Security

// The real macOS behind `ProtectionNoticeSystem` (#3338). Two foreign settings, one key each; nothing is logged here, and no
// id, path or byte of them goes into a text. `ProtectionNoticeCalls` is the thin layer the tests replace.

// MARK: - The two settings

/// One preference call each: current user, any host.
struct ProtectionNoticePrefs {
    enum Item: CaseIterable {
        case clients, hidden, tracked

        var key: String {
            switch self {
            case .clients: "DisplayInUseState"
            case .hidden: "APIUsageLiveActivityHiddenClients"
            case .tracked: "trackedApplications"
            }
        }
        /// `tracked` is a path into another app's container: macOS may ask the person as soon as anything looks at it.
        var domain: String {
            switch self {
            case .clients, .hidden: "com.apple.universalaccess"
            case .tracked: NSHomeDirectory()
                + "/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter"
            }
        }
    }

    var synchronize: (_ domain: String) -> Bool
    var value: (_ key: String, _ domain: String) -> Any?
    var hasKeys: (_ domain: String) -> Bool
    var set: (_ key: String, _ value: Data, _ domain: String) -> Void

    static var real: Self { Self(
        synchronize: { CFPreferencesSynchronize($0 as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) },
        value: { CFPreferencesCopyValue($0 as CFString, $1 as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) },
        hasKeys: { domain in
            CFPreferencesCopyKeyList(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                .map { CFArrayGetCount($0) > 0 } ?? false
        },
        set: { CFPreferencesSetValue($0 as CFString, $1 as CFData, $2 as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) }) }

    func read(_ item: Item) -> ProtectionNoticeRead {
        guard synchronize(item.domain) else { return .unreadable }
        if let v = value(item.key, item.domain) { return .value(v) }
        // No keys at all means "no access", not "nothing set".
        return hasKeys(item.domain) ? .missing : .unreadable
    }

    func write(_ item: Item, _ data: Data) -> Bool {
        set(item.key, data, item.domain)
        return synchronize(item.domain)
    }
}

// MARK: - One read in a new process

extension ProtectionNoticeSystem.Key: CaseIterable {
    static let allCases: [Self] = [.hidden, .tracked]
    var word: String { self == .hidden ? "hidden" : "tracked" }
    var item: ProtectionNoticePrefs.Item { self == .hidden ? .hidden : .tracked }
}

/// Prosper's own program again, for one read: a process that already read a setting can be given its old value.
enum ProtectionNoticeChild {
    static let flag = "--protection-notice-read"

    enum Ask: Equatable { case no, refused, read(ProtectionNoticeSystem.Key) }

    /// `arguments` without the program's own name.
    static func ask(_ arguments: [String]) -> Ask {
        guard arguments.first == flag else { return .no }
        guard arguments.count == 2, let key = ProtectionNoticeSystem.Key.allCases.first(where: { $0.word == arguments.last }) else { return .refused }
        return .read(key)
    }

    /// Answers only a parent that is the same program, and only once the person allowed it. Nothing is read otherwise.
    static func answer(_ ask: Ask, me: String?, parent: String?, allowed: () -> Bool,
                       read: (ProtectionNoticeSystem.Key) -> ProtectionNoticeRead) -> (code: Int32, data: Data?) {
        guard case .read(let key) = ask, let me, !me.isEmpty, parent == me, allowed() else { return (2, nil) }
        var out: [String: Any] = [:]
        switch read(key) {
        case .value(let v): out["value"] = v
        case .missing: out["missing"] = true
        case .unreadable: break
        }
        guard PropertyListSerialization.propertyList(out, isValidFor: .binary),
              let data = try? PropertyListSerialization.data(fromPropertyList: out, format: .binary, options: 0) else { return (3, nil) }
        return (0, data)
    }

    /// The parent's side. Anything but one of the two known answers is "unreadable".
    static func read(_ answer: Data?) -> ProtectionNoticeRead {
        guard let answer, let d = (try? PropertyListSerialization.propertyList(from: answer, format: nil)) as? [String: Any],
              d.count == 1 else { return .unreadable }
        if let v = d["value"] { return .value(v) }
        return d["missing"] as? Bool == true ? .missing : .unreadable
    }

    /// First thing in main.swift.
    static func runIfRequested() {
        let ask = ask(Array(CommandLine.arguments.dropFirst()))
        guard ask != .no else { return }
        let (code, data) = answer(ask, me: path(getpid()), parent: path(getppid()),
                                  allowed: { Preferences.protectionNoticeAllowed }, read: { ProtectionNoticePrefs.real.read($0.item) })
        if let data { try? FileHandle.standardOutput.write(contentsOf: data) }
        exit(code)
    }

    private static func path(_ pid: pid_t) -> String? {
        var b = [UInt8](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &b, UInt32(b.count))
        return n > 0 && Int(n) <= b.count ? String(decoding: b.prefix(Int(n)), as: UTF8.self) : nil
    }
}

/// One child: started and read off the main thread, ended by its own process object at a cancel or after `limit`. `done`
/// comes once, on any thread, and never after a cancel.
final class ProtectionNoticeReader: Cancellable, @unchecked Sendable {
    /// Long: macOS may show the person a question at the first read.
    static let limit: TimeInterval = 60

    private let lock = NSLock()
    private var process: Process?
    private var over = false
    private var done: (@Sendable (Data?) -> Void)?

    init(program: URL?, arguments: [String], limit: TimeInterval = ProtectionNoticeReader.limit,
         done: @escaping @Sendable (Data?) -> Void) {
        self.done = done
        DispatchQueue.global(qos: .userInitiated).async { self.run(program, arguments) }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit) { [weak self] in self?.end(nil) }
    }

    /// nil = never started, or its process object is gone after the end.
    var isRunning: Bool { lock.withLock { process }?.isRunning ?? false }

    func cancel() {
        let p = lock.withLock { () -> Process? in
            over = true
            done = nil
            return process
        }
        if let p, p.isRunning { p.terminate() }
    }

    private func end(_ data: Data?) {
        let (p, tell) = lock.withLock { () -> (Process?, (@Sendable (Data?) -> Void)?) in
            defer { over = true; done = nil }
            return (process, done)
        }
        if let p, p.isRunning { p.terminate() }
        tell?(data)
    }

    private func run(_ program: URL?, _ arguments: [String]) {
        guard let program, !lock.withLock({ over }) else { return end(nil) }
        let p = Process(), pipe = Pipe()
        p.executableURL = program
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return end(nil) }
        let late = lock.withLock { () -> Bool in
            process = p
            return over
        }
        if late, p.isRunning { p.terminate() }   // cut while it started
        let data = try? pipe.fileHandleForReading.readToEnd()
        p.waitUntilExit()
        end(p.terminationReason == .exit && p.terminationStatus == 0 ? data : nil)
    }
}

// MARK: - The menu bar

/// Which of the notice agent's items is what. The only place with sizes.
/// UNPROVEN: 21 pt for the icon is expected, and that the pill belongs to the agent and is wider.
enum ProtectionNoticeBar {
    static let agent = "com.apple.accessibility.AXVisualSupportAgent"
    static let menuBar = "com.apple.MenuBarAgent"
    static let iconWidth: CGFloat = 21
    static let slack: CGFloat = 5
    /// On the main thread, as the popover's read of the same bar.
    static let deadline: TimeInterval = 0.25

    /// `laid` nil: the bar was not read at all.
    static func state(laid: [(width: CGFloat, pid: pid_t)]?, complete: Bool, agents: Set<pid_t>) -> ProtectionNoticeBarState {
        guard let laid, complete else { return .unknown }
        let own = laid.filter { agents.contains($0.pid) }.map(\.width)
        guard own.allSatisfy({ $0 >= iconWidth - slack }) else { return .unknown }
        return .judge(menuBarFound: true, agentFound: !agents.isEmpty, otherItems: laid.count - own.count,
                      pill: own.contains { $0 > iconWidth + slack }, icon: !own.isEmpty)
    }

    @MainActor static func real() -> ProtectionNoticeBarState {
        let read = MenuBarAX.layoutRead(deadline: deadline)
        let agents = NSRunningApplication.runningApplications(withBundleIdentifier: agent).map(\.processIdentifier)
        return state(laid: read?.laid.map { ($0.frame.width, $0.pid) }, complete: read?.complete ?? false, agents: Set(agents))
    }
}

// MARK: - The login

enum ProtectionNoticeLogin {
    /// The boot's own id and the audit session: a new login gets a new session, a new start of the Mac a new boot id.
    /// Neither says anything about the person. (Not the boot time: macOS moves it when the clock is set.)
    static func text(boot: String?, session: UInt32?) -> String? {
        guard let boot, !boot.isEmpty, let session, session != 0, session != .max else { return nil }
        return "\(boot).\(session)"
    }

    static func boot() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1, size < 256 else { return nil }
        var b = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &b, &size, nil, 0) == 0 else { return nil }
        return String(decoding: b.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func session() -> UInt32? {
        var id = SecuritySessionId(), attributes = SessionAttributeBits()
        return SessionGetInfo(callerSecuritySession, &id, &attributes) == errSecSuccess ? id : nil
    }
}

// MARK: - Put together

/// What `ProtectionNoticeSystem` is made of. The tests fill it with a dictionary and bytes.
@MainActor
struct ProtectionNoticeCalls {
    var version: () -> OperatingSystemVersion
    var home: () -> String
    var account: () -> String
    var symbol: (String) -> UnsafeMutableRawPointer?
    var prefs: ProtectionNoticePrefs
    /// `done` on any thread, nil = no answer.
    var child: (_ arguments: [String], _ done: @escaping @Sendable (Data?) -> Void) -> any Cancellable
    var allowed: () -> Bool
    var allow: () -> Void
    var settingsOpen: () -> Bool
    var boot: () -> String?
    var session: () -> UInt32?
    var bar: () -> ProtectionNoticeBarState
    var loadJournal: () -> Data?
    var saveJournal: (Data?) -> Bool

    static func real() -> Self {
        Self(version: { ProcessInfo.processInfo.operatingSystemVersion },
             home: { NSHomeDirectory() }, account: { NSUserName() },
             symbol: { name in dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY).flatMap { dlsym($0, name) } },
             prefs: .real,
             child: { ProtectionNoticeReader(program: Bundle.main.executableURL, arguments: $0, done: $1) },
             allowed: { Preferences.protectionNoticeAllowed }, allow: {
                 Preferences.protectionNoticeAllowed = true
                 _ = Preferences.defaults.synchronize()   // the child reads it right after this, in another process
             },
             settingsOpen: {
                 NSRunningApplication.runningApplications(withBundleIdentifier: ProtectionNoticeNotices.settings).contains { !$0.isTerminated }
             },
             boot: ProtectionNoticeLogin.boot, session: ProtectionNoticeLogin.session,
             bar: ProtectionNoticeBar.real,
             loadJournal: { Preferences.protectionNoticeJournal },
             saveJournal: { data in
                 Preferences.protectionNoticeJournal = data
                 // The journal must be out of this process before the foreign write it stands for.
                 return Preferences.defaults.synchronize() && Preferences.protectionNoticeJournal == data
             })
    }
}

extension ProtectionNoticeSystem {
    /// Highest major version somebody looked at the notice on.
    static let testedMajor = 27
    static let setter = "_AXAPIUsageSetLiveActivityHiddenForClient"
    static let getter = "_AXAPIUsageLiveActivityHiddenForClient"

    /// Under XCTest the one that does nothing: no row reaches a real setting.
    static func live(underTest: Bool = NSClassFromString("XCTestCase") != nil) -> Self {
        underTest ? Self() : Self(calls: .real())
    }

    @MainActor private final class Grants { var hidden = false, tracked = false }
    @MainActor private final class Step { var live = true; var child: (any Cancellable)? }

    init(calls: ProtectionNoticeCalls) {
        // What `prepare` saw. Without it nothing is read on the main thread: macOS could hold that read for its question.
        let grants = Grants()
        let mayRead: (ProtectionNoticePrefs.Item) -> Bool = { calls.allowed() && ($0 == .tracked ? grants.tracked : grants.hidden) }
        let read: (ProtectionNoticePrefs.Item) -> ProtectionNoticeRead = { mayRead($0) ? calls.prefs.read($0) : .unreadable }
        let ask: (Key, @escaping @MainActor (ProtectionNoticeRead) -> Void) -> any Cancellable = { key, then in
            let step = Step()
            let answer: @MainActor (Data?) -> Void = { data in
                guard step.live else { return }
                step.live = false
                then(ProtectionNoticeChild.read(data))
            }
            step.child = calls.child([ProtectionNoticeChild.flag, key.word]) { data in Self.later { answer(data) } }
            return AnyCancellable { step.live = false; step.child?.cancel(); step.child = nil }
        }
        self.init()
        supported = {
            let v = calls.version()
            return v.majorVersion <= Self.testedMajor && (v.majorVersion, v.minorVersion) >= (27, 3)
                && calls.home() == "/Users/" + calls.account()
                && calls.symbol(Self.setter) != nil && calls.symbol(Self.getter) != nil
        }
        allowed = calls.allowed
        allow = calls.allow
        access = { !mayRead(.hidden) ? .none : mayRead(.tracked) ? .all : .pillOnly }
        prepare = { done in
            let step = Step()
            grants.hidden = false; grants.tracked = false
            guard calls.allowed() else {
                Self.later { if step.live { done() } }
                return AnyCancellable { step.live = false }
            }
            step.child = ask(.hidden) { first in
                grants.hidden = first.answered
                guard first.answered else { return done() }
                step.child = ask(.tracked) { second in
                    grants.tracked = second.answered
                    done()
                }
            }
            return AnyCancellable { step.child?.cancel(); step.child = nil }
        }
        settingsOpen = calls.settingsOpen
        login = { ProtectionNoticeLogin.text(boot: calls.boot(), session: calls.session()) }
        readClients = { read(.clients) }
        readHidden = { read(.hidden) }
        readTracked = { read(.tracked) }
        writeTracked = { mayRead(.tracked) && calls.prefs.write(.tracked, $0) }
        setHidden = { id, on in
            guard mayRead(.hidden), let symbol = calls.symbol(Self.setter) else { return false }
            return unsafeBitCast(symbol, to: (@convention(c) (CFString, Bool) -> Bool).self)(id as CFString, on)
        }
        freshRead = { key, then in
            if mayRead(key.item) { return ask(key, then) }
            let step = Step()
            Self.later { if step.live { then(.unreadable) } }
            return AnyCancellable { step.live = false }
        }
        barItem = calls.bar
        loadJournal = calls.loadJournal
        saveJournal = calls.saveJournal
        after = Self.timer
    }

    /// On the main run loop, not the main queue: that one stands still while `quit` waits inside one of its blocks.
    nonisolated static func later(_ body: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { body() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// A tenth late is not noticed; the slow check may be 20 s late (design, section 2).
    static func tolerance(_ seconds: TimeInterval) -> TimeInterval { seconds >= 60 ? 20 : seconds / 10 }

    static func timer(_ seconds: TimeInterval, _ then: @escaping @MainActor () -> Void) -> any Cancellable {
        let t = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { then() } }
        t.tolerance = tolerance(seconds)
        RunLoop.main.add(t, forMode: .common)
        return AnyCancellable { t.invalidate() }
    }
}

private extension ProtectionNoticeRead {
    /// Missing is an answer too: only "unreadable" means no access.
    var answered: Bool { if case .unreadable = self { false } else { true } }
}
