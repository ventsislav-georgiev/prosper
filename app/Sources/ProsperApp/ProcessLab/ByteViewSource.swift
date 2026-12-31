import Foundation
import os
import ProcessMemoryCore

/// #3376: where the byte view gets its bytes. It is only ever asked to read. Never called on the main thread.
protocol ByteViewSource: Sendable {
    /// What cannot be read is a hole. Nil: the program ended.
    func read(_ range: ClosedRange<UInt64>) async -> SeenBytes?
}

/// The memory of one program. Its calls can stand still, so they have a queue of their own.
struct ByteViewTarget: ByteViewSource {
    private let target: any TargetMemory
    private let queue = DispatchQueue(label: "byte-view", qos: .userInitiated)

    init(_ target: any TargetMemory) { self.target = target }

    func read(_ range: ClosedRange<UInt64>) async -> SeenBytes? {
        let target = target, isEnded = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                queue.async {
                    // #3387: nobody waits for it any more, so the next one need not either.
                    if isEnded.withLock({ $0 }) { return done.resume(returning: SeenBytes(start: range.lowerBound, bytes: [])) }
                    do throws(ReadFault) {
                        done.resume(returning: try SeenBytes(reading: range, of: target))
                    } catch {
                        done.resume(returning: error == .targetGone ? nil : SeenBytes(holes: range))
                    }
                }
            }
        } onCancel: {
            isEnded.withLock { $0 = true }
        }
    }
}
