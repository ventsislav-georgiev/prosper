/// #2950: whether the person has one block. It belongs to the owner of the block, so a new view, a crash or the end of the
/// session changes nothing. Only what the person does takes it, and only their `giveBack` gives it back.
@MainActor package final class BlockTaking {
    package private(set) var isOn = false
    /// Goes up with every act of the person that takes the page, also while they have it.
    package private(set) var count = 0
    /// How often the person gave it back: a command that waited meanwhile stops.
    package private(set) var given = 0
    /// The page was free and is taken now.
    package var began: @MainActor () -> Void = {}
    /// #2968: `isOn` is another now, whatever the reason.
    package var changed: @MainActor () -> Void = {}

    package init() {}

    /// True: it was free.
    package func take() -> Bool {
        count += 1
        if isOn { return false }
        isOn = true
        changed()
        began()
        return true
    }

    /// The press was a selection, or no agent may use the block any more.
    package func letGo() {
        guard isOn else { return }
        isOn = false
        changed()
    }

    package func giveBack(as number: Int?) -> Bool {
        guard isOn, number == nil || number == count else { return false }
        (isOn, given) = (false, given + 1)
        changed()
        return true
    }
}
