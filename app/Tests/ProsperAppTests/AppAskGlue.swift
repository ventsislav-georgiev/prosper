import AppKit
import ProsperAppBlock
import ProsperControl
@testable import ProsperApp

/// #3449: the rule of app blocks, its window and its list together. It lies with the tests because nothing in Prosper may reach
/// the rule yet: #3064 moves it to the app as it is.
@MainActor final class AppAskGlue {
    let window: AppAskWindow, leaves: AppLeaves

    init(_ person: AppPerson, sessionName: @escaping @MainActor (CallerSession.Master) -> String,
         icon: @escaping @MainActor (String?, String?) async -> CGImage? = AppAskIcon.live) {
        var asked: [AppQuestion.ID: AppQuestion] = [:], known: [String: AppKept] = [:]
        /// What the rows of the running sessions stand for.
        var used: [AppLeaves.Running.ID: AppQuestion] = [:]
        let leaves = AppLeaves(read: {
            switch await person.kept() {
            case nil: return .off
            case .success(let apps):
                let rows = apps.map { AppLeaves.Kept(bundleID: $0.bundleID, maker: $0.team, app: AppWords.quoted($0.name), since: $0.since) }
                known = Dictionary(zip(rows.map(\.id), apps)) { $1 }
                return .kept(rows)
            case .failure(let problem): return .unreadable(problem.sentence)
            }
        }, takeBack: { app in
            let done: AppPerson.TakenBack
            if let app {
                guard let one = known[app.id] else { return nil }   // no longer in the list
                done = await person.takeBack(one)
            } else { done = await person.takeBackAll() }
            if case .onlyUntilProsperEnds(let problem) = done { return problem.sentence }
            return nil
        }, end: { leave in
            if let question = used[leave.id] { person.takeBack(question.who, of: question.session) }
        }, icon: icon)
        let stopped: @MainActor (String, Set<String>) -> Void = { session, apps in
            for app in apps { used[AppLeaves.Running.id(session, app)] = nil }
            leaves.stopped(session: session, apps: apps)
        }
        let window = AppAskWindow { id, answer, isOwnBuild in
            guard let question = asked[id] else { return .over() }
            // It is there before the answer is kept, so that whatever ends it meanwhile also takes it away.
            let leave = Self.leave(question, sessionName(question.session))
            if answer != .no {
                used[leave.id] = question
                leaves.allowed(leave)
            }
            let said = await person.answer(id, answer == .no ? .dontAllow : answer == .always ? .always : .thisSession, isOwnBuild: isOwnBuild)
            var isForSession = answer == .thisSession && said == .done
            if case .onlyThisSession = said { isForSession = true }
            if !isForSession { stopped(leave.session, [leave.appID]) }
            await leaves.changed()
            switch said {
            case .done, .tooLate: return .over()
            case .onlyThisSession(let problem): return .over("Allowed for this session only. " + problem.sentence)
            case .never(let why): return .over(why.sentence)
            case .tickTheBox, .notOffered: return asked[id] == nil ? .over() : .open   // it may have ended while the list was read
            }
        }
        (self.window, self.leaves) = (window, leaves)
        person.listen { event in
            switch event {
            case .asked(let question):
                asked[question.id] = question
                window.ask(Self.ask(question))
            case .closed(let id, _):
                asked[id] = nil
                window.gone(id)
            case .stopped(let session, let apps):
                stopped(Self.name(session), Set(apps.map { "\($0)" }))
                Task { await leaves.changed() }
            }
        }
    }

    static func ask(_ question: AppQuestion) -> AppAsk {
        AppAsk(id: question.id, app: question.app, place: question.place, maker: question.maker, titleParts: question.titleParts, sentences: question.sentences,
               warnings: Set(question.lines.compactMap(AppWords.sentence)), ownBuildBox: question.ownBuildBox, mayKeep: question.mayKeep)
    }
    private static func name(_ session: CallerSession.Master) -> String { "\(session.pid) \(session.start)" }
    private static func leave(_ question: AppQuestion, _ sessionName: String) -> AppLeaves.Running {
        .init(session: name(question.session), appID: "\(question.who)", app: question.app, place: question.place, maker: question.maker,
              sessionName: AppWords.quoted(sessionName))
    }
}
