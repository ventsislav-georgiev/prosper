import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3159: the value of a kept address as text, typed text as bytes, and small arithmetic. Made-up bytes only.
final class ProcessMemoryKeptValueTests: XCTestCase {
    private static let locales = ["en_US", "de_DE", "bg_BG"].map { Locale(identifier: $0) }
    private static let english = Locale(identifier: "en_US")

    private func bytes<T>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }

    private func text(_ bytes: [UInt8], _ kind: ValueType, hex: Bool = false, _ locale: Locale = ProcessMemoryKeptValueTests.english) -> String? {
        KeptValue.text(bytes, kind: kind, hex: hex, locale: locale)
    }

    private func typed(_ text: String, _ kind: ValueType, hex: Bool = false,
                       _ locale: Locale = ProcessMemoryKeptValueTests.english) -> Result<[UInt8], KeptMiss> {
        Result { () throws(KeptMiss) in try KeptValue.bytes(text, kind: kind, hex: hex, locale: locale) }
    }

    private func changed(_ text: String, _ own: [UInt8]?, _ kind: ValueType, hex: Bool = false,
                         _ locale: Locale = ProcessMemoryKeptValueTests.english) -> Result<[UInt8], KeptMiss> {
        Result { () throws(KeptMiss) in
            try KeptValue.change(text, own: own, kind: kind, hex: hex, locale: locale)
        }
    }

    /// Kind, bytes, plain in en_US, hex.
    private var table: [(ValueType, [UInt8], String, String)] {
        [
            (.int8, bytes(Int8.min), "-128", "0x80"), (.int8, bytes(Int8.max), "127", "0x7F"),
            (.int8, bytes(Int8(-1)), "-1", "0xFF"),
            (.uint8, bytes(UInt8.min), "0", "0x00"), (.uint8, bytes(UInt8.max), "255", "0xFF"),
            (.int16, bytes(Int16.min), "-32768", "0x8000"), (.int16, bytes(Int16.max), "32767", "0x7FFF"),
            (.uint16, bytes(UInt16.min), "0", "0x0000"), (.uint16, bytes(UInt16(4660)), "4660", "0x1234"),
            (.uint16, bytes(UInt16.max), "65535", "0xFFFF"),
            (.int32, bytes(Int32.min), "-2147483648", "0x80000000"),
            (.int32, bytes(Int32.max), "2147483647", "0x7FFFFFFF"),
            (.uint32, bytes(UInt32.min), "0", "0x00000000"), (.uint32, bytes(UInt32.max), "4294967295", "0xFFFFFFFF"),
            (.int64, bytes(Int64.min), "-9223372036854775808", "0x8000000000000000"),
            (.int64, bytes(Int64.max), "9223372036854775807", "0x7FFFFFFFFFFFFFFF"),
            (.uint64, bytes(UInt64.min), "0", "0x0000000000000000"),
            (.uint64, bytes(UInt64.max), "18446744073709551615", "0xFFFFFFFFFFFFFFFF"),
            (.float, bytes(Float(1.5)), "1.5", "0x3FC00000"), (.float, bytes(Float(100)), "100", "0x42C80000"),
            (.float, bytes(Float(0.1)), "0.1", "0x3DCCCCCD"), (.float, bytes(Float(0)), "0", "0x00000000"),
            (.float, bytes(-Float(0)), "-0", "0x80000000"),
            (.float, bytes(Float.greatestFiniteMagnitude), "3.4028235e+38", "0x7F7FFFFF"),
            (.float, bytes(-Float.greatestFiniteMagnitude), "-3.4028235e+38", "0xFF7FFFFF"),
            (.float, bytes(Float.leastNonzeroMagnitude), "1e-45", "0x00000001"),
            (.float, bytes(Float.infinity), "infinity", "0x7F800000"),
            (.float, bytes(-Float.infinity), "-infinity", "0xFF800000"),
            (.float, bytes(UInt32(0x7FC0_0000)), "NaN", "0x7FC00000"),
            (.float, bytes(UInt32(0x7F80_0001)), "NaN 0x7F800001", "0x7F800001"),
            (.float, bytes(UInt32(0xFFC0_0000)), "NaN 0xFFC00000", "0xFFC00000"),
            (.double, bytes(Double(-12.25)), "-12.25", "0xC028800000000000"),
            (.double, bytes(-Double(0)), "-0", "0x8000000000000000"),
            (.double, bytes(Double.greatestFiniteMagnitude), "1.7976931348623157e+308", "0x7FEFFFFFFFFFFFFF"),
            (.double, bytes(Double.leastNonzeroMagnitude), "5e-324", "0x0000000000000001"),
            (.double, bytes(Double.infinity), "infinity", "0x7FF0000000000000"),
            (.double, bytes(-Double.infinity), "-infinity", "0xFFF0000000000000"),
            (.double, bytes(UInt64(0x7FF8_0000_0000_0000)), "NaN", "0x7FF8000000000000"),
            (.double, bytes(UInt64(0x7FF0_0000_0000_0001)), "NaN 0x7FF0000000000001", "0x7FF0000000000001"),
        ]
    }

    func testEveryKindIsShownAndWhatIsShownCanBeTypedBack() {
        XCTAssertEqual(Set(table.map(\.0)), Set(ValueType.allCases))
        for (kind, raw, plain, hex) in table {
            XCTAssertEqual(text(raw, kind), plain, "\(kind)")
            for locale in Self.locales {
                let comma = locale.identifier != "en_US"
                let shown = text(raw, kind, locale)
                XCTAssertEqual(shown, comma ? plain.replacingOccurrences(of: ".", with: ",") : plain, "\(kind)")
                XCTAssertEqual(text(raw, kind, hex: true, locale), hex, "\(kind)")
                XCTAssertEqual(typed(shown ?? "", kind, locale), .success(raw), "\(kind) \(plain)")
                XCTAssertEqual(typed(hex, kind, hex: true, locale), .success(raw), "\(kind) \(hex)")
                XCTAssertEqual(changed(shown ?? "", raw, kind, locale), .success(raw), "never taken as arithmetic")
            }
        }
    }

    func testManyBitPatternsComeBackAsTheyWere() {
        var random = KeptSeed(state: 3159)
        for kind in ValueType.allCases {
            for _ in 0..<300 {
                let raw = (0..<kind.size).map { _ in UInt8.random(in: 0...255, using: &random) }
                for hex in [false, true] {
                    XCTAssertEqual(typed(text(raw, kind, hex: hex) ?? "", kind, hex: hex), .success(raw), "\(kind)")
                }
            }
        }
    }

    func testAnotherNumberOfBytesHasNoTextAndNoNumber() {
        for kind in ValueType.allCases {
            for count in [0, 1, 2, 3, 4, 5, 8, 9] where count != kind.size {
                let raw = [UInt8](repeating: 1, count: count)
                XCTAssertNil(text(raw, kind))
                XCTAssertNil(text(raw, kind, hex: true))
                XCTAssertEqual(changed("+1", raw, kind), .failure(.cannotBeRead))
            }
        }
    }

    func testWhatCanBeTypedInAPlainAndInAHexRow() {
        let rows: [(String, ValueType, Bool, Result<[UInt8], KeptMiss>)] = [
            ("0xFF", .int8, false, .failure(.typed(.tooLarge))), ("0xff", .int8, true, .success([0xFF])),
            ("0x1FF", .int8, true, .failure(.typed(.tooLarge))), ("-1", .int8, true, .success([0xFF])),
            ("10", .uint8, true, .success([10])), ("0x3FC00000", .float, true, .success(bytes(Float(1.5)))),
            ("1.5", .float, true, .success(bytes(Float(1.5)))), ("0x10", .float, false, .success(bytes(Float(16)))),
            (" INF ", .double, false, .success(bytes(Double.infinity))),
            ("\u{2212}0.0", .double, false, .success(bytes(-Double(0)))),
            ("nan", .int32, false, .failure(.typed(.notANumber))),
            ("NaN 0x3FC00000", .float, false, .failure(.typed(.notANumber))),
            ("-nan", .float, false, .failure(.typed(.notANumber))),
            ("-", .float, false, .failure(.typed(.unfinished))), ("-.", .float, false, .failure(.typed(.unfinished))),
            ("", .uint16, false, .failure(.typed(.empty))), ("1.5", .uint16, false, .failure(.typed(.notWhole))),
            ("-1", .uint16, false, .failure(.typed(.negative))),
        ]
        for (text, kind, hex, wanted) in rows { XCTAssertEqual(typed(text, kind, hex: hex), wanted, "\(text) \(kind)") }
    }

    func testArithmeticOnTheRowsOwnValue() {
        func whole(_ text: String, _ own: UInt8) -> Result<[UInt8], KeptMiss> { changed(text, [own], .uint8) }
        let rows: [(String, UInt8, Result<[UInt8], KeptMiss>)] = [
            ("+5", 250, .success([255])), ("+6", 250, .failure(.typed(.tooLarge))), (" + 5 ", 1, .success([6])),
            ("+-5", 5, .success([0])), ("+-6", 5, .failure(.typed(.tooLarge))), ("*2", 127, .success([254])),
            ("*2", 128, .failure(.typed(.tooLarge))), ("/2", 8, .success([4])), ("/2", 5, .failure(.leavesRest)),
            ("/0", 5, .failure(.dividedByZero)), ("*1.5", 2, .failure(.typed(.notWhole))),
            ("+", 5, .failure(.typed(.unfinished))), ("*x", 5, .failure(.typed(.notANumber))),
            ("-5", 9, .failure(.typed(.negative))), ("7", 9, .success([7])), ("+0x10", 1, .success([17])),
        ]
        for (text, own, wanted) in rows { XCTAssertEqual(whole(text, own), wanted, "\(text) on \(own)") }

        XCTAssertEqual(changed("-5", bytes(Int32(9)), .int32), .success(bytes(Int32(-5))), "a number, no arithmetic")
        XCTAssertEqual(changed("+-5", bytes(Int32(9)), .int32), .success(bytes(Int32(4))))
        XCTAssertEqual(changed("/-1", bytes(Int64.min), .int64), .failure(.typed(.tooLarge)))
        XCTAssertEqual(changed("*18446744073709551615", bytes(UInt64.max), .uint64), .failure(.typed(.tooLarge)),
                       "more than 128 bits")
        XCTAssertEqual(changed("+-18446744073709551615", bytes(UInt64.max), .uint64), .failure(.typed(.tooLarge)),
                       "known limit: a number to take away has 63 bits")
        XCTAssertEqual(changed("+1", nil, .int32), .failure(.notRead))
        XCTAssertEqual(changed("1", nil, .int32), .success(bytes(Int32(1))))

        let float = bytes(Float(1.5)), large = bytes(Float.greatestFiniteMagnitude)
        XCTAssertEqual(changed("+0,5", float, .float, Self.locales[1]), .success(bytes(Float(2))))
        XCTAssertEqual(changed("*2", float, .float), .success(bytes(Float(3))))
        XCTAssertEqual(changed("/2", float, .float, hex: true), .success(bytes(Float(0.75))))
        XCTAssertEqual(changed("/0", float, .float), .failure(.dividedByZero))
        XCTAssertEqual(changed("*2", large, .float), .failure(.typed(.tooLarge)))
        XCTAssertEqual(changed("*2", bytes(Double.greatestFiniteMagnitude), .double), .failure(.typed(.tooLarge)))
        XCTAssertEqual(changed("/4", bytes(Float.leastNonzeroMagnitude), .float), .failure(.typed(.tooSmall)))
        XCTAssertEqual(changed("/4", bytes(Double.leastNonzeroMagnitude), .double), .failure(.typed(.tooSmall)))
        XCTAssertEqual(changed("+-1.5", float, .float), .success(bytes(Float(0))))
        for own in [Double.infinity, -.infinity, .nan] {
            XCTAssertEqual(changed("+1", bytes(own), .double), .failure(.noNumberThere))
        }
    }
}

/// The same numbers in every run.
struct KeptSeed: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
