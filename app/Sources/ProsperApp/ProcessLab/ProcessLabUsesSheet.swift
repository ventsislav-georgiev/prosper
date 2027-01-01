import AppKit
import Combine
import ImageUsesCore
import ProcessMemoryCore
import StatsCore
import SwiftUI

/// #3485: who uses an address, or what a function uses.
@MainActor
final class ProcessLabUsesList: ObservableObject, ProcessLabRowsSource {
    enum Way { case users, uses }
    enum Finding: Equatable { case looking, found, nowhere }
    struct Row: Equatable, Sendable, PointerMapPrivate { let what: String, kind: String, address: UInt64 }
    /// Rows of one page.
    nonisolated static let page = 200
    /// References of one function that are looked at.
    nonisolated static let mostUses = 100_000

    let way: Way, address: UInt64
    @Published private(set) var finding = Finding.looking
    @Published private(set) var state = ProcessLabUses.State.never
    @Published private(set) var rowsTurn = 0
    @Published private(set) var isOver = false
    private(set) var module: ProgramModule?
    var onClose: () -> Void = {}
    /// For the test: pages that were made.
    private(set) var pagesMade = 0
    private let uses: ProcessLabUses, names: ProgramNames
    private var watch: AnyCancellable?, users: ProcessLabUsers?, all: [Row]?, isCut = false
    private var pages: [Int: [Row]] = [:], placeNames: ProcessLabPlaceNames?
    private var isClosed = false, isMaking = false
    /// #3529: the program its addresses are of.
    private let program: ProcessIdentity?
    private var isGone: Bool { uses.isOver || uses.session.program?.id != program }
    static let other = "These places are of the program that was open before."

    init(_ uses: ProcessLabUses, _ names: ProgramNames, _ address: UInt64, _ way: Way) {
        (self.uses, self.names, self.address, self.way, program) = (uses, names, address, way, uses.session.program?.id)
        watch = uses.changed.sink { [weak self] in self?.renew() }
    }

    /// Its sheet is there.
    func open(isSeen: Bool) {
        uses.sit(self, isSeen: isSeen)
        guard names.modules == nil else { return find() }
        // Nobody has read the list of files yet.
        let names = names
        uses.run { [weak self] in
            names.look()
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.find() } }
        }
    }
    func see(_ isSeen: Bool) { if !isClosed { uses.sit(self, isSeen: isSeen) } }
    func close() {
        guard !isClosed else { return }
        isClosed = true
        watch = nil
        uses.leave(self)
    }

    private func find() {
        guard !isClosed else { return }
        module = names.modules?.module(at: address)
        finding = module == nil ? .nowhere : .found
        renew()
    }
    func begin() { if let module, !isGone { uses.read(module, names) } }
    func stop() { uses.stop() }

    private func renew() {
        guard !isClosed else { return }
        if isGone != isOver { isOver = isGone }
        guard let module else { return }
        let new = uses.state(of: module)
        if new != state { state = new }
        guard placeNames == nil, let library = uses.library(module) else { return }
        let shift = library.shift(to: module), own = address &- shift, named = ProcessLabPlaceNames(view: names.view, library: library, shift: shift)
        placeNames = named
        if way == .users {
            let range = library.uses.text(at: own)?.range ?? own..<(own == .max ? own : own + 1)
            users = ProcessLabUsers(range, in: library.uses)
            rowsTurn += 1
            return
        }
        isMaking = true
        uses.run { [weak self] in
            let (rows, isCut) = Self.used(by: own, named)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isClosed else { return }
                    (self.all, self.isCut, self.isMaking) = (rows, isCut, false)
                    self.rowsTurn += 1
                }
            }
        }
    }

    // MARK: what a function uses

    /// Each once, in the order of the code. A jump inside of the function is none of it.
    nonisolated static func used(by address: UInt64, _ named: ProcessLabPlaceNames) -> (rows: [Row], isCut: Bool) {
        let library = named.library, uses = library.uses
        guard let function = uses.function(at: address) else { return ([], false) }
        var rows: [Row] = [], seen: Set<UInt64> = [], next: Int? = 0
        func text(_ number: Int, _ at: UInt64) -> Row { Row(what: ProcessLabFiles.cut(library.letters[number]), kind: "Text", address: at &+ named.shift) }
        func imported(_ name: String, _ at: UInt64) -> Row { Row(what: ProcessLabFiles.cut(ImageReadable.shown(ImageReadable.text(name))), kind: "Import", address: at &+ named.shift) }
        while let from = next, from < mostUses {
            let page = uses.uses(in: function, from: from, limit: 1_000)
            next = page.next
            for use in page.rows where !function.contains(use.target) && seen.insert(use.target).inserted {
                if use.kind == .data || use.kind == .pointer {
                    if let name = uses.importedName(at: use.target) { rows.append(imported(name, use.target)) }
                    else if let number = library.text(at: use.target) ?? library.held(at: use.target) { rows.append(text(number, use.target)) }
                } else {
                    let (end, isOver) = use.target.addingReportingOverflow(12)
                    // A stub: it reads the place of what it leads to.
                    let slot = isOver ? nil : uses.uses(in: use.target..<end, limit: 3).rows.lazy.compactMap { $0.kind == .data ? uses.importedName(at: $0.target) : nil }.first
                    rows.append(slot.map { imported($0, use.target) } ?? Row(what: named.name(of: use.target &+ named.shift), kind: word(use.kind), address: use.target &+ named.shift))
                }
            }
        }
        return (rows, next != nil)
    }

    nonisolated static func word(_ kind: ImageUseKind) -> String {
        switch kind {
        case .call: "Call"
        case .jump: "Jump"
        case .conditionalJump: "Jump, if"
        case .data: "Address"
        case .pointer: "Pointer"
        }
    }

    // MARK: words

    var title: String {
        let name = placeNames?.name(of: address) ?? names.view.names(of: [address]).value.first?.shown ?? ProcessLabFiles.hex(address)
        return (way == .users ? "Used By: " : "What It Uses: ") + ProcessLabFiles.cut(name)
    }
    var countWords: String {
        guard !isMaking, placeNames != nil else { return "" }
        return way == .users ? ProcessLabTextList.places(rowCount, uses) : rowCount == 1 ? "1 thing" : "\(uses.number(rowCount)) things"
    }
    var under: String? {
        guard let placeNames else { return nil }
        return [uses.session.program?.id != program ? Self.other : nil, way == .users ? "Only this file was looked through. Others may use it too." : nil, isCut ? "This function uses more than can be shown." : nil, placeNames.library.gapWords]
            .compactMap { $0 }.joined(separator: " ")
    }
    var instead: String? {
        switch finding {
        case .looking: return "Reading the list of loaded files\u{2026}"
        case .nowhere: return names.modules == nil ? ProgramNamesWords.list(names.listState) ?? "The list of libraries cannot be read." : "This address lies in no loaded file."
        case .found: break
        }
        if let fault = module?.fault { return ImageWords.fault(fault) }
        guard placeNames != nil else { return nil }
        if isMaking { return "Reading\u{2026}" }
        guard rowCount == 0 else { return nil }
        return way == .users ? "Nothing in this file uses it." : "No texts, calls or imports were found in this function."
    }
    var isOffered: Bool { placeNames == nil && instead == nil }
    var size: String { module.map { uses.size($0) } ?? "" }

    // MARK: ProcessLabRowsSource

    var rowsVoice: String { way == .users ? "Used by" : "Uses" }
    var rowColumns: [ProcessLabRowsColumn] {
        [ProcessLabRowsColumn(id: "what", title: way == .users ? "Function" : "What", hint: way == .users ? "The nearest name before the place, and how far behind it that is." : "The text, or the name.", least: 160, usual: 340, isWide: true),
         ProcessLabRowsColumn(id: "kind", title: "Kind", hint: way == .users ? "How it is used." : "What it is.", least: 76, usual: 90),
         ProcessLabRowsColumn(id: "address", title: "Address", hint: "Where it lies in the program.", least: 110, usual: 140)]
    }
    var rowCount: Int { users?.count ?? all?.count ?? 0 }
    var rowSort: (column: String, isUp: Bool)? { nil }
    func clickRowColumn(_ column: String) {}

    func row(_ place: Int) -> Row? {
        guard place >= 0, place < rowCount else { return nil }
        if let all { return all[place] }
        guard let users, let placeNames else { return nil }
        let number = place / Self.page, first = number * Self.page
        if pages[number] == nil {
            if pages.count > 50 { pages = [:] }
            pagesMade += 1
            pages[number] = users.rows(first..<first + Self.page).map {
                let at = $0.user &+ placeNames.shift
                return Row(what: placeNames.name(of: at), kind: Self.word($0.kind), address: at)
            }
        }
        return pages[number].flatMap { $0.indices.contains(place - first) ? $0[place - first] : nil }
    }
    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text {
        guard let one = self.row(row) else { return .init(text: KeptTableWords.unknown, isDim: true) }
        return .init(text: column == "what" ? one.what : column == "kind" ? one.kind : ProcessLabFiles.hex(one.address))
    }
    func rowSpoken(_ row: Int) -> String { self.row(row).map { "\($0.what), \($0.kind), at \(ProcessLabFiles.hex($0.address))" } ?? "" }
    /// It goes there in the window of Process Lab, so the sheet makes room.
    func openRow(_ row: Int) -> Bool {
        guard let onGo = uses.onGo, !isGone, let one = self.row(row) else { return false }
        onClose()
        onGo(one.address)
        return true
    }
    func copyRows(_ rows: IndexSet) {
        PlainListController.put(rows.prefix(ProcessLabFiles.mostCopied).compactMap { row($0).map { "\(ProcessLabFiles.hex($0.address))\t\($0.kind)\t\($0.what)" } }, isSecret: true)
    }
    func rowMenu(_ rows: IndexSet, present: @escaping (NSWindow) -> Void) -> [NSMenuItem] {
        let copy = ProcessMenuItem(title: "Copy") { [weak self] in self?.copyRows(rows) }
        copy.isEnabled = !rows.isEmpty
        return [copy, processLabShowBytesItem(rows.count == 1 && !isGone ? rows.first.flatMap { row($0)?.address } : nil, uses)]
    }
}

struct ProcessLabUsesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var list: ProcessLabUsesList
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 620 * scale, height: 360 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
                Text(verbatim: list.title).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).help(Text(verbatim: list.title))
                Spacer(minLength: 0)
                Text(verbatim: list.countWords).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(8)).background(Neon.card)
            if list.isOffered {
                ProcessLabUsesOffer(state: list.state, size: list.size, isOver: list.isOver, begin: { [weak list] in list?.begin() }, stop: { [weak list] in list?.stop() })
            } else {
                ProcessLabRowsView(source: list, turn: list.rowsTurn, generation: liveTheme.generation)
                    .overlay {
                        if let instead = list.instead {
                            Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                        }
                    }
                if let under = list.under { ProcessLabUnder(text: under) }
            }
            HStack {
                Spacer()
                ProcessButton(title: "Done") { [weak list] in list?.onClose() }.help("Closes this (Escape)")
            }
            .padding(sz(10))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }
}

/// The sheet, for each window that has rows with an address.
final class ProcessLabUsesWindow: NSWindow {
    let list: ProcessLabUsesList
    private var observer: (any NSObjectProtocol)?

    init(_ list: ProcessLabUsesList) {
        self.list = list
        super.init(contentRect: NSRect(origin: .zero, size: ProcessLabUsesView.size(scale: ThemeRuntime.scale)), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false            // it holds names and addresses
        isExcludedFromWindowsMenu = true
        title = list.way == .users ? "Used By" : "What It Uses"       // never a text of the program
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabUsesView(list: list) })
        hosting.sizingOptions = []
        contentViewController = hosting
        setContentSize(ProcessLabUsesView.size(scale: ThemeRuntime.scale))
        contentMinSize = NSSize(width: 460 * ThemeRuntime.scale, height: 260 * ThemeRuntime.scale)
        list.onClose = { [weak self] in self?.leave() }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { self.list.see(self.occlusionState.contains(.visible)) } }
        }
        // It is asked for by a press: until macOS says that it is covered, it is seen.
        list.open(isSeen: true)
    }

    override func cancelOperation(_ sender: Any?) { leave() }
    /// Also with the window it is over.
    override func close() {
        end()
        super.close()
    }
    private func end() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        list.close()
    }
    private func leave() {
        end()
        if let sheetParent { sheetParent.endSheet(self) }
        orderOut(nil)
    }
}

extension ProcessLabUses {
    /// nil: no program is open.
    func sheet(for address: UInt64, _ way: ProcessLabUsesList.Way, names: ProgramNames? = nil) -> ProcessLabUsesWindow? {
        guard !isOver, let names = names ?? namesOf(session) else { return nil }
        return ProcessLabUsesWindow(ProcessLabUsesList(self, names, address, way))
    }
}

/// "Used By" and "Texts It Uses" in the menus of the tables. `address` nil: not one row, or one that it is not for.
@MainActor
func processLabUsesItem(_ address: UInt64?, _ way: ProcessLabUsesList.Way, _ uses: ProcessLabUses?, names: ProgramNames? = nil, present: @escaping (NSWindow) -> Void) -> NSMenuItem {
    let item = ProcessMenuItem(title: way == .users ? "Used By\u{2026}" : "Texts It Uses\u{2026}") { [weak uses] in
        if let address, let sheet = uses?.sheet(for: address, way, names: names) { present(sheet) }
    }
    item.isEnabled = address.map { uses?.mayAsk($0, names) ?? false } ?? false
    item.toolTip = way == .users ? item.isEnabled ? "Shows the functions and data of the same file that use this address" : "Select one row whose address lies in a loaded file"
        : item.isEnabled ? "Shows the texts, calls and imports of this function" : "Select one function"
    return item
}

@MainActor
func processLabShowBytesItem(_ address: UInt64?, _ uses: ProcessLabUses) -> NSMenuItem {
    let item = ProcessMenuItem(title: "Show Bytes") { [weak uses] in if let address { uses?.onShowBytes?(address) } }
    item.isEnabled = address != nil && uses.onShowBytes != nil && !uses.isOver
    return item
}
