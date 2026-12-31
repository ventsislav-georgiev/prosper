import Foundation
import ProsperAppStageCore

/// #3460: a long text goes out in parts, each only after the one before is known to have gone in.
package enum AppTyping {
    /// In units of UTF-16.
    package static let mostUnits = 500
    /// One event carries one sign, of at most so many units (StageText.canBeTyped).
    static let mostOfOne = 20

    package enum Problem: Error, Equatable, Sendable {
        case empty, breaks, sign
        package var words: String {
            switch self {
            case .empty: "there is no text to type"
            case .breaks: "the text holds a Return or a Tab, which are keys: say whether to press them or to type a space for each; nothing was sent"
            case .sign: "the text holds a character that cannot be typed; nothing was sent"
            }
        }
    }

    /// How one part ended.
    package enum End: Equatable, Sendable {
        case arrived
        /// So many of its characters went in, and then it ended.
        case partly(Int, why: String)
        /// Nothing of it went out.
        case notSent(why: String)
        case unknown
    }

    package struct Typed: Equatable, Sendable {
        package enum Why: Equatable, Sendable { case done, stopped(String), unknown }
        /// Characters that are known to be in, of so many.
        package let known: Int, total: Int
        package let why: Why

        /// `code` nil: all of it is in.
        package var code: String? { switch why { case .done: nil; case .stopped: "stopped"; case .unknown: "unknown" } }
        package var words: String {
            switch why {
            case .done: "all \(total) characters are in"
            case .stopped(let why): "\(known) of \(total) characters are in, then it ended: \(why)"
            case .unknown: "\(known) of \(total) characters are known to be in, and nobody knows about the ones after them; nothing more was sent and nothing is sent again, so look at the field first"
            }
        }
    }

    /// What is typed: every line end is one "\n". Thrown before anything is sent.
    package static func ready(_ text: String, _ breaks: AppBreaks) throws(Problem) -> String {
        var out = ""
        for sign in text {
            let isReturn = sign.isNewline, isBreak = isReturn || sign == "\t"
            if isBreak, breaks == .refuse { throw .breaks }
            if isBreak { out.append(breaks == .spaces ? " " : isReturn ? "\n" : "\t"); continue }
            guard sign.utf16.count <= mostOfOne, sign.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control && !(0xF700...0xF747).contains($0.value) })
            else { throw .sign }
            out.append(sign)
        }
        if out.isEmpty { throw .empty }
        return out
    }

    /// The next part, never ended inside a sign. `endsAtBreaks`: it also ends after a Return or a Tab. nil: one sign alone is
    /// longer than a part.
    static func first(of text: Substring, most: Int = mostUnits, endsAtBreaks: Bool) -> String? {
        var part = "", units = 0
        for sign in text {
            let size = sign.utf16.count
            guard size <= most else { return nil }
            if units + size > most { break }
            part.append(sign)
            units += size
            if endsAtBreaks, sign.isNewline || sign == "\t" { break }
        }
        return part
    }

    /// `send` types one part and says how it ended. It asks the rule and the allowance again before it does, with `act(for:)`.
    /// `isInTextArea` (AppScene) is asked before each part: elsewhere a Return or a Tab can press a button or go to another
    /// field, so what comes after it is another act (#3474).
    package static func type(_ text: String, _ breaks: AppBreaks, isInTextArea: @Sendable () async -> Bool, send: @Sendable (String) async -> End) async throws(Problem) -> Typed {
        let text = try ready(text, breaks), total = text.count
        var known = 0, rest = text[...]
        while !rest.isEmpty {
            let isInTextArea = await isInTextArea()
            guard let part = first(of: rest, endsAtBreaks: !isInTextArea) else { throw .sign }
            rest = rest.dropFirst(part.count)
            if Task.isCancelled { return Typed(known: known, total: total, why: .stopped("the caller went away")) }
            switch await send(part) {
            case .arrived: known += part.count
            case .partly(let count, let why): return Typed(known: known + min(max(count, 0), part.count), total: total, why: .stopped(why))
            case .notSent(let why): return Typed(known: known, total: total, why: .stopped(why))
            case .unknown: return Typed(known: known, total: total, why: .unknown)
            }
        }
        return Typed(known: known, total: total, why: .done)
    }

    package static func act(for part: String) -> AppAct { .text(hasReturn: part.contains(where: \.isNewline), hasTab: part.contains("\t")) }
}

extension AppTyping.End {
    /// What the helper's answer to one part says. The helper looks where the cursor is before each key; it does not read the
    /// field afterwards.
    package init(_ reply: Result<StageAnswer, StageTrouble>, part: String) {
        switch reply {
        case .success(.done(let count)): self = Int(count) == part.count ? .arrived : .unknown
        case .success(.partly(let count, let why)): self = .partly(Int(min(count, UInt32(StageText.most))), why: why.words)
        case .success: self = .unknown
        case .failure(.refused(let why)): self = .notSent(why: why.words)
        // Both are said before a request leaves; every other trouble can come while it is on its way.
        case .failure(.notOpen): self = .notSent(why: StageTrouble.notOpen.words)
        case .failure(.tooManyRequests): self = .notSent(why: StageTrouble.tooManyRequests.words)
        case .failure: self = .unknown
        }
    }
}
