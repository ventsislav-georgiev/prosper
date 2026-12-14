import XCTest
@testable import ProsperCore

final class UnitConvertTests: XCTestCase {

    private func value(_ s: String) -> Double? { UnitConvert.convert(s)?.value }

    func testDuration() {
        // 1 year (Julian, 31557600 s) → minutes = 525960.
        XCTAssertEqual(value("1 year to minutes")!, 525960, accuracy: 0.001)
        XCTAssertEqual(value("2 hours to minutes")!, 120, accuracy: 0.001)
        XCTAssertEqual(value("1 day to hours")!, 24, accuracy: 0.001)
    }

    func testLength() {
        XCTAssertEqual(value("1 km to m")!, 1000, accuracy: 0.001)
        XCTAssertEqual(value("12 in to cm")!, 30.48, accuracy: 0.001)
        XCTAssertEqual(value("1 mile to km")!, 1.609344, accuracy: 0.0001)
    }

    func testMassAndData() {
        XCTAssertEqual(value("1 kg to g")!, 1000, accuracy: 0.001)
        XCTAssertEqual(value("1 lb to oz")!, 16, accuracy: 0.01)
        XCTAssertEqual(value("1 gb to mb")!, 1000, accuracy: 0.001)
    }

    func testTemperature() {
        XCTAssertEqual(value("100 c to f")!, 212, accuracy: 0.001)
        XCTAssertEqual(value("32 f to c")!, 0, accuracy: 0.001)
    }

    func testSynonymsAndSeparators() {
        XCTAssertEqual(value("60 min in s")!, 3600, accuracy: 0.001)   // "in" separator
        XCTAssertEqual(value("1 metre to cm")!, 100, accuracy: 0.001)  // British spelling
    }

    func testRejectsIncompatibleOrUnknown() {
        XCTAssertNil(value("1 kg to m"))        // mass → length: incompatible
        XCTAssertNil(value("1 foo to bar"))     // unknown units
        XCTAssertNil(value("hello to world"))   // no number
        XCTAssertNil(value("128*24"))           // math, not a conversion
    }

    func testFormattedString() {
        XCTAssertEqual(UnitConvert.convert("1 year to minutes")?.formatted, "525960 minutes")
        XCTAssertEqual(UnitConvert.convert("1 km to m")?.formatted, "1000 m")
    }

    // MARK: - Pinned coefficients (identical on Darwin and swift-corelibs-foundation)

    // corelibs ships mile = 1609.34 m (5 km = 3.10686368 mi); the table in
    // UnitConvert pins its own coefficients, so these exact strings must hold on
    // every platform (macOS test.yml and windows-core.yml).
    private func text(_ s: String) -> String? { UnitConvert.convert(s)?.formatted }

    func testPinnedLength() {
        XCTAssertEqual(text("5 km to mi"), "3.10685596 mi")
        XCTAssertEqual(text("1 mi to km"), "1.609344 km")
        XCTAssertEqual(text("1 mile to ft"), "5280 ft")
        XCTAssertEqual(text("1 yd to in"), "36 in")
        XCTAssertEqual(text("1 nmi to m"), "1852 m")
    }

    func testPinnedMass() {
        XCTAssertEqual(text("1 lb to kg"), "0.453592 kg")
        XCTAssertEqual(text("1 oz to g"), "28.3495 g")
        XCTAssertEqual(text("1 st to kg"), "6.35029 kg")
        XCTAssertEqual(text("1 lb to oz"), "16 oz")
    }

    func testPinnedTemperature() {
        XCTAssertEqual(text("100 f to c"), "37.77777756 °C")
        XCTAssertEqual(text("100 c to f"), "212.0000004 °F")
        XCTAssertEqual(text("32 f to c"), "-0.00000022 °C")
        XCTAssertEqual(text("0 c to k"), "273.15 K")
    }

    func testPinnedVolume() {
        XCTAssertEqual(text("1 gal to l"), "3.78541 L")
        XCTAssertEqual(text("1 pt to ml"), "473.176 mL")
        XCTAssertEqual(text("2 cup to ml"), "480 mL")
    }

    func testPinnedSpeedAreaDataDuration() {
        XCTAssertEqual(text("60 mph to kmh"), "96.56056275 km/h")
        XCTAssertEqual(text("1 kn to mps"), "0.514444 m/s")
        XCTAssertEqual(text("1 acre to sqm"), "4046.8564224 m²")
        XCTAssertEqual(text("1 sqft to sqm"), "0.09290304 m²")
        XCTAssertEqual(text("1 gib to mib"), "1024 MiB")
        XCTAssertEqual(text("1 kb to bit"), "8000 bit")
        XCTAssertEqual(text("1 month to days"), "30.4375 days")
        XCTAssertEqual(text("1 day to s"), "86400 seconds")
    }

    func testSameUnitIsIdentity() {
        XCTAssertEqual(text("0.1 mi to mile"), "0.1 mi")
    }
}
