import Foundation

/// #3229: where Search Online sends a program's name, and nothing else. The raw value is what is stored.
enum ProcessSearchEngine: String, CaseIterable, Sendable {
    case duckDuckGo = "duckduckgo", google, bing, ecosia, startpage

    static let usual = duckDuckGo

    var title: String {
        switch self {
        case .duckDuckGo: "DuckDuckGo"
        case .google: "Google"
        case .bing: "Bing"
        case .ecosia: "Ecosia"
        case .startpage: "Startpage"
        }
    }

    /// The words come last.
    private var start: String {
        switch self {
        case .duckDuckGo: "https://duckduckgo.com/?q="
        case .google: "https://www.google.com/search?q="
        case .bing: "https://www.bing.com/search?q="
        case .ecosia: "https://www.ecosia.org/search?q="
        case .startpage: "https://www.startpage.com/sp/search?query="
        }
    }

    /// What a query value may hold as it is (RFC 3986, unreserved); `urlQueryAllowed` would let & and + through.
    private static let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// The name in quotation marks. nil: there is no name.
    func address(of name: String) -> URL? {
        let name = ProcessText.shown(name).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let words = "\"\(name)\"".addingPercentEncoding(withAllowedCharacters: Self.plain) else { return nil }
        return URL(string: start + words)
    }
}
