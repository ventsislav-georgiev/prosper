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

    init(script: String, text: String, usual: String?) {
        // With a quotation mark of its own it could seem to end, and to go on as Prosper.
        func quoted(_ text: String) -> String { text.replacing(/[\u{201C}-\u{201F}]/, with: "\"") }
        func clean(_ text: String, _ most: Int) -> String {
            OutsideText.shown(LabText.clean(text, most: most), max: most)
        }
        let name = quoted(clean(script, Self.mostName))
        (self.script, self.text, self.usual) = (name.isEmpty ? Self.noName : name, quoted(clean(text, Self.mostText)), usual.map { clean($0, Self.mostText) })
    }

    var title: String { "The script \u{201C}\(script)\u{201D} asks:" }
    var body: String { "\u{201C}\(text)\u{201D}\n\n\(Self.note)" }
    var buttons: (take: String, leave: String) { usual == nil ? ("Yes", "No") : ("Answer", "Cancel") }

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
        // Not Prosper's own picture.
        if let icon = NSImage(systemSymbolName: "scroll", accessibilityDescription: "Script") { alert.icon = icon }
        // It comes while the person may be typing in the window: Return gives no yes.
        alert.addButton(withTitle: buttons.take).keyEquivalent = question.usual == nil ? "" : "\r"
        let leave = alert.addButton(withTitle: buttons.leave)
        leave.keyEquivalent = "\u{1B}"
        alert.addButton(withTitle: ProcessLabScriptQuestion.stop).keyEquivalent = ""
        // Nor does Space, where the keyboard goes through the buttons.
        alert.window.initialFirstResponder = leave
        var field: NSTextField?
        if let usual = question.usual {
            let made = NSTextField(string: usual)
            made.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            made.setAccessibilityLabel("Answer to the script")
            (alert.accessoryView, field) = (made, made)
            alert.window.initialFirstResponder = made
        }
        self.alert = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert] response in
            if let self, self.alert === alert { self.alert = nil }
            answer(response == .alertThirdButtonReturn ? .stop : question.reply(takes: response == .alertFirstButtonReturn, typed: field?.stringValue ?? ""))
        }
        return nil
    }

    func takeAway() {
        guard let sheet = alert?.window else { return }
        alert = nil
        sheet.sheetParent?.endSheet(sheet, returnCode: .abort)
    }
}
