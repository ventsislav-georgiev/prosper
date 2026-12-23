import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class FocusHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { session == "api" }
}

/// #2821: no key and no click of an agent ends on a list, a date, a colour or a file field, also when that is behind a
/// label, in a closed shadow root or in a document that cannot be read.
///
/// Every page has two safeties against a broken guard: its lists have two lines and so no menu, and the lists, dates,
/// colours and files refuse every key, press and click themselves, in each root and each document.
@MainActor final class WebFocusTests: WebBlockTestCase {
    private struct Rig {
        let blocks: WebBlocks, host: FocusHost, commands: WebBlockCommands, registry: ControlRegistry, server: WebTestServer, other: WebTestServer
        let id: String, view: WebBlockView, window: InputWindow, recorder: InputRecorder
        /// As the commands use it.
        @MainActor var reader: WebReader? { commands.owners[id]?.reader(of: view) }
    }

    private static let refusing = """
    var LOG=[],R={};
    const RISKY='select,option,input[type=date],input[type=time],input[type=month],input[type=week],input[type=datetime-local],input[type=color],input[type=file]';
    const refuse=root=>{for(const t of ['keydown','keypress','mousedown','mouseup','click'])root.addEventListener(t,e=>{
      const at=e.composedPath()[0];if(at.matches?.(RISKY)){(window.top===window?LOG:[]).push(t+'@'+at.id);e.preventDefault()}},true)};
    refuse(window);
    const root=(h,mode,html)=>{const r=h.attachShadow({mode});refuse(r);r.innerHTML=html;R[h.id]=r;return r};
    """
    private static let list = "<select id=x size=2 aria-label=Inner><option>a<option>b</select>"

    override func tearDown() async throws {
        WebFocus.world = WebWorld("prosper-web-focus")
        try await super.tearDown()
    }

    /// From here on as on macOS 15 to 26: no closed root can be seen.
    private func seeNoClosedRoots(_ r: Rig) throws {
        WebFocus.world = WebWorld("prosper-web-focus", closedRoots: false)
        try XCTUnwrap(r.reader).world = WebWorld("prosper-web-reader", closedRoots: false)
    }

    private func needsClosedRoots() throws {
        guard WebFocus.world.seesClosedRoots else { throw XCTSkip("macOS before 27 shows no closed shadow root") }
    }

    private func send(_ r: Rig, _ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args.merging(["block": r.id]) { a, _ in a }, "from": "api"]))
    }

    /// The page is open and shown in a window that is never ordered in. `SITE` and `OTHER` are the two servers.
    private func opened(_ body: String, _ script: String = "") async throws -> Rig {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        let site = WebTestSite(), local = try server(site), other = try server(site), b = blocks(try server(site).proxy)
        let head = "<!doctype html><meta charset=utf-8><style>body{margin:8px;font:16px Helvetica}label,input,select,textarea,button{display:block;margin:3px 0}</style>"
        site.page("/inner", "\(head)\(Self.list)<input id=t><script>\(Self.refusing)onmessage=e=>document.getElementById(e.data).focus()</script>")
        site.page("/page", "\(head)<title>page</title>" + body.replacingOccurrences(of: "OTHER", with: other.url("")) + "<script>\(Self.refusing)\(script)</script>")
        let host = FocusHost(), commands = WebBlockCommands(blocks: b, host: host)
        var registry = ControlRegistry()
        commands.register(into: &registry)
        let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let recorder = InputRecorder(frame: NSRect(x: 800, y: 0, width: 100, height: 600))
        window.contentView?.addSubview(recorder)
        _ = window.makeFirstResponder(recorder)
        addTeardownBlock { @MainActor in
            b.closeAll()
            window.contentView = nil
            EngineHost.current.defaults.removeObject(forKey: key)
        }
        let line = try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": local.url("/page")], "from": "api"])
        let reply = await registry.reply(to: line)
        XCTAssertTrue(reply.ok, "\(reply)")
        let id = try XCTUnwrap(commands.owners.keys.first), view = try XCTUnwrap(b.view(for: id) as? WebBlockView)
        window.contentView?.addSubview(view)
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
        view.input.now = { ContinuousClock.now + .seconds(60) }
        return Rig(blocks: b, host: host, commands: commands, registry: registry, server: local, other: other, id: id, view: view, window: window, recorder: recorder)
    }

    private func snapshot(_ r: Rig, line: UInt = #line) async throws -> WebSnapshot {
        switch await (try XCTUnwrap(r.reader)).snapshot() {
        case .success(let s): return s
        case .failure(let f): XCTFail("no snapshot: \(f)", line: line); throw f
        }
    }

    private func ref(_ s: WebSnapshot, _ name: String, line: UInt = #line) throws -> String {
        try XCTUnwrap((s.nodes.first { $0.label == name } ?? s.nodes.first { $0.text == name })?.ref, "no node \(name) in \(s.nodes)", line: line)
    }

    /// "found picker", or how it is refused.
    private func place(_ r: Rig, _ ref: String) async throws -> String {
        switch await (try XCTUnwrap(r.reader)).locate(ref) {
        case .found(_, _, let kind): "found \(kind)"
        case .covered(let role, let label): "covered \(role) \(label)"
        case let other: "\(other)"
        }
    }

    private func assertRefused(_ reply: ControlReply, _ code: String, _ words: String, _ note: String = "", line: UInt = #line) {
        XCTAssertFalse(reply.ok, "\(note) \(reply)", line: line)
        XCTAssertEqual(reply.code, code, "\(note) \(reply)", line: line)
        XCTAssertTrue(reply.error?.contains(words) == true, "\(note) \(reply)", line: line)
    }

    /// No list, date, colour or file got an event, and the person's own view saw and lost nothing.
    private func assertClean(_ r: Rig, line: UInt = #line) async {
        let log = await js(r.view, "LOG.join()")
        XCTAssertEqual(log, "", "an event got to a list or a picker", line: line)
        XCTAssertEqual(r.recorder.saw, [], line: line)
        XCTAssertEqual(r.recorder.lost, 0, line: line)
    }

    // MARK: what has the focus. These rows send no key and no click.

    private struct Row {
        let name: String, focus: String, sees: Bool, old: Bool
        /// `sees`: closed roots are visible. `old`: macOS 15 to 26, when that differs.
        init(_ name: String, _ focus: String, _ sees: Bool, old: Bool? = nil) { (self.name, self.focus, self.sees, self.old) = (name, focus, sees, old ?? sees) }
    }

    private static let page = """
    <input id=t><input id=num type=number><input id=listed list=l><datalist id=l><option>one</datalist><input id=tick type=checkbox><input id=pw type=password>
    <textarea id=ta></textarea><div id=ce contenteditable>x</div><p id=cp contenteditable=plaintext-only>x</p><button id=b>B</button><a id=a href=#>A</a>
    <div id=tab tabindex=0>T</div><span id=minus tabindex=-1>M</span><details><summary id=sum>S</summary></details><my-plain id=plain tabindex=0>P</my-plain>
    <select id=s size=2><option>a</select><input id=day type=date><input id=clock type=time><input id=month type=month><input id=week type=week>
    <input id=both type=datetime-local><input id=col type=color><input id=file type=file>
    <div id=ropen></div><div id=rclosed></div><my-list id=mine></my-list><section id=dates></section><div id=words></div><div id=press></div><div id=outer></div>
    <div id=deleg></div><div id=hosttab tabindex=0></div>
    <iframe id=fr src=/inner></iframe><iframe id=frx src="OTHER/inner"></iframe>
    <object id=ob type="text/html" data=/inner width=200 height=60></object><object id=obx type="text/html" data="OTHER/inner" width=200 height=60></object>
    <embed id=em type="text/html" src=/inner width=200 height=60>
    <div id=so><button id=sob>B</button><input id=soi type=button value=B><span><button id=sod>B</button></span><a id=soa href=#>A</a></div>
    <div id=sc><button id=scb>B</button></div><div id=sw><button id=swb>B</button></div><div id=st><button id=stb>B</button></div>
    """
    private static let roots = """
    root(ropen,'open',`\(list)<input id=t>`);root(rclosed,'closed',`\(list)`);root(mine,'closed',`\(list)`);root(dates,'closed','<input id=x type=date>');
    root(words,'closed','<input id=t><div id=ce contenteditable>x</div>');root(press,'closed','<button id=b>B</button>');
    root(outer,'open','<div id=in></div>');R.nested=root(R.outer.getElementById('in'),'closed',`\(list)`);
    {const r=deleg.attachShadow({mode:'closed',delegatesFocus:true});refuse(r);r.innerHTML=`\(list)`;R.deleg=r}
    root(hosttab,'closed',`\(list)<input id=t>`);
    root(so,'open','<input type=color id=x><label for=x><slot></slot></label>');root(sc,'closed','<input type=color id=x><label for=x><slot></slot></label>');
    root(sw,'open','<label><slot></slot><input type=date id=x></label>');root(st,'open','<input id=x><label for=x><slot></slot></label>');
    """
    private static let rows = [
        Row("nothing", "t.focus(),t.blur()", false), Row("text", "t.focus()", false), Row("number", "num.focus()", false), Row("text with a datalist", "listed.focus()", false),
        Row("checkbox", "tick.focus()", false), Row("password", "pw.focus()", false), Row("textarea", "ta.focus()", false),
        Row("contenteditable", "ce.focus()", false), Row("a paragraph, plain text only", "cp.focus()", false), Row("button", "b.focus()", false),
        Row("link", "a.focus()", false), Row("div with a tabindex", "tab.focus()", false), Row("span with tabindex -1", "minus.focus()", false),
        Row("summary", "sum.focus()", false), Row("another component", "plain.focus()", false),
        Row("list", "s.focus()", true), Row("date", "day.focus()", true), Row("time", "clock.focus()", true),
        // WebKit on the Mac has no picker for these two: they are text fields.
        Row("month", "month.focus()", false), Row("week", "week.focus()", false), Row("date and time", "both.focus()", true), Row("colour", "col.focus()", true), Row("file", "file.focus()", true),
        Row("list, open root", "R.ropen.getElementById('x').focus()", true), Row("text, open root", "R.ropen.getElementById('t').focus()", false),
        Row("list, closed root", "R.rclosed.getElementById('x').focus()", true), Row("list, closed root of a component", "R.mine.getElementById('x').focus()", true),
        Row("date, closed root", "R.dates.getElementById('x').focus()", true), Row("list, closed root in an open one", "R.nested.getElementById('x').focus()", true),
        Row("list, closed root that passes the focus on", "deleg.focus()", true),
        // Not a list, but nobody can tell.
        Row("text, closed root", "R.words.getElementById('t').focus()", false, old: true),
        Row("contenteditable, closed root", "R.words.getElementById('ce').focus()", false, old: true),
        Row("button, closed root", "R.press.getElementById('b').focus()", false, old: true),
        // The accepted gap: this host looks like the div with a tabindex above.
        Row("list, closed root, the host has a tabindex", "R.hosttab.getElementById('x').focus()", true, old: false),
        Row("the host itself", "hosttab.focus()", false),
        Row("list in a frame", "fr.contentDocument.getElementById('x').focus()", true), Row("text in a frame", "fr.contentDocument.getElementById('t').focus()", false),
        Row("frame of another origin", "frx.focus()", true),
        Row("list in an object", "ob.contentDocument.getElementById('x').focus()", true), Row("text in an object", "ob.contentDocument.getElementById('t').focus()", false),
        Row("object of another origin", "obx.focus()", true),
        // #2844: the component's label passes the click of a button in its slot on; that of a link stays.
        Row("button in a slot in a colour's label", "sob.focus()", true), Row("button input in that slot", "soi.focus()", true),
        Row("button deeper in that slot", "sod.focus()", true), Row("link in that slot", "soa.focus()", false),
        Row("button in a slot in a label around a date", "swb.focus()", true), Row("button in a slot in a text field's label", "stb.focus()", false),
        // macOS 15 to 26 shows neither the slot nor the label.
        Row("button in a slot in a colour's label, closed root", "scb.focus()", true, old: false),
        // An embed gives no document, so its text field counts too.
        Row("list in an embed", "window[4].document.getElementById('x').focus()", true),
    ]

    /// In a window that is not key, before and after the view told the page that it has the focus: the answer is the same.
    func testWhatHasTheFocus() async throws {
        let r = try await opened(Self.page, Self.roots)
        let ready = await until { await self.js(r.view, "window.length===5&&!!fr.contentDocument.getElementById('t')&&!!ob.contentDocument?.getElementById('t')&&!!window[4].document.getElementById('x')") == "true" }
        let frames = await js(r.view, "[window.length,!!ob.contentDocument,obx.contentDocument===null,frx.contentDocument===null].join()")
        XCTAssertTrue(ready, frames)
        for told in [false, true] {
            if told {
                XCTAssertTrue(r.view.tell())
                try? await Task.sleep(for: .milliseconds(100))
                r.view.told()
            }
            for sees in [true, false] {
                WebFocus.world = WebWorld("prosper-web-focus", closedRoots: sees)
                let seesNow = WebFocus.world.seesClosedRoots
                for row in Self.rows {
                    let at = await js(r.view, "(document.activeElement?.blur(),\(row.focus),document.activeElement.id||document.activeElement.localName)")
                    let answer = await WebFocus.opensPanel(in: r.view)
                    XCTAssertEqual(answer, .success(seesNow ? row.sees : row.old), "\(row.name): the active element is \(at), told \(told), closed roots seen \(seesNow)")
                }
            }
        }
        await assertClean(r)
    }

    /// The other accepted gap: with body as the host nothing tells on macOS 15 to 26 that something has the focus.
    func testBodyAsTheHost() async throws {
        let r = try await opened("<p>x</p>", "root(document.body,'closed',`\(Self.list)<input id=t>`);const B=R[document.body.id]")
        for (sees, id, expected) in [(true, "x", true), (true, "t", false), (false, "x", false)] {
            WebFocus.world = WebWorld("prosper-web-focus", closedRoots: sees)
            if sees, !WebFocus.world.seesClosedRoots { continue }
            let at = await js(r.view, "(B.getElementById('\(id)').focus(),document.activeElement.localName)")
            XCTAssertEqual(at, "body")
            let answer = await WebFocus.opensPanel(in: r.view)
            XCTAssertEqual(answer, .success(expected), "\(id), closed roots seen \(sees)")
        }
        await assertClean(r)
    }

    // MARK: keys

    /// The control for a guard that is too strict: these get their keys on the path of macOS 15 to 26.
    func testOrdinaryElementsGetTheirKeysWithoutClosedRoots() async throws {
        let r = try await opened("""
        <input id=t aria-label=Name><button id=b>B</button><div id=tab tabindex=0>T</div><div id=ce contenteditable>x</div><my-plain id=plain tabindex=0>P</my-plain>
        """, "var KEYS=[];addEventListener('keydown',e=>KEYS.push(e.target.id+e.key))")
        try seeNoClosedRoots(r)
        let s = try await snapshot(r), text = try await send(r, "web.type", ["ref": ref(s, "Name"), "text": "a b", "keys": true])
        XCTAssertTrue(text.ok, "\(text)")
        for id in ["b", "tab", "ce", "plain"] {
            _ = await js(r.view, "(\(id).focus(),1)")
            let reply = try await send(r, "web.type", ["key": "backspace"])
            XCTAssertTrue(reply.ok, "\(id): \(reply)")
        }
        let met = await until(.seconds(5)) { await self.js(r.view, "KEYS.join()") == "ta,t ,tb,bBackspace,tabBackspace,ceBackspace,plainBackspace" }
        let keys = await js(r.view, "KEYS.join()+' '+t.value")
        XCTAssertTrue(met, keys)
        await assertClean(r)
    }

    private static let closedForms = """
    <input id=first aria-label=First><div id=words></div><div id=list></div><my-list id=mine></my-list>
    """
    private static let closedRoots = """
    root(words,'closed','<input id=t aria-label=Within>');root(list,'closed',`\(list)`);root(mine,'closed',`\(list)`);
    """

    func testKeysInATextFieldOfAClosedRoot() async throws {
        try needsClosedRoots()
        let r = try await opened(Self.closedForms, Self.closedRoots), s = try await snapshot(r)
        let reply = try await send(r, "web.type", ["ref": ref(s, "Within"), "text": "a b", "keys": true, "key": "backspace"])
        XCTAssertTrue(reply.ok, "\(reply)")
        let met = await until(.seconds(5)) { await self.js(r.view, "R.words.getElementById('t').value") == "a " }
        XCTAssertTrue(met)
        for host in ["list", "mine"] {
            _ = await js(r.view, "(R.\(host).getElementById('x').focus(),1)")
            assertRefused(try await send(r, "web.type", ["key": "backspace"]), "invalid", "was not sent", host)
        }
        await assertClean(r)
    }

    /// Nothing tells a text field from a list there, so the key stays here.
    func testKeysInAClosedRootThatCannotBeSeen() async throws {
        let r = try await opened(Self.closedForms, Self.closedRoots)
        try seeNoClosedRoots(r)
        let s = try await snapshot(r)
        XCTAssertFalse(s.nodes.contains { $0.label == "Within" || $0.label == "Inner" }, "\(s.nodes)")
        let reply = try await send(r, "web.type", ["ref": ref(s, "First"), "text": "a\tb", "keys": true])
        assertRefused(reply, "conflict", "2 letters and keys were sent before")
        let at = await js(r.view, "[first.value,document.activeElement.id,R.words.getElementById('t').value].join()")
        XCTAssertEqual(at, "a,words,")
        for host in ["list", "mine"] {
            _ = await js(r.view, "(R.\(host).getElementById('x').focus(),1)")
            assertRefused(try await send(r, "web.type", ["key": "backspace"]), "invalid", "was not sent", host)
        }
        await assertClean(r)
    }

    // MARK: clicks

    private static let labels = """
    <input id=col type=color aria-label=f1><input id=day type=date aria-label=f2><input id=clock type=time aria-label=f3><input id=file type=file aria-label=f4>
    <select id=s size=2 aria-label=f5><option>a<option>b</select><input id=t aria-label=f6><input id=tick type=checkbox aria-label=f7><input id=one type=radio aria-label=f8>
    <label for=col>Colour A</label><label for=day>Day A</label><label for=clock>Time A</label><label for=file>File A</label><label for=s>List A</label>
    <label>Around it<input id=in type=color aria-label=f9></label><label for=col><b style="display:block">Bold in it</b></label>
    <label for=col><div role=button tabindex=0>Drawn button</div></label><label for=col><div id=h></div></label>
    <label for=day role=button>Role A</label>
    <label for=col><button id=apart onclick="DID.push('apart')">Apart</button></label><label for=col>Colour B<input id=beside aria-label=Beside></label>
    <label for=t>Text B</label><label for=tick>Tick B</label><label for=one>One B</label>
    """
    private static let labelScript = "var DID=[];root(h,'open','<button>Shadowed</button>')"
    private static let risky = [("Colour A", "picker"), ("Day A", "picker"), ("Time A", "picker"), ("File A", "file"), ("List A", "select"), ("Around it", "picker"),
                                ("Bold in it", "picker"), ("Drawn button", "picker"), ("Shadowed", "picker"), ("Role A", "picker")]

    /// Sends nothing.
    func testTheKindOfALabelIsThatOfItsControl() async throws {
        let r = try await opened(Self.labels, Self.labelScript), s = try await snapshot(r)
        for (name, kind) in Self.risky + [("Apart", "button"), ("Beside", "text"), ("Text B", "other"), ("Tick B", "other"), ("One B", "other")] {
            let got = try await place(r, ref(s, name))
            XCTAssertEqual(got, "found \(kind)", name)
        }
    }

    func testAClickOnALabel() async throws {
        let r = try await opened(Self.labels, Self.labelScript), s = try await snapshot(r)
        for (name, _) in Self.risky { assertRefused(try await send(r, "web.click", ["ref": ref(s, name)]), "invalid", "menu", name) }
        await assertClean(r)
        for name in ["Apart", "Text B", "Tick B", "One B"] {
            let reply = try await send(r, "web.click", ["ref": ref(s, name)])
            XCTAssertTrue(reply.ok, "\(name): \(reply)")
        }
        let met = await until(.seconds(5)) { await self.js(r.view, "[DID,tick.checked,one.checked].join()") == "apart,true,true" }
        XCTAssertTrue(met)
        let typed = try await send(r, "web.type", ["ref": ref(s, "Beside"), "text": "ab"])
        XCTAssertTrue(typed.ok, "\(typed)")
        await assertClean(r)
    }

    private static let hosts = """
    <div id=full role=button aria-label=Full style="width:200px;height:50px"></div><div id=mine style="width:200px"><span style="display:block;height:30px">Go</span></div>
    <div id=ob role=group><object tabindex=0 aria-label=Object type="text/html" data=/inner width=200 height=60></object></div>
    <embed tabindex=0 aria-label=Embed type="text/html" src=/inner width=200 height=60><iframe title=Frame src="OTHER/inner" width=200 height=60></iframe>
    """
    private static let hostScript = """
    var DID=[];root(full,'closed','<select id=x size=2 aria-label=Inner style="width:200px;height:50px;margin:0"><option>a<option>b</select>');
    root(mine,'closed','<button onclick="DID.push(1)" aria-label=Press style="display:block;width:200px;height:30px;padding:0;border:0"><slot></slot></button>')
    """

    /// Sends nothing.
    func testWhatIsUnderThePoint() async throws {
        let r = try await opened(Self.hosts, Self.hostScript)
        if WebFocus.world.seesClosedRoots {
            let s = try await snapshot(r)
            for (name, place) in [("Full", "covered combobox Inner"), ("Inner", "found select"), ("Press", "found button")] {
                let got = try await self.place(r, ref(s, name))
                XCTAssertEqual(got, place, name)
            }
        }
        try seeNoClosedRoots(r)
        let s = try await snapshot(r)
        // The limit of macOS 15 to 26: nothing tells that a list is there.
        for (name, place) in [("Full", "found button"), ("Object", "found select"), ("Embed", "found select"), ("Frame", "found select")] {
            let got = try await self.place(r, ref(s, name))
            XCTAssertEqual(got, place, name)
        }
    }

    func testAClickOnWhatHoldsAList() async throws {
        try needsClosedRoots()
        let r = try await opened(Self.hosts, Self.hostScript), s = try await snapshot(r)
        assertRefused(try await send(r, "web.click", ["ref": ref(s, "Full")]), "conflict", "covered")
        for name in ["Inner", "Object", "Embed", "Frame"] { assertRefused(try await send(r, "web.click", ["ref": ref(s, name)]), "invalid", "menu", name) }
        let reply = try await send(r, "web.click", ["ref": ref(s, "Press")])
        XCTAssertTrue(reply.ok, "\(reply)")
        let met = await until(.seconds(5)) { await self.js(r.view, "DID.length") == "1" }
        XCTAssertTrue(met, "a button in a closed root with a slot in it is clicked")
        await assertClean(r)
    }

    /// Reading closed roots stays as quiet as reading the rest.
    func testThePageDoesNotNoticeThatItsClosedRootsAreRead() async throws {
        try needsClosedRoots()
        let r = try await opened(Self.closedForms, Self.closedRoots + """
        var SEEN=[];for(const root of [document,R.words,R.list,R.mine]){
          new MutationObserver(()=>SEEN.push('change')).observe(root,{subtree:true,childList:true,attributes:true,characterData:true});
          for(const k of ['focus','blur','scroll','selectionchange','slotchange','click'])root.addEventListener(k,()=>SEEN.push(k),true)}
        const getter=Object.getOwnPropertyDescriptor(Element.prototype,'shadowRoot').get;
        Object.defineProperty(Element.prototype,'shadowRoot',{get(){SEEN.push('asked');return getter.call(this)}});
        """)
        let s = try await snapshot(r), reader = try XCTUnwrap(r.reader)
        XCTAssertTrue(s.nodes.contains { $0.label == "Within" }, "\(s.nodes)")
        _ = await reader.locate(try ref(s, "Within"))
        _ = await reader.isFocused(try ref(s, "Within"))
        _ = await WebFocus.opensPanel(in: r.view)
        let after = await js(r.view, "[SEEN.join('+'),getter.call(words)===null,getter.call(mine)===null].join()")
        XCTAssertEqual(after, ",true,true")
    }
}
