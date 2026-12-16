import Foundation

/// Callbacks of one upstream attempt. Called on URLSession's delegate queue; implementations hop
/// to their own queue. `decide` must be called exactly once per response.
package protocol AgentPoolUpstreamHandler: AnyObject, Sendable {
    func upstreamResponse(_ response: HTTPURLResponse, decide: @escaping @Sendable (URLSession.ResponseDisposition) -> Void)
    func upstreamData(_ data: Data)
    /// `reused`: the task's last transaction ran on a pooled connection (URLSessionTaskMetrics).
    func upstreamDone(_ error: Error?, reused: Bool)
}

/// Never follow a redirect, for the proxy and the usage probe alike (QA #734 INFO-10): the 3xx is
/// the answer; a Location could carry the Bearer token to another host.
package final class AgentPoolNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    package func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One URLSession per account (errata: B17 replaced): ephemeral, no cookies, no cache, its own
/// connection pool, so one organisation's connection never serves another. Streaming uses the
/// delegate data callbacks (errata C2); the response callback is the replay decision point.
package final class AgentPoolUpstream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: URLSession] = [:]
    private var handlers: [ObjectIdentifier: AgentPoolUpstreamHandler] = [:]
    private var reused: [ObjectIdentifier: Bool] = [:]

    /// A one-off session for the usage probe: the same configuration and the same no-redirect rule.
    package static func probeSession() -> URLSession {
        URLSession(configuration: configuration(), delegate: AgentPoolNoRedirect(), delegateQueue: nil)
    }

    package static func configuration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 900
        return c
    }

    private func session(for accountID: String) -> URLSession {
        lock.withLock {
            if let s = sessions[accountID] { return s }
            let q = OperationQueue()
            q.maxConcurrentOperationCount = 1
            let s = URLSession(configuration: Self.configuration(), delegate: self, delegateQueue: q)
            sessions[accountID] = s
            return s
        }
    }

    /// Start `request` on the account's session; the handler gets every callback of this task.
    package func start(_ request: URLRequest, accountID: String, handler: AgentPoolUpstreamHandler) -> URLSessionDataTask {
        let task = session(for: accountID).dataTask(with: request)
        lock.withLock { handlers[ObjectIdentifier(task)] = handler }
        task.resume()
        return task
    }

    package func hasSession(accountID: String) -> Bool { lock.withLock { sessions[accountID] != nil } }

    /// Drop an account's session (its pooled connections go with it).
    package func drop(accountID: String) {
        lock.withLock { sessions.removeValue(forKey: accountID) }?.invalidateAndCancel()
    }

    /// Stop and quit: every session goes, running tasks cancelled. `graceful` (#1672, Restart): running tasks finish on
    /// the session they hold (finishTasksAndInvalidate); new requests get a fresh session.
    package func invalidateAll(graceful: Bool = false) {
        let all = lock.withLock { () -> [URLSession] in
            defer { sessions.removeAll() }
            return Array(sessions.values)
        }
        all.forEach { graceful ? $0.finishTasksAndInvalidate() : $0.invalidateAndCancel() }
    }

    private func handler(_ task: URLSessionTask) -> AgentPoolUpstreamHandler? {
        lock.withLock { handlers[ObjectIdentifier(task)] }
    }

    // MARK: URLSessionDataDelegate

    package func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let h = handler(dataTask) else { return completionHandler(.cancel) }
        h.upstreamResponse(http, decide: completionHandler)
    }

    package func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handler(dataTask)?.upstreamData(data)
    }

    /// Delivered before didCompleteWithError: whether the attempt ran on a pooled connection.
    package func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let pooled = metrics.transactionMetrics.last?.isReusedConnection == true
        lock.withLock { reused[ObjectIdentifier(task)] = pooled }
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = ObjectIdentifier(task)
        let (h, pooled) = lock.withLock { (handlers.removeValue(forKey: id), reused.removeValue(forKey: id) ?? false) }
        h?.upstreamDone(error, reused: pooled)
    }

    /// Never follow a redirect: the 3xx goes to the client as-is, like the Python proxy (and the
    /// probe, through AgentPoolNoRedirect).
    package func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// A streamed body cannot be re-read; URLSession then fails the task instead of resending.
    package func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        completionHandler(nil)
    }
}
