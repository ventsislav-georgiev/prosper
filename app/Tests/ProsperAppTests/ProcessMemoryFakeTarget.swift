import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3050: made-up memory. Changed by the test between scans, or from `onRead` with one worker.
final class FakeTarget: TargetMemory, @unchecked Sendable {
    static let page = 16_384
    let pageSize = FakeTarget.page
    private let lock = NSLock()
    private var segments: [(start: UInt64, bytes: [UInt8])]
    private var badPages: Set<UInt64> = []
    private var readCount = 0
    private var gone = false
    /// Answers with the part in front of a bad place instead of a fault.
    var isShort = false
    /// Called before each read with its number, from 1 on.
    var onRead: @Sendable (Int) -> Void = { _ in }

    init(_ segments: [(start: UInt64, bytes: [UInt8])]) { self.segments = segments }

    convenience init(pages: Int, at start: UInt64 = 0x10000) {
        self.init([(start, [UInt8](repeating: 0, count: pages * Self.page))])
    }

    var reads: Int { lock.withLock { readCount } }
    func end() { lock.withLock { gone = true } }
    func spoil(page address: UInt64) { lock.withLock { _ = badPages.insert(address) } }
    func replace(_ new: [(start: UInt64, bytes: [UInt8])]) { lock.withLock { segments = new } }

    func put<T: BitwiseCopyable>(_ value: T, at address: UInt64) {
        lock.withLock {
            for index in segments.indices where address >= segments[index].start {
                let offset = Int(address - segments[index].start)
                guard offset + MemoryLayout<T>.size <= segments[index].bytes.count else { continue }
                segments[index].bytes.withUnsafeMutableBytes { $0.storeBytes(of: value, toByteOffset: offset, as: T.self) }
            }
        }
    }

    func regions() throws(ReadFault) -> [MemoryRegion] {
        let (isGone, segments) = lock.withLock { (gone, self.segments) }
        if isGone { throw .targetGone }
        return segments.map { MemoryRegion(start: $0.start, size: UInt64($0.bytes.count)) }
    }

    func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        let number = lock.withLock { readCount += 1; return readCount }
        onRead(number)
        let (isGone, segments, bad) = lock.withLock { (gone, self.segments, badPages) }
        if isGone { throw .targetGone }
        var done = 0
        while done < buffer.count {
            let place = address + UInt64(done), page = place - place % UInt64(Self.page)
            guard !bad.contains(page), let segment = segments.first(where: {
                place >= $0.start && place < $0.start + UInt64($0.bytes.count)
            }) else { break }
            let offset = Int(place - segment.start)
            // Page by page, only where some are bad.
            let most = bad.isEmpty ? Int.max : Int(page + UInt64(Self.page) - place)
            let count = min(buffer.count - done, segment.bytes.count - offset, most)
            segment.bytes.withUnsafeBytes { bytes in
                UnsafeMutableRawBufferPointer(rebasing: buffer[done..<done + count])
                    .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + count]))
            }
            done += count
        }
        if done < buffer.count, !isShort { throw .unreadable }
        return done
    }
}

/// A value several threads share.
final class Shared<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var held: T
    init(_ value: T) { held = value }
    var value: T {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
    func change<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&held) } }
}

/// Holds one read until the test lets it go, never longer than a minute.
final class ReadStop: Sendable {
    private let reached = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
    func hold() {
        reached.signal()
        _ = go.wait(timeout: .now() + 60)
    }
    func waitUntilHeld() -> Bool { reached.wait(timeout: .now() + 60) == .success }
    func letGo() { go.signal() }
}

extension XCTestCase {
    /// Pieces of 4 pages, one worker, a disk with room.
    func scanSettings(_ folder: URL, workers: Int = 1) -> ScanSettings {
        var settings = ScanSettings(folder: folder, workers: workers, freeSpace: { 1 << 50 })
        settings.pieceSize = 4 * FakeTarget.page
        return settings
    }

    func scanRule(_ kind: RuleKind, _ text: String = "", type: ValueType = .int32) throws -> ScanRule {
        try ScanRule(kind, type: type, text: text, locale: Locale(identifier: "en_US"))
    }

    /// The answer of a scan; an XCTest failure and nil when none comes.
    func ending(_ start: (@escaping @Sendable (ScanEnd) -> Void) throws -> Void) rethrows -> ScanEnd? {
        let end = Shared<ScanEnd?>(nil)
        let done = expectation(description: "done")
        try start { end.value = $0; done.fulfill() }
        wait(for: [done], timeout: 120)
        return end.value
    }

    func first(_ session: ScanSession, _ rule: ScanRule, step: Int? = nil) throws -> ScanEnd? {
        try ending { try session.first(rule, step: step, done: $0) }
    }

    func next(_ session: ScanSession, _ rule: ScanRule) throws -> ScanEnd? {
        try ending { try session.next(rule, done: $0) }
    }

    func addresses(_ session: ScanSession) throws -> [UInt64] {
        try session.result?.places(from: 0, limit: .max).map(\.address) ?? []
    }
}
