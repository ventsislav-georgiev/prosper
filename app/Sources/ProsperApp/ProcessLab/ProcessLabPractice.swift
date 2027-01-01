import AppKit
import CCPoolKeeperCore
import CryptoKit
import ProsperEngineKernel
import Security
import StatsCore
import SwiftUI

// #3558: the button "Practice": a copy of our own small practice program, signed plainly on this Mac, put into one fixed folder and started
// through macOS. NEVER a child of Prosper: macOS would answer its questions with Prosper's grants. Nothing anywhere trusts this copy: for
// the memory tool, its question and its box it is a program like any other.

// MARK: the copy on the disk

/// Every act opens the folders one below the other and follows no link there. None of it is called on the main thread.
struct ProcessLabPracticeCopy: Sendable {
    /// What a signature says.
    struct Signed: Equatable, Sendable {
        var isValid = true, isAdHoc = true, isHardened = false
        var team: String?, identifier: String? = ProcessLabPracticeCopy.identifier
        /// How many rights it carries.
        var rights = 0
        /// As the copy has to be: of nobody, without a right, and not hardened.
        var isPlain: Bool { isValid && isAdHoc && !isHardened && team == nil && rights == 0 && identifier == ProcessLabPracticeCopy.identifier }
    }
    /// Not below `eu.illegible.prosper.`: the copy has none of Prosper's trust.
    static let identifier = "eu.illegible.processlab-practice"
    static let program = "ProcessLabPractice", name = "Process Lab Practice"
    /// Below macOS's Application Support; the first is Prosper's own.
    static let folders = ["Prosper", "Process Lab", "Practice"]
    static let app = name + ".app", half = "New.app", stamp = "Made From"
    /// Bytes. More is not our small program.
    static let most = 64 << 20

    /// macOS's Application Support.
    let support: URL
    let shipped: URL
    var check: @Sendable (URL) -> Bool = Self.isOurs
    var read: @Sendable (URL) -> Data? = { try? BoundedFileRead.data($0, maxBytes: Self.most) }
    var put: @Sendable (_ file: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int = { Darwin.write($0, $1, $2) }
    var sign: @Sendable (URL) async -> Bool = Self.signPlainly
    var look: @Sendable (URL) -> Signed? = Self.signed
    var move: @Sendable (_ folder: Int32, _ from: String, _ to: String) -> Int32 = { renameatx_np($0, $1, $0, $2, UInt32(RENAME_EXCL)) }
    var unlink: @Sendable (_ folder: Int32, _ name: String, _ flags: Int32) -> Int32 = { unlinkat($0, $1, $2) }

    // MARK: acts

    /// Where the program of the copy is or will be, as the kernel names it. nil: a link or something else is in the way.
    func place(makes: Bool = true) -> String? {
        guard let folder = open(makes: makes) else { return nil }
        defer { close(folder) }
        return Self.path(folder).map(Self.place)
    }
    private static func place(_ folder: String) -> String { "\(folder)/\(app)/Contents/MacOS/\(program)" }

    /// The copy of this very Prosper, made if it is not there. nil: it could not be made, and nothing of it is left.
    func make() async -> String? {
        guard let folder = open(makes: true) else { return nil }
        defer { close(folder) }
        // Another Prosper is at it.
        guard flock(folder, LOCK_EX | LOCK_NB) == 0, let root = Self.path(folder), remove(Self.half, in: folder) else { return nil }
        guard !Task.isCancelled, check(shipped), let bytes = read(shipped), !bytes.isEmpty else { return nil }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), at = URL(fileURLWithPath: root, isDirectory: true)
        if stamp(folder) == hash, Self.isFolder(Self.app, in: folder), look(at.appendingPathComponent(Self.app, isDirectory: true))?.isPlain == true { return Self.place(root) }
        let new = at.appendingPathComponent(Self.half, isDirectory: true)
        guard fill(folder, bytes), !Task.isCancelled, await sign(new), !Task.isCancelled, look(new)?.isPlain == true, change(folder, hash) else {
            _ = remove(Self.half, in: folder)
            return nil
        }
        return Self.place(root)
    }

    /// Only for a copy that does not run.
    func takeAway() -> Bool {
        guard let folder = open(makes: false) else { return false }
        defer { close(folder) }
        guard flock(folder, LOCK_EX | LOCK_NB) == 0 else { return false }
        let isHalfGone = remove(Self.half, in: folder), isGone = remove(Self.app, in: folder)
        return forget(folder) && isHalfGone && isGone
    }

    // MARK: its steps

    /// The bytes are written and no file is copied: a copy could bring the mark for downloaded files along.
    private func fill(_ folder: Int32, _ bytes: Data) -> Bool {
        let info: [String: Any] = ["CFBundleExecutable": Self.program, "CFBundleIdentifier": Self.identifier, "CFBundleName": Self.name,
                                   "CFBundlePackageType": "APPL", "CFBundleInfoDictionaryVersion": "6.0", "CFBundleVersion": "1",
                                   "CFBundleShortVersionString": "1.0", "NSPrincipalClass": "NSApplication", "NSHighResolutionCapable": true]
        guard let plist = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) else { return false }
        return within(Self.half, folder) { new in
            within("Contents", new) { contents in
                write(plist, "Info.plist", contents, 0o600) && within("MacOS", contents) { write(bytes, Self.program, $0, 0o700) }
            }
        }
    }

    /// A new folder, and what is done in it.
    private func within(_ name: String, _ folder: Int32, _ act: (Int32) -> Bool) -> Bool {
        guard mkdirat(folder, name, 0o700) == 0, let new = Self.open(name, in: folder) else { return false }
        defer { close(new) }
        return act(new)
    }

    private func write(_ bytes: Data, _ name: String, _ folder: Int32, _ mode: mode_t) -> Bool {
        let file = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard file >= 0 else { return false }
        let isWhole = bytes.withUnsafeBytes { all in
            guard let start = all.baseAddress else { return false }
            var done = 0
            while done < all.count {
                let n = put(file, start + done, all.count - done)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
        return close(file) == 0 && isWhole
    }

    /// The old one goes, one rename puts the new one in its place, and the hash is written last: whatever ends this midway, the next
    /// press makes the copy anew.
    private func change(_ folder: Int32, _ hash: String) -> Bool {
        guard forget(folder), remove(Self.app, in: folder), move(folder, Self.half, Self.app) == 0 else { return false }
        if write(Data(hash.utf8), Self.stamp, folder, 0o600) { return true }
        _ = forget(folder)
        _ = remove(Self.app, in: folder)
        return false
    }

    private func forget(_ folder: Int32) -> Bool { unlink(folder, Self.stamp, 0) == 0 || errno == ENOENT }

    private func stamp(_ folder: Int32) -> String? {
        let file = openat(folder, Self.stamp, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var bytes = [UInt8](repeating: 0, count: 65)
        let n = Darwin.read(file, &bytes, bytes.count)
        return n == 64 ? String(decoding: bytes.prefix(n), as: UTF8.self) : nil
    }

    // MARK: the folders

    private func open(makes: Bool) -> Int32? {
        var at = Darwin.open(support.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard at >= 0 else { return nil }
        for name in Self.folders {
            let above = at
            defer { close(above) }
            guard !makes || mkdirat(above, name, 0o700) == 0 || errno == EEXIST, let next = Self.open(name, in: above) else { return nil }
            at = next
        }
        var info = stat()
        guard fstat(at, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 || fchmod(at, 0o700) == 0 else {
            close(at)
            return nil
        }
        return at
    }

    /// nil too for a link.
    private static func open(_ name: String, in folder: Int32) -> Int32? {
        let found = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return found >= 0 ? found : nil
    }

    private static func isFolder(_ name: String, in folder: Int32) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// As the kernel names an open folder.
    private static func path(_ folder: Int32) -> String? {
        var room = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(folder, F_GETPATH, &room) == 0 ? room.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } } : nil
    }

    /// The folder with this name, and all in it. Nothing there: true. A link or a file in its place is refused and stays; a link inside goes
    /// itself, and what it leads to is not touched.
    private func remove(_ name: String, in folder: Int32, depth: Int = 0) -> Bool {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR, depth < 16, let inner = Self.open(name, in: folder) else { return false }
        defer { close(inner) }
        guard let all = Self.names(inner) else { return false }
        for one in all {
            guard Self.isFolder(one, in: inner) ? remove(one, in: inner, depth: depth + 1) : unlink(inner, one, 0) == 0 else { return false }
        }
        return unlink(folder, name, AT_REMOVEDIR) == 0
    }

    private static func names(_ folder: Int32) -> [String]? {
        let other = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard other >= 0 else { return nil }
        guard let list = fdopendir(other) else {
            close(other)
            return nil
        }
        defer { closedir(list) }
        var all: [String] = []
        while let entry = readdir(list) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            if name != ".", name != ".." { all.append(name) }
        }
        return all
    }

    // MARK: signatures

    /// The shipped file is signed by the team of this Prosper, under its own name. Any error is a no.
    @Sendable static func isOurs(_ file: URL) -> Bool {
        guard let team = PortKeeper.systemOwnTeam else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(program)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement, let code = code(file) else { return false }
        return SecStaticCodeCheckValidity(code, strict, requirement) == errSecSuccess
    }

    @Sendable static func signed(_ file: URL) -> Signed? {
        var found: CFDictionary?
        guard let code = code(file), SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation), &found) == errSecSuccess,
              let info = found as? [String: Any], let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value else { return nil }
        return Signed(isValid: SecStaticCodeCheckValidity(code, strict, nil) == errSecSuccess, isAdHoc: flags & 0x2 != 0, isHardened: flags & 0x1_0000 != 0,
                      team: info[kSecCodeInfoTeamIdentifier as String] as? String, identifier: info[kSecCodeInfoIdentifier as String] as? String,
                      rights: (info[kSecCodeInfoEntitlementsDict as String] as? [String: Any])?.count ?? 0)
    }

    private static let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
    private static func code(_ file: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        return SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess ? code : nil
    }

    /// No option and no rights. What it prints is shown nowhere.
    static func signing(_ app: URL) -> [String] { ["/usr/bin/codesign", "--force", "--sign", "-", "--identifier", identifier, app.path] }
    /// Seconds.
    static let patience = 20.0
    @Sendable static func signPlainly(_ app: URL) async -> Bool {
        await ProcessRun.run(argv: signing(app), cwd: URL(fileURLWithPath: "/"), timeout: patience, longest: patience, isCounted: false).ok
    }
}

// MARK: the press

enum ProcessLabPracticeWords {
    static let title = "Practice", start = "Start", cancel = "Cancel"
    static let hint = "Starts a small program of Prosper in which you can try Process Lab"
    static let first = "Prosper puts a small practice program on this Mac and starts it. Then you are asked whether Process Lab may open it. Choose reading and changing, and tick the box: this copy was made on your Mac. Tick it only for programs that were made on this Mac. macOS may ask for your password."
    static let second = "After a yes to macOS, other programs with the same right can open your unprotected programs until you log out."
    static let notPrepared = "The practice program could not be prepared."
    static let notStarted = "The practice program could not be started."
    static let ended = "The practice program ended right after its start."
    static let other = "Another program that calls itself the practice program is running. Quit it, then press Practice again."
}

/// One for each window of the lab.
@MainActor
final class ProcessLabPracticeStart: ObservableObject {
    /// All of it made up in tests; as it stands here there is no button.
    struct Hands {
        var isOffered = false
        var copy: ProcessLabPracticeCopy?
        /// The pids of all that call themselves the practice program.
        var running: @MainActor () -> [Int32] = { [] }
        var launch: @MainActor (URL) async throws -> Int32 = { _ in 0 }
        var path: @MainActor (Int32) -> String? = { _ in nil }
        /// As `ProcessIdentity.startedMicroseconds`.
        var started: @MainActor (Int32) -> UInt64? = { _ in nil }
        /// Whether the short text was read once.
        var isTold: @MainActor () -> Bool = { false }, tell: @MainActor () -> Void = {}
    }

    @Published private(set) var isAtWork = false
    @Published private(set) var problem: String?
    /// Set by the lab: no program is open there; shows the short text, and takes it away; opens a program as a choice in the list does.
    var mayStart: () -> Bool = { false }, ask: () -> Void = {}, endAsking: () -> Void = {}, onReady: (ProcessLabChoice) -> Void = { _ in }
    var isOffered: Bool { hands.isOffered }

    private let hands: Hands
    private var work: Task<Void, Never>?, isOver = false
    /// The last one that was at the copy, of any window: one after the other.
    private static var last: Task<Void, Never>?

    init(_ hands: Hands = Hands()) { self.hands = hands }

    /// Only ever by a person: the button and the menu of the bar.
    func press() {
        guard isOffered, !isOver, !isAtWork, mayStart() else { return }
        if hands.isTold() { begin() } else { ask() }
    }
    /// The button Start below the short text.
    func agree() {
        endAsking()
        guard isOffered, !isOver, !isAtWork, mayStart() else { return }
        hands.tell()
        begin()
    }

    /// The window is closed, for good. What was started by then stays, as any program does.
    func stop() {
        isOver = true
        work?.cancel()
    }

    private func begin() {
        (isAtWork, problem) = (true, nil)
        work = Self.after { [weak self] in
            guard let self else { return }
            let why = await run()
            isAtWork = false
            if goesOn { problem = why }
        }
    }
    private static func after(_ act: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let before = last, task = Task { @MainActor in
            await before?.value
            await act()
        }
        last = task
        return task
    }

    private var goesOn: Bool { !isOver && !Task.isCancelled && mayStart() }

    /// Why it did not start; nil: it did, or nobody waits for it any more.
    private func run() async -> String? {
        guard goesOn else { return nil }
        guard let copy = hands.copy, let program = await ByteViewModel.away({ copy.place() }) else { return ProcessLabPracticeWords.notPrepared }
        guard goesOn else { return nil }
        // One that runs is not made anew: a program whose file was replaced cannot be opened.
        let paths = hands.running().compactMap { pid in hands.path(pid).map { (pid: pid, path: $0) } }
        if let ours = paths.first(where: { $0.path == program }) { return open(ours.pid, program) }
        guard paths.isEmpty else { return ProcessLabPracticeWords.other }
        guard await ByteViewModel.away({ await copy.make() }) == program else { return ProcessLabPracticeWords.notPrepared }
        guard goesOn else { return nil }
        let pid: Int32
        do { pid = try await hands.launch(Self.app(of: program)) } catch { return ProcessLabPracticeWords.notStarted }
        return goesOn ? open(pid, program) : nil
    }
    /// The bundle around the program.
    private static func app(of program: String) -> URL {
        URL(fileURLWithPath: program).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// sec-1, E1: macOS may hand back another program with the same identifier. Only the very file of the copy is opened.
    private func open(_ pid: Int32, _ program: String) -> String? {
        guard pid > 0, let started = hands.started(pid), let path = hands.path(pid), hands.started(pid) == started else { return ProcessLabPracticeWords.ended }
        guard path == program else { return ProcessLabPracticeWords.other }
        let id = ProcessIdentity(pid: pid, startSeconds: Int(started / 1_000_000), startMicroseconds: Int32(started % 1_000_000))
        onReady(ProcessLabChoice(id: id, path: path, bundleID: ProcessLabPracticeCopy.identifier, name: ProcessLabPracticeCopy.name))
        return nil
    }

    /// The extension was switched off: the copy goes, if it does not run and `isOff` still holds.
    @discardableResult
    static func takeAway(_ hands: Hands, isOff: @escaping @MainActor () -> Bool) -> Task<Void, Never>? {
        guard let copy = hands.copy else { return nil }
        return after {
            guard isOff(), let program = await ByteViewModel.away({ copy.place(makes: false) }) else { return }
            guard isOff(), !hands.running().contains(where: { hands.path($0) == program }) else { return }
            _ = await ByteViewModel.away { copy.takeAway() }
        }
    }
}

extension ProcessLabPracticeStart.Hands {
    private static let shipped = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(ProcessLabPracticeCopy.program)")
    /// Asked once. In a build that no team signed the lab opens no program at all. Without the memory tool there is no lab to press it in.
    private static let isThere = PortKeeper.systemOwnTeam != nil && FileManager.default.isExecutableFile(atPath: shipped.path)

    /// This Mac. Never under XCTest.
    @MainActor static func live() -> Self {
        guard NSClassFromString("XCTestCase") == nil, isThere,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return Self() }
        return Self(isOffered: true, copy: ProcessLabPracticeCopy(support: support, shipped: shipped),
                    running: { NSRunningApplication.runningApplications(withBundleIdentifier: ProcessLabPracticeCopy.identifier).map(\.processIdentifier) },
                    launch: ProcessLabStarter.live.launch, path: { ProcessStanding.path($0) }, started: { KillProcessSupport.startTime($0) },
                    isTold: { Preferences.processLabPracticeTold }, tell: { Preferences.processLabPracticeTold = true })
    }
}

extension ProcessLabModel {
    func joinPractice() {
        practice.mayStart = { [weak self] in self?.session.state == ProcessLabSession.State.none }
        practice.ask = { [weak self] in self?.open(.practice) }
        practice.endAsking = { [weak self] in self?.close(.practice) }
        practice.onReady = { [weak self] in self?.picker.hand($0) }
    }
}

// MARK: what is seen

/// Beside "No program is open". Nothing where there is no practice program.
struct ProcessLabPracticeButton: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var practice: ProcessLabPracticeStart

    var body: some View {
        if practice.isOffered {
            HStack(spacing: sz(8)) {
                if let problem = practice.problem {
                    Text(problem).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true).help(problem)
                }
                ProcessButton(title: ProcessLabPracticeWords.title, isOn: !practice.isAtWork) { [weak practice] in practice?.press() }
                    .help(ProcessLabPracticeWords.hint).accessibilityHint(ProcessLabPracticeWords.hint)
            }
        }
    }
}

/// The short text before the first time.
struct ProcessLabPracticeSheet: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessLabModel
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 460 * scale, height: 250 * scale) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(10)) {
            Text(ProcessLabPracticeWords.title).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            ForEach([ProcessLabPracticeWords.first, ProcessLabPracticeWords.second], id: \.self) {
                Text($0).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack(spacing: sz(8)) {
                Spacer()
                ProcessButton(title: ProcessLabPracticeWords.cancel) { [weak model] in model?.close(.practice) }
                    .keyboardShortcut(.cancelAction).help("Starts nothing (Escape)")
                ProcessButton(title: ProcessLabPracticeWords.start) { [weak model] in model?.practice.agree() }
                    .keyboardShortcut(.defaultAction).help("Puts the practice program on this Mac and starts it (Return)")
            }
        }
        .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }
}
