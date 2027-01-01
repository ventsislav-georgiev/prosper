import Foundation
import XCTest
@testable import ProsperExtensions
import ProsperEngineKernel

/// #2746 (OQ-257, plan #2745 phase 1): the engine's working services. Prefs go to a scratch suite, host.http to a
/// URLProtocol stub (no request leaves the process), the listing to a tempDir(). Nothing reads the real home.
final class EngineExtensionHostServicesTests: XCTestCase {

    override func tearDown() {
        HTTPStub.reset()
        super.tearDown()
    }

    private func services(_ store: UserDefaults? = nil) -> EngineExtensionHostServices {
        EngineExtensionHostServices(defaults: store ?? scratchDefaults("enginehost"), urlProtocols: [HTTPStub.self])
    }

    // MARK: prefs

    /// A dotted key under a dotted id round-trips and lands on the escaped name (#1542), and a prefix id never
    /// reads it.
    func testPrefsRoundTripWithADottedKeyAndADottedID() {
        let store = scratchDefaults("enginehost")
        let s = services(store)
        s.prefSet(extensionID: "com.example", key: "x.foo", value: "short")
        s.prefSet(extensionID: "com.example.x", key: "foo", value: "long")
        XCTAssertEqual(s.prefGet(extensionID: "com.example", key: "x.foo"), "short")
        XCTAssertEqual(s.prefGet(extensionID: "com.example.x", key: "foo"), "long")
        XCTAssertEqual(store.string(forKey: "ext.com.example.x%2Efoo"), "short")
        XCTAssertEqual(store.string(forKey: "ext.com.example.x.foo"), "long")
        XCTAssertTrue(s.prefGet(extensionID: "com.example", key: "unset") == nil)
    }

    /// A forwarding host that writes no pref call reaches its base's store through both forwards.
    func testAForwardingHostReachesItsBasePrefs() {
        let store = scratchDefaults("enginehost")
        let host = ForwardingOnly(base: services(store))
        host.prefSet(extensionID: "com.example", key: "k", value: "v")
        XCTAssertEqual(store.string(forKey: "ext.com.example.k"), "v", "prefSet reached the base")
        XCTAssertEqual(host.prefGet(extensionID: "com.example", key: "k"), "v", "prefGet reached the base")
    }

    // MARK: http

    func testHTTPRefusesFileAndFTPWithNoRequest() async {
        let s = services()
        for url in ["file:///Users/example/notes.txt", "ftp://example.com/a", "FILE:///etc/hosts", "not a url"] {
            let r = await s.httpRequest(method: "GET", url: url, headers: [:], body: nil, timeout: 5)
            XCTAssertTrue(r == nil, "\(url) was not refused")
        }
        XCTAssertEqual(HTTPStub.requests.count, 0, "a refused scheme made a request")
    }

    func testHTTPAnswersThroughTheStubWithMethodHeadersAndStatus() async {
        HTTPStub.respond(status: 201, body: Data("ok".utf8))
        let r = await services().httpRequest(method: "post", url: "https://example.com/x", headers: ["X-A": "1"],
                                              body: "hi", timeout: 5)
        XCTAssertEqual(r?.status, 201)
        XCTAssertEqual(r?.body, "ok")
        XCTAssertEqual(HTTPStub.requests.last?.httpMethod, "POST")
        XCTAssertEqual(HTTPStub.requests.last?.value(forHTTPHeaderField: "X-A"), "1")
    }

    /// The timeout is clamped to 30 s; none (0 or less) is 15 s; a short one is kept.
    func testHTTPClampsTheTimeout() async {
        let s = services()
        HTTPStub.respond(status: 200, body: Data())
        _ = await s.httpRequest(method: "GET", url: "http://example.com/a", headers: [:], body: nil, timeout: 120)
        XCTAssertEqual(HTTPStub.requests.last?.timeoutInterval, 30)
        _ = await s.httpRequest(method: "GET", url: "http://example.com/b", headers: [:], body: nil, timeout: 0)
        XCTAssertEqual(HTTPStub.requests.last?.timeoutInterval, 15)
        _ = await s.httpRequest(method: "GET", url: "http://example.com/c", headers: [:], body: nil, timeout: 4)
        XCTAssertEqual(HTTPStub.requests.last?.timeoutInterval, 4)
        XCTAssertEqual(HTTPStub.requests.count, 3)
    }

    /// A body over 5 MiB is cut to 5 MiB.
    func testHTTPCapsTheBodyAtFiveMiB() async {
        HTTPStub.respond(status: 200, body: Data(repeating: UInt8(ascii: "a"), count: 5 * 1024 * 1024 + 4096))
        let r = await services().httpRequest(method: "GET", url: "https://example.com/big", headers: [:], body: nil,
                                              timeout: 5)
        XCTAssertEqual(r?.body.utf8.count, 5 * 1024 * 1024)
    }

    // MARK: the rest

    func testListDirectoriesSkipsHiddenAndFilesAndSorts() throws {
        let dir = tempDir()
        let fm = FileManager.default
        for name in ["zeta", "alpha", ".hidden", "mid"] {
            try fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: dir.appendingPathComponent("file.txt"))
        XCTAssertEqual(services().listDirectories(dir.path), ["alpha", "mid", "zeta"])
        XCTAssertEqual(services().listDirectories(dir.appendingPathComponent("missing").path), [])
        XCTAssertEqual(services().listDirectories(""), [])
    }

    func testEpochIsNow() {
        XCTAssertEqual(services().currentEpochSeconds(), Date().timeIntervalSince1970, accuracy: 1)
    }

    func testAddressesAreAJSONArrayEndingInTheHostname() throws {
        let json = services().networkAddressesJSON()
        let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: String]])
        if !ProcessInfo.processInfo.hostName.isEmpty { XCTAssertEqual(rows.last?["kind"], "hostname") }
        XCTAssertTrue(rows.allSatisfy { ["tailscale", "lan", "hostname"].contains($0["kind"] ?? "") })
    }

    /// The not-yet-working requirements answer inert: nothing ran, nothing read.
    func testTheOtherRequirementsAreInert() async {
        let s = services()
        XCTAssertTrue(s.clipboardRead() == nil)
        XCTAssertEqual(s.clipboardHistory(limit: 5), [])
        let llm = await s.llmComplete("x")
        XCTAssertEqual(llm, "")
        XCTAssertTrue(s.focusedWindowFrame() == nil)
    }

    // MARK: shell and process control (#2747)

    /// zsh -c under a ZDOTDIR and HOME this test made (ZshTestEnvironment.swift), never the real dotfiles, never a
    /// login shell; the seam is cleared before the row returns.
    private func withScratchShell(_ body: () async throws -> Void) async throws {
        let (_, env) = try zshTestEnvironment()
        ShellRunner.testEnvironment = env
        defer { ShellRunner.testEnvironment = nil }
        XCTAssertEqual(ShellRunner.shellFlag, "-c", "never a login shell under XCTest")
        try await body()
    }

    /// QA q1855: the default reports how the command ended (exit 3 here), not "nothing ran"; shellRun is the
    /// capped run's text, and both read the scratch .zshenv, so the run was the test's own zsh.
    func testShellRunCappedReportsTheRealExitUnderTheScratchEnvironment() async throws {
        try await withScratchShell {
            let s = services()
            let r = await s.shellRunCapped("exit 3")
            XCTAssertTrue(r.exit == .exit(3), "exit \(String(describing: r.exit))")
            XCTAssertEqual(r.text, "")
            XCTAssertFalse(r.truncated)
            let text = await s.shellRun("echo $PROSPER_TEST_ZSHENV")
            XCTAssertEqual(text, "test-zshenv", "shellRun is the scratch zsh's output")
            let host = ForwardingOnly(base: s)
            let fwd = await host.shellRunCapped("exit 4")
            XCTAssertTrue(fwd.exit == .exit(4), "a forwarding host reaches the base's shell")
        }
    }

    /// The host cap (64 MiB), not Launcher's 1 MiB `> cmd` cap: 2 MiB comes back whole and untruncated.
    func testShellRunCappedKeepsTheHostCap() async throws {
        try await withScratchShell {
            let r = await services().shellRunCapped("/usr/bin/head -c 2097152 /dev/zero | /usr/bin/tr '\\0' a")
            XCTAssertEqual(r.text.utf8.count, 2_097_152)
            XCTAssertFalse(r.truncated, "2 MiB is under the host cap")
            XCTAssertTrue(r.exit == .exit(0))
        }
    }

    /// The default refuses pid 1 and this process (KillProcessSupport's rules), and a forwarding host gets the same
    /// answer. Only pid 1 goes to the signal call, which refuses it before any signal (no real process is stopped).
    func testProcessRefusalRefusesPidOneAndThisProcess() {
        let s = services()
        XCTAssertEqual(s.processKillRefusal(pid: 1), "system pid")
        XCTAssertEqual(s.processKillRefusal(pid: getpid()), "that's Prosper")
        XCTAssertEqual(s.processKill(pid: 1, force: false), "system pid", "the signal call re-checks the rules")
        XCTAssertEqual(ForwardingOnly(base: s).processKillRefusal(pid: getpid()), "that's Prosper")
    }

    // MARK: the forwarding guard

    /// Every ExtensionHostServices requirement has a forward in ExtensionHostServicesForwarding, by name and labels,
    /// and the forwarding file forwards nothing that is not a requirement.
    func testEveryRequirementHasAForward() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperExtensions")
        let api = try String(contentsOf: app.appendingPathComponent("ExtensionHostAPI.swift"), encoding: .utf8)
        let fwd = try String(contentsOf: app.appendingPathComponent("ExtensionHostServicesForwarding.swift"), encoding: .utf8)
        let protocolBody = try XCTUnwrap(Self.block(after: "public protocol ExtensionHostServices:", in: api))
        let forwardBody = try XCTUnwrap(Self.block(after: "extension ExtensionHostServicesForwarding {", in: fwd))
        let required = Self.members(protocolBody), forwarded = Self.members(forwardBody)
        XCTAssertTrue(required.count > 100, "the guard read the protocol (\(required.count))")
        XCTAssertEqual(required.subtracting(forwarded).sorted(), [], "a requirement has no forward")
        XCTAssertEqual(forwarded.subtracting(required).sorted(), [], "a forward names no requirement")
        let lines = forwardBody.split(separator: "\n").filter { $0.contains("public func") || $0.contains("public var") }   // #2760: public
        XCTAssertEqual(lines.count, forwarded.count, "every forward is public (#2760), one line each")
        XCTAssertEqual(lines.filter { !$0.contains("base.") }, [], "a forward does not go to base")
    }

    /// #2760 (OQ-257): every ExtensionHostServices requirement also has a protocol default, public, in the protocol's
    /// own extensions, so a requirement added in a minor release never breaks a host type that conforms directly.
    func testEveryRequirementHasAProtocolDefault() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperExtensions")
        let api = try String(contentsOf: app.appendingPathComponent("ExtensionHostAPI.swift"), encoding: .utf8)
        let protocolBody = try XCTUnwrap(Self.block(after: "public protocol ExtensionHostServices:", in: api))
        var defaults: Set<String> = [], blocks = 0, rest = api[...]
        while let r = rest.range(of: "\nextension ExtensionHostServices {") {
            let body = try XCTUnwrap(Self.block(after: "extension ExtensionHostServices {", in: String(rest[r.lowerBound...])))
            defaults.formUnion(Self.members(body))
            blocks += 1
            let privateLines = body.split(separator: "\n").filter { $0.contains("package func") || $0.contains("package var") }
            XCTAssertEqual(privateLines, [], "a protocol default is public (#2760)")
            rest = rest[r.upperBound...]
        }
        let required = Self.members(protocolBody)
        XCTAssertTrue(blocks >= 2 && required.count > 100, "the guard read the protocol and its defaults (\(blocks), \(required.count))")
        XCTAssertEqual(required.subtracting(defaults).sorted(), [], "a requirement has no protocol default")
        XCTAssertEqual(defaults.subtracting(required).sorted(), [], "a protocol default names no requirement")
    }

    /// #2760: the twelve defaults OQ-257 added are inert (a fake that conforms directly gets no working clipboard,
    /// network, shell or notification), and the wall clock reads now.
    func testTheTwelveNewDefaultsAreInert() async {
        let s = DefaultsOnly()
        XCTAssertTrue(s.clipboardRead() == nil)
        s.clipboardWrite("x")
        XCTAssertEqual(s.clipboardHistory(limit: 5), [])
        XCTAssertEqual(s.currentEpochSeconds(), Date().timeIntervalSince1970, accuracy: 60)
        XCTAssertTrue(s.focusedWindowFrame() == nil)
        XCTAssertFalse(s.setFocusedWindowFrame(x: 0, y: 0, width: 1, height: 1))
        let http = await s.httpRequest(method: "GET", url: "https://example.com", headers: [:], body: nil, timeout: 1)
        XCTAssertTrue(http == nil, "no network by default")
        XCTAssertEqual(s.listDirectories("/"), [])
        s.notify(title: "t", body: "b")
        XCTAssertTrue(s.prefGet(extensionID: "com.example.a", key: "k") == nil)
        s.prefSet(extensionID: "com.example.a", key: "k", value: "v")
        XCTAssertTrue(s.prefGet(extensionID: "com.example.a", key: "k") == nil, "prefSet keeps nothing")
        let shell = await s.shellRun("echo hi")
        XCTAssertEqual(shell, "", "no shell by default")
    }

    /// The text of the brace block that follows `marker` (comments out first).
    static func block(after marker: String, in text: String) -> String? {
        let code = text.replacing(#///[^\n]*/#, with: "")
        guard let start = code.range(of: marker), let open = code[start.lowerBound...].firstIndex(of: "{") else { return nil }
        var depth = 0, i = open
        while i < code.endIndex {
            if code[i] == "{" { depth += 1 } else if code[i] == "}" { depth -= 1; if depth == 0 { return String(code[open...i]) } }
            i = code.index(after: i)
        }
        return nil
    }

    /// "name(label:label:)" for each func and "name" for each var, at the block's top level.
    static func members(_ body: String) -> Set<String> {
        var out: Set<String> = []
        for m in body.matches(of: /\bvar\s+(\w+)\s*:/.wordBoundaryKind(.simple)) { out.insert(String(m.1)) }
        var rest = body[...]
        while let r = rest.firstMatch(of: /\bfunc\s+(\w+)\s*\(/.wordBoundaryKind(.simple)) {
            var depth = 1, i = r.range.upperBound, params = ""
            while i < rest.endIndex, depth > 0 {
                let c = rest[i]
                if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
                if depth > 0 { params.append(depth == 1 && c == "," ? "\u{1}" : c) }
                i = rest.index(after: i)
            }
            let labels = params.split(separator: "\u{1}").compactMap { p -> String? in
                guard let colon = p.firstIndex(of: ":") else { return nil }
                return p[..<colon].split(whereSeparator: \.isWhitespace).first.map(String.init)
            }
            out.insert("\(r.1)(\(labels.map { "\($0):" }.joined()))")
            rest = rest[i...]
        }
        return out
    }
}

/// #2760: a type that conforms directly and writes nothing: every requirement is a protocol default.
private final class DefaultsOnly: ExtensionHostServices, @unchecked Sendable {}

/// A host that writes nothing of its own.
private final class ForwardingOnly: ExtensionHostServicesForwarding, @unchecked Sendable {
    let base: any ExtensionHostServices
    init(base: any ExtensionHostServices) { self.base = base }
}

/// Answers every request in-process and records it. Lock-guarded: URLSession calls it on its own queue.
final class HTTPStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requests: [URLRequest] = []
    nonisolated(unsafe) private static var _reply: (Int, Data) = (200, Data())

    static var requests: [URLRequest] { lock.withLock { _requests } }
    static func respond(status: Int, body: Data) { lock.withLock { _reply = (status, body) } }
    static func reset() { lock.withLock { _requests = []; _reply = (200, Data()) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body) = Self.lock.withLock { Self._requests.append(request); return Self._reply }
        let url = request.url ?? URL(string: "https://example.com")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
