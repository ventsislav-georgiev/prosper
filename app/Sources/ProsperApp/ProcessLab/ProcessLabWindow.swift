import AppKit
import SwiftUI

/// #3400: the window of Process Lab, one at a time, built on open and torn down on close as those of the Process Inspector. Only
/// ProcessLabGate opens it (#3210).
@MainActor
final class ProcessLabWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabWindow")
    static let title = "Process Lab", frameName = "ProsperProcessLabWindow"

    private(set) var window: NSWindow?
    private(set) var model: ProcessLabModel?
    private(set) var sheet: NSWindow?
    /// #3428: the window of the loaded files, one at a time.
    private(set) var files: ProcessLabFilesWindow?
    /// #3443: the window of the own names, one at a time.
    private(set) var names: ProcessLabOwnNamesWindow?
    /// #3446: the window of the memory regions, one at a time.
    private(set) var regions: ProcessLabRegionsWindow?
    /// #3530: the window of the texts in the memory, one at a time.
    private(set) var texts: ProcessLabMemoryTextsWindow?
    var makeTexts: (ProcessLabModel) -> ProcessLabMemoryTextsWindow = { ProcessLabMemoryTextsWindow(ProcessLabMemoryTexts($0)) }
    /// #3445: the window of the bytes, one at a time.
    private(set) var bytes: ProcessLabBytesWindow?
    var makeBytes: (ProcessLabModel) -> ProcessLabBytesWindow = { .live($0) }
    /// #3481: the window of the code, one at a time.
    private(set) var code: ProcessLabCodeWindow?
    var makeCode: (ProcessLabModel) -> ProcessLabCodeWindow = { .live($0) }
    /// #3502: the window of the picture, one at a time.
    private(set) var picture: ProcessLabPictureWindow?
    var makePicture: (ProcessLabModel) -> ProcessLabPictureWindow = { .live($0) }
    /// #3453: the window of structures, one at a time.
    private(set) var structures: ProcessLabStructuresWindow?
    /// #3503: the window of the own changes, one at a time.
    private(set) var changes: ProcessLabChangesWindow?
    var makeChanges: (ProcessLabModel) -> ProcessLabChangesWindow = { ProcessLabChangesWindow(ProcessLabChangesList($0)) }
    /// #3546: the window for scripts, one at a time.
    private(set) var scripts: ProcessLabScriptsWindow?
    var makeScripts: (ProcessLabModel) -> ProcessLabScriptsWindow = { .live($0) }
    /// #3497: the window of the ways to an address, one at a time.
    private(set) var ways: ProcessLabPathsWindow?
    var makeWays: (ProcessLabModel) -> ProcessLabPathsWindow = { .live($0) }
    /// #3468: the small panel, one at a time.
    private(set) var small: ProcessLabSmallPanel?
    var makeSmall: (ProcessLabModel) -> ProcessLabSmallPanel = { ProcessLabSmallPanel(ProcessLabSmallPanelModel($0.session, $0.kept, $0.hotkeys)) }
    /// #3531: the sheet that saves memory, one at a time, over the window of the bytes or that of the regions.
    private(set) var saving: (sheet: ProcessLabSaveMemorySheet, isOfBytes: Bool)?
    var makeSaving: ([ClosedRange<UInt64>], ProcessLabModel) -> ProcessLabSaveMemorySheet = { ProcessLabSaveMemorySheet(.live($0, $1)) }
    /// #3532: the sheet that loads saved memory or fills a range, one at a time.
    private(set) var writing: (sheet: ProcessLabWriteSheet, isOfBytes: Bool)?
    var makeLoading: (URL, ProcessLabModel) -> ProcessLabWriteSheet = { .loading(.live($0, $1)) }
    var makeFilling: (ClosedRange<UInt64>, ProcessLabModel) -> ProcessLabWriteSheet = { .filling(.live($0, $1)) }
    var askSavedMemory: (NSWindow?, @escaping (URL?) -> Void) -> Void = { ProcessLabLoadMemory.askWhich($0, $1) }
    /// Which question is open. #3571: the answer to an older one does nothing.
    private var savedMemoryQuestion: Int?, lastSavedMemoryQuestion = 0
    /// #3490: the windows of files, one for each.
    let fileBytes = ProcessLabFileBytesWindows()
    var askFile: (NSWindow?, @escaping (URL?) -> Void) -> Void = { ProcessLabSavedPanels.askWhich($0, false, $1) }
    private var observers: [any NSObjectProtocol] = []

    // Seams: a row orders no window front, touches no saved frame, reads no real process and starts no tool.
    var makeModel: () -> ProcessLabModel
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabWindow.frameName)
        if !window.setFrameUsingName(ProcessLabWindow.frameName) { window.centerOnScreen() }
    }
    var begin: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }
    var end: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.endSheet($0) }
    var quitting = NotificationCenter.default
    var makeFiles: (ProcessLabSession) -> ProcessLabFilesWindow = { .live($0) }
    var makeNames: (ProcessLabOwnNames) -> ProcessLabOwnNamesWindow = { ProcessLabOwnNamesWindow(ProcessLabOwnNamesList($0)) }
    var makeRegions: (ProcessLabSession) -> ProcessLabRegionsWindow = { .live($0) }
    var makeStructures: (ProcessLabModel) -> ProcessLabStructuresWindow = { .live($0) }

    init(makeModel: @escaping () -> ProcessLabModel = { ProcessLabWindow.liveModel() }) { self.makeModel = makeModel }

    /// The programs opened before are known as long as Prosper runs, and kept nowhere.
    private static var recents: [ProcessLabRecent] = []
    private static let declined = ProcessLabDeclined()      // #3511
    static func liveModel() -> ProcessLabModel {
        let session = ProcessLabSession(make: ProcessLabToolCalls.maker())
        session.groundOf = { await ProcessLabGround.live($0.names) }      // #3526
        let model = ProcessLabModel(session: session,
                        picker: ProcessLabPicker(recents: ProcessLabRecents(load: { recents }, save: { recents = $0 }), declined: declined),
                        keptHeight: Preferences.processLabKeptHeight, keepHeight: { Preferences.processLabKeptHeight = $0 },
                        saved: .live(), keys: .live, types: .live, practice: ProcessLabPracticeStart(.live()))
        model.announceTab = { ProcessListSaver.shared.announce($0) }      // #3603
        // #3594: the Mac may still go to sleep.
        model.hand.beginWork = {
            let work = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Process Lab holds values")
            return { ProcessInfo.processInfo.endActivity(work) }
        }
        return model
    }

    /// Opens the window, or brings the open one to the front.
    func show() {
        if let window { return present(window) }
        let model = makeModel(), window = Self.build(model)
        rememberFrame(window)
        window.clampToContentMinSize()
        (self.window, self.model) = (window, model)
        model.showSheet = { [weak self] in self?.show(sheet: $0) }
        model.hideSheet = { [weak self] in self?.endSheet() }
        model.showFiles = { [weak self] in self?.showFiles() }
        model.showStructures = { [weak self] in self?.showStructures($0, adds: $1) }
        connect(model.saved, window)
        model.showNames = { [weak self] in self?.showNames() }
        model.showHotkeys = { [weak self, weak model, weak window] in if let model, let window { self?.begin(model.hotkeys.sheet(for: .search), window) } }      // #3450
        model.own.isReadElsewhere = { [weak self] in self?.files != nil || self?.code?.model.isVisible == true }
        model.showTypes = { [weak self, weak model, weak window] in if let model, let window { self?.begin(model.types.sheet(model.kept.locale), window) } }      // #3573
        model.showRegions = { [weak self] in self?.showRegions() }
        model.showTexts = { [weak self] in self?.showTexts() }      // #3530
        model.showChanges = { [weak self] in self?.showChanges() }
        model.showScripts = { [weak self] in self?.showScripts() }      // #3546
        model.showSmallPanel = { [weak self] in self?.showSmallPanel() }
        model.showBytes = { [weak self] in self?.showBytes($0) }
        model.showInOpenBytes = { [weak self] in      // #3545
            guard let bytes = self?.bytes, bytes.window != nil else { return ProcessLabScriptWords.noBytes }
            return bytes.model.showForScript($0)
        }
        model.openFile = { [weak self] in self?.askFile(self?.window) { url in if let url { self?.open(file: url) } } }
        model.kept.onShowBytes = { [weak self] in self?.showBytes($0) }
        model.showCode = { [weak self] in self?.showCode($0) }      // #3481
        model.showPicture = { [weak self] in self?.showPicture($0) }        // #3502
        model.kept.onShowCode = { [weak self] in self?.showCode($0) }
        model.uses.onShowBytes = { [weak self] in self?.showBytes($0) }       // #3485
        model.uses.onGo = { [weak self] in self?.goTo($0) }
        model.showWays = { [weak self] in self?.showWays($0) }      // #3497
        model.kept.onWays = { [weak self] in self?.showWays($0) }
        func watch(_ center: NotificationCenter, _ name: Notification.Name, _ object: AnyObject?, _ run: @escaping @MainActor () -> Void) {
            observers.append(center.addObserver(forName: name, object: object, queue: .main) { _ in MainActor.assumeIsolated { run() } })
        }
        watch(.default, NSWindow.didChangeOcclusionStateNotification, window) { [weak self] in self?.look() }
        watch(.default, NSWindow.willCloseNotification, window) { [weak self] in self?.closed() }
        watch(quitting, NSApplication.willTerminateNotification, nil) { [weak self] in
            // #3532: also in its last step, when all was read: nothing of an unfinished file stays.
            self?.saving?.sheet.leave()
            self?.writing?.sheet.leave()
            self?.scripts?.scripts.close()      // #3546: what was typed is saved first
            self?.ways?.model.starts.close()    // #3617: no file of a saved start stays open
            self?.model?.close(isQuitting: true)
        }
        present(window)
        look()
        model.saved.offer()
    }

    func close() { window?.close() }

    private func look() { if let window { model?.isVisible = !isCovered(window) } }

    /// sec-1, W2: the session is closed before it is let go.
    private func closed() {
        guard let window else { return }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            quitting.removeObserver(observer)
        }
        observers = []
        savedMemoryQuestion = nil
        files?.close()
        names?.close()
        regions?.close()
        texts?.close()
        bytes?.close()
        code?.close()
        picture?.close()
        small?.close()
        changes?.close()
        scripts?.close()
        fileBytes.close()
        structures?.end()
        ways?.end()
        (structures, ways) = (nil, nil)
        model?.close()
        (self.window, model) = (nil, nil)
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    /// #3444: the title says which file it is, and that it is not saved.
    private func connect(_ saved: ProcessLabSaved, _ window: NSWindow) {
        saved.window = { [weak window] in window }
        saved.closeWindow = { [weak window] in window?.close() }
        saved.onTitle = { [weak saved, weak window] in
            guard let saved, let window else { return }
            let title = saved.title(Self.title)
            if window.title != title { window.title = title }
            window.isDocumentEdited = saved.isEdited
        }
        (window as? ProcessLabNSWindow)?.mayClose = { [weak self, weak saved] in self?.mayCloseWriting() != false && self?.mayCloseScripts() != false && saved?.mayClose() ?? true }
    }

    private func showFiles() {
        guard let model else { return }
        if let files { return files.show() }
        let new = makeFiles(model.session)
        new.model.onShowBytes = { [weak self] in self?.showBytes($0) }      // #3445
        new.model.onShowCode = { [weak self] in self?.showCode($0) }      // #3505
        new.onClose = { [weak self] in self?.files = nil }
        files = new
        new.model.texts.uses = model.uses       // #3485
        // #3623
        new.model.fixed.own = model.own
        new.model.fixed.onKeep = { [weak model] in model?.keepFixed($0, as: $1, of: $2) ?? "" }
        // #3443
        new.model.onGo = { [weak self] in self?.goTo($0) }
        new.model.nameSheet = { [weak own = model.own] in own?.sheet(for: $0, $1) }
        new.show()
    }

    /// #3443
    private func showNames() {
        guard let model else { return }
        if let names { return names.show() }
        let new = makeNames(model.own)
        new.onClose = { [weak self] in self?.names = nil }
        new.list.onWent = { [weak self] in if let window = self?.window { self?.present(window) } }
        names = new
        new.show()
    }
    /// From another window: this one comes to the front.
    private func goTo(_ address: UInt64) {
        guard let model, let window else { return }
        model.own.onGoTo(address)
        present(window)
    }

    /// #3446
    private func showRegions() {
        guard let model else { return }
        if let regions { return regions.show() }
        let new = makeRegions(model.session)
        new.model.libraries = { [weak model] in model?.libraries }
        new.model.showBytes = { [weak self] in self?.showBytes($0) }
        new.model.showCode = { [weak self] in self?.showCode($0) }      // #3481
        new.model.showPicture = { [weak self] in self?.showPicture($0) }        // #3502
        new.model.showTexts = { [weak self] in self?.showTexts() }      // #3530
        new.model.whyNotSearch = { [weak model] in model?.whyNotSearchOnly }
        new.model.search = { [weak self] region in
            guard let self, let model = self.model else { return nil }
            let words = model.searchOnly(region)
            self.show()
            return words
        }
        new.model.saveMemory = { [weak self] in self?.save(memory: $0, isOfBytes: false) }      // #3531
        new.model.loadMemory = { [weak self] in self?.loadMemory(isOfBytes: false) }      // #3532
        new.model.fillMemory = { [weak self] in self?.fillMemory($0, isOfBytes: false) }
        new.onClose = { [weak self] in
            self?.endSaving(isOfBytes: false)
            self?.regions = nil
        }
        regions = new
        new.show()
    }

    /// #3530
    private func showTexts() {
        guard let model else { return }
        if let texts { return texts.show() }
        let new = makeTexts(model)
        new.onClose = { [weak self] in self?.texts = nil }
        texts = new
        new.show()
    }

    /// #3445
    private func showBytes(_ address: UInt64?) {
        guard let model else { return }
        let window = bytes ?? makeBytes(model)
        if bytes == nil {
            window.model.onOpenFile = { [weak self] in self?.open(file: $0) }
            window.model.showRegions = { [weak self] in self?.showRegions() }
            window.model.showStructure = { [weak self] in self?.showStructures([$0], adds: false) }
            window.model.showCode = { [weak self] in self?.showCode($0) }      // #3481
            window.model.showPicture = { [weak self] in self?.showPicture($0) }        // #3502
            window.model.saveMemory = { [weak self] in self?.save(memory: [$0], isOfBytes: true) }      // #3531
            window.model.loadMemory = { [weak self] in self?.loadMemory(isOfBytes: true) }      // #3532
            window.model.fillMemory = { [weak self] in self?.fillMemory($0, isOfBytes: true) }
            window.onClose = { [weak self] in
                self?.endSaving(isOfBytes: true)
                self?.bytes = nil
            }
            bytes = window
        }
        if let address { window.model.show(address) }
        window.show()
    }

    /// #3531
    private func save(memory ranges: [ClosedRange<UInt64>], isOfBytes: Bool) {
        guard let model, let over = isOfBytes ? bytes?.window : regions?.window else { return }
        // One that stands over the other window is ended only by the person.
        if let sheet = saving?.sheet ?? writing?.sheet { return present(sheet.sheetParent ?? over) }
        let sheet = makeSaving(ranges, model)
        sheet.onLeave = { [weak self] in self?.saving = nil }
        saving = (sheet, isOfBytes)
        begin(sheet, over)
    }
    /// The window below it closes: the work ends, and nothing of its file stays.
    private func endSaving(isOfBytes: Bool) {
        if let saving, saving.isOfBytes == isOfBytes { saving.sheet.leave() }
        // #3532: what it has written is put back.
        if let writing, writing.isOfBytes == isOfBytes { writing.sheet.leave() }
    }

    /// #3532: asks for the file first.
    private func loadMemory(isOfBytes: Bool) {
        guard let model, savedMemoryQuestion == nil, ProcessLabLargeWrite.whyNot(model.session) == nil, let over = isOfBytes ? bytes?.window : regions?.window else { return }
        if let sheet = saving?.sheet ?? writing?.sheet { return present(sheet.sheetParent ?? over) }
        lastSavedMemoryQuestion += 1
        let mine = lastSavedMemoryQuestion
        savedMemoryQuestion = mine
        askSavedMemory(over) { [weak self] url in
            guard let self, savedMemoryQuestion == mine else { return }
            savedMemoryQuestion = nil
            if let url, let model = self.model { begin(makeLoading(url, model), isOfBytes) }
        }
    }
    private func fillMemory(_ range: ClosedRange<UInt64>, isOfBytes: Bool) {
        guard let model, ProcessLabLargeWrite.whyNot(model.session) == nil else { return }
        begin(makeFilling(range, model), isOfBytes)
    }
    private func begin(_ sheet: ProcessLabWriteSheet, _ isOfBytes: Bool) {
        // The window can be gone since the file was asked for.
        guard let over = isOfBytes ? bytes?.window : regions?.window else { return sheet.model.end() }
        if let there = saving?.sheet ?? writing?.sheet {
            sheet.model.end()
            return present(there.sheetParent ?? over)
        }
        sheet.onLeave = { [weak self] in self?.writing = nil }
        writing = (sheet, isOfBytes)
        begin(sheet, over)
    }

    /// #3481
    private func showCode(_ address: UInt64?) {
        guard let model else { return }
        let held = code ?? makeCode(model)
        if code == nil {
            held.model.showBytes = { [weak self] in self?.showBytes($0) }
            held.model.keep = { [weak model] in model?.keepAddress($0) ?? "" }
            held.model.nameSheet = { [weak self, weak own = model.own, weak held] in if let self, let own, let window = held?.window { begin(own.sheet(for: $0, ""), window) } }
            held.model.noteSheet = { [weak self, weak own = model.own, weak held] in if let self, let own, let window = held?.window { begin(own.noteSheet(for: $0), window) } }      // #3504
            held.model.isReadElsewhere = { [weak self, weak own = model.own] in self?.files != nil || own?.isVisible == true }
            held.onClose = { [weak self] in self?.code = nil }
            code = held
        }
        if let address { held.model.show(address) }
        held.show()
    }

    /// #3502
    private func showPicture(_ address: UInt64?) {
        guard let model else { return }
        let held = picture ?? makePicture(model)
        if picture == nil {
            held.model.showBytes = { [weak self] in self?.showBytes($0) }
            held.onClose = { [weak self] in self?.picture = nil }
            picture = held
        }
        if let address { held.model.show(address) }
        held.show()
    }

    /// #3490: by the Open panel or a drop. The lab was closed meanwhile: nothing opens.
    private func open(file: URL) {
        if let model { fileBytes.open(file, locale: model.session.locale) }
    }

    /// #3468
    private func showSmallPanel() {
        guard let model else { return }
        if let small { return small.show() }
        let new = makeSmall(model)
        new.onClose = { [weak self] in self?.small = nil }
        small = new
        new.show()
    }

    /// #3503
    private func showChanges() {
        guard let model else { return }
        if let changes { return changes.show() }
        let new = makeChanges(model)
        new.onClose = { [weak self] in self?.changes = nil }
        changes = new
        new.show()
    }

    /// #3546
    private func showScripts() {
        guard let model else { return }
        if let scripts { return scripts.show() }
        let new = makeScripts(model)
        new.onClose = { [weak self] in self?.scripts = nil }
        scripts = new
        new.show()
    }
    /// #3571: while it writes or puts back, the sheet comes to the front: its Cancel is the way out, and it says how that went.
    /// #3575: unless the tool does not answer: then closing is the way out.
    private func mayCloseWriting() -> Bool {
        if writing?.sheet.model.isStuck == true { return true }
        guard let writing, writing.sheet.model.isAtWork else { return true }
        if let over = writing.sheet.sheetParent ?? (writing.isOfBytes ? bytes?.window : regions?.window) { present(over) }
        return false
    }
    /// A script that could not be saved: its window comes to the front and says so, once.
    private func mayCloseScripts() -> Bool {
        guard let scripts, !scripts.scripts.mayClose() else { return true }
        scripts.show()
        return false
    }

    /// #3453: none: the window alone.
    private func showStructures(_ addresses: [UInt64], adds: Bool) {
        guard let model else { return }
        let window = structures ?? makeStructures(model)
        structures = window
        window.show()
        if adds { window.model.add(addresses) } else { window.model.open(addresses) }
    }

    /// #3497: closed and opened again it still has its search and its list.
    private func showWays(_ address: UInt64?) {
        guard let model else { return }
        let window = ways ?? makeWays(model)
        ways = window
        window.model.starts.onWait = { [weak model] in model?.waysWait = $0 }
        window.show()
        if let address { window.model.show(address) }
    }

    private func show(sheet kind: ProcessLabModel.Sheet) {
        guard let window, let model, sheet == nil else { return }
        let s = ThemeRuntime.scale, controller: NSViewController, size: NSSize
        switch kind {
        case .picker: (controller, size) = (Self.host { ProcessLabPickerSheet(model: model) }, ProcessLabPickerView.usualSize(scale: s))
        case .saved: (controller, size) = (Self.host { ProcessLabSavedSheet(saved: model.saved) }, ProcessLabSavedSheet.size(model.saved.sheet, scale: s))
        case .practice: (controller, size) = (Self.host { ProcessLabPracticeSheet(model: model) }, ProcessLabPracticeSheet.size(scale: s))
        case .add: (controller, size) = (Self.host { ProcessLabAddSheet(add: ProcessLabAdd(model)) }, ProcessLabAddSheet.size(scale: s))
        }
        let sheet = NSWindow(contentViewController: controller)
        sheet.styleMask = [.titled]
        sheet.isReleasedWhenClosed = false
        sheet.isRestorable = false          // as the window: it holds an address
        sheet.isExcludedFromWindowsMenu = true
        sheet.setContentSize(size)
        self.sheet = sheet
        begin(sheet, window)
    }

    private func endSheet() {
        guard let sheet, let window else { return }
        self.sheet = nil
        end(sheet, window)
        sheet.orderOut(nil)
        DispatchQueue.main.async { sheet.contentViewController = nil }
    }

    private static func host<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> NSViewController {
        // keepsViews: a new theme or size leaves the tables, their selection and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { content() })
        hosting.sizingOptions = []
        return hosting
    }

    static func build(_ model: ProcessLabModel) -> NSWindow {
        let window = ProcessLabNSWindow(contentViewController: host { ProcessLabView(model: model) })   // closes on Command-W
        window.onKey = { [weak model] in model?.key($0) ?? false }
        window.onCloseTab = { [weak model] in model?.keyClosesTab(isRepeat: $0) ?? false }      // #3603
        window.onTurnTab = { [weak model] in model?.turnTab(back: $0) ?? false }
        window.onReturn = { [weak model] in model?.session.send(.enter) }
        window.onEscape = { [weak model] in _ = model?.escape() }
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabView.usualSize(scale: s))
        window.contentMinSize = ProcessLabView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}

/// The keys of the panel, wherever the keys are in the window: a field or a table that uses one has it first.
final class ProcessLabNSWindow: MarketplaceClosableWindow {
    /// #3503: the keys that are held with others, whenever they differ.
    var onFlags: ((NSEvent.ModifierFlags) -> Void)?
    var onKey: ((NSEvent) -> Bool)?, onReturn: (() -> Void)?, onEscape: (() -> Void)?
    /// #3444: asked by the button and by Command-W, not by `close()`.
    var mayClose: () -> Bool = { true }

    @objc func windowShouldClose(_ sender: NSWindow) -> Bool { mayClose() }

    /// #3603: Command-W alone, asked before the window closes, and Control-Tab, before AppKit moves the keys in the window. false: not taken.
    var onCloseTab: ((_ isRepeat: Bool) -> Bool)?, onTurnTab: ((_ back: Bool) -> Bool)?
    private static func held(_ event: NSEvent) -> NSEvent.ModifierFlags { event.modifierFlags.intersection([.command, .option, .control, .shift]) }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 48, Self.held(event).subtracting(.shift) == .control, onTurnTab?(Self.held(event).contains(.shift)) == true { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, Self.held(event) == .command, isCommandW(event), onCloseTab?(event.isARepeat) == true { return true }
        return onKey?(event) == true || super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        let isPlain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if isPlain, event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { onReturn?() }
        } else { super.keyDown(with: event) }
    }
    override func flagsChanged(with event: NSEvent) {
        onFlags?(event.modifierFlags)
        super.flagsChanged(with: event)
    }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}
