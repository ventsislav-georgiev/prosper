@testable import ProsperExtensions
import Foundation
import XCTest
@testable import ProsperApp

/// #2634 (Ext v2 phase 8a): a Marketplace listing of kind "native" decodes beside every other kind, reads as its kind
/// with its app bundle id and size, and is never installed by this build. Pure: no view, no window, no network; the
/// installer's seams are recorders.
@MainActor
final class MarketNativeListingTests: XCTestCase {

    private func row(_ id: String, _ kind: String, extra: String = "") -> String {
        #"{"id":"\#(id)","title":"T","description":"","author":"Example Org","icon":null,"license":null,"#
            + #""latest_version":"1.0.0","downloads":0,"updated_at":0,"kind":"\#(kind)","preview":null\#(extra)}"#
    }

    private func native(_ bundle: String? = "io.github.example.Board", bytes: Int? = 5_242_880) -> MarketClient.Package {
        MarketClient.Package(id: "io.github.example.board", title: "Board", description: "", author: "Example Org",
                             icon: nil, license: nil, latest_version: "1.4.0", downloads: 0, updated_at: 0, kind: "native",
                             preview: nil, app_bundle_id: bundle, appex_bundle_id: nil, archive_bytes: bytes)
    }

    // MARK: decode

    /// A page with a native row (its three new keys) among theme, extension and kit rows decodes whole; the native row
    /// reads as native with its ids and size, and the other rows read the new keys as nil.
    func testBrowsePageDecodesANativeRowBesideEveryKind() throws {
        let page = "[" + [
            row("com.example.theme", "theme"),
            row("io.github.example.board", "native",
                extra: #","app_bundle_id":"io.github.example.Board","appex_bundle_id":"io.github.example.Board.ProsperUI","archive_bytes":5242880"#),
            row("io.github.example.solo", "native", extra: #","app_bundle_id":"io.github.example.Solo","appex_bundle_id":null,"archive_bytes":81920"#),
            row("com.example.ext", "extension"),
            row("com.example.kit", "kit"),
        ].joined(separator: ",") + "]"
        let pkgs = try JSONDecoder().decode([MarketClient.Package].self, from: Data(page.utf8))
        XCTAssertEqual(pkgs.map(\.id), ["com.example.theme", "io.github.example.board", "io.github.example.solo",
                                        "com.example.ext", "com.example.kit"])
        let board = try XCTUnwrap(pkgs.first { $0.id == "io.github.example.board" })
        XCTAssertTrue(board.isNative)
        XCTAssertFalse(board.isKit || board.isTheme)
        XCTAssertEqual(board.app_bundle_id, "io.github.example.Board")
        XCTAssertEqual(board.appex_bundle_id, "io.github.example.Board.ProsperUI")
        XCTAssertEqual(board.archive_bytes, 5_242_880)
        let solo = try XCTUnwrap(pkgs.first { $0.id == "io.github.example.solo" })
        XCTAssertTrue(solo.appex_bundle_id == nil)
        XCTAssertEqual(solo.archive_bytes, 81_920)
        for other in pkgs where other.kind != "native" {
            XCTAssertFalse(other.isNative, other.id)
            XCTAssertTrue(other.app_bundle_id == nil && other.appex_bundle_id == nil && other.archive_bytes == nil, other.id)
        }
        XCTAssertEqual(pkgs.filter(\.isKit).count, 1)
        XCTAssertEqual(pkgs.filter(\.isTheme).count, 1)
    }

    /// Every page this build asks for lists native rows (native=1), beside kits=1, in All and under a kind.
    func testBrowseURLAsksForNativeRows() throws {
        for kind in [nil, "extension", "kit"] as [String?] {
            let url = try XCTUnwrap(MarketClient.browseURL(query: "board", kind: kind, cursor: 20))
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first { $0.name == "native" }?.value, "1", "\(kind ?? "all")")
            XCTAssertEqual(items.first { $0.name == "kits" }?.value, "1", "\(kind ?? "all")")
        }
    }

    // MARK: listing text

    func testNativeDetailReadsTheAppBundleIDAndSize() {
        XCTAssertEqual(MarketplaceNativeText.detail(native()), "io.github.example.Board \u{00B7} 5.0 MB")
        XCTAssertEqual(MarketplaceNativeText.detail(native(bytes: nil)), "io.github.example.Board")
        XCTAssertEqual(MarketplaceNativeText.detail(native(bytes: 0)), "io.github.example.Board")
        XCTAssertEqual(MarketplaceNativeText.detail(native(bytes: -5)), "io.github.example.Board")
        XCTAssertEqual(MarketplaceNativeText.detail(native(nil, bytes: 81_920)), "80 KB")
        XCTAssertEqual(MarketplaceNativeText.detail(native("", bytes: 81_920)), "80 KB")
        XCTAssertEqual(MarketplaceNativeText.detail(native(nil, bytes: nil)), "")
        // publisher data: a control character in the id is not drawn
        XCTAssertFalse(MarketplaceNativeText.detail(native("io.example.\u{202E}Board")).unicodeScalars.contains("\u{202E}"))
        XCTAssertEqual(MarketplaceNativeText.footnote, "A native app installs through its own Install button")
        XCTAssertEqual(MarketplaceNativeText.rowLine, "Installs into your Applications folder; signed and checked before it runs")
        // #2722 (review): no market build key yet (#2656): the Install stays off and the row says so
        XCTAssertEqual(MarketplaceNativeText.installsOpen, !NativeInstall.marketBuildPublicKey.isEmpty)
        XCTAssertEqual(MarketplaceNativeText.notYet, "Native installs arrive in a later version")
        XCTAssertEqual(MarketplaceNativeText.badge, "APP")
    }

    func testSizeFormatIsFixedAndNeverOverflows() {
        XCTAssertEqual(MarketplaceNativeText.size(1), "1 KB")
        XCTAssertEqual(MarketplaceNativeText.size(1024), "1 KB")
        XCTAssertEqual(MarketplaceNativeText.size(1025), "2 KB")
        XCTAssertEqual(MarketplaceNativeText.size(1_048_575), "1024 KB")
        XCTAssertEqual(MarketplaceNativeText.size(1_048_576), "1.0 MB")
        XCTAssertEqual(MarketplaceNativeText.size(1_572_864), "1.5 MB")
        XCTAssertEqual(MarketplaceNativeText.size(1_111_490), "1.1 MB", "1.06 MB rounds to the nearest tenth")
        XCTAssertEqual(MarketplaceNativeText.size(67_108_864), "64.0 MB")
        XCTAssertFalse(MarketplaceNativeText.size(Int.max).isEmpty, "the largest Int formats without a trap")
    }

    // MARK: install stays off

    func testInstallIsOfferedForEveryKindButNative() {
        XCTAssertFalse(MarketplaceNativeText.installEnabled(native()))
        for kind in [nil, "extension", "theme", "kit", "bogus"] as [String?] {
            let p = MarketClient.Package(id: "com.example.x", title: "X", description: "", author: "a", icon: nil, license: nil,
                                         latest_version: "1.0.0", downloads: 0, updated_at: 0, kind: kind, preview: nil)
            XCTAssertTrue(MarketplaceNativeText.installEnabled(p), "\(kind ?? "nil")")
        }
    }

    /// The installer itself refuses a native listing: no seam runs, no sheet opens, nothing shows as installing, and
    /// #2722: its refusal (a native listing installs through its own Install) is the error line.
    func testInstallerRefusesANativeListingWithoutCallingASeam() {
        @MainActor final class Calls { var n: [String] = [] }
        let calls = Calls()
        let seams = MarketInstallSeams(
            prepare: { id, version, _ in
                calls.n.append("prepare")
                return ExtensionRegistry.PreparedMarketInstall(id: id, version: version, directory: URL(fileURLWithPath: "/nonexistent"))
            },
            install: { _ in calls.n.append("install") },
            discard: { _ in calls.n.append("discard") },
            installDirect: { _, _ in calls.n.append("installDirect") },
            contents: { _ in calls.n.append("contents"); return MarketKitContents(readme: [], summary: []) },
            openURL: { _ in calls.n.append("openURL") })
        let installer = MarketInstaller(seams: seams, center: NotificationCenter())
        installer.install(native())
        XCTAssertEqual(calls.n, [])
        XCTAssertTrue(installer.kitSheet == nil)
        XCTAssertTrue(installer.installingID == nil)
        XCTAssertEqual(installer.installError, MarketplaceNativeText.footnote)
    }

    /// #2655: a native version's download reply, shaped as server/src/market.ts `download` answers it (the manifest with
    /// its source and fields this build does not check), decodes with its claim, size, manifest and archive path.
    func testNativeDownloadReplyDecodes() throws {
        let sha = String(repeating: "0f", count: 32)
        let json = #"{"id":"io.github.example.board","version":"1.4.0","kind":"native","sha256":"\#(sha)","#
            + #""signature":"c2lnbmF0dXJlLWJ5dGVz","publisher_email":"pub_0123456789abcdef","published_at":1765000000,"#
            + #""size":5242880,"manifest":{"kind":"native","id":"io.github.example.board","title":"Board","version":"1.4.0","#
            + #""app_bundle_id":"io.github.example.Board","appex_bundle_id":"io.github.example.Board.ProsperUI","#
            + #""min_macos":"15.0","min_prosper":"2.300.0","grants":["feed.sessions"],"#
            + #""source":{"repo":"https://example.org/board.git","tag":"v1.4.0","commit":"abc"},"#
            + #""archive":{"sha256":"\#(sha)","bytes":5242880}},"manifest_signature":null,"#
            + #""archive":"/market/archive/io.github.example.board/1.4.0"}"#
        let dl = try JSONDecoder().decode(MarketClient.NativeDownload.self, from: Data(json.utf8))
        XCTAssertEqual(dl.kind, "native")
        XCTAssertEqual(dl.size, 5_242_880)
        XCTAssertEqual(dl.published_at, 1_765_000_000)
        XCTAssertTrue(dl.manifest_signature == nil)
        XCTAssertEqual(dl.manifest.archive, .init(sha256: sha, bytes: 5_242_880))
        XCTAssertEqual(dl.manifest.appex_bundle_id, "io.github.example.Board.ProsperUI")
        XCTAssertEqual(dl.manifest.grants, ["feed.sessions"])
        XCTAssertEqual(dl.archive, "/market/archive/io.github.example.board/1.4.0")
        // An own-windows-only listing has no appex id.
        let solo = json.replacingOccurrences(of: #""appex_bundle_id":"io.github.example.Board.ProsperUI","#, with: "")
        XCTAssertTrue(try JSONDecoder().decode(MarketClient.NativeDownload.self, from: Data(solo.utf8)).manifest.appex_bundle_id == nil)
    }
}
