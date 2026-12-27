import AppKit
import StatsCore

/// #3088: the icons of the name column, one for each app and shared by its rows. They are fetched and drawn at their
/// size off the main thread; until one is there, and for a program that is in no app, a row shows the general picture.
/// It lives and ends with the window's table.
@MainActor
final class ProcessIcons {
    /// nil: the app is gone, or its icon is not asked for. Never called on the main thread.
    typealias Fetch = @Sendable (_ app: String, _ pixels: Int) -> CGImage?
    static let mostKept = 300, mostAtOnce = 3

    /// The same for every row, at every size: a symbol, so nothing is fetched for it.
    static let general = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil) ?? NSImage()

    /// An app's icon has come.
    var onCome: (() -> Void)?

    private struct Entry {
        var image: NSImage?                 // nil: on its way, or there is none
        var used: Int
    }
    private static let work = DispatchQueue(label: "eu.illegible.prosper.process-icons", qos: .utility, attributes: .concurrent)
    private let fetch: Fetch
    private let mostKept: Int
    private var entries: [String: Entry] = [:]
    private var waiting: [String] = []
    private var running = 0, uses = 0
    private var points: CGFloat = 0
    /// Goes up with a new size; an icon of an older one is dropped.
    private var generation = 0

    init(fetch: @escaping Fetch = ProcessIcons.usual, mostKept: Int = ProcessIcons.mostKept) {
        (self.fetch, self.mostKept) = (fetch, mostKept)
    }

    var keptCount: Int { entries.count }

    /// Icons of another size are given up.
    func use(points: CGFloat) {
        guard points != self.points else { return }
        self.points = points
        generation += 1
        entries = [:]
        waiting = []
    }

    func image(for program: String?) -> NSImage {
        guard let app = program.flatMap(ProcessBundle.app) else { return Self.general }
        uses += 1
        if entries[app] != nil {
            entries[app]?.used = uses
            return entries[app]?.image ?? Self.general
        }
        // Far more than fit on a screen, so the longest unused one is not on it.
        if entries.count >= mostKept, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries[oldest] = nil
            waiting.removeAll { $0 == oldest }
        }
        entries[app] = Entry(image: nil, used: uses)
        waiting.append(app)
        next()
        return Self.general
    }

    /// A fetch that hangs keeps one of the `mostAtOnce` places; the others go on.
    private func next() {
        while running < Self.mostAtOnce, !waiting.isEmpty {
            let app = waiting.removeFirst(), points = points, generation = generation, fetch = fetch
            running += 1
            Self.work.async { [weak self] in
                let picture = fetch(app, Int((points * 2).rounded(.up)))
                Task { @MainActor [weak self] in self?.came(app, picture, points, generation) }
            }
        }
    }

    private func came(_ app: String, _ picture: CGImage?, _ points: CGFloat, _ generation: Int) {
        running -= 1
        if generation == self.generation, let picture, entries[app] != nil {
            entries[app]?.image = NSImage(cgImage: picture, size: NSSize(width: points, height: points))
            onCome?()
        }
        next()
    }

    // MARK: this Mac

    /// A test run fetches no real icon.
    nonisolated static let usual: Fetch = { app, pixels in
        NSClassFromString("XCTestCase") == nil ? real(app, pixels) : nil
    }

    /// Not for an app that is gone, for which macOS gives a blank page, nor for one in a guarded folder.
    nonisolated private static func real(_ app: String, _ pixels: Int) -> CGImage? {
        guard !ProcessBundle.isGuarded(app), FileManager.default.fileExists(atPath: app),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: app)
        NSGraphicsContext.saveGraphicsState()           // of this thread only
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        return context.makeImage()
    }
}
