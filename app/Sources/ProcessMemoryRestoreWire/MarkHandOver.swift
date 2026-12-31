import Foundation
import ProcessMemoryRestore
import ProsperAppStageCore

// #3416: how the clean-up process gets the port of the target, as steps in one order. Ports are plain numbers here, 0 is none.
//
// 1. The tool lays a service port into its third registered slot, starts the clean-up process and clears the slot.
// 2. The clean-up process proves the tool, puts one question to the service port, and asks on the pipe.
// 3. The tool proves the clean-up process on the pipe. Only then it takes the question, compares the token that macOS put into
//    it with the one proven, answers once with the control port and gives the service port up.
// 4. The tool's first word says whose port that is, and the clean-up process asks the port itself.
//
// Nobody polls: the question is there before the pipe's `ask`, and the answer before the tool's `take`.
// Any other order is the end of it (`broken`). It is never begun anew.

/// The tool's calls. None waits.
package protocol MarkServicePorts: AnyObject {
    /// A port to be asked at.
    func make() -> UInt32
    /// The third registered slot, which a child inherits at its start.
    func setSlot(_ port: UInt32) -> Bool
    /// Takes the next question out of the service port. The audit token of the asker, as macOS wrote it.
    func question() -> Data?
    /// To the question taken last.
    func answer(_ port: UInt32) -> Bool
    func drop(_ port: UInt32)
}

package final class MarkPortGiver {
    package enum Step: Equatable, Sendable { case new, laid, started, given, broken }
    package private(set) var step = Step.new
    private let ports: any MarkServicePorts, control: UInt32
    private var service: UInt32 = 0, isSlotFull = false

    package init(control: UInt32, ports: any MarkServicePorts) { (self.control, self.ports) = (control, ports) }
    deinit { stop() }

    /// Right before the clean-up process is started. S2: what lies in the slot is never the control port.
    package func lay() -> Bool {
        guard step == .new, control != 0 else { return fail() }
        service = ports.make()
        guard service != 0, service != control else {
            service = 0   // not ours to drop
            return fail()
        }
        isSlotFull = true
        guard ports.setSlot(service) else { return fail() }
        step = .laid
        return true
    }

    /// Right after it was started, or not.
    package func started() -> Bool {
        guard step == .laid, clear() else { return fail() }
        step = .started
        return true
    }

    /// One question, one answer.
    package func give(to cleaner: StageProven) -> Bool {
        guard step == .started, let token = ports.question(), cleaner.isToken(token), ports.question() == nil, ports.answer(control) else { return fail() }
        step = .given
        drop()
        return true
    }

    /// Nothing is given from here on.
    package func stop() { if step != .given { _ = fail() } }

    private func clear() -> Bool {
        guard isSlotFull else { return true }
        guard ports.setSlot(0) else { return false }
        isSlotFull = false
        return true
    }
    private func drop() {
        if service != 0 { ports.drop(service) }
        service = 0
    }
    private func fail() -> Bool {
        step = .broken
        _ = clear()
        drop()
        return false
    }
}

/// The clean-up process's calls. None waits.
package protocol MarkAskedPorts: AnyObject {
    /// One question to the port in the third registered slot, which is then given back.
    func ask() -> Bool
    /// Takes the next answer. 0: one without a port.
    func answer() -> UInt32?
    /// Asked of the port itself.
    func identity(of port: UInt32) -> MarkIdentity?
    func giveBack(_ port: UInt32)
}

package final class MarkPortTaker {
    package enum Step: Equatable, Sendable { case new, asked, taken, broken }
    package enum Take: Equatable, Sendable { case right(UInt32), wrongTarget, broken }
    package private(set) var step = Step.new
    private let ports: any MarkAskedPorts

    package init(ports: any MarkAskedPorts) { self.ports = ports }

    /// The tool is proven.
    package func ask() -> Bool {
        guard step == .new, ports.ask() else {
            step = .broken
            return false
        }
        step = .asked
        return true
    }

    /// The tool's first word, once. The answer is there by then. Whose the port is says the port, not the tool. After `right`
    /// it belongs to whoever works with it; in every other case it went back.
    package func take(_ identity: MarkIdentity) -> Take {
        let isInOrder = step == .asked
        step = .broken
        guard isInOrder, let port = ports.answer(), port != 0 else { return .broken }
        if let second = ports.answer() {
            ports.giveBack(port)
            if second != 0 { ports.giveBack(second) }
            return .broken
        }
        guard ports.identity(of: port) == identity else {
            ports.giveBack(port)
            return .wrongTarget
        }
        step = .taken
        return .right(port)
    }
}
