import ProsperControl

extension ControlError {
    package static func busy(_ why: String) -> ControlError { ControlError("\(why); nothing was sent, try again in a few seconds", code: "busy") }
    package static func gone(_ why: String) -> ControlError { ControlError(why, code: "gone") }
}

/// The registry has checked the types.
extension [String: ControlJSON] {
    package func string(_ key: String) -> String? { if case .string(let s)? = self[key] { s } else { nil } }
    package func bool(_ key: String) -> Bool? { if case .bool(let b)? = self[key] { b } else { nil } }
    package func number(_ key: String) -> Double? { if case .number(let n)? = self[key] { n } else { nil } }
}
