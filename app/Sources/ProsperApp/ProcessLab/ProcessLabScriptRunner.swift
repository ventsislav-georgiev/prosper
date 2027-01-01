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

    /// #3545: what the calls work on. nil: none of them needs a program.
    private let world: (any ProcessLabScriptWorld)?
    private let limits: ProcessLabScriptLimits
    private let places: ProcessLabScriptPlaces
    private let time: @MainActor () -> any ProcessLabScriptTime
    private var run: ProcessLabScriptRun?
    /// What the end will be called, once Stop was pressed or the program went: the first of the two.
    private var cause: ProcessLabScriptState?

    init(calls: [ProcessLabScriptCall] = ProcessLabScriptCall.basic, world: (any ProcessLabScriptWorld)? = nil, limits: ProcessLabScriptLimits = .init(), places: ProcessLabScriptPlaces = .shared,
         time: @escaping @MainActor () -> any ProcessLabScriptTime = { ProcessLabScriptLiveTime() }) {
        (self.calls, self.world, self.limits, self.places, self.time) = (calls, world, limits, places, time)
        world?.onEnd = { [weak self] in self?.programEnded() }
    }

    /// The script of a runner that is let go ends too; its place comes back when its thread is done.
    deinit { run?.halt() }

    var mayAct: Bool { run?.mayAct ?? false }

    /// nil when it runs, else why not; then nothing has changed. `name`: as the person calls it; its questions say it.
    func start(_ text: String, name: String = "") -> String? {
        guard !state.isActive else { return ProcessLabScriptLines.isThere }
        guard text.utf8.count <= limits.text else { return ProcessLabScriptLines.tooLong }
        let program = world?.program
        guard world == nil || program != nil else { return ProcessLabScriptWords.noProgram }
        guard places.take() else { return ProcessLabScriptLines.tooMany }
        objectWillChange.send()
        (state, output, cause) = (.running, ProcessLabScriptOutput(), nil)
        let next = ProcessLabScriptRun(calls: calls, limits: limits, time: time(), name: name, program: program) { [weak self, places, world] mail in
            if mail.end != nil {
                places.giveBack()
                world?.runEnded()
            }
            self?.take(mail)
        }
        run = next
        next.begin(text)
        return nil
    }

    /// Forgets what was printed until now.
    func clearOutput() {
        objectWillChange.send()
        output = ProcessLabScriptOutput()
    }

    func stop() { end(.stopped) }

    /// The program the script works on is gone, or another one is opened.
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
