import Foundation
import JavaScriptCore
import XCTest
@testable import ProsperWebBlock

/// #3621: which address is never for agents, and on which one the person signs in.
final class WebAgentHostsTests: XCTestCase {
    private func kind(_ address: String, marked: Bool = false) -> WebAgentHosts.Kind? { WebAgentHosts.kind(of: URL(string: address), isMarked: marked) }

    func testEachHostOfTheListsAndALongerName() {
        let never = """
        myaccount.google.com admin.google.com passwords.google.com takeout.google.com myaccount.microsoft.com mysignins.microsoft.com account.microsoft.com account.live.com
        entra.microsoft.com aad.portal.azure.com admin.microsoft.com admin.cloud.microsoft account.apple.com manage.auth0.com console.jumpcloud.com console.pingone.com
        console.pingone.eu one.dash.cloudflare.com vault.bitwarden.com vault.bitwarden.eu my.1password.com my.1password.eu my.1password.ca start.1password.com app.dashlane.com
        lastpass.com www.lastpass.com keepersecurity.com www.keepersecurity.com keepersecurity.eu app.nordpass.com pass.proton.me account.proton.me
        acme-admin.okta.com acme-admin.oktapreview.com acme-admin.okta-emea.com
        acme.1password.com acme.1password.eu acme.1password.ca a.b.1password.com www.my.1password.com x-www.1password.com
        """
        for host in never.split(whereSeparator: \.isWhitespace) {
            XCTAssertEqual(kind("https://\(host)/"), .never, "\(host)")
            XCTAssertNotEqual(kind("https://\(host).example.test/"), .never, "\(host)")
        }
        let signIn = """
        accounts.google.com accounts.youtube.com login.microsoftonline.com login.microsoft.com login.live.com appleid.apple.com idmsa.apple.com auth.openai.com auth0.openai.com
        id.atlassian.com auth.atlassian.com signin.aws.amazon.com login.salesforce.com acme.okta.com acme.oktapreview.com acme.okta-emea.com acme.onelogin.com acme.auth0.com
        acme.b2clogin.com acme.ciamlogin.com acme.awsapps.com eu-west-1.signin.aws.amazon.com
        """
        for host in signIn.split(whereSeparator: \.isWhitespace) {
            XCTAssertEqual(kind("https://\(host)/"), .signIn, "\(host)")
            XCTAssertNil(kind("https://\(host).example.test/"), "\(host)")
        }
        for host in ["okta.com", "auth0.com", "onelogin.com", "awsapps.com", "notokta.com", "a.notokta.com", "xmyaccount.google.com", "www.google.com", "www.keepersecurity.eu",
                     "1password.com", "www.1password.com", "support.1password.com", "developer.1password.com", "blog.1password.eu", "releases.1password.ca", "a1password.com", "github.com", "claude.ai", "gitlab.com", "platform.claude.com", "localhost"] {
            XCTAssertNil(kind("https://\(host)/"), host)
        }
        XCTAssertEqual(kind("https://admin.okta.com/"), .signIn, "the ending has a dash")
        XCTAssertNil(WebAgentHosts.kind(of: nil))
    }

    /// The script that goes into frames has the rule a second time.
    func testTheScriptSaysTheSameOfEachHost() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("class URL { constructor(u) { this.hostname = u.split('/')[2]; } } class Document { get URL() { return this.at; } }\n"
            + WebAgentHosts.script + "\nvar asks = at => isNever(Object.assign(new Document(), { at }));")
        let asks = try XCTUnwrap(js.objectForKeyedSubscript("asks"))
        let below = WebAgentHosts.neverBelow.flatMap { end in [end, "acme.\(end)", "a.b.\(end)", "www.my.\(end)", "a\(end)"] + WebAgentHosts.openBelow.map { "\($0).\(end)" } }
        let hosts = WebAgentHosts.never.sorted() + WebAgentHosts.neverEndings.flatMap { ["acme\($0)", String($0.dropFirst())] } + below + WebAgentHosts.signIn.sorted() + ["github.com"]
        for host in hosts {
            XCTAssertEqual(asks.call(withArguments: ["https://\(host)/x"])?.toBool(), kind("https://\(host)/x") == .never, host)
        }
        XCTAssertNil(js.exception)
        XCTAssertEqual(asks.call(withArguments: ["about:blank"])?.toBool(), false)
    }

    func testTheSpellingOfAHost() {
        for address in ["https://MyAccount.Google.COM/", "https://myaccount.google.com./", "http://myaccount.google.com:8443/x", "https://myaccount%2Egoogle.com/"] {
            XCTAssertEqual(kind(address), .never, address)
        }
        XCTAssertEqual(kind("https://Acme-Admin.Okta.com.:444/"), .never)
        XCTAssertEqual(kind("https://accounts.google.com.:1/"), .signIn)
    }

    func testThePaths() {
        for address in ["https://claude.ai/login", "https://claude.ai/login/", "https://claude.ai/login/x", "https://claude.ai/login?next=1", "https://claude.ai/login#x", "https://claude.ai/oauth/authorize",
                        "https://github.com/login", "https://github.com/login/oauth/authorize", "https://github.com/sessions/two-factor", "https://gitlab.com/oauth/authorize", "https://gitlab.com/users/sign_in",
                        "https://platform.claude.com/oauth/authorize", "https://console.anthropic.com/oauth/authorize",
                        "https://GitHub.com./LOGIN", "https://github.com:443/login/", "https://github.com/%6Cogin", "https://github.com/%256Cogin", "https://github.com/%25256Cogin",
                        "https://github.com//login", "https://github.com/./login", "https://github.com/a/../login", "https://github.com/a/%2e%2e/login", "https://github.com/a%2F..%2Flogin/x",
                        "https://github.com/%6Cogin/%FF"] {
            XCTAssertEqual(kind(address), .signIn, address)
        }
        for address in ["https://claude.ai/", "https://claude.ai", "https://claude.ai/loginx", "https://claude.ai/new/login", "https://github.com/login-tools/x", "https://github.com/login/../acme",
                        "https://gitlab.com/acme/oauth/", "https://github.com/?x=/login/", "https://github.com/%2525256Cogin", "https://platform.claude.com/login"] {
            XCTAssertNil(kind(address), address)
        }
    }

    /// Only with the mark, and then on any host.
    func testAnAddressThatGivesRightsToAnotherProgram() {
        for address in ["https://id.example.test/a?client_id=1&redirect_uri=x", "https://id.example.test/a?response_type=code&client_id=1", "https://id.example.test/?SAMLRequest=abc", "https://id.example.test/?user_code=AB-CD",
                        "https://id.example.test/#client_id=1&redirect_uri=x", "https://id.example.test/?client_id=1&request_uri=x", "https://id.example.test/?client_id=1#redirect_uri=x", "https://id.example.test/#/go?client_id=1&response_type=code",
                        "https://id.example.test/?CLIENT_ID=1&Redirect_Uri=x", "https://id.example.test/?client%5Fid=1&redirect%255Furi=x", "https://github.com/?user_code=1", "http://localhost:3000/?samlrequest=x"] {
            XCTAssertNil(kind(address), address)
            XCTAssertEqual(kind(address, marked: true), .signIn, address)
        }
        for address in ["https://id.example.test/?client_id=1", "https://id.example.test/?redirect_uri=x&response_type=code", "https://id.example.test/?q=client_id%26redirect_uri", "https://id.example.test/user_code",
                        "https://id.example.test/?my_user_code=1"] {
            XCTAssertNil(kind(address, marked: true), address)
        }
        XCTAssertEqual(kind("https://myaccount.google.com/?user_code=1", marked: true), .never, "never wins")
    }

    /// #3675: where a company's own page sends the person back to Google, and nothing beside it.
    func testTheWayBackOfACompanyToGoogle() {
        for address in ["https://www.google.com/a/acme.example/acs", "https://WWW.google.com./a/acme.example/acs/?x=1", "https://www.google.com//a/acme.example/./acs"] {
            XCTAssertEqual(kind(address), .signIn, address)
        }
        for address in ["https://www.google.com/", "https://www.google.com/a/acs", "https://www.google.com/a/acme.example", "https://www.google.com/a/acme.example/x/acs", "https://www.google.com/a/acme.example/acs/x",
                        "https://www.google.com/a/acme.example/acs/../x", "https://www.google.com/b/acme.example/acs", "https://google.com/a/acme.example/acs", "https://mail.google.com/a/acme.example/acs",
                        "https://www.google.com.example.test/a/acme.example/acs"] {
            XCTAssertNil(kind(address), address)
        }
    }

    /// #3684: the same at GitHub, for an organization and for an enterprise.
    func testTheWayBackOfACompanyToGitHub() {
        for address in ["https://github.com/orgs/acme/saml/consume", "https://github.com/enterprises/acme/saml/consume", "https://GitHub.com./Orgs/acme//saml/./consume/?x=1"] {
            XCTAssertEqual(kind(address), .signIn, address)
        }
        for address in ["https://github.com/orgs/acme/saml", "https://github.com/orgs/saml/consume", "https://github.com/orgs/acme/x/saml/consume", "https://github.com/orgs/acme/saml/consume/x", "https://github.com/orgs/acme/saml/consume/../x",
                        "https://github.com/users/acme/saml/consume", "https://github.com/orgs/acme/x/consume", "https://www.github.com/orgs/acme/saml/consume", "https://gitlab.com/orgs/acme/saml/consume"] {
            XCTAssertNil(kind(address), address)
        }
    }

    /// #3684: two closed groups, by site.
    func testTheSignInHostsOfOneProvider() {
        for (site, others) in [("youtube.com", ["google.com"]), ("google.com", ["product.test", "youtube.com"]), ("live.com", ["microsoftonline.com"]), ("microsoft.com", ["live.com"])] as [(String, Set<String>)] {
            XCTAssertTrue(WebAgentHosts.isOneProvider(site, others), site)
        }
        for (site, others) in [("youtube.com", ["live.com"]), ("google.de", ["google.com"]), ("product.test", ["product.test"]), ("google.com", [])] as [(String, Set<String>)] {
            XCTAssertFalse(WebAgentHosts.isOneProvider(site, others), site)
        }
    }

    func testForWhichProductAnAddressBeginsASignIn() {
        func product(_ rest: String) -> [String]? { URL(string: "https://id.example.test/" + rest).flatMap { WebAgentHosts.product(of: $0) } }
        for rest in ["", "?client_id=a", "?code=1&state=2", "?SAMLResponse=x"] { XCTAssertNil(product(rest), rest) }
        for rest in ["?response_type=code&client_id=a", "?CLIENT%5Fid=%61&redirect_uri=x", "#/go?client_id=a&response_type=code", "?response_type=code#/client_id=a"] {
            XCTAssertEqual(product(rest), ["client_id=a"], rest)
        }
        XCTAssertEqual(product("?SAMLRequest=a/b=&RelayState=1"), ["samlrequest=a/b="], "a value can have a slash")
        XCTAssertEqual(product("?SAMLRequest=a%2Fb%3D"), ["samlrequest=a/b="])
        XCTAssertEqual(product("?user_code=AB-CD"), ["user_code=AB-CD"])
        XCTAssertEqual(product("?response_type=code&client_id=b&client_id=a"), ["client_id=b", "client_id=a"], "in their order")
    }

    /// Products of anybody are at the hosts of the last three: those sites are no service's own.
    @MainActor func testTheFamilies() {
        for site in ["google.de", "amazon.co.uk", "amazon.de", "microsoft365.com", "live.net", "microsoftonline.us", "azure.us", "sharepoint.us", "blogger.com", "blogspot.com", "ghe.com", "okta-gov.com", "site.com", "visualforce.com"] {
            XCTAssertTrue(WebLeftovers.isOfFamily(site), site)
        }
        for site in ["product.test", "notamazon.com", "firebaseapp.com", "appspot.com", "amazoncognito.com"] { XCTAssertFalse(WebLeftovers.isOfFamily(site), site) }
    }
}
