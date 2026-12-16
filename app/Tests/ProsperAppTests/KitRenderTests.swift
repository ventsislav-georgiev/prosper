import Foundation
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool

final class KitRenderTests: XCTestCase {
    /// /tmp-style fake roots: strings only, nothing is created there.
    private let ctx = KitRenderContext.standard(
        extensionID: "dev.example.kit.calm-agent", slug: "calm-agent", kitDir: URL(fileURLWithPath: "/tmp/kits/calm agent"),
        home: URL(fileURLWithPath: "/tmp/home dir"), configHome: URL(fileURLWithPath: "/tmp/home dir/.config"))

    private func validatedFixture(_ kitTOML: String = KitFixture.kit, line: UInt = #line) throws -> KitValidated {
        let v = try makeKitDir(label: "render\(line)").validate(kitTOML)
        guard case .ok(let k) = v else { XCTFail("\(v)", line: line); throw CancellationError() }
        return k
    }

    /// argv as /bin/sh parses `line`. Runs only /bin/sh on a fixed string; no kit script runs.
    private func shArgs(_ line: String) throws -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "set -- " + line + "\nfor a in \"$@\"; do printf '%s\\0' \"$a\"; done"]
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": "/nonexistent"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        var parts = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    func testStandardContextPaths() {
        XCTAssertEqual(ctx.kitDir, "/tmp/kits/calm agent")
        XCTAssertEqual(ctx.kitBin, "/tmp/home dir/.config/prosper/kits/dev.example.kit.calm-agent/bin")
        XCTAssertEqual(ctx.kitConfig, "/tmp/home dir/.config/calm-agent")
        XCTAssertEqual(ctx.home, "/tmp/home dir")
        XCTAssertEqual(ctx.runner, "/tmp/home dir/.config/prosper/kit-runtime/prosper-kit-run")
    }

    // MARK: (a) placeholders, *.md only (spec 4.2, 4.12 item 2)

    func testSubstituteEveryPlaceholder() {
        XCTAssertEqual(KitRender.substitute("a {{kit_dir}} b {{kit_bin}} c {{kit_config}} d {{home}} e {{other}} {{", ctx),
                       "a \(ctx.kitDir) b \(ctx.kitBin) c \(ctx.kitConfig) d \(ctx.home) e {{other}} {{")
        // right after `@` it is an import path: errata A4 form
        XCTAssertEqual(KitRender.substitute("@{{kit_config}}/local.md\n", ctx), "@/tmp/home\\ dir/.config/calm-agent/local.md\n")
    }

    func testScriptsAreNeverRendered() throws {
        let f = try makeKitDir()
        var seen = 0
        for rel in ["hooks/guard.sh", "tools/calm-note", "statusline/hud.mjs", "init.lua", "seed/notes.toml"] {
            let data = try Data(contentsOf: f.url(rel))
            XCTAssertFalse(KitRender.isRendered(rel), rel)
            XCTAssertEqual(KitRender.renderFile(rel, data, ctx), data, rel)
            seen += 1
        }
        XCTAssertEqual(seen, 5)
        XCTAssertTrue(KitDirFixture.guardScript.contains("{{kit_dir}}"), "the script carries a placeholder, so a render would show")
        let md = try Data(contentsOf: f.url("CLAUDE.md"))
        XCTAssertEqual(String(decoding: KitRender.renderFile("CLAUDE.md", md, ctx), as: UTF8.self),
                       "# Calm agent rules\n\nKeep answers short. Kit tools live in \(ctx.kitBin).\n\n@/tmp/home\\ dir/.config/calm-agent/local.md\n")
        XCTAssertTrue(KitRender.isRendered("docs/README.MD"))
        XCTAssertFalse(KitRender.isRendered("notes.md.sh"))
        XCTAssertFalse(KitRender.isRendered("md"))
        let notUTF8 = Data([0xFF, 0xFE, 0x7B, 0x7B])
        XCTAssertEqual(KitRender.renderFile("x.md", notUTF8, ctx), notUTF8)
    }

    // MARK: (b) import line (errata A4)

    func testImportLineEscapesSpacesUnquoted() {
        let line = KitRender.importLine("/tmp/kits/calm agent/CLAUDE.md")
        XCTAssertEqual(line, "@/tmp/kits/calm\\ agent/CLAUDE.md")
        XCTAssertFalse(line?.contains("\"") ?? true)
        XCTAssertFalse(line?.contains("'") ?? true)
        XCTAssertFalse(line?.contains("`") ?? true)
        XCTAssertNil(KitRender.importLine("/tmp/kits/new\nline/CLAUDE.md"))
        XCTAssertNil(KitRender.importLine("/tmp/kits/cr\rx/CLAUDE.md"))
    }

    // MARK: (c) runner line (spec 4.5, errata A7, C12)

    func testRunnerLineRoundTripsThroughSh() throws {
        for dir in ["/tmp/kits/calm agent", "/tmp/kits/it's mine", "/tmp/kits/$HOME `x` $(echo no) *", "/tmp/kits/new\nline",
                    "/tmp/kits/back\\slash \"dq\" ''"] {
            var c = ctx
            c.kitDir = dir
            c.runner = "/tmp/home dir/it's/prosper-kit-run"
            let target = dir + "/hooks/guard.sh"
            XCTAssertEqual(try shArgs(KitRender.runnerLine(c, pieceID: "guard", name: "guard", target: target)),
                           [c.runner, "dev.example.kit.calm-agent", "guard", "guard", target], dir)
            XCTAssertEqual(try shArgs(KitRender.runnerLine(c, pieceID: "hud", name: "hud", target: target, interpreter: "node")),
                           [c.runner, "dev.example.kit.calm-agent", "hud", "hud", "node", target], dir)
        }
        XCTAssertEqual(KitRender.shellQuote("it's"), #"'it'\''s'"#)
    }

    /// #1868: a hook with on_error = "deny" (validated through the kit dir) renders the deny flag first; the others do not.
    func testADenyGuardHookPutsTheDenyFlagFirst() throws {
        let v = try validatedFixture(KitFixture.kit(replacing: "timeout = 10\n", with: "timeout = 10\non_error = \"deny\"\n"))
        let plan = KitRender.plan(v, ctx)
        let guardLine = KitRender.runnerLine(ctx, pieceID: "guard", name: "guard", target: ctx.kitDir + "/hooks/guard.sh", denyOnError: true)
        XCTAssertEqual(try shArgs(guardLine), [ctx.runner, KitRunner.denyFlag, "dev.example.kit.calm-agent", "guard", "guard", ctx.kitDir + "/hooks/guard.sh"])
        XCTAssertEqual(plan.pieces.first { $0.id == "guard" }?.value,
                       #"{"matcher": "Bash", "hooks": [{"type": "command", "command": "# + OrderedJSON.quote(guardLine) + #", "timeout": 10}]}"#)
        let hud = try XCTUnwrap(plan.pieces.first { $0.id == "hud" }?.value)
        XCTAssertFalse(hud.contains(KitRunner.denyFlag), "a statusline keeps fail-open")
        XCTAssertFalse(KitRender.plan(try validatedFixture(), ctx).pieces.contains { $0.value?.contains(KitRunner.denyFlag) ?? false },
                       "a hook without the key keeps fail-open")
        XCTAssertTrue(KitRender.summary(v, ctx).contains(
            "guard: Claude Code runs hooks/guard.sh on PreToolUse (Bash) in every session, timeout 10 s; when it cannot run, the call is blocked"))
    }

    func testShimExecsTheRunnerWithItsArguments() throws {
        let v = try validatedFixture()
        let shims = KitRender.plan(v, ctx).shims
        XCTAssertEqual(shims.map(\.name), ["calm-note"])
        let shim = try XCTUnwrap(shims.first)
        XCTAssertEqual(shim.pieceID, "tools")
        XCTAssertEqual(shim.target, ctx.kitBin + "/calm-note")
        let line = KitRender.runnerLine(ctx, pieceID: "tools", name: "calm-note", target: ctx.kitDir + "/tools/calm-note")
        XCTAssertEqual(shim.text, "#!/bin/sh\nexec " + line + " \"$@\"\n")
        XCTAssertFalse(shim.text.contains("exec --"))
        XCTAssertEqual(try shArgs(line), [ctx.runner, "dev.example.kit.calm-agent", "tools", "calm-note", ctx.kitDir + "/tools/calm-note"])
    }

    // MARK: (d) managed pieces (spec 4.2 table)

    func testPlanMapsEveryKindToManagedPieces() throws {
        let v = try validatedFixture()
        let plan = KitRender.plan(v, ctx)
        XCTAssertEqual(plan.refusals, [])
        XCTAssertEqual(plan.pieces.map(\.id), ["config.notes.toml", KitRender.localSeedID, "rules", "guard", "hud", "perms.allow", "perms.deny"])
        let guardLine = KitRender.runnerLine(ctx, pieceID: "guard", name: "guard", target: ctx.kitDir + "/hooks/guard.sh")
        let hudLine = KitRender.runnerLine(ctx, pieceID: "hud", name: "hud", target: ctx.kitDir + "/statusline/hud.mjs", interpreter: "node")
        XCTAssertEqual(plan.pieces, [
            ManagedConfigPiece(id: "config.notes.toml", kind: .seed, target: "kitconfig:notes.toml", source: "ext:seed/notes.toml"),
            ManagedConfigPiece(id: "_local", kind: .seed, target: "kitconfig:local.md", text: KitRender.localTemplate),
            ManagedConfigPiece(id: "rules", kind: .block, target: "claude:CLAUDE.md", text: "@/tmp/kits/calm\\ agent/CLAUDE.md", position: .bottom),
            ManagedConfigPiece(id: "guard", kind: .json, target: "claude:settings.json", path: ["hooks", "PreToolUse"], op: .append,
                               value: #"{"matcher": "Bash", "hooks": [{"type": "command", "command": "# + OrderedJSON.quote(guardLine) + #", "timeout": 10}]}"#),
            ManagedConfigPiece(id: "hud", kind: .json, target: "claude:settings.json", path: ["statusLine"], op: .set,
                               value: #"{"type": "command", "command": "# + OrderedJSON.quote(hudLine) + "}"),
            ManagedConfigPiece(id: "perms.allow", kind: .json, target: "claude:settings.json", path: ["permissions", "allow"], op: .union,
                               value: #"["Bash(calm-note:*)"]"#),
            ManagedConfigPiece(id: "perms.deny", kind: .json, target: "claude:settings.json", path: ["permissions", "deny"], op: .union,
                               value: #"["Bash(rm -rf:*)"]"#),
        ])
        for p in plan.pieces { XCTAssertTrue(ManagedConfigPaths.isValidID(p.id), p.id) }
        // a seed that ships its own local.md replaces the template
        var own = v
        own.seeds["config"]?.append(KitFileRef(name: "local.md", path: "seed/local.md"))
        XCTAssertFalse(KitRender.plan(own, ctx).pieces.contains { $0.id == KitRender.localSeedID })
    }

    /// spec 4.2, OQ-193: walks every piece kind's rendered output. The only settings.json keys a kit can produce are
    /// hooks.<event>, statusLine, permissions.allow / deny / ask, permissions.disableBypassPermissionsMode and
    /// env.<allowlisted key>, and no object carries a marker key (errata A10).
    func testEveryPieceKindWritesOnlyAllowedSettingsKeys() throws {
        let extra = """

        [[contributes.kit.pieces]]
        id    = "start"
        kind  = "hook"
        event = "SessionStart"
        run   = "hooks/guard.sh"

        [[contributes.kit.pieces]]
        id    = "perms-all"
        kind  = "permissions"
        allow = ["Read(*)"]
        deny  = ["Bash(curl:*)"]
        ask   = ["Bash(git push:*)"]
        disable_bypass = true

        [[contributes.kit.pieces]]
        id    = "path"
        kind  = "shell-path"

        [[contributes.kit.pieces]]
        id    = "env"
        kind  = "env"
        vars  = { \(ManagedConfigPlanner.envKeys.first ?? "") = "1", \(ManagedConfigPlanner.envKeys.last ?? "") = "2" }

        [[contributes.kit.settings]]
        """
        let v = try validatedFixture(KitFixture.kit(replacing: "\n[[contributes.kit.settings]]", with: extra))
        // #920: KitAgentsTests walks the agents kind (it plans no managed-config piece, so no settings.json path)
        XCTAssertEqual(Set(v.kit.pieces.map(\.kind)), Set(KitManifest.Piece.Kind.allCases).subtracting([.agents]), "the walk covers every kind")
        let plan = KitRender.plan(v, ctx)
        XCTAssertEqual(plan.refusals, [])
        var json = 0
        for p in plan.pieces {
            switch p.kind {
            case .block:
                // #922: the shell-path piece is the one block outside CLAUDE.md
                XCTAssertEqual(p.target, p.id == "path" ? KitRender.shellRCTarget : "claude:CLAUDE.md", p.id)
            case .seed:
                XCTAssertTrue(p.target.hasPrefix("kitconfig:"), p.id)
            case .json:
                json += 1
                XCTAssertEqual(p.target, "claude:settings.json", p.id)
                let path = p.path ?? []
                let allowed = (path.count == 2 && path[0] == "hooks" && ManagedConfigPlanner.hookEvents.contains(path[1]) && p.op == .append)
                    || (path == ["statusLine"] && p.op == .set)
                    || (path.count == 2 && path[0] == "permissions" && ["allow", "deny", "ask"].contains(path[1]) && p.op == .union)
                    || (path == ["permissions", "disableBypassPermissionsMode"] && p.op == .set && p.value == #""disable""#)
                    || (path.count == 2 && path[0] == "env" && ManagedConfigPlanner.envKeys.contains(path[1]) && p.op == .set)
                XCTAssertTrue(allowed, "\(p.id) writes \(path) with \(String(describing: p.op))")
                XCTAssertNil(ManagedConfigPlanner.jsonRule(path, p.op ?? .set, kit: true), p.id)
                let value = try JSONSerialization.jsonObject(with: Data((p.value ?? "").utf8), options: .fragmentsAllowed)
                switch path.first {
                case "hooks":
                    let group = try XCTUnwrap(value as? [String: Any], p.id)
                    XCTAssertTrue(Set(group.keys).isSubset(of: ["matcher", "hooks"]), "\(p.id): \(group.keys)")
                    for handler in try XCTUnwrap(group["hooks"] as? [[String: Any]], p.id) {
                        XCTAssertTrue(Set(handler.keys).isSubset(of: ["type", "command", "timeout"]), "\(p.id): \(handler.keys)")
                    }
                case "statusLine":
                    XCTAssertEqual(Set(try XCTUnwrap(value as? [String: Any], p.id).keys), ["type", "command"])
                case "env":
                    XCTAssertNotNil(value as? String, p.id)
                case "permissions" where path.last == "disableBypassPermissionsMode":
                    XCTAssertEqual(value as? String, "disable", p.id)
                default:
                    XCTAssertNotNil(value as? [String], p.id)
                }
            }
        }
        XCTAssertEqual(json, 11)
    }

    // MARK: (e) "What will change" (spec 4.3, errata A1)

    func testSummaryLines() throws {
        let lines = KitRender.summary(try validatedFixture(), ctx)
        XCTAssertEqual(lines, [
            "rules: a block at the bottom of CLAUDE.md imports /tmp/kits/calm agent/CLAUDE.md",
            "tools: commands calm-note in \(ctx.kitBin)",
            "guard: Claude Code runs hooks/guard.sh on PreToolUse (Bash) in every session, timeout 10 s",
            "hud: Claude Code runs statusline/hud.mjs with node as the status line; Remove puts your own status line back",
            "perms: permissions.allow in settings.json gains Bash(calm-note:*)",
            "perms: permissions.deny in settings.json gains Bash(rm -rf:*)",
            "config: copies notes.toml into \(ctx.kitConfig) when missing; never overwritten",
            "_local: \(ctx.kitConfig)/local.md is created for your own lines; Claude Code reads it last",
            "requires on PATH: node",
        ])
        XCTAssertFalse((lines + [KitRender.localTemplate]).contains { $0.lowercased().contains("override") })
    }

    /// round 2 F3: a kit that passed validation never yields a line break inside one summary
    /// entry, even with every printable ASCII punctuation in the matcher; one line per permission
    /// rule, so a rule holding ", " stays one entry.
    func testSummaryEntriesAreSingleLines() throws {
        let punct = #"!#$%&'()*+,-./:;<=>?@[]^_`{|}~ "#
        let kit = KitFixture.kit(replacing: #"matcher = "Bash""#, with: "matcher = \"" + punct + #"\"\\""#)
            .replacingOccurrences(of: #"allow = ["Bash(calm-note:*)"]"#, with: #"allow = ["Bash(a, b:*)", "Read(*)"]"#)
        let v = try validatedFixture(kit)
        XCTAssertEqual(v.kit.pieces[2].matcher, punct + #""\"#)
        let lines = KitRender.summary(v, ctx)
        for l in lines {
            XCTAssertFalse(l.unicodeScalars.contains { KitManifest.isControlScalar($0) }, l)
        }
        XCTAssertTrue(lines.contains("guard: Claude Code runs hooks/guard.sh on PreToolUse (\(punct)\"\\) in every session, timeout 10 s"), "\(lines)")
        XCTAssertTrue(lines.contains("perms: permissions.allow in settings.json gains Bash(a, b:*)"), "\(lines)")
        XCTAssertTrue(lines.contains("perms: permissions.allow in settings.json gains Read(*)"), "\(lines)")
    }

    // MARK: round trip (spec 4.12 item 3)

    /// The fixture kit's six kinds applied through the real ManagedConfig over a user's CLAUDE.md and
    /// settings.json, then removed: both files byte-identical to the start.
    func testRoundTripThroughManagedConfigIsByteIdentical() async throws {
        let env = makeMCEnv()
        let f = try makeKitDir(under: env.root)
        guard case .ok(let v) = try f.validate() else { return XCTFail("fixture refused") }
        let c = KitRenderContext.standard(extensionID: v.extensionID, slug: v.slug, kitDir: f.kit,
                                          home: env.root.appendingPathComponent("home"), configHome: env.config)
        let plan = KitRender.plan(v, c)
        XCTAssertEqual(plan.refusals, [])
        let userMD = "# My own rules\n\nBe kind.\n"
        let userSettings = """
        {
          "env": {
            "EXAMPLE_TOKEN": "dummy-value"
          },
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "my-own-guard" }
                ]
              }
            ]
          },
          "permissions": {
            "allow": ["Bash(ls:*)"]
          },
          "statusLine": { "type": "command", "command": "my-own-status" }
        }

        """
        try env.write(userMD, env.claudeMD)
        try env.write(userSettings, env.settings)
        let mdBefore = env.bytes(env.claudeMD), settingsBefore = env.bytes(env.settings)
        let owner = KitRender.owner(v, kitDir: f.kit)
        XCTAssertEqual(owner.id, "dev.example.kit.calm-agent")
        XCTAssertEqual(owner.kitSlug, "calm-agent")

        let applied = await env.mc.apply(plan.pieces, owner: owner)
        XCTAssertEqual(applied.status, .done, applied.message)
        let md = try XCTUnwrap(env.read(env.claudeMD))
        XCTAssertTrue(md.hasPrefix(userMD), md)
        XCTAssertTrue(md.contains("\n" + KitRender.importLine(c.kitDir + "/CLAUDE.md")! + "\n"), md)
        let doc = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: env.settings)) as? [String: Any])
        let pre = try XCTUnwrap((doc["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(pre.count, 2)
        let kitHook = try XCTUnwrap((pre.last?["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(kitHook["command"] as? String, KitRender.runnerLine(c, pieceID: "guard", name: "guard", target: c.kitDir + "/hooks/guard.sh"))
        XCTAssertEqual(kitHook["timeout"] as? Int, 10)
        XCTAssertEqual((doc["statusLine"] as? [String: Any])?["command"] as? String,
                       KitRender.runnerLine(c, pieceID: "hud", name: "hud", target: c.kitDir + "/statusline/hud.mjs", interpreter: "node"))
        let perms = try XCTUnwrap(doc["permissions"] as? [String: Any])
        XCTAssertEqual(perms["allow"] as? [String], ["Bash(ls:*)", "Bash(calm-note:*)"])
        XCTAssertEqual(perms["deny"] as? [String], ["Bash(rm -rf:*)"])
        XCTAssertEqual(Set(doc.keys), ["env", "hooks", "permissions", "statusLine"])
        let kitConfig = env.config.appendingPathComponent("calm-agent")
        XCTAssertEqual(env.read(kitConfig.appendingPathComponent("notes.toml")), "# your notes\n")
        XCTAssertEqual(env.read(kitConfig.appendingPathComponent("local.md")), KitRender.localTemplate)

        let removed = await env.mc.remove(owner: owner)
        XCTAssertEqual(removed.status, .done, removed.message)
        XCTAssertEqual(env.bytes(env.claudeMD), mdBefore)
        XCTAssertEqual(env.bytes(env.settings), settingsBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kitConfig.appendingPathComponent("notes.toml").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: kitConfig.appendingPathComponent("local.md").path))
        XCTAssertEqual(env.consent.seen.count, 2)
    }

    // MARK: #917 S1

    /// A substituted value is not scanned again: a kit dir whose path holds a placeholder stays literal.
    func testSubstitutedValueIsNotRescanned() {
        let c = KitRenderContext.standard(extensionID: "com.example.kit", slug: "calm-agent",
                                          kitDir: URL(fileURLWithPath: "/Users/example/{{home}}/kit"),
                                          home: URL(fileURLWithPath: "/Users/example"), configHome: URL(fileURLWithPath: "/Users/example/.config"))
        XCTAssertEqual(KitRender.substitute("{{kit_dir}}/x {{home}}", c), "/Users/example/{{home}}/kit/x /Users/example")
    }

    // MARK: #917 S2b partial install (G1, ruling E-13)

    /// The fixture plus needs (guard needs tools, hud needs guard) and a second claude-md piece "extra" without the line.
    private func neededFixture(line: UInt = #line) throws -> KitValidated {
        let f = try makeKitDir(label: "needs\(line)")
        try f.write("EXTRA.md", "# extra rules\n")
        let kit = KitFixture.kit(replacing: #"id      = "guard""#, with: "id      = \"guard\"\nneeds   = [\"tools\"]")
            .replacingOccurrences(of: #"id          = "hud""#, with: "id          = \"hud\"\nneeds       = [\"guard\"]")
            .replacingOccurrences(of: "\n[[contributes.kit.settings]]",
                                  with: "\n[[contributes.kit.pieces]]\nid     = \"extra\"\nkind   = \"claude-md\"\nsource = \"EXTRA.md\"\n\n[[contributes.kit.settings]]")
        let v = try f.validate(kit)
        guard case .ok(let k) = v else { XCTFail("\(v)", line: line); throw CancellationError() }
        XCTAssertEqual(k.kit.pieces.map(\.needs), [[], [], ["tools"], ["guard"], [], [], []], line: line)
        XCTAssertEqual(k.localPiece, "rules", line: line)
        return k
    }

    func testOffSwitchesDependentsOff() throws {
        let s = KitPieceSelection(try neededFixture())
        XCTAssertEqual(s.closure(off: ["tools"]), .closed(off: ["tools", "guard", "hud"], unknown: []))
        XCTAssertEqual(s.closure(off: ["guard"]), .closed(off: ["guard", "hud"], unknown: []))
        XCTAssertEqual(s.closure(off: ["hud"]), .closed(off: ["hud"], unknown: []))
        XCTAssertEqual(s.closure(off: ["extra", "perms"]), .closed(off: ["extra", "perms"], unknown: []))
        XCTAssertEqual(s.closure(off: []), .closed(off: [], unknown: []))
    }

    func testLocalPieceCannotGoOffWhileSiblingOn() throws {
        let v = try neededFixture()
        let s = KitPieceSelection(v)
        let refusal = KitRefusal(subject: "rules", reason: .localPieceStaysOn)
        XCTAssertEqual(s.closure(off: ["rules"]), .refused(refusal))
        XCTAssertEqual(s.closure(off: ["rules", "extra"]), .closed(off: ["rules", "extra"], unknown: []))
        let plan = KitRender.plan(v, ctx, off: ["rules"])
        XCTAssertEqual(plan.refusals, [refusal])
        XCTAssertEqual(plan.pieces, [])
        XCTAssertEqual(plan.shims, [])
        // with one claude-md piece the local piece may go off; then nothing imports local.md and it is not seeded
        let one = try validatedFixture()
        XCTAssertEqual(KitPieceSelection(one).closure(off: ["rules"]), .closed(off: ["rules"], unknown: []))
        XCTAssertFalse(KitRender.plan(one, ctx, off: ["rules"]).pieces.contains { $0.id == "rules" || $0.id == KitRender.localSeedID })
    }

    /// A saved off set can be stale: an id the kit does not have is reported and changes nothing.
    func testStaleOffIDChangesNothing() throws {
        let v = try neededFixture()
        XCTAssertEqual(KitPieceSelection(v).closure(off: ["gone", "-x"]), .closed(off: [], unknown: ["gone", "-x"]))
        XCTAssertEqual(KitPieceSelection(v).closure(off: ["gone", "hud"]), .closed(off: ["hud"], unknown: ["gone"]))
        XCTAssertEqual(KitRender.plan(v, ctx, off: ["gone"], offTools: ["gone": ["calm-note"], "tools": ["gone"]]), KitRender.plan(v, ctx))
        XCTAssertEqual(KitRender.summary(v, ctx, off: ["gone"]), KitRender.summary(v, ctx))
    }

    func testPlanWithEmptyOffIsToday() throws {
        for v in [try validatedFixture(), try neededFixture()] {
            XCTAssertEqual(KitRender.plan(v, ctx), KitRender.plan(v, ctx, off: [], offTools: [:]))
            XCTAssertEqual(KitRender.summary(v, ctx), KitRender.summary(v, ctx, off: []))
        }
        XCTAssertEqual(KitRender.plan(try validatedFixture(), ctx, off: []).pieces.map(\.id),
                       ["config.notes.toml", KitRender.localSeedID, "rules", "guard", "hud", "perms.allow", "perms.deny"])
    }

    func testOffPieceAndOffToolAreAbsentFromPlan() throws {
        let v = try validatedFixture()
        let full = KitRender.plan(v, ctx)
        // an off tool of an on piece: no shim, nothing else changes
        let noTool = KitRender.plan(v, ctx, offTools: ["tools": ["calm-note"]])
        XCTAssertEqual(noTool.shims, [])
        XCTAssertEqual(noTool.pieces, full.pieces)
        XCTAssertEqual(noTool.refusals, [])
        // off pieces of every kind: no piece id, shim, seed or import line of theirs anywhere
        let plan = KitRender.plan(v, ctx, off: ["rules", "tools", "guard", "hud", "perms", "config"])
        XCTAssertEqual(plan, KitPlan())
        let some = KitRender.plan(v, ctx, off: ["config", "perms", "guard"])
        XCTAssertEqual(some.pieces.map(\.id), [KitRender.localSeedID, "rules", "hud"])
        XCTAssertEqual(some.shims.map(\.name), ["calm-note"])
        let text = String(describing: some)
        for gone in ["notes.toml", "perms", "Bash(", "hooks/guard.sh", "PreToolUse"] { XCTAssertFalse(text.contains(gone), gone) }
        let noRules = KitRender.plan(v, ctx, off: ["rules"])
        XCTAssertFalse(String(describing: noRules).contains("CLAUDE.md"))
        XCTAssertEqual(noRules.pieces.map(\.id), ["config.notes.toml", "guard", "hud", "perms.allow", "perms.deny"])
    }

    /// plan takes the closure itself: a caller passing only "tools" never gets guard or hud wired.
    func testUnclosedOffSetNeverWiresADependent() throws {
        let v = try neededFixture()
        let plan = KitRender.plan(v, ctx, off: ["tools"])
        XCTAssertEqual(plan.pieces.map(\.id), ["config.notes.toml", KitRender.localSeedID, "rules", "perms.allow", "perms.deny", "extra"])
        XCTAssertEqual(plan.shims, [])
        XCTAssertEqual(plan.refusals, [])
    }

    func testSummaryNamesOffPieces() throws {
        let v = try neededFixture()
        let lines = KitRender.summary(v, ctx, off: ["tools"])
        XCTAssertEqual(lines.filter { $0.hasSuffix(" (off)") }, [
            "tools: commands calm-note in \(ctx.kitBin) (off)",
            "guard: Claude Code runs hooks/guard.sh on PreToolUse (Bash) in every session, timeout 10 s (off)",
            "hud: Claude Code runs statusline/hud.mjs with node as the status line; Remove puts your own status line back (off)",
        ])
        XCTAssertEqual(lines.count, KitRender.summary(v, ctx).count)
        XCTAssertEqual(KitRender.summary(v, ctx, off: ["rules"]).first, "rules: " + KitReason.localPieceStaysOn.rawValue)
    }

    /// #917 S2c: a refused selection prints the refusal only; a tool that is off is marked inside the tools line;
    /// the seed sentence names the carrier when a sibling claude-md piece is on.
    func testSummaryRefusalOffToolAndCarrierSentence() throws {
        let v = try neededFixture()
        XCTAssertEqual(KitRender.summary(v, ctx, off: ["rules"]), ["rules: the piece that imports local.md stays on while another claude-md piece is on"])
        XCTAssertEqual(KitRender.summary(v, ctx).last { $0.hasPrefix("_local:") },
                       "_local: \(ctx.kitConfig)/local.md is created for your own lines; Claude Code reads it after rules's lines")
        XCTAssertEqual(KitRender.summary(v, ctx, off: ["extra"]).last { $0.hasPrefix("_local:") },
                       "_local: \(ctx.kitConfig)/local.md is created for your own lines; Claude Code reads it last")
        let f = try makeKitDir()
        try f.write("tools/calm-two", "#!/bin/sh\necho two\n", mode: 0o755)
        guard case .ok(let two) = try f.validate() else { return XCTFail("refused") }
        let off = ["tools": Set(["calm-two"])]
        XCTAssertEqual(KitRender.plan(two, ctx, offTools: off).shims.map(\.name), ["calm-note"])
        let lines = KitRender.summary(two, ctx, offTools: off)
        XCTAssertTrue(lines.contains("tools: commands calm-note, calm-two (off) in \(ctx.kitBin)"), "\(lines)")
        XCTAssertEqual(lines.count, KitRender.summary(two, ctx).count)
        XCTAssertTrue(KitRender.summary(two, ctx).contains("tools: commands calm-note, calm-two in \(ctx.kitBin)"))
        // a piece that is off as a whole keeps the whole-line mark
        XCTAssertTrue(KitRender.summary(two, ctx, off: ["tools"], offTools: off).contains("tools: commands calm-note, calm-two (off) in \(ctx.kitBin) (off)"))
    }
}
