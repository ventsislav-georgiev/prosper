import Foundation

/// #3145: what the entitlements that Apple describes mean, in a few words. One that is not here is shown as it is.
enum ProcessRightsWords {
    static let table: [(key: String, meaning: String)] = [
        // The sandbox, and what it lets through.
        ("com.apple.security.app-sandbox", "Runs in a sandbox and reaches only what is allowed to it"),
        ("com.apple.security.inherit", "Has the sandbox of the program that started it"),
        ("com.apple.security.application-groups", "Shares files and data with the programs of these groups"),
        ("com.apple.security.network.client", "Makes connections to the network"),
        ("com.apple.security.network.server", "Takes connections from the network"),
        ("com.apple.security.files.user-selected.read-only", "Reads the files you choose"),
        ("com.apple.security.files.user-selected.read-write", "Reads and changes the files you choose"),
        ("com.apple.security.files.user-selected.executable", "May write programs to the places you choose"),
        ("com.apple.security.files.downloads.read-only", "Reads the Downloads folder"),
        ("com.apple.security.files.downloads.read-write", "Reads and changes the Downloads folder"),
        ("com.apple.security.files.bookmarks.app-scope", "Keeps access to the files you chose, also after a restart"),
        ("com.apple.security.files.bookmarks.document-scope", "Keeps access to files that a document of its refers to"),
        ("com.apple.security.assets.pictures.read-only", "Reads the Pictures folder"),
        ("com.apple.security.assets.pictures.read-write", "Reads and changes the Pictures folder"),
        ("com.apple.security.assets.music.read-only", "Reads the Music folder"),
        ("com.apple.security.assets.music.read-write", "Reads and changes the Music folder"),
        ("com.apple.security.assets.movies.read-only", "Reads the Movies folder"),
        ("com.apple.security.assets.movies.read-write", "Reads and changes the Movies folder"),
        ("com.apple.security.temporary-exception.files.absolute-path.read-only", "Reads these files in spite of the sandbox"),
        ("com.apple.security.temporary-exception.files.absolute-path.read-write", "Reads and changes these files in spite of the sandbox"),
        ("com.apple.security.temporary-exception.files.home-relative-path.read-only", "Reads these files of your home folder in spite of the sandbox"),
        ("com.apple.security.temporary-exception.files.home-relative-path.read-write", "Reads and changes these files of your home folder in spite of the sandbox"),
        ("com.apple.security.temporary-exception.mach-lookup.global-name", "Talks to these services in spite of the sandbox"),
        ("com.apple.security.temporary-exception.apple-events", "Controls these apps in spite of the sandbox"),
        ("com.apple.security.temporary-exception.shared-preference.read-only", "Reads these settings of other apps in spite of the sandbox"),
        ("com.apple.security.temporary-exception.shared-preference.read-write", "Reads and changes these settings of other apps in spite of the sandbox"),
        ("com.apple.security.temporary-exception.iokit-user-client-class", "Talks to these drivers in spite of the sandbox"),
        ("com.apple.security.temporary-exception.sbpl", "Has these rules of its own in the sandbox"),
        // Devices and personal information. macOS still asks the person for most of them.
        ("com.apple.security.device.camera", "May ask to use the camera"),
        ("com.apple.security.device.audio-input", "May ask to record sound"),
        ("com.apple.security.device.microphone", "May ask to use the microphone"),
        ("com.apple.security.device.usb", "Talks to USB devices"),
        ("com.apple.security.device.bluetooth", "Talks to Bluetooth devices"),
        ("com.apple.security.device.serial", "Talks to devices on a serial port"),
        ("com.apple.security.print", "Prints"),
        ("com.apple.security.smartcard", "Uses smart cards"),
        ("com.apple.security.personal-information.addressbook", "May ask for your contacts"),
        ("com.apple.security.personal-information.calendars", "May ask for your calendars"),
        ("com.apple.security.personal-information.location", "May ask where this Mac is"),
        ("com.apple.security.personal-information.photos-library", "May ask for your photo library"),
        // Automation.
        ("com.apple.security.automation.apple-events", "May ask to control other apps"),
        ("com.apple.security.scripting-targets", "Controls these parts of other apps"),
        // What the hardened runtime would forbid.
        ("com.apple.security.cs.allow-jit", "Makes code while it runs, in memory set apart for that"),
        ("com.apple.security.cs.allow-unsigned-executable-memory", "Makes code while it runs, in any memory"),
        ("com.apple.security.cs.allow-dyld-environment-variables", "Variables at its start can load other libraries into it"),
        ("com.apple.security.cs.disable-library-validation", "Loads libraries of any developer"),
        ("com.apple.security.cs.disable-executable-page-protection", "May change its own code while it runs"),
        ("com.apple.security.cs.debugger", "Is a debugger: may look into other programs"),
        ("com.apple.security.get-task-allow", "Other programs may look into it and change it"),
        ("com.apple.security.hardened-process", "Has more protection against attacks through its memory"),
        ("com.apple.security.hardened-process.checked-allocations", "Its memory is tagged, so that a wrong use of it ends the program"),
        ("com.apple.security.hypervisor", "Runs virtual machines"),
        ("com.apple.security.virtualization", "Runs virtual machines through Apple's framework"),
        // The keychain, iCloud and Apple's services.
        ("keychain-access-groups", "Shares keychain items with the programs of these groups"),
        ("com.apple.application-identifier", "Its own identifier, with its developer's team before it"),
        ("com.apple.developer.team-identifier", "The team of its developer"),
        ("com.apple.developer.icloud-services", "Uses these parts of iCloud"),
        ("com.apple.developer.icloud-container-identifiers", "Keeps data in these iCloud containers"),
        ("com.apple.developer.icloud-container-environment", "Uses its iCloud containers for development or for production"),
        ("com.apple.developer.ubiquity-container-identifiers", "Keeps documents in these iCloud containers"),
        ("com.apple.developer.ubiquity-kvstore-identifier", "Keeps small settings in iCloud"),
        ("com.apple.developer.aps-environment", "Gets push notifications"),
        ("com.apple.developer.associated-domains", "Belongs to these web sites: their links and passwords"),
        ("com.apple.developer.homekit", "May ask to control the devices of your home"),
        ("com.apple.developer.applesignin", "Offers Sign in with Apple"),
        ("com.apple.developer.networking.networkextension", "Filters or carries the traffic of the network"),
        ("com.apple.developer.endpoint-security.client", "Watches what other programs do, to protect this Mac"),
        ("com.apple.developer.system-extension.install", "Installs system extensions"),
    ]
    static let meanings = Dictionary(table.map { ($0.key, $0.meaning) }, uniquingKeysWith: { first, _ in first })

    /// Apple keeps these for its own programs.
    static func isOnlyForMacOS(_ key: String) -> Bool { key.hasPrefix("com.apple.private.") || key.hasPrefix("com.apple.rootless.") }

    /// Lets the program, or others through it, do more than it could without.
    static func widens(_ key: String) -> Bool {
        isOnlyForMacOS(key) || ["com.apple.security.get-task-allow", "com.apple.security.cs.disable-library-validation",
                                "com.apple.security.cs.allow-unsigned-executable-memory", "com.apple.security.cs.disable-executable-page-protection",
                                "com.apple.security.cs.allow-dyld-environment-variables", "com.apple.security.cs.debugger"].contains(key)
    }
}
