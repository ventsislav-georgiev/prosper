import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryRestore
@testable import ProcessMemoryRestoreWire
@testable import ProcessMemoryToolCore
@testable import ProsperApp
import XCTest

/// #3410: the engine's own values never show what was typed or read when they are written out.
final class ProcessMemoryEngineSizesTests: XCTestCase {
    private static let text = "otter-9317-kelp", bytes = Array(text.utf8), number: UInt64 = 0x0123_4567_89AB_CDEF

    private func ways(_ value: Any) -> [(String, String)] {
        var dumped = ""
        dump(value, to: &dumped)
        return [("in a text", "\(value)"), ("describing", String(describing: value)), ("reflecting", String(reflecting: value)), ("dump", dumped)]
    }

    /// The secrets as text, as their bytes in decimal and in hex, and as the number.
    private func found(_ text: String) -> [String] {
        let words = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }.split(separator: " ").map { String($0) }.joined(separator: " ")
        let head = Self.bytes.prefix(4)
        return ["otter", "9317", "kelp", head.map { "\($0)" }.joined(separator: " "), head.map { String($0, radix: 16) }.joined(separator: " "),
                "\(Self.number)".dropLast() + "", String(Self.number, radix: 16)].filter(words.contains)
    }

    /// A type's name as the files write it: no module, no file of a private one, no generic.
    private func name(_ value: Any) -> String {
        String(reflecting: type(of: value)).replacing(/\(unknown context at \$\w+\)\./, with: "").replacing(/<.*>/, with: "").split(separator: ".").dropFirst().joined(separator: ".")
    }

    /// Each with a secret in every field that can hold one.
    private func samples() throws -> [Any] {
        let text = Self.text, bytes = Self.bytes, number = Self.number
        let range = ScanRange(start: number, end: number + 1), ending = ScanEnding(1, digits: 1)
        let area = ScanArea(range: range, ending: ending)
        let formula = try ScanFormula("value > \(number)", type: .int64)
        let rules = [try ScanRule(.exact, searchText: text), try ScanRule(.between, type: .int64, text: "\(number)", secondText: "\(number + 1)", locale: Locale(identifier: "en_US"))]
        var fields = ScanFields()
        (fields.value, fields.secondValue, fields.start, fields.end, fields.ending) = (text, text, text, text, text)
        var panel = ScanPanel(locale: Locale(identifier: "en_US"))
        _ = panel.handle(.program(.opened))
        _ = panel.handle(.value(text))
        let block = ScanBlock(address: number, starts: 1, length: bytes.count, form: .sparse(offsets: [0], values: bytes))
        let result = ScanResult(type: .int64, kind: .exact, step: 8, subject: .bytes, widths: [bytes.count], blocks: [block], file: nil, diskBytes: 0, memoryBytes: bytes.count, notReadBytes: 0, droppedCount: 0)
        let together = try ScanTogether([.init(.text(text, .utf8, ignoresCase: false)), .init(.number(.whole8, "\(number)")), .init(.range(.whole8, "\(number)", "\(number + 1)"))])
        let one = try XCTUnwrap(together.parts.first)
        var hits = TogetherHits(together)
        bytes.withUnsafeBytes { hits.append(0, [0], together, $0) }
        let typed = try TypedValue("\(number)", as: .int64)
        let finds = TypedValue.Finds(low: Double(number), high: Double(number), lowText: text, highText: text)

        let field = StructureField(offset: 0, name: text, type: .bytes(4))
        let path = StructurePath(pointers: [Int128(number)], offset: Int128(number))
        let column = StructureColumn(id: 0, group: 0, pieces: [bytes, nil])
        let head = StructureModel.Head(name: text, owner: nil)
        let item = StructureModel.Item(structure: StructureID(number: 1), field: field)
        let savedField = StructureSaved.Field(offset: 0, name: text, type: text, show: text, color: text)
        let savedStructure = StructureSaved.Structure(name: text, fields: [savedField])

        let place = KeptPlace.address(number), named = KeptPlace.library(.named(text), PlaceDistance(1))
        let entry = PlaceEntry(name: text, path: "/" + text, start: number, size: 4)
        let choice = KeptChoice(value: text, name: text)
        var data = KeptData(place: place, kind: .int32)
        data.choices = [choice]
        let extra = KeptExtra([text: .text(text)])
        var content = KeptContent(name: text, data: data)
        content.extra = extra
        let line = KeptLine(depth: 0, content: content)
        let treeItem = KeptTree.Item(content: content, parent: nil, children: [])
        let change = KeptTree.Change(id: KeptID(number: 1), before: treeItem, after: treeItem)
        let write = KeptWrite(row: KeptID(number: 1), address: number, kind: .number(.int64), bytes: bytes, seen: bytes)
        let plan = KeptPlan(way: .change, writes: [write], missed: [], number: 1, acts: 1, libraries: number)
        var file = KeptFile(KeptList())
        (file.lines, file.values, file.frame.extra) = ([line], [0: bytes], extra)
        let keptPath = try XCTUnwrap(KeptPath([PlaceDistance(1)])), wayPart = KeptWay.Part(place: .address(number), path: keptPath)
        let following = KeptFollowing(KeptPaths(items: [.init(row: KeptID(number: 1), base: number, path: keptPath)], run: 1))
        var followRound = KeptFollowRound(), followed = KeptList()
        let followedRows = try followed.add([KeptContent(data: KeptData(place: .address(number), kind: .number(.int64), path: keptPath))])
        _ = followRound.next(in: followed, for: followedRows)

        var row = ForeignRow(depth: 0)
        (row.name, row.choices, row.place) = (text, [choice], .at(place))
        let unknown = ForeignSummary.Unknown(name: text, count: 1)
        var summary = ForeignSummary()
        summary.unknown = [unknown]
        let script = ForeignText(row: 0, title: text, text: text), keys = ForeignKeys(row: 0, keys: [text], title: text)
        var list = ForeignList()
        (list.rows, list.notes, list.scripts, list.keys, list.summary) = ([row], text, [script], [keys], summary)
        let tag = ForeignXML.Tag(name: text, attributes: [(name: text, value: text)])

        let slot = MarkSlot(address: number, control: number)
        let registers = MarkRegisters(stops: [slot], watches: [slot], isStepping: false)
        let mark = Mark.code(at: number, ours: bytes)
        let part = MarkPart(place: .code(at: number, count: 4), old: .bytes(bytes), ours: .bytes(bytes))
        let markChange = MarkChange(number: 1, parts: [part])
        var journal = MarkJournal(), lately = MarkLately()
        journal.changes = [markChange]
        lately.add(part)
        var coming = MarkDecoder<MarkToolWord>()
        coming.push(bytes)

        let target = LabTarget(pid: 7, unique: number, version: 1, path: "/" + text)
        let question = LabQuestion(asker: text, program: text, path: "/" + text, maker: text, lines: [], ownBuildBox: true, about: LabAbout(target: target, session: .agent), reach: .lab)
        let hit = ProcessLabHit(0, MemoryRow(address: number, old: bytes, now: bytes, form: .utf8), .bytes, hex: false, locale: Locale(identifier: "en_US"))

        var values = ScanTable()
        values.begin(.text, text, locale: Locale(identifier: "en_US"))

        let held = MemoryHold(id: 1, address: number, bytes: bytes, way: .exactly)
        let files = ProgramModuleReader.List(stamp: number, cache: nil, files: [ProgramModuleFound(path: "/" + text, header: number)])

        let kept = ScanKept(number: 1, rule: .exact, isNot: false, time: nil, sought: ScanSought(rules[0]))
        var compared = ScanCompared()
        compared.kept = [kept]

        let touched = [GroupCompareGroup.one, .two].map { group in GroupCompareRecord(address: number, group: group) { _ in number } }
        let grouped = try XCTUnwrap(GroupCompared(touched, readable: [number..<number + 1])), answer = try XCTUnwrap(grouped.answers.first)

        return rules + [
            touched[0], grouped, answer, try XCTUnwrap(answer.first), try XCTUnwrap(answer.columns),
            formula, try ScanRule(formula: "value > \(number)", for: .number(.int64)),
            kept, compared, ScanShelf(), ScanSearch(number: 1, isFirst: true, sought: ScanSought(rules[0])),
            ScanOrder.first(number: 1, rule: rules[0], step: 1, area: area), ScanOrder.next(number: 1, rule: rules[0], step: 1, area: area),
            ScanEvent.value(text), ScanEvent.secondValue(text), ScanEvent.start(text), ScanEvent.end(text), ScanEvent.ending(text),
            values, try XCTUnwrap(values.rows.first), ScanTableEdit.text(0, text), try XCTUnwrap(ScanSought(ScanRule(.exact, searchLine: values.line))),
            ScanEvent.row(.text(0, text)), ScanEvent.stretch(text), ScanEvent.spacing(text), ScanEvent.bitCount(text), ValueFault.together(TogetherFault(.unknownWord, at: 1)),
            fields, panel, ScanPanel.Kept(number: 1, held: ScanPanel.Held(found: 1, before: nil), fields: fields, news: nil), area,
            ScanPlace(address: number, bytes: bytes, form: .utf8), block, block.form, result, typed, finds, TypedValue.Number.decimal(1, finds: finds),
            together, try XCTUnwrap(together.values.first), try XCTUnwrap(together.values.first).what, one, one.test, hits, try ScanBits(String(number, radix: 2)),
            ScanBlock.Form.typed(offsets: [0], types: [1], values: bytes), ScanBlock.Form.together(hits), PatternRefusal.notBit("o", at: 0),
            ScanNote(text: text, offer: text), ScanLook(isThere: true, isOn: true, reason: text, title: text, voice: text, key: nil),
            SeenBytes(start: number, bytes: bytes.map { $0 }), SeenBytes.Byte.value(bytes[0]), Amount(mantissa: Int128(number), exponent: 0),
            PatternRefusal.notHex("o", at: 0), ValueFault.pattern(.notHex("o", at: 0)),
            field, StructureEdit(name: text), column, try StructureCells(page: StructurePage(), columns: [column]), StructureChange(before: bytes, times: 1, round: 1),
            StructureSample(address: number, bytes: bytes), head, item, path,
            StructureWay(path: path, type: .uint64, reason: .number, values: [bytes]), try XCTUnwrap(StructureWaySearch(addresses: [number, number], groups: [0, 1])),
            StructureBelowFind(path: path, type: .text(4), address: number, bytes: bytes), StructureBelowSearch(address: number, wish: try StructureBelowWish(word: text, ignoresCase: false, locale: Locale(identifier: "en_US"))),
            StructureModel.Changes(heads: [StructureModel.Change(id: StructureID(number: 1), before: head, after: head)], fields: [StructureModel.Change(id: StructureFieldID(number: 1), before: item, after: item)]),
            StructureRow(id: StructureRowID([]), field: field, path: path, canOpen: false, isOpen: false), savedField, savedStructure, StructureSaved(structures: [savedStructure]),
            PlaceDistance(1), place, place.base, named, named.base, entry, PlaceLibrary.named(text), PlaceState.at(number), PlaceLibraries([entry], number: number),
            PlaceRefusal(reason: .tooLong(limit: 1), range: 0..<4, suggestion: text), PlaceRead(place: place, quoted: text),
            keptPath, following, followRound, KeptWay(parts: [wayPart]), wayPart, choice, data, content, extra, line, treeItem, change, KeptTree.Changes(items: [change], topBefore: [], topAfter: []), KeptState.bytes(bytes), write, plan,
            KeptAnswer.done(old: bytes), KeptUndo.write(plan), file, KeptFileProgram(name: text, bundleID: text), file.frame, KeptJSON.text(text),
            KeptMerge.Adding(parent: nil, lines: [line]), KeptMerge.Meeting(row: KeptID(number: 1), theirs: content, extra: extra),
            ForeignKind.custom(text), ForeignPlace.at(place), row, script, keys, summary, unknown, list, tag, ForeignXML.Piece.open(tag),
            ProgramIdentity(path: "/" + text, id: text), WriteAnswer.written(old: bytes), WriteAnswer.changed(now: bytes, wrote: true),
            PointerKey(first: number, second: number), PointerMapBytes(bytes: bytes),
            AddressToken.Kind.word(text), AddressToken(kind: .word(text), range: 0..<4), AddressPointer.value(number), AddressRegister.value(number), AddressStop(.value(number)),
            mark, MarkState.bytes(bytes), slot, registers, part, markChange, MarkToolWord.note(1, [mark]),
            part.place, MarkTrap(number: number, thread: number, at: number), lately, journal, MarkHandler(port: 7), MarkBytes(bytes[...]), coming,
            question, hit,
            MemoryChange(address: number, new: bytes, expected: bytes), MemoryChanged.written(old: bytes), held, files, files.page(from: 0),
            // #3514
            MemoryTextsWish(number: 1, typed: text), MemoryText(address: number, length: 400, form: .utf8, now: .text(bytes)), MemoryText.Now.text(bytes),
            MemoryTextsPage(number: 1, count: 2, rows: [MemoryText(address: number, length: 400, form: .utf8, now: .text(bytes))]),
        ]
    }

    func testNoWayToWriteOneOutShowsWhatItHolds() throws {
        for value in try samples() {
            for (way, text) in ways(value) {
                XCTAssertEqual(found(text), [], "\(name(value)), \(way)")
                XCTAssertFalse(text.isEmpty, "\(name(value)), \(way)")
            }
        }
    }

    /// Those of the pointer map say their name only, to a debugger too.
    func testAPrivateTypeShowsItsNameOnly() {
        for (way, text) in ways(PointerPair(place: Self.number, value: Self.number)) {
            XCTAssertEqual(found(text), [], way)
            XCTAssertTrue(text.contains("PointerPair") && !text.contains("place"), "\(way): \(text)")
        }
    }

    /// The row above would see each secret, hex bytes too.
    func testATypeWithoutSizesWouldBeSeen() {
        struct Bare { let text = ProcessMemoryEngineSizesTests.text, bytes = ProcessMemoryEngineSizesTests.bytes, number = ProcessMemoryEngineSizesTests.number }
        for (way, text) in ways(Bare()) { XCTAssertEqual(found(text).count, 5, way) }
        XCTAssertEqual(found(Self.bytes.map { String($0, radix: 16) }.joined(separator: ", ")).count, 1)
    }

    /// Conform, but their printed form is in no sample yet: each needs one above (then it leaves this list).
    private static let noSampleYet: Set<String> = Set("""
        AddressLexer AddressParser AddressWork ForeignListReader ForeignXML ImageNameReader ImageReader KeptFollowed KeptFound KeptJSONReader KeptJSONWriter KeptList KeptMerge KeptPaths.Item KeptReads.Row KeptShift KeptShift.Row KeptTree KeptValue.Number MarkCleaner MarkTakeBack MarkTool MemoryAnswer MemoryAsk MemoryRow MemorySearch MemorySpot PlaceReader PlaceWord PointerMapTables PointerResultsHead PointerResultsTables PointerSearchStep ProgramAnswer ProgramExportsSource ProgramModuleReader ProgramNames ProgramNames.Slot ProgramToolSource ScanPattern ScanSession ScanShare ScanShare.Part ScanWork ScanWork.Piece StructureGuess StructureJudge StructureList StructureModel StructureModel.Change StructurePage StructureWatch
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Nothing typed and nothing read is printed from these, by group.
    private static let nothingToHide: [String: String] = [
        // #3484: the reader of a formula and what runs it never leave their file; the rest are our own words and numbers.
        "formula": "FormulaLexer FormulaParser FormulaParser.Draft FormulaParser.Function FormulaParser.Kind FormulaParser.Part FormulaParser.Place FormulaRun FormulaToken FormulaToken.Kind FormulaMistake FormulaMistake.Reason ScanFormula.Act ScanFormula.Gives ScanFormula.Reckoning ScanFormula.Step",
        // Never leaves its file or function, or only inside a type that hides it.
        "private": "AddressText.Row ForeignListReader.Lines GroupCompareTally GroupCompareTally.Most HeldTest ImageClassMemory ImageClassReader ImageClassReader.Form ImageClassReader.Part ImageNameReader.Branch KeptFile.Stop KeptFollowing.Now KeptGround KeptList.FrameChange KeptList.Key KeptList.Step KeptList.ValueChange KeptList.Work KeptMatch KeptMatch.Key KeptMatch.Queue KeptMatch.Target KeptMatch.Typed KeptMatch.Whole KeptText.LineReader KeptText.Stop LineReader LineReader.Word MarkCleanerEnd MarkLately.Spot MarkStream MarkStream.Got MarkToolEnd MemoryReading.End ObjectKindReader.Bare PlaceReader.Part ProgramModuleReader.Info ProgramNames.Job ProgramNames.State ProgramOwnCache.OwnMemory ScanPattern.Anchor ScanSession.Outcome ScanSession.Repeat ScanShelf.Entry ScanTogether.Typed StructureGuesser StructureGuesser.Run StructureGuesser.Tally StructureJudge.Group StructureJudge.Spread StructureList.Branch StructureList.Step StructureList.Way StructureWatch.Cell StructureWatch.Row StructureWaySearch.Lead StructureWaySearch.Node StructureWaySearch.Part StructureWaySearch.Phase StructureWaySearch.Slot TextReader TogetherFinder",
        // Their printed form is compared by a row (the tool's test rig): left as it is.
        "printed": "ScanEnding ScanRange",
        // Where something is, never what is there.
        "places": "AddressRange ChangedPages ByteFind ByteFind.Piece ByteFind.Step ByteFind.Way ByteLayout ByteRegions ByteRow ByteSelection ImageEntry ImageRooms KeptReads KeptReads.Piece KeptTaken MachMap MachRegion MarkRegion MemoryKindWalk MemoryRegion RegionWalk PlaceLibraries.Stretch ScanDetail ScanPart",
        // Our own words, kinds, numbers, limits and handles.
        "ours": "AddressFault AddressMatch.Kind AddressMistake AddressMistake.Reason AddressText.Takes AddressWords AgentPermission AgentPermission.Access AgentPermission.After AgentPermission.Answer AgentPermission.Button AgentPermission.Closing AgentPermission.Command AgentPermission.EndCause AgentPermission.EndStep AgentPermission.Event AgentPermission.Order AgentPermission.PutBackCount AgentPermission.PutBackResult AgentPermission.Question AgentPermission.Question.Step AgentPermission.Refusal AgentPermission.State AgentPermission.WriteResult AgentRefusals AgentRefusals.Key BitsFault ByteCode ByteCopy ByteCopy.Form ByteMove BytePasteFault BytePointer ByteSign ByteWanted.Kind ByteWay DecimalRounding EndingFault FileCalls ForeignAddress ForeignColor ForeignKey ForeignListFault ForeignListFault.Reason ForeignListLimits ForeignListWords ForeignMark ForeignPart GroupCompareGroup GroupCompareKind GroupCompareNothing GroupCompareNumber GroupCompareRefusal GroupCompareWords ImageClassLimit ImageDamage ImageDamage.Part ImageDamage.Reason ImageEntry.Marks ImageFault ImageHead.Table ImageKind ImageLibrary.Way ImageLimit ImageName.Kind ImagePart ImagePlatform ImageProcessor ImageReadable ImageSelectorBase ImageSort ImageVersion ImageWords ImageWork KeptAct KeptAct.Kind KeptBelow KeptBits KeptChoiceFault KeptChoiceFault.Reason KeptColor KeptColumn KeptFileFault KeptFileFault.Part KeptFileFault.Reason KeptFileFault.Spot KeptFileLimits KeptFileValues KeptID KeptJSONFault KeptKind KeptLength KeptLimits KeptMerge.Choice KeptMiss KeptMissed KeptMoveChoice KeptMoveFault KeptNote KeptPathFault KeptPaths KeptPlan.Way KeptRefusal KeptReport KeptShift.Outcome KeptShow KeptShown KeptSpot KeptText KeptTextFault KeptTextFault.Reason KeptValue KeptWords LabText LibraryRangeFault LiveCount MachCalls MachPause MachReader MachTask MachWriter MapEntry MarkAnswer MarkCleaner.Phase MarkCleanerWord MarkFate MarkFateReader MarkFateWriter MarkFault MarkHandlers MarkIdentity MarkJournal.Look MarkJournal.Stand MarkLimits MarkOutcome MarkOwner MarkPipe MarkPipe.Failure MarkPortGiver MarkPortGiver.Step MarkPortTaker MarkPortTaker.Step MarkPortTaker.Take MarkProgram MarkProgram.Exit MarkProtection MarkRefusal MarkReport MarkReport.Code MarkSender MarkSlotPlace MarkSlotPlace.Kind MarkTakeBack.Phase MarkThreads MarkTool.Phase MarkUnproven MarkWire MarkWireEnd MemoryHold.Way MemoryKinds MemoryMapMade MemoryMapProgress MemoryMapStop MemoryMapWish MemoryMayChange MemoryNews MemoryNo MemoryObstacle MemoryOver MemoryOver.Kind MemoryPathsAsk MemoryPathsAsk.Why MemoryPathsCheckProgress MemoryPathsCheckStop MemoryPathsChecked MemoryPathsFound MemoryPathsFound.End MemoryPathsProgress MemoryPathsStop MemoryTextKind MemoryTextsFound MemoryTextsFound.End MemoryTextsLimits MemoryTextsProgress MemoryTextsStop ObjectKind.Source ObjectKindLimit ObjectKindWords ObjectLanguage OldCopy OldValueFault OldValueFault.Step OldValueFile OwnNameAct OwnNameAct.Kind OwnNameID OwnNameLeft.Part OwnNamePlace.Mark OwnNameRun OwnNamesLimits OwnNamesMerge.Choice OwnNamesWords OwnTypeLink OwnTypeMiss OwnTypeSearchFault OwnTypeWords OwnTypesKept.TooLong OwnTypes.Entry OwnTypes.Entry.Key OwnTypes.Stop PageNeed PauseAnswer PieceCompare PieceCompare.Area PieceFault PieceHits PlaceFault PlaceRefusal.Reason PlaceText PlaceWords PointerCheckStop PointerCheckWords PointerCompareFault PointerCompareWords PointerHandFault PointerKeys PointerMap.Order PointerMapAccess PointerMapCalls PointerMapEnd PointerMapFault PointerMapHead PointerMapHead.Part PointerMapHead.Table PointerMapMaker.Room PointerMapMapping PointerMapMemory PointerMapPassing PointerMapPassingFile PointerMapProgress PointerMapReader PointerMapRegion.Tag PointerMapRoom PointerMapSettings PointerMapStop PointerMapWords PointerMapWriter.Limits PointerMapWriter.Phase PointerMapWriter.Reader PointerMapWriter.Run PointerPathsJob.Stand PointerResultsEnd PointerResultsRow PointerResultsWords PointerResultsWriter.Lack PointerResultsWriter.Limits PointerResultsWriter.Phase PointerSearchCrew.Limits PointerSearchCrew.Turn PointerSearchCrewFault PointerSearchCrewOutcome PointerSearchRestFault PointerSearchRestWords PointerSearchCrewProgress PointerSearchFault PointerSearchOutcome PointerSearchOutcome.End PointerSearchProgress PointerSearchWords PortPermit ProgramGroup ProgramListState ProgramModuleFault ProgramNameKind ProgramNames.Layer ProgramNames.Mark ProgramNamesProgress ProgramNamesState ProgramNamesWords ProgramReadableIndex.Entry RangedMemory ReadFault RegionFilter RuleKind RuleRefusal RuleRefusal.Field SavedListFault SavedListFile SavedMemoryFault SavedMemoryRefusal SavedMemoryWords SavedMemoryWriter.End ScanBase ScanBeside ScanControl ScanEnd ScanKey ScanLimits ScanOutcome ScanPanel.Held ScanPanel.News ScanPanel.Phase ScanPanel.Standing ScanProgramEvent ScanProgress ScanRefusal ScanSettings ScanShelf.Place ScanStill ScanStop ScanSubject ScanTable.Spot ScanTableKind ScanTogether.Kind ScanTogether.Order ScanTypes ScanWords ScanWork.Buffer SessionToken ShownEnd ShownSpan SlotBits StructureAct StructureAct.Kind StructureAnswer StructureBelowWords StructureBytes StructureCompareRefusal StructureCompareSettings StructureCompareSettings.Pointers StructureCompareSettings.Tolerance StructureCompareWords StructureCompared StructureDifference StructureEdit.Color StructureFieldID StructureGap StructureGuess.Certainty StructureGuess.Reason StructureGuessLimits StructureGuessRefusal StructureID StructureJudge.Rule StructureLimits StructureLink StructureModel.Span StructureOpened StructurePage.Piece StructurePage.Spot StructurePlausible StructureRefusal StructureRowID StructureSavedFault StructureSavedFault.Reason StructureText StructureType StructureWatchLimits StructureWayLimits StructureWaySettings StructureWayWords StructureWords TargetIdentity TargetRefusal TargetToken TextForm TextForms TogetherFault TogetherFault.Failure TogetherFault.Reason TypeHits TypedValueRefusal ValueShape ValueType WriteObstacle MemoryReading",
    ]

    /// A type that is added to the three targets later is red here until it is sampled, private by PointerMapPrivate or in a list.
    func testEachTypeOfTheEngineIsInAList() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let declaration = /^\s*(?:@\w+(?:\([^)]*\))? +)*(?:(?:package|public|internal|fileprivate|private|final|indirect|nonisolated) +)*(struct|enum|class|actor|extension) +([\w.]+)/
        var types: Set<String> = [], byName: Set<String> = [], conforming: Set<String> = []
        for target in ["ProcessMemoryCore", "ProcessMemoryRestore", "ProcessMemoryRestoreWire"] {
            let folder = sources.appendingPathComponent(target)
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
                var depth = 0, scopes: [(name: String, depth: Int)] = [], isLong = false
                for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false) {
                    if line.ranges(of: "\"\"\"").count % 2 == 1 { isLong.toggle(); continue }
                    if isLong { continue }
                    let code = String(line).replacing(/"(?:\\.|[^"\\])*"/, with: "\"\"").components(separatedBy: "//")[0]
                    if let match = code.firstMatch(of: declaration), match.2 != "func", match.2 != "var" {
                        let qualified = (scopes.map(\.name) + [String(match.2)]).joined(separator: ".")
                        if match.1 != "extension" {
                            types.insert(qualified)
                            if code.contains("PointerMapPrivate") { byName.insert(qualified) }
                        } else if code.contains(/:\s*(SizesOnly|MarkSizesOnly|CustomReflectable)\b/.wordBoundaryKind(.simple)) {
                            conforming.insert(qualified)
                        }
                        if code.contains("{") { scopes.append((String(match.2), depth)) }
                    }
                    depth += code.count { $0 == "{" } - code.count { $0 == "}" }
                    while let last = scopes.last, depth <= last.depth { scopes.removeLast() }
                }
                XCTAssertEqual(depth, 0, "\(file.lastPathComponent): the braces were not counted right")
            }
        }
        let sampled = Set(try samples().map { name($0) }).subtracting(["LabQuestion", "ProcessLabHit"])
        let quiet = Set(Self.nothingToHide.values.flatMap { $0.split(separator: " ").map(String.init) })
        let lists: [Set<String>] = [sampled, byName, Self.noSampleYet, quiet]
        let what = "give it sizes (SizesOnly) and a sample, or put it in nothingToHide"
        let all = lists.reduce(Set<String>()) { $0.union($1) }
        XCTAssertEqual(types.subtracting(all).sorted(), [], what)
        XCTAssertEqual(all.subtracting(types).sorted(), [], "no such type any more")
        for (at, one) in lists.enumerated() {
            for other in lists[(at + 1)...] { XCTAssertEqual(one.intersection(other).sorted(), [], "in two lists") }
        }
        XCTAssertEqual(conforming.subtracting(sampled).subtracting(Self.noSampleYet).sorted(), [], what)
        XCTAssertEqual(sampled.union(Self.noSampleYet).subtracting(conforming).sorted(), [], "its sizes are gone")
    }
}
