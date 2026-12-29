import AppKit
import ProsperDCH
import ProsperEngineKernel
import SwiftUI

// #2024 (design work/xa2024a/design.md sections 1.3, 2.3, 3, 4; P3): the Questions tab answers an Open question. The
// operator types a ruling or picks a suggested answer (a chip), Send runs `dch --xray <n> --answer <qid> - --json
// --notify <target>` with the ruling on stdin (dch 1.189.0), dch tells the asking session itself (OQ-214/215: no retry,
// no Prosper --say) and the tab re-reads --questions at once. Only from a click: no ctl command (design 4.1).

extension XrayTarget {
    /// dch 1.189.0: `--answer <qid> -` reads the ruling from stdin, local and host:name alike; `--notify` tells `notify`.
    func answerArgs(_ qid: String, notify: String, dch version: [Int]?) -> [String] {
        head(dch: version) + ["--answer", qid, "-", "--json", "--notify", notify]
    }
}

extension XrayPanels {
    /// #2024: the live session names next to `target`: a local drawer's socket dir (the island's sessions), a remote
    /// drawer's host (the window's remote rows). Compared with a row's asker only.
    static func liveNames(_ pane: UUID, _ target: XrayTarget) -> Set<String> {
        guard let m = model(pane) else { return [] }
        if let dir = target.dir { return Set((m.store?.sessions ?? []).filter { $0.key.dir == dir }.map(\.name)) }
        guard let host = XrayPanelModel.host(of: target) else { return [] }
        return Set(m.remoteSessions.filter { $0.host == host }.map(\.name))
    }
}

/// dch's one result line for `--answer` (design 1.1, as released in 1.189.0). Every string is outside data.
struct XrayAnswerResult: Decodable, Equatable {
    struct Told: Decodable, Equatable {
        let session: String?
        let via: String?
        let ok: Bool?
        let why: String?
    }
    let answered: Bool?
    let why: String?
    let detail: String?
    let told: Told?

    /// The first line, at most 64 KB; nil: none, or not this shape.
    static func parse(_ out: Data) -> XrayAnswerResult? {
        guard let line = out.prefix(64 * 1024).split(separator: 0x0A, omittingEmptySubsequences: true).first else { return nil }
        return try? JSONDecoder().decode(Self.self, from: line)
    }
}

/// One suggested answer as a chip: the recommendation first, then the options in order (a repeat of it left out).
struct XrayAnswerChip: Identifiable, Equatable {
    let id: Int
    let text: String
    let recommended: Bool
    var shown: String { OutsideText.shown(text, max: 60) }

    static func of(_ t: XrayTasks.Task) -> [XrayAnswerChip] {
        let all = (t.recommended.map { [($0, true)] } ?? []) + t.options.filter { $0 != t.recommended }.map { ($0, false) }
        return all.enumerated().map { XrayAnswerChip(id: $0.offset, text: $0.element.0, recommended: $0.element.1) }
    }
}

extension XrayPanelModel {
    /// The answer verb's dch (1.189.0); the header's "answer":true says the reading machine has an answer_command.
    static let answerDch = XrayAnswerRules.minimumDch   // #2709: ProsperDCH's (1.189.0)
    static let answerMax = XrayAnswerRules.answerMax
    static let answerLineLife: TimeInterval = 6

    /// The Answer button shows only when both say so: this Mac's dch knows the verb and the header offers it.
    var answerShown: Bool {   // #2073: never for an ended History record (read only)
        !target.record && questions?.answerable == true && XrayPanels.probed.map { DchCommand.isAtLeast($0.version, Self.answerDch) } == true
    }

    static func isOpen(_ t: XrayTasks.Task) -> Bool { t.status == .active || t.status == .pending }

    /// Another Mac's drawer's host (#3281: the target's own value); nil for a local one.
    static func host(of t: XrayTarget) -> String? { t.host }

    /// Design 3 "Who": the asker when it is exactly a live session's name next to the drawer, else the drawer's own session.
    /// Always a PLAIN session name: dch --notify refuses "host:name" (exit 2), the host's own dch tells its session.
    /// The asker is ledger data: compared only, never a path or a flag.
    static func notifyTarget(asker: String?, drawer: XrayTarget, live: Set<String>) -> String {
        if let a = asker, !a.isEmpty, !a.hasPrefix("-"), live.contains(a) { return a }
        return drawer.session
    }

    /// Design 4: a qid dch takes (#2709: XrayAnswerRules.qidOK, ProsperDCH's, which a host's answer checks too).
    static func qidOK(_ q: String) -> Bool { XrayAnswerRules.qidOK(q) }

    /// Design 4's field check on the trimmed text: nil sendable; "" empty (Send off, no line); else the line (#2709:
    /// XrayAnswerRules.answerCheck, ProsperDCH's).
    static func answerCheck(_ text: String) -> String? { XrayAnswerRules.answerCheck(text) }

    /// The editor's row as it is now (it may have moved to Answered, or gone).
    var answerRow: XrayTasks.Task? { answerQuestion.flatMap { q in questions?.tasks.first { $0.id == q.id } } }

    var canSend: Bool {
        !sending && answerShown && answerRow.map(Self.isOpen) == true && Self.answerCheck(answerText) == nil
            && answerQuestion.map { Self.qidOK($0.id) } == true
    }

    /// The editor's one line: what dch said, else the field's own check (a count near the limit).
    var answerStatus: String? {
        if let l = answerLine { return l }
        guard answerQuestion != nil, let c = Self.answerCheck(answerText) else {
            let n = answerText.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
            return answerQuestion != nil && n > Self.answerMax - 400 ? "\(n) of \(Self.answerMax) bytes" : nil
        }
        return c.isEmpty ? nil : c
    }

    func openAnswer(_ t: XrayTasks.Task) {
        guard answerShown, Self.isOpen(t) else { return }
        if answerQuestion?.id != t.id { answerText = "" }
        answerQuestion = t
        (answerLine, answerLineUntil) = (nil, nil)
        answerFocused = true   // #2156: the editor takes the keys (XrayAnswerEditor syncs its field)
    }

    func cancelAnswer() {
        answerQuestion = nil
        answerText = ""
        (answerLine, answerLineUntil) = (nil, nil)
        answerFocused = false   // #2156
    }

    /// A chip replaces the field's text with its whole text and gives the field the keys, so Return sends it (#2296);
    /// a chip never sends by itself.
    func pick(_ c: XrayAnswerChip) { answerText = c.text; answerLine = nil; answerFocused = true }

    /// #2296: the editor's header, the whole question: "Answer <id>: <title>", then its description (the card's rule:
    /// the description, marked when cut, else the note). Both are already cleaned by XrayTasks.task.
    static func answerHeader(_ t: XrayTasks.Task) -> (title: String, body: String?) {
        let desc = t.description.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 + (t.descriptionCut ? "\n" + XrayTaskCard.cutMark : "") }
        return ("Answer \(t.id): \(t.title)", desc ?? t.note.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// #2350 S3: the small badges under the editor's heading: the status (with a label that says more, "OPEN" for a
    /// ledger's question), then the age ("5m ago") from updated, else created; none when unknown.
    static func answerBadges(_ t: XrayTasks.Task, now: Date) -> [String] {
        [XrayTaskRow.label(t) ?? XrayTaskRow.statusName(t.status)] + (XrayTaskRow.age(t.updated ?? t.created, now: now).map { ["\($0.short) ago"] } ?? [])
    }

    enum AnswerKey: Equatable { case send, newline, cancel, hold, pass }

    /// #2296: a key in the ruling field. Return alone sends (only when Send would; else held, never a new line);
    /// Shift-, Option- or Control-Return add a line; Esc cancels; an IME's marked text keeps both keys. `.pass`: the
    /// field's own handling.
    static func answerKey(_ key: KeyEquivalent, _ mods: EventModifiers, canSend: Bool, marked: Bool) -> AnswerKey {
        let m = mods.intersection([.shift, .option, .control, .command])
        guard !marked else { return .pass }
        if key == .escape { return m.isEmpty ? .cancel : .pass }
        guard key == .return else { return .pass }
        if m.isEmpty { return canSend ? .send : .hold }
        return m.contains(.command) ? .pass : .newline
    }

    /// One dch process, off main (XrayPanels.run); its own task, so a poll's cancel never SIGTERMs a write.
    func sendAnswer() {
        guard canSend, let q = answerQuestion, let dch, let run else { return }
        // #3281: judged now, at the press; the editor keeps its text
        if let why = XrayPanels.namesakeRefusal(target) { (answerLine, answerLineUntil) = (why, nil); return }
        let notify = Self.notifyTarget(asker: answerRow?.asker ?? q.asker, drawer: target, live: liveNames())
        let a = target.answerArgs(q.id, notify: notify, dch: XrayPanels.hostVersion), env = target.env
        let input = Data(answerText.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        sending = true
        (answerLine, answerLineUntil) = ("Sending\u{2026}", nil)
        answerTask = Task { [weak self] in
            let r = await XrayPanels.stdin.withValue(input) { await run(dch, a, env) }
            guard let self else { return }
            self.sending = false
            self.tookAnswer(r, notify: notify)
        }
    }

    /// Design 1.3's table; the editor keeps its text on every failure.
    func tookAnswer(_ r: (status: Int32, out: Data), notify: String) {
        let res = XrayAnswerResult.parse(r.out), host = Self.host(of: target)
        func say(_ l: String) { (answerLine, answerLineUntil) = (l, nil) }
        if unreached(r.status) { return say("Host unreachable: not answered") }
        switch r.status {
        case 0:
            (answerQuestion, answerText) = (nil, "")
            (answerLine, answerLineUntil) = (Self.toldLine(res?.told, notify: notify), now().addingTimeInterval(Self.answerLineLife))
            rereadQuestions()
        case 5:
            say(res?.why == "no_question" ? "No such question any more" : "Already answered elsewhere: not sent")
            rereadQuestions()
        case 1 where res?.why == "no_command" || host != nil:
            say(res?.why == "no_command" ? "Answering is off: no answer_command on \(host ?? "this Mac")"
                : "The host's dch cannot answer (too old or --allow-answer off)")
            questions?.answerable = false   // the Answer buttons go until a header says answer:true again
        case 3:
            say("Not answered: " + OutsideText.shown(res?.detail.flatMap { $0.isEmpty ? nil : $0 } ?? "the answer command failed", max: 160))
        case 2: say("Not answered: dch refused the request")
        case 1: say("Not answered: dch found no such session")
        default: say("Not answered: dch did not answer")
        }
    }

    static func toldLine(_ t: XrayAnswerResult.Told?, notify: String) -> String {
        let who = OutsideText.shown(t?.session.flatMap { $0.isEmpty ? nil : $0 } ?? notify, max: 64)
        if t?.ok == true { return "Told \(who)" }
        let why = OutsideText.shown(t?.why.flatMap { $0.isEmpty ? nil : $0 } ?? (t == nil ? "dch said nothing" : "no reason given"), max: 60)
        return "Ruled; \(who) not told (\(why)): it reads the ledger on its next heartbeat"
    }

    /// The re-read after an answer, at once; it moves lastQuestions (#2145: the Questions poll's own clock), so it stands in for the next 30 s poll (design 3 Cost).
    func rereadQuestions() {
        guard !stopped, questions != nil, let dch, let run else { return }
        cancel()
        readQuestions(dch, run)
    }
}

/// #2629: X-ray's answer path for an extension's `questions.answer` (ExtensionActions through LiveExtensionActionSinks):
/// each live session's target and Open questions as an X-ray panel last read them (the reads that also fill the
/// `questions.list` feed, XrayPanelModel.questions), and Send's own dch run: `--answer <qid> -` with the text on stdin,
/// `--notify` the asker when it is a live session, X-ray's gate (the header's answer:true and a dch at answerDch) and
/// X-ray's text check. dch tells the asker; the panel's next poll shows the question answered.
@MainActor
final class XrayAnswerRoutes {
    static let shared = XrayAnswerRoutes()

    struct Route: Equatable {
        let target: XrayTarget
        let answerable: Bool
        /// The Open questions' askers by qid ("" when the row names none).
        var open: [String: String]
    }

    private(set) var routes: [String: Route] = [:]

    /// A live session's read (never an ended History record): its Open questions replace the last read's.
    func record(_ target: XrayTarget, _ q: XrayTasks) {
        guard !target.record, target.host == nil else { return }   // #3281: this Mac's only, the routes go by the bare name
        var open: [String: String] = [:]
        for t in q.tasks where XrayPanelModel.isOpen(t) { open[t.id] = t.asker ?? "" }
        routes[target.name] = Route(target: target, answerable: q.answerable, open: open)
    }

    /// Whether `qid` is Open in the last read of `session`.
    func isOpen(_ session: String, _ qid: String) -> Bool { routes[session]?.open[qid] != nil }

    /// Send's run for an extension's answer. `live`: the live session names `--notify` may name (else the session).
    func answer(session: String, qid: String, text: String, live: Set<String>) async -> ExtensionAnswerResult {
        guard let r = routes[session], let asker = r.open[qid] else { return .notFound("the question is not open") }
        guard r.answerable, XrayPanels.probed.map({ DchCommand.isAtLeast($0.version, XrayPanelModel.answerDch) }) == true,
              let dch = XrayPanels.dch() else { return .unsupported("answering is off for this session") }
        guard XrayPanelModel.qidOK(qid) else { return .failed("dch does not take this qid") }
        if let c = XrayPanelModel.answerCheck(text) { return .failed(c.isEmpty ? "the answer is empty" : c) }
        let notify = XrayPanelModel.notifyTarget(asker: asker.isEmpty ? nil : asker, drawer: r.target, live: live)
        let args = r.target.answerArgs(qid, notify: notify, dch: XrayPanels.hostVersion), env = r.target.env, run = XrayPanels.run
        let input = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        let out = await XrayPanels.stdin.withValue(input) { await run(dch, args, env) }
        let res = XrayAnswerResult.parse(out.out)
        switch out.status {
        case 0:
            routes[session]?.open[qid] = nil   // answered: a second answer before the next read is not_found
            return .delivered
        case 5:
            routes[session]?.open[qid] = nil
            return .notFound(res?.why == "no_question" ? "no such question any more" : "already answered elsewhere")
        case 1 where res?.why == "no_command" || XrayPanelModel.host(of: r.target) != nil:
            return .unsupported("answering is off: no answer_command")
        case 3:
            return .failed("the answer command failed")
        case 2: return .failed("dch refused the request")
        case 1: return .failed("dch found no such session")
        default: return .failed("dch did not answer")
        }
    }
}

/// #3078: what the open answer box takes of the Questions pane: the height over the list's bottom edge, whether it lies over
/// the whole pane, the filter and the rows too (a drawer too short for both), and #3080: whether over the footer.
struct XrayAnswerSpace: Equatable {
    var inset: CGFloat = 0
    var covers = false
    var footer = false
}

/// #3080: the look of a one-line or a ruling field in the X-ray: an outline of its own inside its bounds. macOS draws a
/// bordered field's focus ring over the window, not cut by the drawer (operator 2026-12-27: a blue ring over the terminal);
/// a plain field has none. `across`, `down`: the room around the text; as they are, macOS's bordered field's own at every text
/// size (4 points over and under the line, the text 4 in). `keys`: how a click on the edge gives the field the keys, where
/// SwiftUI's focus alone does not (#2314, the answer field).
struct XrayFieldBox: ViewModifier {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    var across: CGFloat = 6
    var down: CGFloat = 4
    var keys: (() -> Void)?
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: sz(5))
        content
            .textFieldStyle(.plain)
            .foregroundStyle(XrayInk.textPrimary)
            .focused($focused)
            .padding(.horizontal, across).padding(.vertical, down)
            .background {   // the field's edge is the field too
                if let keys { shape.fill(XrayAnswerEditor.backdrop).onTapGesture(perform: keys) }
                else { XrayFieldEdge { focused = true }.background(shape.fill(XrayAnswerEditor.backdrop)) }
            }
            .overlay { shape.strokeBorder(focused ? XrayAnswerEditor.ring : XrayInk.stroke, lineWidth: focused ? 2 : 1).allowsHitTesting(false) }
    }
}

/// #3080: the room around a field's text (XrayFieldBox): a click there is the field's. A view of AppKit's, as the field's
/// own is, so a test can click it in a window that is never shown.
struct XrayFieldEdge: NSViewRepresentable {
    let keys: () -> Void

    func makeNSView(context: Context) -> Edge { Edge() }
    func updateNSView(_ v: Edge, context: Context) { (v.keys, v.on) = (keys, context.environment.isEnabled) }

    final class Edge: NSView {
        var keys: () -> Void = {}
        var on = true   // the field takes keys at all (not under the answer box)
        override func hitTest(_ point: NSPoint) -> NSView? { on ? super.hitTest(point) : nil }
        override func mouseDown(with event: NSEvent) { keys() }
    }
}

extension View {
    /// #3080: a part of the Questions pane under the open answer box: no key, no Tab stop, not read by VoiceOver.
    func underAnswerBox(_ covered: Bool) -> some View { disabled(covered).accessibilityHidden(covered) }
}

/// #3078: the Questions list's own bounds, which the box is placed by.
struct XrayAnswerListKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// #3078 (operator 2026-12-27: in a quake drawer the box hung below the edge, its field cut off): the answer box over the
/// Questions pane, never taller than it. At the list's foot while it fits there; in a shorter pane over the footer and the
/// filter as well. A pane too short even for the box at its smallest scrolls it, from its foot: the field, Send and Cancel first.
struct XrayAnswerSheet: View {
    @ObservedObject var panel: XrayPanelModel
    let pane: CGSize
    let list: CGRect
    @Binding var space: XrayAnswerSpace
    @State private var position = ScrollPosition(edge: .bottom)

    static func shown(_ p: XrayPanelModel) -> Bool { p.answerQuestion != nil || p.answerLine != nil }

    var body: some View {
        XrayAnswerPlace(list: list) {
            ScrollView(.vertical) {
                XrayAnswerEditor(panel: panel, look: .of(pane.height), rooms: [list.height, pane.height])
                    .padding(.horizontal, sz(10))
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.bottom)
            .scrollPosition($position)
            // dragged shorter: the field stays in view (read after the layout, with the new heights)
            .onScrollGeometryChange(for: CGSize.self, of: { CGSize(width: $0.containerSize.height, height: $0.contentSize.height) }) { _, _ in position.scrollTo(edge: .bottom) }
            .background(XrayAnswerEditor.backdrop)   // #2350 S0: opaque, the rows scrolled under the box never show through
            .contentShape(Rectangle())   // nor take a click through it
            .onGeometryChange(for: XrayAnswerSpace.self, of: { [pane, list] in
                let r = XrayAnswerPlace.frame($0.size.height, in: pane, list: list)
                let whole = r.minY < list.minY - 0.5
                return XrayAnswerSpace(inset: max(0, min(list.maxY - r.minY, list.height)), covers: whole, footer: whole || r.maxY > list.maxY + 0.5)
            }) { space = $0 }
        }
    }
}

/// #3078: where the box lies in the pane (XrayAnswerSheet).
struct XrayAnswerPlace: Layout {
    let list: CGRect

    /// A box `height` tall: on the list's foot; too tall for the list, on the pane's; then the pane whole (never past it).
    static func frame(_ height: CGFloat, in pane: CGSize, list: CGRect) -> CGRect {
        let h = max(0, height)
        if h <= list.height + 0.5 { return CGRect(x: 0, y: list.maxY - h, width: pane.width, height: h) }
        if h <= pane.height - list.minY { return CGRect(x: 0, y: pane.height - h, width: pane.width, height: h) }
        return CGRect(origin: .zero, size: pane)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for v in subviews {
            let r = Self.frame(v.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height, in: bounds.size, list: list)
            v.place(at: CGPoint(x: bounds.minX, y: bounds.minY + r.minY), proposal: ProposedViewSize(r.size))
        }
    }
}

/// The editor under the Questions rows: the chips, the field, Send and Cancel, and the one status line in its own slot.
/// With the editor closed, a status line (the 6 s "Told") keeps the same slot alone.
struct XrayAnswerEditor: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var panel: XrayPanelModel
    var look = Look.full
    /// The heights the box may have, the one it should fit first (XrayAnswerStack).
    var rooms: [CGFloat] = [.infinity]
    @FocusState private var focused: Bool   // #2156: synced with panel.answerFocused, as the filters' fields

    /// #3078: by the pane's height alone, so neither a question's length nor typing changes it: `short`: a field of one
    /// line and closer gaps; `slim`: the field, the status and the buttons on one row, for a pane of a line or two.
    enum Look: Equatable {
        case full, short, slim
        static func of(_ height: CGFloat) -> Look { height < sz(60) + 16 ? .slim : height < sz(300) ? .short : .full }
    }
    var gap: CGFloat { look == .full ? sz(6) : sz(4) }
    var pad: CGFloat { look == .full ? sz(8) : look == .short ? sz(6) : 0 }
    var margin: CGFloat { look == .slim ? 0 : sz(4) }

    var body: some View {
        if let q = panel.answerQuestion {
            XrayAnswerStack(rooms: rooms.map { $0 - 2 * (pad + margin) }, gap: gap, slim: look == .slim,
                            least: [.title: sz(17), .body: sz(42), .chips: sz(24)], bodyCap: sz(Self.bodyCap)) {
                header(q)
                let chips = XrayAnswerChip.of(q)
                if !chips.isEmpty {
                    let flow = XrayChipFlow(spacing: sz(4)) {
                        ForEach(chips) { c in XrayAnswerChipView(chip: c) { panel.pick(c) } }
                    }
                    giving(flow).layoutValue(key: XrayAnswerStack.Part.self, value: .chips)
                }
                if look == .full {
                    Rectangle().fill(XrayInk.stroke).frame(height: 1).accessibilityHidden(true)   // #2350 S3: the question above, the ruling below
                        .layoutValue(key: XrayAnswerStack.Part.self, value: .rule)
                }
                field(q).layoutValue(key: XrayAnswerStack.Part.self, value: .field)
                HStack(spacing: sz(6)) {
                    if look != .slim || panel.answerStatus != nil { status }
                    if look == .slim {
                        Button("Cancel") { panel.cancelAnswer() }.buttonStyle(XrayAnswerSlimButton())
                        Button("Send") { panel.sendAnswer() }.disabled(!panel.canSend).buttonStyle(XrayAnswerSlimButton())
                    } else {
                        Spacer(minLength: sz(4))
                        Button("Cancel") { panel.cancelAnswer() }
                        Button("Send") { panel.sendAnswer() }.disabled(!panel.canSend)
                    }
                }
                .font(Neon.font(XrayText.small, weight: .medium))
                .layoutValue(key: XrayAnswerStack.Part.self, value: .buttons)
            }
            .padding(pad)
            .background(RoundedRectangle(cornerRadius: sz(6)).fill(XrayInk.follows ? XrayInk.stroke.opacity(0.35) : XrayInk.card))   // #2041: off, the island's inner card
            .overlay { if look != .slim { RoundedRectangle(cornerRadius: sz(6)).stroke(XrayInk.stroke, lineWidth: 1) } }   // #2350 S3: its outline
            .padding(.vertical, margin)
        } else if panel.answerLine != nil {
            status.padding(.top, sz(4)).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// #3078: the ruling field; #3080: in the outline the X-ray's fields share (XrayFieldBox).
    func field(_ q: XrayTasks.Task) -> some View {
        TextField("Your ruling", text: $panel.answerText, axis: .vertical)
            .font(Neon.font(XrayText.row))
            .lineLimit(look == .full ? 3 : 1, reservesSpace: true)   // a fixed height: typing never moves the line under it
            .accessibilityLabel("Answer to question \(q.id)")
            .focused($focused)
            // #2314: an open (and a chip) gives the field the keys in AppKit terms; the field reports when it has them
            .background(XrayAnswerKeys(want: panel.answerFocused))
            .onChange(of: focused) { _, v in panel.answerFocused = v }
            .onKeyPress(keys: [.return, .escape]) { k in key(k) }   // #2296
            .modifier(XrayFieldBox(across: sz(6), down: look == .slim ? sz(1) : sz(3), keys: { panel.answerFocused = true }))
    }

    /// #3078: the focused field's outline: the accent where it reads 3:1 on the field, else the text's ink, else white or black.
    static var ring: Color {
        [XrayInk.accentRing, XrayInk.textPrimary, .white].first { ThemeRuntime.contrastRatio($0, backdrop) >= 3 } ?? .black
    }

    /// #2350 S0 (operator 2026-12-03: the rows showed through the box): the inset sits over the list's ScrollView, whose
    /// rows scroll under it, so it is drawn on the pane's own opaque surface first and its translucent card on that.
    static var backdrop: Color { XrayInk.surface }
    /// #2350: the body's region grows to this before it scrolls (was 120 for title and body together).
    static let bodyCap: CGFloat = 170

    /// #2296: the whole question; #2350 S3: the title as a heading, the status and age as badges, then the structured body
    /// (XrayQuestionBodyView) in its own region; past the cap it scrolls with its scroller shown and a fade at the
    /// bottom edge (operator: a cut line gave no sign it continues), so the chips, field and buttons stay in view.
    /// #3078: parts of XrayAnswerStack, which gives each its height: a short text only its lines' own.
    @ViewBuilder func header(_ q: XrayTasks.Task) -> some View {
        let h = XrayPanelModel.answerHeader(q)
        giving(Text(verbatim: h.title).font(Neon.font(XrayText.row, weight: .semibold)).foregroundStyle(XrayInk.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader))
            .layoutValue(key: XrayAnswerStack.Part.self, value: .title)
        HStack(spacing: sz(4)) {
            ForEach(XrayPanelModel.answerBadges(q, now: panel.now()), id: \.self) { b in
                Text(verbatim: b).font(Neon.font(XrayText.small - 1.5, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
                    .padding(.horizontal, sz(5)).padding(.vertical, sz(1))
                    .overlay(Capsule().stroke(XrayInk.stroke, lineWidth: 1))
            }
        }
        .accessibilityElement(children: .combine)
        .layoutValue(key: XrayAnswerStack.Part.self, value: .badges)
        if let b = h.body {
            giving(XrayQuestionBodyView(text: b).padding(sz(6)))
                .background(RoundedRectangle(cornerRadius: sz(5)).fill(Self.backdrop.opacity(0.55)))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Question")
                .layoutValue(key: XrayAnswerStack.Part.self, value: .body)
        }
    }

    /// #3078: `part` as it is where the height it is given holds it, else scrolled in that height, with its scroller and a
    /// fade at the bottom edge.
    func giving(_ part: some View) -> some View {
        ViewThatFits(in: .vertical) {
            part
            ScrollView(.vertical) { part }
                .scrollIndicators(.visible)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.86),
                                             .init(color: .black.opacity(0.15), location: 1)], startPoint: .top, endPoint: .bottom))
        }
    }

    /// #2296: the field's Return and Esc (XrayPanelModel.answerKey); a new line goes in at the caret as the field
    /// editor's own Option-Return does.
    func key(_ k: KeyPress) -> KeyPress.Result {
        let editor = NSApp.keyWindow?.firstResponder as? NSTextView
        switch XrayPanelModel.answerKey(k.key, k.modifiers, canSend: panel.canSend, marked: editor?.hasMarkedText() == true) {
        case .send: panel.sendAnswer()
        case .cancel: panel.cancelAnswer()
        case .hold: break
        case .newline:
            guard let editor else { return .ignored }
            editor.insertNewlineIgnoringFieldEditor(nil)
        case .pass: return .ignored
        }
        return .handled
    }

    var status: some View {
        let s = panel.answerStatus
        return Text(verbatim: s ?? " ")
            .font(Neon.font(XrayText.small, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
            .lineLimit(1).truncationMode(.tail)
            .frame(height: look == .slim ? nil : sz(XrayText.rowHeight))   // the fixed slot: a new line never moves a neighbour
            .help(s ?? "")
            .accessibilityLabel(s ?? "")
            .accessibilityHidden(s == nil)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

/// #3078: the box's parts from top to bottom. The first of `rooms` that holds them is taken: the question's text gives
/// way first, then the choices, then the title, each down to its `least` (there it scrolls). No room holds them: every
/// part at its whole height, and XrayAnswerSheet scrolls the box.
struct XrayAnswerStack: Layout {
    enum Kind { case title, badges, body, chips, rule, field, buttons }
    struct Part: LayoutValueKey { static let defaultValue = Kind.rule }

    let rooms: [CGFloat]
    let gap: CGFloat
    let slim: Bool
    let least: [Kind: CGFloat]
    let bodyCap: CGFloat
    static let order: [Kind] = [.body, .chips, .title]

    /// The heights of the parts that give way, `whole` being what each wants, in `room`; nil: not even the least fit.
    static func allot(_ whole: [Kind: CGFloat], least: [Kind: CGFloat], room: CGFloat) -> [Kind: CGFloat]? {
        var out = whole, over = whole.values.reduce(0, +) - room
        for k in order where over > 0 {
            guard let h = out[k] else { continue }
            let cut = min(over, max(0, h - (least[k] ?? h)))
            out[k] = h - cut
            over -= cut
        }
        return over > 0 ? nil : out
    }

    private func frames(_ width: CGFloat, _ subviews: Subviews) -> (rects: [CGRect], height: CGFloat) {
        func whole(_ v: LayoutSubview, _ w: CGFloat) -> CGFloat { v.sizeThatFits(ProposedViewSize(width: w, height: nil)).height.rounded(.up) }
        // slim: the buttons at the end of the field's row, at most half of it
        let row = slim ? subviews.first { $0[Part.self] == .buttons } : nil
        let end = row.map { min($0.sizeThatFits(.unspecified).width.rounded(.up), max(0, (width - gap) / 2)) } ?? 0
        let fieldWidth = row == nil ? width : max(0, width - gap - end)
        var heights = subviews.map { v -> CGFloat in
            switch v[Part.self] {
            case .field: whole(v, fieldWidth)
            case .buttons: whole(v, row == nil ? width : end)
            default: whole(v, width)
            }
        }
        var want: [Kind: CGFloat] = [:], fixed: CGFloat = -gap
        for (v, h) in zip(subviews, heights) {
            let k = v[Part.self]
            if Self.order.contains(k) { want[k] = k == .body ? min(h, bodyCap) : h; fixed += gap }
            else if !(slim && k == .buttons) { fixed += h + gap }
        }
        if let fit = rooms.lazy.compactMap({ Self.allot(want, least: least, room: $0 - fixed) }).first {
            heights = zip(subviews, heights).map { v, h in fit[v[Part.self]] ?? h }
        }
        var rects: [CGRect] = [], y: CGFloat = 0, field = CGRect.zero
        for (v, h) in zip(subviews, heights) {
            if slim, v[Part.self] == .buttons {
                rects.append(CGRect(x: width - end, y: field.midY - h / 2, width: end, height: h))
                continue
            }
            let r = CGRect(x: 0, y: y, width: v[Part.self] == .field ? fieldWidth : width, height: h)
            if v[Part.self] == .field { field = r }
            rects.append(r)
            y += h + gap
        }
        return (rects, max(0, y - gap))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 300, height: 0)).width
        return CGSize(width: w, height: frames(w, subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, r) in zip(subviews, frames(bounds.width, subviews).rects) {
            v.place(at: CGPoint(x: bounds.minX + r.minX, y: bounds.minY + r.minY), proposal: ProposedViewSize(r.size))
        }
    }
}

/// #3078: Cancel and Send in the one-row look: as low as their text, at every text size.
struct XrayAnswerSlimButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.lineLimit(1).fixedSize()
            .foregroundStyle(enabled ? XrayInk.textPrimary : XrayInk.textSecondary)
            .padding(.horizontal, sz(6))
            .overlay(RoundedRectangle(cornerRadius: sz(4)).strokeBorder(XrayInk.stroke, lineWidth: 1))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed || !enabled ? 0.6 : 1)
    }
}

/// #2314 (operator 2026-12-02): the field's keys. SwiftUI's focus alone never moved them out of the session's terminal (an
/// AppKit view) in the drawer, and a closed box left them with the window. Behind the field: while `want`, the field
/// under it is the window's first responder; when it goes (Send, Esc) or `want` ends, the view that had the keys before
/// gets them back, only when they are stranded (the window, the root view, the field); keys moved elsewhere stay.
struct XrayAnswerKeys: NSViewRepresentable {
    let want: Bool

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ a: Anchor, context: Context) { a.want = want }
    static func dismantleNSView(_ a: Anchor, coordinator: ()) { a.giveBack() }

    final class Anchor: NSView {
        var want = false { didSet { if want != oldValue { later() } } }
        private weak var back: NSView?   // who had the keys before the field
        private weak var field: NSView?   // the field given them

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { later() }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }   // behind the field: never takes a click

        /// After this update: the field's own view is in the window by then.
        private func later() {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.apply() } }
        }

        private func apply() {
            guard let w = window else { return }
            guard want else { return giveBack() }
            guard let f = fieldUnder(), !holds(w.firstResponder, f) else { return }
            if let r = w.firstResponder as? NSView, r !== w.contentView { back = r }
            field = f
            w.makeFirstResponder(f)
        }

        /// The text view under the anchor (the TextField's own): the smallest that holds its centre.
        private func fieldUnder() -> NSView? {
            guard let root = window?.contentView else { return nil }
            let c = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
            func texts(_ v: NSView) -> [NSView] {
                ((v is NSTextField || (v as? NSTextView)?.isFieldEditor == false) ? [v] : []) + v.subviews.flatMap(texts)
            }
            return texts(root).filter { !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: nil).contains(c) }
                .min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
        }

        private func holds(_ r: NSResponder?, _ f: NSView) -> Bool {
            r === f || (r as? NSView)?.isDescendant(of: f) == true || ((r as? NSText)?.delegate as AnyObject?) === f
        }

        /// The keys back to `back`, a turn later (the field leaves in this update), only when nobody took them.
        func giveBack() {
            let (b, f) = (back, field)
            (back, field) = (nil, nil)
            guard let b else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let w = AgentWebKeys.window(of: b), !b.isHiddenOrHasHiddenAncestor else { return }
                let r = w.firstResponder
                let stranded = r == nil || r === w || r === w.contentView || (r as? NSView)?.window == nil
                    || f.map { self.holds(r, $0) } == true
                if stranded { AgentWebKeys.back(to: b) }
            } }
        }
    }
}

/// One suggested answer: 60 visible characters, the whole text in its help tag and accessibility value.
struct XrayAnswerChipView: View {
    let chip: XrayAnswerChip
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: sz(4)) {
                if chip.recommended { Text(verbatim: "Recommended").font(Neon.font(XrayText.small - 1, weight: .semibold)).fixedSize() }
                // #2350: cut at the pane's width (XrayChipFlow proposes it), the whole text in the help tag and value
                Text(verbatim: chip.shown).font(Neon.font(XrayText.small, weight: .medium)).lineLimit(1).truncationMode(.tail)
            }
            .foregroundStyle(XrayInk.textPrimary)
            .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
            .background(Capsule().fill(chip.recommended ? XrayInk.accentRing.opacity(0.2) : .clear))
            .overlay(Capsule().stroke(chip.recommended ? XrayInk.accentRing.opacity(0.6) : XrayInk.stroke, lineWidth: 1))
            .contentShape(Capsule())
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .help(chip.text)
        .accessibilityLabel(chip.recommended ? "Recommended answer" : "Suggested answer")
        .accessibilityValue(chip.text)
    }
}

/// The chips' one wrapping row: left to right, a new line when the next chip does not fit.
struct XrayChipFlow: Layout {
    var spacing: CGFloat

    private func rows(_ width: CGFloat, _ subviews: Subviews) -> [(CGPoint, CGSize)] {
        var out: [(CGPoint, CGSize)] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for v in subviews {
            let s = Self.fit(v.sizeThatFits(.unspecified), width) { v.sizeThatFits(ProposedViewSize(width: $0, height: nil)) }
            if x > 0, x + s.width > width { (x, y, line) = (0, y + line + spacing, 0) }
            out.append((CGPoint(x: x, y: y), s))
            x += s.width + spacing
            line = max(line, s.height)
        }
        return out
    }

    /// #2350 (operator: the Recommended chip ran off the pane): a chip wider than the row is measured again at the row's
    /// width, where it cuts its text; one that fits keeps its own size.
    static func fit(_ ideal: CGSize, _ width: CGFloat, _ at: (CGFloat) -> CGSize) -> CGSize {
        ideal.width > width && width.isFinite && width > 0 ? at(width) : ideal
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity, r = rows(w, subviews)
        return CGSize(width: proposal.width ?? r.map { $0.0.x + $0.1.width }.max() ?? 0,
                      height: r.map { $0.0.y + $0.1.height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, p) in zip(subviews, rows(bounds.width, subviews)) {
            v.place(at: CGPoint(x: bounds.minX + p.0.x, y: bounds.minY + p.0.y), proposal: ProposedViewSize(p.1))
        }
    }
}

/// #2350 (operator 2026-12-03): a question's body drawn as XrayQuestionBody's blocks, in reading order: paragraphs,
/// labelled lead-ins, option rows (the letter on a badge, "Recommended" marked), and each Update under a thin rule with
/// its date as a small header. Parsed off main once per text (XrayQuestionBody.parse, memoised); until then, and for a
/// body with no structure, it reads as the plain text did.
struct XrayQuestionBodyView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let text: String
    var size: CGFloat = XrayText.small
    @State private var parsed: (text: String, blocks: [XrayQuestionBody.Block])?

    var body: some View {
        Group {
            if let p = parsed, p.text == text {
                VStack(alignment: .leading, spacing: sz(5)) {
                    ForEach(Array(p.blocks.enumerated()), id: \.offset) { _, b in block(b) }
                }
            } else {
                Text(verbatim: text).font(Neon.font(size)).foregroundStyle(XrayInk.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: text) {
            let t = text
            let b = await XrayQuestionBody.parse(t)
            if !Task.isCancelled { parsed = (t, b) }
        }
    }

    @ViewBuilder func block(_ b: XrayQuestionBody.Block) -> some View {
        switch b {
        case .paragraph(let r):
            rich(r)
        case .labelled(let l, let r):
            VStack(alignment: .leading, spacing: sz(1)) {
                Text(verbatim: l).font(Neon.font(size - 1.5, weight: .semibold)).foregroundStyle(XrayInk.textSecondary)
                if !r.isEmpty { rich(r) }
            }
            .accessibilityElement(children: .combine)
        case .option(let letter, let rec, let r):
            HStack(alignment: .firstTextBaseline, spacing: sz(6)) {
                Text(verbatim: letter).font(Neon.font(size - 1, weight: .bold, design: .monospaced)).foregroundStyle(XrayInk.textPrimary)
                    .frame(minWidth: sz(16), minHeight: sz(16))
                    .background(Circle().fill(rec ? XrayInk.accentRing.opacity(0.45) : XrayInk.stroke))
                VStack(alignment: .leading, spacing: sz(2)) {
                    if rec { Text(verbatim: "Recommended").font(Neon.font(size - 2, weight: .semibold)).foregroundStyle(XrayInk.accentInk) }
                    rich(r)
                }
            }
            .padding(.horizontal, sz(6)).padding(.vertical, sz(4))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: sz(5)).fill(rec ? XrayInk.accentRing.opacity(0.12) : XrayInk.card))
            .overlay(RoundedRectangle(cornerRadius: sz(5)).stroke(rec ? XrayInk.accentRing.opacity(0.5) : XrayInk.stroke, lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(XrayQuestionBody.optionLabel(letter, recommended: rec))
            .accessibilityValue(XrayQuestionBody.plain(r))
        case .update(let h):
            VStack(alignment: .leading, spacing: sz(3)) {
                Rectangle().fill(XrayInk.stroke).frame(height: 1).accessibilityHidden(true)
                Text(verbatim: h).font(Neon.font(size - 1.5, weight: .semibold)).foregroundStyle(XrayInk.textSecondary)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.top, sz(3))
        }
    }

    func rich(_ r: [XrayRich.Run]) -> some View {
        Text(XrayRich.attributed(r, size: size)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}
