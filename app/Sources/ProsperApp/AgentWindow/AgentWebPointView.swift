import AppKit
import ProsperWebBlock
import SwiftUI

/// #2954: over the page in front while an agent points at a part of it (web.point): a ring around that part and a card with the agent's
/// words. All but the card is only drawn: the mouse, the wheel and the keyboard are the page's, for the person is meant to press the part.
/// The page tells of nothing, so it is asked where the part is, one question at a time.
final class AgentWebPointView: NSView {
    let id: String
    private(set) var told: WebPointing
    private weak var pages: AgentWebPages?
    /// Where the part is; nil: not known yet, or nothing of it can be seen.
    private(set) var place: CGRect?
    /// Four times a second, only in a window on screen.
    private(set) var timer: Timer?
    /// The one on its way.
    private(set) var question: Task<Void, Never>?
    /// The page was scrolled or got another size since that one was asked.
    private var isNew = false
    /// Until then a page that did not answer is left alone, as under AgentWebPickView.
    private var restsUntil: ContinuousClock.Instant?
    let card: AgentWebPointCardHost
    /// Only to measure the card.
    private let ruler: NSHostingController<AgentWebPointCard>
    private var sizes: [CGFloat: CGSize] = [:]

    // The rows replace it.
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }

    init(id: String, told: WebPointing, pages: AgentWebPages) {
        (self.id, self.told, self.pages) = (id, told, pages)
        let content = Self.content(told, id, pages)
        (card, ruler) = (AgentWebPointCardHost(rootView: content), NSHostingController(rootView: content))
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        card.sizingOptions = []
        card.safeAreaRegions = []
        ruler.safeAreaRegions = []
        card.isHidden = true
        addSubview(card)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private static func content(_ told: WebPointing, _ id: String, _ pages: AgentWebPages?) -> AgentWebPointCard {
        AgentWebPointCard(note: told.note) { [weak pages] in pages?.endPointing(id, told.number) }
    }

    /// The one over `page`.
    static func over(_ page: NSView) -> AgentWebPointView? { page.superview?.subviews.lazy.compactMap { $0 as? AgentWebPointView }.first }

    // MARK: coming and going

    /// With every update of the pane.
    func tells(_ new: WebPointing) {
        if new != told {
            stop()   // an answer on its way is about the one before
            (told, place, restsUntil) = (new, nil, nil)
            let content = Self.content(new, id, pages)
            (card.rootView, ruler.rootView) = (content, content)
        }
        sizes = [:]   // the theme can have another size
        draws()
        poll()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        poll()
    }

    /// Also when the window comes on screen or goes (AgentWebPageView).
    func poll() {
        guard let window, AgentWebPageView.onScreen(window) else { return stop() }
        if timer != nil { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.question == nil { self.look() } }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        look()
    }

    private func stop() {
        timer?.invalidate()
        question?.cancel()
        (timer, question, isNew) = (nil, nil, false)
    }

    // MARK: where it is

    /// The person scrolled the page, or it has another size.
    func moved() {
        if question == nil { look() } else { isNew = true }
    }

    private func look() {
        guard timer != nil, question == nil, let engine = pages?.engine, restsUntil.map({ now() >= $0 }) ?? true else { return }
        (isNew, restsUntil) = (false, nil)
        let asked = now()
        question = Task { [weak self, id] in
            if Task.isCancelled { return }   // dropped in the turn that asked
            let place = await engine.pointingPlace(of: id)
            if !Task.isCancelled { self?.sees(place, asked) }
        }
    }

    /// Also of before the last scroll: it is newer than what is drawn, and the next question follows at once.
    private func sees(_ rect: CGRect?, _ asked: ContinuousClock.Instant) {
        question = nil
        let new = rect.flatMap { AgentWebPickView.cut($0, to: bounds) }
        if new != place {
            place = new
            draws()
        }
        // The engine waits a second for the page, and does not say which nil it is.
        if rect == nil, now() - asked >= .milliseconds(900) { restsUntil = now() + .seconds(1) }
        if new != nil { pages?.saysPoint(told, on: id) }
        if isNew { look() }
    }

    override func setFrameSize(_ size: NSSize) {
        let was = frame.size
        super.setFrameSize(size)
        if was == size { return }
        draws()
        moved()
    }

    // MARK: what is drawn

    override var isFlipped: Bool { true }   // as the page

    /// With its two lines of 4 points it is 3 points outside of the part, and at the edge of the page inside of that.
    var ring: CGRect? { place.map { $0.insetBy(dx: -7, dy: -7).intersection(bounds) } }

    private func draws() {
        needsDisplay = true
        if let ring { card.frame = Self.cardPlace(by: ring, in: bounds, size: size) }
        card.isHidden = ring == nil
    }

    override func draw(_ dirty: NSRect) {
        guard let ring else { return }
        // The inner line is far from the accent, so that one of the two is seen on a page of any colour, white too.
        let isDark = NSColor(Neon.blue).usingColorSpace(.sRGB).map { 0.299 * $0.redComponent + 0.587 * $0.greenComponent + 0.114 * $0.blueComponent < 0.5 }
        AgentWebPickView.drawLines(ring, inner: isDark == true ? .white : .black)
    }

    /// Of the whole card, `width` wide at most.
    private func size(_ width: CGFloat) -> CGSize {
        if let size = sizes[width] { return size }
        let size = ruler.sizeThatFits(in: CGSize(width: width, height: 10_000)), whole = CGSize(width: min(width, size.width.rounded(.up)), height: size.height.rounded(.up))
        sizes[width] = whole
        return whole
    }

    /// Below the ring, else above, else beside, whole; else there with less height, so that the note scrolls; and over the part only
    /// when there is no room next to it, then away from its middle. Always in `area`.
    static func cardPlace(by ring: CGRect, in area: CGRect, size: @MainActor (CGFloat) -> CGSize) -> CGRect {
        let gap = sz(4), least = CGSize(width: sz(96), height: sz(48))
        let room = area.insetBy(dx: min(sz(6), area.width / 8), dy: min(sz(6), area.height / 8))
        let width = min(sz(280), room.width), whole = size(width)
        let below = room.maxY - ring.maxY - gap, above = ring.minY - gap - room.minY
        let right = room.maxX - ring.maxX - gap, left = ring.minX - gap - room.minX, side = max(right, left)
        let x = max(room.minX, min(ring.minX, room.maxX - whole.width))
        func upright(_ height: CGFloat, isBelow: Bool) -> CGRect {
            CGRect(x: x, y: isBelow ? ring.maxY + gap : ring.minY - gap - height, width: whole.width, height: height)
        }
        func beside(_ size: CGSize) -> CGRect {
            CGRect(x: right >= left ? ring.maxX + gap : ring.minX - gap - size.width, y: max(room.minY, min(ring.minY, room.maxY - size.height)),
                   width: size.width, height: size.height)
        }
        if whole.height <= below { return upright(whole.height, isBelow: true) }
        if whole.height <= above { return upright(whole.height, isBelow: false) }
        let slim = side >= least.width ? size(min(width, side)) : nil
        if let slim, slim.height <= room.height { return beside(slim) }
        if max(below, above) >= least.height { return upright(max(below, above), isBelow: below >= above) }
        if let slim { return beside(CGSize(width: slim.width, height: room.height)) }
        let height = min(whole.height, max(room.height / 2, min(least.height, room.height)))
        return CGRect(x: x, y: ring.midY > area.midY ? room.minY : room.maxY - height, width: whole.width, height: height)
    }

    // MARK: the mouse

    /// The card takes all that lies on it; everything else is the page's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let at = superview.map { convert(point, from: $0) } ?? point
        guard !isHidden, !card.isHidden, card.frame.contains(at) else { return nil }
        return card.hitTest(at) ?? card
    }
}

/// It takes the mouse, but never the keyboard from the page.
final class AgentWebPointCardHost: NSHostingView<AgentWebPointCard> {
    override var acceptsFirstResponder: Bool { false }
}

/// The agent's words, as they are: no markdown and no links.
struct AgentWebPointCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let note: String
    let dismiss: () -> Void

    static let dismissLabel = "Dismiss"

    var body: some View {
        VStack(alignment: .leading, spacing: sz(2)) {
            Text(verbatim: "Claude").font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary).lineLimit(1)
                .padding(.trailing, sz(22))
                .accessibilityHidden(true)   // the group says it
            ViewThatFits(in: .vertical) {
                words
                ScrollView(.vertical) { words.frame(maxWidth: .infinity, alignment: .leading) }
            }
        }
        .padding(sz(8))
        .overlay(alignment: .topTrailing) {
            Button(action: dismiss) {
                Image(systemName: "xmark").font(Neon.font(10, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                    .frame(width: sz(24), height: sz(24)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Self.dismissLabel)
            .accessibilityLabel(Self.dismissLabel)
        }
        .background(RoundedRectangle(cornerRadius: sz(8)).fill(Neon.card))
        .overlay(RoundedRectangle(cornerRadius: sz(8)).strokeBorder(Neon.blue, lineWidth: 1).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AgentWebPane.pointsText)
    }

    private var words: some View {
        Text(verbatim: note).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }
}

extension AgentWebPages {
    /// The card's Dismiss. The agent is not told.
    func endPointing(_ id: String, _ number: Int) {
        engine?.endPointing(id, number)
        refresh()
    }

    /// The wheel went to a view of `window`; the ring over a page there asks again.
    func scrolled(_ event: NSEvent, in window: NSWindow?) {
        guard pages.values.contains(where: { $0.tabs.contains { $0.pointing != nil } }), let top = window?.contentView?.superview ?? window?.contentView,
              let page = AgentWebKeys.page(of: top.hitTest(event.locationInWindow)) else { return }
        AgentWebPointView.over(page)?.moved()
    }
}
