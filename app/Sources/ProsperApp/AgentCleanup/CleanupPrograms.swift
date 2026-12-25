import Darwin
import Foundation
import ProsperEngineKernel

/// #2960: the running programs (`ProcessFolders`) as a source of `CleanupProof`. IT ONLY READS. What the look cannot tell
/// stays "cannot tell", with short words that say which program is in the way and why.
struct CleanupPrograms: CleanupOpenFolders {
    /// nil in a test process: a row that wants an answer brings its own list of programs. Every folder is then missing
    /// from the answer, which counts as in use.
    var calls: ProcessFolders.Calls? = NSClassFromString("XCTestCase") == nil ? .live : nil
    var limit: TimeInterval = 10

    /// One pass for all folders; cancelling the task ends it.
    func look(for folders: [String]) async -> CleanupOpened {
        guard let calls else { return CleanupOpened() }
        let looked = await ProcessFolders.look(for: folders, calls: calls, limit: limit)
        return CleanupOpened(answers: looked.answers.mapValues(Self.open), passedOver: looked.passedOver)
    }

    static func open(_ answer: ProcessFolders.Answer) -> CleanupOpen {
        switch answer {
        case .free: .free
        case .used(let by): .used(by.first.map { .init(pid: $0.pid, program: $0.program, how: words($0.how)) }, count: by.count)
        case .cannotTell(.keepsStarting): .keepsStarting
        case .cannotTell(let why): .cannotTell(words(why))
        }
    }

    private static func words(_ how: ProcessFolders.How) -> String {
        switch how {
        case .folder: "runs in it"
        case .file: "has a file open"
        case .mapped: "has a file loaded"
        }
    }

    private static func words(_ why: ProcessFolders.Why) -> String {
        switch why {
        case .folder: "the folder could not be found"
        case .processList(let code): "the running programs could not be listed (\(words(code)))"
        case .unread(let told): "could not see all that is open in " + inTheWay(told)
        case .keepsStarting: "new programs kept starting during the look"
        case .tooSlow: "looking at the running programs took too long"
        case .cancelled: "stopped before the answer"
        }
    }

    /// The first three programs, those that are not Apple's before the others, each with its reason.
    private static func inTheWay(_ told: ProcessFolders.Told<ProcessFolders.Unread>) -> String {
        var all: [String] = []
        for u in told.first {
            let name = OutsideText.shown(u.program, max: 40)
            let one = "\(name.isEmpty ? "program \(u.pid)" : name) (\(words(u.part)): \(words(u.code)))"
            if !all.contains(one) { all.append(one) }
        }
        return all.prefix(3).joined(separator: ", ") + (all.count > 3 || told.count > told.first.count ? " and others" : "")
    }

    private static func words(_ part: ProcessFolders.Unread.Part) -> String {
        switch part {
        case .process: "the program"
        case .folder: "its folder"
        case .files: "its list of files"
        case .file: "an open file"
        case .mapped: "its loaded files"
        }
    }

    private static func words(_ code: Int32) -> String {
        switch code {
        case 0: "the answer was cut short"
        case EPERM, EACCES: "not allowed"
        default: "error \(code)"
        }
    }
}
