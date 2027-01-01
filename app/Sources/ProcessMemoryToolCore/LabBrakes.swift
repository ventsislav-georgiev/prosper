import Foundation

/// #3451: what is never paused, whatever the person allowed. Without these nobody can see, click or press Go On any more. LabSystem.refusal and
/// the judge open none of them anyway (macOS' own by their flag, Prosper's by their place and their signature). This list is asked
/// at the pause itself, so it still holds when more may be opened one day.
enum LabBrakes {
    /// By the name of the file, wherever it lies: a program of that name that is none of these is not paused either.
    /// Each program of Prosper is in it but one: ProcessLabPractice (#3557), the program in which a person tries Pause.
    static let never: Set<String> = [
        "launchd", "WindowServer", "loginwindow", "Dock",
        "Prosper", "ProsperApp", "ProsperHelper", "ProsperExtensionBroker", "CCPoolKeeper", "ProsperAppStage", "ProsperProcessHelper", "ProsperMemoryCleaner", "ProsperMemoryTool",
    ]
    static func hold(_ path: String) -> Bool { never.contains((path as NSString).lastPathComponent) }
}
