import Foundation
import XCTest

/// #2703 (docs/prosper-as-library.md section 3 step 9, OQ-252): the repo-root Package.swift is the manifest a host
/// depends on by URL; app/Package.swift stays the app's. These rows read both manifests (and both Package.resolved
/// files) as text and pin that the root one declares the same engine targets with the same dependencies and linked
/// frameworks, exactly the fourteen library products (#2646: ProsperControl; #2742: ProsperLedger; #2741: ProsperCore; #2688: ProsperStats; #2761: ProsperExtensions, ProsperExtensionsMac, ProsperExtensionKit; #2793: ProsperWebBlock), none of the app's heavy dependencies, and the app's libghostty pin. #2731: CLua and LuaRuntime by path, for ProsperExtensions only.
final class RootManifestTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let repoRoot = appDir.deletingLastPathComponent()

    /// The engine targets both manifests declare.
    private static let engineTargets: Set<String> = [
        "ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger", "ProsperTerminal", "ProsperAgentPool",
        "ProsperLauncher", "ProsperClipboard", "ProsperSnippets", "ProsperEngine", "ProsperControl",   // #2646
        "ProsperExtensions",   // #2687 (OQ-257): in both manifests; #2761: a root product
        "ProsperExtensionsMac",   // #2749: in both manifests; #2761: a root product
        "ProsperWebBlock",   // #2793: in both manifests, a root product
        "ProsperBlockCore", "ProsperAppStageCore", "ProsperAppBlock",   // #3060, #3061: in both manifests, no product
    ]
    /// The app's other Prosper* targets, which are not engine targets.
    private static let appOnlyProsperTargets: Set<String> = ["ProsperExtensionBrokerCore", "ProsperHelperProtocol"]

    private static let rootProducts: Set<String> = [
        "ProsperEngineKernel", "ProsperDCH", "ProsperTerminal", "ProsperShortcuts", "ProsperAgentPool", "ProsperEngine",
        "ProsperControl",   // #2646
        "ProsperLedger",   // #2742
        "ProsperCore",   // #2741 (OQ-258)
        "ProsperStats",   // #2688: StatsCore and SMCKit, not in the umbrella
        "ProsperExtensions", "ProsperExtensionsMac", "ProsperExtensionKit",   // #2761 (plan #2734 phase 3)
        "ProsperWebBlock",   // #2793, not in the umbrella
    ]

    private func text(_ url: URL) throws -> String {
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.isEmpty, "\(url.path) is empty")
        return text
    }
    private func appManifest() throws -> String { try text(Self.appDir.appendingPathComponent("Package.swift")) }
    private func rootManifest() throws -> String { try text(Self.repoRoot.appendingPathComponent("Package.swift")) }

    /// Line comments out (a `//` after `:` is a URL, not a comment), so a note naming a package is not a dependency.
    private static func code(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            var from = line.startIndex
            while let slashes = line[from...].firstRange(of: "//") {
                if slashes.lowerBound > line.startIndex, line[line.index(before: slashes.lowerBound)] == ":" {
                    from = slashes.upperBound
                    continue
                }
                return line[..<slashes.lowerBound]
            }
            return line
        }.joined(separator: "\n")
    }

    /// Every `.target(name: "...")` the manifest declares (plain targets only: no executable, test or binary target).
    private static func targetNames(_ manifest: String) -> Set<String> {
        Set(code(manifest).matches(of: #/\.target\(\s*name:\s*"(\w+)"/#).map { String($0.output.1) })
    }

    /// The declaration of target `name`: from its `name:` to the next target of any kind (or the end).
    private static func block(_ name: String, in manifest: String) -> String? {
        let code = code(manifest)
        guard let pattern = try? Regex("\\.target\\(\\s*name:\\s*\"\(name)\""),
              let start = code.firstMatch(of: pattern)?.range else { return nil }
        let rest = code[start.upperBound...]
        let end = rest.firstMatch(of: #/\.(?:target|executableTarget|testTarget|binaryTarget)\(/#)?.range.lowerBound
        return String(rest[..<(end ?? rest.endIndex)])
    }

    /// The target's dependency names: a `.product(name: "X", package: ...)` counts as X, so the app's
    /// `.product(name: "ProsperCore", package: "Core")` and the root's target "ProsperCore" are the same dependency.
    private static func dependencies(_ name: String, in manifest: String) -> [String]? {
        guard let block = block(name, in: manifest) else { return nil }
        guard let list = block.firstMatch(of: #/dependencies:\s*\[([^\]]*)\]/#)?.output.1 else { return [] }
        let names = String(list).replacing(#/package:\s*"[^"]*"/#, with: "")
        return names.matches(of: #/"([^"]+)"/#).map { String($0.output.1) }.sorted()
    }

    private static func linkedFrameworks(_ name: String, in manifest: String) -> [String]? {
        guard let block = block(name, in: manifest) else { return nil }
        return block.matches(of: #/linkedFramework\("(\w+)"\)/#).map { String($0.output.1) }.sorted()
    }

    func testEveryEngineTargetOfTheAppIsInTheRootWithTheSameDependencies() throws {
        let app = try appManifest(), root = try rootManifest()
        let appEngine = Self.targetNames(app).filter { $0.hasPrefix("Prosper") }.subtracting(Self.appOnlyProsperTargets)
        XCTAssertEqual(appEngine, Self.engineTargets,
                       "app/Package.swift's engine targets changed: declare the new one in the root Package.swift too")
        for name in Self.engineTargets.sorted() {
            let appDeps = try XCTUnwrap(Self.dependencies(name, in: app), "\(name) missing in app/Package.swift")
            let rootDeps = try XCTUnwrap(Self.dependencies(name, in: root), "\(name) missing in the root Package.swift")
            XCTAssertFalse(appDeps.isEmpty, "\(name): no dependencies read from app/Package.swift")
            XCTAssertEqual(rootDeps, appDeps, "\(name)'s dependencies differ between the two manifests")
            XCTAssertEqual(Self.linkedFrameworks(name, in: root), Self.linkedFrameworks(name, in: app),
                           "\(name)'s linked frameworks differ between the two manifests")
            XCTAssertTrue(root.contains("path: \"app/Sources/\(name)\""), "\(name) has no path into app/Sources")
        }
        // The two outside targets the engine links come from the app's sources, not a path package.
        XCTAssertTrue(root.contains("path: \"app/Core/Sources/ProsperCore\""))
        XCTAssertTrue(root.contains("path: \"app/Sources/CCPoolKeeperCore\""))
        XCTAssertEqual(Self.linkedFrameworks("CCPoolKeeperCore", in: root), ["Security"])
        XCTAssertFalse(Self.code(root).contains(".package(path:"), "a package resolved by URL cannot carry a path dependency")
    }

    func testTheRootProductsAreExactlyTheNine() throws {
        let root = Self.code(try rootManifest())
        let products = root.matches(of: #/\.library\(\s*name:\s*"(\w+)"/#).map { String($0.output.1) }
        XCTAssertEqual(products.count, Self.rootProducts.count, "a product is declared twice or one is missing")
        XCTAssertEqual(Set(products), Self.rootProducts)
    }

    /// #2761 (plan #2734 phase 3, OQ-258): the three extension products are each their own target alone (an entry
    /// point, never a copy), none is in the umbrella, and the sample host links the two host products from the root
    /// (never the app/ExtensionKit path package, which declares the same ProsperExtensionKit module). Its
    /// `--extensions` run lists and stops: it names no trust, enable, privilege or command call.
    func testTheExtensionProductsAreTheirTargetsAndTheEngineHostSampleLinksThem() throws {
        let root = Self.code(try rootManifest())
        for name in ["ProsperExtensions", "ProsperExtensionsMac", "ProsperExtensionKit"] {
            let product = try XCTUnwrap(root.firstMatch(of: try Regex(#"\.library\(\s*name:\s*""# + name + #"",\s*targets:\s*\[([^\]]*)\]\s*\)"#)),
                                        "no \(name) product in the root Package.swift")
            XCTAssertEqual(product.output[1].substring.map(String.init), "\"\(name)\"", "\(name) is its target alone")
        }
        let umbrella = try XCTUnwrap(Self.dependencies("ProsperEngine", in: root))
        XCTAssertFalse(umbrella.contains { $0.hasPrefix("ProsperExtension") }, "not in the umbrella: \(umbrella)")

        let sample = Self.code(try text(Self.repoRoot.appendingPathComponent("Examples/EngineHost/Package.swift")))
        for name in ["ProsperExtensions", "ProsperExtensionsMac"] {
            XCTAssertTrue(sample.contains(#".product(name: ""# + name + #"", package: "ProsperEngine")"#), "the sample links \(name)")
        }
        XCTAssertFalse(sample.contains("app/ExtensionKit") || sample.contains(#"package: "ExtensionKit""#),
                       "the sample adds no app/ExtensionKit package")

        let main = try text(Self.repoRoot.appendingPathComponent("Examples/EngineHost/Sources/engine-host/main.swift"))
            .replacing(#/\/\/[^\n]*/#, with: "")
        XCTAssertTrue(main.contains(#""--extensions""#), "the flag")
        XCTAssertTrue(main.contains(/ExtensionRegistry\(\s*userDir:\s*\w+,\s*services:\s*MacExtensionHostServices\(engine:\s*engine\)\s*\)/),
                      "the registry over the named folder with the Mac services")
        XCTAssertTrue(main.contains(".start()") && main.contains(".stop()"), "it starts and stops the registry")
        for call in ["trust(", "untrust(", "setEnabled(", "grantPrivilege(", "invokeAsync(", "invokeSync("] {
            XCTAssertFalse(main.contains(call), "the sample trusts nothing and runs nothing: \(call)")
        }
    }

    /// #2742: the ProsperLedger product is the ProsperLedger target alone, and that target reaches only the kernel and
    /// ProsperCore (each of those has no remote package either): a host on this product fetches nothing.
    func testTheLedgerProductReachesOnlyTheKernelAndProsperCore() throws {
        let root = try rootManifest()
        let product = try XCTUnwrap(Self.code(root).firstMatch(of: #/\.library\(\s*name:\s*"ProsperLedger",\s*targets:\s*\[([^\]]*)\]\s*\)/#),
                                    "no ProsperLedger product in the root Package.swift")
        XCTAssertEqual(String(product.output.1), #""ProsperLedger""#, "the product is the target alone")
        XCTAssertEqual(Self.dependencies("ProsperLedger", in: root), ["ProsperCore", "ProsperEngineKernel"])
        XCTAssertEqual(Self.dependencies("ProsperEngineKernel", in: root), ["ProsperCore"])
        XCTAssertEqual(Self.dependencies("ProsperCore", in: root), [])
        for name in ["ProsperLedger", "ProsperEngineKernel", "ProsperCore"] {
            let block = try XCTUnwrap(Self.block(name, in: root), name)
            XCTAssertFalse(block.contains(".product("), "\(name) reaches a remote package")
        }
    }

    /// #2741 (OQ-258): the ProsperCore product is the ProsperCore target alone, over the app/Core sources by path, and
    /// that target lists no dependency at all: no remote package and no other Prosper target.
    func testTheCoreProductIsTheCoreTargetAloneAndReachesNothing() throws {
        let root = try rootManifest()
        let product = try XCTUnwrap(Self.code(root).firstMatch(of: #/\.library\(\s*name:\s*"ProsperCore",\s*targets:\s*\[([^\]]*)\]\s*\)/#),
                                    "no ProsperCore product in the root Package.swift")
        XCTAssertEqual(String(product.output.1), #""ProsperCore""#, "the product is the target alone")
        let block = try XCTUnwrap(Self.block("ProsperCore", in: root), "no ProsperCore target in the root Package.swift")
        XCTAssertTrue(block.contains(#"path: "app/Core/Sources/ProsperCore""#), "the target is the app/Core sources")
        XCTAssertFalse(block.contains("dependencies:"), "ProsperCore links nothing: no remote package, no Prosper target")
        XCTAssertEqual(Self.dependencies("ProsperCore", in: root), [])
        XCTAssertFalse(block.contains(".product("), "ProsperCore reaches a remote package")
    }

    /// #2688 (section 3 step 16): the ProsperStats product is exactly StatsCore and SMCKit, which the root declares over
    /// the app's sources by path with the app's dependencies and linked frameworks. They reach no Prosper target but the kernel and no
    /// remote package (a host on this product fetches nothing), and the umbrella does not link them (OQ-258: a product is
    /// an entry point to the same targets, never a copy). Text only: nothing here reads the SMC or calls IOKit.
    func testTheStatsProductIsStatsCoreAndSMCKitByPathOutsideTheUmbrella() throws {
        let app = try appManifest(), root = try rootManifest()
        let product = try XCTUnwrap(Self.code(root).firstMatch(of: #/\.library\(\s*name:\s*"ProsperStats",\s*targets:\s*\[([^\]]*)\]\s*\)/#),
                                    "no ProsperStats product in the root Package.swift")
        let targets = String(product.output.1).matches(of: #/"(\w+)"/#).map { String($0.output.1) }
        XCTAssertEqual(targets.sorted(), ["SMCKit", "StatsCore"], "the product is the two stats targets")
        for name in ["StatsCore", "SMCKit"] {
            let rootBlock = try XCTUnwrap(Self.block(name, in: root), "\(name) missing in the root Package.swift")
            XCTAssertNotNil(Self.block(name, in: app), "\(name) missing in app/Package.swift")
            XCTAssertTrue(rootBlock.contains("path: \"app/Sources/\(name)\""), "\(name) has no path into app/Sources")
            XCTAssertEqual(Self.dependencies(name, in: root), Self.dependencies(name, in: app),
                           "\(name)'s dependencies differ between the two manifests")
            XCTAssertEqual(Self.linkedFrameworks(name, in: root), Self.linkedFrameworks(name, in: app),
                           "\(name)'s linked frameworks differ between the two manifests")
            XCTAssertFalse(rootBlock.contains(".product("), "\(name) reaches a remote package")
        }
        // #3610: the kernel for the depth check of outside JSON; no other Prosper target.
        XCTAssertEqual(Self.dependencies("StatsCore", in: root), ["ProsperEngineKernel", "SMCKit"])
        XCTAssertEqual(Self.dependencies("SMCKit", in: root), [])
        XCTAssertEqual(Self.linkedFrameworks("SMCKit", in: root), ["IOKit"], "the app's SMCKit frameworks were read")
        let engine = try XCTUnwrap(Self.dependencies("ProsperEngine", in: root), "no umbrella in the root Package.swift")
        XCTAssertFalse(engine.contains("StatsCore") || engine.contains("SMCKit"), "the umbrella links the stats targets")
        // Only StatsCore links SMCKit at the root: the other root targets stay off the system monitor.
        let smcUsers = Self.targetNames(root).filter { Self.dependencies($0, in: root)?.contains("SMCKit") == true }
        XCTAssertEqual(smcUsers, ["StatsCore"])
    }

    func testTheRootManifestNamesNoHeavyDependency() throws {
        let root = Self.code(try rootManifest()).lowercased()
        XCTAssertTrue(root.contains("libghostty-spm"), "the root manifest was not read")
        // #2687 (OQ-257): "tomldecoder" left this list; TOMLDecoder is a root dependency now, reached only through
        // ProsperExtensions (the row below pins that).
        for heavy in ["mlx", "transformers", "grdb", "sparkle", "llama", "binarytarget"] {
            XCTAssertFalse(root.contains(heavy), "the root manifest names \(heavy): a host would fetch it")
        }
        // #2687: the root names ProsperExtensionKit now, as a target over the in-repo app/ExtensionKit sources, so
        // "extensionkit" can no longer be banned as a word. The intent stays: a host never fetches a separate ExtensionKit
        // package. No `.package(` declaration names it, and every mention is the target's name or its in-repo path.
        let packages = root.matches(of: #/\.package\([^)]*\)/#).map { String($0.output) }
        XCTAssertEqual(packages.count, 2, "the root declares libghostty-spm and tomldecoder only: \(packages)")
        XCTAssertEqual(packages.filter { $0.contains("extensionkit") }, [], "no remote ExtensionKit package")
        let leftover = root.replacing(#/path:\s*"app\/extensionkit\/sources\/prosperextensionkit"/#, with: "")
            .replacing(#/"prosperextensionkit"/#, with: "")
        XCTAssertFalse(leftover.contains("extensionkit"), "extensionkit named other than as the in-repo target")
    }

    /// #2687 (OQ-257): TOMLDecoder is in the root at the app's URL and floor, and only ProsperExtensions depends on it.
    func testTOMLDecoderIsTheAppsAndOnlyProsperExtensionsLinksIt() throws {
        let app = try appManifest(), root = try rootManifest()
        let decl = #/\.package\(\s*url:\s*"https:\/\/github\.com\/dduan\/TOMLDecoder",\s*from:\s*"([^"]+)"\s*\)/#
        let appFloor = try XCTUnwrap(app.firstMatch(of: decl)?.output.1, "no TOMLDecoder in app/Package.swift")
        let rootFloor = try XCTUnwrap(root.firstMatch(of: decl)?.output.1, "no TOMLDecoder in the root Package.swift")
        XCTAssertEqual(rootFloor, appFloor)
        let users = Self.targetNames(root).filter { Self.dependencies($0, in: root)?.contains("TOMLDecoder") == true }
        XCTAssertEqual(users, ["ProsperExtensions"])
        XCTAssertTrue(root.contains(#"path: "app/ExtensionKit/Sources/ProsperExtensionKit""#), "the in-repo kit, by path")
        XCTAssertEqual(Self.dependencies("ProsperExtensionKit", in: root), [], "the kit links nothing")
    }

    func testTheLibghosttyPinIsTheSameInBothManifestsAndBothResolvedFiles() throws {
        let exact = #/libghostty-spm",\s*exact:\s*"([^"]+)"/#
        let appPin = try XCTUnwrap(try appManifest().firstMatch(of: exact)?.output.1, "no libghostty pin in app/Package.swift")
        let rootPin = try XCTUnwrap(try rootManifest().firstMatch(of: exact)?.output.1, "no libghostty pin at the root")
        XCTAssertFalse(appPin.isEmpty)
        XCTAssertEqual(rootPin, appPin)

        let appPins = try pins(Self.appDir.appendingPathComponent("Package.resolved"))
        let rootPins = try pins(Self.repoRoot.appendingPathComponent("Package.resolved"))
        let appGhostty = try XCTUnwrap(appPins["libghostty-spm"], "no libghostty-spm pin in app/Package.resolved")
        XCTAssertEqual(appGhostty["version"], String(appPin))
        XCTAssertEqual(rootPins["libghostty-spm"], appGhostty)
        // Every root pin is the app's own pin of that package: the root resolves nothing new.
        XCTAssertFalse(rootPins.isEmpty)
        for (identity, state) in rootPins {
            XCTAssertEqual(appPins[identity], state, "\(identity) is pinned differently at the root")
        }
        // QA q1782 n1: the sample host's resolved file (CI builds it with --force-resolved-versions) pins the root's.
        // #2761: tomldecoder included, since the sample links ProsperExtensions (the only target over TOMLDecoder).
        XCTAssertNotNil(rootPins["tomldecoder"], "the root pins TOMLDecoder for ProsperExtensions")
        let samplePins = try pins(Self.repoRoot.appendingPathComponent("Examples/EngineHost/Package.resolved"))
        XCTAssertEqual(samplePins, rootPins, "Examples/EngineHost/Package.resolved differs from the root's pins")
    }

    /// identity -> state ("revision", "version") of a Package.resolved.
    private func pins(_ url: URL) throws -> [String: [String: String]] {
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], url.path)
        let list = try XCTUnwrap(json["pins"] as? [[String: Any]], "\(url.path) has no pins")
        var out: [String: [String: String]] = [:]
        for pin in list {
            guard let identity = pin["identity"] as? String, let state = pin["state"] as? [String: String] else { continue }
            out[identity] = state
        }
        return out
    }

    /// #2736 (the ctl plan's phase 2): the umbrella links ProsperControl in both manifests (DCH's ctl commands live in
    /// ProsperEngine/Control), and ProsperControl does not link the umbrella back (no cycle).
    func testTheUmbrellaDependsOnProsperControlInBothManifests() throws {
        for (label, manifest) in [("app", try appManifest()), ("root", try rootManifest())] {
            let engine = try XCTUnwrap(Self.dependencies("ProsperEngine", in: manifest), "\(label): ProsperEngine")
            XCTAssertTrue(engine.contains("ProsperControl"), "\(label): ProsperEngine depends on ProsperControl")
            let control = try XCTUnwrap(Self.dependencies("ProsperControl", in: manifest), "\(label): ProsperControl")
            XCTAssertEqual(control, ["ProsperEngineKernel"], "\(label): ProsperControl stays on the kernel only")
        }
    }

    /// #2731 (#2687 phase 4): ProsperExtensions runs Lua, so the root re-declares the app's vendored CLua and its
    /// LuaRuntime wrapper as targets over the app's sources by path (no package, nothing fetched), with the app's
    /// dependencies and C define; only LuaRuntime links CLua and only ProsperExtensions links LuaRuntime, so a host on
    /// any product but a future ProsperExtensions one compiles no Lua.
    func testTheRootDeclaresLuaByPathAndOnlyProsperExtensionsLinksIt() throws {
        let app = try appManifest(), root = try rootManifest()
        for name in ["CLua", "LuaRuntime"] {
            let rootDeps = try XCTUnwrap(Self.dependencies(name, in: root), "\(name) missing in the root Package.swift")
            XCTAssertEqual(rootDeps, Self.dependencies(name, in: app), "\(name)'s dependencies differ between the manifests")
            XCTAssertTrue(root.contains("path: \"app/Sources/\(name)\""), "\(name) has no path into app/Sources")
        }
        let define = #".define("LUA_USE_MACOSX")"#
        XCTAssertTrue(Self.block("CLua", in: root)?.contains(define) == true, "the root's CLua keeps the app's define")
        XCTAssertTrue(Self.block("CLua", in: app)?.contains(define) == true, "the app's CLua was read")
        let luaUsers = Self.targetNames(root).filter { Self.dependencies($0, in: root)?.contains("LuaRuntime") == true }
        XCTAssertEqual(luaUsers, ["ProsperExtensions"])
        let cluaUsers = Self.targetNames(root).filter { Self.dependencies($0, in: root)?.contains("CLua") == true }
        XCTAssertEqual(cluaUsers, ["LuaRuntime"])
    }
}
