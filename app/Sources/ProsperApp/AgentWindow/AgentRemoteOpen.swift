import Foundation
import ProsperEngineKernel

/// #3300: a person's own click that opens a session of another Mac in the Agents window: on its notice (ControlSessions.open)
/// and on its row in the island. The window is shown, key and Prosper active, then its sidebar row is clicked, now or as
/// soon as it is listed (#3296); a line says it when it is not in time.
@MainActor
enum AgentRemoteOpen {
    static func open(host: String, name: String) {
        // #3296: shown before the row is there: only a window that shows asks the other Macs for their lists.
        let listed = ControlSessions.model()?.remoteLists(.remote(host: host, name: name)) == true
        guard let m = ControlSessions.showForPerson() else { return listed ? () : sayNotListed("\(name) on \(host)") }   // the island is off
        m.clickWhenListed(host: host, name: name) { sayNotListed("\(name) on \(host)") }
    }

    static func sayNotListed(_ what: String) {
        ControlSessions.say("\(OutsideText.shown(what, max: 80)) is not listed right now. Nothing was opened.")
    }
}
