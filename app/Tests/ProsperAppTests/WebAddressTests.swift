import Foundation
import XCTest
@testable import ProsperWebBlock

/// #2793: which addresses a web block opens. Text only: nothing here resolves a name or loads a page.
final class WebAddressTests: XCTestCase {
    private func kind(_ text: String) -> WebBlockKind? { WebAddress(URL(string: text)).kind }

    func testLocalIsExactlyTheThreeHostsOnAnyPort() {
        for text in ["http://localhost", "https://localhost:8443/a?b#c", "http://127.0.0.1:1/", "http://127.0.0.1:65535/",
                     "http://[::1]:3000/", "HTTP://LOCALHOST:3000/"] {
            XCTAssertEqual(kind(text), .local, text)
        }
    }

    func testInternetIsAHostNameWithADotOnAnyPort() {
        for text in ["https://example.com/", "http://a.b.example.com:8080/x", "https://EXAMPLE.com", "https://1.example.com",
                     "https://127.0.0.1.example.com/", "https://localhost.example.com", "https://xn--bcher-kva.example/",
                     "https://my_app.example.com", "https://0x7f.example.com"] {
            XCTAssertEqual(kind(text), .internet, text)
        }
    }

    func testEveryOtherAddressIsRefused() {
        let refused = [
            // schemes
            "file:///etc/hosts", "ftp://example.com/", "javascript:alert(1)", "about:blank", "data:text/html,x", "example.com", "",
            // user names
            "http://user@example.com/", "http://user:pass@localhost/", "http://:pass@127.0.0.1/", #"http://example.com\@127.0.0.1/"#,
            // 127.0.0.1 in other spellings
            "http://2130706433/", "http://0x7f000001/", "http://0x7f.1/", "http://127.1/", "http://0177.0.0.1/", "http://127.0.0.1./",
            "http://127.0.0.0x1/", "http://[::ffff:127.0.0.1]/", "http://[::ffff:7f00:1]/", "http://[0:0:0:0:0:0:0:1]/",
            // other addresses, public ones too
            "http://0.0.0.0/", "http://[::]/", "http://127.0.0.2/", "http://10.0.0.1/", "http://192.168.1.1/", "http://169.254.1.1/",
            "http://8.8.8.8/", "http://[2001:db8::1]/", "http://[fe80::1]/",
            // names of this Mac and the local network, and names with no dot
            "http://localhost./", "http://a.localhost/", "http://a.localhost./", "http://printer.local/", "http://printer.local./",
            "http://printer/", "http://example.com./", "http://.example.com/", "http://a..example.com/", "http://./",
            // hosts with characters no name has
            "http://exa%2emple.com/", "http://127.0.0.1%00.example.com/", "http://example.com:0/", "http://example.com:99999/",
        ]
        for text in refused { XCTAssertTrue(kind(text) == nil, "\(text) must be refused") }
    }

    /// Letters and digits from outside ASCII: whatever URL parsing makes of them, the host that would be loaded is one
    /// the check accepts by its ASCII form, and full-width digits never count as an internet name.
    func testNamesOutsideASCIIAreJudgedByTheHostThatLoads() throws {
        XCTAssertNotEqual(kind("http://１２７.０.０.１/"), .internet)
        XCTAssertNotEqual(kind("http://１２７.1/"), .internet)
        XCTAssertNotEqual(kind("http://ｌｏｃａｌｈｏｓｔ/"), .internet)
        for text in ["http://１２７.０.０.１/", "http://bücher.example/", "http://ⓛocalhost/", "http://example。com/"] {
            guard let url = URL(string: text), let kind = WebAddress(url).kind else { continue }
            let host = try XCTUnwrap(WebAddress.host(of: url))
            XCTAssertTrue(host.allSatisfy(\.isASCII), "\(text) loads \(host)")
            if kind == .local { XCTAssertTrue(["127.0.0.1", "localhost"].contains(host), host) }
        }
    }

    func testOnlyPagesTheSiteWroteItselfAreFrameOnly() throws {
        for (text, own) in [("about:blank", true), ("about:srcdoc", true), ("about:blank#x", true), ("blob:https://example.com/1", true),
                            ("data:text/html,x", true), ("about:config", false), ("https://example.com", false), ("file:///a", false)] {
            XCTAssertEqual(WebAddress.isPageMade(try XCTUnwrap(URL(string: text))), own, text)
        }
    }

    func testTheOriginHoldsSchemeHostAndPortOnly() {
        XCTAssertEqual(WebAddress.origin(URL(string: "HTTPS://Example.com:8443/path?q=1#f")), "https://example.com:8443")
        XCTAssertEqual(WebAddress.origin(URL(string: "http://[::1]:3000/x")), "http://[::1]:3000")
        XCTAssertEqual(WebAddress.origin(nil), "")
    }
}
