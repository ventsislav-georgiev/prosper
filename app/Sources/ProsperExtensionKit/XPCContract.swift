// SPDX-License-Identifier: GPL-3.0-or-later
//
// #2625: mode (b) of docs/extension-api-v2.md section 3, an extension's own app talking to Prosper over XPC. These are
// the names and @objc interfaces shared by Prosper, its bundled broker and every mode (b) app. Foundation only.
//
// The path: launchd starts Prosper's broker on the first lookup of `serviceName`. Prosper checks its front endpoint in
// with the broker over `hostCheckInName` (a second Mach name of the same job, whose listener accepts only Prosper's own
// signature). A client asks the broker for the front endpoint, asks the front for its own app's endpoint
// (`open(app:)`), and connects to that; Prosper checks the peer's signature against the enabled record on every
// connection, before any op runs. The client pins the other way too (#2654, ProsperHostPin): the broker's name, the
// front and its own endpoint each carry a code requirement for the broker or Prosper, set before resume().

import Foundation

public enum ProsperExtensionXPC {
    /// The Mach service clients look up (the broker's client side).
    public static let serviceName = "eu.illegible.prosper.extensions"
    /// The Mach service Prosper checks its endpoint in over. Its listener takes only Prosper's own signature.
    public static let hostCheckInName = "eu.illegible.prosper.extensions.host"
    /// Prosper's bundle id: the broker's host requirement pins it, and no extension may use it or any id under it.
    public static let hostBundleID = "eu.illegible.prosper"
    /// The code signing identifier a client pins on the broker's Mach name (#2654): bundle.sh must sign
    /// Contents/MacOS/ProsperExtensionBroker with `--identifier` this value (the launch agent's label).
    public static let brokerIdentifier = "eu.illegible.prosper.extensions"
    /// The team that signs Prosper and its broker (`codesign -dv` on the released Prosper.app: TeamIdentifier). A
    /// release-built client pins it on both (#2654).
    public static let hostTeamID = "V5XV3994L8"
    /// The launch agent plist bundle.sh writes at Contents/Library/LaunchAgents/<this>.
    public static let brokerPlistName = "eu.illegible.prosper.extensions.plist"
    /// The launch agent's environment key that carries the host pin (the SHA-1 of Prosper's leaf certificate).
    public static let hostLeafEnvironmentKey = "PROSPER_HOST_LEAF_SHA1"
}

/// What Prosper exports on each extension connection (section 4: one generic method, versioning in the JSON).
@objc public protocol ProsperExtensionHostXPC {
    func send(_ envelope: Data, reply: @escaping @Sendable (Data) -> Void)
    /// #2631: the one reply that carries a file: send a `files.open {session, path}` request envelope here (not
    /// through `send`, whose JSON reply cannot hold a handle; there it answers `unsupported`). The reply is the same
    /// reply envelope `send` gives plus, on success only, a read-only FileHandle on the file (nil on any error).
    /// The handle is the extension's to close; Prosper counts it as open until this connection ends (at most 8 per
    /// extension at once; past that `rate_limited`). Any other op sent here is answered as `send` answers it, with nil.
    func open(_ envelope: Data, reply: @escaping @Sendable (Data, FileHandle?) -> Void)
}

/// What a mode (b) client exports on its connection, so the host can push (`{"v":2,"event",...}`).
@objc public protocol ProsperExtensionPushXPC {
    func push(_ envelope: Data)
}

/// Prosper's front listener: hands a client the endpoint of the listener that serves its own app's record. The endpoint
/// grants nothing by itself: that listener checks the peer's signature against the record.
@objc public protocol ProsperExtensionFrontXPC {
    func open(app bundleID: String, reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void)
}

/// The broker's client side (`serviceName`).
@objc public protocol ProsperBrokerClientXPC {
    /// The front endpoint Prosper checked in, or nil while Prosper is not running.
    func endpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void)
    /// Held until Prosper checks in ("host is back"), then answered with the new endpoint. Answered at once when an
    /// endpoint is already there.
    func waitForHost(reply: @escaping @Sendable (NSXPCListenerEndpoint) -> Void)
}

/// The broker's host side (`hostCheckInName`).
@objc public protocol ProsperBrokerHostXPC {
    /// Prosper checks its front endpoint in. The reply says whether the broker took it. #2657: a broker answers false
    /// only when it has no host pin (a dev or ad-hoc build), the one cause it can name; Prosper then stops checking in
    /// until its mode (b) records change or it restarts.
    func checkIn(_ endpoint: NSXPCListenerEndpoint, reply: @escaping @Sendable (Bool) -> Void)
    /// #2657: the CFBundleVersion of the app bundle the running broker was launched from, read at its launch (nil when
    /// it had none). Prosper compares it with its own after an update. A broker before #2657 never answers.
    func build(reply: @escaping @Sendable (String?) -> Void)
    /// #2657: the broker exits, so launchd starts the new binary on the next lookup (same plist, no SMAppService
    /// unregister, no "Background Items Added"). Taken only on a pinned connection.
    func quit()
}
