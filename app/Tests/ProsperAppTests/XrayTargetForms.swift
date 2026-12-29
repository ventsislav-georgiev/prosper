import Foundation
@testable import ProsperApp
@testable import ProsperDCH

// #3281: short forms for rows. The product's builders all take the dch's version (`dch:`) and its targets of another Mac
// are made of a host and a name, so no call can forget either; a row that is not about them says neither.
extension XrayTarget {
    /// `dir` nil: another Mac's session, written "host:name" (split at the last ":", so an IPv6 host stays whole).
    init(name: String, dir: String?, record: Bool = false) {
        if let dir {
            self.init(name: name, dir: dir, record: record)
        } else if let i = name.lastIndex(of: ":"),
                  let far = XrayTarget(host: String(name[..<i]), name: String(name[name.index(after: i)...])) {
            self = far
            self.record = record
        } else {
            self.init(name: name, dir: "", record: record)
        }
    }

    func args(_ form: String) -> [String] { args(form, dch: nil) }
    var chaptersArgs: [String] { chaptersArgs(dch: nil) }
    func searchArgs(_ text: String, scope: String? = nil) -> [String] { searchArgs(text, scope: scope, dch: nil) }
    func chapterArgs(_ anchor: String) -> [String] { chapterArgs(anchor, dch: nil) }
    func refArgs(_ text: String, scope: String = "project") -> [String] { refArgs(text, scope: scope, dch: nil) }
    func lightArgs(_ text: String, budget: Int) -> [String] { lightArgs(text, budget: budget, dch: nil) }
    func sinceArgs(_ since: Date) -> [String] { sinceArgs(since, dch: nil) }
    func answerArgs(_ qid: String, notify: String) -> [String] { answerArgs(qid, notify: notify, dch: nil) }
    func followArgs(tasks: Bool, schedules: Bool = false) -> [String] { followArgs(tasks: tasks, schedules: schedules, dch: nil) }
}
