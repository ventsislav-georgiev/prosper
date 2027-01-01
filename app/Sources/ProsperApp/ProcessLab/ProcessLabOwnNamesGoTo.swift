import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3443: the field "Go to address". What is typed is looked up beside the main thread, and only the last one typed counts. It ends in
/// `onGo`, or `ProcessLabOwnNames.onGoTo` without one.
@MainActor
final class ProcessLabGoTo: ObservableObject {
    struct Row: Equatable, Identifiable {
        /// Put in place of `range`.
        let text: String, range: Range<Int>
        let shown: String, kind: String
        var id: String { "\(range) \(text)" }
    }
    static let most = 12

    @Published private(set) var isShown = false
    @Published private(set) var text = ""
    @Published private(set) var rows: [Row] = []
    @Published private(set) var chosen: Int?
    /// Under the field: what the text means, or why it leads nowhere.
    @Published private(set) var said = AddressWords.hint
    @Published private(set) var isWrong = false
    /// An address that stands in no table: it can be added to the list.
    @Published private(set) var offer: UInt64?
    /// Only of a text that leads somewhere now.
    private(set) var address: UInt64?
    var field: ProcessLabModel.Field?
    /// In UTF-16. Nil: at the end.
    lazy var caret: () -> Int? = { [weak self] in self?.field?.view?.currentEditor()?.selectedRange.location }

    /// #3461: the window of the bytes has a field of its own, which is always there.
    private let stays: Bool
    var onGo: ((UInt64) -> Void)?
    private unowned let own: ProcessLabOwnNames
    private var turn = 0, wanted: ProcessLabFiles.Wanted?, wantsRows = false, isDone = false

    init(_ own: ProcessLabOwnNames, stays: Bool = false) { (self.own, self.stays, isShown) = (own, stays, stays) }

    // MARK: on and off

    func show() {
        if !isShown {
            isShown = true
            own.look()
        }
        DispatchQueue.main.async { [weak self] in
            guard let field = self?.field?.view else { return }
            field.window?.makeFirstResponder(field)
        }
    }

    func leave() {
        drop()
        (isShown, text, rows, chosen, said, isWrong, offer, address) = (stays, "", [], nil, AddressWords.hint, false, nil, nil)
    }

    /// Escape: first the suggestions go, then the field.
    func escape() { if rows.isEmpty { leave() } else { (rows, chosen, wantsRows) = ([], nil, false) } }

    private func drop() {
        turn += 1
        wanted?.end()
        wanted = nil
    }

    // MARK: typing

    func type(_ new: String) {
        guard new != text else { return }
        (text, offer, chosen, wantsRows, isDone) = (new, nil, nil, true, false)
        ask()
    }

    /// Other names or files have come. What became of a press stays.
    func askAgain() { if !isDone, !text.allSatisfy(\.isWhitespace) { ask() } }

    func ask() {
        guard isShown else { return }
        drop()
        guard !text.allSatisfy(\.isWhitespace) else {
            (rows, chosen, said, isWrong, address) = ([], nil, AddressWords.hint, false, nil)
            return
        }
        let mine = turn, now = ProcessLabFiles.Wanted(), typed = text, caret = wantsRows ? caret() ?? typed.utf16.count : nil
        (wanted, address) = (now, nil)
        Task { [weak self, own] in
            let answer = await own.answer(typed, caret: caret, now)
            guard let self, turn == mine else { return }
            take(answer)
        }
    }

    private func take(_ answer: ProcessLabOwnNames.Answer) {
        let locale = own.locale, outcome = answer.result.outcome
        address = nil
        if let absent = answer.absent {
            let why = own.words(absent.state) ?? ""
            (said, isWrong) = ("\u{201C}\(KeptTableWords.clean(ImageReadable.shown(absent.name)))\u{201D} is one of your names. \(why)", true)
        } else {
            said = AddressWords.sentence(outcome, locale: locale)
            switch outcome {
            case .value(let found):
                (address, isWrong) = (found, false)
                if let taken = answer.result.taken.first { said += " " + AddressWords.taken(taken) }
                if !answer.result.isSettled { said += " Names are still loading." }
            case .loading, .empty: isWrong = false
            default: isWrong = true
            }
        }
        let new = wantsRows ? Array(rows(answer).prefix(Self.most)) : []
        let kept = chosen.flatMap { rows.indices.contains($0) ? rows[$0] : nil }.flatMap { new.firstIndex(of: $0) }
        (rows, chosen) = (new, kept)
    }

    private func rows(_ answer: ProcessLabOwnNames.Answer) -> [Row] {
        func row(_ text: String, _ range: Range<Int>, _ kind: String) -> Row { Row(text: text, range: range, shown: KeptTableWords.clean(ImageReadable.shown(text)), kind: kind) }
        switch answer.result.outcome {
        case .several(let range, _, let choices, _):
            return choices.filter { !$0.text.isEmpty }.map { row($0.text, range, PlaceText.hex($0.value)) }
        default: break
        }
        let found = answer.suggestions.map { all in all.rows.map { row($0.text, all.range, Self.word($0.kind)) } } ?? []
        // The name is there already: nothing to complete.
        if found.count == 1, let only = found.first, only.text.utf16.elementsEqual(text.utf16) { return [] }
        if case .unknown(_, _, let near) = answer.result.outcome, found.isEmpty { return near.map { row($0.text, $0.range, "Similar") } }
        return found
    }

    private static func word(_ kind: AddressMatch.Kind) -> String {
        switch kind {
        case .own: "Your name"
        case .module: "File"
        case .segment: "Segment"
        case .element: "Element"
        case .symbol: "Name"
        }
    }

    // MARK: choosing and going

    /// Down goes through the rows and begins again.
    func down() {
        guard !rows.isEmpty else { return }
        chosen = chosen.map { ($0 + 1) % rows.count } ?? 0
    }

    func take(_ row: Row) {
        var units = Array(text.utf16)
        guard row.range.lowerBound >= 0, row.range.upperBound <= units.count else { return }
        units.replaceSubrange(row.range, with: Array(row.text.utf16))
        (text, rows, chosen, offer, wantsRows) = (String(decoding: units, as: UTF16.self), [], nil, nil, false)
        ask()
    }

    /// Return: a chosen row into the text, else there. Pointers and own names are worked out anew first.
    func enter() async {
        if let chosen, rows.indices.contains(chosen) { return take(rows[chosen]) }
        drop()
        let mine = turn, typed = text
        (offer, wantsRows) = (nil, false)
        let answer = await own.answer(typed, readsAgain: true)
        guard turn == mine else { return }
        take(answer)
        guard let address else { return }
        if let onGo { onGo(address) } else { own.onGoTo(address) }
    }

    // MARK: what became of it

    func say(_ text: String) {
        if !isShown { isShown = true }
        (said, isWrong, offer, isDone) = (text, false, nil, true)
    }
    /// Nothing shows this address.
    func offer(_ address: UInt64) {
        if !isShown { isShown = true }
        (said, isWrong, offer) = ("Neither the results nor the list have \(PlaceText.hex(address)).", false, address)
        isDone = true
    }
}

// MARK: - in the window of Process Lab

extension ProcessLabModel {
    static let names = "Names", goTo = "Go to Address"

    /// From the initializer, once all is there.
    func beginOwnNames() {
        own.onGoTo = { [weak self] in self?.show(address: $0) }
        own.onChange = { [weak self] in
            self?.objectWillChange.send()
            self?.kept.show()
        }
        kept.ownName = { [weak own] in own?.shown(at: $0) }
        kept.nameSheet = { [weak own] in own?.sheet(for: $0, $1) }
    }

    /// Command-L. With Option it is that of the loaded files.
    func keyOfOwnNames(_ event: NSEvent) -> Bool {
        guard ProcessNSTableView.isCommand("l", event), session.state == .open else { return false }
        if !event.isARepeat { own.goTo.show() }
        return true
    }

    /// #3443: the row of this address, in the results or the list; else its bytes can be seen, and the list can take it.
    func show(address: UInt64) {
        let turn = session.listTurn, tab = session.shown
        if let hit = session.hits.first(where: { $0.at == address }) { return show(hit: hit.id, address) }
        if let row = row(at: address) {
            let isThere = kept.showRow?(row) ?? false
            return own.goTo.say(isThere ? "Selected \(PlaceText.hex(address)) in the list." : "The list has \(PlaceText.hex(address)), but its filter hides it.")
        }
        Task { [weak self] in
            let place = await self?.place(ofResult: address, in: tab)
            guard let self, session.listTurn == turn else { return }
            if let place { show(hit: place, address) } else { own.goTo.offer(address) }
        }
    }

    private func show(hit place: Int, _ address: UInt64) {
        own.showHit?(place)
        own.goTo.say("Selected \(PlaceText.hex(address)) in the results.")
    }

    private func row(at address: UInt64) -> KeptID? {
        var open = kept.list.children(of: nil).reversed() as [KeptID]
        while let id = open.popLast() {
            if case .at(address)? = kept.list.address(of: id) { return id }
            open += kept.list.children(of: id).reversed()
        }
        return nil
    }

    /// The results stand in order of address, and only those on screen are here: a few questions find any other.
    private func place(ofResult address: UInt64, in tab: ProcessLabTab) async -> Int? {
        guard session.whyNotTake(tab) == nil, session.state == .open else { return nil }
        var low = 0, high = min(tab.count, ProcessLabHitsPane.most)
        while low < high {
            let middle = low + (high - low) / 2
            guard let hit = await session.take([middle], in: tab)?.first else { return nil }
            if hit.at == address { return middle }
            if hit.at < address { low = middle + 1 } else { high = middle }
        }
        return nil
    }

    func addGoneTo() {
        if let address = own.goTo.offer { own.goTo.say(keepAddress(address)) }
    }

    /// #3481: puts an address into the kept list; what became of it, in words.
    func keepAddress(_ address: UInt64) -> String {
        let new = kept.add([KeptContent(data: KeptData(place: libraries?.place(of: address) ?? .address(address), kind: .int32))])
        guard let id = new.first else { return kept.problem ?? "The list did not take it." }
        _ = kept.showRow?(id)
        return "Added \(PlaceText.hex(address)) to the list."
    }
}

/// What the menu of the bar offers.
struct ProcessLabBarMenu: Equatable {
    enum Verb { case newTab, reopenTab, changing, pick, files, bytes, code, regions, picture, structures, ways, names, goTo, hotkeys, smallPanel, openFile, changes, texts, scripts, types, practice }
    let changing: ProcessLabChanging?, isOpen: Bool, hasPractice: Bool, whyNotAdd: String?, whyNotReopen: String?
    @MainActor init(_ session: ProcessLabSession, _ practice: ProcessLabPracticeStart) {
        (changing, isOpen, hasPractice) = (ProcessLabChanging(session), session.state == .open, practice.isOffered && session.state == .none)
        (whyNotAdd, whyNotReopen) = (session.whyNotAddTab, session.whyNotReopen)
    }
}
extension ProcessLabModel {
    func run(_ verb: ProcessLabBarMenu.Verb) {
        switch verb {
        case .newTab: pressNewTab()
        case .reopenTab: pressReopen()
        case .changing: session.pressChanging()
        case .pick: open(.picker)
        case .files: showFiles()
        case .bytes: showBytes(nil)
        case .code: showCode(nil)
        case .regions: showRegions()
        case .picture: showPicture(nil)
        case .structures: showStructures([], false)
        case .ways: showWays(nil)
        case .names: showNames()
        case .goTo: own.goTo.show()
        case .hotkeys: showHotkeys()
        case .smallPanel: showSmallPanel()
        case .openFile: openFile()
        case .changes: showChanges()
        case .texts: showTexts()
        case .scripts: showScripts()
        case .types: showTypes()
        case .practice: practice.press()
        }
    }
}

/// Beside "Loaded Files", as far as there is room. The menu of the bar has all of them at any width.
struct ProcessLabWindowButtons<Files: View>: View {
    let model: ProcessLabModel
    @ViewBuilder let files: Files

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: sz(8)) { files; bytes; code; regions; picture; names; goTo; changes }
            HStack(spacing: sz(8)) { files; bytes; code; regions; names; goTo; changes }
            HStack(spacing: sz(8)) { files; bytes; code; regions; names; goTo }
            HStack(spacing: sz(8)) { files; bytes; regions; names; goTo }
            HStack(spacing: sz(8)) { files; bytes; regions; names }
            HStack(spacing: sz(8)) { files; bytes; regions }
            HStack(spacing: sz(8)) { files; bytes }
            files
        }
    }

    private var bytes: some View { ProcessButton(title: ProcessLabView.bytes) { [weak model] in model?.run(.bytes) }.help("Shows the bytes of this program (\u{2325}\u{2318}B)") }
    private var code: some View { ProcessButton(title: ProcessLabCodeWindow.title) { [weak model] in model?.run(.code) }.help("Shows the code of this program") }
    private var regions: some View { ProcessButton(title: ProcessLabView.regions) { [weak model] in model?.run(.regions) }.help("Shows all regions of memory this program has (\u{2325}\u{2318}R)") }
    private var picture: some View { ProcessButton(title: ProcessLabPictureWindow.title) { [weak model] in model?.run(.picture) }.help("Shows the bytes of this program as dots") }
    private var names: some View { ProcessButton(title: ProcessLabModel.names) { [weak model] in model?.run(.names) }.help("Shows your names for addresses") }
    private var changes: some View { ProcessButton(title: ProcessLabChangesWindow.title) { [weak model] in model?.run(.changes) }.help("Shows what you changed in this program, and puts it back") }
    private var goTo: some View { ProcessButton(title: "Go To") { [weak model] in model?.run(.goTo) }.help("Goes to an address that you type (\u{2318}L)") }
}

/// The field, what it says, and the names that fit, which lie over what is below.
struct ProcessLabGoToView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessLabModel
    @ObservedObject var goTo: ProcessLabGoTo
    static let voice = "Go to address"
    static let hint = "Your names, functions, files and numbers, as in [health+8]+10 (\u{2318}L). Down chooses a name, Return goes there, Escape closes."

    init(model: ProcessLabModel) { (self.model, goTo) = (model, model.own.goTo) }

    var body: some View {
        if goTo.isShown {
            VStack(alignment: .leading, spacing: sz(4)) {
                HStack(spacing: sz(8)) {
                    ProcessLabGoToField(goTo: goTo, voice: Self.voice, hint: Self.hint) { [weak goTo] in Task { await goTo?.enter() } }
                    if goTo.offer != nil {
                        ProcessButton(title: "Show Bytes") { [weak model] in if let at = model?.own.goTo.offer { model?.showBytes(at) } }.help("Shows what lies at this address")
                        ProcessButton(title: "Add to List") { [weak model] in model?.addGoneTo() }.help("Puts this address into the list below")
                    }
                    ProcessButton(title: "Go") { [weak goTo] in Task { await goTo?.enter() } }.help("Shows the row of this address (Return)")
                }
                if goTo.isWrong { ProcessLabWrong(text: goTo.said) } else {
                    Text(verbatim: goTo.said).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, sz(10)).padding(.bottom, sz(6))
            .frame(maxWidth: .infinity, alignment: .leading).background(Neon.card)
            .overlay(alignment: .topLeading) {
                if !goTo.rows.isEmpty { ProcessLabGoToList(goTo: goTo).padding(.horizontal, sz(10)).offset(y: sz(23)) }
            }
        }
    }

}

/// #3461: the field alone, for both windows.
struct ProcessLabGoToField: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var goTo: ProcessLabGoTo
    let voice: String, hint: String, enter: () -> Void

    var body: some View {
        ScaledTextField(placeholder: voice, text: Binding(get: { goTo.text }, set: { [weak goTo] in goTo?.type($0) }), onSubmit: enter,
                        fontSize: 12, plain: true, ground: Neon.cardHi, onCancel: { [weak goTo] in goTo?.escape() }, onDown: { [weak goTo] in goTo?.down() },
                        onMake: { [weak goTo] made in
                            made.setAccessibilityLabel(voice)
                            goTo?.field = .init(made)
                        })
            .frame(maxWidth: .infinity)
            .padding(.horizontal, sz(6)).frame(height: sz(21))
            .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
            .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
            .help(hint)
    }

}

/// #3461: the names that fit, for both windows. It lies over what is below the field.
struct ProcessLabGoToList: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var goTo: ProcessLabGoTo

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(goTo.rows.enumerated()), id: \.element.id) { place, row in
                let isChosen = goTo.chosen == place
                Button { [weak goTo] in goTo?.take(row) } label: {
                    HStack(spacing: sz(8)) {
                        Text(verbatim: isChosen ? "\u{25B8}" : " ").frame(width: sz(10))
                        Text(verbatim: row.shown).fontWeight(isChosen ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: sz(8))
                        Text(verbatim: row.kind).lineLimit(1).fixedSize()
                    }
                    .font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
                    .padding(.horizontal, sz(6)).frame(height: sz(18)).background(isChosen ? Neon.cardHi : Neon.card).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(row.shown)
                .accessibilityLabel("\(row.shown), \(row.kind)").accessibilityAddTraits(isChosen ? .isSelected : [])
            }
        }
        .padding(sz(3)).frame(maxWidth: sz(560), alignment: .leading)
        .background(RoundedRectangle(cornerRadius: sz(5)).fill(Neon.card))
        .overlay(RoundedRectangle(cornerRadius: sz(5)).stroke(Neon.stroke, lineWidth: 1))
    }
}
