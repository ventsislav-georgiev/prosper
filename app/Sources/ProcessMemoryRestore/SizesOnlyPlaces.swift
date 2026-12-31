import Foundation

// #3363: where something was changed in another program, or where it stood. As SizesOnlyMarks.

extension MarkPlace: MarkSizesOnly {
    package var sizes: String {
        switch self {
        case .code(_, let count): "code, \(count) bytes"
        case .protection: "protection"
        case .register: "register"
        case .newThreads: "new threads"
        case .step: "step"
        case .taskHandler: "task handler"
        case .threadHandler: "thread handler"
        }
    }
}
extension MarkTrap: MarkSizesOnly { package var sizes: String { "a trap" } }
extension MarkLately: MarkSizesOnly { package var sizes: String { "places" } }
