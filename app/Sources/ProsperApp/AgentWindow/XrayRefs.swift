import Foundation
import ProsperDCH

/// #2695 (phase 5c3): XrayRefs and its parse are ProsperDCH's (ProsperDCH/Xray/XrayRefsParse.swift); the drawn row stays
/// here (XrayMemoryRow.shortPath).

/// One Refs row as drawn and spoken: the ref (a file relative to the cwd, else with ~), its title faint, its count.
struct XrayRefRow: Equatable {
    let text: String
    let title: String
    let count: String
    let bold: Bool
    let spoken: String

    static func kind(_ s: XrayRefs.Shape?) -> String {
        switch s {
        case .issue: "Issue"
        case .pull: "Pull request"
        case .ticket: "Ticket"
        case .commit: "Commit"
        case .file: "File"
        case .url: "Link"
        case .term: "Term"
        case nil: "Ref"
        }
    }

    /// `complete` false: dch's counts are lower bounds, so "\u{2265}" goes before them.
    init(_ e: XrayRefs.Entry, complete: Bool, home: String, cwd: String?) {
        // dch keys a file absolute against the cwd (`file:/...`); the text is as written
        let path = e.key.hasPrefix("file:/") ? String(e.key.dropFirst(5)) : e.text
        text = e.shape == .file ? XrayMemoryRow.shortPath(path, home: home, cwd: cwd) : e.text
        title = e.title
        count = (complete ? "" : "\u{2265}") + "\(e.count)"
        bold = e.defined || e.count >= 2
        let mentions = (complete ? "" : "at least ") + "\(e.count) mention\(e.count == 1 ? "" : "s")"
        spoken = [Self.kind(e.shape) + " " + text, title, mentions].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
