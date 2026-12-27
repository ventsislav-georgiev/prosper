import Darwin
import Foundation

/// #3109: what the helper says after `ask`. Everything but a picture goes out at once or the pipe counts as broken, as before
/// (StagePipe.send). A picture is longer than the pipe holds: it goes out in pieces, as Prosper reads, and whatever is said
/// meanwhile waits behind it. Nobody waits in here: `push` sends what fits and comes back.
///
/// The last byte of a picture is a mark, written only once all the others are out: 0, or why the picture does not count.
///
/// On the server's queue only.
final class StageOutbox {
    private struct Part { var bytes: [UInt8]; let isPicture: Bool }
    private var parts: [Part] = []
    /// Bytes of the first part that are out.
    private var sent = 0
    /// From the start of a picture for `limit` seconds; what is not out by then never will be.
    private var patientUntil = -Double.infinity
    private var isBroken = false
    private let limit: Double
    /// The number of the picture that is not out whole.
    private(set) var picture: UInt32?
    /// Asked once, right before the mark. Not nil: the picture does not count.
    var verdict: () -> StageRefusal? = { nil }

    init(limit: Double) { self.limit = limit }

    var isEmpty: Bool { parts.isEmpty }

    /// false: the pipe is broken, and stays so. One picture at a time (StageApps).
    func send(_ message: StageMessage, to pipe: Int32, at now: Double) -> Bool {
        guard !isBroken else { return false }
        var isPicture = false
        if case .answer(let number, .picture) = message {
            (isPicture, picture, patientUntil) = (true, number, now + limit)
        } else if parts.isEmpty, now >= patientUntil {
            return StagePipe.send(message, to: pipe)
        }
        parts.append(Part(bytes: StageWire.frame(message), isPicture: isPicture))
        guard parts.reduce(0, { $0 + ($1.isPicture ? 0 : $1.bytes.count) }) <= Int(StageWire.room) else { return fail() }
        return push(to: pipe, at: now)
    }

    /// Sends what fits, at most what the pipe holds, so that a quick reader does not keep the queue either.
    func push(to pipe: Int32, at now: Double) -> Bool {
        guard !isBroken else { return false }
        var left = Int(StageWire.room)
        while !parts.isEmpty, left > 0 {
            let count = parts[0].bytes.count, isPicture = parts[0].isPicture
            if isPicture, sent == count - 1, parts[0].bytes[count - 1] == 0, let why = verdict() { parts[0].bytes[count - 1] = why.rawValue }
            let end = min(sent + left, isPicture && sent < count - 1 ? count - 1 : count), start = sent
            let (n, error) = parts[0].bytes.withUnsafeBytes { bytes in
                let n = Darwin.send(pipe, bytes.baseAddress.map { $0 + start }, end - start, 0)
                return (n, errno)
            }
            guard n > 0 else {
                guard n < 0, [EAGAIN, EINTR, ENOBUFS].contains(error) else { return fail() }
                break
            }
            sent += n
            left -= n
            guard sent == count else { continue }
            parts.removeFirst()
            sent = 0
            if isPicture { picture = nil }
        }
        return parts.isEmpty || now < patientUntil ? true : fail()
    }

    /// The picture does not count: what is not out yet goes as zeros, and the mark says why.
    func withdraw(_ why: StageRefusal) {
        guard let i = parts.firstIndex(where: \.isPicture), let mark = parts[i].bytes.indices.last, parts[i].bytes[mark] == 0 else { return }
        let from = max(i == 0 ? sent : 0, StageWire.pictureHead)
        if from < mark { parts[i].bytes.withUnsafeMutableBytes { _ = memset($0.baseAddress.map { $0 + from }, 0, mark - from) } }
        parts[i].bytes[mark] = why.rawValue
    }

    /// Nothing goes out any more.
    func close() { _ = fail() }

    private func fail() -> Bool {
        (parts, sent, picture, isBroken) = ([], 0, nil, true)
        return false
    }
}
