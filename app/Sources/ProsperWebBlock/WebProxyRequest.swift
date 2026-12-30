import Foundation

/// #2819: the one request the proxy takes, `CONNECT name:port`, read from a complete head. WebKit tunnels http pages too.
struct WebProxyRequest: Equatable {
    var host: String, port: UInt16

    enum Refusal: Int, Error {
        case malformed = 400, forbidden = 403, credential = 407
    }

    /// The credential comes first: without it a caller learns nothing about the rest of its request. 407 only when none was
    /// sent, which WebKit always does first; a wrong one gets 403, because a second 407 makes macOS ask the person (#2832).
    static func parse(_ head: Data, authorization: String, names: Set<String>? = nil) -> Result<WebProxyRequest, Refusal> {
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let given = lines.dropFirst().compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "proxy-authorization" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard given == [authorization] else { return .failure(given.isEmpty ? .credential : .forbidden) }
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "CONNECT", parts[2] == "HTTP/1.1",
              let colon = parts[1].lastIndex(of: ":"), colon != parts[1].startIndex,
              let port = UInt16(parts[1][parts[1].index(after: colon)...]), port != 0
        else { return .failure(.malformed) }
        let host = parts[1][..<colon].lowercased()
        return isName(host) && isListed(host, port, in: names) ? .success(WebProxyRequest(host: host, port: port)) : .failure(.forbidden)
    }

    /// #2922: with a list only its names, letter for letter, and only port 443. nil: any name, any port.
    static func isListed(_ host: String, _ port: UInt16, in names: Set<String>?) -> Bool {
        guard let names else { return true }
        return port == 443 && names.contains(host)
    }

    /// A public-looking DNS name. A last label that is a number (decimal, octal or 0x) makes the whole host an IPv4
    /// spelling ("127.1", "2130706433", "0x7f.1"); IPv6 fails on its colons and brackets.
    static func isName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, let last = labels.last,
              labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 && $0.utf8.allSatisfy(isNameByte) }),
              last != "localhost", last != "local"
        else { return false }
        let hex = last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit)
        return !hex && !last.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func isNameByte(_ b: UInt8) -> Bool {
        (97...122).contains(b) || (48...57).contains(b) || b == 45 || b == 95
    }
}
