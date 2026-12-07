import Darwin
import Foundation

// #1106 (design #1105 D1): load, decode and detect one text file. A document is untrusted input:
// the limits are checked on the opened descriptor before the bytes are read whole, a FIFO or a
// directory is refused without a blocking open, and nothing is written. #2453: a file over maxBytes is read up to
// maxBytes only and shown as its head, read-only.

struct TextViewerDocument: Equatable {
    enum Encoding: Equatable { case utf8, utf8BOM, utf16LE, utf16BE, lossy }
    enum LineEnding: Equatable { case none, lf, crlf, cr, mixed }
    enum Refusal: Error, Equatable {
        case missing, unreadable, notRegular, tooLarge, binary

        var message: String {
            switch self {
            case .missing: "This file is not there any more."
            case .unreadable: "Prosper cannot read this file."
            case .notRegular: "This is not a regular file (a folder, a pipe or a device)."
            case .tooLarge: "This file is over 16 MiB."
            case .binary: "This file looks binary (it holds a NUL byte)."
            }
        }
    }

    static let maxBytes = 16 << 20
    /// D1: a NUL in this many leading bytes (code units for UTF-16) means binary.
    static let sniffBytes = 8 << 10

    let text: String
    let encoding: Encoding
    let lineEnding: LineEnding
    /// R1108-q3: what the load opened, for a save to compare: the path as TextFileWriter.resolve gives it (the same rule the save
    /// resolves by), the device and inode from the fstat of the descriptor read. Nil from decode alone.
    struct Identity: Equatable, Sendable { let path: String; let device: dev_t; let inode: ino_t }
    var identity: Identity? = nil
    /// What is shown, not where it came from (R1108-r5-a): the same bytes from a new inode are the same document, so a reload
    /// keeps the shown text; the window keeps the latest identity apart (TextViewerModel.identity).
    static func == (a: Self, b: Self) -> Bool {
        a.text == b.text && a.encoding == b.encoding && a.lineEnding == b.lineEnding && a.truncatedFrom == b.truncatedFrom
    }
    /// #2453: the file's real size when it is over maxBytes and only its head was read (up to its last line end within
    /// maxBytes); nil when the whole file was read.
    var truncatedFrom: Int64? = nil
    /// Why the document cannot be edited or saved, or nil: invalid UTF-8 shown through a lossy decode (D1), or a head
    /// (#2453): a save would write the head over the whole file and cut it.
    var readOnlyReason: String? {
        if truncatedFrom != nil { return Self.headReadOnly }
        return encoding == .lossy ? "Not UTF-8: shown read-only" : nil
    }
    var readOnly: Bool { readOnlyReason != nil }
    static let headReadOnly = "Over 16 MiB: only its start is read, read-only"

    /// Reads `url` (following a symlink to its target). Never blocks on a FIFO: O_NONBLOCK on the
    /// open, then the type and size from fstat on that same descriptor, before any read.
    /// R1162-2: links are followed on purpose (the person chose this path, and a resolved path can keep a
    /// system link such as /var); what is protected is the opened file's type and size, not its name.
    static func load(_ url: URL) -> Result<TextViewerDocument, Refusal> { load(url, beforeOpen: {}) }

    /// R1108-r5-b: resolve first, then open that path without following its end, so the identity names the file read: no
    /// window between what is read and what is recorded. Where resolve refuses a path open accepts (a relative path, a link
    /// target that is not UTF-8, a 32-link chain) or the end became a link meanwhile, today's open runs with no identity (a
    /// save is then unchecked). `beforeOpen` is a test seam: called between a resolve and the open that follows it: once, twice when the first open failed with ELOOP.
    static func load(_ url: URL, beforeOpen: () -> Void) -> Result<TextViewerDocument, Refusal> {
        func attempt() -> (fd: Int32, resolved: String?, err: Int32) {
            let resolved = try? TextFileWriter.resolve(url.path).get()
            beforeOpen()
            let fd = resolved.map { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW) } ?? -1
            return (fd, resolved, errno)
        }
        // R1108-r6-a: ELOOP from the resolved open means the end became a link after the resolve: one more resolve-then-open
        // (the seam runs again), never a third; any other failure, or a second one, takes the plain open below.
        var (fd, resolved, err) = attempt()
        if fd < 0, resolved != nil, err == ELOOP { (fd, resolved, err) = attempt() }
        let path = fd >= 0 ? resolved : nil
        if fd < 0 { fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC); err = errno }
        guard fd >= 0 else { return .failure(err == ENOENT || err == ENOTDIR ? .missing : .unreadable) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return .failure(.unreadable) }
        guard st.st_mode & S_IFMT == S_IFREG else { return .failure(.notRegular) }
        guard st.st_size >= 0 else { return .failure(.tooLarge) }
        // #2453: over the limit, at most maxBytes are read (never the whole file), cut back to the last line end in them.
        let over = st.st_size > Int64(maxBytes)
        guard var data = readAll(fd, size: over ? maxBytes : Int(st.st_size)) else { return .failure(.unreadable) }
        // Shrank under the limit since the fstat (fewer bytes than asked): what was read is the whole file.
        let head = over && data.count == maxBytes
        if head {
            guard let cut = headLength(data) else { return .failure(.tooLarge) }   // no line end: refused as before
            data = data.prefix(cut)
        }
        let opened = path.map { Identity(path: $0, device: st.st_dev, inode: st.st_ino) }
        return decode(data).map { var d = $0; d.identity = opened; d.truncatedFrom = head ? st.st_size : nil; return d }
    }

    /// #2453: how many leading bytes of a file's head to keep: up to and with its last line end, so no line and no
    /// character is split (0x0A is never inside a UTF-8 sequence; with a UTF-16 mark, the last whole U+000A unit). Nil
    /// when there is none.
    static func headLength(_ bytes: Data) -> Int? {   // from index 0, as readAll gives it
        guard bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) else {
            return bytes.lastIndex(of: 0x0A).map { $0 + 1 }
        }
        let newline: (UInt8, UInt8) = bytes[0] == 0xFF ? (0x0A, 0) : (0, 0x0A)
        var i = bytes.count - 2 - bytes.count % 2   // the last whole unit after the mark
        while i >= 2 {
            if (bytes[i], bytes[i + 1]) == newline { return i + 2 }
            i -= 2
        }
        return nil
    }

    /// At most `size` bytes (the fstat size, already checked to be in 0...maxBytes, or maxBytes for a head): a file that grows
    /// while it is read (a log) is cut at the size it had, never read past the limit.
    static func readAll(_ fd: Int32, size: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: size)
        var total = 0
        while total < size {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + total, size - total) }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }   // shrank since the fstat
            total += n
        }
        return Data(buf[0..<total])
    }

    /// Pure: bytes to a document or the binary refusal.
    static func decode(_ data: Data) -> Result<TextViewerDocument, Refusal> {
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            let little = bytes[0] == 0xFF
            let body = Array(bytes.dropFirst(2))
            let units = stride(from: 0, to: body.count - 1, by: 2).map { i in
                little ? UInt16(body[i]) | UInt16(body[i + 1]) << 8 : UInt16(body[i]) << 8 | UInt16(body[i + 1])
            }
            // The NUL rule on code units: a UTF-16 file has a zero byte in every ASCII character.
            if units.prefix(sniffBytes / 2).contains(0) { return .failure(.binary) }
            // Valid only when every unit round-trips: an odd byte or a lone surrogate (shown as U+FFFD)
            // makes the file lossy and read-only (R1118-8).
            let text = String(decoding: units, as: UTF16.self)
            let valid = body.count % 2 == 0 && text.utf16.elementsEqual(units)
            return .success(make(text, valid ? (little ? .utf16LE : .utf16BE) : .lossy))
        }
        if bytes.prefix(sniffBytes).contains(0) { return .failure(.binary) }
        let bom = bytes.starts(with: [0xEF, 0xBB, 0xBF])
        let body = bom ? Array(bytes.dropFirst(3)) : bytes
        // Strict: valid only when the text gives the bytes back. Unlike String(data:encoding:), a second leading mark
        // stays in the text, so a save writes it back (R1108-bom2). Invalid bytes show as U+FFFD, read-only (D1).
        let text = String(decoding: body, as: UTF8.self)
        return .success(make(text, text.utf8.elementsEqual(body) ? (bom ? .utf8BOM : .utf8) : .lossy))
    }

    private static func make(_ text: String, _ encoding: Encoding) -> TextViewerDocument {
        TextViewerDocument(text: text, encoding: encoding, lineEnding: lineEnding(of: text))
    }

    /// LF, CRLF, CR, mixed, or none; read on the decoded text.
    static func lineEnding(of text: String) -> LineEnding {
        var lf = false, crlf = false, cr = false
        var prevCR = false
        for b in text.utf8 {
            if b == 0x0A { if prevCR { crlf = true } else { lf = true } }
            else if prevCR { cr = true }
            prevCR = b == 0x0D
        }
        if prevCR { cr = true }
        switch (lf, crlf, cr) {
        case (false, false, false): return .none
        case (true, false, false): return .lf
        case (false, true, false): return .crlf
        case (false, false, true): return .cr
        default: return .mixed
        }
    }
}
