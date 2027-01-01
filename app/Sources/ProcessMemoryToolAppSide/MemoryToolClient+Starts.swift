import Foundation
import ProcessMemoryCore
import ProcessMemoryToolCore

/// #3617: a file the tool handed over, closed when this goes. `LabHanded` stays in here: the app hears the size and nothing else.
package final class MemoryHeldFile: MemoryStartFile {
    let handed: LabHanded
    package var size: UInt64 { handed.size }
    package init(_ handed: LabHanded) { self.handed = handed }
}

extension MemoryToolClient: MemoryStartsTool {
    package func handMap(_ address: UInt64, _ answer: @escaping @Sendable (Result<any MemoryStartFile, MemoryNo>) -> Void) { call(.handMap(address)) { answer(Self.file($0)) } }
    package func handPaths(_ answer: @escaping @Sendable (Result<any MemoryStartFile, MemoryNo>) -> Void) { call(.handPaths) { answer(Self.file($0)) } }

    package func takeStart(_ number: Int, address: UInt64, _ file: any MemoryStartFile, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        guard let file = file as? MemoryHeldFile else { return answer(.failure(.cannotTake)) }
        takeStart(number, address: address, file.handed, answer)
    }
    package func takePaths(_ file: any MemoryStartFile, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        guard let file = file as? MemoryHeldFile else { return answer(.failure(.cannotTake)) }
        takePaths(file.handed, answer)
    }
    package func letGoStarts(restToo: Bool, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) { call(.letGoStarts(restToo: restToo)) { answer(MemoryAnswer.of($0)) } }

    private static func file(_ reply: Reply) -> Result<any MemoryStartFile, MemoryNo> {
        if case .success(.handed(let handed)) = reply { return .success(MemoryHeldFile(handed)) }
        // Any other word than a refusal ended the tool before it came here (fits).
        if case .failure(let no) = MemoryAnswer.of(reply) { return .failure(no) }
        return .failure(.cannotHand)
    }
}
