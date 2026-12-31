import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// A made-up program: answers when it is told to.
final class KeptTableFakeSource: KeptTableSource, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<KeptTableAnswer, Never>] = []
    private var _asked: [[KeptReads.Piece]] = [], _onMain = false, _values: [UInt64: [UInt8]] = [:], _isHeld = false

    var asked: [[KeptReads.Piece]] { lock.withLock { _asked } }
    var wasOnMain: Bool { lock.withLock { _onMain } }
    /// What lies where; another place cannot be read.
    var values: [UInt64: [UInt8]] {
        get { lock.withLock { _values } }
        set { lock.withLock { _values = newValue } }
    }
    /// Answers wait for `answer`.
    var isHeld: Bool {
        get { lock.withLock { _isHeld } }
        set { lock.withLock { _isHeld = newValue } }
    }

    func read(_ pieces: [KeptReads.Piece]) async -> KeptTableAnswer {
        let isMain = pthread_main_np() != 0
        let now: KeptTableAnswer? = lock.withLock {
            _asked.append(pieces)
            _onMain = _onMain || isMain
            return _isHeld ? nil : .values(pieces.map { _values[$0.address] })
        }
        if let now { return now }
        return await withCheckedContinuation { next in lock.withLock { waiting.append(next) } }
    }

    var isWaitedFor: Bool { lock.withLock { !waiting.isEmpty } }
    func answer(_ answer: KeptTableAnswer) {
        let all = lock.withLock { let all = waiting; waiting = []; return all }
        for next in all { next.resume(returning: answer) }
    }
}

/// The half second between two readings: it ends when it is told to, or when its task is cancelled.
final class KeptTableFakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ticks = 0, _waits = 0

    var waits: Int { lock.withLock { _waits } }
    func tick() { lock.withLock { ticks += 1 } }
    func wait() async throws {
        lock.withLock { _waits += 1 }
        while !lock.withLock({ if ticks > 0 { ticks -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
    }
}

@MainActor
final class KeptTableRig {
    let clock = KeptTableFakeClock(), source = KeptTableFakeSource(), undo = UndoManager()
    let model: KeptTableModel
    var clipboard: String?

    init(_ list: KeptList = KeptList()) {
        let clock = clock
        model = KeptTableModel(list, locale: Locale(identifier: "en_US")) { try await clock.wait() }
        undo.groupsByEvent = false
        model.clipboard = KeptTableClipboard(read: { [unowned self] in clipboard }, write: { [unowned self] in clipboard = $0 })
    }

    static func row(_ name: String, _ address: UInt64, _ kind: ValueType = .uint8, _ choices: [KeptChoice] = [], color: KeptColor? = nil) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: .address(address), kind: kind, show: .usual, choices: choices), color: color)
    }

    /// One act as one event of the app: one group of the undo manager.
    func event<T>(_ body: () -> T) -> T {
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        return body()
    }

    func eventually(_ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what)
    }

    func names(_ parent: KeptID? = nil) -> [String] { (model.children[parent] ?? []).map { model.list[$0]?.name ?? "?" } }
}
