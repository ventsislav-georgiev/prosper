/// #3253: the hosts that are never a site of a sign-in, and those the phone's card warns of. The one list of both, each line
/// with its reason. A host is hit by its own name and by every name below it ("a.okta.com"), never by a longer word
/// ("notokta.com"). An organisation's own address for such a system ("id.shop.example") cannot be known here.
///
/// Only the *sites* of a target are held against it: signing in through accounts.google.com is what this is for, and that
/// host is shut to the block once the page has landed (#3355).
package enum WebSignInNever {
    package enum Reason: String, Sendable, CaseIterable {
        /// The agent could add a passkey, a recovery address or a device, which stays after the login ends.
        case account
        /// The agent could make an administrator, or let itself into everything behind the company's sign-in.
        case identity
        /// Every secret at once.
        case passwords
    }

    static let hosts: [(host: String, reason: Reason)] = [
        // Google: the account and its admin pages.
        ("accounts.google.com", .account),        // sign-in, new passkeys, consent
        ("myaccount.google.com", .account),       // passkeys, recovery, devices
        ("gds.google.com", .account),             // asks for a recovery address or phone after a sign-in
        ("accounts.youtube.com", .account),       // sets the same session
        ("admin.google.com", .identity),          // Workspace administrators
        ("passwords.google.com", .passwords),
        // Apple and Microsoft: the account.
        ("appleid.apple.com", .account),
        ("account.apple.com", .account),
        ("idmsa.apple.com", .account),            // Apple's sign-in
        ("login.live.com", .account),
        ("account.live.com", .account),
        ("account.microsoft.com", .account),
        ("myaccount.microsoft.com", .account),
        ("mysignins.microsoft.com", .account),    // adds a passkey or a phone
        ("mysignins.microsoft.us", .account),
        // Identity systems: their admin pages, which most have on the host of the sign-in itself.
        ("login.microsoftonline.com", .identity), // Entra
        ("login.microsoftonline.us", .identity),
        ("login.partner.microsoftonline.cn", .identity),
        ("login.microsoft.com", .identity),
        ("entra.microsoft.com", .identity),
        ("entra.microsoft.us", .identity),
        ("aad.portal.azure.com", .identity),      // the older Entra pages
        ("account.activedirectory.windowsazure.com", .identity),
        ("admin.microsoft.com", .identity),       // Microsoft 365 administrators
        ("admin.cloud.microsoft", .identity),
        ("okta.com", .identity),                  // also acme-admin.okta.com
        ("oktapreview.com", .identity),
        ("okta-emea.com", .identity),
        ("okta-gov.com", .identity),
        ("auth0.com", .identity),
        ("onelogin.com", .identity),
        ("pingone.com", .identity),
        ("pingone.eu", .identity),
        ("pingone.ca", .identity),
        ("pingone.asia", .identity),
        ("pingidentity.com", .identity),
        ("duosecurity.com", .identity),
        ("duo.com", .identity),
        ("jumpcloud.com", .identity),
        ("idaptive.app", .identity),              // CyberArk Identity
        ("cyberark.cloud", .identity),
        // Password managers.
        ("1password.com", .passwords),
        ("1password.eu", .passwords),
        ("1password.ca", .passwords),
        ("bitwarden.com", .passwords),
        ("bitwarden.eu", .passwords),
        ("lastpass.com", .passwords),
        ("lastpass.eu", .passwords),
        ("dashlane.com", .passwords),
        ("keepersecurity.com", .passwords),
        ("keepersecurity.eu", .passwords),
        ("keepersecurity.us", .passwords),
        ("keepersecurity.ca", .passwords),
        ("keepersecurity.jp", .passwords),
        ("keepersecurity.com.au", .passwords),
        ("nordpass.com", .passwords),
        ("roboform.com", .passwords),
        ("pass.proton.me", .passwords),
        ("account.proton.me", .account),          // the account that opens Proton Pass
        ("passbolt.com", .passwords),
        ("vault.zoho.com", .passwords),
        ("vault.zoho.eu", .passwords),
        ("vault.zoho.in", .passwords),
        ("secretservercloud.com", .passwords),    // Delinea
        ("secretservercloud.eu", .passwords),
    ]

    /// Allowed, and the phone's card says that what is made there outlasts the login. They share a host with the rest of the
    /// console, so a ban of their permission pages alone is not possible.
    static let consoles: [String] = [
        "console.cloud.google.com",
        "console.firebase.google.com",
        "console.aws.amazon.com",         // with each region below it
        "console.amazonaws-us-gov.com",
        "console.amazonaws.cn",
        "portal.azure.com",
        "portal.azure.us",
        "portal.azure.cn",
        "cloud.oracle.com",
        "cloud.ibm.com",
        "cloud.digitalocean.com",
        "dash.cloudflare.com",
        "console.hetzner.com",
        "console.hetzner.cloud",
        "console.scaleway.com",
        "cloud.linode.com",
        "dashboard.heroku.com",
        "app.terraform.io",
    ]

    /// `host`: as PasskeyAsk.name gives it.
    static func reason(_ host: String) -> Reason? {
        if let hit = hosts.first(where: { isBelow(host, $0.host) }) { return hit.reason }
        // Google's sign-in has a host for each country too: accounts.google.de, accounts.google.co.uk.
        return host.hasPrefix("accounts.google.") ? .account : nil
    }

    static func isConsole(_ host: String) -> Bool { consoles.contains { isBelow(host, $0) } }

    private static func isBelow(_ host: String, _ name: String) -> Bool { host == name || host.hasSuffix("." + name) }
}
