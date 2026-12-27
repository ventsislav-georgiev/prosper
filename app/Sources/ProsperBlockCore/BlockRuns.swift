import ProsperControl

/// The one command at a time of a block: which one runs, how it is stopped, and whether it still is the one. `Run` is what the
/// kind of block keeps of a command. A caller that finds one in `present` refuses its own, or cancels that one first.
@MainActor package final class BlockRuns<Run: AnyObject> {
    /// The way to stop goes with the command it belongs to.
    package var present: Run? { didSet { stop = {} } }
    private var stop: () -> Void = {}

    package init() {}

    /// `run` is the one command of the block until `steps` end. Its caller's end cancels them, and so does `cancel`.
    package func run<Reply: Sendable>(_ run: Run, _ steps: @escaping @MainActor () async throws -> Reply) async throws -> Reply {
        present = run
        defer { end(run) }
        let work = Task { try await steps() }
        stop = { work.cancel() }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    package func cancel() {
        stop()
        present = nil
    }

    /// The end of an older one does not end the present one.
    package func end(_ run: Run) { if present === run { present = nil } }

    /// After every wait of a command: is it still the one that runs, and does its caller still wait?
    package func check(_ run: Run) throws {
        guard present === run else { throw ControlError.gone("the block was closed, or opened again") }
        if Task.isCancelled { throw ControlError.gone("the caller went away") }
    }
}
