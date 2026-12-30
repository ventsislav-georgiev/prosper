import Foundation
import ProsperTerminal
import ProsperDCH

/// #1480: a file path in a terminal link (Cmd-click) opens in the Text Viewer, never in another app.
/// `resolve` is pure (text + the session's folder + a home seam -> a standardized file URL);
/// `isViewable` is the one disk check (an existing regular file, symlinks followed, a text document, not executable).
enum AgentTerminalFileLink {
    private static let trailing = CharacterSet(charactersIn: ".,;:)]'\"\u{2019}\u{201D}")

    static func resolve(_ link: String, cwd: String?, home: String) -> URL? {
        cleaned(link).flatMap { join($0, cwd: cwd, home: home) }
    }

    /// A cleaned text as a standardized file URL: ~ under home, absolute as is, relative under `cwd`.
    private static func join(_ text: String, cwd: String?, home: String) -> URL? {
        let path: String
        if text == "~" || text.hasPrefix("~/") {
            guard home.hasPrefix("/") else { return nil }
            path = home + text.dropFirst()
        } else if text.hasPrefix("/") {
            path = text
        } else {
            guard let cwd, cwd.hasPrefix("/") else { return nil }   // never Prosper's own folder
            path = cwd + "/" + text
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    /// The link's path text: a file URL decoded once, trailing punctuation and a ":line[:col]" off. Nil: nothing left.
    static func cleaned(_ link: String) -> String? {
        var text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("file:") {
            // URL.path decodes the percent-encoding once.
            guard let u = URL(string: text), u.isFileURL else { return nil }
            text = u.path
        }
        text = strip(text)
        if let r = text.range(of: #"(:\d+){1,2}$"#, options: .regularExpression) { text.removeSubrange(r) }
        text = strip(text)
        guard !text.isEmpty, !text.unicodeScalars.contains("\0") else { return nil }
        return text
    }

    /// #2484: where a link may point, in the order open() checks them (pure; isViewable is the one disk step). An
    /// absolute or ~ path: itself alone. A relative one: the session folder's join; then each of the session's X-ray
    /// file refs (`refs`, absolute, newest first) whose path ends with the text's components (whole components:
    /// "a/b.txt" never matches ".../xa/b.txt"; a text with ".." matches no ref); then the transcript's latest cwd's join
    /// when it differs from the session folder. Duplicates once, first place kept.
    static func candidates(_ link: String, cwd: String?, home: String, refs: [String], transcriptCwd: String?) -> [URL] {
        guard let text = cleaned(link) else { return [] }
        if text == "~" || text.hasPrefix("~/") || text.hasPrefix("/") { return join(text, cwd: nil, home: home).map { [$0] } ?? [] }
        var out: [URL] = []
        if let u = join(text, cwd: cwd, home: home) { out.append(u) }
        let rel = text.split(separator: "/").map(String.init).filter { $0 != "." }
        if !rel.isEmpty, !rel.contains("..") {
            for r in refs where r.hasPrefix("/") {
                let u = URL(fileURLWithPath: r).standardizedFileURL, comps = u.pathComponents
                if comps.count > rel.count, Array(comps.suffix(rel.count)) == rel { out.append(u) }
            }
        }
        if let t = transcriptCwd, t.hasPrefix("/"),
           cwd.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) != URL(fileURLWithPath: t).standardizedFileURL.path,
           let u = join(text, cwd: t, home: home) { out.append(u) }
        var seen = Set<String>()
        return out.filter { seen.insert($0.path).inserted }
    }

    /// #2484: the absolute paths of `refs`' file refs (dch keys a file `file:/<absolute>`), newest mention first.
    static func filePaths(_ refs: XrayRefs?) -> [String] {
        (refs?.ordered ?? []).compactMap { e in
            e.shape == .file && e.key.hasPrefix("file:/") ? String(e.key.dropFirst(5)) : nil
        }
    }

    private static func strip(_ s: String) -> String {
        var t = Substring(s)
        while let l = t.unicodeScalars.last, trailing.contains(l) { t = t.dropLast() }
        return String(t)
    }

    /// #1724: a link-shaped token on a viewport line: its text and its cells (a wide character takes two). #2697: the
    /// host view's type (ProsperTerminal), which reads it through its linkToken hook.
    typealias Token = AgentTerminalLinkToken

    /// Extensions a bare name needs to count as a path ("CHANGELOG.md"); a name with a "/" needs none.
    static let textExtensions: Set<String> = TextViewerRouting.markdownExtensions.union([
        "txt", "log", "json", "jsonl", "toml", "yaml", "yml", "xml", "csv", "ini", "conf", "env", "diff", "patch", "sql",
        "swift", "js", "mjs", "cjs", "ts", "tsx", "jsx", "py", "rb", "go", "rs", "sh", "zsh", "c", "h", "cpp", "java", "kt", "css",
    ])
    private static let opening = CharacterSet(charactersIn: "([{<'\"`\u{2018}\u{201C}")
    private static let closing = trailing.union(CharacterSet(charactersIn: "}>`"))
    private static let pathChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-/~+@%:_"))

    /// #1724: the link under grid column `col` of a viewport line, by shape only (no disk): a web, mail or file URL, or a
    /// path (a "/" in it, or a name with a known text extension), quotes and trailing punctuation off. Nil on prose. Pure.
    static func token(atColumn col: Int, in line: String) -> Token? {
        guard col >= 0 else { return nil }
        var n = 0, lo = line.startIndex, loCol = 0, hi = line.endIndex
        for i in line.indices {
            let w = XrayRefSpans.cells(line[i...i])
            if line[i].isWhitespace {
                if n > col { hi = i; break }   // the word before this space covers col (or col was a space: loCol > col)
                (lo, loCol) = (line.index(after: i), n + w)
            }
            n += w
        }
        while lo < hi, let u = line[lo].unicodeScalars.first, opening.contains(u) {
            loCol += XrayRefSpans.cells(line[lo...lo]); lo = line.index(after: lo)
        }
        while lo < hi, let u = line[line.index(before: hi)].unicodeScalars.last, closing.contains(u) { hi = line.index(before: hi) }
        let text = String(line[lo..<hi]), cells = XrayRefSpans.cells(line[lo..<hi])
        guard col >= loCol, col < loCol + cells, shaped(text) else { return nil }
        return Token(text: text, col: loCol, cells: cells)
    }

    /// A URL, a rooted path, a path with an extension in its last name, or a bare name with a known text extension.
    static func shaped(_ t: String) -> Bool {
        let l = t.lowercased()
        for p in ["http://", "https://", "file://", "mailto:"] where l.hasPrefix(p) { return l.count > p.count }
        guard t.unicodeScalars.allSatisfy(pathChars.contains), t.contains(where: \.isLetter), !t.contains("//") else { return false }
        let name = t.replacingOccurrences(of: #"(:\d+){1,2}$"#, with: "", options: .regularExpression)
        let last = (name as NSString).lastPathComponent, ext = (last as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, last.count > ext.count + 1 else {   // no extension: only a rooted path ("and/or" is prose)
            return ["/", "~/", "./", "../"].contains { name.hasPrefix($0) }   // #3340: "~/x/build/" too, a folder
        }
        return name.contains("/") || textExtensions.contains(ext)
    }

    static func isViewable(_ url: URL) -> Bool {
        let real = url.resolvingSymlinksInPath()
        guard let v = try? real.resourceValues(forKeys: [.isRegularFileKey]), v.isRegularFile == true,
              !FileManager.default.isExecutableFile(atPath: real.path) else { return false }
        return TextViewerRouting.isDocument(real)   // the target decides, never the link name (QA s1)
    }

    /// #3340: what Finder does with a path that is no viewable file.
    enum InFinder: Equatable, Sendable {
        /// A plain folder: its window.
        case folder(URL)
        /// A package (.app, .prefPane) or any other file: selected where it lies, never opened or started.
        case selected(URL)
    }
    enum Other: Equatable, Sendable {
        case inFinder(InFinder)
        /// A device, a socket, a pipe.
        case odd
    }

    /// #3340: the first of `files` that Finder can show, else that one is something odd; nil: none is there. Disk: off main.
    static func other(_ files: [URL]) -> Other? {
        let found = files.compactMap(look)
        return found.first { $0 != .odd } ?? found.first
    }

    /// A symbolic link is judged by its target; one that leads nowhere is not there.
    private static func look(_ url: URL) -> Other? {
        let real = url.resolvingSymlinksInPath()
        var s = stat()
        guard stat(real.path, &s) == 0 else { return nil }
        switch s.st_mode & S_IFMT {
        case S_IFREG: return .inFinder(.selected(url))
        case S_IFDIR:   // not known: as a package
            let package = (try? real.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? true
            return .inFinder(package ? .selected(url) : .folder(real))
        default: return .odd
        }
    }
}
