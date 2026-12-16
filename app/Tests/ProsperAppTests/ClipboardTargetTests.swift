import CryptoKit
import Foundation
import XCTest
@testable import ProsperApp
import ProsperClipboard
import ProsperCore
import ProsperEngine

/// #2701 (docs/prosper-as-library.md section 3 step 12, part 12b): ProsperClipboard is the Clipboard component's
/// internal target: ClipboardMonitor, the Mac half of ProsperCore's ClipboardStore (ClipboardServices.swift), the
/// scratch-safe board (Pasteboard), ClipboardAccess and ScreenGate, moved out of ProsperApp. It depends on the kernel and
/// ProsperCore (AppKit for NSPasteboard), never imports SwiftUI or ProsperApp, and declares nothing `public`. The
/// clipboard panel and every view stay in the app; DatabaseKey stays too and reaches the target through one seam.
/// No row calls the device-file seam once the app's half is installed: that half reads the real device key file.
final class ClipboardTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let clipboardDir = appDir.appendingPathComponent("Sources/ProsperClipboard", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
    static let clipboardFiles = ["ClipboardAccess.swift", "ClipboardMonitor.swift", "ClipboardServices.swift",
                                 "Pasteboard.swift", "ScreenGate.swift"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.clipboardDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming SwiftUI is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    private static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    // MARK: The target

    /// The services are in ProsperClipboard; ProsperApp/Clipboard keeps the panel and the app's seam half only, and no
    /// copy of a moved file or declaration is left in the app.
    func testTheServicesLiveInProsperClipboardAndAreGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.clipboardFiles)
        let folder = try FileManager.default.contentsOfDirectory(
            at: Self.prosperAppDir.appendingPathComponent("Clipboard", isDirectory: true), includingPropertiesForKeys: nil)
        XCTAssertEqual(folder.map(\.lastPathComponent).sorted(), ["ClipboardPanel.swift", "ClipboardSeams.swift"])
        let all = (FileManager.default.enumerator(at: Self.prosperAppDir, includingPropertiesForKeys: nil)?.allObjects
            as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        XCTAssertEqual(all.map(\.lastPathComponent).filter { Self.clipboardFiles.contains($0) }, [], "no copy in ProsperApp")
        var left: [String] = []
        for f in all {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for gone in ["enum Pasteboard", "final class ClipboardMonitor", "enum ClipboardAccess", "struct ScreenGate",
                         "static let deviceKey", "static let shared = ClipboardStore(", "\n    var clipboardHistoryMaxItems: Int {"]
            where text.contains(gone) { left.append("\(f.lastPathComponent): \(gone)") }
        }
        XCTAssertEqual(left, [], "the moved declarations are gone from ProsperApp")
    }

    /// ProsperClipboard imports Foundation, AppKit, CryptoKit, os, ProsperCore and the kernel only: never SwiftUI or
    /// ProsperApp.
    func testProsperClipboardImportsNoSwiftUIAndNoApp() throws {
        let allowed: Set<String> = ["Foundation", "AppKit", "CryptoKit", "os", "ProsperCore", "ProsperEngineKernel"]
        let files = try files()
        XCTAssertEqual(files.count, Self.clipboardFiles.count, "the guard read ProsperClipboard")
        var imports: [String] = [], seen = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /(?m)^\s*(?:@\w+\s+)*import\s+(?:(?:class|struct|enum|func|var|protocol)\s+)?([\w.]+)/) {
                seen += 1
                let name = String(m.1)
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperClipboard builds without SwiftUI or ProsperApp")
    }

    /// Package.swift: the target depends on exactly the kernel and ProsperCore and links AppKit, ProsperApp, the umbrella
    /// and the tests depend on it, and the package still has no product.
    func testThePackageWiresProsperClipboardAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperClipboard",\s*dependencies: \[([^\]]*)\],\s*linkerSettings: \[([^\]]*)\]/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")"#)
        XCTAssertEqual(String(target.2), #".linkedFramework("AppKit")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperClipboard","#), "ProsperApp depends on ProsperClipboard")
        let umbrella = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(umbrella.1.contains(#""ProsperClipboard""#), "the umbrella depends on ProsperClipboard")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperClipboard""#), "the rows import ProsperClipboard")
        let launcher = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperLauncher",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(launcher.1.contains("ProsperClipboard"), "the Launcher keeps its copyBoard seam")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// `package` access at most, never `public` or `open`.
    func testProsperClipboardDeclaresNothingPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+|nonisolated(?:\(unsafe\))?\s+|private\(set\)\s+|mutating\s+|convenience\s+)*(?:let|var|func|init|struct|enum|class|protocol)\b/).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(?:let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/) {
                hits.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(packaged > 40, "the guard read the declarations")
        XCTAssertEqual(hits, [], "package access, not public")
    }

    /// The Engine links the target but cannot start the component without the app's key source yet.
    func testTheEngineKeepsTheClipboardUnavailable() {
        XCTAssertFalse(EngineComponent.clipboard.isAvailable)
    }

    // MARK: The seam

    /// Unset, the device-file seam is inert: it throws, so a store outside XCTest seals nothing (it asks again on its
    /// next write). Under XCTest `deviceKey` never reaches the seam: it answers the per-process test key.
    func testTheKeySeamIsInertUntilTheAppSetsIt() throws {
        let saved = ClipboardCrypto.deviceFileKey
        defer { ClipboardCrypto.deviceFileKey = saved }
        XCTAssertThrowsError(try ClipboardCrypto.deviceFileKey()) { error in
            XCTAssertTrue(error as? ClipboardCrypto.DeviceSecretUnavailable == ClipboardCrypto.DeviceSecretUnavailable())
        }
        let asked = SeamCallCounter()
        ClipboardCrypto.deviceFileKey = { asked.bump(); return SymmetricKey(size: .bits256) }
        let first = try ClipboardCrypto.deviceKey()
        let second = try ClipboardCrypto.deviceKey()
        XCTAssertEqual(asked.count, 0, "under XCTest the test key answers, never the device file")
        XCTAssertEqual(Self.bytes(first), Self.bytes(second), "one test key per process")
    }

    /// Set, a store built with the seam as its key source seals under what the seam hands out (a tempDir() key file
    /// here, never the device's).
    @MainActor
    func testTheKeySeamCarriesWhatTheAppSets() throws {
        let saved = ClipboardCrypto.deviceFileKey
        defer { ClipboardCrypto.deviceFileKey = saved }
        let dir = tempDir("clipboard-key-seam")
        let keyFile = dir.appendingPathComponent("device.key")
        ClipboardCrypto.deviceFileKey = { try ClipboardCrypto.fileKey(keyFile) }
        let key = try ClipboardCrypto.deviceFileKey()
        XCTAssertTrue(FileManager.default.fileExists(atPath: keyFile.path), "the seam read the key file it was given")
        XCTAssertEqual(Self.bytes(key), Self.bytes(try ClipboardCrypto.fileKey(keyFile)), "the same file answers the same key")
    }

    /// `install()` hands the target the app's device-file key (DatabaseKey's file); it is not called here, only read.
    func testInstallHandsTheAppsFileKeyToTheTarget() throws {
        let text = Self.code(try String(contentsOf: Self.prosperAppDir.appendingPathComponent("Clipboard/ClipboardSeams.swift"),
                                        encoding: .utf8))
        XCTAssertTrue(text.contains(/static func install\(\) \{\s*ClipboardCrypto\.deviceFileKey = \{ try ClipboardCrypto\.fileKey\(DatabaseKey\.keyFileURL\) \}\s*\}/))
    }

    /// `Saved` puts back what a row replaced. Two fake keys only: install() is not called, so even a restore that fails
    /// never leaves the app's device-file key in place for the assert to call.
    @MainActor
    func testSavedRestoresTheSeam() throws {
        let outer = ClipboardSeams.Saved()
        defer { outer.restore() }
        let marker = SymmetricKey(size: .bits256), other = SymmetricKey(size: .bits256)
        ClipboardCrypto.deviceFileKey = { marker }
        let saved = ClipboardSeams.Saved()
        ClipboardCrypto.deviceFileKey = { other }
        saved.restore()
        XCTAssertEqual(Self.bytes(try ClipboardCrypto.deviceFileKey()), Self.bytes(marker), "the row's seam is back")
    }

    /// AppDelegate installs the seam at launch, right after the Launcher's.
    func testAppDelegateInstallsTheSeamAtLaunch() throws {
        let text = Self.code(try String(contentsOf: Self.prosperAppDir.appendingPathComponent("AppDelegate.swift"),
                                        encoding: .utf8))
        // The comment line between the two calls is stripped to blanks, so whitespace of any length separates them.
        XCTAssertTrue(text.contains(/LauncherSeams\.install\(\)\s*ClipboardSeams\.install\(\)/))
    }
}

/// A call counter a @Sendable seam can bump.
private final class SeamCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}
