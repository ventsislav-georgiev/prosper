import Foundation
import ProsperEngineKernel

/// #2746 (OQ-257, plan #2745 phase 1): a host's services written as overrides over a base. A conforming type names
/// `base` (EngineExtensionHostServices, later the Mac layer's) and implements only what it answers differently; every
/// requirement it leaves out goes to `base`, one line each below. The protocol's own defaults (ExtensionHostServices'
/// extensions) stay inert, so a test fake that conforms to ExtensionHostServices directly never gets real behaviour by
/// accident. ProsperExtensionsForwardingTests pins that every requirement has a forward here.
///
/// A type that overrides a plain call and also needs its #1550 owner form to reach that override implements the owner
/// form too: the owner forms below go to `base`, not to the type's own plain call. #3030: the same holds for
/// `processKill`: a type that overrides one of the two overrides both.
public protocol ExtensionHostServicesForwarding: ExtensionHostServices {
    var base: any ExtensionHostServices { get }
}

extension ExtensionHostServicesForwarding {
    public func clipboardRead() -> String? { base.clipboardRead() }
    public func clipboardWrite(_ text: String) { base.clipboardWrite(text) }
    public func clipboardHistory(limit: Int) -> [String] { base.clipboardHistory(limit: limit) }
    public func llmComplete(_ prompt: String) async -> String { await base.llmComplete(prompt) }
    public func llmTranslate(_ text: String, target: String, source: String?) async -> String { await base.llmTranslate(text, target: target, source: source) }
    public func llmChat(_ prompt: String) async -> String { await base.llmChat(prompt) }
    public func shellRun(_ command: String) async -> String { await base.shellRun(command) }
    public func shellRunCapped(_ command: String) async -> (text: String, truncated: Bool, exit: ShellExit?) { await base.shellRunCapped(command) }
    public func processKillRefusal(pid: Int32) -> String? { base.processKillRefusal(pid: pid) }
    public func processKill(pid: Int32, force: Bool) -> String? { base.processKill(pid: pid, force: force) }
    public func processStartTime(pid: Int32) -> UInt64? { base.processStartTime(pid: pid) }
    public func processKill(pid: Int32, force: Bool, expectedStart: UInt64) -> String? { base.processKill(pid: pid, force: force, expectedStart: expectedStart) }
    public func httpRequest(method: String, url: String, headers: [String: String], body: String?, timeout: TimeInterval) async -> HTTPResponse? { await base.httpRequest(method: method, url: url, headers: headers, body: body, timeout: timeout) }
    public func focusedWindowFrame() -> WindowFrame? { base.focusedWindowFrame() }
    public func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { base.setFocusedWindowFrame(x: x, y: y, width: width, height: height) }
    public func currentEpochSeconds() -> Double { base.currentEpochSeconds() }
    public func currentLocalDateJSON() -> String { base.currentLocalDateJSON() }
    public func prefGet(extensionID: String, key: String) -> String? { base.prefGet(extensionID: extensionID, key: key) }
    public func prefSet(extensionID: String, key: String, value: String) { base.prefSet(extensionID: extensionID, key: key, value: value) }
    public func notify(title: String, body: String) { base.notify(title: title, body: body) }
    public func menubarSet(extensionID: String, id: String, json: String) { base.menubarSet(extensionID: extensionID, id: id, json: json) }
    public func menubarRemove(extensionID: String, id: String) { base.menubarRemove(extensionID: extensionID, id: id) }
    public func dialogPrompt(json: String) async -> String? { await base.dialogPrompt(json: json) }
    public func dialogConfirm(json: String) async -> Bool { await base.dialogConfirm(json: json) }
    public func alertShow(text: String, seconds: Double) { base.alertShow(text: text, seconds: seconds) }
    public func managedConfigCall(_ op: String, owner: ManagedConfigOwner, json: String) async -> String { await base.managedConfigCall(op, owner: owner, json: json) }
    public func appLaunchOrFocus(_ nameOrBundleID: String) { base.appLaunchOrFocus(nameOrBundleID) }
    public func appFrontmostJSON() -> String { base.appFrontmostJSON() }
    public func appWindowCount(bundleID: String) -> Int { base.appWindowCount(bundleID: bundleID) }
    public func appHide(bundleID: String) { base.appHide(bundleID: bundleID) }
    public func runAppleScript(_ source: String) -> String { base.runAppleScript(source) }
    public func keyboardCurrentSource() -> String { base.keyboardCurrentSource() }
    public func keyboardLayoutsJSON() -> String { base.keyboardLayoutsJSON() }
    public func keyboardSetSource(_ id: String) -> Bool { base.keyboardSetSource(id) }
    public func chooseApp() -> String { base.chooseApp() }
    public func menusList() -> String { base.menusList() }
    public func menusPress(_ id: String) -> Bool { base.menusPress(id) }
    public func keysSetRules(extensionID: String, json: String) { base.keysSetRules(extensionID: extensionID, json: json) }
    public func keysStroke(_ spec: String) { base.keysStroke(spec) }
    public func keysSystem(_ name: String) { base.keysSystem(name) }
    public func urlOpen(_ url: String, bundleID: String?) -> Bool { base.urlOpen(url, bundleID: bundleID) }
    public func urlDefaultBrowser() -> String { base.urlDefaultBrowser() }
    public func urlSetDefaultBrowser(_ bundleID: String) -> Bool { base.urlSetDefaultBrowser(bundleID) }
    public func fallbackList() -> String { base.fallbackList() }
    public func fallbackSave(_ json: String) { base.fallbackSave(json) }
    public func fallbackMode() -> Bool { base.fallbackMode() }
    public func fallbackSetMode(_ on: Bool) { base.fallbackSetMode(on) }
    public func fallbackImport() -> Int { base.fallbackImport() }
    public func fsExists(_ path: String) -> Bool { base.fsExists(path) }
    public func fsAttributesJSON(_ path: String) -> String { base.fsAttributesJSON(path) }
    public func fsRead(_ path: String) -> String? { base.fsRead(path) }
    public func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool) { base.fsWatch(extensionID: extensionID, path: path, handler: handler, hideSecrets: hideSecrets) }
    public func fsUnwatch(extensionID: String, path: String) { base.fsUnwatch(extensionID: extensionID, path: path) }
    public func permissionGranted(_ name: String) -> Bool { base.permissionGranted(name) }
    public func listDirectories(_ path: String) -> [String] { base.listDirectories(path) }
    public func appsSearch(_ query: String) -> String { base.appsSearch(query) }
    public func snippetsAll() -> String { base.snippetsAll() }
    public func snippetGet(name: String) -> String? { base.snippetGet(name: name) }
    public func snippetSave(json: String) { base.snippetSave(json: json) }
    public func snippetRemove(name: String) { base.snippetRemove(name: name) }
    public func snippetExpand(keyword: String, argsJSON: String?) -> String { base.snippetExpand(keyword: keyword, argsJSON: argsJSON) }
    public func snippetsPhone() -> String { base.snippetsPhone() }
    public func snippetRemovePhone(deviceID: String) { base.snippetRemovePhone(deviceID: deviceID) }
    public func snippetsTextReplacements() -> String { base.snippetsTextReplacements() }
    public func snippetConfig() -> String { base.snippetConfig() }
    public func snippetSetConfig(json: String) { base.snippetSetConfig(json: json) }
    public func snippetCollections() -> String { base.snippetCollections() }
    public func snippetSetCollections(json: String) { base.snippetSetCollections(json: json) }
    public func snippetIgnored() -> String { base.snippetIgnored() }
    public func snippetSetIgnored(json: String) { base.snippetSetIgnored(json: json) }
    public func snippetImportFile() -> String { base.snippetImportFile() }
    public func quicklinksAll() -> String { base.quicklinksAll() }
    public func quicklinkSave(json: String) { base.quicklinkSave(json: json) }
    public func filesSearch(_ optsJSON: String) async -> String { await base.filesSearch(optsJSON) }
    public func filesAct(id: String, path: String) { base.filesAct(id: id, path: path) }
    public func openWindow(extensionID: String, nodeJSON: String) { base.openWindow(extensionID: extensionID, nodeJSON: nodeJSON) }
    public func closeWindow() { base.closeWindow() }
    public func panelOpen(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String? { base.panelOpen(extensionID: extensionID, viewID: viewID, nodeJSON: nodeJSON, activate: activate) }
    public func panelUpdate(extensionID: String, viewID: String, nodeJSON: String) -> String? { base.panelUpdate(extensionID: extensionID, viewID: viewID, nodeJSON: nodeJSON) }
    public func panelClose(extensionID: String, viewID: String) { base.panelClose(extensionID: extensionID, viewID: viewID) }
    public var luaFeeds: (any ExtensionLuaFeedReading)? { base.luaFeeds }
    public func openSettings(extensionID: String, sectionID: String?, anchor: String?) { base.openSettings(extensionID: extensionID, sectionID: sectionID, anchor: anchor) }
    public func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String) { base.timerSchedule(extensionID: extensionID, id: id, every: every, seconds: seconds, handler: handler) }
    public func timerCancel(extensionID: String, id: String) { base.timerCancel(extensionID: extensionID, id: id) }
    public func timerIsScheduled(extensionID: String, id: String) -> Bool { base.timerIsScheduled(extensionID: extensionID, id: id) }
    public func log(level: String, message: String) { base.log(level: level, message: message) }
    public func envGet(_ name: String) -> String? { base.envGet(name) }
    public func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool) { base.caffeinatePreventIdleSleep(extensionID: extensionID, kind: kind, on: on) }
    public func caffeinateSetDisableLidSleep(extensionID: String, on: Bool) async { await base.caffeinateSetDisableLidSleep(extensionID: extensionID, on: on) }
    public func caffeinateSetRemoteWake(extensionID: String, enabled: Bool, deviceID: String, intervalAC: Double, intervalBatt: Double, batteryFloor: Int) async { await base.caffeinateSetRemoteWake(extensionID: extensionID, enabled: enabled, deviceID: deviceID, intervalAC: intervalAC, intervalBatt: intervalBatt, batteryFloor: batteryFloor) }
    public func networkAddressesJSON() -> String { base.networkAddressesJSON() }
    public func caffeinateLockScreen() { base.caffeinateLockScreen() }
    public func caffeinateStartScreensaver() { base.caffeinateStartScreensaver() }
    public func caffeinateSleepNow() { base.caffeinateSleepNow() }
    public func batteryPowerSource() -> String { base.batteryPowerSource() }
    public func batteryPercentage() -> Int { base.batteryPercentage() }
    public func networkIsReachable() -> Bool { base.networkIsReachable() }
    public func screenAllJSON() -> String { base.screenAllJSON() }
    public func screenLidClosed() -> Int { base.screenLidClosed() }
    public func dchSessionsJSON() -> String { base.dchSessionsJSON() }
    public func resetResources(extensionID: String) { base.resetResources(extensionID: extensionID) }
    public func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String, owner: Int) { base.timerSchedule(extensionID: extensionID, id: id, every: every, seconds: seconds, handler: handler, owner: owner) }
    public func timerCancel(extensionID: String, id: String, owner: Int) { base.timerCancel(extensionID: extensionID, id: id, owner: owner) }
    public func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool, owner: Int) { base.caffeinatePreventIdleSleep(extensionID: extensionID, kind: kind, on: on, owner: owner) }
    public func caffeinateSetDisableLidSleep(extensionID: String, on: Bool, owner: Int) async { await base.caffeinateSetDisableLidSleep(extensionID: extensionID, on: on, owner: owner) }
    public func menubarSet(extensionID: String, id: String, json: String, owner: Int) { base.menubarSet(extensionID: extensionID, id: id, json: json, owner: owner) }
    public func menubarRemove(extensionID: String, id: String, owner: Int) { base.menubarRemove(extensionID: extensionID, id: id, owner: owner) }
    public func keysSetRules(extensionID: String, json: String, owner: Int) { base.keysSetRules(extensionID: extensionID, json: json, owner: owner) }
    public func keysClearRules(extensionID: String, owner: Int) { base.keysClearRules(extensionID: extensionID, owner: owner) }
    public func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool, owner: Int) { base.fsWatch(extensionID: extensionID, path: path, handler: handler, hideSecrets: hideSecrets, owner: owner) }
    public func fsUnwatch(extensionID: String, path: String, owner: Int) { base.fsUnwatch(extensionID: extensionID, path: path, owner: owner) }
    public var configOps: ExtensionConfigOps { base.configOps }
    public func serialLidSleep(_ op: @escaping @Sendable () async -> Void) { base.serialLidSleep(op) }
}
