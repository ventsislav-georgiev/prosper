import Foundation
import ProcessHelperCore
import Security

/// #3310: the calls into macOS themselves. No test runs them: they change the Mac's rules and put a dialog on the screen.
extension ReadsRightOutside {
    static let live = ReadsRightOutside(
        set: { right, rule in asOurselves { AuthorizationRightSet($0, right.rawValue, rule as CFDictionary, nil, nil, nil) } },
        get: { right in
            var rule: CFDictionary?
            guard AuthorizationRightGet(right.rawValue, &rule) == errAuthorizationSuccess else { return nil }
            return rule as? [String: Any]
        },
        ask: question,
        remove: { right in asOurselves { AuthorizationRightRemove($0, right.rawValue) } })

    /// With an authorization of the helper's own, that of root.
    private static func asOurselves(_ work: (AuthorizationRef) -> OSStatus) -> OSStatus {
        var made: AuthorizationRef?
        let failure = AuthorizationCreate(nil, nil, [], &made)
        guard failure == errAuthorizationSuccess, let made else { return failure == errAuthorizationSuccess ? errAuthorizationInternal : failure }
        defer { AuthorizationFree(made, []) }
        return work(made)
    }

    /// The form of the app gives the window session; the right, the flags and the text are ours.
    @Sendable private static func question(_ wantedRight: HelperRight, _ form: HelperForm, _ prompt: String) -> OSStatus {
        var external = AuthorizationExternalForm(), made: AuthorizationRef?
        guard withUnsafeMutableBytes(of: &external, { form.copy(into: $0) }) else { return errAuthorizationInvalidRef }
        let failure = AuthorizationCreateFromExternalForm(&external, &made)
        guard failure == errAuthorizationSuccess, let made else { return failure == errAuthorizationSuccess ? errAuthorizationInternal : failure }
        defer { AuthorizationFree(made, [.destroyRights]) }
        var text = Array(prompt.utf8)
        return wantedRight.rawValue.withCString { right in
            kAuthorizationEnvironmentPrompt.withCString { promptName in
                text.withUnsafeMutableBytes { bytes in
                    var wanted = AuthorizationItem(name: right, valueLength: 0, value: nil, flags: 0)
                    var shown = AuthorizationItem(name: promptName, valueLength: bytes.count, value: bytes.baseAddress, flags: 0)
                    return withUnsafeMutablePointer(to: &wanted) { wanted in
                        withUnsafeMutablePointer(to: &shown) { shown in
                            var rights = AuthorizationRights(count: 1, items: wanted), environment = AuthorizationEnvironment(count: 1, items: shown)
                            return AuthorizationCopyRights(made, &rights, &environment, [.interactionAllowed, .extendRights], nil)
                        }
                    }
                }
            }
        }
    }
}
