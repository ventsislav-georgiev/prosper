import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class CallerHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { session == "api" }
}

/// #2834: the web.* commands over a real control socket whose caller goes away, and the test server that closes too.
@MainActor final class WebCallerTests: WebBlockTestCase {
    private nonisolated static func dial(_ path: String, _ line: Data) -> Int32? {
        guard let fd = ControlServer.connect(path) else { return nil }
        ControlServer.writeAll(fd, line)
        shutdown(fd, SHUT_WR)
        return fd
    }

    private func line(_ command: String, _ args: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"]) + Data("\n".utf8)
    }

    private func send(_ path: String, _ command: String, _ args: [String: Any] = [:]) async throws -> [String: ControlJSON] {
        let line = try line(command, args)
        let reply = await Task.detached { () -> ControlReply? in
            guard let fd = ControlServer.connect(path) else { return nil }
            defer { Darwin.close(fd) }
            return try? JSONDecoder().decode(ControlReply.self, from: ControlCLI.exchange(fd, line))
        }.value
        guard case .object(let result)? = reply?.result else {
            XCTFail("\(command): \(reply?.error ?? "no reply")")
            return [:]
        }
        return result
    }

    func testNoLetterArrivesAfterTheCallerWent() async throws {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy), host = CallerHost()
        site.page("/page", "<!doctype html><meta charset=utf-8><title>form</title><textarea id=ta aria-label=Notes style='width:300px;height:200px'></textarea>")
        let commands = WebBlockCommands(blocks: b, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        r.finds("api")   // #3046: the caller is this test, which runs in no session
        XCTAssertEqual(r.commands.values.filter(\.endsWithCaller).map(\.name).sorted(), ["web.choose", "web.click", "web.close", "web.console", "web.list", "web.open", "web.picked", "web.point", "web.reload", "web.screenshot", "web.sign_in", "web.snapshot", "web.steps", "web.type", "web.wait"])
        let server = ControlServer(path: tempDir("webcall").appendingPathComponent("c.sock").path, registry: r), path = server.path
        XCTAssertTrue(server.start())
        addTeardownBlock { @MainActor in
            server.stop()
            b.closeAll()
            withExtendedLifetime(host) {}
        }

        let opened = try await send(path, "web.open", ["url": local.url("/page")])
        XCTAssertEqual(opened["state"], .string("loaded"), "\(opened)")
        guard case .string(let id)? = opened["block"] else { return XCTFail("no block in \(opened)") }
        let owner = try XCTUnwrap(commands.owners[id]), view = try XCTUnwrap(b.view(for: owner.id) as? WebBlockView)
        // Never ordered in, never key. No event monitor is installed and the person's mouse is not read.
        let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
        view.input.now = { ContinuousClock.now + .seconds(60) }

        let seen = try await send(path, "web.snapshot", ["block": id])
        guard case .array(let nodes)? = seen["nodes"] else { return XCTFail("\(seen)") }
        let refs = nodes.compactMap { node -> String? in
            guard case .object(let o) = node, o["label"] == .string("Notes"), case .string(let ref)? = o["ref"] else { return nil }
            return ref
        }
        let ref = try XCTUnwrap(refs.first)

        let text = try line("web.type", ["block": id, "ref": ref, "text": String(repeating: "c", count: 600), "keys": true])
        let caller = await Task.detached { Self.dial(path, text) }.value
        let fd = try XCTUnwrap(caller)
        let some = await until { (Int(await self.js(view, "ta.value.length")) ?? 0) >= 5 }
        XCTAssertTrue(some, "letters arrive")
        Darwin.close(fd)
        let over = await until { owner.running == nil }
        XCTAssertTrue(over, "the block is free")
        let sent = await js(view, "ta.value.length")
        print("#2834 \(sent) of 600 letters when the caller had gone")
        XCTAssertLessThan(Int(sent) ?? 600, 600)
        await settle()
        let later = await js(view, "ta.value.length")
        XCTAssertEqual(later, sent, "a letter came after the caller had gone")

        let next = try await send(path, "web.type", ["block": id, "ref": ref, "text": "", "replace": true])
        XCTAssertEqual(next["done"], .bool(true), "\(next)")
        let empty = await until(.seconds(5)) { await self.js(view, "ta.value.length") == "0" }
        XCTAssertTrue(empty, "the block took the next command")
    }

    /// #2844, from QA: the caller leaves while the button is down. The button gets no click (the page around it does: the release is beside it) and nothing stays pressed.
    func testNoClickAfterTheCallerWentWithTheButtonDown() async throws {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy), host = CallerHost()
        site.page("/page", """
        <!doctype html><meta charset=utf-8><title>form</title><button id=b aria-label=Greet style="width:200px;height:60px">x</button>
        <script>var L=[];for(const t of ['mousedown','mouseup','click'])addEventListener(t,e=>L.push(t+'@'+(e.target.id||'page')),true)</script>
        """)
        let commands = WebBlockCommands(blocks: b, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        r.finds("api")   // #3046: the caller is this test, which runs in no session
        let server = ControlServer(path: tempDir("webcall").appendingPathComponent("c.sock").path, registry: r), path = server.path
        XCTAssertTrue(server.start())
        addTeardownBlock { @MainActor in
            server.stop()
            b.closeAll()
            withExtendedLifetime(host) {}
        }
        let opened = try await send(path, "web.open", ["url": local.url("/page")])
        guard case .string(let id)? = opened["block"] else { return XCTFail("no block in \(opened)") }
        let owner = try XCTUnwrap(commands.owners[id]), view = try XCTUnwrap(b.view(for: owner.id) as? WebBlockView)
        let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
        view.input.now = { ContinuousClock.now + .seconds(60) }
        func ref() async throws -> String {
            guard case .array(let nodes)? = try await send(path, "web.snapshot", ["block": id])["nodes"] else { return "none" }
            return nodes.compactMap { node -> String? in
                guard case .object(let o) = node, o["label"] == .string("Greet"), case .string(let ref)? = o["ref"] else { return nil }
                return ref
            }.first ?? "none"
        }

        let click = try line("web.click", ["block": id, "ref": await ref()]), usual = view.input.pause
        let caller = WebBox<Int32?>(nil), left = WebBox(false)
        view.input.pause = { time in
            if view.input.pressed, !left.value {
                while caller.value == nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                guard let fd = caller.value ?? nil else { return }
                left.value = true
                Darwin.close(fd)
                // The server sees the closed socket on another thread.
                let end = ContinuousClock.now + .seconds(5)
                while !Task.isCancelled, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
            }
            await usual(time)
        }
        caller.value = await Task.detached { Self.dial(path, click) }.value
        _ = try XCTUnwrap(caller.value)
        let over = await until { left.value && owner.running == nil }
        XCTAssertTrue(over, "the caller left while the button was down, and the block is free")
        XCTAssertFalse(view.input.pressed, "nothing stays pressed")
        await settle()
        let seen = await js(view, "L.join()")
        XCTAssertTrue(seen.hasPrefix("mousedown@b"), seen)
        XCTAssertFalse(seen.contains("click@b"), seen)

        view.input.pause = usual
        _ = await js(view, "(L=[],1)")
        let next = try await send(path, "web.click", ["block": id, "ref": await ref()])
        XCTAssertEqual(next["done"], .bool(true), "\(next)")
        let whole = await until(.seconds(5)) { await self.js(view, "L.join()") == "mousedown@b,mouseup@b,click@b" }
        XCTAssertTrue(whole, "the next click works")
    }

    /// The caller closes its side with no byte, half a head and half a body sent: the test server closes its own then.
    func testTheTestServerClosesAConnectionThatEndsEarly() async throws {
        let port = try server().port
        for text in ["", "GET / HTTP/1.1\r\nHost", "POST / HTTP/1.1\r\nContent-Length: 9\r\n\r\nhalf"] {
            let closed = await Task.detached { () -> Bool in
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                defer { Darwin.close(fd) }
                var a = sockaddr_in()
                a.sin_family = sa_family_t(AF_INET)
                a.sin_port = port.bigEndian
                a.sin_addr.s_addr = inet_addr("127.0.0.1")
                let there = withUnsafePointer(to: &a) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                guard ControlServer.configure(fd), there == 0, ControlServer.writeAll(fd, Data(text.utf8)) else { return false }
                shutdown(fd, SHUT_WR)
                ControlServer.setTimeout(fd, SO_RCVTIMEO, 5)
                var byte: UInt8 = 0
                let n = read(fd, &byte, 1)
                return n == 0 || n < 0 && errno == ECONNRESET
            }.value
            XCTAssertTrue(closed, "still open after \"\(text)\"")
        }
    }
}
