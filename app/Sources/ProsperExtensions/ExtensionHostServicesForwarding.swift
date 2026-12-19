import Foundation
import ProsperEngineKernel

/// #2746 (OQ-257, plan #2745 phase 1): a host's services written as overrides over a base. A conforming type names
/// `base` (EngineExtensionHostServices, later the Mac layer's) and implements only what it answers differently; every
/// requirement it leaves out goes to `base`, one line each below. The protocol's own defaults (ExtensionHostServices'
/// extensions) stay inert, so a test fake that conforms to ExtensionHostServices directly never gets real behaviour by
/// accident. ProsperExtensionsForwardingTests pins that every requirement has a forward here.
///
/// A type that overrides a plain call and also needs its #1550 owner form to reach that override implements the owner
/// form too: the owner forms below go to `base`, not to the type's own plain call.
package protocol ExtensionHostServicesForwarding: ExtensionHostServices {
    var base: any ExtensionHostServices { get }
}

extension ExtensionHostServicesForwarding {
    package func clipboardRead() -> String? { base.clipboardRead() }
    package func clipboardWrite(_ text: String) { base.clipboardWrite(text) }
    package func clipboardHistory(limit: Int) -> [String] { base.clipboardHistory(limit: limit) }
    package func llmComplete(_ prompt: String) async -> String { await base.llmComplete(prompt) }
    package func llmTranslate(_ text: String, target: String, source: String?) async -> String { await base.llmTranslate(text, target: target, source: source) }
    package func llmChat(_ prompt: String) async -> String { await base.llmChat(prompt) }
    package func shellRun(_ command: String) async -> String { await base.shellRun(command) }
    package func shellRunCapped(_ command: String) async -> (text: String, truncated: Bool, exit: ShellExit?) { await base.shellRunCapped(command) }
    package func processKillRefusal(pid: Int32) -> String? { base.processKillRefusal(pid: pid) }
    package func processKill(pid: Int32, force: Bool) -> String? { base.processKill(pid: pid, force: force) }
    package func httpRequest(method: String, url: String, headers: [String: String], body: String?, timeout: TimeInterval) async -> HTTPResponse? { await base.httpRequest(method: method, url: url, headers: headers, body: body, timeout: timeout) }
    package func focusedWindowFrame() -> WindowFrame? { base.focusedWindowFrame() }
    package func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { base.setFocusedWindowFrame(x: x, y: y, width: width, height: height) }
    package func currentEpochSeconds() -> Double { base.currentEpochSeconds() }
    package func currentLocalDateJSON() -> String { base.currentLocalDateJSON() }
    package func prefGet(extensionID: String, key: String) -> String? { base.prefGet(extensionID: extensionID, key: key) }
    package func prefSet(extensionID: String, key: String, value: String) { base.prefSet(extensionID: extensionID, key: key, value: value) }
    package func notify(title: String, body: String) { base.notify(title: title, body: body) }
    package func menubarSet(extensionID: String, id: String, json: String) { base.menubarSet(extensionID: extensionID, id: id, json: json) }
    package func menubarRemove(extensionID: String, id: String) { base.menubarRemove(extensionID: extensionID, id: id) }
    package func dialogPrompt(json: String) async -> String? { await base.dialogPrompt(json: json) }
    package func dialogConfirm(json: String) async -> Bool { await base.dialogConfirm(json: json) }
    package func alertShow(text: String, seconds: Double) { base.alertShow(text: text, seconds: seconds) }
    package func managedConfigCall(_ op: String, owner: ManagedConfigOwner, json: String) async -> String { await base.managedConfigCall(op, owner: owner, json: json) }
    package func appLaunchOrFocus(_ nameOrBundleID: String) { base.appLaunchOrFocus(nameOrBundleID) }
    package func appFrontmostJSON() -> String { base.appFrontmostJSON() }
    package func appWindowCount(bundleID: String) -> Int { base.appWindowCount(bundleID: bundleID) }
    package func appHide(bundleID: String) { base.appHide(bundleID: bundleID) }
    package func runAppleScript(_ source: String) -> String { base.runAppleScript(source) }
    package func keyboardCurrentSource() -> String { base.keyboardCurrentSource() }
    package func keyboardLayoutsJSON() -> String { base.keyboardLayoutsJSON() }
    package func keyboardSetSource(_ id: String) -> Bool { base.keyboardSetSource(id) }
    package func chooseApp() -> String { base.chooseApp() }
    package func menusList() -> String { base.menusList() }
    package func menusPress(_ id: String) -> Bool { base.menusPress(id) }
    package func keysSetRules(extensionID: String, json: String) { base.keysSetRules(extensionID: extensionID, json: json) }
    package func keysStroke(_ spec: String) { base.keysStroke(spec) }
    package func keysSystem(_ name: String) { base.keysSystem(name) }
    package func urlOpen(_ url: String, bundleID: String?) -> Bool { base.urlOpen(url, bundleID: bundleID) }
    package func urlDefaultBrowser() -> String { base.urlDefaultBrowser() }
    package func urlSetDefaultBrowser(_ bundleID: String) -> Bool { base.urlSetDefaultBrowser(bundleID) }
    package func fallbackList() -> String { base.fallbackList() }
    package func fallbackSave(_ json: String) { base.fallbackSave(json) }
    package func fallbackMode() -> Bool { base.fallbackMode() }
    package func fallbackSetMode(_ on: Bool) { base.fallbackSetMode(on) }
    package func fallbackImport() -> Int { base.fallbackImport() }
    package func fsExists(_ path: String) -> Bool { base.fsExists(path) }
    package func fsAttributesJSON(_ path: String) -> String { base.fsAttributesJSON(path) }
    package func fsRead(_ path: String) -> String? { base.fsRead(path) }
    package func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool) { base.fsWatch(extensionID: extensionID, path: path, handler: handler, hideSecrets: hideSecrets) }
    package func fsUnwatch(extensionID: String, path: String) { base.fsUnwatch(extensionID: extensionID, path: path) }
    package func permissionGranted(_ name: String) -> Bool { base.permissionGranted(name) }
    package func listDirectories(_ path: String) -> [String] { base.listDirectories(path) }
    package func appsSearch(_ query: String) -> String { base.appsSearch(query) }
    package func snippetsAll() -> String { base.snippetsAll() }
    package func snippetGet(name: String) -> String? { base.snippetGet(name: name) }
    package func snippetSave(json: String) { base.snippetSave(json: json) }
    package func snippetRemove(name: String) { base.snippetRemove(name: name) }
    package func snippetExpand(keyword: String, argsJSON: String?) -> String { base.snippetExpand(keyword: keyword, argsJSON: argsJSON) }
    package func snippetsPhone() -> String { base.snippetsPhone() }
    package func snippetRemovePhone(deviceID: String) { base.snippetRemovePhone(deviceID: deviceID) }
    package func snippetsTextReplacements() -> String { base.snippetsTextReplacements() }
    package func snippetConfig() -> String { base.snippetConfig() }
    package func snippetSetConfig(json: String) { base.snippetSetConfig(json: json) }
    package func snippetCollections() -> String { base.snippetCollections() }
    package func snippetSetCollections(json: String) { base.snippetSetCollections(json: json) }
    package func snippetIgnored() -> String { base.snippetIgnored() }
    package func snippetSetIgnored(json: String) { base.snippetSetIgnored(json: json) }
    package func snippetImportFile() -> String { base.snippetImportFile() }
    package func quicklinksAll() -> String { base.quicklinksAll() }
    package func quicklinkSave(json: String) { base.quicklinkSave(json: json) }
    package func filesSearch(_ optsJSON: String) async -> String { await base.filesSearch(optsJSON) }
    package func filesAct(id: String, path: String) { base.filesAct(id: id, path: path) }
    package func openWindow(extensionID: String, nodeJSON: String) { base.openWindow(extensionID: extensionID, nodeJSON: nodeJSON) }
    package func closeWindow() { base.closeWindow() }
    package func panelOpen(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String? { base.panelOpen(extensionID: extensionID, viewID: viewID, nodeJSON: nodeJSON, activate: activate) }
    package func panelUpdate(extensionID: String, viewID: String, nodeJSON: String) -> String? { base.panelUpdate(extensionID: extensionID, viewID: viewID, nodeJSON: nodeJSON) }
    package func panelClose(extensionID: String, viewID: String) { base.panelClose(extensionID: extensionID, viewID: viewID) }
    package var luaFeeds: (any ExtensionLuaFeedReading)? { base.luaFeeds }
    package func openSettings(extensionID: String, sectionID: String?, anchor: String?) { base.openSettings(extensionID: extensionID, sectionID: sectionID, anchor: anchor) }
    package func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String) { base.timerSchedule(extensionID: extensionID, id: id, every: every, seconds: seconds, handler: handler) }
    package func timerCancel(extensionID: String, id: String) { base.timerCancel(extensionID: extensionID, id: id) }
    package func timerIsScheduled(extensionID: String, id: String) -> Bool { base.timerIsScheduled(extensionID: extensionID, id: id) }
    package func log(level: String, message: String) { base.log(level: level, message: message) }
    package func envGet(_ name: String) -> String? { base.envGet(name) }
    package func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool) { base.caffeinatePreventIdleSleep(extensionID: extensionID, kind: kind, on: on) }
    package func caffeinateSetDisableLidSleep(extensionID: String, on: Bool) async { await base.caffeinateSetDisableLidSleep(extensionID: extensionID, on: on) }
    package func caffeinateSetRemoteWake(extensionID: String, enabled: Bool, deviceID: String, intervalAC: Double, intervalBatt: Double, batteryFloor: Int) async { await base.caffeinateSetRemoteWake(extensionID: extensionID, enabled: enabled, deviceID: deviceID, intervalAC: intervalAC, intervalBatt: intervalBatt, batteryFloor: batteryFloor) }
    package func networkAddressesJSON() -> String { base.networkAddressesJSON() }
    package func caffeinateLockScreen() { base.caffeinateLockScreen() }
    package func caffeinateStartScreensaver() { base.caffeinateStartScreensaver() }
    package func caffeinateSleepNow() { base.caffeinateSleepNow() }
    package func batteryPowerSource() -> String { base.batteryPowerSource() }
    package func batteryPercentage() -> Int { base.batteryPercentage() }
    package func networkIsReachable() -> Bool { base.networkIsReachable() }
    package func screenAllJSON() -> String { base.screenAllJSON() }
    package func screenLidClosed() -> Int { base.screenLidClosed() }
    package func dchSessionsJSON() -> String { base.dchSessionsJSON() }
    package func resetResources(extensionID: String) { base.resetResources(extensionID: extensionID) }
    package func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String, owner: Int) { base.timerSchedule(extensionID: extensionID, id: id, every: every, seconds: seconds, handler: handler, owner: owner) }
    package func timerCancel(extensionID: String, id: String, owner: Int) { base.timerCancel(extensionID: extensionID, id: id, owner: owner) }
    package func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool, owner: Int) { base.caffeinatePreventIdleSleep(extensionID: extensionID, kind: kind, on: on, owner: owner) }
    package func caffeinateSetDisableLidSleep(extensionID: String, on: Bool, owner: Int) async { await base.caffeinateSetDisableLidSleep(extensionID: extensionID, on: on, owner: owner) }
    package func menubarSet(extensionID: String, id: String, json: String, owner: Int) { base.menubarSet(extensionID: extensionID, id: id, json: json, owner: owner) }
    package func menubarRemove(extensionID: String, id: String, owner: Int) { base.menubarRemove(extensionID: extensionID, id: id, owner: owner) }
    package func keysSetRules(extensionID: String, json: String, owner: Int) { base.keysSetRules(extensionID: extensionID, json: json, owner: owner) }
    package func keysClearRules(extensionID: String, owner: Int) { base.keysClearRules(extensionID: extensionID, owner: owner) }
    package func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool, owner: Int) { base.fsWatch(extensionID: extensionID, path: path, handler: handler, hideSecrets: hideSecrets, owner: owner) }
    package func fsUnwatch(extensionID: String, path: String, owner: Int) { base.fsUnwatch(extensionID: extensionID, path: path, owner: owner) }
    package var configOps: ExtensionConfigOps { base.configOps }
    package func serialLidSleep(_ op: @escaping @Sendable () async -> Void) { base.serialLidSleep(op) }
}
