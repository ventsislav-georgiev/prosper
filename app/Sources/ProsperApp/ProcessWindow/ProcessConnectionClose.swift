import Darwin
import ProcessHelperAppSide
import ProsperEngineKernel
import StatsCore

/// #3678: closes one connection of the tab Network through the root helper. Only a press in the tab begins it: no command of the control
/// channel, no extension, no notification and no agent.
struct ConnectionClosing: Sendable {
    static let title = "Close Connection", otherSide = "The other side hears of it only when it sends something."

    /// What was under the press: the row can change while the menu is open.
    struct Target: Sendable {
        let row: String, program: FlowProgram, socket: ProcessSocket
    }

    /// Why its program is left alone.
    var refusal: @Sendable (FlowProgram) -> String?
    /// The kernel's id of the connection. nil: it is not certain which one it is.
    var connection: @Sendable (Target) -> UInt64?
    /// nil: it has ended, or macOS does not tell.
    var program: @Sendable (FlowProgram) -> HelperActProgram?
    var run: @MainActor @Sendable (ProcessHelperClient, _ id: UInt64, HelperActProgram) async -> HelperActOutcome

    static let live = ConnectionClosing(
        // By its name alone: whose it is does not matter here.
        refusal: { one in KillProcessSupport.refusal(pid: one.id.pid, name: { _ in one.path ?? one.name }, owner: { _ in geteuid() }) },
        // macOS tells the id of a person's own connections only with the open files, not in the list of the tab.
        connection: { $0.program.user == nil ? $0.socket.connectionID(of: $0.program.id.pid) : $0.socket.connectionID == 0 ? nil : $0.socket.connectionID },
        program: { HelperActProgram.live($0.id.pid, name: $0.name) },
        run: { client, id, program in await HelperActRun(client, .close(id), [program]).start() })

    /// In the middle of a sentence. nil: it can be closed.
    static func refusal(_ socket: ProcessSocket) -> String? {
        if socket.kind != .tcp { return "UDP has no connection that could be closed" }
        if socket.family != .ipv4 { return "macOS lets Prosper close IPv4 connections only" }
        if socket.tcp == .listen { return "it waits for connections and is none itself" }
        return socket.tcp == .established && socket.local != nil && socket.remote != nil ? nil : "it is not established"
    }

    /// - Parameter isFirst: nobody was told of the other side yet.
    static func words(_ outcome: HelperActOutcome, isFirst: Bool) -> String? {
        switch outcome {
        case .results(let all):
            guard let one = all.first else { return nil }
            return one.sentence(.close(0)) + (one.what == .done && isFirst ? " " + otherSide : "")
        case .nothing(.program(let program, let why)):
            let said = switch why {
            case .gone: "This connection of \(program.label) is not there any more."
            case .notAllowed, .protectedProgram: "Prosper leaves the connections of \(program.label) alone: it, or the program it works for, belongs to macOS or protects this Mac, or a running agent session needs it."
            case .usedByAnother: "\(program.label) was not the last program to use this connection, so Prosper leaves it alone."
            case .protectedByMacOS: "macOS does not allow it for \(program.label)."
            default: "This connection of \(program.label) could not be checked."
            }
            return said + " Nothing was done."
        default: return outcome.sentence
        }
    }
}
