import AppKit
import ProsperClipboard
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

@MainActor
private func answerView(_ window: NSWindow) async throws -> TextViewerTextView {
    await ServiceStage.settle(window)
    return try XCTUnwrap(ProcessFilesPageTests.views(TextViewerTextView.self, in: window.contentView).first)
}

/// #3184: the Whois window over the real `NetWhois`, with the clock, the resolver and the connections of `ProcessPingStage`. Nothing
/// is sent, nothing is looked up, no window is shown.
@MainActor
final class ProcessWhoisWindowTests: XCTestCase {
    private typealias Stage = ProcessPingStage
    private static let first = "% IANA\n\nrefer:        whois.example.net\n", second = "Domain Name: EXAMPLE.COM\nRegistrar: Example Registrar\n"
    private func stage() async throws -> Stage { try await pingStage(self, tempDir("3184")) }
    private func key(_ letter: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
    }

    // MARK: what it says

    func testAnAnswerAfterAReferral() async throws {
        let r = try await stage(), (model, window) = try r.whois()
        XCTAssertEqual(model.status, "Connecting to whois.iana.org\u{2026}")
        XCTAssertFalse(model.canRefresh)
        r.say(Self.first)
        XCTAssertEqual(r.net.talks.first?.sent, [Array("example.com\r\n".utf8)], "what was typed, and nothing else")
        XCTAssertEqual(model.status, "whois.iana.org referred the request to whois.example.net. Connecting\u{2026}")
        XCTAssertEqual(model.text, Self.first)
        r.say(Self.second)
        XCTAssertEqual(model.state, .done)
        XCTAssertEqual(model.status, "Complete. whois.iana.org referred the request to whois.example.net.")
        XCTAssertEqual(model.text, Self.second + "\n\nOriginal request to whois.iana.org:\n\n" + Self.first)
        let view = try await answerView(window)
        XCTAssertEqual(view.string, model.text)
        XCTAssertEqual(r.net.servers, ["whois.iana.org", "whois.example.net"])
        XCTAssertTrue(r.net.asked.isEmpty, "the name itself is not looked up")
        XCTAssertTrue(r.net.talks.count == 2 && r.net.talks.allSatisfy { $0.closes >= 1 })
        XCTAssertTrue(model.canRefresh && model.instead == nil)

        let (one, _) = try r.whois("192.0.2.10")
        r.say("NetName: TEST-NET-1\n")
        XCTAssertEqual(one.status, "Complete. whois.iana.org answered.")
        XCTAssertEqual(r.net.talks.last?.sent, [Array("192.0.2.10\r\n".utf8)])
    }

    /// A start that fails, and what goes wrong later.
    func testFailuresAreToldAndTriedAgain() async throws {
        let r = try await stage()
        r.net.serverAnswer = { _ in .failure(.noNetwork) }
        let (model, _) = try r.whois()
        XCTAssertEqual(model.status, "It has ended at whois.iana.org. This Mac is not connected to a network.")
        XCTAssertEqual(model.instead, "There is no answer to show.")
        XCTAssertTrue(r.net.talks.isEmpty)
        // The server that is named has a private address.
        r.net.serverAnswer = { $0 == NetWhois.firstServer ? .success([Stage.ip("203.0.113.43")]) : .success([Stage.ip("10.0.0.1")]) }
        model.refresh()
        XCTAssertTrue(model.instead == nil)
        r.advance()
        r.say(Self.first)
        XCTAssertEqual(model.status, "It has ended at whois.example.net. This server is not on the public internet, so it was not asked.")
        XCTAssertEqual(model.text, Self.first, "the first answer stays")
        XCTAssertTrue(model.instead == nil && r.net.talks.count == 1)
        // It breaks off in the middle.
        model.refresh()
        r.advance()
        XCTAssertEqual(model.text, "")
        r.say("half of", end: .failed("reset"))
        XCTAssertEqual(model.status, "It has ended at whois.iana.org. The connection broke off before the end of the answer.")
        XCTAssertTrue(model.text.hasPrefix("half of"))
        // Nobody answers.
        model.refresh()
        r.advance(60)
        XCTAssertEqual(model.status, "It has ended at whois.iana.org. Connecting took too long.")
        XCTAssertTrue(r.net.talks.allSatisfy { $0.closes >= 1 })
    }

    func testRefresh() async throws {
        let r = try await stage(), (model, window) = try r.whois()
        model.refresh()
        r.advance()
        XCTAssertEqual(r.net.talks.count, 1, "not while it asks")
        r.say(Self.second)
        window.onRefresh?()
        XCTAssertEqual(model.text, "", "at once")
        XCTAssertEqual(model.status, "Connecting to whois.iana.org\u{2026}")
        window.onRefresh?()
        r.advance()
        XCTAssertEqual(r.net.talks.count, 2, "twice fast is once")
        r.say("another answer\n")
        XCTAssertEqual(model.text, "another answer\n")
    }

    // MARK: what is refused

    func testWhatPublicServersAreNotAskedAbout() async throws {
        func why(_ text: String) throws -> String? { try NetTarget.parse(text).get().whoisRefusal }
        for text in ["192.168.1.1", "10.0.0.1", "127.0.0.1", "::1", "fe80::1", "fd00::1", "100.64.0.1", "::ffff:10.0.0.1"] { XCTAssertEqual(try why(text), "\(text) is not a public address") }
        for text in ["printer", "com", "mac.local", "MAC.Local.", "a.localhost", "db.internal", "nas.lan", "nas.home", "nas.home.arpa", "a.b.corp", "x.intranet", "x.test", "x.example", "x.invalid", "x.onion", "nas.localdomain", "x.private",
                     "1.0.0.10.in-addr.arpa", "10.in-addr.arpa", "168.192.in-addr.arpa", "31.172.in-addr.arpa", "b._dns-sd._udp.0.1.168.192.in-addr.arpa", "1.0.0.127.in-addr.arpa", "d.f.ip6.arpa", "0.0.8.e.f.ip6.arpa"] {
            XCTAssertEqual(try why(text)?.hasSuffix(" is not a name of the public internet"), true, text)
        }
        for text in ["example.com", "local.example.com", "home.example.org", "mylan.net", "notlocal.net", "8.8.8.8.in-addr.arpa", "in-addr.arpa", "192.in-addr.arpa", "172.in-addr.arpa", "32.172.in-addr.arpa", "0-25.8.8.in-addr.arpa", "ip6.arpa", "1.0.0.2.ip6.arpa", "7.4.6.0.6.2.ip6.arpa", "10.in-addr.example.com", "8.8.8.8", "2001:db8::1"] { XCTAssertTrue(try why(text) == nil, text) }
        // Whoever built it.
        for name in ["NAS.LAN", "nas.lan.", "nas.HOME.arpa.", "", ".", "PRINTER."] { XCTAssertTrue(NetTarget.name(name).whoisRefusal != nil, name) }
        let r = try await stage()
        XCTAssertEqual(r.whoisWindows.open(.name("mac.local")), "Whois is not possible: mac.local is not a name of the public internet.")
        XCTAssertEqual(r.s.w.openNet(.whois, Stage.found("10.0.0.1")), "Whois is not possible: 10.0.0.1 is not a public address.")
        r.advance(30)
        XCTAssertTrue(r.net.servers.isEmpty && r.net.talks.isEmpty && r.presented.isEmpty && r.whoisWindows.count == 0)
    }

    // MARK: the window's life

    func testClosedDuringTheStart() async throws {
        let r = try await stage(), target = NetTarget.name("example.com")
        XCTAssertTrue(r.whoisWindows.open(target) == nil)
        r.whoisWindows.window(target)?.close()
        r.advance(60)
        XCTAssertTrue(r.net.servers.isEmpty && r.net.talks.isEmpty && r.whoisWindows.count == 0)
    }

    /// The end of the answer is on its way to the window when that closes.
    func testClosedWhileTheAnswerEndsAndAfter() async throws {
        let r = try await stage(), (model, window) = try r.whois(), talk = try XCTUnwrap(r.net.talks.last)
        for event in [NetWhoisEvent.connected, .received(Array(Self.first.utf8)), .ended] { talk.event?(event) }
        window.close()
        r.advance(60)
        XCTAssertEqual(model.text, "")
        XCTAssertEqual(model.status, "Connecting to whois.iana.org\u{2026}")
        XCTAssertTrue(talk.closes >= 1 && r.net.talks.count == 1)
        model.refresh()
        model.start()
        r.advance(5)
        XCTAssertTrue(r.net.talks.count == 1 && !model.canRefresh, "nothing starts a closed one again")
        let (_, other) = try r.whois("example.org")
        r.net.talks.last?.event?(.connected)
        other.close()
        XCTAssertTrue(r.net.talks.count == 2 && r.net.talks.allSatisfy { $0.closes >= 1 }, "nothing is left open")
    }

    func testTheOwnerIsLetGo() async throws {
        let r = try await stage()
        weak var gone: ProcessWhoisModel?
        autoreleasepool {
            let model = ProcessWhoisModel(.name("example.com"), ask: r.whoisWindows.tools.whois)
            model.start()
            r.advance()
            gone = model
            XCTAssertEqual(r.net.talks.last?.closes, 0)
        }
        XCTAssertTrue(gone == nil)
        XCTAssertTrue((r.net.talks.last?.closes ?? 0) >= 1)
        // With the extension; the main window closes without them.
        _ = try r.whois()
        r.s.w.window?.close()
        XCTAssertTrue(r.net.talks.last?.closes == 0 && r.whoisWindows.count == 1)
        r.s.w.extLive = false
        XCTAssertTrue((r.net.talks.last?.closes ?? 0) >= 1 && r.whoisWindows.count == 0)
        XCTAssertEqual(r.whoisWindows.open(.name("example.com")), "The Process Inspector is off.")
    }

    func testANameAndItsAddressAreTwoAndTheSameTwiceIsOne() async throws {
        let r = try await stage(), (name, window) = try r.whois(), first = try XCTUnwrap(r.net.talks.last), (address, _) = try r.whois("192.0.2.10")
        XCTAssertEqual([r.whoisWindows.count, r.net.talks.count], [2, 2])
        XCTAssertTrue(r.whoisWindows.open(try NetTarget.parse(" Example.COM. ").get()) == nil)
        XCTAssertTrue(r.presented.last === window && r.whoisWindows.count == 2)
        r.say("about the address\n")
        XCTAssertEqual([name.text, address.text], ["", "about the address\n"])
        for event in [NetWhoisEvent.connected, .received(Array("about the name\n".utf8)), .ended] { first.event?(event) }
        r.advance()
        XCTAssertEqual([name.text, address.text], ["about the name\n", "about the address\n"])
        window.close()
        XCTAssertTrue(r.whoisWindows.model(.name("example.com")) == nil && address.canRefresh)
        for n in 1..<ProcessWhoisWindows.most { XCTAssertTrue(r.whoisWindows.open(.name("n\(n).example.com")) == nil) }
        XCTAssertEqual(r.whoisWindows.open(.name("one.example.net")), ProcessWhoisWindows.full)
    }

    func testTheWindow() async throws {
        let r = try await stage()
        r.onTop = true
        let (model, window) = try r.whois()
        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(window.title, "Whois example.com")
        XCTAssertFalse(window.isRestorable, "macOS would write the title into a file")
        XCTAssertEqual(window.frameAutosaveName, "")
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, ProcessWhoisWindows.contentMinSize(scale: 1.5))
        await ServiceStage.settle(window)
        // Escape: first the find bar, then the window.
        let real = model.hideFind
        XCTAssertFalse(real(), "no find bar is open")
        model.hideFind = { true }
        window.sendEvent(try key("\u{1B}", 53, []))
        XCTAssertEqual(r.whoisWindows.count, 1)
        model.hideFind = real
        window.sendEvent(try key("\u{1B}", 53, []))
        XCTAssertTrue(r.whoisWindows.count == 0 && r.net.talks.allSatisfy { $0.closes >= 1 })
    }

    // MARK: the text

    func testTheTextIsPlainAndItsMenu() async throws {
        let r = try await stage(), (_, window) = try r.whois(), view = try await answerView(window)
        XCTAssertTrue(window.firstResponder === view, "Command-A and Command-C go to it")
        XCTAssertEqual(view.answerMenu().items.map(\.isEnabled), [false, false])
        r.say("<b>See</b> https://example.com/ and mail@example.com\u{7}\u{1B}[31m \u{202E}abc\n\u{627}\u{628}\u{62C}: 1\n")
        _ = try await answerView(window)
        XCTAssertEqual(view.string, "<b>See</b> https://example.com/ and mail@example.com[31m abc\n\u{627}\u{628}\u{62C}: 1\n")
        XCTAssertTrue(view.textLayoutManager == nil && !view.isEditable && view.isSelectable && !view.allowsUndo && !view.isRichText)
        XCTAssertFalse(view.isAutomaticLinkDetectionEnabled || view.isAutomaticDataDetectionEnabled)
        let storage = try XCTUnwrap(view.textStorage)
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, _, _ in
            XCTAssertTrue(attributes[.link] == nil)
            XCTAssertEqual((attributes[.paragraphStyle] as? NSParagraphStyle)?.baseWritingDirection, .leftToRight)
        }
        XCTAssertEqual((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch, true)
        XCTAssertEqual(view.accessibilityLabel(), "Answer")
        XCTAssertEqual(view.accessibilityValue() as? String, view.string)
        XCTAssertEqual(view.answerMenu().items.map(\.title), ["Copy", "Select All"])
        XCTAssertEqual(view.answerMenu().items.map(\.isEnabled), [false, true])
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        XCTAssertEqual(view.menu(for: event)?.items.map(\.title), ["Copy", "Select All"], "nothing of macOS that sends the text away")
        view.selectAll(nil)
        XCTAssertEqual(view.answerMenu().items.map(\.isEnabled), [true, true])
        defer { Pasteboard.general.clearContents() }
        view.copy(nil)
        XCTAssertEqual(Pasteboard.general.string(forType: .string), view.string)
        XCTAssertTrue(Pasteboard.general.data(forType: .rtf) == nil, "without its look")
    }

    func testCommandF() async throws {
        let r = try await stage(), (_, window) = try r.whois(), view = try await answerView(window)
        var asked: [NSTextFinder.Action] = []
        view.onFind = { asked.append($0) }
        XCTAssertTrue(view.usesFindBar)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", 3)))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("g", 5)))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("g", 5, [.command, .shift])))
        XCTAssertEqual(asked, [.showFindInterface, .nextMatch, .previousMatch])
        let (_, stock) = TextViewerTextView.makeScrollable()
        stock.onFind = { asked.append($0) }
        XCTAssertFalse(stock.performKeyEquivalent(with: try key("f", 3)), "the Text Viewer's window has the key itself")
        XCTAssertEqual(asked.count, 3)
    }

    func testTheSelectionStaysWhenALaterAnswerComes() async throws {
        let r = try await stage(), (model, window) = try r.whois(), view = try await answerView(window)
        r.say(Self.first)
        _ = try await answerView(window)
        view.setSelectedRange((view.string as NSString).range(of: "refer:"))
        r.say(String(repeating: "Name Server: NS.EXAMPLE.COM\n", count: 200))
        _ = try await answerView(window)
        func selected() -> String { (view.string as NSString).substring(with: view.selectedRange()) }
        XCTAssertEqual(selected(), "refer:")
        XCTAssertGreaterThan(view.selectedRange().location, 5_000)
        XCTAssertGreaterThan(view.enclosingScrollView?.contentView.bounds.minY ?? 0, 0, "and in sight")
        // Another theme or text size.
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        ThemeRuntime.scale = 1.45
        ProcessAnswerBox.put(model.text, over: model.text, in: view)
        XCTAssertEqual(view.textContainerInset.width + 5, 14.5, accuracy: 0.01, "under the words of the header")
        ThemeRuntime.scale = scale
        XCTAssertEqual(selected(), "refer:")
        model.refresh()
        _ = try await answerView(window)
        XCTAssertTrue(view.string.isEmpty && view.selectedRange().length == 0)
        r.advance()
        r.say(Self.first)
        r.say(Self.second)
        _ = try await answerView(window)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertLessThanOrEqual(view.enclosingScrollView?.contentView.bounds.minY ?? 1, 0, "with nothing selected the newest answer from its start")
    }

    /// The most the engine gives. The numbers are printed.
    func testTheLongestAnswerDoesNotStandStill() async throws {
        func fill(_ part: String, _ bytes: Int) -> String { String(repeating: part, count: bytes / part.utf8.count) }
        for (name, part, bytes) in [("lines", "Domain Name: EXAMPLE.COM and more of it\n", NetWhois.mostBytes), ("one line", "abcdefghij", NetWhois.mostBytes), ("one line of words", "ab cde ", NetWhois.mostBytes),
                                    ("empty lines", "\n", NetWhois.mostBytes), ("marks", "\u{301}", NetWhois.mostBytes), ("letters with marks", "e" + String(repeating: "\u{301}", count: 8), NetWhois.mostBytes)] {
            let r = try await stage(), (model, window) = try r.whois(), clock = ContinuousClock(), start = clock.now
            r.say(fill(part, bytes))
            let known = clock.now
            let view = try await answerView(window), content = try XCTUnwrap(window.contentView)
            func draw() throws { content.cacheDisplay(in: content.bounds, to: try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))) }
            try draw()
            let shown = clock.now
            view.scrollToEndOfDocument(nil)
            try draw()
            let ended = clock.now
            window.setContentSize(NSSize(width: 500, height: 300))
            content.layoutSubtreeIfNeeded()
            try draw()
            print("#3184 \(name), \(bytes) bytes: engine \(known - start), shown \(shown - known), to its end \(ended - shown), another width \(clock.now - ended)")
            XCTAssertEqual(view.string.utf16.count, model.text.utf16.count)
            XCTAssertLessThan(shown - known, .seconds(5), name)
            XCTAssertLessThan(ended - shown, .seconds(3), name)
            r.done()
        }
    }

    // MARK: look

    func testItFitsAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let model = ProcessWhoisModel(.name("example.com"), ask: { _, _ in {} })
        for size in [0.85, 1, 1.45] as [CGFloat] {
            ThemeRuntime.scale = size
            let room = ProcessWhoisWindows.contentMinSize(scale: size).width
            XCTAssertLessThan(NSHostingView(rootView: ProcessWhoisBar(model: model).environment(\._accessibilityReduceMotion, true)).fittingSize.width + 1, room)
            func width(_ text: String) -> CGFloat { NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12 * size)]).size().width.rounded(.up) }
            for text in [ProcessWhoisView.how, "It has ended at whois.iana.org. The server gave no answer."] { XCTAssertLessThan(width(text) + 1, room - 20 * size, text) }
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.scale)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.2); NSApp?.appearance = saved.1 }
        let iana = "% IANA WHOIS server\n% for more information on IANA, visit http://www.iana.org\n\nrefer:        whois.example.net\n\ndomain:       COM\n\norganisation: Example Registry Services\naddress:      1 Example Street\n"
        let registry = """
           Domain Name: EXAMPLE.COM
           Registry Domain ID: 1234567_DOMAIN_COM-EXAMPLE
           Registrar WHOIS Server: whois.example.net
           Registrar URL: http://registrar.example.net
           Updated Date: 2026-08-14T07:01:34Z
           Creation Date: 1995-08-14T04:00:00Z
           Registry Expiry Date: 2027-08-13T04:00:00Z
           Registrar: Example Registrar, Inc.
           Domain Status: clientDeleteProhibited https://example.org/epp#clientDeleteProhibited
           Name Server: A.NS.EXAMPLE.NET
           Name Server: B.NS.EXAMPLE.NET
           DNSSEC: signedDelegation

        """
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            func take(_ view: NSView?, _ name: String) throws {
                view?.appearance = NSApp?.appearance
                try ProcessToolbarTests.picture(try XCTUnwrap(view), to: dir.appendingPathComponent("look-\(isDark ? "dark" : "light")-whois-\(name).png"))
            }
            for name in ["connecting", "referred", "answer", "failed", "narrow", "narrow-large"] {
                ThemeRuntime.scale = name == "narrow-large" ? 1.45 : saved.2
                let r = try await stage()
                if name == "failed" { r.net.serverAnswer = { _ in .failure(.noNetwork) } }
                let (_, window) = try r.whois()
                if name.hasPrefix("narrow") { window.setContentSize(window.contentMinSize) }
                if name != "connecting", name != "failed" { r.say(iana) }
                if name != "connecting", name != "failed", name != "referred" { r.say(registry) }
                await ServiceStage.settle(window)
                try take(window.contentView, name)
                r.done()
            }
            ThemeRuntime.scale = saved.2
            for (name, typed) in [("panel", nil), ("panel-refused", "nas.local")] as [(String, String?)] {
                let r = try await stage()
                ProcessCommand.whois.run(in: r.s.model)
                if let typed { r.question.type(typed); r.question.press() }
                await r.s.settle()
                try take(r.s.window.contentView, name)
                r.done()
            }
        }
    }
}

/// #3184: "Whois Address…" asks about what was typed.
@MainActor
final class ProcessWhoisPanelTests: XCTestCase {
    func testANameIsNotLookedUpFirst() async throws {
        let r = try await pingStage(self, tempDir("3184"))
        ProcessCommand.whois.run(in: r.s.model)
        await r.s.settle()
        XCTAssertEqual(r.s.views(ProcessPanelButtonView.self).compactMap { $0.accessibilityLabel() }.filter { $0 != "Cancel" }, ["Whois"])
        r.question.type("Example.COM")
        r.advance(30)
        XCTAssertTrue(r.net.servers.isEmpty && r.presented.isEmpty, "nothing before the press")
        r.question.press()
        XCTAssertEqual(r.presented.map(\.title), ["Whois example.com"], "at once")
        XCTAssertTrue(r.s.model.choice.panel == nil && !r.question.isLooking)
        r.question.press()
        r.advance()
        XCTAssertTrue(r.net.asked.isEmpty, "nor looked up at all")
        XCTAssertEqual(r.net.servers, ["whois.iana.org"])
        XCTAssertEqual([r.whoisWindows.count, r.pings.count, r.traces.count], [1, 0, 0])
        await r.s.settle()
        // The next tool asks as before.
        ProcessCommand.ping.run(in: r.s.model)
        r.question.type("example.com")
        r.question.press()
        r.advance()
        XCTAssertEqual(r.net.asked, ["example.com"])
    }

    func testARefusalStandsInThePanel() async throws {
        let r = try await pingStage(self, tempDir("3184"))
        ProcessCommand.whois.run(in: r.s.model)
        for (typed, why) in [("", NetTargetError.empty.sentence), ("not a name", NetTargetError.notAnAddressOrName.sentence), ("NAS.Local.", "Whois is not possible: nas.local is not a name of the public internet."),
                             ("printer", "Whois is not possible: printer is not a name of the public internet."), ("192.168.1.1", "Whois is not possible: 192.168.1.1 is not a public address.")] {
            r.question.type(typed)
            r.question.press()
            r.advance()
            XCTAssertEqual(r.question.note, why)
            XCTAssertEqual(r.s.processes.said.last, why)
            XCTAssertTrue(r.s.model.choice.panel == .address && !r.question.isLooking)
        }
        XCTAssertTrue(r.net.asked.isEmpty && r.net.servers.isEmpty && r.presented.isEmpty)
        r.question.type("192.0.2.1")
        XCTAssertTrue(r.question.note == nil)
        for n in 1...ProcessWhoisWindows.most { r.whoisWindows.open(.name("n\(n).example.com")) }
        r.question.press()
        XCTAssertEqual(r.question.note, ProcessWhoisWindows.full)
    }
}
