/// #3305: whom each side of the wire talks to, by the code signature. Here is all that both have in common. Foundation throws an
/// Objective-C exception on a malformed text, so there are these two constants only, and a test compiles each.
package enum ProcessHelperSignature {
    /// Prosper itself. The helper asks for its version too (ProcessHelperClientRule).
    package static let app = of("eu.illegible.prosper")
    /// The helper. bundle.sh signs it with its label as the identifier.
    package static let helper = of(ProcessHelper.label)

    /// Our team, with the two marks of a Developer ID certificate: a build signed for development, or by ourselves, does not
    /// meet it.
    private static func of(_ identifier: String) -> String {
        "identifier \"\(identifier)\" and anchor apple generic"
        + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        + " and certificate leaf[subject.OU] = \"V5XV3994L8\""
    }
}
