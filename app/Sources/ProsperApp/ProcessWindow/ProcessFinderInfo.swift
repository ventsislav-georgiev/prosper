import AppKit

/// #3237: the Finder's own window about a file. It is one of the services that the Finder offers to all programs (NSServices in
/// its Info.plist), so no Apple event is sent and macOS asks no question. The path goes over a pasteboard made for this one call.
enum ProcessFinderInfo {
    static let service = "Finder/Show Info"
    private static let names = NSPasteboard.PasteboardType("NSFilenamesPboardType")

    /// false: the Finder did not take it, or there is no such service.
    @MainActor static func show(_ file: URL) -> Bool {
        guard NSClassFromString("XCTestCase") == nil else { return false }
        return show(file) { NSPerformService(service, $0) }
    }

    @MainActor static func show(_ file: URL, _ perform: (NSPasteboard) -> Bool) -> Bool {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes([names], owner: nil)
        return board.setPropertyList([file.path], forType: names) && perform(board)
    }
}
