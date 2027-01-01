import Combine
import Foundation

/// #3537: runs one script of the Process Lab, again and again if wished, never twice at once. Each start makes a new
/// `ProcessLabScriptRun`, and only after the one before has told its end, after which it tells nothing.
///
/// Stop: `mayAct` is false from the moment Stop is pressed, before the script itself has heard it. Nothing is written, held or
/// asked for a script after that. A call asks the `mayAct` of the run it was given, not this one: that is the same as long as
/// its run is the newest, and stays false when a new one has begun.
@MainActor
final class ProcessLabScriptRunner: ObservableObject {
    private(set) var state = ProcessLabScriptState.off
    private(set) var output = ProcessLabScriptOutput()
    /// The box of a script and its help.
    let calls: [ProcessLabScriptCall]

    private let limits: ProcessLabScriptLimits
    private let places: ProcessLabScriptPlaces
    private let time: @MainActor () -> any ProcessLabScriptTime
    private var run: ProcessLabScriptRun?
    /// What the end will be called, once Stop was pressed or the program went: the first of the two.
    private var cause: ProcessLabScriptState?

    init(calls: [ProcessLabScriptCall] = ProcessLabScriptCall.basic, limits: ProcessLabScriptLimits = .init(), places: ProcessLabScriptPlaces = .shared,
         time: @escaping @MainActor () -> any ProcessLabScriptTime = { ProcessLabScriptLiveTime() }) {
        (self.calls, self.limits, self.places, self.time) = (calls, limits, places, time)
    }

    /// The script of a runner that is let go ends too; its place comes back when its thread is done.
    deinit { run?.halt() }

    var mayAct: Bool { run?.mayAct ?? false }

    /// nil when it runs, else why not; then nothing has changed.
    func start(_ text: String) -> String? {
        guard !state.isActive else { return ProcessLabScriptLines.isThere }
        guard text.utf8.count <= limits.text else { return ProcessLabScriptLines.tooLong }
        guard places.take() else { return ProcessLabScriptLines.tooMany }
        objectWillChange.send()
        (state, output, cause) = (.running, ProcessLabScriptOutput(), nil)
        let next = ProcessLabScriptRun(calls: calls, limits: limits, time: time()) { [weak self, places] mail in
            if mail.end != nil { places.giveBack() }
            self?.take(mail)
        }
        run = next
        next.begin(text)
        return nil
    }

    func stop() { end(.stopped) }

    /// The program the script works on is gone.
    func programEnded() { end(.programEnded) }

    private func end(_ word: ProcessLabScriptState) {
        guard state == .running || state == .waiting else { return }
        run?.halt()
        objectWillChange.send()
        (state, cause) = (.stopping, word)
    }

    private func take(_ mail: ProcessLabScriptRun.Mail) {
        var next = state
        switch mail.end {
        case nil: if state != .stopping { next = mail.isWaiting ? .waiting : .running }
        case .ended: next = cause ?? .ended
        case .stopped: next = cause ?? .stopped
        case .failed(let fault): next = cause ?? .failed(fault)
        }
        guard next != state || !mail.output.lines.isEmpty else { return }
        objectWillChange.send()
        state = next
        output.add(mail.output)
        if mail.end != nil { run = nil }
    }
}
