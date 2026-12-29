import Darwin
import Foundation
import ProcessHelperCore
@testable import ProcessHelperService
import XCTest

/// #3200: the file that turns the reads on, written in a folder of the test by the test's own user.
final class ProcessHelperSwitchFileTests: XCTestCase {
    private let file = "process-helper.json"

    /// Not there yet; by its real path, as the temporary folder's usual one goes through a link.
    private func folder() throws -> String {
        let real = try XCTUnwrap(realpath(tempDir("helper-switch-file").path, nil))
        defer { free(real) }
        return String(cString: real) + "/Prosper"
    }
    private func write(_ setting: HelperSwitch, _ folder: String) -> Int32 { HelperSwitchFile.write(setting, folder: folder, owner: getuid()) }
    private func read(_ folder: String) -> HelperSwitch { HelperSwitch.read(folder: folder, owner: getuid()) }
    private func mode(_ path: String) -> mode_t? {
        var facts = stat()
        return lstat(path, &facts) == 0 ? facts.st_mode & 0o7777 : nil
    }
    private func names(_ folder: String) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder) }

    func testOnAndOff() throws {
        let folder = try folder()
        XCTAssertEqual(write(.on(user: 501), folder), 0)
        XCTAssertEqual(read(folder), .on(user: 501))
        XCTAssertEqual(mode(folder), 0o755)
        XCTAssertEqual(mode(folder + "/" + file), 0o600)
        XCTAssertEqual(try names(folder), [file])
        XCTAssertEqual(write(.on(user: 502), folder), 0, "over the old one")
        XCTAssertEqual(read(folder), .on(user: 502))
        XCTAssertEqual(write(.off, folder), 0)
        XCTAssertEqual(read(folder), .off)
        XCTAssertEqual(try String(contentsOfFile: folder + "/" + file, encoding: .utf8), #"{"format":1,"user":0,"reads":false}"#)
    }

    /// It keeps the rights it had: nothing is repaired.
    func testAnUnsafeFolderIsRefused() throws {
        let folder = try folder()
        XCTAssertEqual(mkdir(folder, 0o755), 0)
        for unsafe: mode_t in [0o775, 0o757, 0o777] {
            XCTAssertEqual(chmod(folder, unsafe), 0)
            XCTAssertEqual(write(.on(user: 501), folder), EPERM)
            XCTAssertEqual(mode(folder), unsafe)
            XCTAssertEqual(try names(folder), [])
        }
        XCTAssertEqual(chmod(folder, 0o700), 0)
        XCTAssertEqual(HelperSwitchFile.write(.on(user: 501), folder: folder, owner: getuid() + 1), EPERM, "somebody else's")
        XCTAssertEqual(try names(folder), [])
        XCTAssertEqual(write(.on(user: 501), folder), 0)
        XCTAssertEqual(mode(folder), 0o700, "a safe one stays as it is")
    }

    func testLinks() throws {
        let folder = try folder(), other = folder + "-other", victim = folder + "-victim"
        XCTAssertEqual(mkdir(other, 0o755), 0)
        XCTAssertEqual(symlink(other, folder), 0)
        XCTAssertNotEqual(write(.on(user: 501), folder), 0, "the folder is a link")
        XCTAssertEqual(try names(other), [])
        try Data("mine".utf8).write(to: URL(fileURLWithPath: victim))
        for link in [file, file + ".new"] {
            XCTAssertEqual(symlink(victim, other + "/" + link), 0)
            XCTAssertEqual(write(.on(user: 501), other), 0, link)
            XCTAssertEqual(try String(contentsOfFile: victim, encoding: .utf8), "mine", "nothing is written through it")
            XCTAssertEqual(read(other), .on(user: 501))
            XCTAssertEqual(unlink(other + "/" + file), 0)
        }
    }

    func testNoFolderAboveAndAFileInItsPlace() throws {
        let folder = try folder()
        XCTAssertEqual(write(.off, folder + "/deep"), ENOENT)
        try Data().write(to: URL(fileURLWithPath: folder))
        XCTAssertEqual(write(.off, folder), ENOTDIR)
    }

    /// The disk is full, wholly or in the middle: the old file stays and nothing is left over.
    func testAFullDisk() throws {
        let folder = try folder()
        XCTAssertEqual(write(.on(user: 501), folder), 0)
        let full: [(Int32, UnsafeRawPointer, Int) -> Int] = [{ _, _, _ in errno = ENOSPC; return -1 }, { Darwin.write($0, $1, $2 - 1) }]
        for put in full {
            XCTAssertEqual(HelperSwitchFile.write(.on(user: 502), folder: folder, owner: getuid(), put: put), ENOSPC)
            XCTAssertEqual(read(folder), .on(user: 501))
            XCTAssertEqual(try names(folder), [file])
        }
    }

    func testARenameThatFails() throws {
        let folder = try folder()
        XCTAssertEqual(mkdir(folder, 0o755), 0)
        XCTAssertEqual(mkdir(folder + "/" + file, 0o755), 0)
        XCTAssertEqual(write(.on(user: 501), folder), EISDIR)
        XCTAssertEqual(try names(folder), [file])
    }
}
