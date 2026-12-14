// prosper-smoke (#2565, docs/windows-app-design.md section 6 row W1): the smallest end-to-end proof that a Windows
// exe links ProsperCore and runs its logic. Plain Foundation + ProsperCore, so it also builds and runs on the Mac.
// windows-core.yml runs each command and checks its output.
//
//   prosper-smoke calc "2+3*4"          prints 14
//   prosper-smoke units "5 km to mi"    prints the converted value
//   prosper-smoke clip-roundtrip <dir>  seals a text and a PNG into a ClipboardStore in <dir> (new or empty) under a
//                                       fixed test key, reloads it in a new store, prints the count and kinds;
//                                       exit 1 on any mismatch
//   prosper-smoke defaults-path         writes one key to the UserDefaults suite "prosper-smoke" and prints the file
//                                       Foundation persisted it to, or "unknown"
//
// Anything else prints the usage and exits 64 (EX_USAGE).
import Foundation
import ProsperCore

let usage = """
    usage: prosper-smoke calc <expression>
           prosper-smoke units <conversion>
           prosper-smoke clip-roundtrip <dir>
           prosper-smoke defaults-path
    """

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

// MARK: - clip-roundtrip

/// A constant, public test secret: the smoke store is sealed under a key anyone can compute, so it never stands in
/// for a device key (#1285: the app has no fallback secret). Only this tool's throwaway folders use it.
let smokeSecret = "prosper-smoke fixed test key, not a device key"

/// A 1x1 transparent PNG. The store keeps image bytes as given (it never decodes them), so the round trip compares
/// these bytes exactly.
let tinyPNG = Data([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
])

let smokeText = "prosper-smoke clip round trip"

@MainActor
func clipRoundtrip(_ path: String) -> Int32 {
    let dir = URL(fileURLWithPath: path, isDirectory: true)
    // A folder that already holds files would load its own rows and the counts below would not be ours.
    if let existing = try? FileManager.default.contentsOfDirectory(atPath: dir.path), !existing.isEmpty {
        printError("clip-roundtrip: \(dir.path) is not empty; give a new or empty folder")
        return 1
    }
    let key = ClipboardCrypto.key(secret: smokeSecret)

    let first = ClipboardStore(dir: dir, keySource: { key }, maxItems: { 500 })
    first.addText(smokeText)
    first.addImage(pngData: tinyPNG, width: 1, height: 1)
    first.flush()
    var problems: [String] = []
    if first.items.count != 2 { problems.append("first store holds \(first.items.count) items, expected 2") }

    // A new store over the same folder: everything below comes from disk.
    let second = ClipboardStore(dir: dir, keySource: { key }, maxItems: { 500 })
    let items = second.items
    let kinds = items.map(\.kind.rawValue).sorted()
    print("count=\(items.count) kinds=\(kinds.joined(separator: ","))")
    if items.count != 2 { problems.append("reloaded store holds \(items.count) items, expected 2") }
    if kinds != ["image", "text"] { problems.append("reloaded kinds \(kinds), expected [image, text]") }

    if let textItem = items.first(where: { $0.kind == .text }) {
        if second.text(for: textItem) != smokeText { problems.append("reloaded text differs") }
        if let blob = textItem.blobFile, let raw = try? Data(contentsOf: dir.appending(path: blob)),
           raw == Data(smokeText.utf8) {
            problems.append("text blob is stored in the clear")
        }
    } else {
        problems.append("no text item after reload")
    }
    if let imageItem = items.first(where: { $0.kind == .image }) {
        if second.imageData(for: imageItem) != tinyPNG { problems.append("reloaded image bytes differ") }
        if let blob = imageItem.blobFile, let raw = try? Data(contentsOf: dir.appending(path: blob)), raw == tinyPNG {
            problems.append("image blob is stored in the clear")
        }
    } else {
        problems.append("no image item after reload")
    }
    // The index is sealed too: its raw bytes never hold the text's preview.
    if let index = try? Data(contentsOf: dir.appending(path: "index.json")) {
        if String(decoding: index, as: UTF8.self).contains(smokeText) { problems.append("index.json is in the clear") }
    } else {
        problems.append("index.json was not written")
    }

    for problem in problems { printError("clip-roundtrip: \(problem)") }
    return problems.isEmpty ? 0 : 1
}

// MARK: - defaults-path

let defaultsSuite = "prosper-smoke"

/// Folders Foundation might keep a suite's plist under, most specific first (corelibs Foundation on Windows and
/// Linux, and the Darwin layout for reference). Each is searched a few levels deep for a file named after the suite.
func defaultsSearchRoots() -> [URL] {
    let env = ProcessInfo.processInfo.environment
    let home = FileManager.default.homeDirectoryForCurrentUser
    var roots: [URL] = []
    for name in ["XDG_CONFIG_HOME", "APPDATA", "LOCALAPPDATA"] {
        if let value = env[name], !value.isEmpty { roots.append(URL(fileURLWithPath: value, isDirectory: true)) }
    }
    roots.append(home.appending(path: ".config"))
    roots.append(home.appending(path: "Library/Preferences"))
    if let profile = env["USERPROFILE"], !profile.isEmpty {
        roots.append(URL(fileURLWithPath: profile, isDirectory: true))
    }
    roots.append(home)
    var seen = Set<String>()
    return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
}

/// Breadth-first, at most `maxDepth` levels below `root` and `budget` entries in all, so a large profile folder
/// cannot stall the step. The first file whose name holds the suite name wins.
func findSuiteFile(under root: URL, maxDepth: Int, budget: inout Int) -> String? {
    let fm = FileManager.default
    var level = [root.path]
    for _ in 0...maxDepth {
        var next: [String] = []
        for dir in level {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names {
                guard budget > 0 else { return nil }
                budget -= 1
                let path = NSString(string: dir).appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    next.append(path)
                } else if name.lowercased().contains(defaultsSuite) {
                    return path
                }
            }
        }
        level = next
    }
    return nil
}

func defaultsPath() -> Int32 {
    #if canImport(Darwin)
    // On the Mac this would write a real preferences domain of the user (~/Library/Preferences); the probe is for
    // corelibs Foundation, so it writes nothing here. The writer below still compiles on the Mac.
    print("skipped on macOS: the suite would be the user's preferences domain")
    return 0
    #else
    return writeAndLocateDefaults()
    #endif
}

/// Writes one key to the suite, reads it back, and prints the file it landed in (or "unknown").
func writeAndLocateDefaults() -> Int32 {
    guard let defaults = UserDefaults(suiteName: defaultsSuite) else {
        printError("defaults-path: UserDefaults(suiteName: \"\(defaultsSuite)\") is nil")
        return 1
    }
    let value = "written \(UUID().uuidString)"
    defaults.set(value, forKey: "smoke.written")
    _ = defaults.synchronize()
    guard defaults.string(forKey: "smoke.written") == value else {
        printError("defaults-path: the value did not read back")
        return 1
    }
    var budget = 200_000
    for root in defaultsSearchRoots() {
        if let found = findSuiteFile(under: root, maxDepth: 4, budget: &budget) {
            print(found)
            return 0
        }
    }
    print("unknown")
    return 0
}

// MARK: - Dispatch

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? ""
let status: Int32
switch (command, args.count) {
case ("calc", 2):
    if let answer = await CommandRouterCore.calcResult(args[1], host: { nil }) {
        print(answer)
        status = 0
    } else {
        printError("calc: no answer for \(args[1])")
        status = 1
    }
case ("units", 2):
    if let answer = await CommandRouterCore.unitResult(args[1], host: { nil }) {
        print(answer.value)
        status = 0
    } else {
        printError("units: no answer for \(args[1])")
        status = 1
    }
case ("clip-roundtrip", 2):
    status = clipRoundtrip(args[1])  // top-level code runs on the main actor
case ("defaults-path", 1):
    status = defaultsPath()
default:
    printError(usage)
    status = 64
}
exit(status)
