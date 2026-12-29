import AppKit
import ProsperEngineKernel

// #3280: a file dropped or pasted into a session of another Mac: its path is this Mac's and names nothing there, or
// another file. Only one image is sent (RemoteImage, #3173); any other file is refused with a line.

package enum RemoteFiles {
    /// The types that say a file is here: its address, the old list of names, and a file promised by its app.
    static let types: Set<String> = Set([
        NSPasteboard.PasteboardType.fileURL.rawValue, "NSFilenamesPboardType", "Apple files promise pasteboard type",
        "com.apple.pasteboard.promised-file-url", "com.apple.pasteboard.promised-file-content-type",
    ] + NSFilePromiseReceiver.readableDraggedTypes)
    /// The types of any address, a file's too.
    static let addressTypes: [NSPasteboard.PasteboardType] = [.URL, .init("NSURLPboardType"), .init("Apple URL pasteboard type")]

    /// `pb` holds a file or a folder in any of its items. A web link or a text is none.
    @MainActor
    package static func isIn(_ pb: NSPasteboard) -> Bool {
        let items = pb.pasteboardItems ?? []
        let held = (pb.types ?? []) + items.flatMap(\.types)
        if held.contains(where: { types.contains($0.rawValue) }) { return true }
        let read = pb.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        return read.contains(where: \.isFileURL) || items.contains { item in
            addressTypes.contains { item.string(forType: $0)?.lowercased().hasPrefix("file:") == true }
        }
    }

    /// `mac`: as the session's row shows it.
    package static func refusal(dropped: Bool, mac: String) -> String {
        "Files cannot be \(dropped ? "dropped" : "pasted") into a session on \(OutsideText.shown(mac)) yet. Nothing was typed."
    }
}
