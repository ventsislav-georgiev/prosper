import Foundation
import InstructionCore

/// The same of Intel code, whose instructions have no fixed length: each one is read by `InstructionReader`.
enum ImageUsesIntel {
    /// The longest instruction.
    static let longest = 15

    /// One function. Behind bytes that are no instruction nothing can be trusted: the rest of the function is left out.
    static func read(_ bytes: ArraySlice<UInt8>, at address: UInt64, stop: () -> Bool,
                     _ found: ImageUsesArm.Found) throws(InstructionRefusal) {
        var at = bytes.startIndex
        while at < bytes.endIndex {
            let end = min(at + InstructionReader.mostBytes, bytes.endIndex), isLast = end == bytes.endIndex
            let first = address &+ UInt64(at - bytes.startIndex)
            var used = 0
            for one in try InstructionReader.read(Array(bytes[at..<end]), at: first, as: .x86_64, stop: stop) {
                // One at the end of a block may go on in the next.
                if !isLast, end - at - used < longest { break }
                guard one.kind != .unreadable else { return }
                if let target = one.target {
                    switch one.kind {
                    case .call: found(one.address, target, .call)
                    case .jump: found(one.address, target, .jump)
                    case .conditionalJump: found(one.address, target, .conditionalJump)
                    default: break
                    }
                }
                if let place = one.dataAddress { found(one.address, place, .data) }
                used += one.length
            }
            guard used > 0 else { return }
            at += used
        }
    }
}
