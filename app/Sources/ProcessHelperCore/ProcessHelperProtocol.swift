import Foundation

/// #3200: what crosses the border to the root helper. Plain numbers in, a number and bytes out: no text, no path, no array
/// and no class to decode. `HelperCall` says what the numbers mean, `HelperResult` and `HelperFrame` what comes back.
@objc(ProsperProcessHelperProtocol)
package protocol ProcessHelperProtocol {
    /// The version of the helper and its groups of calls, as bits. Answers with the switch off too.
    func helperInfo(reply: @escaping @Sendable (_ version: Int32, _ groups: UInt32) -> Void)

    /// `count`: how many of the four values belong to the call. `data` only with the result 0.
    func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
             reply: @escaping @Sendable (_ result: Int32, _ data: Data?) -> Void)

    /// #3310: turns the reads on, after macOS asked for an administrator (up to two minutes), or off, at once. The four numbers are
    /// a HelperForm; for off they are 0 and not looked at.
    func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (_ result: Int32) -> Void)

    /// #3662, from version 3 on: one call about an action on programs; HelperActCall says what the numbers mean. Ask `helperInfo` for
    /// the group first: an older helper does not know this call at all. `approve` takes as long as the person does, two minutes at most.
    func act(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, fifth: UInt64,
             reply: @escaping @Sendable (_ result: Int32, _ data: Data?) -> Void)
}

package enum ProcessHelper {
    /// The launchd job and its Mach service. bundle.sh writes the same name.
    package static let label = "eu.illegible.prosper.processhelper"
    /// Raised with each change of what the helper answers.
    package static let version: Int32 = 3
}
