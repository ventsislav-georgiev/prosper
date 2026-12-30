import ProcessHelperCore
import Security

/// #3310: an empty AuthorizationRef for one question: it holds no right and asks nobody. Its form tells the helper in whose window
/// session macOS shows the dialog. A test gives its own.
struct HelperPermit: Sendable {
    let form: HelperForm
    let free: @Sendable () -> Void

    /// nil: macOS made none.
    @Sendable static func make() -> HelperPermit? {
        var made: AuthorizationRef?, external = AuthorizationExternalForm()
        guard AuthorizationCreate(nil, nil, [], &made) == errAuthorizationSuccess, let made else { return nil }
        nonisolated(unsafe) let ref = made      // freed once, after its last use
        guard AuthorizationMakeExternalForm(ref, &external) == errAuthorizationSuccess,
              let form = withUnsafeBytes(of: external, { HelperForm($0) }) else {
            AuthorizationFree(ref, [.destroyRights])
            return nil
        }
        return HelperPermit(form: form, free: { AuthorizationFree(ref, [.destroyRights]) })
    }
}
