import Foundation
import ProsperCore
import XCTest
@testable import ProsperWinKit

/// #2608 (QA q1608 n1-n5, q1606 n1): settings.json's keys reach the services that use them: the clipboard history cap
/// bounds the store and a lowered cap trims it live, the emoji keys reach the launcher, snippetsRestoreClipboard
/// decides the long paste's restore; an unreadable file keeps the previous settings; a change of a key that waits for
/// a restart is named. Temp folders only; nothing reads or writes UserDefaults.
@MainActor
final class WindowsSettingsWiringTests: XCTestCase {
    nonisolated(unsafe) private var bound: TestBound?
    nonisolated override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }
    nonisolated override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    /// A data folder in a temp folder with settings.json holding `json`, read once.
    private func settings(_ json: String, _ label: String = #function) throws -> (DataFolder, WindowsSettingsFile) {
        let folder = try DataFolder(parent: try tempFolder(label)).create()
        try Data(json.utf8).write(to: folder.settingsFile)
        let file = WindowsSettingsFile(url: folder.settingsFile)
        file.reloadIfChanged()
        return (folder, file)
    }

    /// `count` texts "fake clip 0"... with dates one second apart (oldest first): the order never rests on the clock.
    private func add(_ count: Int, to store: ClipboardStore) {
        for index in 0..<count {
            store.insertCaptured(store.sealCapture(.text("fake clip \(index)", encrypt: true),
                                                   date: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))))
        }
    }

    private func texts(_ store: ClipboardStore) -> [String] {
        store.items.compactMap { store.text(for: $0) }
    }

    /// The shell's store (`ClipboardListener.makeStore`) takes its cap from settings.json, not the default 500.
    func testACapFromSettingsBoundsTheStore() throws {
        let (folder, file) = try settings(#"{"clipboardHistoryMaxItems": 10}"#)
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, 10)
        let store = ClipboardListener.makeStore(in: folder, settings: file)
        add(12, to: store)
        store.flush()
        XCTAssertEqual(store.items.count, 10, "the cap from settings.json did not bound the store")
        XCTAssertEqual(texts(store).first, "fake clip 11")
        XCTAssertEqual(texts(store).last, "fake clip 2", "the oldest rows were not the ones dropped")
    }

    /// A store with no settings file keeps the default cap.
    func testNoSettingsFileIsTheDefaultCap() throws {
        let folder = try DataFolder(parent: try tempFolder()).create()
        let store = ClipboardListener.makeStore(in: folder)
        add(12, to: store)
        store.flush()
        XCTAssertEqual(store.items.count, 12)
    }

    /// A lowered cap read by the settings timer trims the store at once: the oldest unpinned rows go, a pinned one
    /// stays (it does not count toward the cap), the newest stay.
    func testALoweredCapTrimsTheOldestUnpinnedRows() throws {
        let (folder, file) = try settings(#"{"clipboardHistoryMaxItems": 12}"#)
        let store = ClipboardListener.makeStore(in: folder, settings: file)
        add(12, to: store)
        XCTAssertEqual(store.items.count, 12)
        let oldest = try XCTUnwrap(store.items.last)
        XCTAssertEqual(store.text(for: oldest), "fake clip 0")
        store.togglePin(oldest)

        try Data(#"{"clipboardHistoryMaxItems": 10}"#.utf8).write(to: file.url)
        let before = file.settings
        XCTAssertTrue(file.reloadIfChanged())
        XCTAssertEqual(store.items.count, 12, "the store was trimmed before the change was applied")
        let note = WindowsLiveSettings.apply(from: before, to: file.settings, store: store, launcher: nil)
        store.flush()
        XCTAssertTrue(note == nil, "the history cap applies live; no restart note")
        XCTAssertEqual(store.items.count, 11, "the lowered cap did not trim the store")
        XCTAssertEqual(store.items.filter { !$0.pinned }.count, 10)
        XCTAssertEqual(store.items.first.flatMap { store.text(for: $0) }, "fake clip 0", "the pinned row was dropped")
        XCTAssertTrue(store.items.first?.pinned == true)
        XCTAssertFalse(texts(store).contains("fake clip 1"), "the oldest unpinned row was kept")
        // 11 unpinned rows (1...11) over a cap of 10: only "fake clip 1" goes.
        XCTAssertTrue(texts(store).contains("fake clip 2"), "a row inside the cap was dropped")
        XCTAssertTrue(texts(store).contains("fake clip 11"), "the newest row was dropped")
    }

    /// The emoji keys reach the launcher's preferences, at launch (`launcherPreferences`) and after a change
    /// (`WindowsLiveSettings.apply` sets the model's).
    func testEmojiKeysReachTheLauncher() async throws {
        let (_, file) = try settings(#"{"emojiSuggestionsEnabled": false, "emojiSkinTone": "\#(EmojiSkinTone.dark.rawValue)", "emojiGender": "\#(EmojiGender.female.rawValue)"}"#)
        let preferences = file.settings.launcherPreferences
        XCTAssertFalse(preferences.emojiSuggestionsEnabled)
        XCTAssertEqual(preferences.emojiSkinTone, .dark)
        XCTAssertEqual(preferences.emojiGender, .female)
        let defaults = WindowsSettings().launcherPreferences
        XCTAssertEqual(defaults.emojiSuggestionsEnabled, SettingsKeys.Defaults.emojiSuggestionsEnabled)
        XCTAssertEqual(defaults.emojiSkinTone, SettingsKeys.Defaults.emojiSkinTone)
        XCTAssertEqual(defaults.emojiGender, SettingsKeys.Defaults.emojiGender)

        let model = LauncherModel(preferences: preferences, currency: nil, apps: nil)
        let off = await model.update(query: ":smile")
        XCTAssertTrue(off?.kind != .emoji, "emoji answered with emojiSuggestionsEnabled false")

        let before = file.settings
        try Data(#"{"emojiSuggestionsEnabled": true}"#.utf8).write(to: file.url)
        XCTAssertTrue(file.reloadIfChanged())
        XCTAssertTrue(WindowsLiveSettings.apply(from: before, to: file.settings, store: nil, launcher: model) == nil)
        XCTAssertTrue(model.preferences.emojiSuggestionsEnabled)
        XCTAssertEqual(model.preferences.emojiSkinTone, SettingsKeys.Defaults.emojiSkinTone)
        let on = await model.update(query: ":smile")
        XCTAssertEqual(on?.kind, .emoji, "the emoji key's change did not reach the launcher")
        XCTAssertEqual(on?.value, "😄")
    }

    /// snippetsRestoreClipboard false: the long paste still pastes, but the previous clipboard is not put back (the
    /// Mac's rule). The default (true) restores (SnippetExpansionTests.testALongSnippetPastesAndRestoresWithTheOwnWriteFormats).
    func testRestoreClipboardOffLeavesTheSnippetOnTheClipboard() throws {
        let (_, file) = try settings(#"{"snippetsRestoreClipboard": false}"#)
        XCTAssertFalse(file.settings.snippetsRestoreClipboard)
        let clipboard = FakeSnippetClipboard(content: .text("before"))
        let rig = SnippetExpansionTests.Rig(json: SnippetExpansionTests.longJSON, clipboard: clipboard)
        XCTAssertTrue(rig.keyboard.restoresClipboard, "the keyboard's default is not the Mac's default (restore)")
        rig.keyboard.restoresClipboard = file.settings.snippetsRestoreClipboard
        XCTAssertEqual(rig.type(";lg").last, true)
        rig.recorder.runPending()
        XCTAssertEqual(rig.summaries.last?.pastes, 1, "the long body was not pasted")
        XCTAssertEqual(clipboard.writes, [.text(SnippetExpansionTests.longText)])
        XCTAssertTrue(rig.delayed.delays.isEmpty, "a restore was scheduled with snippetsRestoreClipboard false")
        rig.delayed.runAll()
        XCTAssertEqual(clipboard.writes.count, 1, "the previous clipboard was put back")
        XCTAssertEqual(rig.reports, [])
    }

    /// QA q1608 n3: a file that exists but cannot be read (here a folder at its name; on Windows also an editor
    /// holding it without share-read) keeps the settings read before it, reported once; deleted, it is the defaults.
    func testAnUnreadableFileKeepsThePreviousSettings() throws {
        let (_, file) = try settings(#"{"clipboardHistoryMaxItems": 42, "shortcut.runner": {"keyCode": 49, "carbonModifiers": 4096}}"#)
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, 42)
        let kept = file.settings
        try FileManager.default.removeItem(at: file.url)
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: false)
        var reports: [String] = []
        file.report = { reports.append($0) }
        XCTAssertFalse(file.reloadIfChanged(), "an unreadable file changed the settings")
        XCTAssertEqual(file.settings, kept, "an unreadable file reset the settings (and rebound the default hotkeys)")
        XCTAssertEqual(reports, ["settings.json: the file could not be read; keeping the settings read before it"])
        XCTAssertFalse(file.reloadIfChanged())
        XCTAssertEqual(reports.count, 1, "the same unreadable file was reported again")

        try FileManager.default.removeItem(at: file.url)
        XCTAssertTrue(file.reloadIfChanged(), "a deleted file after an unreadable one did not read as the defaults")
        var defaults = WindowsSettings()
        defaults.clipboardHistoryMaxItems = 42  // #2609: the last valid cap stays
        XCTAssertEqual(file.settings, defaults)
        XCTAssertEqual(reports.count, 1)
    }

    // MARK: - #2609 (QA q1609 n1): an invalid, absent or missing cap never trims the history

    /// The default cap plus a few: the rows a fallback to the default would drop.
    private var overDefault: Int { SettingsKeys.Defaults.clipboardHistoryMaxItems + 5 }

    /// A store under a good read of cap 2000 holding `overDefault` rows; `change` then edits the file, the settings
    /// timer's reload and live apply run, and one more row is inserted. Every row stays and the cap stays 2000.
    private func assertTheCapStays(_ label: String = #function, change: (URL) throws -> Void) throws -> [String] {
        let (folder, file) = try settings(#"{"clipboardHistoryMaxItems": 2000, "snippetsAutoExpand": true}"#, label)
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, 2000)
        var reports: [String] = []
        file.report = { reports.append($0) }
        let store = ClipboardListener.makeStore(in: folder, settings: file)
        add(overDefault, to: store)
        XCTAssertEqual(store.items.count, overDefault)

        try change(file.url)
        let before = file.settings
        file.reloadIfChanged()
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, 2000, "the cap fell back from the last valid one")
        _ = WindowsLiveSettings.apply(from: before, to: file.settings, store: store, launcher: nil)
        XCTAssertEqual(store.items.count, overDefault, "the live apply trimmed the history")
        store.insertCaptured(store.sealCapture(.text("fake clip new", encrypt: true),
                                               date: Date(timeIntervalSince1970: 1_800_000_000)))
        store.flush()
        XCTAssertEqual(store.items.count, overDefault + 1, "the next insert trimmed the history")
        XCTAssertTrue(texts(store).contains("fake clip 0"), "the oldest row was dropped")
        return reports
    }

    /// "2000" quoted (a string, not a number) keeps 2000 and is reported once, naming the cap it keeps.
    func testAQuotedCapKeepsTheLastValidCap() throws {
        let reports = try assertTheCapStays { url in
            try Data(#"{"clipboardHistoryMaxItems": "2000", "snippetsAutoExpand": true}"#.utf8).write(to: url)
        }
        XCTAssertEqual(reports, ["settings.json: clipboardHistoryMaxItems is not a whole number; keeping the history "
                                 + "cap at 2000"])
    }

    /// A save without the cap key keeps 2000, silently; the other key's change still applies.
    func testAnAbsentCapKeepsTheLastValidCap() throws {
        let reports = try assertTheCapStays { url in
            try Data(#"{"snippetsAutoExpand": false}"#.utf8).write(to: url)
        }
        XCTAssertEqual(reports, [])
    }

    /// The file gone after a good read (a poll inside a save's delete+rename gap, or deleted by the user) keeps 2000;
    /// the other keys are the defaults.
    func testAMissingFileAfterAGoodReadKeepsTheLastValidCap() throws {
        let reports = try assertTheCapStays { url in try FileManager.default.removeItem(at: url) }
        XCTAssertEqual(reports, [])
    }

    /// The defaults apply only before any good read: a quoted cap at the first read is the default, reported; a
    /// valid cap after it applies, and a lowered valid cap after a quoted one still trims at once.
    func testBeforeAGoodReadTheDefaultCapAppliesAndALoweredValidCapStillTrims() throws {
        let (folder, file) = try settings(#"{"clipboardHistoryMaxItems": "2000"}"#)
        XCTAssertEqual(file.settings, WindowsSettings())
        let store = ClipboardListener.makeStore(in: folder, settings: file)
        add(12, to: store)
        try Data(#"{"clipboardHistoryMaxItems": 12}"#.utf8).write(to: file.url)
        XCTAssertTrue(file.reloadIfChanged())
        try Data(#"{"clipboardHistoryMaxItems": "x"}"#.utf8).write(to: file.url)
        XCTAssertFalse(file.reloadIfChanged())
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, 12)

        try Data(#"{"clipboardHistoryMaxItems": 10}"#.utf8).write(to: file.url)
        let before = file.settings
        XCTAssertTrue(file.reloadIfChanged())
        _ = WindowsLiveSettings.apply(from: before, to: file.settings, store: store, launcher: nil)
        store.flush()
        XCTAssertEqual(store.items.count, 10, "a valid lowered cap did not trim the store")
        XCTAssertEqual(texts(store).last, "fake clip 2")
    }

    /// The store's cap source outlives the settings file object with the last cap it gave, never the default.
    /// (Made at cap 503, read again at 2000 before the file object goes: the source gives the newer 2000.)
    func testTheCapSourceKeepsTheLastCapWhenTheFileIsGone() throws {
        var store: ClipboardStore?
        weak var gone: WindowsSettingsFile?
        do {
            let (folder, file) = try settings(#"{"clipboardHistoryMaxItems": 503}"#)
            gone = file
            let made = ClipboardListener.makeStore(in: folder, settings: file)
            store = made
            try Data(#"{"clipboardHistoryMaxItems": 2000}"#.utf8).write(to: file.url)
            XCTAssertTrue(file.reloadIfChanged())
            made.insertCaptured(made.sealCapture(.text("fake clip early", encrypt: true),
                                                 date: Date(timeIntervalSince1970: 1_600_000_000)))
        }
        XCTAssertTrue(gone == nil, "the settings file object outlived its scope; the row proves nothing")
        let kept = try XCTUnwrap(store)
        add(overDefault, to: kept)
        kept.applyMaxItemsChange()
        kept.flush()
        XCTAssertEqual(kept.items.count, overDefault + 1, "the cap source fell back from the last cap it gave")
        XCTAssertEqual(texts(kept).last, "fake clip early")
    }

    // MARK: - #2610 (QA q1610 n1): a bad cap at startup never trims the stored history to the default

    /// A fake key, so a store's index is saved and read back on the Mac (DPAPI fails closed there).
    private static let fakeKey: ClipboardCrypto.KeySource = { ClipboardCrypto.key(secret: "fake-test-secret") }

    /// What a settings file reported.
    private final class Lines { var all: [String] = [] }

    /// The run before a restart: under a good cap of 2000, `rows` rows ("fake clip 0" oldest), the `pinned` oldest
    /// pinned, saved. Returns the data folder.
    private func storedHistory(_ rows: Int, pinned: Int = 0, _ label: String = #function) throws -> DataFolder {
        let (folder, file) = try settings(#"{"clipboardHistoryMaxItems": 2000}"#, label)
        let store = ClipboardListener.makeStore(in: folder, settings: file, keySource: Self.fakeKey)
        add(rows, to: store)
        for _ in 0..<pinned {
            guard let oldest = store.items.last(where: { !$0.pinned }) else { break }
            store.togglePin(oldest)
        }
        store.flush()
        XCTAssertEqual(store.items.count, rows)
        return folder
    }

    /// The restart, as the shell does it: settings.json now holds `json` (nil: no file), read once, then the store.
    private func restart(_ folder: DataFolder, _ json: String?) throws -> (WindowsSettingsFile, ClipboardStore, Lines) {
        if let json {
            try Data(json.utf8).write(to: folder.settingsFile)
        } else {
            try FileManager.default.removeItem(at: folder.settingsFile)
        }
        let file = WindowsSettingsFile(url: folder.settingsFile)
        let lines = Lines()
        file.report = { lines.all.append($0) }
        file.reloadIfChanged()
        let store = ClipboardListener.makeStore(in: folder, settings: file, keySource: Self.fakeKey)
        return (file, store, lines)
    }

    private func insertNew(_ store: ClipboardStore) {
        store.insertCaptured(store.sealCapture(.text("fake clip new", encrypt: true),
                                               date: Date(timeIntervalSince1970: 1_800_000_000)))
        store.flush()
    }

    /// The QA ride: a quoted cap at restart over a history past the default keeps it. The cap is the unpinned rows'
    /// count (pinned rows never count), reported; the next insert drops only the oldest unpinned row, and a later
    /// save without the cap key keeps the cap.
    func testARestartWithAQuotedCapKeepsTheStoredHistory() throws {
        let folder = try storedHistory(overDefault, pinned: 2)
        let unpinned = overDefault - 2
        let (file, store, lines) = try restart(folder, #"{"clipboardHistoryMaxItems": "2000"}"#)
        XCTAssertEqual(store.items.count, overDefault, "the stored history did not load")
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, unpinned, "the cap is not the stored unpinned rows")
        XCTAssertEqual(lines.all, [
            "settings.json: clipboardHistoryMaxItems is not a whole number; keeping the history cap at "
                + "\(SettingsKeys.Defaults.clipboardHistoryMaxItems)",
            "settings.json: no valid clipboardHistoryMaxItems read yet; keeping the \(unpinned) stored clipboard rows "
                + "as the history cap until one is",
        ])
        insertNew(store)
        XCTAssertEqual(store.items.count, overDefault, "the first insert after the restart trimmed the history")
        XCTAssertEqual(store.items.first(where: { !$0.pinned }).flatMap { store.text(for: $0) }, "fake clip new",
                       "pinned rows sort first; the newest unpinned row is the new clip")
        XCTAssertFalse(texts(store).contains("fake clip 2"), "the oldest unpinned row was kept past the cap")
        XCTAssertTrue(texts(store).contains("fake clip 3"))
        XCTAssertTrue(texts(store).contains("fake clip 0") && texts(store).contains("fake clip 1"), "a pinned row went")

        try Data(#"{"snippetsAutoExpand": true}"#.utf8).write(to: file.url)
        let before = file.settings
        XCTAssertTrue(file.reloadIfChanged())
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, unpinned, "a later save without the cap fell back")
        _ = WindowsLiveSettings.apply(from: before, to: file.settings, store: store, launcher: nil)
        XCTAssertEqual(store.items.count, overDefault)
    }

    /// A key source's reads: the first fails, as DPAPI's device key unreadable at start; later ones give the fake key.
    private final class FirstReadFails: @unchecked Sendable {
        struct Unreadable: Error {}
        private let lock = NSLock()
        private var reads = 0
        /// Counts this read; true for the first.
        func fails() -> Bool {
            lock.lock(); defer { lock.unlock() }
            reads += 1
            return reads == 1
        }
    }

    /// #2612 (QA q1611 n3): the device key unreadable at the restart defers the load to the first persist with the
    /// key; under a quoted cap that merge keeps every stored row too: the cap is raised to the merged unpinned rows
    /// before the store applies it, reported.
    func testADeferredLoadWithAQuotedCapKeepsTheStoredHistory() throws {
        let folder = try storedHistory(overDefault, pinned: 2)
        try Data(#"{"clipboardHistoryMaxItems": "2000"}"#.utf8).write(to: folder.settingsFile)
        let file = WindowsSettingsFile(url: folder.settingsFile)
        let lines = Lines()
        file.report = { lines.all.append($0) }
        file.reloadIfChanged()
        let reads = FirstReadFails(), fake = Self.fakeKey
        let store = ClipboardListener.makeStore(in: folder, settings: file, keySource: {
            if reads.fails() { throw FirstReadFails.Unreadable() }
            return try fake()
        })
        XCTAssertTrue(store.items.isEmpty, "the history loaded with the key unreadable; the row proves nothing")
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, SettingsKeys.Defaults.clipboardHistoryMaxItems)
        insertNew(store)
        let merged = overDefault - 2 + 1
        XCTAssertEqual(store.items.count, overDefault + 1, "the deferred load trimmed the stored history")
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, merged, "the cap is not the merged unpinned rows")
        XCTAssertEqual(lines.all.last, "settings.json: no valid clipboardHistoryMaxItems read yet; keeping the "
                       + "\(merged) stored clipboard rows as the history cap until one is")
        XCTAssertTrue(texts(store).contains("fake clip 2"), "the oldest unpinned row went")
    }

    /// The cap key absent, or no settings.json at all (the shell writes one first; this is the reader's rule), at
    /// restart: the stored history stays too.
    func testARestartWithAnAbsentCapOrNoFileKeepsTheStoredHistory() throws {
        for (label, json) in [("absent", #"{"snippetsAutoExpand": false}"#), ("nofile", nil)] as [(String, String?)] {
            let folder = try storedHistory(overDefault, label)
            let (file, store, _) = try restart(folder, json)
            XCTAssertEqual(file.settings.clipboardHistoryMaxItems, overDefault, label)
            insertNew(store)
            XCTAssertEqual(store.items.count, overDefault, "\(label): the first insert trimmed the history")
        }
    }

    /// A valid cap is the user's: read at restart it trims the stored history at the next insert (nothing raised,
    /// nothing reported); read after a quoted one, it trims at once.
    func testAValidLowerCapStillTrimsAfterARestart() throws {
        let direct = try storedHistory(12, "direct")
        let (file, store, lines) = try restart(direct, #"{"clipboardHistoryMaxItems": 10}"#)
        XCTAssertTrue(file.capWasRead)
        XCTAssertEqual(file.settings.clipboardHistoryMaxItems, 10, "a valid cap read at restart was raised")
        XCTAssertEqual(lines.all, [])
        insertNew(store)
        XCTAssertEqual(store.items.count, 10, "a valid lower cap at restart did not trim")

        let later = try storedHistory(overDefault, "later")
        let (laterFile, laterStore, _) = try restart(later, #"{"clipboardHistoryMaxItems": "2000"}"#)
        XCTAssertFalse(laterFile.capWasRead)
        XCTAssertEqual(laterStore.items.count, overDefault)
        try Data(#"{"clipboardHistoryMaxItems": 10}"#.utf8).write(to: laterFile.url)
        let before = laterFile.settings
        XCTAssertTrue(laterFile.reloadIfChanged())
        XCTAssertTrue(laterFile.capWasRead)
        _ = WindowsLiveSettings.apply(from: before, to: laterFile.settings, store: laterStore, launcher: nil)
        laterStore.flush()
        XCTAssertEqual(laterStore.items.count, 10, "a valid lower cap after a quoted one did not trim")
        XCTAssertEqual(texts(laterStore).last, "fake clip \(overDefault - 10)")
    }

    /// A fresh store, or one under the default, with a quoted cap: the default cap, nothing reported beyond the
    /// quoted key, and the default bounds the history as it grows.
    func testAFreshOrSmallStoreWithAQuotedCapStartsAtTheDefault() throws {
        let fresh = try DataFolder(parent: try tempFolder()).create()
        let (file, store, lines) = try restart(fresh, #"{"clipboardHistoryMaxItems": "2000"}"#)
        XCTAssertEqual(file.settings, WindowsSettings())
        XCTAssertEqual(lines.all.count, 1, "a fresh store raised or lowered the cap")
        XCTAssertTrue(store.items.isEmpty)

        let small = try storedHistory(12, "small")
        let (smallFile, smallStore, smallLines) = try restart(small, #"{"clipboardHistoryMaxItems": "2000"}"#)
        XCTAssertEqual(smallFile.settings.clipboardHistoryMaxItems, SettingsKeys.Defaults.clipboardHistoryMaxItems,
                       "a history under the default lowered the cap to its size")
        XCTAssertEqual(smallLines.all.count, 1)
        add(overDefault, to: smallStore)
        smallStore.flush()
        XCTAssertEqual(smallStore.items.count, SettingsKeys.Defaults.clipboardHistoryMaxItems)
    }

    /// The raised cap is clamped to 10...5000 like any cap, and a cap read before is never raised.
    func testKeepStoredHistoryClampsAndYieldsToAReadCap() throws {
        XCTAssertEqual(WindowsSettings.clampedCap(9000), 5000)
        XCTAssertEqual(WindowsSettings.clampedCap(3), 10)
        XCTAssertEqual(WindowsSettings.clampedCap(700), 700)
        let (_, quoted) = try settings(#"{"clipboardHistoryMaxItems": "2000"}"#, "quoted")
        XCTAssertTrue(quoted.keepStoredHistory(unpinnedRows: 9000))
        XCTAssertEqual(quoted.settings.clipboardHistoryMaxItems, 5000)
        let (_, valid) = try settings(#"{"clipboardHistoryMaxItems": 300}"#, "valid")
        XCTAssertFalse(valid.keepStoredHistory(unpinnedRows: 900))
        XCTAssertEqual(valid.settings.clipboardHistoryMaxItems, 300)
    }

    /// The store's cap source gives the raised cap after the settings file object is gone.
    func testTheRaisedCapOutlivesTheSettingsFileObject() throws {
        let folder = try storedHistory(overDefault)
        var store: ClipboardStore?
        weak var gone: WindowsSettingsFile?
        do {
            let (file, made, _) = try restart(folder, #"{"clipboardHistoryMaxItems": "2000"}"#)
            gone = file
            store = made
        }
        XCTAssertTrue(gone == nil, "the settings file object outlived its scope; the row proves nothing")
        let kept = try XCTUnwrap(store)
        insertNew(kept)
        XCTAssertEqual(kept.items.count, overDefault, "the cap source fell back to the cap before the raise")
    }

    /// An unreadable file at the first read is the defaults, reported.
    func testAnUnreadableFileAtLaunchIsTheDefaultsReported() throws {
        let url = try tempFolder().appendingPathComponent("settings.json", isDirectory: false)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let file = WindowsSettingsFile(url: url)
        var reports: [String] = []
        file.report = { reports.append($0) }
        XCTAssertFalse(file.reloadIfChanged())
        XCTAssertEqual(file.settings, WindowsSettings())
        XCTAssertEqual(reports.count, 1)
        XCTAssertFalse(file.createIfMissing(), "an existing (unreadable) file was replaced")
    }

    /// QA q1608 n4: only the keys the services start from are named for a restart; the hotkeys, the cap and the emoji
    /// keys apply live.
    func testRestartKeysNameOnlyTheKeysThatWaitForARestart() {
        let base = WindowsSettings()
        var live = base
        live.clipboardHistoryMaxItems = 42
        live.emojiSuggestionsEnabled.toggle()
        live.emojiSkinTone = .dark
        live.emojiGender = .female
        live.launcherHotKey = WindowsSettings.launcherHotKeyDefault
        live.clipboardHotKey = WindowsSettings.clipboardHotKeyDefault
        XCTAssertEqual(WindowsSettings.restartKeys(from: base, to: live), [])
        XCTAssertTrue(WindowsLiveSettings.apply(from: base, to: live, store: nil, launcher: nil) == nil)

        let cases: [(String, (inout WindowsSettings) -> Void)] = [
            (SettingsKeys.clipboardHistoryEnabled, { $0.clipboardHistoryEnabled.toggle() }),
            (SettingsKeys.snippetsEnabled, { $0.snippetsEnabled.toggle() }),
            (SettingsKeys.snippetsAutoExpand, { $0.snippetsAutoExpand.toggle() }),
            (SettingsKeys.snippetsExpandOnWordBoundary, { $0.snippetsExpandOnWordBoundary.toggle() }),
            (SettingsKeys.snippetsRestoreClipboard, { $0.snippetsRestoreClipboard.toggle() }),
            (SettingsKeys.snippetsIgnoredBundleIds, { $0.snippetsIgnoredExes = ["x.exe"] }),
            // #2614: WinSparkle takes its feed before init.
            ("allowBetaUpdates", { $0.allowBetaUpdates.toggle() }),
        ]
        var all = base
        for (key, change) in cases {
            var changed = base
            change(&changed)
            change(&all)
            XCTAssertEqual(WindowsSettings.restartKeys(from: base, to: changed), [key], key)
        }
        XCTAssertEqual(WindowsSettings.restartKeys(from: base, to: all), cases.map { $0.0 })
        XCTAssertEqual(WindowsLiveSettings.apply(from: base, to: all, store: nil, launcher: nil),
                       "settings.json: " + cases.map { $0.0 }.joined(separator: ", ") + " apply at the next start of Prosper")
    }

    /// QA q1606 n1: the copy-failed status fits a narrow list's status line.
    func testTheCopyFailedStatusIsShort() {
        XCTAssertEqual(ClipboardListSession.copyFailedStatus, "Copy failed — Enter to retry")
    }

    // MARK: - Source rows (the shell and the installer are not built on the Mac; the checkout is CRLF on Windows)

    private func sourceLines(_ parts: String...) throws -> [String] {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        for part in parts { url = url.appendingPathComponent(part) }
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// main.swift hands settings.json to each service: the store's cap, the launcher's emoji keys, the snippet
    /// keyboard's restore, and the live apply in the settings timer.
    func testTheShellWiresTheSettingsIntoItsServices() throws {
        let lines = try sourceLines("Sources", "ProsperWin", "main.swift")
        for expected in [
            "store: ClipboardListener.makeStore(in: folder, settings: settings, persistDelay: delay))",
            "? MainActor.assumeIsolated({ startClipboard(owner: owner, settings: settingsFile) }) : nil",
            "let model = LauncherModel(preferences: preferences, currency: currency)",
            "startLauncher(clipboard: clipboard, folder: folder, preferences: settings.launcherPreferences)",
            "keyboard.restoresClipboard = settings.snippetsRestoreClipboard  // #2608 (QA q1608 n1)",
            "if let restart = WindowsLiveSettings.apply(from: before, to: after, store: clipboard?.store,",
            "let before = settingsFile.settings",
            "let after = settingsFile.settings",
        ] {
            XCTAssertEqual(lines.filter { $0 == expected }.count, 1, expected)
        }
    }

    /// QA q1608 n5: the default document is written atomically.
    func testCreateIfMissingWritesAtomically() throws {
        let lines = try sourceLines("Sources", "ProsperWinKit", "Settings.swift")
        XCTAssertEqual(lines.filter { $0.contains("data.write(to: url") }, ["try data.write(to: url, options: .atomic)"])
    }

    /// QA q1608 n2: the uninstaller deletes the HKCU Run value "Prosper" (and writes none at install).
    func testTheUninstallerDeletesTheRunValue() throws {
        let lines = try sourceLines("Installer", "prosper.iss")
        let run = #"Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueName: "Prosper"; "#
            + "ValueType: none; Flags: uninsdeletevalue"
        XCTAssertEqual(lines.filter { $0 == run }.count, 1)
        let section = lines.firstIndex(of: "[Registry]")
        let entry = lines.firstIndex(of: run)
        XCTAssertTrue(section != nil && entry != nil && section! < entry!, "the Run value is not in [Registry]")
        XCTAssertFalse(lines.contains { $0.hasPrefix("Root:") && $0.contains("Flags: deletekey") },
                       "the uninstaller would delete a whole key")
    }
}
