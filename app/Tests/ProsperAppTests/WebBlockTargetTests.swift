import Foundation
import XCTest

/// #2793: ProsperWebBlock's files, imports, public names and place in both manifests. Sources read as text only.
final class WebBlockTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let files = ["PasskeyAnswer.swift", "PasskeyAsk.swift", "WebAddress.swift", "WebAgentEvent.swift", "WebAgentGate.swift",
                                "WebAgentHosts.swift", "WebBlock.swift", "WebBlocks.swift", "WebChoosing.swift", "WebCommands.swift", "WebConsole.swift",
                                "WebConsoleScript.swift", "WebDeviceAct.swift", "WebDevicePicture.swift", "WebFailure.swift", "WebFilePanel.swift",
                                "WebFocus.swift", "WebFoundSignIns.swift", "WebHolderWindow.swift", "WebHostLists.swift", "WebInput.swift",
                                "WebInputGuards.swift", "WebLeftovers.swift", "WebNoPasskeyScript.swift", "WebNotice.swift", "WebPageCommands.swift",
                                "WebPageScript.swift", "WebPasskeyScript.swift", "WebPasskeys.swift", "WebPerson.swift", "WebPick.swift",
                                "WebPickerNet.swift", "WebPointing.swift", "WebProxy.swift", "WebProxyAddress.swift", "WebProxyRequest.swift",
                                "WebReader.swift", "WebReaderScript.swift", "WebRules.swift", "WebScreenshot.swift", "WebSignInFrame.swift",
                                "WebSignInLimits.swift", "WebSignInMissing.swift", "WebSignInNever.swift", "WebSignInTarget.swift", "WebSignIns.swift",
                                "WebSteps.swift", "WebStrictCheck.swift", "WebVisits.swift", "WebWaiting.swift", "WebWindow.swift", "WebWindowAgents.swift",
                                "WebWindowGuards.swift", "WebWindowTyped.swift"]
    private static let allowedImports: Set<String> = ["Foundation", "CryptoKit", "Darwin", "os", "AppKit", "WebKit", "ImageIO", "UniformTypeIdentifiers", "Network", "ProsperEngineKernel", "ProsperControl", "ProsperBlockCore"]
    private static let publicNames: [String: [String]] = [
        "WebBlocks.swift": [
            "enum WebOpenState",
            "struct WebBlockState", "let address", "let title", "let blockedHost", "let isLoading", "let isCrashed", "let isStrict",
            "class WebBlocks", "init", "func open", "func view", "func state", "func close", "func closeAll",
        ],
        "WebCommands.swift": [   // #2821
            "enum WebPlacement", "protocol WebBlockHost", "func hasEnded", "func made", "class WebBlockCommands", "init", "func setStrict", "func opensStrict", "func register",
        ],
        "WebPerson.swift": [   // #2836
            "enum WebPersonAnswer", "struct WebMoves", "let canGoBack", "let isLoading", "var wouldResend", "enum WebSharing", "enum WebSelectionAnswer", "enum WebPointAnswer", "enum WebStep", "enum WebPickAnswer",
            "func openForPerson", "func setShared", "func sharing", "func isSpare", "func openAgain", "func selection", "func point", "func step", "func pick", "func pickPresent", "func offer", "func go", "func back", "func forward", "func reload", "func stop", "func moves", "func fullAddress", "func taking", "func giveBack",
        ],
        "WebPointing.swift": [   // #2840
            "struct WebPointing", "let note", "let number", "func pointing", "func pointingPlace", "func endPointing",
        ],
        "WebNotice.swift": [   // #3224
            "enum WebNotice", "struct WebAct", "enum Verb", "let verb", "let name", "func notice", "func acting",
        ],
        "WebPick.swift": [   // #2878
            "struct WebPick", "enum Kind", "let id", "let block", "let kind", "let address", "let title", "let role", "let label", "let text", "let isLeftOut", "let isCut", "let link",
        ],
    ]

    private func sources() throws -> [String: String] {
        let dir = Self.appDir.appendingPathComponent("Sources/ProsperWebBlock")
        var out: [String: String] = [:]
        for f in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) where f.pathExtension == "swift" {
            out[f.lastPathComponent] = try String(contentsOf: f, encoding: .utf8).replacing(#/(?m)(^|\s)\/\/[^\n]*/#, with: "")
        }
        return out
    }

    func testTheTargetsFilesImportsAndPublicNames() throws {
        let sources = try sources()
        XCTAssertEqual(sources.keys.sorted(), Self.files)
        var publics: [String: [String]] = [:]
        for (name, text) in sources {
            XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(Self.allowedImports), [], name)
            for m in text.matches(of: /\b(?:public|open)\s+(?:(?:static|final|convenience|private\(set\))\s+)*(let|var|func|init|struct|enum|class|protocol|extension|typealias)\b\s*(\w*)/.wordBoundaryKind(.simple)) {
                publics[name, default: []].append(m.2.isEmpty ? String(m.1) : "\(m.1) \(m.2)")
            }
        }
        XCTAssertEqual(publics, Self.publicNames)
    }

    /// The protections use public API only: an undocumented switch can vanish in any macOS update without an error. The one
    /// exception is no protection (#2846): it ends the process of a page that is over, is asked for before it is used, and
    /// without it the old way stays. WebEndedViewsTests fail when a macOS drops it.
    func testNoUndocumentedSwitch() throws {
        let one = "        let call = NSSelectorFromString(endCall)\n        guard view.responds(to: call) else { return false }\n        _ = view.perform(call)\n"
        var sources = try sources()
        XCTAssertEqual(sources["WebBlock.swift"]?.ranges(of: one).count, 1)
        XCTAssertEqual(sources["WebBlock.swift"]?.ranges(of: "    static var endCall = \"_killWebContentProcessAndResetState\"\n").count, 1, "this call and no other")
        sources["WebBlock.swift"]?.replace(one, with: "")
        // #3262: a public property, by its checked name, as WebKit can leave it empty against its own header.
        let frame = "action.value(forKey: #keyPath(WKNavigationAction.sourceFrame))"
        XCTAssertEqual(sources["WebWindowGuards.swift"]?.ranges(of: frame).count, 1)
        sources["WebWindowGuards.swift"]?.replace(frame, with: "")
        XCTAssertEqual(sources["WebWindow.swift"]?.ranges(of: frame).count, 1)   // #3708: the same property, for who asked
        sources["WebWindow.swift"]?.replace(frame, with: "")
        for (name, text) in sources {
            for word in ["perform(", "setValue(", "NSSelectorFromString", "Selector(", "value(forKey"] {
                XCTAssertFalse(text.contains(word), "\(name) contains \(word)")
            }
        }
    }

    /// #2865: any program of this user can read what is public in the log.
    func testAPagesAddressIsPrivateInTheLog() throws {
        let text = try XCTUnwrap(sources()["WebBlocks.swift"])
        XCTAssertEqual(text.matches(of: /\\\((\w+), privacy: \.(\w+)\)/).map { "\($0.1) \($0.2)" }, ["line public", "page private", "line public"])
        XCTAssertEqual(text.ranges(of: "logger.").count, 2, "no other line")
    }

    /// #2854: only WebBlocks knows which block is hidden from agents, so nothing else writes to the log.
    func testOnlyWebBlocksWritesToTheLog() throws {
        /// "logger" as a whole word: a host name can end in it (#3675).
        func found(in text: String) -> [String] {
            ["Logger", "OSLog", "os_log", "NSLog", "print(", ".log.", "signpost"].filter(text.contains) + (text.contains(/(?:^|[^A-Za-z])logger/) ? ["logger"] : [])
        }
        for (name, text) in try sources() where name != "WebBlocks.swift" { XCTAssertEqual(found(in: text), [], name) }
        XCTAssertEqual(found(in: "let log = Logger(subsystem: s, category: c); self.logger.info(a)"), ["Logger", "logger"])
        XCTAssertEqual(found(in: "\"blogger.com\""), [])
    }

    /// #2917: the place for the certificate of a test server is compiled for DEBUG alone, no product file fills it, and what is
    /// shipped is built without DEBUG.
    func testThePlaceForATestCertificateIsNotInTheApp() throws {
        let words = ["testCertificate", "isTestServer"]
        var said: [String] = []
        let all = FileManager.default.enumerator(at: Self.appDir.appendingPathComponent("Sources"), includingPropertiesForKeys: nil)
        for case let file as URL in try XCTUnwrap(all) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard words.contains(where: text.contains) else { continue }
            var conditions: [String] = []
            for line in text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.hasPrefix("//") {
                if line.hasPrefix("#if") { conditions.append(line) }
                if line.hasPrefix("#else") || line.hasPrefix("#elseif") { conditions[conditions.count - 1] = line }
                if line.hasPrefix("#endif") { conditions.removeLast() }
                guard words.contains(where: line.contains) else { continue }
                XCTAssertTrue(conditions.contains("#if DEBUG"), "\(file.lastPathComponent): \(line)")
                said.append("\(file.lastPathComponent): \(line)")
            }
        }
        XCTAssertEqual(said, [
            "WebBlock.swift: if isServer, let trust = challenge.protectionSpace.serverTrust, Self.isTestServer(challenge.protectionSpace.host, trust) {",
            "WebBlock.swift: static var testCertificate: Data?",
            "WebBlock.swift: static func isTestServer(_ host: String, _ trust: SecTrust) -> Bool {",
            "WebBlock.swift: guard let testCertificate, [\"localhost\", \"127.0.0.1\"].contains(host),",
            "WebBlock.swift: SecCertificateCopyData(shown) as Data == testCertificate else { return false }",
        ])
        let repo = Self.appDir.deletingLastPathComponent()
        for manifest in ["app/Package.swift", "Package.swift"] {
            let text = try String(contentsOf: repo.appendingPathComponent(manifest), encoding: .utf8)
            XCTAssertFalse(text.contains("\"DEBUG\"") || text.contains("-DDEBUG"), manifest)
        }
        let build = try String(contentsOf: repo.appendingPathComponent("scripts/build.sh"), encoding: .utf8)
        XCTAssertTrue(build.contains("if [[ \"$PROFILE\" == \"release\" ]]; then\n  swift build --build-system native --disable-keychain -c release\n"))
    }

    func testBothManifestsDeclareItOutsideTheUmbrella() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        for (manifest, want) in [(app, ["ProsperApp"]), (root, [])] {   // #2791; the root manifest has no app target
            let own = try XCTUnwrap(manifest.firstMatch(of: /\.target\(\s*name: "ProsperWebBlock",\s*dependencies: \[([^\]]*)\]/))
            XCTAssertEqual(String(own.1), #""ProsperEngineKernel", "ProsperControl", "ProsperBlockCore""#)
            // Only the app names it as a dependency, so the umbrella cannot reach it through another component.
            let users = manifest.matches(of: /\.(?:target|executableTarget)\(\s*name: "(\w+)",\s*dependencies: \[([^\]]*)\]/)
                .filter { $0.2.contains(#""ProsperWebBlock""#) }.map { String($0.1) }
            XCTAssertEqual(users, want)
            XCTAssertTrue(manifest.contains(/name: "ProsperEngine",\s*dependencies: \[/), "the umbrella was read")
        }
        XCTAssertTrue(root.contains(#".library(name: "ProsperWebBlock", targets: ["ProsperWebBlock"])"#))
    }
}
