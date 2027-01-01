import ProcessHelperCore

/// #3679: a job of the whole Mac to act on. Only the SHA-256 of its label goes to the helper, which looks for it in a list of its own.
package struct HelperActJob: Sendable, Equatable {
    package enum What: Sendable, CaseIterable {
        case start, restart, stop, load, unload, switchOn, switchOff

        var act: HelperJobAct {
            switch self {
            case .start: .start
            case .restart: .restart
            case .stop: .stop
            case .load: .load
            case .unload: .unload
            case .switchOn: .switchOn
            case .switchOff: .switchOff
            }
        }
    }
    package let label: String, what: What
    package init(label: String, what: What) { (self.label, self.what) = (label, what) }

    var key: HelperJobKey { HelperJobKey(label: label) }
}

/// After the yes: what the helper did, and what the list said then.
package struct HelperActJobDone: Sendable, Equatable {
    package let result: HelperResult, outcome: HelperJobOutcome?

    /// nil: it is as it was asked to be. Else what there is to say, to stand behind the job's name.
    package func sentence(_ what: HelperActJob.What) -> String? {
        switch result {
        case .done: outcome.map { Self.sentence($0, what) } ?? Self.notKnown
        case .gone: "it was left alone: it is not as it was when you were asked. Look at the list and try again."
        case .switchedOff, .notConnected, .wrongUser, .needsApproval: "it was left alone: the request ended before its turn. Ask again."
        case .unreadable: "it was left alone: the tool of macOS could not be started. Try again."
        default: Self.notKnown
        }
    }

    private static let notKnown = "it is not known yet what became of it. Look at the list again in a moment."

    private static func sentence(_ outcome: HelperJobOutcome, _ what: HelperActJob.What) -> String? {
        switch (outcome, what) {
        case (.runs, .start), (.runs, .load), (.anotherProcess, .restart), (.loaded, .stop), (.notLoaded, .stop), (.notLoaded, .unload), (.isOn, .switchOn),
             (.isOff, .switchOff): nil
        case (.notKnownYet, _): notKnown
        case (.startsAgain, _): "it ended, and macOS starts it again by itself."
        case (.sameProcess, _): "it still runs as before."
        case (.loaded, .load): "macOS has loaded it and starts it when something needs it."
        case (.loaded, .restart): "it ended and does not run again."
        case (.loaded, .unload): "it is still loaded."
        case (.loaded, _): "it does not run. A short job may have ended already."
        case (.notLoaded, _): "macOS has not loaded it."
        case (.runs, _), (.anotherProcess, _): "it runs."
        case (.isOn, _): "it is still enabled."
        case (.isOff, _): "it is still disabled."
        }
    }
}
