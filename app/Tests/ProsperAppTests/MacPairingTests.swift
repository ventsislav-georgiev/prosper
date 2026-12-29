import AppKit
import CoreImage
import Network
import ProsperControl
import Security
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3272: "Pair iPhone". Made-up keys and names, 127.0.0.1 on ports the system gives. No row reaches the keychain, 8771,
/// 8772 or DchSessionServer.shared, and no window comes on screen.
final class MacPairingTests: XCTestCase {
    private var servers: [DchSessionServer] = []
    private var clients: [PairClient] = []
    private var gates: [PairGate] = []

    override func tearDown() {
        for g in gates { g.open() }
        for c in clients { c.cancel() }
        for s in servers { s.stop(); _ = s.isRunning; s.queue.sync {} }
        servers = []; clients = []; gates = []
        super.tearDown()
    }

    // MARK: - Helpers

    private static func hash(_ byte: UInt8) -> MacKeyHash { MacKeyHash(point: Data([4] + [UInt8](repeating: byte, count: 64)))! }

    /// Main's own blocks run meanwhile.
    @MainActor private func eventually(_ seconds: Double = 5, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return cond()
    }

    private func gate() -> PairGate {
        let g = PairGate()
        gates.append(g)
        return g
    }

    private func server(_ mac: MacKey, owner: @escaping @Sendable () -> Void = {}) -> DchSessionServer {
        server(key: { mac.answer() }, newKey: { mac.makeNewKey() }, owner: owner)
    }

    private func server(key: @escaping @Sendable () -> MacKeyAnswer, newKey: @escaping @Sendable () -> MacKeyAnswer,
                        host: @escaping @Sendable () -> String? = { "127.0.0.1" }, tlsPort: UInt16 = 0,
                        owner: @escaping @Sendable () -> Void = {}) -> DchSessionServer {
        let s = DchSessionServer(bindHost: host, port: 0, retryBase: 60, onReady: {}, allowPeer: { _ in true },
                                 owner: DchOwnerCheck(whois: { _, _ in
                                     owner()
                                     return TailscaleWhois(host: TailscaleNode(userID: 1, name: "mac"), peer: TailscaleNode(userID: 1, name: "iphone"))
                                 }, allowWhenDown: { false }),
                                 configure: { c in
                                     c.listSessions = { [DchListRow(name: "api", alias: "Api", activityEpoch: 0, state: "idle", agents: 0)] }
                                     c.clipboard.enabled = { false }
                                     c.commands.enabled = { false }
                                 },
                                 pathWatch: { _, _ in {} }, addressDebounce: 0.05,
                                 tls: DchTLSSetup(port: tlsPort, key: key, newKey: newKey))
        s.queue.sync { s.watch.remoteDir = { "/example" } }
        servers.append(s)
        return s
    }

    private func client(_ port: UInt16?, tls: Bool) throws -> PairClient {
        let c = PairClient(port: try XCTUnwrap(port), tls: tls)
        clients.append(c)
        return c
    }

    @MainActor private func readyHash(_ s: DchSessionServer) -> String? {
        guard case .ready(let hash, _) = s.tlsState else { return nil }
        return hash.text
    }

    /// Drawn without a window. `backing`: pixels for each point.
    @MainActor private func picture<V: View>(_ view: V, dark: Bool, backing: CGFloat) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light)
            .environment(\._accessibilityReduceMotion, true))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int((host.bounds.width * backing).rounded()),
            pixelsHigh: Int((host.bounds.height * backing).rounded()), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func read(_ image: CGImage?) -> [String] {
        guard let image else { return [] }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        return (detector?.features(in: CIImage(cgImage: image)) ?? []).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    /// The first 80 bits of a hash's text, as the 16 characters show them.
    private func characters(of text: String) -> String? {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        guard let data = Data(base64Encoded: base64), data.count == 32 else { return nil }
        let bits = data.prefix(10).map { byte in (0..<8).map { byte >> (7 - $0) & 1 } }.joined()
        let letters = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ"), all = Array(bits)
        return (0..<16).map { i in
            let letter = letters[all[i * 5..<i * 5 + 5].reduce(0) { $0 << 1 | Int($1) }]
            return (i > 0 && i % 4 == 0 ? "-" : "") + String(letter)
        }.joined()
    }

    // MARK: - The code

    func testTheQRTextFromAHashAnAddressAndAName() {
        let hash = Self.hash(7)
        func text(_ name: String) -> String { MacPairingCode(hash: hash, address: "100.64.0.7", name: name).text }
        let start = "PROSPER-MAC:1:\(hash.text):100.64.0.7:"
        XCTAssertEqual(hash.text.count, 43)
        XCTAssertEqual(text("Studio"), start + "Studio")
        XCTAssertEqual(text("Desk: the big one"), start + "Desk: the big one", "a colon stays")
        XCTAssertEqual(text("Stu\r\ndio\u{7}\u{2028} \u{1B}[1m"), start + "Studio [1m", "no line break, no control character")
        XCTAssertEqual(text(String(repeating: "a", count: 200)), start + String(repeating: "a", count: 64))
        XCTAssertEqual(text(String(repeating: "é", count: 64)), start + String(repeating: "é", count: 64))
        XCTAssertEqual(text(""), start)
        XCTAssertEqual(MacPairingCode(hash: hash, address: "100.64.0.7", name: "Studio").characters, characters(of: hash.text))
    }

    @MainActor func testTheLongestNameStillMakesAPicture() throws {
        let name = String(repeating: "\u{1F5A5}", count: 200)
        let code = MacPairingCode(hash: Self.hash(7), address: "100.100.100.100", name: name)
        XCTAssertEqual(code.text.components(separatedBy: ":").last?.count, 64)
        XCTAssertNotNil(MacPairingQR.image(code.text))
    }

    /// The whole sheet as drawn, read by the system's own reader. PROSPER_PAIRING_PICTURES=<folder> keeps the pictures.
    @MainActor func testThePictureGivesTheTextInEveryThemeAndSize() throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.scale, ThemeRuntime.palette, ThemeRuntime.opacity, ThemeRuntime.frost)
        defer { (ThemeRuntime.scale, ThemeRuntime.palette, ThemeRuntime.opacity, ThemeRuntime.frost) = saved }
        (ThemeRuntime.opacity, ThemeRuntime.frost) = (1, false)
        let folder = ProcessInfo.processInfo.environment["PROSPER_PAIRING_PICTURES"].map { URL(fileURLWithPath: $0) }
        let hash = Self.hash(9), name = "Ана: Studio"
        let want = MacPairingCode(hash: hash, address: "100.64.0.7", name: name)
        let ready = DchTLSState.ready(hash, address: "100.64.0.7")
        let cards: [(String, MacPairingCard)] = [
            ("code", MacPairingCard(state: ready, name: name)), ("gone", MacPairingCard(state: .replaced, name: name)),
            ("unchecked", MacPairingCard(state: .failed(MacKeyRealKeychain.noneInTheEnclave), name: name)),
            ("making", MacPairingCard(state: ready, name: name, making: true)),
            ("notmade", MacPairingCard(state: .replaced, name: name, failure: -25308)),
            ("notlistening", MacPairingCard(state: .notListening(50), name: name)),
        ]
        for dark in [true, false] {
            ThemeRuntime.palette = dark ? .default : AgentWindowD1Tests.lightPalette
            for (scale, backing) in [(1, 1), (1, 2), (0.7, 1), (1.5, 2)] as [(CGFloat, CGFloat)] {
                ThemeRuntime.scale = scale
                func keep(_ rep: NSBitmapImageRep, _ label: String) throws -> String {
                    let tag = "\(label)-\(dark ? "dark" : "light")-\(scale)x\(backing)"
                    if let folder { try rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(tag).png")) }
                    return tag
                }
                for (label, card) in cards {
                    let rep = try picture(card, dark: dark, backing: backing), tag = try keep(rep, label)
                    XCTAssertEqual(read(rep.cgImage), label == "code" ? [want.text] : [], tag)
                }
                // Only to be looked at: the pane's row between two others, as SettingsWindow writes them.
                let pane = NeonSection("Remote Terminal") {
                    Toggle("Isolate sessions", isOn: .constant(true))
                    NeonDivider()
                    ForEach([true, false], id: \.self) { again in
                        NeonRow("Pair iPhone", subtitle: MacPairingText.row(pairAgain: again)) {
                            Button("Show Code\u{2026}") {}.buttonStyle(.neon)
                        }
                        NeonDivider()
                    }
                    NeonRow("Prosper Remote", subtitle: "The sessions are served to the app on your iPhone or iPad.") {
                        Button("Get the app") {}.buttonStyle(.neon)
                    }
                }
                _ = try keep(picture(pane.padding(sz(20)).frame(width: sz(620)).background(SettingsBackground()), dark: dark, backing: backing), "row")
            }
        }
    }

    /// Sharp: under the quiet zone's inner edge every pixel is black or white, none in between.
    @MainActor func testTheCodeHasNoSoftEdges() throws {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        let text = MacPairingCode(hash: Self.hash(9), address: "100.64.0.7", name: "Studio").text
        let modules = try XCTUnwrap(MacPairingQR.image(text).flatMap { MacPairingModules($0) })
        for (scale, backing) in [(1, 1), (1, 2), (0.7, 1), (1.15, 2), (1.5, 2)] as [(CGFloat, CGFloat)] {
            ThemeRuntime.scale = scale
            let rep = try picture(MacPairingQR(text: text), dark: true, backing: backing), tag = "\(scale)x\(backing)"
            let module = MacPairingQR.module(modules.side, in: sz(220)) * backing
            XCTAssertEqual(CGFloat(rep.pixelsWide), (CGFloat(modules.side) + 2 * MacPairingQR.quietZone) * module, tag)
            let pixels = try XCTUnwrap(rep.bitmapData)
            var soft = 0, black = 0
            let edge = Int(MacPairingQR.quietZone * module)
            for y in edge..<max(edge, rep.pixelsHigh - edge) {
                for x in edge..<max(edge, rep.pixelsWide - edge) {
                    let light = pixels[y * rep.bytesPerRow + x * rep.samplesPerPixel]
                    if light < 13 { black += 1 } else if light < 242 { soft += 1 }
                }
            }
            XCTAssertEqual(soft, 0, tag)
            XCTAssertGreaterThan(black, 1000, tag)
        }
    }

    @MainActor func testEachModuleIsAWholeNumberOfPoints() {
        for (count, side, want) in [(47, 220, 4), (47, 154, 3), (75, 220, 2), (200, 154, 2), (0, 220, 220)] as [(Int, CGFloat, CGFloat)] {
            XCTAssertEqual(MacPairingQR.module(count, in: side), want, "\(count) in \(side)")
        }
    }

    // MARK: - What it says

    func testEachStateHasItsSentenceAndItsButton() {
        let hash = Self.hash(1)
        let rows: [(DchTLSState, says: [String], line: [String]?, newKey: Bool)] = [
            (.off, ["Remote Terminal is off", "Serve sessions over Tailscale", "this section"], nil, false),
            (.starting, ["starting", "by itself"], nil, false),
            (.noAddress, ["no Tailscale address"], ["no Tailscale address"], false),
            (.portTaken, ["Another program uses port 8772"], ["port 8772 is taken"], false),
            (.notListening(50), ["could not listen on port 8772", "(50)"], ["port 8772 (50)"], false),
            (.notListening(nil), ["when it works."], ["port 8772."], false),
            (.unavailable, ["This build of Prosper cannot make a key", "releases can"], ["this build cannot make a key"], false),
            (.replaced, ["had a key and it is gone", "erased", "backup", "Migration Assistant", "lost"], ["key is gone"], true),
            (.failed(-25303), ["cannot check them", "newer version of Prosper", "(-25303)"], ["newer Prosper", "(-25303)"], false),
            (.failed(-25308), ["did not give the key right now", "tries again by itself", "(-25308)"], ["(-25308)"], false),
        ]
        XCTAssertEqual(MacKeyRealKeychain.noneInTheEnclave, -25303)
        for (state, says, line, newKey) in rows {
            let sentence = MacPairingText.missing(state) ?? "", status = MacPairingText.status(state, plain: nil)
            for part in says { XCTAssertTrue(sentence.contains(part), "\(state): \(sentence)") }
            XCTAssertEqual(status == nil, line == nil, "\(state)")
            for part in line ?? [] { XCTAssertTrue(status?.contains(part) == true, "\(state): \(status ?? "")") }
            XCTAssertEqual(state.mayMakeNewKey, newKey, "\(state)")
        }
        let ready = DchTLSState.ready(hash, address: "100.64.0.7")
        XCTAssertTrue(MacPairingText.missing(ready) == nil && MacPairingText.status(ready, plain: nil) == nil)
        XCTAssertTrue(ready.mayMakeNewKey)
        XCTAssertTrue(MacPairingText.status(.noAddress, plain: "No Tailscale address") == nil, "the plain listener's line says it")
        XCTAssertEqual(MacPairingText.notSecret, "This code is not a secret. It lets your iPhone recognize this Mac.")
        XCTAssertEqual(MacPairingText.row(pairAgain: true), "New key: pair your iPhone again")
        XCTAssertNotEqual(MacPairingText.row(pairAgain: false), MacPairingText.row(pairAgain: true))
    }

    @MainActor func testTheSwitchAndTheNameCountBeforeTheServersState() {
        let ready = DchTLSState.ready(Self.hash(1), address: "100.64.0.7")
        XCTAssertEqual(MacPairingSheet.shown(ready, enabled: false, named: true), .off)
        XCTAssertEqual(MacPairingSheet.shown(.off, enabled: true, named: true), .starting)
        XCTAssertEqual(MacPairingSheet.shown(ready, enabled: true, named: false), .starting)
        XCTAssertEqual(MacPairingSheet.shown(ready, enabled: true, named: true), ready)
        XCTAssertEqual(MacPairingSheet.shown(.replaced, enabled: true, named: false), .replaced)
    }

    func testListenerErrorsBecomeStates() {
        XCTAssertEqual(DchTLSState.after(NWError.posix(.EADDRINUSE)), .portTaken)
        XCTAssertEqual(DchTLSState.after(NWError.posix(.ENETDOWN)), .notListening(50))
        XCTAssertEqual(DchTLSState.after(NWError.dns(1)), .notListening(nil))
    }

    /// An alert cannot be shown in a test, so its source is read.
    func testCancelIsTheDefaultOfTheQuestion() throws {
        let source = try source("Server/MacPairing.swift")
        XCTAssertTrue(source.contains("""
                    Button(MacPairingText.newKeyConfirm, role: .destructive, action: newKey)
                    Button("Cancel", role: .cancel) {}
                        .keyboardShortcut(.defaultAction)
        """))
        XCTAssertEqual(source.components(separatedBy: "action: newKey)").count, 2, "only the question calls it")
        XCTAssertEqual(MacPairingText.newKeyMessage,
                       "Every iPhone paired with this Mac has to be paired again. Until then it does not connect.")
    }

    // MARK: - The server's state

    @MainActor func testTheStateFollowsTheServer() throws {
        let host = PairBox<String?>(nil), answer = PairBox(MacKeyAnswer.failed(-25308)), key = PairKey()
        let s = server(key: { answer.value }, newKey: { .unavailable }, host: { host.value })
        XCTAssertEqual(s.tlsState, .off)
        try? s.start()
        XCTAssertTrue(eventually { s.tlsState == .noAddress })
        host.value = "127.0.0.1"
        s.pathChanged()
        XCTAssertTrue(eventually { s.tlsState == .failed(-25308) })
        answer.value = key.answer
        s.pathChanged()
        XCTAssertTrue(eventually { s.tlsState == .ready(key.hash, address: "127.0.0.1") })
        host.value = nil
        s.pathChanged()
        XCTAssertTrue(eventually { s.tlsState == .noAddress })
        s.stop()
        XCTAssertTrue(eventually { s.tlsState == .off })
        host.value = "127.0.0.1"
        answer.value = .unavailable
        try s.start()
        XCTAssertTrue(eventually { s.tlsState == .unavailable })
        s.makeNewMacKey()
        XCTAssertFalse(s.makingKey)
    }

    @MainActor func testATakenPortIsSaid() throws {
        let key = PairKey(), first = server(key: { key.answer }, newKey: { .unavailable })
        try first.start()
        XCTAssertTrue(eventually { first.tlsHash != nil })
        let taken = try XCTUnwrap(first.currentTLSListener?.port?.rawValue)
        let second = server(key: { key.answer }, newKey: { .unavailable }, tlsPort: taken)
        try second.start()
        XCTAssertTrue(eventually { second.tlsState == .portTaken }, "\(second.tlsState)")
        XCTAssertTrue(second.isRunning)
    }

    // MARK: - A new key

    @MainActor func testANewKeyEndsTheTLSListenerAndItsConnectionsOnly() throws {
        let defaults = scratchDefaults("pairing"), keychain = PairKeychain(), mac = MacKey(keychain: keychain, settings: defaults)
        let s = server(mac)
        try s.start()
        XCTAssertTrue(eventually { readyHash(s) != nil })
        let old = try XCTUnwrap(readyHash(s)), oldTLS = try XCTUnwrap(s.currentTLSListener), plain = try XCTUnwrap(s.currentListener)
        let open = try client(s.boundPort, tls: false), secure = try [client(oldTLS.port?.rawValue, tls: true), client(oldTLS.port?.rawValue, tls: true)]
        for c in [open] + secure { c.list() }
        XCTAssertTrue(eventually { ([open] + secure).allSatisfy { $0.count > 0 } })

        s.makeNewMacKey()
        XCTAssertTrue(eventually { !s.makingKey && readyHash(s) != nil && readyHash(s) != old })
        XCTAssertTrue(eventually { secure.allSatisfy(\.ended) }, "a connection with the old key lives")
        XCTAssertTrue(eventually { oldTLS.state == .cancelled })
        let new = try XCTUnwrap(readyHash(s))
        XCTAssertEqual(s.tlsHash, new)
        XCTAssertEqual(defaults.string(forKey: MacKey.hashSetting), new)
        XCTAssertTrue(s.newKeyFailure == nil)
        let next = try client(s.currentTLSListener?.port?.rawValue, tls: true)
        next.list()
        XCTAssertTrue(eventually { next.count > 0 })
        XCTAssertEqual(next.seen, [new])

        XCTAssertTrue(s.currentListener === plain, "the plain listener was made again")
        XCTAssertFalse(open.ended)
        let before = open.count
        open.list()
        XCTAssertTrue(eventually { open.count > before }, "the plain connection went too")
    }

    /// The code and the characters are of the key the listener shows, before and after a change.
    @MainActor func testTheCodeAndTheCharactersAreOfTheListenersKey() throws {
        let mac = MacKey(keychain: PairKeychain(), settings: scratchDefaults("pairing")), s = server(mac)
        try s.start()
        var last: String?
        for _ in 0..<2 {
            XCTAssertTrue(eventually { !s.makingKey && readyHash(s) != nil && readyHash(s) != last })
            guard case .ready(let hash, let address) = s.tlsState else { return XCTFail("\(s.tlsState)") }
            let code = MacPairingCode(hash: hash, address: address, name: "Studio")
            XCTAssertEqual(code.text, "PROSPER-MAC:1:\(s.tlsHash ?? ""):127.0.0.1:Studio")
            XCTAssertEqual(code.characters, characters(of: hash.text))
            last = hash.text
            s.makeNewMacKey()
        }
    }

    @MainActor func testTwoPressesMakeOneKeyAndMainGoesOn() throws {
        let keychain = PairKeychain(), open = gate(), s = server(MacKey(keychain: keychain, settings: scratchDefaults("pairing")))
        try s.start()
        XCTAssertTrue(eventually { readyHash(s) != nil })
        let made = keychain.makes
        keychain.beforeRemove.value = { open.wait() }
        // The gate opens by itself after 4 s; only the calls are timed, not the wait for the key queue.
        let start = Date()
        s.makeNewMacKey()
        s.makeNewMacKey()
        let took = Date().timeIntervalSince(start)
        XCTAssertTrue(s.makingKey)
        XCTAssertTrue(eventually { keychain.removes == 1 })
        XCTAssertTrue(s.isRunning)
        s.makeNewMacKey()
        XCTAssertLessThan(took, 3, "main waited for the key")
        XCTAssertTrue(s.makingKey, "it still blocks")
        open.open()
        XCTAssertTrue(eventually { !s.makingKey })
        XCTAssertEqual(keychain.makes, made + 1)
        XCTAssertEqual(keychain.removes, 1)
    }

    @MainActor func testTheButtonBringsTheListenerUpWhenTheKeyIsGone() throws {
        let defaults = scratchDefaults("pairing"), keychain = PairKeychain()
        defaults.set(Self.hash(3).text, forKey: MacKey.hashSetting)   // a Mac set up from a backup: the hash without its key
        let s = server(MacKey(keychain: keychain, settings: defaults))
        try s.start()
        XCTAssertTrue(eventually { s.tlsState == .replaced })
        XCTAssertEqual(keychain.makes, 0)
        s.makeNewMacKey()
        XCTAssertTrue(eventually { readyHash(s) != nil })
        XCTAssertEqual(keychain.makes, 1)
        XCTAssertEqual(defaults.object(forKey: MacKey.pairAgainSetting) as? Bool, true)
    }

    @MainActor func testKeysThatCannotBeCheckedAreNeverReplaced() throws {
        let pressed = PairBox(0)
        for status in [MacKeyRealKeychain.noneInTheEnclave, errSecInteractionNotAllowed] {
            let s = server(key: { .failed(status) }, newKey: { pressed.value += 1; return .unavailable })
            try s.start()
            XCTAssertTrue(eventually { s.tlsState == .failed(status) })
            s.makeNewMacKey()
            XCTAssertFalse(s.makingKey)
            s.stop()
        }
        XCTAssertEqual(pressed.value, 0)
    }

    @MainActor func testAFailedMakingKeepsTheOldHashAndIsSaid() throws {
        for removes in [true, false] {
            let defaults = scratchDefaults("pairing"), keychain = PairKeychain(), s = server(MacKey(keychain: keychain, settings: defaults))
            try s.start()
            XCTAssertTrue(eventually { readyHash(s) != nil })
            let old = try XCTUnwrap(readyHash(s))
            if removes { keychain.makeStatus.value = -25308 } else { keychain.removeStatus.value = -25308 }
            s.makeNewMacKey()
            XCTAssertTrue(eventually { !s.makingKey && s.newKeyFailure == -25308 })
            // What the keychain has now: the old key, or none.
            XCTAssertTrue(eventually { removes ? s.tlsState == .replaced : readyHash(s) == old }, "\(removes): \(s.tlsState)")
            XCTAssertEqual(defaults.string(forKey: MacKey.hashSetting), old)
            XCTAssertTrue(defaults.object(forKey: MacKey.pairAgainSetting) == nil, "no new key")
            XCTAssertTrue(MacPairingText.notMade(-25308).contains("Making a new key failed (-25308)"))
            s.forgetNewKeyFailure()
            XCTAssertTrue(s.newKeyFailure == nil)
        }
    }

    @MainActor func testNothingListensWhenItWasTurnedOffWhileTheKeyWasMade() throws {
        let keychain = PairKeychain(), open = gate(), s = server(MacKey(keychain: keychain, settings: scratchDefaults("pairing")))
        try s.start()
        XCTAssertTrue(eventually { readyHash(s) != nil })
        keychain.beforeRemove.value = { open.wait() }
        s.makeNewMacKey()
        XCTAssertTrue(eventually { keychain.removes == 1 })
        s.stop()
        open.open()
        XCTAssertTrue(eventually { !s.makingKey })
        _ = eventually(0.3) { false }
        XCTAssertTrue(s.currentTLSListener == nil && !s.isRunning)
        XCTAssertTrue(s.lifecycle.sync { s.tlsRetry == nil })
        XCTAssertEqual(s.tlsState, .off)
    }

    /// Taken by the old listener, allowed only once the new one runs.
    @MainActor func testAConnectionOfTheOldListenerIsNotLetInAfterwards() throws {
        let open = gate(), asked = PairBox(0)
        let s = server(MacKey(keychain: PairKeychain(), settings: scratchDefaults("pairing"))) { asked.value += 1; open.wait() }
        try s.start()
        XCTAssertTrue(eventually { readyHash(s) != nil })
        let old = readyHash(s), late = try client(s.currentTLSListener?.port?.rawValue, tls: true)
        late.list()
        XCTAssertTrue(eventually { asked.value == 1 })
        s.makeNewMacKey()
        XCTAssertTrue(eventually { readyHash(s) != nil && readyHash(s) != old })
        open.open()
        XCTAssertTrue(eventually { late.ended })
        XCTAssertEqual(late.count, 0)
        XCTAssertEqual(late.seen, [])
    }

    // MARK: - The line about a new key

    @MainActor func testTheLifeOfTheNewKeyLine() {
        let defaults = scratchDefaults("pairing"), keychain = PairKeychain(), ready = DchTLSState.ready(Self.hash(1), address: "100.64.0.7")
        func start() -> MacKey { MacKey(keychain: keychain, settings: defaults) }
        var line: Bool { defaults.bool(forKey: MacKey.pairAgainSetting) }
        _ = start().answer()
        _ = start().answer()
        XCTAssertEqual(keychain.makes, 1)
        XCTAssertFalse(line, "a first key: nobody has paired yet")
        _ = start().makeNewKey()
        XCTAssertEqual(defaults.object(forKey: MacKey.pairAgainSetting) as? Bool, true, "a yes, never the hash")
        _ = start().answer()
        XCTAssertTrue(line, "after a restart")
        MacPairingSheet.seen(ready, asked: true, settings: defaults)
        XCTAssertTrue(line, "the sheet it was made in")
        MacPairingSheet.seen(.starting, asked: false, settings: defaults)
        XCTAssertTrue(line, "no code was on screen")
        MacPairingSheet.seen(ready, asked: false, settings: defaults)
        XCTAssertTrue(defaults.object(forKey: MacKey.pairAgainSetting) == nil)
        _ = start().answer()
        XCTAssertFalse(line, "it does not come back")
        // Another key than the one the settings knew, found and not made: the phones know that other one.
        defaults.set(Self.hash(3).text, forKey: MacKey.hashSetting)
        _ = start().answer()
        XCTAssertTrue(line)
    }

    /// The sheet itself, in a window that is never ordered in.
    @MainActor func testTheOpenedSheetTakesTheLineAwayAndChangesByItself() throws {
        let defaults = scratchDefaults("pairing"), host = PairBox<String?>(nil), key = PairKey()
        defaults.set(true, forKey: MacKey.pairAgainSetting)
        let s = server(key: { key.answer }, newKey: { .unavailable }, host: { host.value })
        try? s.start()
        XCTAssertTrue(eventually { s.tlsState == .noAddress })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 500), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: MacPairingSheet(enabled: true, server: s, settings: defaults, macName: { "Studio" })
            .environment(\._accessibilityReduceMotion, true))
        window.contentView = view
        defer { window.contentView = nil }
        _ = eventually(0.3) { view.layoutSubtreeIfNeeded(); return false }
        XCTAssertTrue(defaults.bool(forKey: MacKey.pairAgainSetting), "no code yet")
        host.value = "127.0.0.1"
        s.pathChanged()
        XCTAssertTrue(eventually { view.layoutSubtreeIfNeeded(); return defaults.object(forKey: MacKey.pairAgainSetting) == nil })
        XCTAssertFalse(window.isVisible)
    }

    // MARK: - Nobody else

    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/\(path)"), encoding: .utf8)
    }

    @MainActor func testNoCommandSettingOrExtensionReachesTheKey() throws {
        let names = ["mackey", "mac-key", "macpairing", "pair iphone", "pairagain", "tlsstate", "prosper-mac"]
        func clean(_ text: String, _ where_: String) {
            for name in names { XCTAssertFalse(text.lowercased().contains(name), "\(where_): \(name)") }
        }
        let described = try JSONEncoder().encode(ControlRegistry.standard().describe)
        XCTAssertGreaterThan(described.count, 1000)
        clean(String(decoding: described, as: UTF8.self), "ctl describe")
        let settings = ControlSettings.all()
        XCTAssertGreaterThan(settings.count, 20)
        for one in settings { clean("\(one.key) \(one.title)", "settings.schema") }
        XCTAssertNotNil(ControlSettings.notSettings["Pair iPhone"])
        XCTAssertNotNil(ControlSettings.notSettings[MacPairingText.pairAgain])
        XCTAssertFalse(SyncedKeys.isSynced(MacKey.pairAgainSetting))

        var files = 0
        for folder in ["ProsperApp/Control", "ProsperApp/Extensions", "ProsperApp/Resources/extensions", "ProsperControl", "ProsperExtensions",
                       "ProsperExtensionsMac"] {
            let root = app.appendingPathComponent("Sources/\(folder)")
            let all = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let file as URL in all where ["swift", "lua", "toml"].contains(file.pathExtension) {
                files += 1
                var text = try String(contentsOf: file, encoding: .utf8)
                if file.lastPathComponent == "ControlSettings.swift" {   // the two reasons in notSettings
                    text = text.split(separator: "\n").filter { !$0.contains("(#3272)") }.joined(separator: "\n")
                }
                clean(text, file.lastPathComponent)
            }
        }
        XCTAssertGreaterThan(files, 100)
    }

    func testTheHashIsInNoDescription() {
        let hash = Self.hash(5), state = DchTLSState.ready(hash, address: "100.64.0.7")
        let code = MacPairingCode(hash: hash, address: "100.64.0.7", name: "Studio")
        for text in ["\(state)", String(reflecting: state), "\(code)", String(reflecting: code)] {
            XCTAssertFalse(text.contains(hash.text) || text.contains(hash.short), "\(text.count) characters")
        }
    }

    func testTheSearchFindsPairIPhone() {
        let hits = SettingsSearch.results("pair iphone", index: nativeSettingsIndex)
        XCTAssertEqual(hits.map(\.anchor), [SettingsAnchor(pane: "general", section: "Remote Terminal")])
    }
}

// MARK: - Fakes

private final class PairBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

/// Opens by itself after 4 s, so that a red row does not hang.
private final class PairGate: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    func wait() { if sem.wait(timeout: .now() + 4) == .success { sem.signal() } }
    func open() { sem.signal() }
}

/// An ordinary P-256 key in memory only.
private func pairTestKey() -> SecKey {
    SecKeyCreateRandomKey([
        kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits as String: 256,
        kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
    ] as [String: Any] as CFDictionary, nil)!
}

private final class PairKey: @unchecked Sendable {   // a SecKey never changes
    private let key = pairTestKey()
    var hash: MacKeyHash { MacKey.hash(of: key)! }
    var answer: MacKeyAnswer { .ready(key, hash) }
}

/// Stands in for the keychain and counts.
private final class PairKeychain: MacKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [SecKey] = [], _makes = 0, _removes = 0
    var makes: Int { lock.withLock { _makes } }
    var removes: Int { lock.withLock { _removes } }
    /// A status here is what that call answers instead of doing its work.
    let makeStatus = PairBox<OSStatus?>(nil), removeStatus = PairBox<OSStatus?>(nil)
    let beforeRemove = PairBox<@Sendable () -> Void>({})

    func find() -> MacKeysFound { lock.withLock { .keys(keys) } }

    func make() -> MacKeyMade {
        if let status = makeStatus.value { return .status(status) }
        return lock.withLock {
            let new = pairTestKey()
            _makes += 1
            keys.append(new)
            return .key(new)
        }
    }

    func remove() -> OSStatus {
        lock.withLock { _removes += 1 }
        beforeRemove.value()
        if let status = removeStatus.value { return status }
        return lock.withLock {
            defer { keys = [] }
            return keys.isEmpty ? errSecItemNotFound : errSecSuccess
        }
    }
}

/// A client that counts what it reads. In TLS it takes every certificate and notes its key's hash.
private final class PairClient: @unchecked Sendable {   // `lock` guards what changes
    private let lock = NSLock()
    private let conn: NWConnection
    private let hashes = PairBox<[String]>([])
    private var _count = 0, _ended = false
    /// Bytes.
    var count: Int { lock.withLock { _count } }
    var ended: Bool { lock.withLock { _ended } }
    var seen: [String] { hashes.value }

    init(port: UInt16, tls: Bool) {
        let queue = DispatchQueue(label: "pair-client"), hashes = hashes
        var params = NWParameters.tcp
        if tls {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, done in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
                let point = chain?.first.flatMap(SecCertificateCopyKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) } as Data?
                hashes.value += [point.flatMap(MacKeyHash.init(point:))?.text ?? "none"]
                done(true)
            }, queue)
            params = NWParameters(tls: options)
        }
        conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting, .failed, .cancelled: self?.end()
            default: break
            }
        }
        conn.start(queue: queue)
        read()
    }

    private func end() { lock.withLock { _ended = true } }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return }
            self.lock.withLock { self._count += data?.count ?? 0 }
            if done || error != nil { self.end() } else { self.read() }
        }
    }

    func list() { conn.send(content: DchFrame.encode(DchFrame.list, []), completion: .contentProcessed { _ in }) }
    func cancel() { conn.cancel() }
}
