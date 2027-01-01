import AppKit
import ProcessMemoryCore
import ProsperEngineKernel

/// #3545: a question of a script to the person. All of its fixed words say that it is the script's: neither its name nor its text can make
/// it look like a question of Prosper or macOS.
struct ProcessLabScriptQuestion: Equatable, Sendable {
    static let mostName = 60, mostText = 500, noName = "Without a name"
    /// A script that asks again and again must not keep the person from its Stop.
    static let stop = "Stop Script"
    static let note = "This question comes from the script, not from Prosper or macOS. Never type a password here."

    /// Both cleaned and cut.
    let script: String, text: String
    /// What the field comes with; nil: yes or no.
    let usual: String?
    /// #3592: the program whose values it wants to change. This question is Prosper's own, and none of its words are the script's.
    let changes: String?

    init(script: String, text: String = "", usual: String? = nil, changes: String? = nil) {
        // With a quotation mark of its own it could seem to end, and to go on as Prosper.
        func quoted(_ text: String) -> String { text.replacing(/[\u{201C}-\u{201F}]/, with: "\"") }
        func clean(_ text: String, _ most: Int) -> String {
            OutsideText.shown(LabText.clean(text, most: most), max: most)
        }
        let name = quoted(clean(script, Self.mostName))
        (self.script, self.text, self.usual) = (name.isEmpty ? Self.noName : name, quoted(clean(text, Self.mostText)), usual.map { clean($0, Self.mostText) })
        self.changes = changes.map { quoted(clean($0, Self.mostName)) }
    }

    var title: String {
        guard let changes else { return "The script \u{201C}\(script)\u{201D} asks:" }
        return "Let the script \u{201C}\(script)\u{201D} change and hold values in \u{201C}\(changes)\u{201D}?"
    }
    var body: String { changes == nil ? "\u{201C}\(text)\u{201D}\n\n\(Self.note)" : Self.danger }
    static let danger = "Prosper asks this, not the script. Until this run ends, the script may change and hold any value in this program, as often as it likes. A value that it holds is written again and again, and is let go when the run ends. A wrong value can make the program crash or lose what it has not saved. What the script wrote can be taken back while the program is open."
    var buttons: (take: String, leave: String) {
        if changes != nil { return ("Let It Change Values", "Don\u{2019}t Allow") }
        return usual == nil ? ("Yes", "No") : ("Answer", "Cancel")
    }

    /// `typed`: what stands in the field.
    func reply(takes: Bool, typed: String) -> ProcessLabScriptReply {
        guard usual != nil else { return takes ? .yes : .no }
        return takes ? .text(typed) : .not(ProcessLabScriptWords.noAnswer)
    }
}

extension ProcessLabScriptQuestion: CustomStringConvertible, CustomReflectable {
    var description: String { "question of \(text.utf8.count) bytes" }
    var customMirror: Mirror { Mirror(self, children: ["sizes": description]) }
}

enum ProcessLabScriptReply: Equatable, Sendable {
    case yes, no, text(String)
    /// The script ends here.
    case stop
    /// No answer, and why.
    case not(String)
}

/// Who puts a question before the person, or a made-up one. One at a time: ProcessLabScriptDesk sees to that.
@MainActor
protocol ProcessLabScriptAsker: AnyObject {
    /// nil: it is shown, and `answer` comes once. Else why not.
    func show(_ question: ProcessLabScriptQuestion, _ answer: @escaping (ProcessLabScriptReply) -> Void) -> String?
    func takeAway()
}

/// A sheet on the window for scripts. It opens no window and brings none to the front.
@MainActor
final class ProcessLabScriptSheet: ProcessLabScriptAsker {
    private let window: () -> NSWindow?
    private var alert: NSAlert?

    init(_ window: @escaping () -> NSWindow?) { self.window = window }

    func show(_ question: ProcessLabScriptQuestion, _ answer: @escaping (ProcessLabScriptReply) -> Void) -> String? {
        // A sheet would bring a hidden window to the screen.
        guard let window = window(), window.isVisible, !window.isMiniaturized else { return ProcessLabScriptWords.noWindow }
        guard window.attachedSheet == nil else { return ProcessLabScriptWords.otherSheet }
        let alert = NSAlert(), buttons = question.buttons
        (alert.messageText, alert.informativeText) = (question.title, question.body)
        // Not Prosper's own picture, but for the question that is its own.
        if question.changes == nil, let icon = NSImage(systemSymbolName: "scroll", accessibilityDescription: "Script") { alert.icon = icon }
        let take = alert.addButton(withTitle: buttons.take), leave = alert.addButton(withTitle: buttons.leave)
        let stop = alert.addButton(withTitle: ProcessLabScriptQuestion.stop)
        Self.keys(take, leave, stop, hasField: question.usual != nil)
        // Nor does Space give a yes, where the keyboard goes through the buttons.
        alert.window.initialFirstResponder = leave
        var field: NSTextField?
        let keys = ProcessLabScriptFieldKeys(alert.window)
        let gate = ProcessLabScriptGate(keys, [(take, .alertFirstButtonReturn), (leave, .alertSecondButtonReturn), (stop, .alertThirdButtonReturn)], late: question.changes == nil ? nil : take) { [weak alert] code in
            guard let sheet = alert?.window else { return }
            sheet.sheetParent?.endSheet(sheet, returnCode: code)
        }
        if let usual = question.usual {
            let made = NSTextField(string: usual)
            made.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            made.setAccessibilityLabel("Answer to the script")
            (alert.accessoryView, field) = (made, made)
            alert.window.initialFirstResponder = made
            made.delegate = keys
        }
        self.alert = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert, keys, gate] response in      // the field does not hold its delegate, nor a button its target
            if let self, self.alert === alert { self.alert = nil }
            keys.end()
            gate.end()
            answer(response == .alertThirdButtonReturn ? .stop : question.reply(takes: response == .alertFirstButtonReturn, typed: field?.stringValue ?? ""))
        }
        keys.look()
        return nil
    }

    /// It comes while the person may be typing in the window: Return gives no yes, and an answer only as ProcessLabScriptFieldKeys
    /// lets it. Command-Period ends the script, as in the window; without a key of its own macOS would take it for Escape.
    static func keys(_ take: NSButton, _ leave: NSButton, _ stop: NSButton, hasField: Bool) {
        (take.keyEquivalent, leave.keyEquivalent, stop.keyEquivalent) = (hasField ? "\r" : "", "\u{1B}", ".")
        stop.keyEquivalentModifierMask = .command
    }

    func takeAway() {
        guard let sheet = alert?.window else { return }
        alert = nil
        sheet.sheetParent?.endSheet(sheet, returnCode: .abort)
    }
}

/// #3574: the sheet comes over the editor where the person types, and its field takes the keys: the rest of a line and its Return
/// would be the answer. Return in the field counts one second after the sheet is on the screen; the button counts at once. What was typed
/// stays in the field, and so does the cursor: Tab would lead the next keys to the buttons.
@MainActor
final class ProcessLabScriptFieldKeys: NSObject, NSTextFieldDelegate {
    static let wait = 1.0
    private let isSeen: () -> Bool, now: () -> TimeInterval, pressed: () -> TimeInterval?, repeats: () -> Bool
    private var since: TimeInterval?, observer: (any NSObjectProtocol)?
    /// The sheet is seen for the first time.
    var onSeen: () -> Void = {}

    /// `pressed`: when the key was pressed; one that waited while Prosper was busy is as old as it is. `repeats`: it is a key that is held down.
    init(_ sheet: NSWindow?, isSeen: (() -> Bool)? = nil, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         pressed: @escaping () -> TimeInterval? = { NSApp?.currentEvent.flatMap { $0.type == .keyDown ? $0.timestamp : nil } },
         repeats: @escaping () -> Bool = { NSApp?.currentEvent.map { $0.type == .keyDown && $0.isARepeat } ?? false }) {
        (self.isSeen, self.now, self.pressed, self.repeats) = (isSeen ?? { [weak sheet] in sheet?.occlusionState.contains(.visible) == true }, now, pressed, repeats)
        super.init()
        guard let sheet else { return }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: sheet, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
    }

    /// The second begins when it is seen first.
    func look() {
        guard since == nil, isSeen() else { return }
        since = now()
        onSeen()
    }

    /// #3592: a key that is held down answers nothing: it was pressed for what stood there before.
    var isHeld: Bool { repeats() }
    var isEarly: Bool {
        look()
        guard let since else { return true }
        return (pressed() ?? now()) - since < Self.wait
    }

    func end() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// true: the key does nothing.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy act: Selector) -> Bool {
        guard [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:))].contains(act) else { return false }
        return isHeld || isEarly
    }
}

/// #3592: what the buttons of a question do. None hears a key that is held down, and `late` gives its yes only a second after the sheet is
/// seen: till then it is grey.
@MainActor
final class ProcessLabScriptGate: NSObject {
    private let keys: ProcessLabScriptFieldKeys, codes: [(button: NSButton, code: NSApplication.ModalResponse)], late: NSButton?
    private var answer: ((NSApplication.ModalResponse) -> Void)?

    init(_ keys: ProcessLabScriptFieldKeys, _ codes: [(button: NSButton, code: NSApplication.ModalResponse)], late: NSButton?,
         later: @escaping (Double, @escaping @MainActor () -> Void) -> Void = { seconds, run in DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { run() } } },
         _ answer: @escaping (NSApplication.ModalResponse) -> Void) {
        (self.keys, self.codes, self.late, self.answer) = (keys, codes, late, answer)
        super.init()
        for one in codes { (one.button.target, one.button.action) = (self, #selector(press(_:))) }
        guard let late else { return }
        late.isEnabled = false
        keys.onSeen = { [weak late] in later(ProcessLabScriptFieldKeys.wait) { late?.isEnabled = true } }
    }

    @objc func press(_ button: NSButton) {
        guard !keys.isHeld, button !== late || !keys.isEarly, let code = codes.first(where: { $0.button === button })?.code else { return }
        answer?(code)
    }
    func end() { answer = nil }
}
