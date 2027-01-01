import AppKit
@testable import LuaRuntime
@testable import ProsperApp
import XCTest

/// #3546: the scripts over a folder of the row's own, with runners that wait until they are stopped, a pause that ends by hand,
/// and a clipboard that is a list.
@MainActor
final class ScriptsRig {
    final class Hands { var copied: [String] = [], kept: [ProcessLabScriptsKept] = [], times: [ScriptHandTime] = [], pauses: [(seconds: Double, run: @MainActor () -> Void, isOff: () -> Bool)] = [] }
    /// A disk that is full behind so many bytes.
    final class Disk: @unchecked Sendable { var free = Int.max }       // the main thread's
    let folder: ProcessLabScriptsFolder, scripts: ProcessLabScripts, hands = Hands(), disk = Disk()

    init(_ url: URL, kept: ProcessLabScriptsKept = .init(), holds: Bool = true, calls: [ProcessLabScriptCall] = ProcessLabScriptCall.basic) {
        let hands = hands, disk = disk, places = ProcessLabScriptPlaces()
        var folder = ProcessLabScriptsFolder(url: url)
        folder.put = { file, bytes, count in
            guard disk.free > 0 else { errno = ENOSPC; return -1 }
            let n = Darwin.write(file, bytes, min(count, disk.free))
            if n > 0, disk.free != .max { disk.free -= n }
            return n
        }
        self.folder = folder
        scripts = ProcessLabScripts(folder: folder, calls: calls, kept: kept, keep: { hands.kept.append($0) }, makeRunner: { calls in
            ProcessLabScriptRunner(calls: calls, limits: .init(round: .seconds(3_600)), places: places) {
                let time = ScriptHandTime(holds: holds)
                hands.times.append(time)
                return time
            }
        }, later: { seconds, run in
            final class Off { var isOff = false }
            let off = Off()
            hands.pauses.append((seconds, run, { off.isOff }))
            return { off.isOff = true }
        }, copyText: { hands.copied.append($0) })
    }

    var chosen: ProcessLabScriptsItem { get throws { try XCTUnwrap(scripts.chosen) } }
    var names: [String] { scripts.items.map(\.name) }
    /// What lies on the disk.
    func file(_ name: String) -> String? { try? String(contentsOf: folder.url.appendingPathComponent(name + ".lua"), encoding: .utf8) }
    func put(_ text: String, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.url.appendingPathComponent(name + ".lua"))
    }
    func type(_ text: String, at place: Int = 0, instead length: Int = 0) throws {
        try chosen.text.storage.replaceCharacters(in: NSRange(location: place, length: length), with: NSAttributedString(string: text, attributes: chosen.text.looks))
    }
    /// The pauses that were not broken off are over.
    func pass() {
        let all = hands.pauses
        hands.pauses = []
        for one in all where !one.isOff() { one.run() }
    }
    func run(_ text: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let item = try chosen
        try type(text, instead: item.text.storage.length)
        scripts.run()
        await until("the end or a wait", file: file, line: line) { item.state == .waiting || !item.state.isActive }
        await settle()
    }
    func settle() async { for _ in 0..<4 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }

    /// The window, never on screen.
    func window(_ session: ProcessLabSession) throws -> (ProcessLabScriptsWindow, ProcessLabNSWindow) {
        _ = ThemeStore.shared
        let held = ProcessLabScriptsWindow(scripts, session)
        (held.present, held.rememberFrame, held.isCovered, held.isKey, held.find) = ({ _ in }, { _ in }, { _ in false }, { _ in true }, { _ in })
        held.show()
        let window = try XCTUnwrap(held.window as? ProcessLabNSWindow)
        window.contentView?.layoutSubtreeIfNeeded()
        return (held, window)
    }
    static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
}
