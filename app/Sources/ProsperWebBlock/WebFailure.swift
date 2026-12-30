import Foundation

/// #3224: why the proxy could not reach a host for a page. WebKit gives the same error for all of them.
enum WebTrouble: Sendable {
    /// The name leads nowhere. Without a connection no name leads anywhere, and nothing tells the two apart.
    case noSite
    /// No address of it took the connection.
    case unreached
    case late
    /// Refused by the proxy itself, or it had no place.
    case other
}

/// #3224: a load that failed, in words. Never the address: the error's own text can hold all of it. A certificate has the
/// system's own check, and nothing here offers a way around it.
enum WebFailure {
    static let plain = "the page could not be loaded"
    private static let noSite = "there is no such site", noSiteOrOffline = "there is no such site, or this Mac has no connection to the internet"
    private static let offline = "this Mac has no connection to the internet", late = "the site took too long to answer"
    private static let refused = "the site refused the connection", unreached = "the site refused the connection or did not answer"
    private static let circle = "the site sends the page round in a circle of redirects"
    private static let expired = "the site's certificate is not valid: it has expired", early = "the site's certificate is not valid yet"
    private static let untrusted = "the site's certificate is not valid: this Mac does not trust it, or it is for another site"
    private static let unknown = "the site's certificate is not valid: it comes from nobody this Mac trusts"
    private static let all = [noSite, noSiteOrOffline, offline, late, refused, unreached, circle, expired, early, untrusted, unknown]

    /// The error's domain and number stand behind the words, for the agent.
    static func words(_ e: NSError, _ trouble: WebTrouble? = nil) -> String { "\(why(e, trouble) ?? plain) (\(e.domain) \(e.code))" }

    private static func why(_ e: NSError, _ trouble: WebTrouble?) -> String? {
        let code = e.domain == NSURLErrorDomain ? e.code : 0
        switch code {   // the site was reached, whatever the proxy said of an earlier try
        case NSURLErrorServerCertificateHasBadDate: return expired
        case NSURLErrorServerCertificateNotYetValid: return early
        case NSURLErrorServerCertificateUntrusted: return untrusted
        case NSURLErrorServerCertificateHasUnknownRoot: return unknown
        case NSURLErrorHTTPTooManyRedirects: return circle
        default: break
        }
        switch trouble {
        case .noSite: return noSiteOrOffline
        case .unreached: return unreached
        case .late: return late
        case .other: return nil
        case nil: break
        }
        switch code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return noSite
        case NSURLErrorNotConnectedToInternet: return offline
        case NSURLErrorTimedOut: return late
        case NSURLErrorCannotConnectToHost: return refused
        default: return nil
        }
    }

    private static func parts(_ reason: String) -> (words: String, rest: Substring)? {
        all.first { reason.hasPrefix($0 + " (") }.map { ($0, reason.dropFirst($0.count)) }
    }

    /// For the person: the words alone.
    static func forPerson(_ reason: String) -> String { parts(reason)?.words ?? reason }

    /// For the log, which any program of this user can read: as before there were words.
    static func forLog(_ reason: String) -> String { parts(reason).map { plain + $0.rest } ?? reason }
}
