import Foundation
import ProsperEngineKernel

/// #2967: what is said before, during and after a removal, and of what was removed. Every text from outside goes through
/// OutsideText. What git or the system said stands between quotation marks behind the name of who said it, so that none of
/// it reads as advice of ours. No switch over outcomes has a default.
enum CleanupRemoveWords {
    static let historyUnread = "History could not be read, so it is not known whether an ended session needs it"

    // MARK: Pieces

    /// One line, and no quotation mark in it that could end the quote.
    static func quoted(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let shown = CleanupWords.shown(line, 400).replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
        return "“\(shown)”"
    }

    /// Words of our own that can hold some of the system's.
    private static func why(_ text: String) -> String { CleanupWords.shown(text, 300) }

    /// The engine hands on one text, whether the act said it or the look at the disk that follows.
    private static func from(_ text: String, copy: Bool) -> String {
        " Said by \(copy ? "git" : "the Trash") or by the check after it: \(quoted(text))."
    }

    // MARK: Before the yes

    static func yes(_ v: CleanupVerdict) -> String { isCopy(v) ? "Remove" : "Move to Trash" }

    static func isCopy(_ v: CleanupVerdict) -> Bool { v.item.kind == .workCopy }

    /// `changed`: what is not as it was shown before.
    static func lines(_ v: CleanupVerdict, changed: [CleanupVerdict.Change] = [], now: Date) -> [String] {
        let act = isCopy(v)
            ? ["Git removes this folder for good. It does NOT go to the Trash.",
               v.item.branch == nil ? "Its commits stay in the repository." : "Its branch and commits stay in the repository."]
            : ["It goes to the Trash. Its space is free only when the Trash is emptied."]
        return (changed.isEmpty ? [] : [self.changed(changed)])
            + [CleanupWords.path(v.item.path), CleanupWords.kind(v.item.kind) + ", " + CleanupWords.size(v.judged.measure) + "."]
            + act + [CleanupWords.lost(v.lost)] + weigh(v, now)
    }

    /// What does not speak against it by itself, in the words of the row. A running session comes first, so that the cut of
    /// a long list never hides one.
    private static func weigh(_ v: CleanupVerdict, _ now: Date) -> [String] {
        let live = v.use.findings.filter { $0.live && $0.how == .named }, rest = v.use.findings.filter { !($0.live && $0.how == .named) }
        return CleanupWords.capped((live + rest).map { CleanupWords.finding($0, item: v.item.path, now: now) })
            + v.use.outside.map { CleanupWords.outside($0, item: v.item.path, now: now) }
            + (v.passedOver > 0 ? [CleanupWords.programs(v)] : [])
    }

    static func changed(_ what: [CleanupVerdict.Change]) -> String {
        let names = what.map { c in
            switch c {
            case .folder: "the folder itself or its repository"
            case .branch: "its branch"
            case .commit: "its commit"
            case .size: "its size"
            case .lastChange: "its last change"
            case .lost: "what would be lost"
            case .sessions: "the sessions or conversations that know it"
            case .answer: "whether it looks unused"
            }
        }
        return "Nothing was removed yet, because it is not as it was shown. Different now: " + names.joined(separator: ", ") + "."
    }

    // MARK: After it

    static func refused(_ r: CleanupRefused) -> String {
        switch r {
        case .notOffered: "Nothing was removed: it does not look unused."
        case .busy: "Nothing was removed: another folder is being removed right now. Try again when that is done."
        case .stopped: "Nothing was removed: it was stopped in time."
        case .cannotTell(let text): "Nothing was removed: \(why(text))."
        case .noLog(let text): "Nothing was removed: no folder is removed without its line in the log, and there was none. The reason: \(why(text))."
        }
    }

    static let kept = "Nothing was removed: something speaks against it now."
    static let keptStarting = "Nothing was removed: new programs kept starting while it was looked at, so it is not known whether one uses it. This passes; try again."

    static func ended(_ e: CleanupEnd, _ v: CleanupVerdict, noEnd: String?) -> String {
        let copy = isCopy(v), it = CleanupWords.path(v.item.path) + ", " + CleanupWords.size(v.judged.measure) + "."
        let what = switch e {
        case .removed(let note): "Removed by git: " + it + gitSaid(note)
        case .trashed(let at): "Moved to the Trash: \(it) It is there as \(CleanupWords.path(at)). Its space is free only when the Trash is emptied."
        case .left(let text): left + from(text, copy: copy)
        case .half(let text): half + from(text, copy: copy)
        case .cannotTell(let text, let at):
            unknown + from(text, copy: copy) + (at.map { " The Trash said it put it here: \(CleanupWords.path($0))." } ?? "")
        }
        return what + (noEnd.map { " How it ended could not be written to the log (\(why($0))), so the list of what was removed calls it not finished." } ?? "")
    }

    private static let left = "It was not removed and is there as before."
    private static let half = "The folder is still there, but it may be damaged: a part of it may be gone, or git may no longer know it."
    private static let unknown = "It is not known where the folder is now, and it may be damaged."
    private static func gitSaid(_ note: String?) -> String { note.map { " Git said: \(quoted($0))." } ?? "" }

    /// All that went since the look. A sum that is too large stays the largest number.
    static func total(_ all: [CleanupFinder.Measure?]) -> String {
        let bytes = all.reduce(Int64(0)) { sum, m in
            let (n, over) = sum.addingReportingOverflow(max(m?.bytes ?? 0, 0))
            return over ? .max : n
        }
        let sum = CleanupFinder.Measure(bytes: bytes, atLeast: all.contains { $0?.atLeast ?? true })
        return "\(all.count) folders since this look, \(CleanupWords.size(sum)) in all."
    }

    // MARK: What was removed

    static func what(_ s: CleanupRecord.Line) -> String {
        let text = s.kind ?? ""
        let kind = text == "work copy" ? CleanupWords.kind(.workCopy) : CleanupBuild(rawValue: text).map { CleanupWords.kind(.build($0)) }
            ?? "Folder of a kind this version does not know"
        return "\(kind): \(CleanupWords.path(s.path ?? "")), \(CleanupWords.size(s.bytes.map { CleanupFinder.Measure(bytes: $0) }))"
    }

    static func when(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    static let notFinished = "Not finished: Prosper ended, or the log could not be written, before it said how it went."

    static func result(_ e: CleanupRecord.Entry) -> String {
        guard let end = e.end else { return notFinished }
        let note = end.note.map { from($0, copy: e.start.kind == "work copy") } ?? ""
        return switch end.result {   // the words of CleanupEnd.written
        case "removed": "Removed by git." + gitSaid(end.note)
        case "trashed": "Moved to the Trash."
        case "left": left + note
        case "half": half + note
        case "cannotTell": unknown + note
        default: "The log says how it went with a word this version does not know: \(quoted(end.result ?? ""))."
        }
    }

    /// nil: there is a shell line, and it can be used as it is.
    static func noBack(_ e: CleanupRecord.Entry) -> String? {
        guard e.start.kind == "work copy" else { return "No command brings a build folder back; the next build makes a new one." }
        if e.end?.result == "left" { return "No command is needed: it is still there." }
        guard let back = e.start.back else {
            return "There is no command that brings it back: \(e.start.noBack.map(why) ?? "the log does not say why")."
        }
        // The log never writes one with a sign that is not seen, like a line end; somebody else may have.
        return CleanupRecord.quoted(back) == nil ? "There is no command that brings it back: the one in the log holds a sign that is not seen." : nil
    }

    /// Two paths and a branch, each quote in them written with four signs.
    static func command(_ back: String) -> String { OutsideText.shown(back, max: 10_000) }

    static func more(_ n: Int) -> String? { n > 0 ? "And \(n) more." : nil }

    static func unread(_ read: CleanupRecord.Read) -> String? {
        if let failed = read.failed { return "The log of what was removed could not be read: \(why(failed))." }
        return read.passedOver > 0 ? "\(CleanupWords.count(read.passedOver, "line")) of the log could not be read and \(read.passedOver == 1 ? "is" : "are") not shown here." : nil
    }
}
