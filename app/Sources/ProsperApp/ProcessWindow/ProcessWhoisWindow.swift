import AppKit
import StatsCore
import SwiftUI

/// #3184: what public whois servers say about one address or name, for as long as its window is open. Nothing of it is kept.
@MainActor
final class ProcessWhoisModel: ObservableObject, ProcessAddressModel {
    enum State: Equatable {
        /// This server.
        case asking(String)
        case done
        case failed(server: String?, NetWhoisProblem)
    }

    static func key(_ target: NetTarget) -> NetTarget { target }

    let target: NetTarget
    @Published private(set) var state = State.asking(NetWhois.firstServer)
    /// From strangers: plain text and nothing else. The later answer stands first.
    @Published private(set) var text = ""
    /// Closes the find bar of the text. false: there is none open. The view sets it.
    var hideFind: () -> Bool = { false }
    private var answers: [NetWhoisAnswer] = [], referral: (by: String, to: String)?, failure: State?
    private let ask: (NetTarget, @escaping @MainActor (NetWhoisStep) -> Void) -> () -> Void
    private var end: (() -> Void)?
    private var isStarted = false, isStopped = false

    init(_ target: NetTarget, ask: @escaping (NetTarget, @escaping @MainActor (NetWhoisStep) -> Void) -> () -> Void) { (self.target, self.ask) = (target, ask) }

    var title: String { "Whois \(target.text)" }

    // MARK: start and stop

    func start() {
        guard !isStarted, !isStopped else { return }
        isStarted = true
        begin()
    }

    /// Not while it asks, so the second of two fast presses does nothing.
    var canRefresh: Bool { if case .asking = state { false } else { isStarted && !isStopped } }
    func refresh() { if canRefresh { begin() } }

    private func begin() {
        rest()
        (state, text, answers, referral, failure) = (.asking(NetWhois.firstServer), "", [], nil, nil)
        end = ask(target) { [weak self] in self?.take($0) }
    }

    /// The window is closed.
    func stop() {
        isStopped = true
        rest()
    }
    private func rest() {
        end?()
        end = nil
    }

    private func take(_ step: NetWhoisStep) {
        guard !isStopped else { return }
        switch step {
        case .connecting(let server): state = .asking(server)
        case .referred(let by, let to): referral = (by, to)
        case .answer(let answer):
            answers.insert(answer, at: 0)
            text = NetWhois.text(answers)
        case .failed(let server, let why): failure = .failed(server: server, why)
        case .finished:
            // An answer that is not whole is no failure to the engine.
            state = failure ?? answers.first.flatMap { answer in answer.problem.map { .failed(server: answer.server, $0) } } ?? .done
        }
    }

    // MARK: what is shown

    var status: String {
        switch state {
        case .asking(let server):
            if let referral, referral.to == server { return "\(referral.by) referred the request to \(server). Connecting\u{2026}" }
            return "Connecting to \(server)\u{2026}"
        case .done:
            if let referral { return "Complete. \(referral.by) referred the request to \(referral.to)." }
            return "Complete. \(answers.first?.server ?? NetWhois.firstServer) answered."
        case .failed(let server, let why): return "It has ended\(server.map { " at \($0)" } ?? ""). \(why.sentence)"
        }
    }
    /// In place of the text.
    var instead: String? { if case .failed = state, answers.isEmpty { "There is no answer to show." } else { nil } }
}

/// #3184: the Whois windows. An address and its name are two.
@MainActor
final class ProcessWhoisWindows: ProcessAddressWindows<ProcessWhoisModel> {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processWhoisWindow")
    static let full = "\(most) Whois windows are open. Close one first."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 440 * scale, height: 260 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 660 * scale, height: 480 * scale) }

    init() {
        super.init(Kind(identifier: Self.themedIdentifier, full: Self.full, frameName: "ProsperProcessWhoisWindow", minSize: { ProcessWhoisWindows.contentMinSize(scale: $0) }, usualSize: { ProcessWhoisWindows.usualSize(scale: $0) },
                        make: { ProcessWhoisModel($0, ask: $1.whois) }, view: { AnyView(ProcessWhoisView(model: $0)) }))
    }

    /// Every way in comes through here, so nothing is sent about what only the own network knows.
    @discardableResult
    override func open(_ target: NetTarget) -> String? {
        if let why = target.whoisRefusal { return "Whois is not possible: \(why)." }
        return super.open(target)
    }

    override func prepare(_ window: ProcessDetailNSWindow, _ model: ProcessWhoisModel) {
        window.onRefresh = { [weak model] in model?.refresh() }
        window.onEscape = { [weak model] in model?.hideFind() ?? false }
    }
}

// MARK: - The view

struct ProcessWhoisView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessWhoisModel

    static let how = "Sent to public whois servers, unencrypted."

    var body: some View {
        VStack(spacing: 0) {
            ProcessAddressHeader(whom: model.target.text, hint: model.target.text, how: Self.how, status: model.status)
            ProcessAnswerBox(title: "Answer", text: model.text, generation: liveTheme.generation) { [weak model] in model?.hideFind = $0 }
                .overlay {
                    if let instead = model.instead { Text(instead).font(Neon.font(12)).foregroundStyle(Neon.textSecondary) }
                }
            ProcessWhoisBar(model: model)
        }
        .background(SettingsBackground())
    }
}

struct ProcessWhoisBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessWhoisModel
    @State private var place = ProcessMenuPlace()

    var body: some View {
        HStack(spacing: sz(8)) {
            Spacer(minLength: 0)
            ProcessButton(title: "Refresh", isOn: model.canRefresh) { model.refresh() }.help("Empty the text and ask again (\u{2318}R)")
            ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window and stop (Escape)")
                .background(ProcessMenuAnchor(place: place))
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}

/// A long text from the network, in the text view of the Text Viewer, which lays out only what is seen.
struct ProcessAnswerBox: NSViewRepresentable {
    let title: String, text: String
    let generation: Int
    let onMake: (_ hideFind: @escaping () -> Bool) -> Void

    final class Coordinator { var text = "", generation: Int? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let (scroll, view) = TextViewerTextView.makeScrollable()
        view.isAnswer = true
        view.isRichText = false
        view.setAccessibilityLabel(title)
        onMake { [weak scroll, weak view] in
            guard let scroll, let view, scroll.isFindBarVisible else { return false }
            view.find(.hideFindInterface)
            view.window?.makeFirstResponder(view)
            return true
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TextViewerTextView else { return }
        let shown = context.coordinator, old = shown.text
        guard text != old || generation != shown.generation else { return }
        (shown.text, shown.generation) = (text, generation)
        Self.put(text, over: old, in: view)
    }

    /// A later answer comes before the ones that are there. What is selected stays so, and in sight; with nothing selected the new
    /// answer is shown from its start.
    static func put(_ text: String, over old: String, in view: TextViewerTextView) {
        let new = text as NSString, picked = view.selectedRange()
        let style = NSMutableParagraphStyle()
        (style.baseWritingDirection, style.alignment) = (.leftToRight, .left)       // columns of names and values, also where a value is Arabic
        view.show(NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: sz(11), weight: .regular), .foregroundColor: NSColor(Neon.textPrimary),
                                                                .paragraphStyle: style]))
        view.setFrameSize(view.frame.size)          // the edge at another text size
        if picked.length > 0, new.hasSuffix(old) {
            view.setSelectedRange(NSRange(location: picked.location + new.length - (old as NSString).length, length: picked.length))
            if text != old { view.scrollRangeToVisible(view.selectedRange()) }
        } else if text != old {
            view.setSelectedRange(NSRange(location: 0, length: 0))
            view.scrollToBeginningOfDocument(nil)
        }
    }

    /// Nothing of it outlives the view.
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) { (scroll.documentView as? TextViewerTextView)?.show(NSAttributedString()) }
}
