// SPDX-License-Identifier: GPL-3.0-or-later
//
// #2672: the terminal stream helper docs/extension-api-v2.md section 3 names, over the section 5 ops. One attached
// stream: its output in order (decoded), resyncs, the credit acks, input, focus, resize and detach. No UI: the
// extension renders `updates` with its own terminal.

import Foundation

public actor ProsperTerminalStream {
    /// What the stream gives its reader.
    public enum Update: Sendable, Equatable {
        /// One output chunk's bytes, in order.
        case output(Data)
        /// The host dropped its buffer (the reader fell 4 MiB behind) and reattached; dch's redraw comes next.
        case resync
    }

    /// The ack cadence: received bytes are acknowledged once this many are unacknowledged, a quarter of the host's
    /// 1 MiB credit (§5), so the host never runs out of credit while the reader keeps up, and a busy stream costs one
    /// ack per 256 KiB rather than one per chunk.
    public static let ackEvery = ProsperExtensionLimits.terminalUnackedMaxBytes / 4

    public nonisolated let id: String
    public nonisolated let session: String
    public nonisolated let mode: TerminalMode
    /// Output and resyncs, in order. Ends at `detach()`, when the host says the stream is gone, or when the
    /// connection ends.
    public nonisolated let updates: AsyncStream<Update>
    public private(set) var cols: Int
    public private(set) var rows: Int
    /// Bytes received and not acknowledged yet.
    public private(set) var unacked = 0
    public private(set) var ended = false

    private let client: ProsperExtensionClient
    private let continuation: AsyncStream<Update>.Continuation
    private var acking = false

    init(client: ProsperExtensionClient, size: TerminalSize, session: String, mode: TerminalMode) {
        self.client = client
        id = size.stream
        cols = size.cols
        rows = size.rows
        self.session = session
        self.mode = mode
        (updates, continuation) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .unbounded)
    }

    /// Attaches to `session` (`terminal.attach`) on `client`'s connection and starts reading its pushes. Throws the
    /// attach's error (`not_granted`, `out_of_scope`, `rate_limited`, `unsupported`, ...).
    public static func attach(client: ProsperExtensionClient, session: String, cols: Int, rows: Int,
                              mode: TerminalMode = .passive) async throws -> ProsperTerminalStream {
        let (size, pushes) = try await client.openTerminal(session: session, cols: cols, rows: rows, mode: mode)
        let stream = ProsperTerminalStream(client: client, size: size, session: session, mode: mode)
        await stream.read(pushes)
        return stream
    }

    private func read(_ pushes: AsyncStream<ProsperExtensionClient.TerminalPush>) {
        // Holds self strongly (QA q1736 r1): a caller keeping only `updates` still gets acks and a finish; the Task
        // ends when `pushes` finishes (detach or the connection's end), so the cycle does not outlive the stream.
        Task {
            for await p in pushes { await self.take(p) }
            await self.finish()
        }
    }

    func take(_ push: ProsperExtensionClient.TerminalPush) async {
        guard !ended else { return }
        switch push {
        case .resync:
            // The host keeps its unacknowledged count across a reattach, so what was received stays to be acked.
            continuation.yield(.resync)
        case .output(let out):
            guard let bytes = out.bytes, !bytes.isEmpty else { return }
            continuation.yield(.output(bytes))
            unacked += bytes.count
            if unacked >= Self.ackEvery { await ack() }
        }
    }

    /// Acknowledges every received byte not acknowledged yet (the cadence calls it; a reader may call it too, for
    /// example before it pauses). A `not_found` ends the stream (its client exited on the host); another refusal drops
    /// the count (sending it again would be refused again); a transport failure keeps it for the next ack.
    public func ack() async {
        let n = unacked
        guard n > 0, !ended, !acking else { return }
        acking = true
        defer { acking = false }
        do {
            _ = try await client.terminalAck(stream: id, bytes: n)
            unacked -= n
        } catch ProsperExtensionError.host(let e) where e.code == .notFound {
            await finish()
        } catch is ProsperExtensionError {
            unacked -= n
        } catch {
            // kept: the next ack sends it
        }
    }

    /// Bytes for the session (an active stream with the focus gate open; otherwise the host drops them).
    @discardableResult
    public func input(_ bytes: Data) async throws -> TerminalWritten {
        try await client.terminalInput(stream: id, bytes: bytes)
    }

    /// The extension's pane of this (active) stream became, or stopped being, focused in a key window.
    @discardableResult
    public func focus(_ focused: Bool) async throws -> TerminalFocus {
        try await client.terminalFocus(stream: id, focused: focused)
    }

    /// The pane's size; kept here once the host applied it.
    @discardableResult
    public func resize(cols: Int, rows: Int) async throws -> TerminalSize {
        let size = try await client.terminalResize(stream: id, cols: cols, rows: rows)
        self.cols = size.cols
        self.rows = size.rows
        return size
    }

    /// Ends the stream on the host (`terminal.detach`, freeing its slot) and here. The local end happens whatever the
    /// host answered, so a throw (`not_found`: already gone) still leaves no reader behind.
    public func detach() async throws {
        guard !ended else { return }
        do {
            _ = try await client.terminalDetach(stream: id)
        } catch {
            await finish()
            throw error
        }
        await finish()
    }

    private func finish() async {
        guard !ended else { return }
        ended = true
        continuation.finish()
        await client.endTerminal(id)
    }
}
