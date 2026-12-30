import Foundation
import StatsCore
import SwiftUI

/// #3130: the columns of the Open Files page, in their usual order. The raw value is what is stored.
enum ProcessFileColumn: String, CaseIterable, Sendable {
    case kind, name, access, number, position, size, exec

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: kind.rawValue, ascending: true), then = PlainListLayout.Sort(column: name.rawValue, ascending: true)

    private var column: PlainListColumn {
        switch self {
        case .kind: PlainListColumn(id: rawValue, title: "Kind", hint: "What it is.", width: 104)
        case .name: PlainListColumn(id: rawValue, title: "Name", hint: "The path of a file, the addresses of a socket. Pipes and queues have none.", width: 240, isWide: true, isCutInMiddle: true)
        case .access: PlainListColumn(id: rawValue, title: "Access", hint: "What the program can do with it.", width: 92)
        case .number: PlainListColumn(id: rawValue, title: "Number", hint: "The number that the program uses for it: its file descriptor.", width: 74, isRight: true)
        case .position: PlainListColumn(id: rawValue, title: "Position", hint: "Where in the file the program reads or writes next.", width: 82, isRight: true, isUsual: false)
        case .size: PlainListColumn(id: rawValue, title: "Size", hint: "The size of the file now.", width: 78, isRight: true, isUsual: false)
        case .exec: PlainListColumn(id: rawValue, title: "Kept on exec", hint: "It stays open when the program turns into another one.", width: 104, isUsual: false)
        }
    }

    func cell(_ file: ProcessOpenFile) -> PlainListCell {
        func bytes(_ value: Int64?, _ why: String) -> PlainListCell {
            value.map { PlainListCell(StatsFormat.bytes(Double($0)), Double($0), hint: "\($0.formatted()) bytes") } ?? PlainListCell(unknown: why)
        }
        switch self {
        case .kind: return PlainListCell(file.kind.title(file.detail), Double(file.kind.rawValue), hint: file.hint)
        case .name:
            let name = file.shownName
            return name.isEmpty ? PlainListCell(none: file.kind == .file || file.kind == .folder ? "macOS does not tell its path." : "It has no name.") : PlainListCell(name)
        case .access:
            guard let canRead = file.canRead, let canWrite = file.canWrite else { return PlainListCell(unknown: "macOS does not tell this.") }
            return PlainListCell(canRead ? canWrite ? "Read, write" : "Read" : canWrite ? "Write" : "None", hint: file.isAppending ? "What it writes goes to the end of the file." : nil)
        case .number: return PlainListCell(String(file.number), Double(file.number))
        case .position: return bytes(file.position, "Only a file has a position.")
        case .size: return bytes(file.size, "Only a file and shared memory have a size.")
        case .exec: return file.isKeptOnExec.map { PlainListCell($0 ? "Yes" : "No") } ?? PlainListCell(unknown: "macOS does not tell this.")
        }
    }
}

extension ProcessOpenFile.Kind {
    func title(_ detail: ProcessOpenFile.Detail?) -> String {
        switch self {
        case .file: "File"
        case .folder: "Folder"
        case .socket: "Socket"
        case .pipe: "Pipe"
        case .sharedMemory: "Shared memory"
        case .device: "Device"
        case .queue: "Queue"
        case .other: if case .unknown(let number) = detail { "Other (\(number))" } else { "Other" }
        }
    }
}

extension ProcessOpenFile {
    /// One line, without characters that hide or turn text.
    var shownName: String { socket.map { $0.line ?? "" } ?? ProcessText.shown(name) }

    fileprivate var hint: String? {
        switch detail {
        case .link: return "A symbolic link that is open itself, not the file it leads to."
        case .semaphore: return "A semaphore: with it programs wait for each other."
        case .fileEvents: return "macOS tells the program here which files change."
        case .networkPolicy: return "Rules for the network connections of the program."
        case .channel, .nexus: return "A fast path to the network."
        case .appleTalk: return "An AppleTalk socket."
        case .unknown(let number): return "A kind that Prosper does not know (\(number))."
        case nil: break
        }
        switch kind {
        case .pipe: return "What one end writes, the other end reads."
        case .queue: return "The program waits here for events."
        case .socket:
            guard let family = socket?.family else { return nil }
            return switch family {
            case .local: "It connects programs on this Mac."
            case .system: "It connects the program with macOS."
            case .other(let number): "A socket of the family \(number)."
            case .ipv4, .ipv6: nil
            }
        default: return nil
        }
    }
}

extension ProcessSocket {
    /// nil: it has nothing that tells it from another one.
    var line: String? {
        let state = switch self.state {
        case .listening: "listening"
        case .connecting: "connecting"
        case .connected: "connected"
        case .closedByTheOther: "closed by the other side"
        case .closing: "closing"
        case .notConnected: "not connected"
        }
        let far = remote.map { " to \($0.text)" } ?? ""
        switch (family, kind) {
        case (.ipv4, .tcp), (.ipv6, .tcp): return "TCP\(local.map { " \($0.text)" } ?? "")\(far), \(state)"
        case (.ipv4, _), (.ipv6, _):
            // Without a connection there is nothing to say of its state: it can send all the same.
            let name = if case .other(let number) = kind { "IP protocol \(number)" } else { "UDP" }
            return "\(name)\(local.map { " \($0.text)" } ?? "")\(far)\(self.state == .notConnected ? "" : ", \(state)")"
        case (.local, _):
            let own = ProcessText.shown(path), other = ProcessText.shown(remotePath)
            return own.isEmpty && other.isEmpty ? nil : "Local\(own.isEmpty ? "" : " \(own)")\(other.isEmpty ? "" : " to \(other)"), \(state)"
        case (.system, _):
            let name = ProcessText.shown(path)
            return name.isEmpty ? nil : "macOS \(name)"
        case (.other, _): return nil
        }
    }
}

extension ProcessSocket.Address {
    var text: String { "\(isAny ? "*" : host.contains(":") ? "[\(host)]" : host):\(port == 0 ? "*" : String(port))" }
}

/// What the page shows beside the rows.
enum ProcessFilesState: Equatable, Sendable {
    case late, given(status: String, hint: String, isEmpty: Bool), not(String)
    /// #3303: a reading is on the page.
    var isGiven: Bool { if case .given = self { true } else { false } }

    init(_ reading: ProcessFileReading) {
        var counts: [ProcessOpenFile.Kind: Int] = [:]
        for file in reading.files { counts[file.kind, default: 0] += 1 }
        func count(_ kinds: [ProcessOpenFile.Kind], _ one: String, _ many: String) -> String? {
            let sum = kinds.reduce(0) { $0 + (counts[$1] ?? 0) }
            return sum == 0 ? nil : "\(sum.formatted()) \(sum == 1 ? one : many)"
        }
        let parts = [count([.file, .folder], "file", "files"), count([.socket], "socket", "sockets"),
                     count([.pipe, .sharedMemory, .device, .queue, .other], "other", "other")].compactMap { $0 }
        let shown = reading.files.count, all = reading.isCut ? "Showing \(shown.formatted()) of more than \(reading.total.formatted()) open" : shown < reading.total ? "Showing \(shown.formatted()) of \(reading.total.formatted()) open" : "\(shown.formatted()) open"
        self = .given(status: "\(all): \(parts.joined(separator: ", "))",
                      hint: ProcessOpenFile.Kind.allCases.compactMap { kind in counts[kind].map { "\(kind.title(nil)): \($0.formatted())" } }.joined(separator: "\n"), isEmpty: shown == 0)
    }

    var status: String { if case .given(let status, _, false) = self { status } else { "" } }
    var hint: String { if case .given(_, let hint, false) = self { hint } else { "" } }
    /// In place of the rows.
    var instead: String? {
        switch self {
        case .late: "Reading the open files\u{2026}"
        case .given(_, _, let isEmpty): isEmpty ? "There are no open files to display." : nil
        case .not(let why): why
        }
    }
}

/// One reading as rows; made off the main thread.
struct ProcessFileRows: Equatable, Sendable {
    let rows: [PlainListRow], state: ProcessFilesState

    init(_ reading: ProcessFileReading) {
        rows = reading.files.map { file in
            let cells = ProcessFileColumn.allCases.map { $0.cell(file) }, name = file.shownName, access = ProcessFileColumn.access.cell(file)
            let spoken = [name, file.kind.title(file.detail), access.order == .unknown ? "" : access.text].filter { !$0.isEmpty }.joined(separator: ", ")
            var row = PlainListRow(id: file.id, cells: cells, spoken: spoken)
            row.isUnnamed = name.isEmpty
            if file.isPath { (row.path, row.canOpen) = (file.name, file.kind == .file || file.kind == .folder) }
            return row
        }
        state = ProcessFilesState(reading)
    }
}

struct ProcessFilesPage: View {
    @ObservedObject var live: ProcessDetailLive
    let list: PlainList

    var body: some View { PlainListView(list: list, instead: live.files.instead, status: live.files.status, statusHint: live.files.hint) }
}
