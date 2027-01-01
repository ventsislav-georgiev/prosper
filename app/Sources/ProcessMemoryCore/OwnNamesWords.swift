import Foundation

/// #3427: the texts of own names.
public enum OwnNamesWords {
    public static func mark(_ mark: OwnNamePlace.Mark) -> String {
        switch mark {
        case .fixed: "Fixed place"
        case .workedOut: "Worked out"
        case .thisRun: "This run only"
        }
    }

    /// Below the field for a name; nil when there is nothing to say.
    public static func hint(_ rule: OwnNameRule) -> String? {
        let typed = ImageReadable.shown(rule.written)
        if rule.readsAsNumber { return "Without quotes this is read as a number. In an address, type \(typed)." }
        return rule.needsQuotes ? "In an address, type \(typed)." : nil
    }

    public static func refusal(_ refusal: OwnNameRefusal, locale: Locale) -> String {
        switch refusal {
        case .empty: "Type a name."
        case .tooLong(let limit): "A name can have \(number(limit, locale)) characters at most."
        case .hiddenSign: "There is a character in the name that cannot be seen. Delete it."
        case .register: "This is the name of a register. Choose another name."
        case .taken: "There is already a name like this. Capital and small letters make no difference."
        case .noteTooLong(let limit): "A note can have \(number(limit, locale)) characters at most."
        case .tooMany(let limit): "There can be \(number(limit, locale)) names at most."
        case .nothingChosen: "No name is selected."
        case .noSuchName: "That name is no longer there."
        case .nothingToConfirm: "None of the selected names belongs to another version."
        case .noProgram: "Choose a program first."
        case .address(let outcome): AddressWords.sentence(outcome, locale: locale)
        case .needs(let name): needs(name)
        case .circle: circle
        case .tooDeep(let limit): tooDeep(limit, locale)
        case .textTooLong(let limit):
            "The address of another name contains this one and would become longer than \(number(limit, locale)) characters."
        case .outdated: "The names have changed since. Look at them again."
        case .otherProgram: "Another program is open now, and this address belongs to the one before. Nothing was kept."
        }
    }

    /// Beside a name; nil when it is simply here.
    public static func state(_ state: OwnNameState, locale: Locale) -> String? {
        switch state {
        case .here: nil
        case .noProgram: "No program is chosen."
        case .notLoaded: "The library is not loaded."
        case .otherVersion(let address):
            "This is another version of the file. The place is probably \(PlaceText.hex(address)). "
                + "Nothing can be changed there until you confirm it."
        case .otherRun: "This belongs to an earlier run of the program. Give it a new address."
        case .loading: "Still loading what this needs."
        case .nowhere(let fault): self.fault(fault, locale: locale)
        }
    }

    private static func fault(_ fault: OwnNameFault, locale: Locale) -> String {
        switch fault {
        case .severalLibraries: "Several loaded libraries have this name."
        case .outsideOfLibrary: "The library does not reach that far."
        case .circle: circle
        case .tooDeep(let limit): tooDeep(limit, locale)
        case .needs(let name): needs(name)
        case .address(let outcome): AddressWords.sentence(outcome, locale: locale)
        }
    }

    private static let circle = "This name leads back to itself."
    private static func needs(_ name: String) -> String { "This needs \(AddressWords.name(name)), which has no address now." }
    private static func tooDeep(_ limit: Int, _ locale: Locale) -> String {
        "Names can lead to other names \(number(limit, locale)) times in a row at most."
    }

    /// Below the question for what to do with a file. Nil: nothing to ask.
    public static func question(_ merge: OwnNamesMerge, locale: Locale) -> String? {
        switch merge.otherCount {
        case 0: nil
        case 1: "1 name is already there with another place."
        default: "\(number(merge.otherCount, locale)) names are already there with other places."
        }
    }

    public static func choice(_ choice: OwnNamesMerge.Choice) -> String {
        switch choice {
        case .mine: "Keep Mine"
        case .theirs: "Take Theirs"
        case .both: "Keep Both, Theirs with a Number"
        }
    }

    /// Above the list of those that were left out. Nil: none was.
    public static func left(_ count: Int, locale: Locale) -> String? {
        count == 0 ? nil : "\(names(count, locale)) of the file could not be read."
    }

    /// One of them.
    public static func left(_ left: OwnNameLeft, locale: Locale) -> String {
        let name = left.name.flatMap { $0.isEmpty ? nil : ", " + AddressWords.name($0) } ?? ""
        let why = switch left.reason {
        case .missing(let part): "\(self.part(part)) is missing."
        case .wrong(let part): "\(self.part(part)) is not written as it should be."
        case .refused(let refusal): self.refusal(refusal, locale: locale)
        }
        return "Name \(number(left.number, locale))\(name): \(why)"
    }

    private static func part(_ part: OwnNameLeft.Part) -> String {
        switch part {
        case .name: "The name"
        case .note: "The note"
        case .color: "The color"
        case .place: "The place"
        case .build: "The mark of the library's version"
        case .text: "The address"
        case .builds: "The list of library versions"
        }
    }

    /// For drawing: signs that are not seen are written out, lines stay lines.
    public static func note(_ note: String) -> String {
        note.split(separator: "\n", omittingEmptySubsequences: false).map { ImageReadable.shown(String($0)) }.joined(separator: "\n")
    }

    /// "Undo Delete 4 Names"; put "Redo" in front for a redo.
    public static func act(_ act: OwnNameAct, locale: Locale) -> String {
        let names = act.names == 1 ? "Name" : "\(number(act.names, locale)) Names"
        return switch act.kind {
        case .add: "Add \(names)"
        case .delete: "Delete \(names)"
        case .name: "Rename \(names)"
        case .note: "Change Note of \(names)"
        case .color: "Change Color of \(names)"
        case .place: "Change Address of \(names)"
        case .confirm: "Confirm \(names)"
        case .open: "Open List of Names"
        case .merge: "Merge Names"
        case .lastRun: "Remove \(names) of Last Run"
        }
    }

    private static func names(_ count: Int, _ locale: Locale) -> String { count == 1 ? "1 name" : "\(number(count, locale)) names" }
    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
