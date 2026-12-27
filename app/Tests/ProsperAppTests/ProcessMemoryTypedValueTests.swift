import Foundation
import ProcessMemoryCore
import XCTest

/// #3048: a typed text as a number of a type, and as a rule.
final class ProcessMemoryTypedValueTests: XCTestCase {
    private static let point = Locale(identifier: "en_US"), comma = Locale(identifier: "de_DE")

    private func whole(_ text: String, _ type: ValueType = .int32, _ locale: Locale = ProcessMemoryTypedValueTests.point) -> Int128? {
        guard case .whole(let number)? = (try? TypedValue(text, as: type, locale: locale))?.number else { return nil }
        return number
    }

    private func decimal(_ text: String, _ type: ValueType = .double,
                         _ locale: Locale = ProcessMemoryTypedValueTests.point) -> (value: Double, finds: TypedValue.Finds)? {
        guard case .decimal(let number, let finds)? = (try? TypedValue(text, as: type, locale: locale))?.number else {
            return nil
        }
        return (number, finds)
    }

    private func refusal(_ text: String, _ type: ValueType = .int32, _ locale: Locale = ProcessMemoryTypedValueTests.point) -> TypedValueRefusal? {
        do { _ = try TypedValue(text, as: type, locale: locale); return nil } catch { return error }
    }

    func testTheLowestAndHighestOfEachWholeTypeAreReadAndOneBeyondIsRefused() {
        let limits: [(ValueType, String, String, String, String)] = [
            (.int8, "-128", "127", "-129", "128"),
            (.uint8, "0", "255", "-1", "256"),
            (.int16, "-32768", "32767", "-32769", "32768"),
            (.uint16, "0", "65535", "-1", "65536"),
            (.int32, "-2147483648", "2147483647", "-2147483649", "2147483648"),
            (.uint32, "0", "4294967295", "-1", "4294967296"),
            (.int64, "-9223372036854775808", "9223372036854775807", "-9223372036854775809", "9223372036854775808"),
            (.uint64, "0", "18446744073709551615", "-1", "18446744073709551616"),
        ]
        XCTAssertEqual(limits.count, ValueType.allCases.filter { !$0.isDecimal }.count)
        for (type, low, high, below, above) in limits {
            XCTAssertEqual(whole(low, type), Int128(low), "\(type)")
            XCTAssertEqual(whole(high, type), Int128(high), "\(type)")
            XCTAssertEqual(refusal(below, type), low == "0" ? .negative : .tooLarge, "\(type)")
            XCTAssertEqual(refusal(above, type), .tooLarge, "\(type)")
        }
        XCTAssertEqual(refusal(String(repeating: "9", count: 400), .uint64), .tooLarge)
        XCTAssertEqual(whole(String(repeating: "0", count: 400) + "7"), 7, "zeros in front are no digits")
    }

    func testSignSpacesAndHex() {
        XCTAssertEqual(whole("  42 "), 42)
        XCTAssertEqual(whole("+42"), 42)
        XCTAssertEqual(whole("- 42"), -42)
        XCTAssertEqual(whole("\u{2212}42"), -42, "the typographic minus")
        XCTAssertEqual(whole("-0", .uint8), 0)
        XCTAssertEqual(whole("0xFF"), 255)
        XCTAssertEqual(whole("0Xff", .uint8), 255)
        XCTAssertEqual(whole("-0x10"), -16)
        XCTAssertEqual(whole("0x1e5"), 0x1e5, "e is a digit here")
        XCTAssertEqual(whole("0xFFFFFFFFFFFFFFFF", .uint64), Int128(UInt64.max))
        XCTAssertEqual(refusal("0xFFFFFFFF"), .tooLarge, "hex is a number, not a pattern of bits: never cut to -1")
        XCTAssertEqual(refusal("0x" + String(repeating: "F", count: 99), .uint64), .tooLarge)
    }

    func testEmptyHalfAndOtherTextIsRefusedWithItsReason() {
        for text in ["", "   ", "\n"] { XCTAssertEqual(refusal(text), .empty) }
        for text in ["-", "+", "0x", "5+", "5 - ", "-0x"] { XCTAssertEqual(refusal(text), .unfinished, text) }
        for text in ["12.", ".", "1e", "1e-", "1.5+"] { XCTAssertEqual(refusal(text, .double), .unfinished, text) }
        for text in ["abc", "12a", "0xG", "1 000", "5*2", "nan", "inf", "\u{0663}", "--5"] {
            XCTAssertEqual(refusal(text), .notANumber, text)
        }
        for text in ["nan", "inf", "infinity", "1.2.3", "1,5", "1,234.5", "1.x", "1ex"] {
            XCTAssertEqual(refusal(text, .double), .notANumber, text)
        }
        for text in ["12.5", "12.0", "1e3", ".5"] { XCTAssertEqual(refusal(text), .notWhole, "\(text) is never cut") }
        XCTAssertEqual(refusal("12,5", .int32, Self.comma), .notWhole)
    }

    func testThePointAlwaysWorksAndTheCommaWhereTheLocaleHasIt() {
        XCTAssertEqual(decimal("12.5", .double, Self.point)?.value, 12.5)
        XCTAssertEqual(decimal("12.5", .double, Self.comma)?.value, 12.5)
        XCTAssertEqual(decimal("12,5", .double, Self.comma)?.value, 12.5)
        XCTAssertEqual(decimal(",5", .double, Self.comma)?.value, 0.5)
        XCTAssertEqual(refusal("12,5", .double, Self.point), .notANumber)
        XCTAssertEqual(refusal("1.234,5", .double, Self.comma), .notANumber, "one mark only")
    }

    func testSums() {
        XCTAssertEqual(whole("100+5"), 105)
        XCTAssertEqual(whole(" 100 - 5 - 0x10 "), 79)
        XCTAssertEqual(whole("5--3"), 8)
        XCTAssertEqual(whole("300-200", .int8), 100, "only the result has to fit")
        XCTAssertEqual(refusal("100+100", .int8), .tooLarge)
        XCTAssertEqual(refusal("1-2", .uint8), .negative)
        XCTAssertEqual(refusal("1+0.5"), .notWhole)
        let sum = decimal("12+0.50")
        XCTAssertEqual(sum?.value, 12.5)
        XCTAssertEqual(sum?.finds.lowText, "12.495", "the finest typed digit counts")
        XCTAssertEqual(sum?.finds.highText, "12.505")
        XCTAssertEqual(refusal("1e30+1e-30", .double), .tooManyDigits)
        XCTAssertEqual(decimal("0e30+1", .double)?.value, 1)
    }

    func testTheTypedDigitsAreTheRange() throws {
        let rows: [(String, Double, Double, String, String)] = [
            ("12.5", 12.45, 12.55, "12.45", "12.55"),
            ("12.50", 12.495, 12.505, "12.495", "12.505"),
            ("12", 11.5, 12.5, "11.5", "12.5"),
            ("0.1", 0.05, 0.15, "0.05", "0.15"),
            ("0", -0.5, 0.5, "-0.5", "0.5"),
            ("-1.5", -1.55, -1.45, "-1.55", "-1.45"),
            ("1.5e3", 1450, 1550, "1450", "1550"),
            ("0x10", 15.5, 16.5, "15.5", "16.5"),
        ]
        for (text, low, high, lowText, highText) in rows {
            let finds = try XCTUnwrap(decimal(text)?.finds, text)
            XCTAssertEqual(finds.low, low, text)
            XCTAssertEqual(finds.high, high, text)
            XCTAssertEqual(finds.lowText, lowText)
            XCTAssertEqual(finds.highText, highText)
        }
        let float = try XCTUnwrap(decimal("0.1", .float))
        XCTAssertEqual(float.value, Double(Float(0.1)), "the nearest float, not the double")
        XCTAssertEqual(float.finds.low, Double(Float(0.05)))
        XCTAssertEqual(float.finds.high, Double(Float(0.15)))
    }

    func testMoreDigitsThanTheTypeHoldsStillFindTheNearestNumberAlone() throws {
        let finds = try XCTUnwrap(decimal("0.12345678901", .float)?.finds)
        let nearest = Float("0.12345678901") ?? 0
        XCTAssertEqual(finds.low, Double(nearest))
        XCTAssertEqual(finds.high, Double(nearest.nextUp))
    }

    func testDecimalsAtTheEndsOfTheType() {
        XCTAssertEqual(decimal("3.4028234663852886e38", .float)?.value, Double(Float.greatestFiniteMagnitude))
        XCTAssertEqual(decimal("-3.4028234663852886e38", .float)?.finds.low, -Double(Float.greatestFiniteMagnitude),
                       "minus infinity stays outside")
        XCTAssertEqual(refusal("3.5e38", .float), .tooLarge)
        XCTAssertEqual(decimal("3.5e38", .double)?.value, 3.5e38)
        XCTAssertEqual(decimal("1.7976931348623157e308")?.value, .greatestFiniteMagnitude)
        XCTAssertEqual(refusal("-1.8e308", .double), .tooLarge)
        XCTAssertEqual(refusal("1e99999999999999999999", .double), .tooLarge)
        XCTAssertEqual(refusal("1e-50", .float), .tooSmall)
        XCTAssertEqual(refusal("1e-99999", .double), .tooSmall)
        XCTAssertEqual(decimal("5e-324")?.value, 5e-324)
        XCTAssertEqual(decimal("0e-99999")?.value, 0)
        XCTAssertEqual(refusal("0." + String(repeating: "1", count: 37), .double), .tooManyDigits)
    }

    func testARuleSaysWhichFieldWasRefused() throws {
        func refused(_ kind: RuleKind, _ a: String, _ b: String) -> RuleRefusal? {
            do { _ = try ScanRule(kind, type: .uint8, text: a, secondText: b, locale: Self.point); return nil } catch {
                return error
            }
        }
        XCTAssertEqual(refused(.between, "1", "256")?.field, .second)
        XCTAssertEqual(refused(.between, "1", "256")?.reason, .tooLarge)
        XCTAssertEqual(refused(.between, "", "256")?.field, .first)
        XCTAssertEqual(refused(.exact, "", "")?.reason, .empty)
        XCTAssertNil(refused(.exact, "1", "x"), "a text the rule does not take")
        for kind in RuleKind.allCases where kind.typedValues == 0 { XCTAssertNil(refused(kind, "x", "x"), "\(kind)") }
        XCTAssertEqual(RuleKind.allCases.filter(\.needsOldBytes), [.same, .changed, .up, .down, .upBy, .downBy])
    }
}
