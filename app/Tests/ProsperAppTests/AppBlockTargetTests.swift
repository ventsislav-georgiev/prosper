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
            "ProsperAppStageCore": ["CCPoolKeeperCore", "CoreGraphics", "Darwin", "Foundation", "ImageIO", "ObjectiveC"],
            "ProsperAppStage": ["AppKit", "ApplicationServices", "Carbon.HIToolbox", "CoreGraphics", "Darwin", "Foundation", "ProsperAppStageCore", "ScreenCaptureKit"],
            // #3125: AppPictures puts the pictures of the windows together (ImageIO).
            // #3063: AppReader asks a program for its elements over ApplicationServices (AXUIElement) on a queue of its own (Dispatch).
            // #3152: AppAllowed judges a program (ProtectedPrograms) for a session (ProsperControl) and keeps answers in the Keychain.
            "ProsperAppBlock": ["ApplicationServices", "CCPoolKeeperCore", "CoreGraphics", "Darwin", "Dispatch", "Foundation", "ImageIO", "LocalAuthentication", "ProsperAppStageCore",
                                "ProsperBlockCore", "ProsperControl", "ProsperEngineKernel", "ProtectedPrograms", "Security",
                                "UniformTypeIdentifiers", "os"],   // #3474: AppOpens tells a program from a document by its type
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

    /// #3062: programs are started, moved and asked to quit in one file of the helper, and none is ended by force.
    func testOnlyTheHelperReachesForPrograms() throws {
        let main = try XCTUnwrap(sources("ProsperAppStage")["main.swift"])
        XCTAssertTrue(main.contains("case .serve: return (VirtualDisplayMaker(), StageRealRunner(), StagePeer.parent())"))
        XCTAssertTrue(main.contains("runner: parts.runner"))
        for target in ["ProsperAppStageCore", "ProsperAppStage", "ProsperAppBlock"] {
            for (file, text) in try sources(target) {
                // #3063: the reader sets one switch of a program and nothing else.
                let text = file == "AXProgram.swift" ? text.replacingOccurrences(of: #"AXUIElementSetAttributeValue($0, "AXManualAccessibility""#, with: "") : text
                for word in ["NSWorkspace.shared", "NSRunningApplication(", "AXUIElementSetAttributeValue"] where file != "StageRealRunner.swift" {
                    XCTAssertFalse(text.contains(word), "\(file): \(word)")
                }
                XCTAssertFalse(text.contains("forceTerminate"), file)
                for word in ["kCGWindowName", "kCGWindowOwnerName"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
                guard target != "ProsperAppBlock" else { continue }   // StageProcess there ends the helper itself; the reader reads titles
                for word in ["kill(", "kAXTitle"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
            }
        }
    }

    /// #3107: an event goes to one process and from one file. Nothing reaches the stream of the person's own mouse and
    /// keyboard, the pointer or the clipboard, and one call alone changes the program in front.
    func testEventsGoToOneProcessOnly() throws {
        for target in ["ProsperAppStageCore", "ProsperAppStage", "ProsperAppBlock"] {
            for (file, text) in try sources(target) {
                for word in ["CGEventPost", "post(tap", "tapPostEvent", "CGWarpMouseCursorPosition", "CGDisplayMoveCursorToPoint", "CGAssociateMouseAndMouseCursorPosition", "CGEventTapCreate",
                             "tapCreate", "MonitorForEvents", "NSPasteboard"] {
                    XCTAssertFalse(text.contains(word), "\(file): \(word)")
                }
                for word in ["CGEvent(", "EventPostToPid", "postToPid", "PostEventRecordTo", "SetFrontProcess"] where file != "StageRealInput.swift" {
                    XCTAssertFalse(text.contains(word), "\(file): \(word)")
                }
                XCTAssertEqual(text.components(separatedBy: "activate(").count - 1, file == "StageRealRunner.swift" ? 1 : 0, file)
            }
        }
        let real = try XCTUnwrap(sources("ProsperAppStage")["StageRealInput.swift"])
        XCTAssertEqual(real.components(separatedBy: "post(app.pid, event)").count, 2, "the one place an event leaves from")
        XCTAssertFalse(real.contains("SetFrontProcess"))
    }

    /// #3109: a picture is taken in one file, of one window by itself, and never with a question by macOS.
    func testAPictureIsTakenOfOneWindowInOneFile() throws {
        for target in ["ProsperAppStageCore", "ProsperAppStage", "ProsperAppBlock"] {
            for (file, text) in try sources(target) {
                for word in ["CGRequestScreenCaptureAccess", "CGWindowListCreateImage", "CGDisplayCreateImage", "SCStream("] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
                for word in ["SCShareableContent", "SCScreenshotManager", "SCContentFilter"] where file != "StageRealCapture.swift" { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
            }
        }
        let real = try XCTUnwrap(sources("ProsperAppStage")["StageRealCapture.swift"])
        for line in ["SCContentFilter(desktopIndependentWindow: found)", "how.includeChildWindows = false", "how.ignoreShadowsSingleWindow = true", "how.showsCursor = false"] { XCTAssertTrue(real.contains(line), line) }
        XCTAssertEqual(real.components(separatedBy: "SCContentFilter(").count, 2)
        let right = try XCTUnwrap(real.range(of: "guard mayCapture() else { return done(nil) }")), first = try XCTUnwrap(real.range(of: "SCShareableContent."))
        XCTAssertLessThan(right.lowerBound, first.lowerBound, "without the right the call behind it asks the person")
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
        // #3053: the memory tool shares the proof and the frames, its client the start. #3416: and the wire of its clean-up process. #3433: that process.
        XCTAssertEqual(users, ["ProsperAppBlock", "ProsperAppStage", "ProcessMemoryToolCore", "ProcessMemoryRestoreWire", "ProcessMemoryRestoreMach", "ProsperMemoryCleaner", "MemoryPracticeTool", "ProsperMemoryTool", "ProcessMemoryToolAppSide"])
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

    /// #3068: the check of a release (nested-entitlements.sh check) on a made-up file: not a program, never started. The
    /// green side stands in scripts/ci/nested_entitlements_test.py.
    func testAReleaseWithTheHelpersDebugWordsIsRefused() throws {
        let app = tempDir().appendingPathComponent("Prosper.app"), helper = app.appendingPathComponent("Contents/MacOS/ProsperAppStage")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = Self.appDir.deletingLastPathComponent().appendingPathComponent("scripts/nested-entitlements.sh")
        for (word, isRefused) in [("--any-parent", true), ("--make-a-real-display", true), ("--other", false)] {
            try (Data([0xCF, 0xFA, 0xED, 0xFE, 0]) + Data(word.utf8) + Data([0])).write(to: helper)
            let check = Process(), errors = Pipe()
            check.executableURL = URL(fileURLWithPath: "/bin/bash")
            check.arguments = [script.path, "check", app.path]
            check.standardOutput = FileHandle.nullDevice
            check.standardError = errors
            try check.run()
            let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check.waitUntilExit()
            XCTAssertNotEqual(check.terminationStatus, 0, "it is not signed either")
            XCTAssertEqual(said.contains("ProsperAppStage contains \(word): a debug build of it must not ship."), isRefused, said)
        }
        let words = try XCTUnwrap(sources("ProsperAppStageCore")["StageProgram.swift"])
        XCTAssertTrue(words.contains(#""--any-parent""#) && words.contains(#""--make-a-real-display""#), "the script looks for these two")
    }
}
