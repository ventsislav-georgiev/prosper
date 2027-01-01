import AppKit
import StatsCore

/// #3562: the ways from the Memory page to the bytes of a region: an entry in the menu of a row, and Command-Return.
extension ProcessDetailModel {
    static let showBytes = "Show Bytes\u{2026}", oneRegion = "Select one region.", mapIsOld = "The list has changed. Refresh it first."

    func join(_ windows: ProcessBytesWindows) {
        memory.items = { [weak self, weak windows] rows in
            guard let self, let windows, windows.desk.isOffered else { return [] }
            let why = whyNoBytes(rows, windows), item = ProcessMenuItem(title: Self.showBytes) { [weak self, weak windows] in
                if let self, let windows { memory.notSaved = openBytes(rows, windows) }
            }
            (item.keyEquivalent, item.keyEquivalentModifierMask) = ("\r", .command)
            (item.isEnabled, item.toolTip) = (why == nil, why ?? "Shows the memory of this region, after you say yes (\u{2318}Return)")
            return [item]
        }
        memory.onCommandReturn = { [weak self, weak windows] rows in
            guard let self, let windows, windows.desk.isOffered else { return false }
            memory.notSaved = openBytes(rows, windows)
            return true
        }
    }

    private func openBytes(_ rows: [PlainListRow], _ windows: ProcessBytesWindows) -> String? {
        if let why = whyNoBytes(rows, windows) { return why }
        guard let region = region(rows), let map = memoryReader.reading, let path = state.row.path else { return Self.mapIsOld }
        return windows.open(ProcessLabChoice(id: id, path: path, bundleID: state.bundle.value?.identifier, name: state.row.shownName), region, in: map, readMap: memoryReader.map)
    }

    private func region(_ rows: [PlainListRow]) -> StatsCore.MemoryRegion? {
        guard let at = rows.first?.span?.lowerBound else { return nil }
        return memoryReader.reading?.regions.first { $0.address == at }
    }

    /// As far as it is known before anybody asks; the tool's answer decides.
    private func whyNoBytes(_ rows: [PlainListRow], _ windows: ProcessBytesWindows) -> String? {
        if !windows.desk.isOn { return ProcessMemoryDesk.isOff }
        if ended != nil { return ProcessLabRefusal.ended.words }
        let row = state.row, signing = state.facts.value?.signing.value
        let no = ProcessLabRefusal.of(ProcessLabSeen(id: row.id, user: row.userID, name: row.name, path: row.path), me: getpid(), user: windows.user, home: nil) { signing.map { .known($0) } ?? .unknown }
        // Its signature is not read yet: nothing is known against it.
        if let no, no != .unreadable || row.path == nil { return no.words }
        guard rows.count == 1, let one = rows.first else { return Self.oneRegion }
        if one.option == ProcessMemoryOption.hideFree.rawValue || region(rows)?.use == .reserved { return ProcessBytesModel.nothing }
        return nil
    }
}
