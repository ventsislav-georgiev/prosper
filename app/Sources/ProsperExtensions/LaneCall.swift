import Foundation

// #2731 (#2687 phase 4): moved from ExtensionRegistry.swift; ExtensionHost.awaitSync reads LaneCall.current.

/// #1569 (X7 c): one lane call an X-ray ref card may drop. drop() refuses it before it starts and cancels every host
/// wait it is in (ExtensionHost.awaitSync's task: host.process.run's group kill); `failed` keeps why the handler threw.
package final class LaneCall: @unchecked Sendable {
    private let lock = NSLock()
    private var dropped = false
    private var failure: String?
    private var cancels: [Int: @Sendable () -> Void] = [:]
    private var next = 0

    package init() {}

    package var isDropped: Bool { lock.withLock { dropped } }
    package var failed: String? { lock.withLock { failure } }
    package func fail(_ why: String) { lock.withLock { if failure == nil { failure = why } } }

    package func drop() {
        let c: [@Sendable () -> Void] = lock.withLock {
            dropped = true
            defer { cancels = [:] }
            return Array(cancels.values)
        }
        c.forEach { $0() }
    }

    /// Keeps `cancel` while a host call waits; a call already dropped is cancelled at once (nil token).
    package func watch(_ cancel: @escaping @Sendable () -> Void) -> Int? {
        let token: Int? = lock.withLock {
            guard !dropped else { return nil }
            next += 1
            cancels[next] = cancel
            return next
        }
        if token == nil { cancel() }
        return token
    }

    package func unwatch(_ token: Int?) { if let token { lock.withLock { _ = cancels.removeValue(forKey: token) } } }

    private static let key = "eu.illegible.prosper.laneCall"

    /// #1569 (v2.1 7.3): the host's fixed shim around an xref handler, defined again before each call (so an extension
    /// that replaced it gets it back). The handler gets the decoded table {text, parts, dir, session, host}; nil or an empty
    /// table is no card; any other non-table, or a throw, fails the card; a table goes back as JSON.
    package static let shimName = "__prosper_xref"
    package static let shim = """
        function __prosper_xref(name, s)
          local f = rawget(_G, name)
          if type(f) ~= "function" then error("the handler " .. tostring(name) .. " is not a function", 0) end
          local r = f(host.json.decode(s))
          if r == nil then return nil end
          if type(r) ~= "table" then error("the handler returned a " .. type(r) .. ", not a table", 0) end
          if next(r) == nil then return nil end
          return host.json.encode(r)
        end
        """
    /// The call the lane thread runs now (set by `with` around the handler; nil for every other lane call).
    package static var current: LaneCall? { Thread.current.threadDictionary[key] as? LaneCall }

    package static func with<T>(_ call: LaneCall?, _ body: () throws -> T) rethrows -> T {
        guard let call else { return try body() }
        Thread.current.threadDictionary[key] = call
        defer { Thread.current.threadDictionary[key] = nil }
        return try body()
    }
}
