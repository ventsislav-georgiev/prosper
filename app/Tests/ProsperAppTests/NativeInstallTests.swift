import CryptoKit
import Foundation
import XCTest
@testable import ProsperApp

/// #2655 (Ext v2 8b1): the Marketplace native install path, steps 1-4 (NativeInstall). Every archive is a zip built in
/// memory here; the download, the claim key, the code check and the entitlement read are fakes. No network, no real code
/// signature, no ~/Applications: the only files are under the row's own tempDir().
final class NativeInstallTests: XCTestCase {

    // MARK: fixtures

    private static let id = "io.github.example.board"
    private static let version = "1.4.0"
    private static let appID = "io.github.example.Board"
    private static let appexID = "io.github.example.Board.ProsperUI"

    /// A zip entry: a file, a folder (name ends in "/") or a link (its data is the target).
    private struct Entry {
        var name: String
        var data: Data = Data()
        var mode: UInt32 = 0o100644
        static func dir(_ name: String) -> Entry { Entry(name: name, mode: 0o40755) }
        static func link(_ name: String, to target: String) -> Entry { Entry(name: name, data: Data(target.utf8), mode: 0o120755) }
    }

    /// A stored (uncompressed) zip with Unix modes in the external attributes, as ditto writes them.
    private static func zip(_ entries: [Entry]) -> Data {
        var out = Data(), central = Data()
        func u16(_ v: Int, _ d: inout Data) { d.append(contentsOf: [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)]) }
        func u32(_ v: UInt32, _ d: inout Data) { for s in [0, 8, 16, 24] { d.append(UInt8((v >> UInt32(s)) & 0xff)) } }
        for e in entries {
            let name = Data(e.name.utf8), crc = crc32(e.data), offset = UInt32(out.count)
            u32(0x0403_4b50, &out); u16(10, &out); u16(0, &out); u16(0, &out); u16(0, &out); u16(0x21, &out)
            u32(crc, &out); u32(UInt32(e.data.count), &out); u32(UInt32(e.data.count), &out)
            u16(name.count, &out); u16(0, &out); out.append(name); out.append(e.data)
            u32(0x0201_4b50, &central); u16(0x031e, &central); u16(10, &central); u16(0, &central); u16(0, &central)
            u16(0, &central); u16(0x21, &central); u32(crc, &central); u32(UInt32(e.data.count), &central)
            u32(UInt32(e.data.count), &central); u16(name.count, &central); u16(0, &central); u16(0, &central)
            u16(0, &central); u16(0, &central); u32(e.mode << 16, &central); u32(offset, &central); central.append(name)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        u32(0x0605_4b50, &out); u16(0, &out); u16(0, &out); u16(entries.count, &out); u16(entries.count, &out)
        u32(UInt32(central.count), &out); u32(cdOffset, &out); u16(0, &out)
        return out
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (0xedb8_8320 & (0 &- (crc & 1))) }
        }
        return ~crc
    }

    private static func plist(_ dict: [String: Any]) -> Data {
        (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
    }

    /// A good bundle: the app, its framework's inner relative link, and the appex, with the listing's ids.
    private static func bundle(appID: String = NativeInstallTests.appID, appexID: String = NativeInstallTests.appexID,
                               appexExtID: String = NativeInstallTests.id,
                               extra: [Entry] = []) -> [Entry] {
        let appPlist = plist(["CFBundleIdentifier": appID, "ProsperExtension": ["id": id]])
        let appexPlist = plist(["CFBundleIdentifier": appexID,
                                "EXAppExtensionAttributes": ["ProsperExtension": ["id": appexExtID]]])
        let base: [Entry] = [
            .dir("Board.app/"), .dir("Board.app/Contents/"), .dir("Board.app/Contents/MacOS/"),
            Entry(name: "Board.app/Contents/Info.plist", data: appPlist),
            Entry(name: "Board.app/Contents/MacOS/Board", data: Data("app".utf8), mode: 0o100755),
            .dir("Board.app/Contents/Frameworks/"), .dir("Board.app/Contents/Frameworks/Kit.framework/"),
            .dir("Board.app/Contents/Frameworks/Kit.framework/Versions/"),
            .dir("Board.app/Contents/Frameworks/Kit.framework/Versions/A/"),
            .link("Board.app/Contents/Frameworks/Kit.framework/Versions/Current", to: "A"),
            .link("Board.app/Contents/Frameworks/Kit.framework/Resources", to: "Versions/Current/../A/./"),
            .dir("Board.app/Contents/Extensions/"), .dir("Board.app/Contents/Extensions/BoardUI.appex/"),
            .dir("Board.app/Contents/Extensions/BoardUI.appex/Contents/"),
            Entry(name: "Board.app/Contents/Extensions/BoardUI.appex/Contents/Info.plist", data: appexPlist),
        ]
        return base + extra
    }

    /// Records what the seams were asked; thread-safe (the seams are @Sendable).
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _archiveCalls = 0
        private var _requirements: [String] = []
        var archiveCalls: Int { lock.withLock { _archiveCalls } }
        var requirements: [String] { lock.withLock { _requirements } }
        func archived() { lock.withLock { _archiveCalls += 1 } }
        func required(_ r: String) { lock.withLock { _requirements.append(r) } }
    }

    private let key = Curve25519.Signing.PrivateKey()
    /// The test's own market build key (#2718): the seams verify `manifest_signature` with its public half.
    private let buildKey = Curve25519.Signing.PrivateKey()

    private static func b64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func sign(_ message: String, with key: Curve25519.Signing.PrivateKey) -> String {
        Self.b64url((try? key.signature(for: Data(message.utf8))) ?? Data())
    }

    /// The manifest as the pipeline would write it: JSON text, signed byte for byte by the market build key.
    private static func text(_ manifest: MarketClient.NativeManifest) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: (try? encoder.encode(manifest)) ?? Data(), as: UTF8.self)
    }

    /// The reply for `archive`: its manifest declares `declared` bytes and `sha` (default: the archive's own), and the
    /// claim is signed by `signer` (default: the key the seams verify with). Every reply carries its manifest's text,
    /// signed by the test's market build key (#2718).
    private func reply(for archive: Data, declared: Int? = nil, sha: String? = nil, appexID: String? = NativeInstallTests.appexID,
                       signer: Curve25519.Signing.PrivateKey? = nil) -> MarketClient.NativeDownload {
        let hash = sha ?? NativeInstall.hex(SHA256.hash(data: archive))
        let bytes = declared ?? archive.count
        let manifest = MarketClient.NativeManifest(
            kind: "native", id: Self.id, title: "Board", version: Self.version, app_bundle_id: Self.appID,
            appex_bundle_id: appexID, grants: ["feed.sessions"], archive: .init(sha256: hash, bytes: bytes))
        let text = Self.text(manifest)
        let claim = RemoteInstaller.marketClaimMessage(id: Self.id, version: Self.version, sha256: hash,
                                                       publisherEmail: "pub_0123456789abcdef", publishedAt: 1_765_000_000)
        return MarketClient.NativeDownload(
            id: Self.id, version: Self.version, kind: "native", sha256: hash, signature: sign(claim, with: signer ?? key),
            publisher_email: "pub_0123456789abcdef", published_at: 1_765_000_000, size: bytes, manifest: manifest,
            manifest_text: text, manifest_signature: sign(text, with: buildKey),
            archive: "/market/archive/\(Self.id)/\(Self.version)")
    }

    private func seams(_ dl: MarketClient.NativeDownload, serve archive: Data, recorder: Recorder,
                       code: @escaping @Sendable (URL, String) -> NativeInstall.CodeCheck = { _, _ in .pass },
                       entitlements: Data? = NativeInstallTests.plist(["com.apple.security.app-sandbox": true])) -> NativeInstall.Seams {
        let pub = key.publicKey
        return NativeInstall.Seams(
            download: { _, _ in dl },
            archive: { _, _, _ in recorder.archived(); return archive },
            verifyClaim: { sig, message in
                guard let s = SupporterToken.b64urlDecode(sig) else { return false }
                return pub.isValidSignature(s, for: Data(message.utf8))
            },
            checkCode: { url, requirement in recorder.required(requirement); return code(url, requirement) },
            entitlements: { _ in entitlements },
            manifestKey: Self.b64url(buildKey.publicKey.rawRepresentation))
    }

    private func run(_ entries: [Entry], root: URL, appexID: String? = NativeInstallTests.appexID, recorder: Recorder = Recorder(),
                     code: @escaping @Sendable (URL, String) -> NativeInstall.CodeCheck = { _, _ in .pass },
                     entitlements: Data? = NativeInstallTests.plist(["com.apple.security.app-sandbox": true]),
                     limits: NativeInstall.Limits = .native)
        async -> Result<NativeInstall.Staged, NativeInstall.Refusal> {
        let archive = Self.zip(entries)
        let dl = reply(for: archive, appexID: appexID)
        return await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root,
                                         seams: seams(dl, serve: archive, recorder: recorder, code: code,
                                                      entitlements: entitlements),
                                         limits: limits)
    }

    /// The refusal of `result`, after checking the temp root holds no work folder (every refusal removes it).
    private func refusal(_ result: Result<NativeInstall.Staged, NativeInstall.Refusal>, root: URL,
                         file: StaticString = #filePath, line: UInt = #line) -> NativeInstall.Refusal? {
        let left = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        XCTAssertTrue(left.isEmpty, "work folder left: \(left)", file: file, line: line)
        guard case .failure(let r) = result else { XCTFail("staged, expected a refusal", file: file, line: line); return nil }
        XCTAssertTrue(r.errorDescription?.hasPrefix("Not installed: ") == true, file: file, line: line)
        return r
    }

    // MARK: pass

    /// A good archive stages one .app under the temp root, and both the app and the appex are checked against the route 1
    /// requirement: Prosper's team, their own identifier, notarized.
    func testGoodArchiveIsStagedAndEachCodeMeetsTheRoute1Requirement() async throws {
        let root = tempDir(), rec = Recorder()
        let result = await run(Self.bundle(), root: root, recorder: rec)
        guard case .success(let staged) = result else { return XCTFail("refused: \(result)") }
        XCTAssertEqual(staged.app.lastPathComponent, "Board.app")
        XCTAssertEqual(staged.manifest.app_bundle_id, Self.appID)
        XCTAssertTrue(staged.app.path.hasPrefix(root.path + "/" + NativeInstall.workPrefix))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.app.appendingPathComponent("Contents/MacOS/Board").path))
        let team = "V5XV3994L8"
        XCTAssertEqual(rec.requirements, [
            "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(Self.appID)\" and notarized",
            "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(Self.appexID)\" and notarized",
        ])
        XCTAssertEqual(rec.archiveCalls, 1)
    }

    /// Without an appex id the app alone is checked: one requirement, no appex needed.
    func testListingWithoutAnAppexChecksTheAppAlone() async throws {
        let root = tempDir(), rec = Recorder()
        let result = await run(Self.bundle(), root: root, appexID: nil, recorder: rec)
        guard case .success = result else { return XCTFail("refused: \(result)") }
        XCTAssertEqual(rec.requirements.count, 1)
        XCTAssertTrue(rec.requirements.first?.contains("identifier \"\(Self.appID)\" and notarized") == true)
    }

    // MARK: step 1

    /// A manifest over 64 MiB is refused from the manifest alone: the archive is never asked for.
    func testArchiveOverTheCapIsRefusedBeforeItIsRead() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        let dl = reply(for: archive, declared: NativeInstall.maxArchiveBytes + 1)
        let result = await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root,
                                               seams: seams(dl, serve: archive, recorder: rec))
        XCTAssertEqual(refusal(result, root: root), .tooLarge(bytes: NativeInstall.maxArchiveBytes + 1))
        XCTAssertEqual(rec.archiveCalls, 0)
    }

    /// Served bytes one longer than the manifest declares are refused by their count.
    func testByteCountThatDiffersFromTheManifestIsRefused() async throws {
        let root = tempDir(), archive = Self.zip(Self.bundle())
        let dl = reply(for: archive)
        let longer = archive + Data([0])
        let result = await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root,
                                               seams: seams(dl, serve: longer, recorder: Recorder()))
        XCTAssertEqual(refusal(result, root: root), .sizeMismatch(expected: archive.count, got: archive.count + 1))
    }

    /// Bytes of the declared length whose sha256 is not the manifest's (and the claim's) are refused.
    func testSha256ThatDiffersFromTheManifestIsRefused() async throws {
        let root = tempDir(), archive = Self.zip(Self.bundle())
        let dl = reply(for: archive, sha: String(repeating: "ab", count: 32))
        let result = await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root,
                                               seams: seams(dl, serve: archive, recorder: Recorder()))
        XCTAssertEqual(refusal(result, root: root), .sha256Mismatch)
    }

    /// A claim signed by another key is refused before the archive is read.
    func testClaimSignedByAnotherKeyIsRefused() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        let dl = reply(for: archive, signer: Curve25519.Signing.PrivateKey())
        let result = await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root,
                                               seams: seams(dl, serve: archive, recorder: rec))
        XCTAssertEqual(refusal(result, root: root), .badSignature)
        XCTAssertEqual(rec.archiveCalls, 0)
    }

    /// A reply for another id than the one asked for is refused.
    func testReplyForAnotherListingIsRefused() async throws {
        let root = tempDir(), archive = Self.zip(Self.bundle())
        let dl = reply(for: archive)
        let result = await NativeInstall.stage(id: "io.github.example.other", version: Self.version, tempRoot: root,
                                               seams: seams(dl, serve: archive, recorder: Recorder()))
        guard case .listingMismatch = refusal(result, root: root) else { return XCTFail("\(result)") }
    }

    /// The download failing is a refusal with the reason, and nothing is staged.
    func testDownloadFailureIsRefused() async throws {
        let root = tempDir()
        var s = seams(reply(for: Data([1])), serve: Data(), recorder: Recorder())
        s.download = { _, _ in throw MarketClient.MarketError.http(410, "yanked") }
        let result = await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root, seams: s)
        guard case .downloadFailed(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("withdrawn"), why)
    }

    // MARK: step 2

    /// An entry with a `..` component is refused from the listing, before anything is unpacked.
    func testDotDotEntryIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(extra: [Entry(name: "Board.app/../escaped.txt", data: Data("x".utf8))]), root: root)
        guard case .unsafeArchive(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.hasPrefix("path traversal"), why)
    }

    /// An absolute entry is refused from the listing.
    func testAbsoluteEntryIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(extra: [Entry(name: "/tmp/prosper-tests-absolute.txt", data: Data("x".utf8))]),
                               root: root)
        guard case .unsafeArchive(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.hasPrefix("absolute path"), why)
    }

    /// A link whose relative target climbs out of the bundle is refused.
    func testSymlinkThatClimbsOutOfTheBundleIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(extra: [.link("Board.app/Contents/escape", to: "../../outside")]), root: root)
        guard case .linkLeavesBundle(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("Contents/escape"), why)
    }

    /// A link whose text climbs above the bundle is refused even when it lands back inside on disk (the text
    /// check, not only realpath): renamed or moved, the bundle would resolve it elsewhere.
    func testLinkWhoseTextClimbsOutButLandsInsideIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(extra: [.link("Board.app/Contents/back", to: "../../Board.app/Contents")]), root: root)
        guard case .linkLeavesBundle(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("Contents/back"), why)
    }

    /// A link with an absolute target is refused.
    func testSymlinkWithAnAbsoluteTargetIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(extra: [.link("Board.app/Contents/etc", to: "/etc")]), root: root)
        guard case .linkLeavesBundle = refusal(result, root: root) else { return XCTFail("\(result)") }
    }

    /// Anything beside the one .app at the top level is refused, as is a top level with no .app.
    func testTopLevelOtherThanOneAppIsRefused() async throws {
        let root = tempDir()
        let two = await run(Self.bundle(extra: [Entry(name: "README.txt", data: Data("x".utf8))]), root: root)
        guard case .notOneApp(let names) = refusal(two, root: root) else { return XCTFail("\(two)") }
        XCTAssertEqual(names, "Board.app, README.txt")
        let none = await run([.dir("Board/"), Entry(name: "Board/x", data: Data("x".utf8))], root: root)
        guard case .notOneApp = refusal(none, root: root) else { return XCTFail("\(none)") }
    }

    /// The pure link rule: inside targets pass, absolute, empty and climbing ones do not.
    func testLinkRuleKeepsTargetsInsideTheBundle() {
        XCTAssertFalse(NativeInstall.linkLeaves(from: ["Contents", "Frameworks"], target: "../MacOS/Board"))
        XCTAssertFalse(NativeInstall.linkLeaves(from: ["Contents"], target: "./Resources/../Info.plist"))
        XCTAssertTrue(NativeInstall.linkLeaves(from: ["Contents"], target: "../../x"))
        XCTAssertTrue(NativeInstall.linkLeaves(from: [], target: ".."))
        XCTAssertTrue(NativeInstall.linkLeaves(from: ["Contents"], target: "/Applications"))
        XCTAssertTrue(NativeInstall.linkLeaves(from: ["Contents"], target: ""))
    }

    // MARK: steps 3 and 4

    /// The code check failing (ad-hoc, other team or not notarized) refuses with its reason.
    func testCodeThatFailsTheRequirementIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(), root: root, code: { url, _ in
            url.pathExtension == "appex" ? .fail("BoardUI.appex: not notarized") : .pass
        })
        XCTAssertEqual(refusal(result, root: root), .codeRequirement("BoardUI.appex: not notarized"))
    }

    /// An appex whose signed entitlements do not hold the sandbox entitlement as true is refused; so is one with none.
    func testAppexWithoutTheRequiredEntitlementIsRefused() async throws {
        let root = tempDir()
        let off = await run(Self.bundle(), root: root, entitlements: Self.plist(["com.apple.security.app-sandbox": false]))
        guard case .entitlementMissing = refusal(off, root: root) else { return XCTFail("\(off)") }
        let none = await run(Self.bundle(), root: root, entitlements: nil)
        guard case .entitlementMissing = refusal(none, root: root) else { return XCTFail("\(none)") }
    }

    /// An appex whose CFBundleIdentifier is not the listed appex id is not found, and refused.
    func testAppexBundleIDThatDiffersIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(appexID: "io.github.example.Board.Other"), root: root)
        guard case .idMismatch(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains(Self.appexID), why)
    }

    /// An appex whose ProsperExtension.id is not the listing's id is refused.
    func testAppexProsperExtensionIDThatDiffersIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(appexExtID: "io.github.example.other"), root: root)
        guard case .idMismatch(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("ProsperExtension"), why)
    }

    /// An app whose CFBundleIdentifier is not the listed app id is refused before its code is checked.
    func testAppBundleIDThatDiffersIsRefused() async throws {
        let root = tempDir(), rec = Recorder()
        let result = await run(Self.bundle(appID: "io.github.example.Other"), root: root, recorder: rec)
        guard case .idMismatch(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("io.github.example.Other"), why)
        XCTAssertTrue(rec.requirements.isEmpty)
    }

    /// Every refusal reads as a sentence the user can follow, ending that nothing was changed.
    func testRefusalTextIsPlain() {
        XCTAssertEqual(NativeInstall.Refusal.tooLarge(bytes: 70 * 1_048_576).errorDescription,
                       "Not installed: the archive is 70 MB, over the 64 MB limit. Nothing was changed.")
        XCTAssertEqual(NativeInstall.Refusal.badSignature.errorDescription,
                       "Not installed: the Marketplace signature does not verify. Nothing was changed.")
        XCTAssertEqual(NativeInstall.Refusal.notConfigured.errorDescription,
                       "Not installed: native installs are not configured yet. Nothing was changed.")
        XCTAssertEqual(NativeInstall.Refusal.unsignedManifest.errorDescription,
                       "Not installed: the Marketplace manifest is not signed. Nothing was changed.")
        XCTAssertEqual(NativeInstall.Refusal.badManifestSignature.errorDescription,
                       "Not installed: the Marketplace manifest signature does not verify. Nothing was changed.")
        XCTAssertEqual(NativeInstall.Refusal.manifestMismatch.errorDescription,
                       "Not installed: the Marketplace manifest does not match its signed text. Nothing was changed.")
        XCTAssertEqual(NativeInstall.Refusal.notAZip.errorDescription,
                       "Not installed: the archive is not a zip archive. Nothing was changed.")
    }

    // MARK: #2718: the manifest signature

    private func stage(_ dl: MarketClient.NativeDownload, serve archive: Data, root: URL, recorder: Recorder,
                       manifestKey: String? = nil) async -> Result<NativeInstall.Staged, NativeInstall.Refusal> {
        var s = seams(dl, serve: archive, recorder: recorder)
        if let manifestKey { s.manifestKey = manifestKey }
        return await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root, seams: s)
    }

    /// The staged manifest is the one decoded from the signed text, every field of it.
    func testStagedManifestIsTheSignedOne() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        let dl = reply(for: archive)
        let result = await stage(dl, serve: archive, root: root, recorder: rec)
        guard case .success(let staged) = result else { return XCTFail("refused: \(result)") }
        let signed = try JSONDecoder().decode(MarketClient.NativeManifest.self, from: Data((dl.manifest_text ?? "").utf8))
        XCTAssertEqual(staged.manifest, signed)
        XCTAssertEqual(staged.manifest.grants, ["feed.sessions"])
        XCTAssertEqual(rec.archiveCalls, 1)
    }

    /// While the pinned market build key is empty every native install is refused, before the archive is asked for.
    /// The live seam carries the pinned key, which is empty or a raw 32-byte key in base64url.
    func testEmptyPinnedKeyRefusesEveryNativeInstall() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        let result = await stage(reply(for: archive), serve: archive, root: root, recorder: rec, manifestKey: "")
        XCTAssertEqual(refusal(result, root: root), .notConfigured)
        XCTAssertEqual(rec.archiveCalls, 0)
        let pinned = NativeInstall.marketBuildPublicKey
        XCTAssertEqual(NativeInstall.Seams.live.manifestKey, pinned)
        XCTAssertTrue(pinned.isEmpty || (pinned.count == 43 && SupporterToken.b64urlDecode(pinned)?.count == 32), pinned)
    }

    /// A reply with no manifest text, or no manifest signature, is refused before the archive is asked for.
    func testManifestWithoutTextOrSignatureIsRefused() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        var noText = reply(for: archive)
        noText.manifest_text = nil
        let a = await stage(noText, serve: archive, root: root, recorder: rec)
        XCTAssertEqual(refusal(a, root: root), .unsignedManifest)
        var noSignature = reply(for: archive)
        noSignature.manifest_signature = nil
        let b = await stage(noSignature, serve: archive, root: root, recorder: rec)
        XCTAssertEqual(refusal(b, root: root), .unsignedManifest)
        XCTAssertEqual(rec.archiveCalls, 0)
    }

    /// A manifest signature by another key than the pinned one is refused.
    func testManifestSignedByAnotherKeyIsRefused() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        var dl = reply(for: archive)
        dl.manifest_signature = sign(dl.manifest_text ?? "", with: Curve25519.Signing.PrivateKey())
        let result = await stage(dl, serve: archive, root: root, recorder: rec)
        XCTAssertEqual(refusal(result, root: root), .badManifestSignature)
        XCTAssertEqual(rec.archiveCalls, 0)
    }

    /// A signature by the pinned key, but over other text than the reply's manifest_text, is refused.
    func testValidSignatureOverOtherTextIsRefused() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        var dl = reply(for: archive)
        dl.manifest_signature = sign((dl.manifest_text ?? "") + " ", with: buildKey)
        let result = await stage(dl, serve: archive, root: root, recorder: rec)
        XCTAssertEqual(refusal(result, root: root), .badManifestSignature)
        XCTAssertEqual(rec.archiveCalls, 0)
    }

    /// Signed text that decodes to another manifest than the reply's parsed one (another appex id, more grants), or
    /// that is not a manifest at all, is refused.
    func testSignedTextThatDiffersFromTheParsedManifestIsRefused() async throws {
        let root = tempDir(), rec = Recorder(), archive = Self.zip(Self.bundle())
        let good = reply(for: archive).manifest
        let others = [
            Self.text(MarketClient.NativeManifest(kind: good.kind, id: good.id, title: good.title, version: good.version,
                                                  app_bundle_id: good.app_bundle_id, appex_bundle_id: "io.github.example.Other",
                                                  grants: good.grants, archive: good.archive)),
            Self.text(MarketClient.NativeManifest(kind: good.kind, id: good.id, title: good.title, version: good.version,
                                                  app_bundle_id: good.app_bundle_id, appex_bundle_id: good.appex_bundle_id,
                                                  grants: ["feed.sessions", "sessions.send"], archive: good.archive)),
            "not a manifest",
        ]
        for text in others {
            var dl = reply(for: archive)
            dl.manifest_text = text
            dl.manifest_signature = sign(text, with: buildKey)
            let result = await stage(dl, serve: archive, root: root, recorder: rec)
            XCTAssertEqual(refusal(result, root: root), .manifestMismatch, text)
        }
        XCTAssertEqual(rec.archiveCalls, 0)
    }

    /// The pure verify: the right key over the right text only.
    func testVerifyManifestTakesTheRightKeyAndTextOnly() {
        let pub = Self.b64url(buildKey.publicKey.rawRepresentation)
        let sig = sign("{\"id\":\"x\"}", with: buildKey)
        XCTAssertEqual(sig.count, 86)
        XCTAssertTrue(NativeInstall.verifyManifest(signatureB64URL: sig, text: "{\"id\":\"x\"}", publicKeyB64URL: pub))
        XCTAssertFalse(NativeInstall.verifyManifest(signatureB64URL: sig, text: "{\"id\":\"y\"}", publicKeyB64URL: pub))
        XCTAssertFalse(NativeInstall.verifyManifest(signatureB64URL: sig, text: "{\"id\":\"x\"}",
                                                    publicKeyB64URL: Self.b64url(key.publicKey.rawRepresentation)))
        XCTAssertFalse(NativeInstall.verifyManifest(signatureB64URL: sig, text: "{\"id\":\"x\"}", publicKeyB64URL: "short"))
    }

    // MARK: #2718: zip only (q1806 r3)

    /// A pax archive of a good bundle (its owner name holding a space, which shifts the `tar -tvf` columns) is refused
    /// by its first bytes: the work folder is never made, so tar never lists it.
    func testArchiveThatIsNotAZipIsRefusedBeforeItIsListed() async throws {
        let src = tempDir(), root = tempDir(), out = tempDir().appendingPathComponent("board.pax")
        let fm = FileManager.default
        for e in Self.bundle() {
            let url = src.appendingPathComponent(e.name)
            switch e.mode & 0o170000 {
            case 0o040000: try fm.createDirectory(at: url, withIntermediateDirectories: true)
            case 0o120000: try fm.createSymbolicLink(atPath: url.path, withDestinationPath: String(decoding: e.data, as: UTF8.self))
            default: try e.data.write(to: url)
            }
        }
        let made = try RemoteInstaller.runDraining(["-c", "--format", "pax", "--uname", "x 0", "-f", out.path,
                                                    "-C", src.path, "Board.app"], captureOut: false)
        XCTAssertEqual(made.status, 0, made.err)
        let pax = try Data(contentsOf: out)
        XCTAssertFalse(NativeInstall.isZip(pax))
        let work = root.appendingPathComponent(NativeInstall.workPrefix + "direct")
        XCTAssertThrowsError(try NativeInstall.unpack(pax, into: work)) { XCTAssertEqual($0 as? NativeInstall.Refusal, .notAZip) }
        XCTAssertFalse(fm.fileExists(atPath: work.path))
        let rec = Recorder()
        let result = await stage(reply(for: pax), serve: pax, root: root, recorder: rec)
        XCTAssertEqual(refusal(result, root: root), .notAZip)
        XCTAssertEqual(rec.archiveCalls, 1)
    }

    /// QA q1808: a tar whose first member is named "PK\3\4/x" starts with the zip magic, and bsdtar still lists it as
    /// tar. Its owner name "x 0" would shift the size column to "0"; with --numeric-owner the 5000 bytes are counted.
    func testTarNamedLikeAZipStillHasItsBytesCounted() throws {
        let src = tempDir(), root = tempDir(), out = tempDir().appendingPathComponent("pk.tar")
        let dir = src.appendingPathComponent("PK\u{03}\u{04}", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 5000).write(to: dir.appendingPathComponent("x"))
        let made = try RemoteInstaller.runDraining(["-c", "--format", "ustar", "--uname", "x 0", "--gname", "0",
                                                    "-f", out.path, "-C", src.path, "PK\u{03}\u{04}/x"], captureOut: false)
        XCTAssertEqual(made.status, 0, made.err)
        let tar = try Data(contentsOf: out)
        XCTAssertTrue(NativeInstall.isZip(tar), "premise: the member name makes it start with the zip magic")
        let work = root.appendingPathComponent(NativeInstall.workPrefix + "pk")
        XCTAssertThrowsError(try NativeInstall.unpack(tar, into: work, limits: .init(bytes: 4999, entries: 1000))) {
            XCTAssertEqual($0 as? NativeInstall.Refusal, .unpackedTooLarge("more than 4999 bytes"))
        }
    }

    /// An empty zip (only the end record) passes the magic and is refused by the one-.app rule.
    func testEmptyZipPassesTheMagicAndIsRefusedAsEmpty() async throws {
        let root = tempDir()
        XCTAssertTrue(NativeInstall.isZip(Self.zip([])))
        XCTAssertTrue(NativeInstall.isZip(Self.zip(Self.bundle())))
        let result = await run([], root: root)
        XCTAssertEqual(refusal(result, root: root), .notOneApp("it is empty"))
    }

    // MARK: q1804

    /// Two links that each pass the text rule: `short` lands on the bundle root, and `b` steps `..` from there, so
    /// the kernel puts it above the bundle. The on-disk resolution refuses it.
    func testLinkChainThatClimbsOutOfTheBundleIsRefused() async throws {
        XCTAssertFalse(NativeInstall.linkLeaves(from: ["Contents", "Frameworks"], target: "../.."))
        XCTAssertFalse(NativeInstall.linkLeaves(from: ["Contents"], target: "Frameworks/short/.."))
        let root = tempDir()
        let result = await run(Self.bundle(extra: [.link("Board.app/Contents/Frameworks/short", to: "../.."),
                                                   .link("Board.app/Contents/b", to: "Frameworks/short/..")]), root: root)
        guard case .linkLeavesBundle(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("Contents/b"), why)
    }

    /// A link to nothing counts as leaving the bundle.
    func testDanglingLinkIsRefused() async throws {
        let root = tempDir()
        let result = await run(Self.bundle(extra: [.link("Board.app/Contents/gone", to: "Missing/Thing")]), root: root)
        guard case .linkLeavesBundle(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("Contents/gone"), why)
    }

    /// An appex whose Contents folder is a link (one that stays inside the app) is not read through: no appex is found.
    func testAppexPlistReachedThroughALinkIsNotRead() async throws {
        let root = tempDir()
        let appexPlist = Self.plist(["CFBundleIdentifier": Self.appexID,
                                     "EXAppExtensionAttributes": ["ProsperExtension": ["id": Self.id]]])
        let entries = Self.bundle().filter { !$0.name.hasPrefix("Board.app/Contents/Extensions/BoardUI.appex/Contents") }
            + [.dir("Board.app/Contents/Shared/"), Entry(name: "Board.app/Contents/Shared/Info.plist", data: appexPlist),
               .link("Board.app/Contents/Extensions/BoardUI.appex/Contents", to: "../../Shared")]
        let result = await run(entries, root: root)
        guard case .idMismatch(let why) = refusal(result, root: root) else { return XCTFail("\(result)") }
        XCTAssertTrue(why.contains("no app extension"), why)
    }

    /// <integer>1</integer> is not the boolean true.
    func testIntegerOneIsNotTheBooleanEntitlement() async throws {
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><integer>1</integer></dict></plist>
            """
        XCTAssertFalse(NativeInstall.hasEntitlement(Data(xml.utf8)))
        XCTAssertTrue(NativeInstall.hasEntitlement(Self.plist(["com.apple.security.app-sandbox": true])))
        let root = tempDir()
        let result = await run(Self.bundle(), root: root, entitlements: Data(xml.utf8))
        guard case .entitlementMissing = refusal(result, root: root) else { return XCTFail("\(result)") }
    }

    /// The archive download stopping at the listed size (RemoteInstaller.capped's unsafeArchive) is refused as longer
    /// than listed, with a lower bound, not an exact count.
    func testStreamPastTheListedSizeIsRefusedAsLonger() async throws {
        let root = tempDir(), archive = Self.zip(Self.bundle())
        var s = seams(reply(for: archive), serve: archive, recorder: Recorder())
        s.archive = { _, _, max in throw RemoteInstaller.InstallError.unsafeArchive("download over \(max) bytes") }
        let result = await NativeInstall.stage(id: Self.id, version: Self.version, tempRoot: root, seams: s)
        let r = refusal(result, root: root)
        XCTAssertEqual(r, .longerThanListed(bytes: archive.count))
        XCTAssertEqual(r?.errorDescription, "Not installed: the archive is more than \(archive.count) bytes, but the "
                       + "Marketplace lists \(archive.count) bytes. Nothing was changed.")
    }

    /// The listing's summed file sizes (tar lists links and folders as 0) over the byte cap refuse the archive before
    /// it is unpacked; at the sum it passes.
    func testUnpackedBytesOverTheCapAreRefused() async throws {
        let root = tempDir(), entries = Self.bundle()
        let sum = entries.reduce(0) { $0 + ($1.mode & 0o170000 == 0o100000 ? $1.data.count : 0) }
        let over = await run(entries, root: root, limits: .init(bytes: sum - 1, entries: 1000))
        guard case .unpackedTooLarge(let why) = refusal(over, root: root) else { return XCTFail("\(over)") }
        XCTAssertEqual(why, "more than \(sum - 1) bytes")
        let at = await run(entries, root: root, limits: .init(bytes: sum, entries: 1000))
        guard case .success = at else { return XCTFail("refused at the cap: \(at)") }
    }

    /// More entries than the cap refuse the archive; exactly the cap passes. The live caps are native-sized.
    func testEntriesOverTheCapAreRefused() async throws {
        XCTAssertEqual(NativeInstall.Limits.native, .init(bytes: 512 * 1_048_576, entries: 20_000))
        let root = tempDir(), entries = Self.bundle()
        let over = await run(entries, root: root, limits: .init(bytes: 1 << 30, entries: entries.count - 1))
        guard case .unpackedTooLarge(let why) = refusal(over, root: root) else { return XCTFail("\(over)") }
        XCTAssertEqual(why, "more than \(entries.count - 1) entries")
        let at = await run(entries, root: root, limits: .init(bytes: 1 << 30, entries: entries.count))
        guard case .success = at else { return XCTFail("refused at the cap: \(at)") }
    }

    /// A tar -tvf line whose size field is not a plain number refuses the archive.
    func testListingSizeThatCannotBeReadIsRefused() {
        XCTAssertNoThrow(try NativeInstall.checkListedBytes("-rw-r--r--  0 0      0          6 Dec 17 18:59 a b/x y.txt\n",
                                                            cap: 6))
        XCTAssertThrowsError(try NativeInstall.checkListedBytes("-rw-r--r--  0 0 0 +6 Dec 17 18:59 x\n", cap: 100))
        XCTAssertThrowsError(try NativeInstall.checkListedBytes("-rw-r--r--  0 0 0 7 Dec 17 18:59 x\n", cap: 6))
    }
}
