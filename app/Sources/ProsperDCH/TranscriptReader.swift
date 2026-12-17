import Foundation
import ProsperEngineKernel

// #2709 (docs/prosper-as-library.md section 2.2, DCH `TranscriptReader`; section 3 step 9b3): a session's pull requests
// as a host sees them, labels and URLs only, over the host's dch: the `prs.open` list dch carries on the session's
// `--ls-json` row (`meta.prs`, written by the kit's dch-bridge; DchSessionMeta's decode and its PR rules). No
// transcript is opened and no transcript path or session id reaches a host.
//
// Not shipped: `entries(session:tail:)`. dch has no read of the transcript itself (its X-ray reads are an outline,
// chapters and refs), so entries need the transcript path dch puts on the `--ls-json` row and the decoder that reads
// it (AgentTranscriptMapping and TranscriptDecoder, both ProsperApp's): a move of the Agents window's decoder, not a
// thin wrapper (#2709 report). For the same reason `prs` has no transcript fallback (sessions.get scans the transcript
// when dch has no PR record): with no record it answers nil, unknown.

/// One open pull request of a session: its label and, when it is a GitHub pull URL, the URL.
public struct SessionPR: Equatable, Sendable {
    /// "prosper#12": the repo's name and the number.
    public let label: String
    /// `https://github.com/<owner>/<repo>/pull/<n>` only (PRLinks.pullURL's rule); nil for anything else: a label only.
    public let url: URL?
}

/// A session's pull requests (docs 2.2). Reached from a started engine (`engine.transcriptReader`).
public struct TranscriptReader: Sendable {
    /// The host's dch.
    package let backend: DchBackend

    package init(backend: DchBackend) { self.backend = backend }

    /// The session's open pull requests as dch's record lists them (newest first, at most 50): one `dch --ls-json` in
    /// the row's socket dir, the row of the same name. [] when the record says none; nil when unknown: dch did not
    /// answer, the session is not listed, or its row carries no `prs` record (the kit's dch-bridge off, an older writer).
    /// A record row with neither a GitHub pull URL nor a repo and number has no label and is left out.
    public func prs(session: SessionRow) -> [SessionPR]? {
        guard let row = backend.list(dir: session.dir)?.first(where: { $0.name == session.name }),
              let meta = row.meta, meta.hasPRs else { return nil }
        return meta.openPRs.compactMap { pr in pr.label.map { SessionPR(label: $0, url: pr.pullURL) } }
    }
}
