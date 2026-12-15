import Foundation
import XCTest

extension XCTestCase {
    /// A fresh folder under <temp>/prosper-tests/<name>-<uuid>, removed when the test ends. Every ProsperWinKit row
    /// works in one of these, never in the real %LOCALAPPDATA%\Prosper (the temp folder itself lives under %LOCALAPPDATA%).
    func tempFolder(_ label: String = #function) throws -> URL {
        let name = label.filter { $0.isLetter || $0.isNumber }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prosper-tests", isDirectory: true)
            .appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }
}
