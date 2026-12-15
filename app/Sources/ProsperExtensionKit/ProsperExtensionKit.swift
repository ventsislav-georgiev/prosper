// shortcut: in-repo target; split into its own GPLv3 package repo when the first outside extension depends on it
// SPDX-License-Identifier: GPL-3.0-or-later
//
// ProsperExtensionKit: the wire types of the extension API v2 (docs/extension-api-v2.md §4-§6), shared by Prosper
// and every native extension. Foundation only: no AppKit, no SwiftUI. The mode (b) XPC transport and reconnecting
// session (#2625) are in XPCContract.swift and ProsperExtensionSession.swift.

import Foundation

/// The protocol version every request and push carries as `"v"`.
public let prosperExtensionProtocolVersion = 2

/// The limits of §4 and §5 as constants. The checks themselves live on the host; the kit only names the numbers, so
/// the host and an extension read the same ones.
public enum ProsperExtensionLimits {
    // sessions.list / sessions.changed
    public static let sessionsMaxRows = 2_000
    public static let sessionsMaxStringBytes = 4 * 1024
    public static let sessionsChangedMaxPerSecond = 4
    // sessions.state
    public static let sessionStateMaxPerSecond = 20
    // questions.list / questions.changed
    public static let questionTextMaxBytes = 8 * 1024
    public static let questionsMaxPerSession = 200
    // prs.list / prs.changed
    public static let prsMaxPerSession = 100
    // refs.list
    public static let refsMax = 500
    public static let refsCallIntervalSeconds = 2
    // files.open
    public static let filesReadMaxBytes = 1024 * 1024
    public static let filesMaxOpen = 8
    // ledger.questions
    public static let ledgerMaxRows = 500
    // ccpool.status / ccpool.changed
    public static let ccpoolMaxPerSecond = 1
    // questions.answer
    public static let answerTextMaxBytes = 4000   // X-ray's own answer cap (XrayPanelModel.answerMax), #2629
    public static let answersMaxPerMinute = 10
    // sessions.start / sessions.stop
    public static let sessionsStartMaxPerMinute = 6
    public static let sessionsStopMaxPerMinute = 6
    // panel.open / panel.close
    public static let panelOpsMaxPerSecond = 2
    // terminal (§5)
    public static let terminalOutputChunkMaxBytes = 64 * 1024
    public static let terminalInputMaxBytes = 64 * 1024
    public static let terminalInputMaxBytesPerSecond = 1024 * 1024
    public static let terminalUnackedMaxBytes = 1024 * 1024
    public static let terminalBufferMaxBytes = 4 * 1024 * 1024
    public static let terminalSizeRange: ClosedRange<Int> = 1...1_000
    public static let terminalStreamsPerExtension = 8
    public static let terminalStreamsPerApp = 16
    // mode (b) reconnect (§3): 1 s doubling to 30 s
    public static let reconnectInitialSeconds = 1
    public static let reconnectMaxSeconds = 30
}
