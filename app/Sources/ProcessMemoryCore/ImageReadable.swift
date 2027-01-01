import Foundation

/// The names that compilers write, as a person writes them. Made only for a name that is asked for.
///
/// Both functions of the system that do it have no limit of their own, and a name is a stranger's text: parts of it can
/// stand for earlier parts, so 200 letters are enough for an answer of any size. So how long the answer can get at most is
/// worked out before, and a name that could pass the limit stays as it is.
public enum ImageReadable {
    static let longestName = 2_048
    static let longestAnswer = 8_192
    /// Bytes the system's function may fill on its way.
    static let largestWork = Double(1 << 24)

    /// The raw name when there is no other form of it.
    public static func text(_ name: String) -> String {
        guard name.utf8.count <= longestName else { return name }
        let letters = Array(name.utf8)
        // The compiler's own underscore comes before each name.
        let plain = letters.first == 95 ? Array(letters.dropFirst()) : letters
        let answer: String? = if letters.starts(with: Array("__Z".utf8)) {
            work(plain, isSwift: false) <= largestWork ? cxx(plain) : nil
        } else if letters.starts(with: Array("_Tt".utf8)) {
            // #3541: a class of Swift by the name the system knows it by, in the old form, which repeats earlier parts as C++ does.
            work(letters, isSwift: false) <= largestWork ? swift(letters) : nil
        } else if ["$s", "$S", "_T0"].contains(where: { plain.starts(with: Array($0.utf8)) }) {
            work(plain, isSwift: true) <= largestWork ? swift(plain) : nil
        } else {
            nil
        }
        return answer ?? name
    }

    /// For drawing: signs without a picture, which could turn a line around or hide a part of it, are written out.
    public static func shown(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isHidden) else { return text }
        return text.unicodeScalars.reduce(into: "") {
            if isHidden($1) { $0 += "\\u{\(String($1.value, radix: 16, uppercase: true))}" } else { $0.unicodeScalars.append($1) }
        }
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    // MARK: How much work

    /// At most so many bytes, counted by what the name says of earlier parts: each such mark adds at most all that was
    /// there when its part was first meant. A part with a lower number was finished no later than one with a higher.
    static func work(_ name: [UInt8], isSwift: Bool) -> Double {
        var total = Double(name.count), sizes: [Int: Double] = [:], packs = 0.0, at = 0
        func add(_ part: Int, times: Double, isOrdered: Bool) {
            let size = sizes[part] ?? {
                let later = isOrdered ? sizes.filter { $0.key > part }.values.min() ?? .infinity : .infinity
                return min(total, later)
            }()
            sizes[part] = size
            total += size * times
        }
        while at < name.count, total <= largestWork {
            let letter = name[at]
            at += 1
            if isSwift {
                guard letter == 65 else { continue }                        // A, then small letters and a last large one
                while at < name.count {
                    var number = 0, hasNumber = false
                    while at < name.count, (48...57).contains(name[at]) {
                        number = min(number * 10 + Int(name[at] - 48), 1 << 20)
                        hasNumber = true
                        at += 1
                    }
                    guard at < name.count else { break }
                    let kind = name[at]
                    guard kind == 95 || (65...90).contains(kind) || (97...122).contains(kind) else { break }
                    at += 1
                    if kind == 95 {
                        add(26 + (hasNumber ? number + 1 : 0), times: 1, isOrdered: true)
                        break
                    }
                    add(Int(kind | 32) - 97, times: hasNumber ? Double(max(number, 1)) : 1, isOrdered: true)
                    if kind < 97 { break }
                }
            } else if letter == 83 || letter == 84 {                        // S or T, a number of base 36, _
                var number = 0, hasNumber = false, end = at
                while end < name.count, (48...57).contains(name[end]) || (65...90).contains(name[end]) {
                    number = min(number * 36 + Int(name[end] < 58 ? name[end] - 48 : name[end] - 55), 1 << 30)
                    hasNumber = true
                    end += 1
                }
                guard end < name.count, name[end] == 95 else { continue }
                let part = hasNumber ? number + 1 : 0
                add(letter == 83 ? part : -1 - part, times: 1, isOrdered: letter == 83)
                at = end + 1
            } else if letter == 68, at < name.count, name[at] == 112 {      // Dp: what follows, for each of a list
                packs += 1
            }
        }
        // Lists inside of lists multiply; their lengths and what is repeated share the letters of the name.
        return packs == 0 ? total : total * pow(Double(name.count) / (packs + 1), packs)
    }

    // MARK: The system's functions

    private typealias Cxx = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?,
                                            UnsafeMutablePointer<Int32>?) -> UnsafeMutablePointer<CChar>?
    private typealias Swift = @convention(c) (UnsafePointer<CChar>, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?,
                                              UInt32) -> UnsafeMutablePointer<CChar>?

    /// Looked up while running: a system without one of them only leaves the raw names.
    private static func find(_ name: String) -> UnsafeMutableRawPointer? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) }
    private static let cxxCall: Cxx? = find("__cxa_demangle").map { unsafeBitCast($0, to: Cxx.self) }
    private static let swiftCall: Swift? = find("swift_demangle").map { unsafeBitCast($0, to: Swift.self) }

    private static func cxx(_ name: [UInt8]) -> String? {
        guard let cxxCall else { return nil }
        return (name + [0]).withUnsafeBytes { bytes in
            answer(cxxCall(bytes.baseAddress!.assumingMemoryBound(to: CChar.self), nil, nil, nil))
        }
    }

    private static func swift(_ name: [UInt8]) -> String? {
        guard let swiftCall else { return nil }
        let text = (name + [0]).withUnsafeBytes { bytes in
            answer(swiftCall(bytes.baseAddress!.assumingMemoryBound(to: CChar.self), name.count, nil, nil, 0))
        }
        return text.flatMap { Array($0.utf8) == name ? nil : $0 }           // it gives back what it does not know
    }

    private static func answer(_ made: UnsafeMutablePointer<CChar>?) -> String? {
        guard let made else { return nil }
        defer { free(made) }
        let count = strnlen(made, longestAnswer + 1)
        guard count > 0, count <= longestAnswer else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: made, count: count), as: UTF8.self)
    }
}
