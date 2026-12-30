import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3189: dch's list of other Macs' sessions, both forms, and the limits on every value of it. No model, no view, no child.
final class AgentRemoteListTests: XCTestCase {
    typealias Remote = AgentSidebar.Remote
    typealias Group = AgentRemoteList.Group
    typealias Host = AgentRemoteList.Host

    static let now: TimeInterval = 1_767_000_120
    static func parse(_ json: String) -> AgentRemoteList? { AgentRemoteList.parse(Data(json.utf8), now: now) }

    // MARK: 1. dch 1.305.0's own output, byte for byte (made-up hosts)

    static let withHosts = #"""
    {"sessions":[{"name":"old-box","alias":"","host":"laptop","state":"idle","stale":false,"cwd":"/Users/sam"},{"name":"api-server","alias":"API server","host":"studio","state":"working","stale":false,"harness":"Add rate limits","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":2,"meta_epoch":1767000030,"questions":1,"schedules":1,"shells":2,"meta":{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}},"group":"Backend","group_manual":"Backend","block":{"type":"review","title":"Review of 7","beside":"docs-site"},"agent":"claude","cwd":"/Users/sam/code/api"},{"name":"docs-site","alias":"","host":"studio","state":"idle","stale":false,"harness":"Docs site","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":0,"meta_epoch":1767000030,"questions":0,"schedules":0,"shells":0,"meta":{},"group":null,"group_manual":null,"block":null,"agent":"claude","cwd":"/Users/sam/code/docs"}],"hosts":[{"host":"laptop","stale":false},{"host":"mini","stale":false,"groups":[],"groups_updated":1767000000},{"host":"studio","stale":false,"groups":[{"id":"g-backend","name":"Backend","pattern":"^api-","color":"#3B82F6"},{"id":"g-docs","name":"Docs","pattern":"^docs"}],"groups_updated":1767000000}]}
    """#

    static let withoutFlag = #"""
    [{"name":"old-box","alias":"","host":"laptop","state":"idle","stale":false,"cwd":"/Users/sam"},{"name":"api-server","alias":"API server","host":"studio","state":"working","stale":false,"harness":"Add rate limits","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":2,"meta_epoch":1767000030,"questions":1,"schedules":1,"shells":2,"meta":{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}},"group":"Backend","group_manual":"Backend","block":{"type":"review","title":"Review of 7","beside":"docs-site"},"agent":"claude","cwd":"/Users/sam/code/api"},{"name":"docs-site","alias":"","host":"studio","state":"idle","stale":false,"harness":"Docs site","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":0,"meta_epoch":1767000030,"questions":0,"schedules":0,"shells":0,"meta":{},"group":null,"group_manual":null,"block":null,"agent":"claude","cwd":"/Users/sam/code/docs"}]
    """#

    static let follow = #"""
    {"sessions":[{"name":"old-box","alias":"","host":"laptop","state":"idle","stale":false,"cwd":"/Users/sam"},{"name":"api-server","alias":"API server","host":"studio","state":"working","stale":false,"harness":"Add rate limits","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":2,"meta_epoch":1767000030,"questions":1,"schedules":1,"shells":2,"meta":{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}},"group":"Backend","group_manual":"Backend","block":{"type":"review","title":"Review of 7","beside":"docs-site"},"agent":"claude","cwd":"/Users/sam/code/api"}],"hosts":[{"host":"laptop","stale":false},{"host":"studio","stale":false}]}
    {"sessions":[{"name":"old-box","alias":"","host":"laptop","state":"idle","stale":false,"cwd":"/Users/sam"},{"name":"api-server","alias":"API server","host":"studio","state":"working","stale":false,"harness":"Add rate limits","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":2,"meta_epoch":1767000030,"questions":1,"schedules":1,"shells":2,"meta":{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}},"group":"Backend","group_manual":"Backend","block":{"type":"review","title":"Review of 7","beside":"docs-site"},"agent":"claude","cwd":"/Users/sam/code/api"}],"hosts":[{"host":"laptop","stale":false},{"host":"studio","stale":false,"groups":[{"id":"g-backend","name":"Backend","pattern":"^api-","color":"#3B82F6"},{"id":"g-docs","name":"Docs","pattern":"^docs"}],"groups_updated":1767000000}]}
    {"sessions":[{"name":"old-box","alias":"","host":"laptop","state":"idle","stale":false,"cwd":"/Users/sam"},{"name":"api-server","alias":"API server","host":"studio","state":"working","stale":false,"harness":"Add rate limits","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":2,"meta_epoch":1767000030,"questions":1,"schedules":1,"shells":2,"meta":{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}},"group":"Backend","group_manual":"Backend","block":{"type":"review","title":"Review of 7","beside":"docs-site"},"agent":"claude","cwd":"/Users/sam/code/api"}],"hosts":[{"host":"laptop","stale":false},{"host":"studio","stale":false,"groups":[{"id":"g-backend","name":"Services","pattern":"^api-","color":"#3B82F6"},{"id":"g-docs","name":"Docs","pattern":"^docs"}],"groups_updated":1767000100}]}
    {"sessions":[{"name":"old-box","alias":"","host":"laptop","state":"idle","stale":false,"cwd":"/Users/sam"},{"name":"api-server","alias":"API server","host":"studio","state":"working","stale":true,"harness":"Add rate limits","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":2,"meta_epoch":1767000030,"questions":1,"schedules":1,"shells":2,"meta":{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}},"group":"Backend","group_manual":"Backend","block":{"type":"review","title":"Review of 7","beside":"docs-site"},"agent":"claude","cwd":"/Users/sam/code/api"}],"hosts":[{"host":"laptop","stale":false},{"host":"studio","stale":true,"groups":[{"id":"g-backend","name":"Services","pattern":"^api-","color":"#3B82F6"},{"id":"g-docs","name":"Docs","pattern":"^docs"}],"groups_updated":1767000100}]}
    """#

    static let firstLineWithoutRows = #"""
    {"sessions":[],"hosts":[{"host":"studio","stale":true}]}
    {"sessions":[{"name":"api-server","alias":"API server","host":"studio","state":"working","stale":false,"harness":"Add rate limits","model":"Opus 5.6","effort":"high","activity":1767000060,"agents":2,"meta_epoch":1767000030,"questions":1,"schedules":1,"shells":2,"meta":{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}},"group":"Backend","group_manual":"Backend","block":{"type":"review","title":"Review of 7","beside":"docs-site"},"agent":"claude","cwd":"/Users/sam/code/api"}],"hosts":[{"host":"studio","stale":false}]}
    """#

    static let api = Remote(
        host: "studio", name: "api-server", alias: "API server", stale: false, cwd: "/Users/sam/code/api", state: .working, agent: .claude,
        harness: "Add rate limits", activity: 1_767_000_060, agents: 2, shells: 2, questions: 1,
        meta: DchSessionMeta(json: ["prs": ["open_total": 1, "merged": 3, "open": [["url": "https://github.com/example/api/pull/7",
                                                                                     "title": "Add rate limits"]]] as [String: Any]]),
        model: "Opus 5.6", effort: "high", block: DchListRow.Block(type: "review", title: "Review of 7", beside: "docs-site"),
        group: .named("Backend"), manual: .named("Backend"))
    static let docs = Remote(
        host: "studio", name: "docs-site", alias: "", stale: false, cwd: "/Users/sam/code/docs", state: .idle, agent: .claude,
        harness: "Docs site", activity: 1_767_000_060, agents: 0, shells: 0, questions: 0, meta: DchSessionMeta(json: [String: Any]()),
        model: "Opus 5.6", effort: "high", group: .ungrouped, manual: .ungrouped)
    static let oldBox = Remote(host: "laptop", name: "old-box", alias: "", stale: false, cwd: "/Users/sam", state: .idle)

    func testTheSamplesOfDchAreReadWholeEachLine() throws {
        func groups(_ first: String) -> [Group] {
            [Group(id: "g-backend", name: first, color: "#3B82F6", pattern: "^api-"), Group(id: "g-docs", name: "Docs", color: nil, pattern: "^docs")]
        }
        func host(_ h: String, _ stale: Bool = false, _ g: [Group]? = nil) -> Host { Host(host: h, stale: stale, groups: g) }
        let laptop = host("laptop"), two = [Self.oldBox, Self.api], three = two + [Self.docs]
        let table: [(String, String, [AgentRemoteList])] = [
            ("with hosts", Self.withHosts,
             [AgentRemoteList(rows: three, hosts: [laptop, host("mini", false, []), host("studio", false, groups("Backend"))])]),
            ("without the flag", Self.withoutFlag, [AgentRemoteList(rows: three, hosts: nil)]),
            ("follow", Self.follow,
             [AgentRemoteList(rows: two, hosts: [laptop, host("studio")]),
              AgentRemoteList(rows: two, hosts: [laptop, host("studio", false, groups("Backend"))]),
              AgentRemoteList(rows: two, hosts: [laptop, host("studio", false, groups("Services"))]),   // the row still says Backend
              AgentRemoteList(rows: [Self.oldBox, Self.api.asStale], hosts: [laptop, host("studio", true, groups("Services"))])]),
            ("a first line with no rows", Self.firstLineWithoutRows,
             [AgentRemoteList(rows: [], hosts: [host("studio", true)]), AgentRemoteList(rows: [Self.api], hosts: [host("studio")])]),
        ]
        for (name, text, want) in table {
            let lines = text.split(separator: "\n")
            XCTAssertEqual(lines.count, want.count, name)
            for (i, (line, w)) in zip(lines, want).enumerated() { XCTAssertEqual(Self.parse(String(line)), w, "\(name), line \(i + 1)") }
        }
        XCTAssertEqual(Self.api.meta?.openPRs.first?.pullURL?.absoluteString, "https://github.com/example/api/pull/7")
        XCTAssertEqual(Self.api.meta?.merged, 3)
    }

    func testBothFormsGiveTheSameRowsAndAnythingElseIsNoAnswer() throws {
        let bare = try XCTUnwrap(Self.parse(Self.withoutFlag)), whole = try XCTUnwrap(Self.parse(Self.withHosts))
        XCTAssertEqual(bare.rows, whole.rows)
        XCTAssertTrue(bare.hosts == nil && whole.hosts?.count == 3, "the value says which form it was")
        XCTAssertEqual(Self.parse("[]"), AgentRemoteList(rows: [], hosts: nil))
        XCTAssertEqual(Self.parse(#"{"hosts":[],"sessions":[]}"#), AgentRemoteList(rows: [], hosts: []))
        for bad in ["", " ", "{}", "null", "3", #""x""#, "[1]", #"[{"host":"a","name":"b"},2]"#, #"{"sessions":[]}"#, #"{"hosts":[]}"#,
                    #"{"sessions":{},"hosts":[]}"#, #"{"sessions":[],"hosts":null}"#, #"{"sessions":[],"hosts":{}}"#, #"{"sessions":[3],"hosts":[]}"#] {
            XCTAssertTrue(Self.parse(bad) == nil, bad)
        }
    }

    // MARK: 2. Each value of a row

    /// A row's keys as JSON text, `change` over them (nil: the key is left out), in no order.
    static func rowJSON(_ change: [String: String?] = [:]) -> String {
        var o: [String: String] = [
            "name": #""api""#, "alias": "\"\"", "host": #""mini""#, "state": #""idle""#, "stale": "false", "agent": #""claude""#, "cwd": "null",
            "harness": #""Fix it""#, "model": #""Opus 5.6""#, "effort": #""high""#, "activity": "1767000060", "agents": "2", "shells": "3",
            "questions": "1", "meta": #"{"prs":{"merged":3}}"#, "group": #""Ops""#, "block": #"{"type":"review","beside":"web"}"#,
            "schedules": "4", "group_manual": #""Ops""#, "meta_epoch": "1767000030",
        ]
        for (k, v) in change { o[k] = v }
        return "{" + o.map { "\"\($0)\": \($1)" }.joined(separator: " , ") + "}"
    }

    func testAValueThatFailsIsAsIfAbsentAndTheRowAndEveryOtherValueStay() throws {
        let full = try XCTUnwrap(Self.parse("[\(Self.rowJSON())]")?.rows.first)
        XCTAssertTrue(full.harness == "Fix it" && full.model == "Opus 5.6" && full.effort == "high" && full.activity == 1_767_000_060
            && full.agents == 2 && full.shells == 3 && full.questions == 1 && full.meta?.merged == 3 && full.group == .named("Ops")
            && full.block?.beside == "web", "\(full)")
        typealias Edit = (inout Remote) -> Void
        let long = { (n: Int) in "\"" + String(repeating: "a", count: n) + "\"" }
        var table: [(key: String, values: [String?], want: Edit)] = []
        let notNumbers: [String?] = [nil, "null", "true", "false", #""2""#, "[]", "{}", "-1", "-9223372036854775808", "1.5", "1e30",
                                     "9223372036854775808", "18446744073709551616"]
        for (key, path) in [("agents", \Remote.agents), ("shells", \Remote.shells), ("questions", \Remote.questions)] {
            table.append((key, notNumbers, { $0[keyPath: path] = nil }))
            table.append((key, ["0"], { $0[keyPath: path] = 0 }))
            table.append((key, ["9999", "10000", "9223372036854775807"], { $0[keyPath: path] = 9_999 }))
        }
        table.append(("shells", [#"[{"id":"1","command":"make"}]"#], { $0.shells = nil }))   // a local row's array
        table.append(("activity", notNumbers + ["0"], { $0.activity = nil }))
        table.append(("activity", ["9223372036854775807"], { $0.activity = TimeInterval(Int.max) }))
        let notText: [String?] = [nil, "null", "3", "true", "[]", "{}", "\"\"", #""  ""#, #""\u200b\u0007""#]
        table.append(("harness", notText + [long(256)], { $0.harness = nil }))
        table.append(("harness", [#""a\u001b[2J\nb""#], { $0.harness = "a[2Jb" }))
        table.append(("model", notText + [long(129)], { $0.model = nil }))
        table.append(("model", [long(128)], { $0.model = String(repeating: "a", count: 128) }))
        table.append(("model", [#""claude-opus-5-6""#, #""Opus\u202e 5.6""#], { $0.model = "Opus 5.6" }))
        table.append(("effort", notText + [#""High""#, #""huge""#], { $0.effort = nil }))
        table.append(("effort", [#""xhigh""#], { $0.effort = "xhigh" }))
        table.append(("meta", [nil, "null", "3", "[]", #""x""#], { $0.meta = nil }))
        table.append(("block", [nil, "null", "3", "[]", #""review""#, "{}", #"{"type":""}"#, #"{"type":3,"beside":"web"}"#], { $0.block = nil }))
        table.append(("group", [nil, "3", "true", "[]", "{}"], { $0.group = .notSaid }))
        table.append(("group", ["null", "\"\"", #""a=b""#, #""a\u0007""#, #""\u200b""#, #"" sessions ""#, #""History""#, long(33)], { $0.group = .ungrouped }))
        table.append(("group", [#""  Night ""#], { $0.group = .named("Night") }))
        table.append(("group", [long(32)], { $0.group = .named(String(repeating: "a", count: 32)) }))
        table.append(("state", [nil, "null", "3", #""paused""#], { $0.state = nil }))
        table.append(("agent", [nil, "null", "3", #""other""#], { $0.agent = nil }))
        table.append(("stale", [nil, "null", "1", #""true""#], { _ in }))
        table.append(("stale", ["true"], { ($0.stale, $0.state) = (true, nil) }))
        table.append(("schedules", [nil, "true"], { _ in }))
        for (key, values, want) in table {
            var w = full
            want(&w)
            for v in values { XCTAssertEqual(Self.parse("[\(Self.rowJSON([key: v]))]")?.rows, [w], "\(key): \(v?.prefix(60) ?? "no key")") }
        }
        XCTAssertEqual(Self.parse("[\(Self.rowJSON(["activity": nil, "activity_epoch": "1767000060"]))]")?.rows.first?.activity, nil,
                       "a local row's key is not this one")
    }

    func testARowWithoutAUsableHostOrNameIsLeftOutAndTheTitleGoesAliasHarnessName() throws {
        for (key, v) in [("host", nil), ("host", "null"), ("host", "\"\""), ("host", #""-x""#), ("name", nil), ("name", "3"), ("name", #""-x""#), ("name", #""a\u001b""#)] as [(String, String?)] {
            XCTAssertEqual(Self.parse("[\(Self.rowJSON([key: v])),\(Self.rowJSON(["name": #""web""#]))]")?.rows.map(\.name), ["web"], "\(key) \(v ?? "no key")")
        }
        let titles: [([String: String?], String)] = [
            (["alias": #""API""#], "API"), ([:], "Fix it"), (["harness": nil], "api"), (["harness": #""\u200b""#], "api"),
            (["alias": #""a\u0007""#], "Fix it"), (["alias": nil], "Fix it")]
        for (change, title) in titles {
            let r = try XCTUnwrap(Self.parse("[\(Self.rowJSON(change))]")?.rows.first)
            XCTAssertEqual(AgentSidebar.row(r).title, title, "\(change)")
        }
        let edit = "\"\(TerminalEditor.prefix)notes-0123456789abcdef\""
        XCTAssertTrue(TerminalEditor.isEditSession(String(edit.dropFirst().dropLast())))
        XCTAssertEqual(Self.parse("[\(Self.rowJSON(["name": edit]))]")?.rows.first?.group, .ungrouped, "a Text Viewer's edit session is in no group")
    }

    // MARK: 3. Groups and hosts

    func testAHostsGroups() {
        func read(_ groups: String) -> [Group]? { Self.parse(#"{"sessions":[],"hosts":[{"host":"mini","stale":false,"groups":\#(groups)}]}"#)?.hosts?.first?.groups }
        func g(_ id: String?, _ name: String, _ color: String? = nil) -> Group { Group(id: id, name: name, color: color) }
        let id64 = String(repeating: "a", count: 64)
        let table: [(String, [Group]?)] = [
            ("null", nil), ("3", nil), ("{}", nil), ("[]", []), (#"[3,null,"Ops",[],{}]"#, []),
            (#"[{"id":"a","name":"Ops"},{"id":"a","name":"Night"},{"id":"b","name":" OPS "},{"id":"b","name":"Day"}]"#, [g("a", "Ops"), g("b", "Day")]),
            (#"[{"name":"Ops"},{"name":"Night"}]"#, [g(nil, "Ops"), g(nil, "Night")]),
            (#"[{"id":"","name":"A"},{"id":"x y","name":"B"},{"id":7,"name":"C"},{"id":"\#(id64)a","name":"D"},{"id":"\#(id64)","name":"E"}]"#,
             [g(nil, "A"), g(nil, "B"), g(nil, "C"), g(nil, "D"), g(id64, "E")]),
            (#"[{"id":"a","name":"x=y"},{"id":"b","name":"x\ny"},{"id":"c","name":"\u200b\u2060"},{"id":"d","name":"History"},{"id":"e","name":3},{"id":"f","name":""},{"id":"g","name":" Ok "}]"#,
             [g("g", "Ok")]),
            (##"[{"id":"a","name":"A","color":"#a1b2c3"},{"id":"b","name":"B","color":"#12345"},{"id":"c","name":"C","color":"red"},{"id":"d","name":"D","color":"#12345g"},{"id":"e","name":"E","color":1},{"id":"f","name":"F","color":null}]"##,
             [g("a", "A", "#A1B2C3"), g("b", "B"), g("c", "C"), g("d", "D"), g("e", "E"), g("f", "F")]),
        ]
        for (json, want) in table { XCTAssertEqual(read(json), want, json) }
        let seventeen = "[{\"name\":\"=\"}," + (1...17).map { "{\"id\":\"g\($0)\",\"name\":\"G\($0)\"}" }.joined(separator: ",") + "]"
        XCTAssertEqual(read(seventeen)?.map(\.name), (1...16).map { "G\($0)" }, "the first 16 that can be used")
        XCTAssertTrue(g(nil, "Ops\u{2060}").title == "Ops" && g(nil, " OPS").key == "ops")
    }

    func testHostsAndTheLimitsOfDch() throws {
        let odd = try XCTUnwrap(Self.parse(#"{"sessions":[],"hosts":[3,{"stale":true},{"host":"-x"},{"host":"mini","stale":1},{"host":"mini","stale":true},{"host":"studio","stale":true}]}"#))
        XCTAssertEqual(odd.hosts, [Host(host: "mini", stale: false, groups: nil), Host(host: "studio", stale: true, groups: nil)])
        func row(_ host: Int, _ name: Int) -> String { "{\"host\":\"h\(host)\",\"name\":\"n\(name)\"}" }
        func array(_ s: [String]) -> String { "[" + s.joined(separator: ",") + "]" }
        let many = array((0..<1_005).map { row(1, $0) } + [row(2, 0), row(1, 0)])
        let hosts = array((0..<70).map { row($0, 0) }), listed = array((0..<70).reversed().map { "{\"host\":\"h\($0)\"}" })
        for form in [{ $0 }, { "{\"sessions\":\($0),\"hosts\":[]}" }] as [(String) -> String] {
            let r = try XCTUnwrap(Self.parse(form(many))).rows
            XCTAssertEqual(r.count, 1_001)
            XCTAssertTrue(r.last?.host == "h2" && r.dropLast().last?.name == "n999", "one host's limit is not another's")
            XCTAssertEqual(try XCTUnwrap(Self.parse(form(hosts))).rows.map(\.host), (0..<64).map { "h\($0)" })
        }
        let both = try XCTUnwrap(Self.parse("{\"sessions\":\(hosts),\"hosts\":\(listed)}"))
        XCTAssertEqual(both.hosts?.map(\.host), (6..<70).reversed().map { "h\($0)" })
        XCTAssertEqual(both.rows.map(\.host), (6..<70).map { "h\($0)" }, "the hosts listed come first, then a row's own")
    }

    // MARK: 4. Compared

    func testOnlyNewTimesAreNotANewList() throws {
        let old = try XCTUnwrap(Self.parse(Self.withHosts))
        var times = old, content = old, hosts = old, bare = old
        for i in times.rows.indices { times.rows[i].activity = times.rows[i].activity.map { $0 + 60 } ?? 5 }
        content.rows[1].questions = 2
        (hosts.hosts, bare.hosts) = (Array(old.hosts?.dropLast() ?? []), nil)
        var fewer = times, both = times, read = old
        read.rows[1].meta?.checked = 1_767_000_030   // the samples have none
        fewer.rows.removeLast()
        both.rows[1].shells = 9
        for (name, new, want) in [("the same", old, .none), ("times", times, .times), ("its pull requests read", read, .times), ("a count", content, .content), ("a host less", hosts, .content),
                                  ("the other form", bare, .content), ("a row less", fewer, .content), ("a count and times", both, .content)]
            as [(String, AgentRemoteList, AgentRemoteList.Change)] {
            XCTAssertEqual(new.change(from: old), want, name)
        }
        XCTAssertTrue(AgentRemoteList.sameButTimes(old.rows, times.rows) && !AgentRemoteList.sameButTimes(old.rows, content.rows))
    }

    /// #3190: an alias of invisible characters or blanks would be an empty title.
    func testAnAliasWithNothingToSeeGivesTheNextName() {
        func title(_ alias: String, _ harness: String?) -> String {
            AgentSidebar.Remote(host: "studio", name: "api", alias: alias, stale: false, cwd: nil, harness: harness).title
        }
        for alias in ["", "\u{200B}", " \u{200B}\u{2060} "] {
            XCTAssertEqual(title(alias, "Fix it"), "Fix it", alias.debugDescription)
            XCTAssertEqual(title(alias, nil), "api", alias.debugDescription)
        }
        XCTAssertEqual(title("Mine", "Fix it"), "Mine")
    }

    // MARK: 5. Bytes that are no list

    func testCutOffAndRandomBytesAreNoAnswerAndNeverACrash() {
        let line = Array(Self.withHosts.utf8)
        for n in 0..<line.count { XCTAssertTrue(AgentRemoteList.parse(Data(line[..<n]), now: Self.now) == nil, "\(n) bytes of the line") }
        var seed: UInt64 = 3189
        func next() -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int(seed >> 33) }
        for _ in 0..<300 {
            let noise = [0xFF] + (0..<next() % 400).map { _ in UInt8(next() % 256) }
            XCTAssertTrue(AgentRemoteList.parse(Data(noise), now: Self.now) == nil)
            var hurt = line
            for _ in 0...next() % 4 { hurt[next() % hurt.count] = UInt8(next() % 256) }
            _ = AgentRemoteList.parse(Data(hurt), now: Self.now)   // it may still be a list; it must not trap
        }
        for number in ["1e400", "-1e400", String(repeating: "9", count: 400), "-0", "0.0"] {
            _ = Self.parse("[\(Self.rowJSON(["activity": number, "agents": number]))]")
        }
        XCTAssertTrue(Self.parse(String(repeating: "[", count: 100_000)) == nil)
    }

    // MARK: 6. What the next parts stand on, and what must not be seen yet

    func testAgeAndStaleOfARemoteRow() {
        var r = Self.docs
        XCTAssertEqual(AgentSidebar.age(of: r, now: 1_767_000_060 + 240), "4m")
        XCTAssertEqual(AgentSidebar.age(of: r, now: 0), "now", "the host's clock is ahead")
        r.activity = nil
        XCTAssertEqual(AgentSidebar.age(of: r, now: 1_767_000_300), "")
        XCTAssertEqual(AgentSidebar.age(of: Self.api, now: 1_767_000_300), "", "none while it works")
        let stale = Self.api.asStale
        XCTAssertTrue(stale.stale && stale.state == nil && stale.group == Self.api.group && stale.agents == 2)
        XCTAssertEqual(AgentSidebar.age(of: stale, now: 1_767_000_060 + 240), "4m", "stale while it worked: the age of its last output")
        XCTAssertEqual(AgentSidebar.farGroupFold(" Night "), "farGroup:night")
    }

    /// #3191: its host's word on its group moves a row into this Mac's group of that name, whose pattern is never tried on it;
    /// no other new value moves it, and an age pass gives what a fresh build does.
    func testOnlyTheWordOnItsGroupMovesARow() throws {
        var plain = Remote(host: "studio", name: "docs-site", alias: "", stale: false, cwd: "/Users/sam/code/docs", state: .idle, agent: .claude)
        plain.harness = "Docs site"
        func sections(_ r: Remote, _ hosts: [Host], now: TimeInterval = Self.now) -> [AgentSidebar.Section] {
            AgentSidebar.sections(sessions: [], history: [], sort: .activity, groups: [SessionGroup(id: "g", name: "Backend", pattern: "docs")],
                                  details: .all, now: now, remote: [r], remoteHosts: hosts, hideEmptyGroups: true, blocks: true)
        }
        var full = Self.api
        full = Remote(host: "studio", name: "docs-site", alias: "", stale: false, cwd: full.cwd, state: .idle, agent: .claude, harness: "Docs site",
                      activity: full.activity, agents: 2, shells: 2, questions: 1, meta: full.meta, model: full.model, effort: full.effort,
                      block: full.block, group: full.group)
        let hosts = [Host(host: "studio", stale: false, groups: [Group(id: "g", name: "Backend", color: "#3B82F6")])]
        let now = sections(full, hosts), before = sections(plain, [])
        XCTAssertEqual(before.map(\.title), [AgentSidebar.otherMachinesTitle])
        XCTAssertEqual(now.map(\.title), ["Backend"])
        for s in [before, now] {
            XCTAssertEqual(s.first?.rows.map(\.title), ["Docs site"])
            XCTAssertEqual(s.first?.rows.map(\.state), [.idle])
        }
        full.group = .notSaid
        XCTAssertEqual(sections(full, hosts).map(\.title), [AgentSidebar.otherMachinesTitle], "every other new value, and it stands where it stood")
        full.group = Self.api.group
        XCTAssertEqual(AgentSidebar.reaged(now, sessions: [], remote: [full], sort: .activity, now: Self.now + 600), sections(full, hosts, now: Self.now + 600))
    }

    // MARK: 7. Printed, no limit

    func testPrintsWhatOneMiBOfRowsCosts() throws {
        var rows: [String] = [], bytes = 0, i = 0
        while bytes < 1 << 20 {
            let r = Self.rowJSON(["name": "\"api-\(i)\"", "host": "\"h\(i / 900)\"",
                                  "meta": #"{"prs":{"open_total":1,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}],"merged":3}}"#])
            rows.append(r)
            (bytes, i) = (bytes + r.utf8.count + 1, i + 1)
        }
        let data = Data(("{\"sessions\":[" + rows.joined(separator: ",") + "],\"hosts\":[]}").utf8), clock = ContinuousClock()
        var list: AgentRemoteList?, times: [Duration] = [], compared: [Duration] = []
        for _ in 0..<5 {
            times.append(clock.measure { list = AgentRemoteList.parse(data, now: Self.now) })
            let l = try XCTUnwrap(list)
            var same = false
            compared.append(clock.measure { same = AgentRemoteList.sameButTimes(l.rows, l.rows) })
            XCTAssertTrue(same)
        }
        XCTAssertEqual(list?.rows.count, rows.count)
        print("#3189 1 MiB: \(data.count) bytes, \(rows.count) rows, parse \(times.min() ?? .zero) to \(times.max() ?? .zero), compare \(compared.min() ?? .zero)")
    }
}
