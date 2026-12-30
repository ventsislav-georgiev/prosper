import AppKit
import ProsperControl

// One read of a macOS setting for a running Prosper (#3338): answers its parent over a pipe and exits. Before everything
// else, so that this child changes and starts nothing.
ProtectionNoticeChild.runIfRequested()

// Migrate settings from the legacy `com.prosper.app` bundle id BEFORE anything
// reads UserDefaults.standard (the domain is keyed by bundle id).
DefaultsMigration.runIfNeeded()

// Relocate HF cache to ~/.config/prosper/hf and run one-time migration before anything else.
ModelPaths.bootstrap()

// CLI: `ProsperApp agent [--cwd <dir>] <prompt…>` queues a prompt for the running
// app (launching it if needed) and exits — must run before the single-instance
// guard or the guard would just activate the app and drop the arguments.
AgentCLI.runIfRequested()

// CLI: `ProsperApp ctl <cmd> [--json '<args>']` asks the running app over its control
// socket and exits (#1807). Before the single-instance guard for the same reason; it
// never launches the app.
ControlCLI.runIfRequested()

// Unix sockets somebody else handed us are let go here (#3082), before anything below can write to one or start a program.
// Not earlier: the callers of `agent` and `ctl` (node, for one) read the answer over a unix socket, and both have exited.
InheritedSockets.letGo()

// Headless inline-completion bench (env-gated): runs the real completion pipeline
// over a corpus and exits, no GUI/AX/ghost. For fast content/quality iteration.
HeadlessBenchCLI.runIfRequested()

// Single-instance guard. A second running copy of the SAME bundle cannot claim
// the Carbon global hotkeys (RegisterEventHotKey gives the combo to whoever
// registered first → eventHotKeyExistsErr), so a stale duplicate silently kills
// EVERY shortcut. If another instance of our bundle id is already running,
// surface it and exit instead of becoming a dead, hotkey-less zombie. Scoped to
// bundled runs (a bundle id is present); dev runs of the bare binary are exempt.
if let bundleId = Bundle.main.bundleIdentifier {
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
        .filter { $0 != NSRunningApplication.current && !$0.isTerminated }
    if let existing = others.first {
        NSLog("prosper: another instance (pid \(existing.processIdentifier)) is already running — activating it and exiting")
        existing.activate(options: [.activateAllWindows])
        exit(0)
    }
}

// Plain AppKit entry point (no @main SwiftUI App) so we keep full control over
// the status item, global hotkey, and the CGEvent tap.
let app = NSApplication.shared
// Start dock-less at runtime (no static LSUIElement in Info.plist — that flag would
// hide us from the macOS default-browser picker). DockPolicy flips to .regular only
// while a window is open. Set before app.run() so no Dock icon ever flashes.
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate
app.run()
