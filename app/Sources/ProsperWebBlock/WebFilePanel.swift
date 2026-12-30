import AppKit
import ProsperEngineKernel
import WebKit

/// #3223: what a page may get for its upload field, and who gets it.
struct WebFileQuestion: Equatable {
    /// Of the frame that asks: a frame of another site gets the file, not the page around it.
    let host: String
    let several: Bool, folders: Bool

    var message: String { "Choose a file for \(host)" }

    @MainActor init(_ parameters: WKOpenPanelParameters, from frame: WKFrameInfo, on page: String) {
        // A sandboxed frame has no host of its own. A frame written into another one has none in its address either, and may
        // stand in a frame of another site: the page's name alone would name the wrong one.
        let hosts = [frame.securityOrigin.host, frame.request.url.flatMap(WebAddress.host(of:)) ?? "",
                     frame.isMainFrame || page.isEmpty ? page : "an unnamed frame in \(page)"]
        self.init(host: hosts.first { !$0.isEmpty } ?? "this page", several: parameters.allowsMultipleSelection, folders: parameters.allowsDirectories)
    }

    /// The host is whole: a cut one could hide whose it is.
    init(host: String, several: Bool, folders: Bool) {
        (self.host, self.several, self.folders) = (OutsideText.shown(host, max: 300), several, folders)
    }

    @MainActor func sets(_ panel: some WebOpenPanel) {
        (panel.canChooseFiles, panel.canChooseDirectories, panel.allowsMultipleSelection) = (true, folders, several)
        panel.message = message
    }
}

/// What the question sets on the panel; the rows pass a fake.
@MainActor protocol WebOpenPanel: AnyObject {
    var canChooseFiles: Bool { get set }
    var canChooseDirectories: Bool { get set }
    var allowsMultipleSelection: Bool { get set }
    var message: String! { get set }
}
extension NSOpenPanel: WebOpenPanel {}

/// #3223: the file panel of one block, a sheet on its window. At most one is open, and its question gets one answer whatever
/// ends it: WebKit raises an exception when there is none.
@MainActor final class WebFilePanel {
    typealias Answer = @MainActor ([URL]?) -> Void
    /// Shows the panel and gives the call that takes it away. The rows stand in for it.
    static var show: @MainActor (WebFileQuestion, NSWindow, @escaping Answer) -> @MainActor () -> Void = live
    static var isOnScreen: @MainActor (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized }

    private var answer: Answer?, takeAway: (@MainActor () -> Void)?, closing: NSObjectProtocol?
    private weak var window: NSWindow?
    /// Goes up with each question: late news of an older panel answers nothing.
    private var round = 0
    var isOpen: Bool { answer != nil }

    /// `isPersons`: a press of the person led to it. A second question while the panel is open means that WebKit has let go of the
    /// first, whose file would go nowhere: neither gets one. A newer WebKit turns the second down itself and tells nobody.
    func ask(_ question: WebFileQuestion, isPersons: Bool, over view: WebBlockView, _ done: @escaping Answer) {
        if isOpen {
            end()
            return done(nil)
        }
        guard isPersons, let window = view.realWindow, !view.isHeld, !view.isHiddenOrHasHiddenAncestor, Self.isOnScreen(window) else { return done(nil) }
        (answer, self.window) = (done, window)
        round += 1
        let mine = round
        closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
        let away = Self.show(question, window) { [weak self] files in
            guard let self, round == mine else { return }
            takeAway = nil   // it goes by itself
            finish(files)
        }
        if isOpen, round == mine { takeAway = away }
    }

    /// The page, its view or its window goes: no file, and the panel goes too.
    func end() { finish(nil) }

    /// The page's view goes to another window, or to none.
    func follow(_ new: NSWindow?) { if isOpen, new !== window { end() } }

    private func finish(_ files: [URL]?) {
        guard let answer else { return }
        let away = takeAway
        if let closing { NotificationCenter.default.removeObserver(closing) }
        (self.answer, takeAway, closing, window) = (nil, nil, nil, nil)   // first: the panel answers when it is taken away
        away?()
        answer(files)
    }

    /// Never in a test: a real panel would come up on the screen of whoever runs it.
    private static func live(_ question: WebFileQuestion, _ window: NSWindow, _ done: @escaping Answer) -> @MainActor () -> Void {
        guard NSClassFromString("XCTestCase") == nil else {
            done(nil)
            return {}
        }
        let panel = NSOpenPanel()
        question.sets(panel)
        panel.beginSheetModal(for: window) { done($0 == .OK ? panel.urls : nil) }
        return { panel.cancel(nil) }
    }
}
