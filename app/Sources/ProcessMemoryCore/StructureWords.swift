import Foundation

/// The texts of the structures. None of the reasons carries a name, an offset or a value.
public enum StructureWords {
    public static func name(_ field: StructureField) -> String { field.name.isEmpty ? "No name" : field.name }

    public static func type(_ type: StructureType, locale: Locale) -> String {
        func bytes(_ count: Int) -> String { count == 1 ? "1 byte" : "\(number(count, locale)) bytes" }
        return switch type {
        case .value(let kind): KeptWords.kind(kind)
        case .pointer: "Pointer"
        case .text(let length): "Text, \(bytes(length))"
        case .wideText(let length): "Text with 2 bytes a character, \(bytes(length))"
        case .bytes(let length): length == 1 ? "1 byte" : "Bytes, \(number(length, locale))"
        case .inner: "Structure"
        }
    }

    /// "+18 → +40": a pointer at 18, and the field 40 behind where it leads.
    public static func path(_ path: StructurePath) -> String {
        (path.pointers + [path.offset]).map(offset).joined(separator: " → ")
    }

    public static func offset(_ offset: Int64) -> String { self.offset(Int128(offset)) }

    static func offset(_ offset: Int128) -> String {
        (offset < 0 ? "-" : "+") + String(offset.magnitude, radix: 16, uppercase: true)
    }

    /// Before a shared structure is changed; nil when at most one field uses it.
    public static func changeUsed(_ uses: Int, locale: Locale) -> String? {
        uses > 1 ? "Used by \(number(uses, locale)) fields. The change shows in all of them." : nil
    }

    /// Before a delete.
    public static func delete(uses: Int, locale: Locale) -> String {
        switch uses {
        case ...0: "No field uses this structure."
        case 1: "1 field uses this structure and will lose its link."
        default: "\(number(uses, locale)) fields use this structure and will lose their link."
        }
    }

    public static func refusal(_ refusal: StructureRefusal, locale: Locale) -> String {
        switch refusal {
        case .nothingChosen: "No field is selected."
        case .noSuchStructure: "That structure is no longer in the list."
        case .noSuchField: "That field is no longer in the structure."
        case .tooManyFields(let limit): "A structure can hold \(number(limit, locale)) fields at most."
        case .tooManyFieldsInAll(let limit): "All structures together can hold \(number(limit, locale)) fields at most."
        case .tooManyStructures(let limit): "There can be \(number(limit, locale)) structures at most."
        case .tooDeep(let limit): "Structures can lie inside each other \(number(limit, locale)) deep at most."
        case .tooFarOpen(let limit): "Rows can be opened \(number(limit, locale)) deep at most."
        case .nameTooLong(let limit): "A name can have \(number(limit, locale)) characters at most."
        case .nameMissing: "Type a name for the structure."
        case .length(let limit): "The length can be 1 to \(number(limit, locale)) bytes."
        case .oddLength: "This text has 2 bytes for each character, so its length must be an even number."
        case .outside: "The field would lie outside of all possible offsets."
        case .offsetForMany: "The offset can be changed for one field at a time only."
        case .holdsItself: "A structure cannot lie inside itself. Use a pointer to it instead."
        case .localElsewhere: "This structure belongs to one field only. Share it first to use it in others."
        case .sharedAlready: "This structure is shared already."
        case .localHasNoName: "A structure that belongs to one field has no name. Share it to give it one."
        case .noGaps: "There are no gaps between the fields."
        case .noFilling: "Gaps can be filled with numbers, plain pointers, text or bytes only."
        case .pointerNotRead: "Where the pointer leads has not been read yet."
        case .noAddress: "This is outside of all possible addresses."
        }
    }

    /// "Undo Delete 4 Fields"; put "Redo" in front for a redo.
    public static func act(_ act: StructureAct, locale: Locale) -> String {
        let fields = act.count == 1 ? "Field" : "\(number(act.count, locale)) Fields"
        return switch act.kind {
        case .addFields: "Add \(fields)"
        case .changeFields: "Change \(fields)"
        case .deleteFields: "Delete \(fields)"
        case .moveOffsets: "Move \(fields)"
        case .fillGaps: "Fill Gaps with \(fields)"
        case .addStructures: act.count == 1 ? "Add Structure" : "Add \(number(act.count, locale)) Structures"
        case .addLocal: "Add Structure to Field"
        case .share: "Share Structure"
        case .rename: "Rename Structure"
        case .deleteStructure: "Delete Structure"
        }
    }

    public static func saved(_ fault: StructureSavedFault, locale: Locale) -> String {
        let why = switch fault.reason {
        case .type: "The type of the field is not known."
        case .length: "The type and the length of the field do not fit together."
        case .show: "How the field is shown is not known."
        case .color: "The color of the field is not known."
        case .link: "The field leads to a structure that is not there."
        case .linkOfOther: "Only a pointer or a structure inside another one can lead to a structure."
        case .owner: "A structure without a name of its own must belong to exactly one field."
        case .refused(let refusal): self.refusal(refusal, locale: locale)
        }
        let place = [fault.structure.map { "Structure \(number($0 + 1, locale))" }, fault.field.map { "field \(number($0 + 1, locale))" }]
        let known = place.compactMap { $0 }.joined(separator: ", ")
        return known.isEmpty ? why : "\(known): \(why)"
    }

    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
