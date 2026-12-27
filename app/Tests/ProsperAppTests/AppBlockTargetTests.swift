import Foundation
import XCTest

/// #3061: the targets of app blocks: their imports, their place in both manifests, and that nothing in Prosper starts the
/// helper yet. Sources read as text only.
final class AppBlockTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func sources(_ target: String) throws -> [String: String] {
        let dir = Self.appDir.appendingPathComponent("Sources/\(target)")
        var out: [String: String] = [:]
        for case let f as URL in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) ?? .init() where f.pathExtension == "swift" {
            out[String(f.path.trimmingPrefix(dir.path + "/"))] = try String(contentsOf: f, encoding: .utf8)
        }
        XCTAssertFalse(out.isEmpty, target)
        return out
    }

    func testTheImportsOfTheThreeTargets() throws {
        let allowed: [String: Set<String>] = [
            "ProsperAppStageCore": ["CCPoolKeeperCore", "CoreGraphics", "Darwin", "Foundation", "ObjectiveC"],
            "ProsperAppStage": ["Darwin", "Foundation", "ProsperAppStageCore"],
            "ProsperAppBlock": ["CCPoolKeeperCore", "Darwin", "Foundation", "ProsperAppStageCore", "ProsperEngineKernel"],
        ]
        for (target, modules) in allowed {
            for (file, text) in try sources(target) {
                XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(modules), [], file)
            }
        }
    }

    /// The private calls stay in one file, and only the helper's program makes that maker.
    func testOnlyTheHelperMakesARealDisplay() throws {
        for (file, text) in try sources("ProsperAppStageCore") where file != "VirtualDisplay.swift" {
            XCTAssertFalse(text.contains("NSClassFromString") || text.contains("VirtualDisplayMaker"), file)
        }
        for (file, text) in try sources("ProsperAppBlock") {
            XCTAssertFalse(text.contains("CGVirtualDisplay") || text.contains("VirtualDisplayMaker"), file)
        }
        XCTAssertTrue(try XCTUnwrap(sources("ProsperAppStage")["main.swift"]).contains("VirtualDisplayMaker()"))
    }

    func testNothingInProsperUsesAppBlocksYet() throws {
        let app = try sources("ProsperApp")
        XCTAssertGreaterThan(app.count, 100)
        for (file, text) in app {
            for word in ["ProsperAppBlock", "ProsperAppStage", "StageClient"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
        let manifest = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let users = manifest.matches(of: /\.(?:target|executableTarget)\(\s*name: "(\w+)",\s*dependencies: \[([^\]]*)\]/)
            .filter { $0.2.contains(#""ProsperAppBlock""#) || $0.2.contains(#""ProsperAppStageCore""#) }.map { String($0.1) }
        XCTAssertEqual(users, ["ProsperAppBlock", "ProsperAppStage"])
    }

    func testTheRootDeclaresThemWithoutAProduct() throws {
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains(#"path: "app/Sources/ProsperAppBlock""#))
        XCTAssertFalse(root.contains(#".library(name: "ProsperAppBlock""#) || root.contains(#"name: "ProsperAppStage","#))
    }

    func testTheBundleGetsTheHelperSignedAndWithoutEntitlements() throws {
        let scripts = Self.appDir.deletingLastPathComponent().appendingPathComponent("scripts")
        let bundle = try String(contentsOf: scripts.appendingPathComponent("bundle.sh"), encoding: .utf8)
        XCTAssertTrue(bundle.contains(#"cp "$STAGE_BIN" "$APP/Contents/MacOS/ProsperAppStage""#))
        XCTAssertTrue(bundle.contains(#"codesign "${SIGN_FLAGS[@]}" "$APP/Contents/MacOS/ProsperAppStage""#))
        let table = try String(contentsOf: scripts.appendingPathComponent("nested-entitlements.sh"), encoding: .utf8)
        XCTAssertTrue(table.contains("\nContents/MacOS/ProsperAppStage|Contents/MacOS/ProsperAppStage|\n"))
    }
}
