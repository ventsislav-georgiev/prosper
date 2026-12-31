import AppKit
import StatsCore
import SwiftUI

extension ProcessLeader {
    /// #3151: how many stand behind the one that is named.
    var more: String { others > 0 ? " and \(others.formatted()) more" : "" }
}

/// #3124: what the status bar can show, in its order. The raw value is what is stored.
enum ProcessStatusField: String, CaseIterable, Sendable {
    case cpu, used, free, count, threads, openFiles, visible, selected, diskRead, diskWritten, topCPU, topDisk, selectedMemory, selectedResident

    static let usual: Set<ProcessStatusField> = [.cpu, .used, .free, .count, .selected]
    /// About the list of the tab Processes: not shown on another tab.
    static let ofTheList: Set<ProcessStatusField> = [.count, .visible, .selected, .selectedMemory, .selectedResident]
    /// Which goes first where there is no room; the others stay.
    static let going: [ProcessStatusField] = [.free, .count, .selectedResident, .selectedMemory, .topDisk, .topCPU, .diskWritten, .diskRead, .visible, .openFiles, .threads]

    var title: String {
        switch self {
        case .cpu: "CPU Usage"
        case .used: "Physical Memory"
        case .free: "Free Memory"
        case .count: "Processes"
        case .threads: "Threads"
        case .visible: "Visible"
        case .selected: "Selected"
        case .diskRead: "Disk Read"
        case .diskWritten: "Disk Written"
        case .topCPU: "Highest CPU"
        case .topDisk: "Highest Disk"
        case .selectedMemory: "Selected Memory"
        case .openFiles: "Open Files"
        case .selectedResident: "Selected Resident"
        }
    }

    var tip: String {
        switch self {
        case .cpu: "How much of all processor cores is in use"
        case .used: "Memory in use: apps, wired and compressed"
        case .free: "Memory that is not in use, or that can be given away at once"
        case .count: "All processes, also those a search hides"
        case .threads: "The threads of all processes together"
        case .visible: "The rows of the list, without those in closed branches"
        case .selected: "How many are selected"
        case .diskRead: "Read from all disks now"
        case .diskWritten: "Written to all disks now"
        case .topCPU: "The program that uses most of the CPU now. 100% is all cores of this Mac"
        case .topDisk: "The program that reads and writes most now"
        case .selectedMemory: "The memory of the selected programs together"
        case .openFiles: "How many files are open on this Mac, as macOS itself counts them"
        case .selectedResident: "The resident memory of the selected programs together. What they share is counted for each of them"
        }
    }

    /// What has to be read for it.
    var reads: ProcessReads {
        switch self {
        case .cpu: .cpuTotal
        case .used, .free: .memoryTotal
        case .threads: .threadTotal
        case .openFiles: .openFileTotal
        case .diskRead, .diskWritten: .diskTotal
        case .topCPU, .topDisk: .coalitions         // without them only the person's own programs can lead
        case .count, .visible, .selected, .selectedMemory, .selectedResident: []
        }
    }

    /// As they were kept. nil, another shape, or only names this version does not know: the usual ones. None at all is a choice.
    static func on(stored: Any?) -> Set<ProcessStatusField> {
        guard let names = stored as? [Any] else { return usual }
        let known = Set(names.compactMap { ($0 as? String).flatMap(ProcessStatusField.init(rawValue:)) })
        return known.isEmpty && !names.isEmpty ? usual : known
    }
}

/// What the status bar shows of the list, besides the numbers of the Mac.
struct ProcessListNumbers: Equatable {
    /// Hidden by the rules of the View menu, and not on the list as the parent of another one.
    var hidden = 0
    var rules: Set<ProcessHideRule> = []
    /// #3231: of so many programs the signer is still being read, for a rule or the search.
    var waiting = 0
    /// nil: no reading yet.
    var visible: Int?
    /// nil: none, or the field is off.
    var topCPU: ProcessLeader?, topDisk: ProcessLeader?
    /// nil: nothing is selected, or macOS tells none of them.
    var selectedMemory: Double?
    /// How many of the selected ones macOS does not tell.
    var untold = 0
    /// #3238: likewise.
    var selectedResident: Double?, untoldResident = 0
    /// #3198: all the selected ones belong to this one.
    var selectedSession: ProcessRowSession?
}

extension ProcessStatusBar {
    /// In their order; without the first `less` of those that give way in a narrow window.
    static func fields(_ numbers: ProcessStatusNumbers, selected: Int, on: Set<ProcessStatusField> = ProcessStatusField.usual, less: Int = 0) -> [Field] {
        let gone = going(on).prefix(less)
        return ProcessStatusField.allCases.compactMap { field in
            guard on.contains(field), !gone.contains(field), field != .selected || selected > 0 else { return nil }
            return Field(id: field.rawValue, text: text(field, numbers, selected), tip: tip(field, numbers.list))
        }
    }

    static func going(_ on: Set<ProcessStatusField>) -> [ProcessStatusField] { ProcessStatusField.going.filter(on.contains) }

    private static func text(_ field: ProcessStatusField, _ numbers: ProcessStatusNumbers, _ selected: Int) -> String {
        let mac = numbers.mac, list = numbers.list, dash = ProcessCellContent.dash, dress = numbers.style.dress     // #3230: only what this app writes
        func rate(_ value: Double?) -> String { value.flatMap { $0.isFinite ? dress(StatsFormat.rateMenu($0)) : nil } ?? dash }
        switch field {
        case .cpu: return "CPU usage: \(dress(mac.cpuText))"
        case .used: return "Physical memory: \(dress(mac.usedText))"
        case .free: return "Free memory: \(dress(mac.freeText))"
        case .count:
            let more = [list.hidden > 0 ? "\(list.hidden.formatted()) hidden" : nil,
                        list.waiting > 0 ? "still reading \(list.waiting.formatted()) signature\(list.waiting == 1 ? "" : "s")" : nil].compactMap { $0 }
            let hidden = more.isEmpty || numbers.processes == nil ? "" : " (\(more.joined(separator: ", ")))"
            return "Processes: \(numbers.processes.map { $0.formatted() } ?? dash)\(hidden)"
        case .threads: return "Threads: \(mac.threads.map { $0.formatted() } ?? dash)"
        case .openFiles: return "Open files: \(mac.openFiles.map { $0.formatted() } ?? dash)"
        case .selectedResident: return "Selected resident: \(list.selectedResident.map { dress(StatsFormat.bytes($0)) } ?? dash)"
        case .visible: return "Visible: \(list.visible.map { $0.formatted() } ?? dash)"
        case .selected: return "Selected: \(selected.formatted())"
        case .diskRead: return "Disk read: \(rate(mac.diskRead))"
        case .diskWritten: return "Disk written: \(rate(mac.diskWritten))"
        case .topCPU: return "Highest CPU: \(leader(list.topCPU) { ProcessFormat.share($0).map(dress) ?? dash })"
        case .topDisk: return "Highest disk: \(leader(list.topDisk) { rate($0) })"
        case .selectedMemory:
            let session = list.selectedSession.flatMap { one in one.memoryText.map { " (all of \(cut(one.shownName)): \(dress($0)))" } } ?? ""
            return "Selected memory: \(list.selectedMemory.map { dress(StatsFormat.bytes($0)) } ?? dash)\(session)"
        }
    }

    private static func cut(_ name: String) -> String { name.count > 24 ? String(name.prefix(23)) + "\u{2026}" : name }

    /// "name (pid): 12.50%". A long name is cut, the number never.
    private static func leader(_ leader: ProcessLeader?, _ text: (Double) -> String) -> String {
        guard let leader else { return ProcessCellContent.dash }
        return "\(cut(ProcessText.shown(leader.name))) (\(leader.id.pid))\(leader.more): \(text(leader.value))"
    }

    private static func tip(_ field: ProcessStatusField, _ list: ProcessListNumbers) -> String {
        switch field {
        case .count where list.hidden > 0:
            "\(field.tip). \(list.hidden.formatted()) hidden by \(ProcessHideRule.names(list.rules)), in the View menu"
        case .selectedMemory where list.untold > 0:
            "\(field.tip). macOS does not tell that of \(list.untold.formatted()) of them"
        case .selectedResident where list.untoldResident > 0:
            "\(field.tip). macOS does not tell that of \(list.untoldResident.formatted()) of them"
        default: field.tip
        }
    }
}

/// Lies over the status bar and takes only the click that opens a menu; every other one goes through.
struct ProcessRightClick: NSViewRepresentable {
    let menu: () -> NSMenu?

    func makeNSView(context: Context) -> ProcessRightClickView { ProcessRightClickView() }
    func updateNSView(_ view: ProcessRightClickView, context: Context) { view.onMenu = menu }
}

final class ProcessRightClickView: NSView {
    var onMenu: () -> NSMenu? = { nil }

    static func opensMenu(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return event.type == .rightMouseDown || event.type == .leftMouseDown && event.modifierFlags.contains(.control)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { Self.opensMenu(NSApp?.currentEvent) ? super.hitTest(point) : nil }
    override func menu(for event: NSEvent) -> NSMenu? { onMenu() }
    override func isAccessibilityElement() -> Bool { false }
}
