import CryptoKit
import Foundation
@testable import ProsperApp

/// #2721: the native install fixtures, shared by NativeInstallTests (#2655) and NativeInstallerTests (#2721): a listing's
/// ids, zip archives built in memory, the good bundle, the signed reply and the fake seams. No network, no real code
/// signature: the claim key and the market build key are made here.
final class NativeInstallFixture: @unchecked Sendable {
    static let id = "io.github.example.board"
    static let version = "1.4.0"
    static let appID = "io.github.example.Board"
    static let appexID = "io.github.example.Board.ProsperUI"

    /// A zip entry: a file, a folder (name ends in "/") or a link (its data is the target).
    struct Entry {
        var name: String
        var data: Data = Data()
        var mode: UInt32 = 0o100644
        static func dir(_ name: String) -> Entry { Entry(name: name, mode: 0o40755) }
        static func link(_ name: String, to target: String) -> Entry { Entry(name: name, data: Data(target.utf8), mode: 0o120755) }
    }

    /// A stored (uncompressed) zip with Unix modes in the external attributes, as ditto writes them.
    static func zip(_ entries: [Entry]) -> Data {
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

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (0xedb8_8320 & (0 &- (crc & 1))) }
        }
        return ~crc
    }

    static func plist(_ dict: [String: Any]) -> Data {
        (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
    }

    /// A good bundle: the app (declaring `grants`), its framework's inner relative link, and the appex, with the listing's ids.
    static func bundle(appID: String = NativeInstallFixture.appID, appexID: String = NativeInstallFixture.appexID,
                       appexExtID: String = NativeInstallFixture.id, grants: [String] = ["feed.sessions"],
                       extra: [Entry] = []) -> [Entry] {
        // #2721 (QA q1810 r2): the app declares the default reply's manifest grants (checkBundle holds the two equal).
        let appPlist = plist(["CFBundleIdentifier": appID, "ProsperExtension": ["id": id, "grants": grants] as [String: Any]])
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
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _archiveCalls = 0
        private var _requirements: [String] = []
        private var _checked: [URL] = []
        var archiveCalls: Int { lock.withLock { _archiveCalls } }
        var requirements: [String] { lock.withLock { _requirements } }
        /// #2721: every code URL the code check was asked about, in order.
        var checked: [URL] { lock.withLock { _checked } }
        func archived() { lock.withLock { _archiveCalls += 1 } }
        func required(_ r: String) { lock.withLock { _requirements.append(r) } }
        func checked(_ url: URL) { lock.withLock { _checked.append(url) } }
    }

    let key = Curve25519.Signing.PrivateKey()
    /// The test's own market build key (#2718): the seams verify `manifest_signature` with its public half.
    let buildKey = Curve25519.Signing.PrivateKey()

    static func b64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func sign(_ message: String, with key: Curve25519.Signing.PrivateKey) -> String {
        Self.b64url((try? key.signature(for: Data(message.utf8))) ?? Data())
    }

    /// The manifest as the pipeline would write it: JSON text, signed byte for byte by the market build key.
    static func text(_ manifest: MarketClient.NativeManifest) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: (try? encoder.encode(manifest)) ?? Data(), as: UTF8.self)
    }

    /// The reply for `archive`: its manifest declares `declared` bytes and `sha` (default: the archive's own), and the
    /// claim is signed by `signer` (default: the key the seams verify with). Every reply carries its manifest's text,
    /// signed by the test's market build key (#2718). #2721: `version` and `grants` vary for an update.
    func reply(for archive: Data, declared: Int? = nil, sha: String? = nil, appexID: String? = NativeInstallFixture.appexID,
               signer: Curve25519.Signing.PrivateKey? = nil, version: String = NativeInstallFixture.version,
               grants: [String] = ["feed.sessions"]) -> MarketClient.NativeDownload {
        let hash = sha ?? NativeInstall.hex(SHA256.hash(data: archive))
        let bytes = declared ?? archive.count
        let manifest = MarketClient.NativeManifest(
            kind: "native", id: Self.id, title: "Board", version: version, app_bundle_id: Self.appID,
            appex_bundle_id: appexID, grants: grants, archive: .init(sha256: hash, bytes: bytes))
        let text = Self.text(manifest)
        let claim = RemoteInstaller.marketClaimMessage(id: Self.id, version: version, sha256: hash,
                                                       publisherEmail: "pub_0123456789abcdef", publishedAt: 1_765_000_000)
        return MarketClient.NativeDownload(
            id: Self.id, version: version, kind: "native", sha256: hash, signature: sign(claim, with: signer ?? key),
            publisher_email: "pub_0123456789abcdef", published_at: 1_765_000_000, size: bytes, manifest: manifest,
            manifest_text: text, manifest_signature: sign(text, with: buildKey),
            archive: "/market/archive/\(Self.id)/\(version)")
    }

    func seams(_ dl: MarketClient.NativeDownload, serve archive: Data, recorder: Recorder,
               code: @escaping @Sendable (URL, String) -> NativeInstall.CodeCheck = { _, _ in .pass },
               entitlements: Data? = NativeInstallFixture.plist(["com.apple.security.app-sandbox": true])) -> NativeInstall.Seams {
        let pub = key.publicKey
        return NativeInstall.Seams(
            download: { _, _ in dl },
            archive: { _, _, _ in recorder.archived(); return archive },
            verifyClaim: { sig, message in
                guard let s = SupporterToken.b64urlDecode(sig) else { return false }
                return pub.isValidSignature(s, for: Data(message.utf8))
            },
            checkCode: { url, requirement in recorder.required(requirement); recorder.checked(url); return code(url, requirement) },
            entitlements: { _ in entitlements },
            manifestKey: Self.b64url(buildKey.publicKey.rawRepresentation))
    }
}
