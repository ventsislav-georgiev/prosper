import Foundation

/// #2746 (OQ-257, plan #2745 phase 1): host.http's request, moved from LiveExtensionHostServices unchanged so every
/// host gets the same rules. http/https only, time-boxed (30 s at most, 15 s when none is given) and response-size
/// capped (5 MiB) so a sandboxed extension cannot stream unbounded data into the VM. nil on a bad scheme or a
/// transport error. The bridge also clamps the timeout before it calls (ExtensionHost, host.http.request).
package enum ExtensionHTTP {
    package static let maxBytes = 5 * 1024 * 1024
    package static let maxTimeout: TimeInterval = 30
    package static let defaultTimeout: TimeInterval = 15

    /// `protocolClasses`: tests pass a URLProtocol stub so no request leaves the process; hosts pass none.
    package static func request(method: String, url: String, headers: [String: String], body: String?,
                                timeout: TimeInterval, protocolClasses: [AnyClass] = []) async -> HTTPResponse? {
        guard let u = URL(string: url),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }

        var req = URLRequest(url: u)
        req.httpMethod = method.uppercased()
        req.timeoutInterval = timeout > 0 ? min(timeout, maxTimeout) : defaultTimeout
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body, !body.isEmpty { req.httpBody = body.data(using: .utf8) }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = req.timeoutInterval
        config.timeoutIntervalForResource = req.timeoutInterval
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses + (config.protocolClasses ?? []) }
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: req)
            let capped = data.count > maxBytes ? data.prefix(maxBytes) : data[...]
            let http = response as? HTTPURLResponse
            var headerMap: [String: String] = [:]
            if let fields = http?.allHeaderFields {
                for (k, v) in fields { headerMap[String(describing: k)] = String(describing: v) }
            }
            return HTTPResponse(
                status: http?.statusCode ?? 0,
                body: String(data: Data(capped), encoding: .utf8) ?? "",
                headers: headerMap
            )
        } catch {
            return nil
        }
    }
}
