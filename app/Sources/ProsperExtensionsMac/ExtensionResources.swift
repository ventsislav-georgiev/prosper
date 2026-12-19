// #2750 (plan #2745 phase 5): the power-assertion half of ExtensionSystemServices.swift's ExtensionResources; the pmset lid half stays in the app (ExtensionLidResources).
import Foundation
import IOKit
import IOKit.pwr_mgt
import os

// MARK: - Per-extension native resource registry (§2.3)

/// Tracks live native resources (power assertions) keyed by
/// extension id, so the host can keep them alive with no VM and tear them ALL down
/// when an extension is disabled, reset, or the app quits — a wedged "disable sleep"
/// can never outlive its owner. Thread-safe (lock-guarded).
package final class ExtensionResources: @unchecked Sendable {

    package static let shared = ExtensionResources()

    private let lock = NSLock()
    /// IOPMAssertion ids keyed by "extID\u{1}assertionKey".
    private var assertions: [String: IOPMAssertionID] = [:]
    /// #1550: the generation whose take holds each key ("extID\u{1}assert.<kind>"); see release(_:owner:).
    private var owners: [String: Int] = [:]
    private let log = Logger(subsystem: "com.prosper.app", category: "ext-resources")
    /// Seams (#1550 rows pass fakes): IOPMAssertionCreateWithName and IOPMAssertionRelease.
    private let createAssertion: (CFString, CFString) -> IOPMAssertionID?
    private let releaseAssertion: (IOPMAssertionID) -> Void

    package init(createAssertion: @escaping (CFString, CFString) -> IOPMAssertionID? = { type, reason in
            var id: IOPMAssertionID = 0
            let r = IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &id)
            return r == kIOReturnSuccess ? id : nil
         },
         releaseAssertion: @escaping (IOPMAssertionID) -> Void = { _ = IOPMAssertionRelease($0) }) {
        self.createAssertion = createAssertion
        self.releaseAssertion = releaseAssertion
    }

    private static func key(_ extID: String, _ name: String) -> String { "\(extID)\u{1}\(name)" }

    // MARK: Power assertions (IOPMAssertionCreateWithName)

    /// Create or release a named idle-sleep assertion for an extension. `kind` is
    /// "display" (PreventUserIdleDisplaySleep) or "system"
    /// (PreventUserIdleSystemSleep). Idempotent per (extID, kind). #1550: an `owner` on records it with the
    /// hold (a held one changes owner); an `owner` off releases only while that owner still holds it.
    package func setAssertion(extID: String, kind: String, on: Bool, owner: Int? = nil) {
        let assertionType = (kind == "system"
            ? kIOPMAssertionTypePreventUserIdleSystemSleep
            : kIOPMAssertionTypePreventUserIdleDisplaySleep) as CFString
        let k = Self.key(extID, "assert.\(kind)")
        lock.lock(); defer { lock.unlock() }
        if on {
            owners[k] = owner
            guard assertions[k] == nil else { return }
            let reason = "Prosper extension \(extID)" as CFString
            if let id = createAssertion(assertionType, reason) { assertions[k] = id }
            else { log.error("IOPMAssertionCreateWithName failed for \(extID, privacy: .public)") }
        } else {
            guard ownedLocked(k, owner) else { return }
            if let id = assertions[k] { releaseAssertion(id); assertions[k] = nil }
        }
    }

    package func holdsAssertion(extID: String, kind: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return assertions[Self.key(extID, "assert.\(kind)")] != nil
    }

    /// #1550: a release with no owner always acts (and clears the owner); one with an owner acts only while that
    /// owner holds the key, so a retired call's undo leaves a live generation's take of the same key alone.
    private func ownedLocked(_ k: String, _ owner: Int?) -> Bool {
        if let owner, owners[k] != owner { return false }
        owners[k] = nil
        return true
    }

    // MARK: Teardown

    /// Release every power assertion owned by one extension. The app's lid half
    /// (ExtensionLidResources.releaseAll) reports the pmset lid override.
    package func releaseAll(extID: String) {
        lock.lock(); defer { lock.unlock() }
        for (k, id) in assertions where k.hasPrefix("\(extID)\u{1}") {
            releaseAssertion(id); assertions[k] = nil
        }
        for k in owners.keys where k.hasPrefix("\(extID)\u{1}") { owners[k] = nil }
    }
}
