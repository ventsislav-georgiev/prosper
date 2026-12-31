import Foundation

// #3410: what was changed in another program and how it was before, written out as kinds and counts. As SizesOnly of
// ProcessMemoryCore, which this target does not link (it links nothing).

protocol MarkSizesOnly: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var sizes: String { get }
}

extension MarkSizesOnly {
    package var description: String { "\(Self.self)(\(sizes))" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["sizes": sizes]) }
}

extension Mark: MarkSizesOnly {
    package var sizes: String {
        switch self {
        case .code(_, let ours): "code, \(ours.count) bytes"
        case .protection: "protection"
        case .register: "register"
        case .newThreads: "new threads"
        case .step: "step"
        case .threadHandler: "thread handler"
        }
    }
}
extension MarkState: MarkSizesOnly {
    package var sizes: String {
        switch self {
        case .bytes(let bytes): "\(bytes.count) bytes"
        case .protection: "protection"
        case .slot: "slot"
        case .step: "step"
        case .handler: "handler"
        }
    }
}
extension MarkSlot: MarkSizesOnly { package var sizes: String { isOn ? "on" : "off" } }
extension MarkRegisters: MarkSizesOnly { package var sizes: String { "\(stops.count) stops, \(watches.count) watches" } }
extension MarkHandler: MarkSizesOnly { package var sizes: String { isDead ? "dead" : "a handler" } }
extension MarkPart: MarkSizesOnly { package var sizes: String { old.sizes } }
extension MarkChange: MarkSizesOnly { package var sizes: String { "one change" } }
extension MarkJournal: MarkSizesOnly { package var sizes: String { "\(parts.count) parts" } }
extension MarkToolWord: MarkSizesOnly {
    package var sizes: String {
        if case .note(_, let marks) = self { "note, \(marks.count) marks" } else { "a word" }
    }
}
extension MarkTakeBack: MarkSizesOnly { package var sizes: String { "\(waiting.count) waiting" } }
extension MarkTool: MarkSizesOnly { package var sizes: String { "\(journal.parts.count) parts" } }
extension MarkCleaner: MarkSizesOnly { package var sizes: String { "\(takeBack.journal.parts.count) parts" } }
