import AppKit
import ProsperExtensionsMac
import StatsCore
import UserNotifications

/// #3442: the way to macOS' own notices. Used by ProcessInspectorWindow.shared only; a test never comes here.
@MainActor
final class ProcessNoticeCentre: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ProcessNoticeCentre()
    private var clicked: ([String: String]) -> Void = { _ in }

    /// A program without a bundle, and a test run, have no such centre: asking for it would end them.
    private static var centre: UNUserNotificationCenter? {
        MacExtensionHostServices.mayNotify(bundleID: Bundle.main.bundleIdentifier, underXCTest: MacExtensionHostServices.underXCTest) ? .current() : nil
    }

    func listen(_ clicked: @escaping ([String: String]) -> Void) {
        self.clicked = clicked
        Self.centre?.delegate = self
    }

    /// The question comes once, whatever is asked for later; so the sound is in it from the start.
    static func ask() async -> Bool { await (try? centre?.requestAuthorization(options: [.alert, .sound])) ?? false }
    static func isAllowed() async -> Bool { centre == nil ? false : await PermissionsManager.notificationStatus() }

    static func send(_ notice: ProcessNotice) async -> Bool {
        guard let centre, await isAllowed() else { return false }
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.userInfo) = (notice.title, notice.body, notice.target.info)
        if notice.hasSound { content.sound = .default }
        // The same identifier: it takes the place of the older one of its kind.
        try? await centre.add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let request = response.notification.request, info = request.content.userInfo as? [String: String] ?? [:]
        let isOurs = request.identifier.hasPrefix(ProcessNotice.mark) && response.actionIdentifier == UNNotificationDefaultActionIdentifier
        if isOurs { DispatchQueue.main.async { MainActor.assumeIsolated { Self.shared.clicked(info) } } }
        done()
    }

    /// While Prosper is in front. Prosper's other notices stay as they were before there was a delegate: in the list only.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done(notification.request.identifier.hasPrefix(ProcessNotice.mark) ? [.banner, .list, .sound] : [])
    }
}

extension ProcessNotices {
    func goLive() {
        use(Tools(
            ask: ProcessNoticeCentre.ask, isAllowed: ProcessNoticeCentre.isAllowed, send: ProcessNoticeCentre.send,
            listen: { [weak self] in ProcessNoticeCentre.shared.listen { self?.clicked($0) } },
            openSettings: PermissionsManager.openNotificationSettings,
            load: { Preferences.processInspectorNotices }, keep: { Preferences.processInspectorNotices = $0 },
            after: { seconds, run in
                let task = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(seconds))
                    if !Task.isCancelled { run() }
                }
                return { task.cancel() }
            },
            maker: { ProcessNoticeWords.maker(LaunchSignerStore.live.signer($0)) },
            services: .init(folders: LaunchFolderFiles.folders(home: NSHomeDirectory()),
                            load: { Preferences.processInspectorKnownServices }, keep: { Preferences.processInspectorKnownServices = $0 })))
    }
}
