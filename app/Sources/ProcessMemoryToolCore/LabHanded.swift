import ProcessMemoryCore
import ProsperAppStageCore

/// #3614: the open file of a map or of a list of paths on its way from the tool to Prosper, which holds it and never looks into it; #3615: and of a
/// map on its way from there to the next tool.
package struct LabHanded: Equatable, Sendable {
    /// The most a map may have (PointerMapWriter.Limits). The longest list has less: 2^26 paths of 96 bytes.
    package static let mostBytes: UInt64 = 20 << 30

    /// Bytes, as the tool says.
    package let size: UInt64
    /// It goes with the first byte of the frame (LabOutbox).
    package let file: StageFile

    package init(size: UInt64, file: StageFile) { (self.size, self.file) = (size, file) }

    /// In the tool: the same open file under a number of its own, so the map may go meanwhile. nil: it cannot be handed on.
    init?(_ handed: PointerHandedFile) {
        guard let file = handed.use({ StageFile(copying: $0) }) else { return nil }
        self.init(size: handed.size, file: file)
        guard isRight else { return nil }
    }

    /// sec-1, H3: each end looks.
    package var isRight: Bool { file.isAsTold(size: size, limit: Self.mostBytes) }

    package static func == (a: LabHanded, b: LabHanded) -> Bool { a.size == b.size && a.file === b.file }
}
