import AppKit
import ProsperControl
import ProsperWebBlock
import SwiftUI

/// #3265: the window a page opened (WebWindow, a sign-in), as its tab shows it: a sheet over the whole page area with an address line of its
/// own. The line shows what is on screen, never what was asked for, and the page below gets nothing of the person's hand.
struct AgentWebWindow: Equatable {
    /// Who wanted it. What is not known is nil, and then nothing is said of it and no keyboard goes along.
    struct Opening: Equatable {
        enum Press { case click, key, agent }
        var press: Press?
        /// The host of the frame that asked, when that is of another site than its page.
        var frame: String?
    }
    /// Its view.
    let view: ObjectIdentifier
    /// Scheme, host and port of the page on screen; empty before the first one and for a page without an address.
    var address = ""
    var isLoading = false
    var canGoBack = false
    /// The host of the page that opened it.
    var opener = ""
    var opening = Opening()
    /// The opener moved it after the person typed in it: no keyboard until they click in it.
    var awaitsClick = false

    static let openText = "Window open", crashedText = "The window crashed", notSecure = "Not secure", secure = "Secure connection", loading = "Loading\u{2026}"
    static let close = "Close Window", back = "Back in the window"
    static let emptied = "The page did not answer, so Prosper ended it. Reload opens it again."

    private var url: URL? { URL(string: address) }
    /// Whole, letters outside ASCII as xn--. nil: no page with a host is on screen.
    var host: String? { url.flatMap(WebAddress.host(of:)).map { host in url?.port.map { "\(host):\($0)" } ?? host } }
    var isSecure: Bool { url?.scheme?.lowercased() == "https" }

    private var openersName: String { opener.isEmpty ? "this page" : opener }
    var openedBy: String {
        switch (opening.press == .agent, opening.frame) {
        case (false, nil): "opened by \(openersName)"
        case (false, let frame?): "opened by \(frame) in \(openersName)"
        case (true, nil): "opened by Claude\u{2019}s click in \(openersName)"
        case (true, let frame?): "opened by Claude\u{2019}s click on \(frame) in \(openersName)"
        }
    }
    /// Whether `openedBy` says more than an empty window says anyway.
    private var isOthers: Bool { opening.press == .agent || opening.frame != nil }

    /// The line in words, whole: the tooltip and VoiceOver.
    var spoken: String {
        if let host { return (isSecure ? host : "\(host), \(Self.notSecure)") + ", \(openedBy)" }
        if isLoading { return "\(Self.loading), \(openedBy)" }
        return "Empty window of \(openersName)" + (isOthers ? ", \(openedBy)" : "")
    }

    /// The line as it is drawn: words, then a name that is cut at its front, then what goes first when there is no room.
    var parts: (lead: String, name: String, tail: String) {
        if let host { return ("", host, openedBy) }
        if isLoading { return (Self.loading, "", ", \(openedBy)") }
        return ("Empty window of ", openersName, isOthers ? ", \(openedBy)" : "")
    }
}

/// The window's line, over the top of the sheet. The name on screen comes first and gives way last: who opened it goes first, then Back.
struct AgentWebWindowLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let window: AgentWebWindow
    let back: () -> Void
    let close: () -> Void

    static var height: CGFloat { sz(25) }

    private enum Room { case all, noOpener, noBack }

    var body: some View {
        HStack(spacing: sz(8)) {
            ViewThatFits(in: .horizontal) {
                row(.all).fixedSize()
                row(.noOpener).fixedSize()
                row(.noBack)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            button("xmark", AgentWebWindow.close, close).modifier(AgentPaneProbe(kind: "webWindowClose"))
        }
        .font(Neon.font(11))
        .foregroundStyle(Neon.textSecondary)
        .padding(.horizontal, sz(10))
        .frame(height: Self.height - 1)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1).offset(y: 1) }
        .padding(.bottom, 1)
        // Nothing of the page below shows through or is pressed here.
        .background(ZStack { Neon.bgTop; Neon.card }.contentShape(Rectangle()).onTapGesture {}.accessibilityHidden(true))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AgentWebWindow.openText)
        .modifier(AgentPaneProbe(kind: "webWindowLine"))
    }

    private func row(_ room: Room) -> some View {
        let parts = window.parts
        return HStack(spacing: sz(8)) {
            if window.canGoBack, room != .noBack { button("chevron.left", AgentWebWindow.back, back).modifier(AgentPaneProbe(kind: "webWindowBack")) }
            HStack(spacing: sz(4)) {
                if window.host != nil {
                    if window.isSecure {
                        Image(systemName: "lock").help(AgentWebWindow.secure)
                    } else {
                        Text(AgentWebWindow.notSecure).foregroundStyle(Neon.magenta).lineLimit(1).fixedSize().modifier(AgentPaneProbe(kind: "webWindowNotSecure"))
                    }
                }
                HStack(spacing: 0) {
                    if !parts.lead.isEmpty { Text(verbatim: parts.lead).lineLimit(1).fixedSize() }
                    if !parts.name.isEmpty {
                        Text(verbatim: parts.name).fontWeight(.semibold).lineLimit(1).truncationMode(.head).modifier(AgentPaneProbe(kind: "webWindowHost"))
                    }
                }
                .foregroundStyle(Neon.textPrimary)
                if room == .all, !parts.tail.isEmpty {
                    Text(verbatim: parts.tail).lineLimit(1).padding(.leading, window.host == nil ? -sz(4) : sz(4)).modifier(AgentPaneProbe(kind: "webWindowOpener"))
                }
            }
            .help(window.spoken)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: window.spoken))
        }
    }

    private func button(_ icon: String, _ label: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: icon).frame(width: sz(16), height: sz(18)).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(Neon.textPrimary)
            .help(label)
            .accessibilityLabel(label)
    }
}

/// The sheet: over the whole page area, so that no press meets the page below, with the window's view under the line.
final class AgentWebWindowView: NSView {
    /// The tab whose window it is.
    let id: String
    private(set) weak var shown: NSView?
    /// The window went, by whatever way: told on the next turn.
    var ended: (@MainActor () -> Void)?
    private var isMine = false
    /// Since when it is on screen, in the time of events.
    private var since: TimeInterval?
    /// The page below, and WebKit's mouse areas that are off it meanwhile.
    private weak var page: NSView?
    private var areas: [NSTrackingArea] = []
    /// The same page also while the pane is in no window.
    private weak var below: NSView?

    // The rows replace these.
    static var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// As long as WebHandover takes no press.
    static var pause: () -> TimeInterval = { max(0.5, NSEvent.doubleClickInterval) }

    init(id: String) {
        self.id = id
        super.init(frame: .zero)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The sheet `view` is in.
    static func over(_ view: NSView) -> AgentWebWindowView? { view.superview as? AgentWebWindowView }

    /// A click that was meant for what was here before: it gives no keyboard.
    func isEarly(_ event: NSEvent) -> Bool {
        let now = Self.now()
        return since.map { (event.timestamp > 0 && event.timestamp < now ? event.timestamp : now) < $0 + Self.pause() } ?? true
    }

    override var isOpaque: Bool { true }
    override func draw(_ dirty: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirty.fill()
    }

    func shows(_ view: NSView, over page: NSView?) {
        if view.superview !== self {
            isMine = true
            shown?.removeFromSuperview()
            isMine = false
            (shown, isHidden) = (view, false)
            addSubview(view)
        }
        place()
        below = page
        covers(page)
    }

    /// Its tab shows no window any more.
    func goes() {
        isMine = true
        below = nil
        covers(nil)
        removeFromSuperview()
    }

    private func place() {
        let size = NSSize(width: bounds.width, height: bounds.height - AgentWebWindowLine.height)
        if size.width > 0, size.height > 0, let shown, shown.frame.size != size || shown.frame.origin != .zero { shown.frame = NSRect(origin: .zero, size: size) }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        place()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        since = window == nil ? nil : Self.now()
        // Its pane went, and the page below can come to another. Back with the page still here, nobody else may say so.
        covers(window != nil && below?.superview === superview ? below : nil)
    }

    /// The block took its view away: the sheet goes in the same moment. The keyboard first: AppKit would give that of a hidden view to the next
    /// key view, which can be another pane's.
    override func willRemoveSubview(_ view: NSView) {
        super.willRemoveSubview(view)
        guard !isMine, view === shown, let window else { return }
        if (window.firstResponder as? NSView)?.isDescendant(of: view) == true { window.makeFirstResponder(nil) }
        isHidden = true
        below = nil
        covers(nil)
        DispatchQueue.main.async { [ended] in MainActor.assumeIsolated { ended?() } }
    }

    /// The page goes on running, hears of no move of the mouse (AgentWebPickView.bare) and is not read out.
    private func covers(_ new: NSView?) {
        if page !== new {
            if let page {
                for area in areas where !page.trackingAreas.contains(where: { $0 === area }) { page.addTrackingArea(area) }
                page.setAccessibilityHidden(false)
            }
            (page, areas) = (new, [])
            new?.setAccessibilityHidden(true)
        }
        guard let page else { return }
        let mine = AgentWebPickView.mouseAreas(of: page)
        if !mine.isEmpty { areas = mine }
        for area in mine { page.removeTrackingArea(area) }
    }
}

extension AgentWebPages.Tab {
    /// A crash so soon after the window's end took both: they have one process.
    static let crashesWithin = Duration.seconds(2)

    /// What the tab's own line says of a window.
    var windowWords: String? { window != nil ? AgentWebWindow.openText : windowCrashed ? AgentWebWindow.crashedText : nil }
    /// Its page was ended after its window hung, and nothing took its place.
    var isEmptied: Bool { windowEnded != nil && window == nil && phase == .page && state?.address.isEmpty == true && !isLoading }

    /// The engine's word of now, after `state`. The answer: what VoiceOver says.
    mutating func sees(_ new: AgentWebWindow?, at now: @autoclosure () -> ContinuousClock.Instant) -> String? {
        guard new != window || windowEnded != nil else { return nil }
        let was = window
        window = new
        if let new {
            (windowEnded, windowCrashed) = (nil, false)
            return was?.view == new.view && was?.host == new.host ? nil : "\(AgentWebWindow.openText): \(new.spoken)"
        }
        if was != nil { windowEnded = now() }
        if state?.isCrashed == true {
            guard !windowCrashed, let windowEnded, windowEnded.duration(to: now()) < Self.crashesWithin else { return nil }
            windowCrashed = true
            return AgentWebWindow.crashedText
        }
        windowCrashed = false
        if state?.isLoading == true { windowEnded = nil }   // another page is on its way
        return nil
    }
}

extension AgentWebPages {
    /// The person's Close in its line, and whatever of the tab's line leads its page elsewhere.
    func closeWindow(of id: String) {
        guard let engine, engine.window(of: id) != nil else { return }
        engine.closeWindow(of: id)
        refresh()
    }

    func windowBack(of id: String) {
        engine?.windowBack(of: id)
        refresh()
    }
}
