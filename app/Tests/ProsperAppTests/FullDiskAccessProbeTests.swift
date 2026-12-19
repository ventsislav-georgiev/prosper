import ProsperExtensionsMac
import XCTest
@testable import ProsperApp

final class FullDiskAccessProbeTests: XCTestCase {
    func testDeniedMeansNoAccess() {
        XCTAssertFalse(MacPermissions.fullDiskAccessDecision([.denied, .readable]))
    }

    func testMissingProbeFallsThroughToReadable() {
        XCTAssertTrue(MacPermissions.fullDiskAccessDecision([.missing, .readable]))
    }

    func testAllMissingMeansNoAccess() {
        XCTAssertFalse(MacPermissions.fullDiskAccessDecision([.missing, .missing]))
    }
}
