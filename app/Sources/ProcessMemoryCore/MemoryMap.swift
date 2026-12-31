import Foundation

// #3467: the words of Prosper and its memory tool about a map of pointers. The map itself stays in the tool.

/// What goes into the map. Its names are those of PointerMapSettings, and so are the usual values.
package struct MemoryMapWish: Equatable, Sendable {
    package var step: Int, readOnlyToo: Bool, mappedFiles: Bool, systemLibraries: Bool

    package init(step: Int = 8, readOnlyToo: Bool = false, mappedFiles: Bool = false, systemLibraries: Bool = false) {
        (self.step, self.readOnlyToo, self.mappedFiles, self.systemLibraries) = (step, readOnlyToo, mappedFiles, systemLibraries)
    }

    /// Both ends ask it.
    package var makesSense: Bool { PointerMapSettings.steps.contains(step) }

    package var settings: PointerMapSettings {
        var settings = PointerMapSettings()
        (settings.step, settings.readOnlyToo, settings.mappedFiles, settings.systemLibraries) = (step, readOnlyToo, mappedFiles, systemLibraries)
        return settings
    }
}

package struct MemoryMapProgress: Equatable, Sendable {
    /// Bytes looked at, of all. When both are the same the file is being put together.
    package let done: UInt64, all: UInt64
    package let pointers: UInt64
    package init(done: UInt64, all: UInt64, pointers: UInt64) { (self.done, self.all, self.pointers) = (done, all, pointers) }

    package var fits: Bool { done <= all }
}

/// The map is there, open in the tool.
package struct MemoryMapMade: Equatable, Sendable {
    /// Each counted once.
    package let pointers: UInt64
    /// Bytes of its file.
    package let size: UInt64
    /// A part of the memory could not be read: paths can be missing.
    package let hasGaps: Bool
    /// The program loaded or unloaded a file meanwhile: places in its libraries may be of before or after that.
    package let hasLoaded: Bool

    package init(pointers: UInt64, size: UInt64, hasGaps: Bool, hasLoaded: Bool) {
        (self.pointers, self.size, self.hasGaps, self.hasLoaded) = (pointers, size, hasGaps, hasLoaded)
    }

    /// Whether a file of this size can hold so many.
    package var fits: Bool { PointerMap.size(ofPairs: pointers) <= size }
}

/// Why there is no map. The end of the program is the end of the tool and says so itself.
package enum MemoryMapStop: UInt8, Sendable, CaseIterable {
    case cancelled = 1, nothingToRead, unreadable, noModuleList, tooManyModules
    /// The program was just changing its list of loaded files.
    case changing
    case size, freeSpace, file

    /// For a person; nil: they cancelled it themselves. `limit`: of what it ran into.
    package func words(limit: UInt64, locale: Locale = .current) -> String? {
        switch self {
        case .cancelled: nil
        case .nothingToRead: "This program has no memory that a map could be made of."
        case .unreadable: MemoryNo.unreadable.words
        case .noModuleList: MemoryNo.noModuleList.words
        case .tooManyModules: MemoryNo.tooManyModules.words
        case .changing: "The program was just loading something. Try again in a moment."
        case .size: "Stopped: the map needs more than \(ScanWords.bytes(limit, .file, locale)) on the disk."
        case .freeSpace: "Stopped: \(ScanWords.bytes(limit, .file, locale)) of the disk must stay free. Make some room and try again."
        case .file: "The map stopped: it could not be written to the disk."
        }
    }
}
