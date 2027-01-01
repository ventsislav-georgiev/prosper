import Foundation
import XCTest
@testable import LuaRuntime

/// #3523: whole numbers go into and out of a script with every digit.
final class LuaWholeNumberTests: XCTestCase {

    private final class Seen { var numbers: [Int64?] = [] }

    private func runtime(_ seen: Seen) throws -> LuaRuntime {
        let lua = try LuaRuntime()
        lua.register("take") { rt in seen.numbers.append(rt.integerArgument(1)); return 0 }
        return lua
    }

    func testWhatIsAWholeNumber() throws {
        let rows: [(String, Int64?)] = [
            ("9007199254740993", 9_007_199_254_740_993),   // 2^53 + 1: no Double has it
            ("math.mininteger", .min), ("math.maxinteger", .max), ("0", 0), ("-1", -1),
            ("1.0", 1), ("-0.0", 0), ("2.0^53", 9_007_199_254_740_992), ("-2.0^63", .min),
            ("1.5", nil), ("2.0^63", nil), ("1/0", nil), ("0/0", nil),
            ("'7'", nil), ("'7.0'", nil), ("''", nil), ("true", nil), ("nil", nil), ("{}", nil), ("", nil),
        ]
        let seen = Seen(), lua = try runtime(seen)
        for (text, want) in rows {
            seen.numbers = []
            try lua.run("take(\(text))")
            XCTAssertEqual(seen.numbers, [want], "take(\(text))")
            seen.numbers = []
            try lua.run("coroutine.wrap(function() take(\(text)) end)()")
            XCTAssertEqual(seen.numbers, [want], "take(\(text)) in a coroutine")
        }
    }

    func testAPushedWholeNumberKeepsEveryDigit() throws {
        let lua = try LuaRuntime()
        let numbers: [Int64] = [9_007_199_254_740_993, .min, .max, 0, -1]
        for n in numbers {
            lua.register("give") { rt in rt.push(n); return 1 }
            try lua.run("function f() local v = give() return math.type(v) .. ' ' .. tostring(v) end")
            XCTAssertEqual(try lua.callGlobal("f"), "integer \(n)")
        }
        lua.register("give") { rt in rt.push(5); return 1 }
        XCTAssertEqual(try lua.callGlobal("f"), "float 5.0", "a bare literal is the float it always was")
    }

    /// An address above Int64.max goes in and out by its bits; adding to it in the script is right.
    func testAnAddressWithTheTopBitGoesInAndOut() throws {
        let seen = Seen(), lua = try runtime(seen)
        for address: UInt64 in [0x8000_0000_0000_0001, 0xFFFF_FFFF_FFFF_FFF0, 0x7FFF_FFFF_FFFF_FFF8] {
            seen.numbers = []
            lua.register("address") { rt in rt.push(Int64(bitPattern: address)); return 1 }
            try lua.run("take(address()) take(address() + 8) function hex() return string.format('%x', address()) end")
            XCTAssertEqual(seen.numbers.map { $0.map { UInt64(bitPattern: $0) } }, [address, address &+ 8])
            XCTAssertEqual(try lua.callGlobal("hex"), String(address, radix: 16))
        }
    }

    /// JSON kept whole numbers before this change; this row keeps it so.
    func testJSONKeepsWholeNumbers() throws {
        let lua = try LuaRuntime()
        let text = "[9007199254740993,-9223372036854775808,9223372036854775807]"
        lua.register("pass") { rt in
            let value = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) ?? "unread"
            rt.pushJSON(value)
            rt.push(rt.encodeJSON(at: -1))
            return 1
        }
        try lua.run("function f() return pass() end")
        XCTAssertEqual(try lua.callGlobal("f"), text)
    }
}
