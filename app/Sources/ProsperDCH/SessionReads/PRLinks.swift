import Foundation
import os

// #2699 (docs/prosper-as-library.md section 3 step 11, phase b): the one GitHub pull-request link recognizer. dch's
// `prs.open` rows are judged by its `pullURL` rule (DchSessionMeta.PR.pullURL calls it), and the same rule finds the
// links in any text: a session's transcript tail (ctl sessions.get and the Agents window's open session, only when dch
// sent no `prs` object) or screen text (nothing in Prosper passes screen text to it). Read-only: a transcript is opened
// for reading, its last `windowBytes` only.

/// GitHub pull-request links: the allowlist rule and the text scan built on it.
package enum PRLinks {
    /// Over a transcript (or any text) only the last 256 KiB are read.
    package static let windowBytes = 256 << 10
    /// At most this many links, newest first (dch's own `prs.open` cap).
    package static let maxLinks = 50

    /// #2699: transcript reads (`inTranscript`) in the process: the rows that prove a path does not read one.
    package static let transcriptReads = OSAllocatedUnfairLock(initialState: 0)

    /// A GitHub owner or repo name: ASCII letters, digits and "-_.", never empty, "." or "..".
    package static func isName(_ s: Substring) -> Bool {
        !s.isEmpty && s != "." && s != ".."
            && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }
    }

    /// `url` only when it is exactly `https://github.com/<owner>/<repo>/pull/<digits>`:
    /// no userinfo, port, query or fragment, owner/repo in GitHub's name charset
    /// and within GitHub's lengths (owner 39, repo 100), so the forwarded url is bounded.
    /// Anything else is a label, never opened.
    package static func pullURL(_ url: String) -> URL? {
        guard let c = URLComponents(string: url), c.scheme == "https", c.host == "github.com",
              c.user == nil, c.password == nil, c.port == nil, c.query == nil, c.fragment == nil
        else { return nil }
        let p = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        func name(_ s: Substring) -> Bool { isName(s) }
        guard p.count == 5, p[0].isEmpty, name(p[1]), name(p[2]), p[1].count <= 39, p[2].count <= 100, p[3] == "pull",
              (1...9).contains(p[4].count), p[4].allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        return c.url
    }

    private static let prefix = Data("https://github.com/".utf8)
    /// Bytes past the prefix one link can span: owner 39 + repo 100 + "/pull/" and 9 digits, with room to spare.
    private static let maxRun = 200

    /// A byte of a link's path run: a name byte or "/".
    private static func pathByte(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95 || b == 46 || b == 47
    }

    /// The pull links in the last `windowBytes` of `data`, newest (last in the text) first, de-duplicated, at most
    /// `maxLinks`. A link counts when `https://github.com/<owner>/<repo>/pull/<digits>` passes `pullURL`; what follows
    /// the digits may be a path ("/files"), a fragment, a query or punctuation, never a name character ("12abc" is no
    /// link). A link the window's start cuts is not one.
    package static func find(in data: Data) -> [URL] {
        let text = data.suffix(windowBytes)
        var out: [URL] = [], seen = Set<String>()
        var hi = text.endIndex
        while out.count < maxLinks, let r = text.range(of: prefix, options: .backwards, in: text.startIndex..<hi) {
            hi = r.lowerBound
            var end = r.upperBound
            while end < text.endIndex, end - r.upperBound < maxRun, pathByte(text[end]) { end += 1 }
            guard let u = link(text[r.upperBound..<end]), seen.insert(u.absoluteString).inserted else { continue }
            out.append(u)
        }
        return out
    }

    /// `find(in:)` over text (screen text included): its UTF-8 bytes.
    package static func find(in text: String) -> [URL] { find(in: Data(text.utf8)) }

    /// The link a path run after the prefix starts with, judged by `pullURL`; nil for none.
    private static func link(_ run: Data) -> URL? {
        let parts = String(decoding: run, as: UTF8.self).split(separator: "/", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[2] == "pull" else { return nil }
        let digits = parts[3].prefix { $0.isASCII && $0.isNumber }
        // After the digits: nothing, or "." (a sentence's end, an extension); never a name character.
        if let next = parts[3].dropFirst(digits.count).first, next != "." { return nil }
        if parts.count > 4, digits.count != parts[3].count { return nil }
        return pullURL("https://github.com/\(parts[0])/\(parts[1])/pull/\(digits)")
    }

    /// The pull links in the last `windowBytes` of the transcript at `path` (read-only, one bounded read); [] when it
    /// cannot be read. Non-blocking open, then the type is checked on the opened descriptor: only a regular file is
    /// read, so a path naming a FIFO never waits on a writer (ctl reads it on main).
    package static func inTranscript(path: String) -> [URL] {
        transcriptReads.withLock { $0 += 1 }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { close(fd); return [] }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        do {
            let size = try h.seekToEnd()
            let window = UInt64(windowBytes)
            try h.seek(toOffset: size > window ? size - window : 0)
            return find(in: try h.read(upToCount: windowBytes) ?? Data())
        } catch { return [] }
    }

    /// `newer` then `older`, de-duplicated (the newer place wins), at most `maxLinks`.
    package static func merge(_ newer: [URL], _ older: [URL]) -> [URL] {
        guard !newer.isEmpty else { return older }
        var seen = Set<String>(), out: [URL] = []
        for u in newer + older where seen.insert(u.absoluteString).inserted {
            out.append(u)
            if out.count == maxLinks { break }
        }
        return out
    }

    /// A row for `url` (a `pullURL`) as dch's `prs.open` would hold it: "owner/repo", the number, no title or status.
    package static func pr(_ url: URL) -> DchSessionMeta.PR {
        let p = url.path.split(separator: "/")
        let repo = p.count >= 2 ? "\(p[0])/\(p[1])" : ""
        // At most 9 digits (pullURL's own bound), checked here too: `url` may come from anywhere.
        let num = p.count >= 4 && (1...9).contains(p[3].count) ? Int(p[3]) : nil
        return DchSessionMeta.PR(url: url.absoluteString, repo: repo, num: num, title: "")
    }
}
