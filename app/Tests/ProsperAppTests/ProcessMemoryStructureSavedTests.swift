import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3394: structures as plain values and back: all or nothing, whatever a file says.
final class ProcessMemoryStructureSavedTests: XCTestCase {
    private typealias Saved = StructureSaved

    private func fault(_ saved: StructureSaved, _ limits: StructureLimits = StructureLimits()) -> StructureSavedFault? {
        do { _ = try StructureList(saved, limits: limits); return nil } catch { return error }
    }

    private func full() throws -> StructureList {
        var list = StructureList()
        let other = try list.addStructure(named: "Other")
        let types: [StructureType] = ValueType.allCases.map { .value($0) }
            + [.pointer(nil), .pointer(StructureLink(other)), .pointer(StructureLink(other, into: -3)), .text(7), .wideText(8),
               .bytes(9), .inner(other)]
        var fields: [StructureField] = []
        for (at, type) in types.enumerated() {
            fields.append(StructureField(offset: Int64(at / 2) * 16 - 32, name: at % 3 == 0 ? "" : "f\"\(at)\n", type: type,
                                         show: KeptShow.allCases[at % KeptShow.allCases.count],
                                         color: at % 4 == 0 ? nil : KeptColor.allCases[at % KeptColor.allCases.count]))
        }
        let main = try list.addStructure(named: "Main", fields)
        let first = try XCTUnwrap(list.fields(of: main).first)
        let local = try list.addLocal([StructureField(offset: .min, type: .value(.int8))], to: first, into: 5)
        try list.addLocal([StructureField(offset: 0, type: .pointer(StructureLink(main)))],
                          to: try XCTUnwrap(list.fields(of: local).first))
        return list
    }

    func testThereAndBack() throws {
        let list = try full(), saved = list.saved
        XCTAssertEqual(saved.structures.map(\.name), ["Other", "Main", nil, nil])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(saved)
        let back = try StructureList(try JSONDecoder().decode(StructureSaved.self, from: data))
        XCTAssertEqual(back.saved, saved)
        XCTAssertNil(back.undoAct, "reading is no act")
        XCTAssertEqual(back.shared.map { back.name(of: $0) }, ["Other", "Main"])
        XCTAssertEqual(back.shared.map { back.uses(of: $0) }, list.shared.map { list.uses(of: $0) })
        func plain(_ list: StructureList) -> [StructureField?] {
            list.fields(of: list.shared.last ?? StructureID(number: 0)).map { list[$0] }.map { field in
                guard var field, field.type.structure != nil else { return field }
                field.type = .pointer(nil)
                return field
            }
        }
        XCTAssertEqual(plain(back), plain(list))
        XCTAssertEqual(try StructureList(StructureSaved()).saved, StructureSaved())
    }

    func testAddingBesideThoseThatAreThereIsOneAct() throws {
        var list = try full()
        let before = StructureLook(list), saved = list.saved
        let new = try list.add(saved)
        XCTAssertEqual(new.map { list.name(of: $0) }, ["Other", "Main"])
        XCTAssertEqual(list.saved.structures.count, 8)
        XCTAssertEqual(list.undoAct, StructureAct(kind: .addStructures, count: 4))
        XCTAssertTrue(list.undo())
        XCTAssertEqual(StructureLook(list), before)
        XCTAssertTrue(list.redo())
        XCTAssertEqual(list.saved.structures.count, 8)
    }

    func testADamagedFormGivesAFaultAndNothingElse() throws {
        func one(_ field: Saved.Field) -> Saved { Saved(structures: [.init(name: "S", fields: [.init(offset: 0, type: "int8"), field])]) }
        func at(_ structure: Int?, _ field: Int?, _ reason: StructureSavedFault.Reason) -> StructureSavedFault {
            StructureSavedFault(structure: structure, field: field, reason: reason)
        }
        let rows: [(Saved, StructureSavedFault)] = [
            (one(.init(offset: 0, type: "")), at(0, 1, .type)),
            (one(.init(offset: 0, type: "Int32")), at(0, 1, .type)),
            (one(.init(offset: 0, type: "int32", length: 4)), at(0, 1, .length)),
            (one(.init(offset: 0, type: "pointer", length: 8)), at(0, 1, .length)),
            (one(.init(offset: 0, type: "text")), at(0, 1, .length)),
            (one(.init(offset: 0, type: "bytes", length: .max)), at(nil, nil, .refused(.length(limit: 65_536)))),
            (one(.init(offset: 0, type: "bytes", length: -1)), at(nil, nil, .refused(.length(limit: 65_536)))),
            (one(.init(offset: 0, type: "wideText", length: 3)), at(nil, nil, .refused(.oddLength))),
            (one(.init(offset: 0, type: "int8", show: "loud")), at(0, 1, .show)),
            (one(.init(offset: 0, type: "int8", color: "pink")), at(0, 1, .color)),
            (one(.init(offset: 0, type: "int8", structure: 0)), at(0, 1, .linkOfOther)),
            (one(.init(offset: 0, type: "int8", into: 1)), at(0, 1, .linkOfOther)),
            (one(.init(offset: 0, type: "pointer", into: 1)), at(0, 1, .linkOfOther)),
            (one(.init(offset: 0, type: "structure")), at(0, 1, .link)),
            (one(.init(offset: 0, type: "pointer", structure: 1)), at(0, 1, .link)),
            (one(.init(offset: 0, type: "pointer", structure: -1)), at(0, 1, .link)),
            (one(.init(offset: 0, type: "structure", structure: .max)), at(0, 1, .link)),
            (one(.init(offset: 0, type: "structure", structure: 0)), at(nil, nil, .refused(.holdsItself))),
            (one(.init(offset: .max, type: "int16")), at(nil, nil, .refused(.outside))),
            (one(.init(offset: 0, name: String(repeating: "n", count: 201), type: "int8")), at(nil, nil, .refused(.nameTooLong(limit: 200)))),
            (Saved(structures: [.init(name: "", fields: [])]), at(nil, nil, .refused(.nameMissing))),
            // Local ones: with no field, with two, and two that hold only each other.
            (Saved(structures: [.init(name: "S", fields: []), .init(name: nil, fields: [])]), at(1, nil, .owner)),
            (Saved(structures: [.init(name: nil, fields: []), .init(name: "S", fields: [
                .init(offset: 0, type: "pointer", structure: 0), .init(offset: 8, type: "pointer", structure: 0)])]), at(1, 1, .owner)),
            (Saved(structures: [.init(name: nil, fields: [.init(offset: 0, type: "pointer", structure: 1)]),
                                .init(name: nil, fields: [.init(offset: 0, type: "pointer", structure: 0)])]), at(0, nil, .owner)),
        ]
        for (number, (saved, wanted)) in rows.enumerated() {
            XCTAssertEqual(fault(saved), wanted, "\(number)")
            var list = try full()
            let before = StructureLook(list), act = list.undoAct
            XCTAssertThrowsError(try list.add(saved), "\(number)")
            XCTAssertEqual(StructureLook(list), before, "\(number)")
            XCTAssertEqual(list.undoAct, act, "\(number)")
        }
    }

    func testLimitsOfAForm() {
        var limits = StructureLimits()
        (limits.structures, limits.fields, limits.allFields, limits.depth) = (3, 2, 3, 2)
        func many(_ counts: Int...) -> Saved {
            Saved(structures: counts.map { .init(name: "S", fields: Array(repeating: .init(offset: 0, type: "int8"), count: $0)) })
        }
        XCTAssertNil(fault(many(2, 1, 0), limits))
        XCTAssertEqual(fault(many(0, 0, 0, 0), limits)?.reason, .refused(.tooManyStructures(limit: 3)))
        XCTAssertEqual(fault(many(0, 3), limits), StructureSavedFault(structure: 1, reason: .refused(.tooManyFields(limit: 2))))
        XCTAssertEqual(fault(many(2, 2), limits)?.reason, .refused(.tooManyFieldsInAll(limit: 3)))
        let chain = Saved(structures: (0..<3).map { at in
            .init(name: "S", fields: at == 0 ? [] : [.init(offset: 0, type: "structure", structure: at - 1)])
        })
        XCTAssertEqual(fault(chain, limits)?.reason, .refused(.tooDeep(limit: 2)))
        // As many local ones one behind the other as there can be structures: no depth of calls.
        let long = Saved(structures: (0..<1_000).map { at in
            .init(name: at == 0 ? "S" : nil, fields: at == 999 ? [] : [.init(offset: 0, type: "pointer", structure: at + 1)])
        })
        XCTAssertNil(fault(long))
    }

    /// Each part taken out of the written form or made another type: a list or an error, and never a crash.
    func testEachPartMissingOrWrong() throws {
        let data = try JSONEncoder().encode(try full().saved)
        let whole = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let wrong: [Any?] = [nil, NSNull(), "x", -1, 1e300, [Any](), [String: Any]()]
        var tried = 0, refused = 0
        func read(_ object: [String: Any]) throws {
            tried += 1
            let data = try JSONSerialization.data(withJSONObject: object)
            do {
                let list = try StructureList(try JSONDecoder().decode(StructureSaved.self, from: data))
                XCTAssertEqual(try StructureList(list.saved).saved, list.saved)
            } catch { refused += 1 }
        }
        let structures = try XCTUnwrap(whole["structures"] as? [[String: Any]])
        for value in wrong {
            var changed = whole
            changed["structures"] = value
            try read(changed)
            for (at, structure) in structures.enumerated() {
                func put(_ new: [String: Any]) throws {
                    var all = structures
                    all[at] = new
                    try read(["structures": all])
                }
                for key in ["name", "fields"] {
                    var new = structure
                    new[key] = value
                    try put(new)
                }
                let fields = structure["fields"] as? [[String: Any]] ?? []
                for (number, field) in fields.enumerated() {
                    for key in ["offset", "name", "type", "length", "show", "color", "structure", "into"] {
                        var new = field, all = fields
                        new[key] = value
                        all[number] = new
                        var other = structure
                        other["fields"] = all
                        try put(other)
                    }
                }
            }
        }
        XCTAssertGreaterThan(tried, 1_000)
        XCTAssertGreaterThan(refused, tried / 4)
        XCTAssertLessThan(refused, tried)
        for needed in ["{}", #"{"structures":[{"name":"S"}]}"#, #"{"structures":[{"name":"S","fields":[{"type":"int8"}]}]}"#,
                       #"{"structures":[{"name":"S","fields":[{"offset":0}]}]}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(StructureSaved.self, from: Data(needed.utf8)), needed)
        }
    }

    func testWordsOfAFaultSayWhere() {
        let english = Locale(identifier: "en_US")
        XCTAssertEqual(StructureWords.saved(StructureSavedFault(structure: 0, field: 1_233, reason: .type), locale: english),
                       "Structure 1, field 1,234: The type of the field is not known.")
        XCTAssertEqual(StructureWords.saved(StructureSavedFault(reason: .refused(.holdsItself)), locale: english),
                       "A structure cannot lie inside itself. Use a pointer to it instead.")
    }
}
