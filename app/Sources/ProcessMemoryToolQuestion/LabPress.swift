import AppKit
import LocalAuthentication

/// #3425: a button that says yes. It handles the mouse and the keyboard itself, so that it knows of each press whether the event it
/// was given came from the person's hand. What presses it in any other way (help by voice or by a switch, screen sharing, another
/// program) runs its action too, with `isByHand` false, and then macOS asks the person.
package final class LabYesButton: LabQuestionButton {
    /// Only while its action runs for events that all came from the hand.
    private(set) var isByHand = false
    /// #3483: only while its action runs for events that a device made. Another program may have changed them on their way.
    private(set) var isByDevice = false
    /// Only while its action runs for Space.
    private(set) var isByKey = false
    /// A seam: what the person's mouse does next while it is held; nil: nothing more comes.
    var next: @MainActor (NSWindow) -> NSEvent? = {
        $0.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture, inMode: .eventTracking, dequeue: true)
    }

    /// macOS writes both into an event: the sender's number over whatever a sender wrote there (measured for an event sent to one
    /// program), 0 for a device. The state alone proves nothing, a sender can choose it.
    static func isByHand(_ event: NSEvent) -> Bool {
        guard let told = event.cgEvent else { return false }
        return told.getIntegerValueField(.eventSourceUnixProcessID) == 0
            && told.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
    }

    /// #3475: what another program may have changed on its way is not by the hand.
    func press(byHand: Bool) {
        isByDevice = byHand
        isByHand = byHand && (window as? LabQuestionPanel)?.mayBeTouched(isByKey ? .keys : .mouse) == false
        defer {
            isByHand = false
            isByDevice = false
        }
        sendAction(action, to: target)
    }

    /// Not AppKit's own way: while that waits for the mouse to be let go, a press by another program runs the action inside of it.
    package override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let isDownByHand = Self.isByHand(event)
        highlight(true)
        defer { highlight(false) }
        while let window, let event = next(window) {
            let isInside = bounds.contains(convert(event.locationInWindow, from: nil))
            if event.type == .leftMouseUp {
                if isInside { press(byHand: isDownByHand && Self.isByHand(event)) }
                return
            }
            highlight(isInside)
        }
    }

    /// Space, once for each time it goes down. #3438: by the hand only where the hand brought the focus: a program can move it here
    /// while the person types, and the next Space would be a yes.
    package override func keyDown(with event: NSEvent) {
        guard event.keyCode == 49, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        isByKey = true
        defer { isByKey = false }
        if isEnabled, !event.isARepeat { press(byHand: Self.isByHand(event) && (window as? LabQuestionPanel)?.focusByHand === self) }
    }
}

/// #3425: macOS' own question whether it is the person: Touch ID or the password.
package enum LabPresence: Sendable {
    case yes, no
    /// No password is set, or nobody can be asked here.
    case cannotAsk

    /// `answer` comes on any thread. What it gives back takes the question away.
    @MainActor static func system(_ reason: String, _ answer: @escaping @Sendable (LabPresence) -> Void) -> () -> Void {
        // A new one each time: a success is never used twice.
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            answer(.cannotAsk)
            return {}
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { @Sendable isPerson, error in answer(isPerson ? .yes : of(error)) }
        return { context.invalidate() }
    }

    /// Of a question without success.
    static func of(_ error: (any Error)?) -> LabPresence {
        switch (error as? LAError)?.code {
        case .userCancel, .appCancel, .systemCancel, .authenticationFailed, .userFallback: .no
        default: .cannotAsk
        }
    }
}
