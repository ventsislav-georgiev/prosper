import Foundation
import os
import ProsperEngineKernel

/// #2746 (OQ-257, plan #2745 phase 1): the engine's working services, so a host does not write them again. A host
/// passes it to ExtensionHost as is, or conforms its own type to ExtensionHostServicesForwarding with this as `base`
/// and writes only what it answers differently. Pure Foundation: wall clock, per-extension prefs on the host's store,
/// host.http, the directory listing, the address candidates and host.log; #2747: host.shell over the kernel's
/// ShellRunner and host.process over the kernel's KillProcessSupport. Every other requirement keeps the
/// protocol's inert answer (the ones with none get an inert body here), until a later phase gives it a working one.
///
/// `@unchecked Sendable`: the stored properties are a UserDefaults (thread-safe), an os.Logger and constants.
package final class EngineExtensionHostServices: ExtensionHostServices, @unchecked Sendable {
    private let defaults: UserDefaults
    private let logger: os.Logger
    private let urlProtocols: [AnyClass]

    /// `defaults`: where prefs go (the kernel's rule: the host's store); tests pass a scratch suite.
    /// `logger`: host.log's lines; by default the host's EngineLog, category "extension".
    /// `urlProtocols`: tests pass a URLProtocol stub so host.http never reaches the network.
    package init(defaults: UserDefaults = EngineHost.current.defaults,
                 logger: os.Logger = EngineHost.current.log.logger(category: "extension"),
                 urlProtocols: [AnyClass] = []) {
        self.defaults = defaults
        self.logger = logger
        self.urlProtocols = urlProtocols
    }

    // MARK: Working (Foundation)

    package func currentEpochSeconds() -> Double { Date().timeIntervalSince1970 }

    package func prefGet(extensionID: String, key: String) -> String? {
        defaults.string(forKey: ExtensionPrefs.prefKey(extensionID, key))
    }

    package func prefSet(extensionID: String, key: String, value: String) {
        defaults.set(value, forKey: ExtensionPrefs.prefKey(extensionID, key))
    }

    package func httpRequest(method: String, url: String, headers: [String: String],
                             body: String?, timeout: TimeInterval) async -> HTTPResponse? {
        await ExtensionHTTP.request(method: method, url: url, headers: headers, body: body, timeout: timeout,
                                    protocolClasses: urlProtocols)
    }

    /// Immediate subdirectory names of a path: tilde-expanded, hidden entries and files skipped, sorted.
    package func listDirectories(_ path: String) -> [String] {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return [] }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: expanded),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { url -> String? in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { return nil }
            return url.lastPathComponent
        }.sorted()
    }

    /// Candidate wake handles for this Mac, best first: Tailscale IPs (100.64/10),
    /// then private LAN IPv4, then the hostname. Tailscale + LAN IPs come free as
    /// interface addresses via `getifaddrs` — no Tailscale CLI / path guessing. JSON
    /// array of `{address, kind}`; the UI labels them and the user can also type any
    /// address by hand.
    package func networkAddressesJSON() -> String {
        var ts: [String] = [], lan: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0 {
            var p = ifap
            while let cur = p {
                let f = cur.pointee
                let flags = f.ifa_flags  // UInt32 on Darwin — Int32() cast traps if high bit set
                if let sa = f.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                   (flags & UInt32(IFF_UP)) != 0, (flags & UInt32(IFF_LOOPBACK)) == 0 {
                    var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        let o = ip.split(separator: ".")
                        let isTS = o.count == 4 && o[0] == "100" && (Int(o[1]).map { $0 >= 64 && $0 <= 127 } ?? false)
                        if isTS { ts.append(ip) }
                        else if !ip.hasPrefix("169.254") { lan.append(ip) }  // skip link-local
                    }
                }
                p = f.ifa_next
            }
            freeifaddrs(ifap)
        }
        var out = ts.map { ["address": $0, "kind": "tailscale"] }
        out += lan.map { ["address": $0, "kind": "lan"] }
        let hn = ProcessInfo.processInfo.hostName
        if !hn.isEmpty { out.append(["address": hn, "kind": "hostname"]) }
        return (try? JSONSerialization.data(withJSONObject: out))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// host.log: "error" and "warn" keep their levels; anything else is info.
    package func log(level: String, message: String) {
        switch level {
        case "error": logger.error("\(message, privacy: .public)")
        case "warn":  logger.warning("\(message, privacy: .public)")
        default:      logger.info("\(message, privacy: .public)")
        }
    }

    // MARK: Working: shell and process control (#2747, plan #2745 phase 2, over the kernel's types)

    /// host.shell's plain form: the capped run's text.
    package func shellRun(_ command: String) async -> String {
        await shellRunCapped(command).text
    }

    /// host.shell.run: ShellRunner's zsh (a login shell outside XCTest), the 64 MiB host cap, truncation as a flag,
    /// and how the command ended (nil: nothing ran, a blank command or a cancel before the spawn).
    package func shellRunCapped(_ command: String) async -> (text: String, truncated: Bool, exit: ShellExit?) {
        await ShellRunner.run(command, cap: ShellRunner.hostOutputCap)
    }

    /// host.process: KillProcessSupport's rules (pid <= 1, this process, the name blocklist, a gone pid); the
    /// signal call re-checks them itself, so no caller reaches a signal past a refusal.
    package func processKillRefusal(pid: Int32) -> String? {
        KillProcessSupport.refusal(pid: pid)
    }

    package func processKill(pid: Int32, force: Bool) -> String? {
        KillProcessSupport.kill(pid: pid, force: force)
    }

    // MARK: Inert until a later phase (the requirements the protocol gives no answer)

    package func clipboardRead() -> String? { nil }
    package func clipboardWrite(_ text: String) {}
    package func clipboardHistory(limit: Int) -> [String] { [] }
    package func focusedWindowFrame() -> WindowFrame? { nil }
    package func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
    package func notify(title: String, body: String) {}
}
