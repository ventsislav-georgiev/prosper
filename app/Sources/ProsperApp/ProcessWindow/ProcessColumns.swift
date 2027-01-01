import Foundation
import StatsCore

/// #3087: every column the Process Inspector's table can show; the person has the order. The raw value is what is stored.
/// What a column is stands in `made` below and nowhere else; the table view, the sort, the header's menu and the
/// reader all ask there.
enum ProcessColumn: String, CaseIterable, Sendable {
    case name, pid, parentPID, children
    /// #3124: `cpuOfMac` is the usual one, "CPU"; `cpu` counts a core as 100 % and is "CPU per Core".
    case cpuOfMac, cpuHistory, cpu, cpuAverage, cpuSystem, cpuProgram, cpuTime
    case gpu, gpuTime, gpuHistory
    case memory, memoryHistory, peakMemory, memoryChange, residentMemory, virtualSize
    case disk, diskHistory, diskRead, diskWrite, diskReadTotal, diskWrittenTotal, diskTotal
    case networkReceive, networkSend, network, networkReceived, networkSent, networkTotal       // #3507
    case user, root, nice, background, state
    case threads, switches, faults, wakeups, openFiles, ports
    case power, energy, fastCores, cycles
    case appCPU, appMemory, appPower
    case started, age, timeline, path, comment
    case signer, team, sandboxed, hardened, protected, architecture
    case appName, version, bundleID, responsible
    case session, service, windowTitle
    /// #3233
    case arguments, folder

    private static let specs = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.made) })
    var spec: ProcessColumnSpec { Self.specs[self] ?? made }

    /// #3196: the values of several programs may be added: a closed branch then shows the sum of what it hides. Not: an average, a
    /// highest value or a time, a share of something else, the number of a whole app, which each of its programs has, and a graph.
    var addsUp: Bool {
        switch self {
        case .cpuOfMac, .cpu, .cpuSystem, .cpuProgram, .gpu, .memory, .memoryChange, .residentMemory, .virtualSize,
             .disk, .diskRead, .diskWrite, .diskReadTotal, .diskWrittenTotal, .diskTotal,
             .networkReceive, .networkSend, .network, .networkReceived, .networkSent, .networkTotal,
             .threads, .switches, .faults, .wakeups, .openFiles, .ports, .power, .energy, .cycles: true
        case .name, .pid, .parentPID, .children, .cpuHistory, .cpuAverage, .cpuTime, .gpuTime, .gpuHistory, .memoryHistory, .peakMemory,
             .diskHistory, .user, .root, .nice, .background, .state, .fastCores, .appCPU, .appMemory, .appPower, .started, .age, .timeline, .path, .comment,
             .signer, .team, .sandboxed, .hardened, .protected, .architecture, .appName, .version, .bundleID, .responsible, .session, .service, .windowTitle, .arguments, .folder: false
        }
    }

    /// #3196: of a row and what its closed branch hides. A value that is not known counts as nothing; nil: none is known, or
    /// this column does not add up.
    func sum(_ row: ProcessRow, _ below: [ProcessRow]) -> Double? {
        guard addsUp, let number = spec.number else { return nil }
        return below.reduce(number.value(row)) { all, row in number.value(row).map { (all ?? 0) + $0 } ?? all }
    }

    /// Shown until the person chooses.
    static let usual = allCases.filter(\.spec.isUsual)

    /// The stored choice, in its own order (#3090). A name this version does not know is passed over; with nothing usable it
    /// is the usual one.
    static func shown(stored: Any?) -> [ProcessColumn] {
        let known = Self.known(stored as? [Any] ?? [])
        return known.isEmpty ? usual : arranged(known)
    }

    /// What a reading has to take for these columns and for the order.
    static func reads(_ shown: [ProcessColumn], sort: ProcessSort?) -> ProcessReads {
        (shown + (sort.map { [$0.column] } ?? [])).reduce(into: []) { $0.formUnion($1.spec.reads) }
    }

    private var made: ProcessColumnSpec {
        typealias F = ProcessFormat
        switch self {
        case .name: return .words("Name", width: 300, isUsual: true, text: { $0.listedName }, key: { F.folded($0.name) })
        case .pid: return .number("PID", width: 70, isUsual: true, text: F.whole) { Double($0.id.pid) }.asCode
        case .parentPID: return .number("Parent", "Parent PID", width: 70, text: F.whole) { Double($0.parentPID) }.asCode
        case .children:
            return .number("Children", "Number of children", width: 80, reads: .children, text: F.whole) { $0.children.map { Double($0) } }

        case .cpu:
            return .counted("CPU per Core", width: 108, isRate: true, total: .cpu, text: StatsFormat.percent, together: F.percent,
                            own: { $0.rates?.cpu }, group: { $0.rates.cpu }).saying(ProcessColumnSpec.aboutCore).from(0.01)
        case .cpuHistory: return Self.cpuOfMac.made.graph("CPU History", width: 100, isUsual: true, reads: .coalitions)
        case .cpuOfMac:
            return .counted("CPU", width: 70, isUsual: true, isRate: true, total: .cpuOfMac, text: F.share,
                            own: { ($0.rates?.cpu).map { $0 / F.cores } }, group: { $0.rates.cpu.map { $0 / F.cores } })
                .saying(ProcessColumnSpec.aboutMac).from(0.000_1)
        case .cpuAverage:
            return .counted("CPU avg", "CPU, average since the start", width: 80, ownLacks: ProcessColumnSpec.noStart, text: F.percent, own: { row in
                row.age.flatMap { age in age > 0 ? row.numbers.map { $0.cpuSeconds / age } : nil }
            }, group: { $0.cpuAverage }).saying(ProcessColumnSpec.aboutCore).from(0.001)
        case .cpuSystem:
            return .number("CPU sys", "CPU used by the system for the program", width: 80, isRate: true, text: F.percent) { $0.rates?.cpuSystem }
                .saying(ProcessColumnSpec.aboutCore).from(0.001)
        case .cpuProgram:
            return .number("CPU own", "CPU used by the program itself", width: 80, isRate: true, text: F.percent) {
                $0.rates.flatMap { rates in rates.cpuSystem.map { max(rates.cpu - $0, 0) } }
            }.saying(ProcessColumnSpec.aboutCore).from(0.001)
        case .cpuTime:
            return .counted("CPU time", "CPU time in all", width: 100, text: F.cpuTime, own: { $0.numbers?.cpuSeconds }, group: { $0.cpuSeconds })

        // #3116
        case .gpu: return .gpu("GPU", width: 70, isUsual: true, isRate: true, total: .gpu, about: ProcessColumnSpec.aboutGPU, text: F.share) { $0.share }
        case .gpuTime: return .gpu("GPU time", "GPU time of the open connections", width: 100, about: ProcessColumnSpec.aboutGPUTime, text: F.cpuTime) { $0.seconds }
        case .gpuHistory: return Self.gpu.made.graph("GPU History", width: 100, reads: .gpu)

        case .memory: return .number("Memory", width: 90, isUsual: true, total: .memory, text: StatsFormat.bytes) { ($0.numbers?.memory).map { Double($0) } }
        case .memoryHistory: return Self.memory.made.graph("Memory History", width: 112, reads: .memoryTotal)
        case .peakMemory: return .number("Peak", "Peak memory", width: 90, text: StatsFormat.bytes) { ($0.numbers?.peakMemory).map { Double($0) } }
        case .memoryChange:
            return .number("Change", "Memory change since the last reading", width: 90, isRate: true, lacking: ProcessColumnSpec.lackingUsage,
                           text: F.change) { $0.rates?.memoryChange }
        case .residentMemory:
            return .number("Resident", "Resident memory", width: 90, text: StatsFormat.bytes) { ($0.numbers?.residentMemory).map { Double($0) } }
        case .virtualSize:
            return .number("Virtual", "Virtual size", width: 90, reads: .task, text: StatsFormat.bytes) { ($0.task.value?.virtualSize).map { Double($0) } }

        case .disk:
            return .counted("Disk", width: 100, isUsual: true, isRate: true, isDisk: true, total: .disk, text: StatsFormat.rateMenu, own: { $0.diskRate }, group: { all in
                all.rates.diskRead.flatMap { read in all.rates.diskWritten.map { read + $0 } }
            })
        case .diskHistory: return Self.disk.made.graph("Disk History", width: 100, reads: [.coalitions, .diskTotal])
        case .diskRead:
            return .counted("Read/s", "Disk read rate", width: 100, isRate: true, isDisk: true, total: .diskRead, text: StatsFormat.rateMenu,
                            own: { $0.rates?.diskRead }, group: { $0.rates.diskRead })
        case .diskWrite:
            return .counted("Write/s", "Disk write rate", width: 100, isRate: true, isDisk: true, total: .diskWritten, text: StatsFormat.rateMenu,
                            own: { $0.rates?.diskWritten }, group: { $0.rates.diskWritten })
        case .diskReadTotal:
            return .counted("Read", "Disk read since the start", width: 90, text: StatsFormat.bytes,
                            own: { ($0.numbers?.diskRead).map { Double($0) } }, group: { ($0.usage.value?.diskRead).map { Double($0) } })
        case .diskWrittenTotal:
            return .counted("Written", "Disk written since the start", width: 90, text: StatsFormat.bytes,
                            own: { ($0.numbers?.diskWritten).map { Double($0) } }, group: { ($0.usage.value?.diskWritten).map { Double($0) } })
        case .diskTotal:       // #3232
            return .counted("Disk total", "Disk read and written since the start", width: 90, isDisk: true, text: StatsFormat.bytes, own: { row in
                (row.numbers?.diskRead).flatMap { read in (row.numbers?.diskWritten).map { Double(read) + Double($0) } }
            }, group: { all in
                (all.usage.value?.diskRead).flatMap { read in (all.usage.value?.diskWritten).map { Double(read) + Double($0) } }
            }).saying("What the program has read and what it has written, as one number.")

        // #3507
        case .networkReceive:
            return .network("Receive/s", "Receive rate", isRate: true, about: ProcessColumnSpec.aboutReceive) { $0.rates?.received }
        case .networkSend:
            return .network("Send/s", "Send rate", isRate: true, about: ProcessColumnSpec.aboutSend) { $0.rates?.sent }
        case .network:
            return .network("Network", "Network rate", isRate: true, about: ProcessColumnSpec.aboutNetwork) { $0.rates.map { $0.received + $0.sent } }
        case .networkReceived:
            return .network("Received", about: "What the program has received. " + ProcessColumnSpec.aboutCounted) { Double($0.received) }
        case .networkSent:
            return .network("Sent", about: "What the program has sent. " + ProcessColumnSpec.aboutCounted) { Double($0.sent) }
        case .networkTotal:
            return .network("Net total", "Network total", about: "What the program has received and sent, as one number. " + ProcessColumnSpec.aboutCounted) { $0.total }

        case .user:
            return .words("User", width: 130, isUsual: true, text: { $0.user.map(ProcessText.shown) ?? String($0.userID) },
                          key: { $0.user.map(F.folded) })
        case .root:         // the first click puts the ones that do at the top
            return .words("Root", "Runs as root", width: 60, text: { $0.userID == 0 ? "Yes" : "No" }, key: { $0.userID == 0 ? 0 : 1 })
        case .nice: return .number("Nice", "Nice value", width: 60, text: F.whole) { Double($0.nice) }
        case .background:      // #3232
            return .words("Background", "Runs in the background", width: 90, lacking: { _ in ProcessColumnSpec.noRole },
                          text: { $0.isBackground.flatMap(F.yesNo) }, key: { $0.isBackground.map { $0 ? 0 : 1 } })
                .saying("Yes: macOS runs the program slower, so that other programs go first.")
        case .state: return .words("State", width: 80, reads: .task, text: { $0.state.flatMap(F.state) }, key: { $0.state.flatMap(F.state) })

        case .threads: return .number("Threads", width: 80, reads: .task, text: F.whole) { ($0.task.value?.threads).map { Double($0) } }
        case .switches:
            return .number("Switches/s", "Context switches per second", width: 100, isRate: true, reads: .task,
                           lacking: { $0.task.value.flatMap { $0.switches == nil ? ProcessColumnSpec.full : nil } },
                           text: F.whole) { $0.switchRate }
        case .faults:
            return .number("Faults", "Page faults since the start", width: 100, reads: .task,
                           lacking: { $0.task.value == nil ? nil : ProcessColumnSpec.full },
                           text: F.whole) { ($0.task.value?.faults).map { Double($0) } }
        case .wakeups: return .number("Wakeups/s", "Wakeups per second", width: 100, isRate: true,
                                       lacking: { $0.numbers?.isPartial == true ? ProcessColumnSpec.refused : nil }, text: F.whole) { $0.rates?.wakeups }
        case .openFiles: return .number("Files", "Open files", width: 70, reads: .files, text: F.whole) { $0.openFiles.value.map { Double($0) } }
        case .ports:           // #3641
            return .number("Ports", "Mach ports", width: 70, reads: .ports, text: F.whole) { $0.ports.value.map { Double($0) } }
                .saying(ProcessColumnSpec.aboutPorts)

        // #3089
        case .power:
            return .counted("Power", "Power used now", width: 80, isRate: true, isEnergy: true, text: F.watts,
                            own: { $0.rates?.power }, group: { $0.rates.power })
        case .energy:
            return .counted("Energy", "Energy used since the start", width: 90, isEnergy: true, text: F.energy,
                            own: { $0.numbers?.energy }, group: { $0.energy })
        case .fastCores:
            return .number("Fast cores", "Share of the CPU time on the fast cores, since the start", width: 90,
                           lacking: { row in
                               row.numbers.flatMap { $0.fastSeconds != nil ? nil : $0.isPartial ? ProcessColumnSpec.refused : ProcessColumnSpec.oneKind }
                           }, text: F.percent) { row in
                row.numbers.flatMap { all in all.cpuSeconds > 0 ? all.fastSeconds.map { min($0 / all.cpuSeconds, 1) } : nil }
            }
        case .cycles:          // #3232
            return .number("Cycles", "CPU cycles since the start", width: 80, lacking: { row in
                row.numbers.flatMap { $0.countsCycles ? nil : $0.isPartial ? ProcessColumnSpec.refused : ProcessColumnSpec.noCycles }
            }, text: F.count) { ($0.numbers?.cycles).map { Double($0) } }
                .saying("How many steps the cores have made for the program. M, G and T: millions, billions and trillions.")
        case .appCPU:
            return .app("App CPU", "CPU of the app with its helpers", width: 80, isRate: true, reads: .appUse, text: StatsFormat.percent) { $0.rates.cpu }
                .saying(ProcessColumnSpec.aboutCore).from(0.01)
        case .appMemory:
            return .app("App memory", "Memory of the app with its helpers", width: 100, reads: .appMembers, text: StatsFormat.bytes) {
                $0.members > $0.membersWithoutMemory ? $0.memory : nil
            }
        case .appPower:
            return .app("App power", "Power used now by the app with its helpers", width: 90, isRate: true, reads: .appUse, text: F.watts,
                        counter: { $0.energy }) { $0.rates.power }

        case .started:
            return .number("Started", "Start time", width: 170, lacking: { _ in ProcessColumnSpec.noStart }, text: F.date) {
                $0.id.startSeconds > 0 ? $0.id.started.timeIntervalSince1970 : nil      // in the Mac's language already
            }.asCode
        case .age:
            return .number("Running", "Running for", width: 100, lacking: { _ in ProcessColumnSpec.noStart }, text: F.span) { row in
                row.id.startSeconds > 0 ? row.age : nil
            }
        case .timeline:         // #3578: its order, its text and why there is none are those of the start
            return Self.started.made.graph("Timeline", width: 120, reads: []).asCode
                .saying("When the program ran: the whole width is the time since this Mac started, the filled part is the program.")
        case .path:
            return .words("Path", "Path of the program", width: 320, lacking: { _ in ProcessColumnSpec.noPath },
                          text: { $0.path.map(ProcessText.shown) }, key: { $0.path.map(F.folded) })
        case .comment:          // #3095
            return .words("Comment", "Comment that you wrote", width: 220, lacking: { $0.path == nil ? ProcessColumnSpec.noPath : "You wrote no comment." },
                          text: { $0.comment.map(ProcessText.shown) }, key: { $0.comment.map { F.folded(ProcessText.shown($0)) } })

        // #3088
        case .signer:
            let title = "Signed by", name = "Signed by, as macOS says of the running program"
            let lacking = ProcessColumnSpec.fact(title, width: 170, reads: .signing, \.signing, text: F.signer).lacking
            var spec = ProcessColumnSpec.words(title, name, width: 170, reads: .signing, lacking: lacking, text: F.signedBy, key: { F.signedBy($0).map(F.folded) })
            spec.note = F.signerNote        // #3402
            return spec
        case .team:
            return .fact("Team", "Team of the developer", width: 110, reads: .signing, \.signing,
                         none: { $0.isTeamKnown ? ProcessColumnSpec.noTeam : ProcessColumnSpec.refused }) { $0.team }
        case .sandboxed: return .fact("Sandboxed", "Runs in a sandbox", width: 90, reads: .sandbox, \.isSandboxed, isYesNo: true, text: F.yesNo)
        case .hardened:
            return .fact("Hardened", "Hardened runtime", width: 90, reads: .signing, \.signing, isYesNo: true) { F.yesNo($0.isHardened) }
        case .protected:       // #3232
            return .fact("Protected", "Protected by macOS", width: 90, reads: .signing, \.signing, isYesNo: true) { F.yesNo($0.isRestricted) }
                .saying("Yes: variables at its start cannot load libraries into it.")
        case .architecture:
            return .words("Architecture", "Architecture it runs as", width: 110, lacking: { _ in ProcessColumnSpec.refused },
                          text: { $0.architecture.map(F.architecture) }, key: { $0.architecture.map(F.architecture) })
        case .appName: return .fact("App", "App name", width: 170, reads: .bundle, \.bundle, none: ProcessColumnSpec.noBundle) { $0.name }
        case .version: return .fact("Version", width: 90, reads: .bundle, \.bundle, none: ProcessColumnSpec.noBundle) { $0.version }
        case .bundleID: return .fact("Bundle ID", width: 220, reads: .bundle, \.bundle, none: ProcessColumnSpec.noBundle) { $0.identifier }
        case .responsible:
            return .fact("Responsible", "Responsible app", width: 170, reads: .responsible, \.responsible, text: F.responsible)
        case .session: return .session
        case .service:         // #3232
            return .words("Service", "Service that the program is", width: 220, reads: .services, lacking: ProcessColumnSpec.lackingService,
                          text: { ($0.service?.label).map(ProcessText.shown) }, key: { ($0.service?.label).map { F.folded(ProcessText.shown($0)) } })
                .saying("The label under which macOS (launchd) started the program. The tab Services has more about it.")
        case .windowTitle: return .windowTitle
        case .arguments:       // #3233
            return .words("Arguments", "Arguments (command line)", width: 320, reads: .arguments, lacking: ProcessArgumentWords.lacking,
                          text: { ($0.commandLine?.text).flatMap { $0.isEmpty ? nil : $0 } },
                          key: { ($0.commandLine?.text).flatMap { $0.isEmpty ? nil : F.folded(String($0.prefix(256))) } })
                .saying("What the program was started with, behind its own name. " + ProcessArgumentWords.secret)
        case .folder:          // #3233
            return .words("Working Folder", "Working folder", width: 260, reads: .folders, lacking: F.lackingFolder,
                          text: { ($0.workingFolder?.value).map(F.folder) }, key: { ($0.workingFolder?.value).map { F.folded(F.folder($0)) } })
                .saying("The folder that the program stands in now. ~ is your home folder.")
        }
    }
}

/// What a column is.
struct ProcessColumnSpec: Sendable {
    typealias Text = @Sendable (ProcessRow) -> String?
    static let refused = "macOS does not give this number for this program."
    static let refusedOther = "This program belongs to another user or to the system. macOS does not give its numbers."
    static let tooEarly = "Known after the next reading."
    static let full = "macOS has stopped counting for this program: its counter is full."
    static let noPath = "macOS does not give the path of this program."
    static let noStart = "The start time of this program is not known, or your Mac's clock stands before it."

    static let notComing = "macOS has not answered yet."
    static let noCall = "This version of macOS does not tell this."
    static let noTeam = "This program was not signed by a developer team."
    static let noApp = "This program is not part of an app or another bundle."
    static let guardedApp = "This program lies in a folder that macOS protects. Prosper does not open its files there."
    static let unreadableApp = "The description of the app around this program cannot be read."
    static let silentApp = "The app around this program does not say."
    static let countedTogether = "Counted by macOS for this program, with its ended helpers and earlier runs"
    static let oneKind = "This Mac has one kind of cores, or macOS does not tell them apart."
    // #3232
    static let noRole = "macOS tells this only of your own programs."
    static let noCycles = "This Mac does not count the cycles of its cores."
    static let broken = "The program was signed, and it is not as it was signed any more: its code is not what was signed."
    static let noService = "This program is not in the list of services that macOS gives."
    static let untoldService = "macOS did not tell all of its services."

    @Sendable static func lackingService(_ row: ProcessRow) -> String? {
        switch row.service {
        case .notListed: noService
        case .untold: untoldService
        case .newer: "This program started after the services were read. \(tooEarly)"
        case .label, nil: tooEarly
        }
    }
    // #3116
    static let noGPU = "macOS does not tell on this Mac how much of the GPU each program uses."
    static let refusedGPU = "macOS does not tell how much of the GPU this program uses."
    static let aboutGPU = "Share of the whole GPU now; with several GPUs, of all of them together. macOS counts a job when it ends."
    static let aboutGPUTime = "How long the GPU has worked for the program since it began to use it. Only connections to the GPU that are open now count, so it can go down."

    /// Why there is no GPU number.
    @Sendable static func lackingGPU(_ row: ProcessRow) -> String {
        switch row.gpu {
        case .notAsked, .given: tooEarly
        case .late: notComing
        case .missing: noGPU
        case .refused: refusedGPU
        }
    }

    // #3507
    static let aboutReceive = "What the program receives now: all its TCP and UDP connections together, also those inside this Mac."
    static let aboutSend = "What the program sends now: all its TCP and UDP connections together, also those inside this Mac."
    static let aboutNetwork = "What the program receives and sends now, as one number: all its TCP and UDP connections, also those inside this Mac."
    static let aboutCounted = "Counted since Prosper began to look, not since the program started. A connection that came and went while nobody looked is missing."
    static let uncounted = "macOS gave the connections without their bytes."
    static let paused = "Paused. Known when Prosper reads again."
    @Sendable static func countedSince(_ date: Date) -> String { "Counted since \(date.formatted(date: .abbreviated, time: .shortened))" }

    /// Why there is no number of the network. nil: macOS refuses it.
    @Sendable static func lackingNetwork(_ row: ProcessRow) -> String? {
        switch row.network {
        case .notAsked, .given: tooEarly
        case .paused: paused
        case .uncounted: uncounted
        case .refused: nil
        }
    }

    @Sendable static func noBundle(_ bundle: ProcessBundle) -> String {
        switch bundle.problem {
        case .noBundle: noApp
        case .guarded: guardedApp
        case .unreadable: unreadableApp
        case nil: silentApp
        }
    }

    /// In the header.
    let title: String
    /// In full, for the menu, the header's tooltip and VoiceOver.
    let name: String
    let width: CGFloat
    /// Left and sorted from A; a number stands right and is sorted from the largest.
    let isText: Bool
    let isUsual: Bool
    /// Needs two readings.
    let isRate: Bool
    /// What must be read for it, beyond the list and the numbers.
    let reads: ProcessReads
    /// Why there is no value, where the reasons above do not say it.
    let lacking: Text?
    /// #3089: what is to be said about a value that is there.
    var note: Text?
    /// #3117: the number of the whole Mac under the title, in the unit of the rows. nil: the column has none. Its text is nil: a dash.
    let total: (@Sendable (ProcessTotals) -> String?)?
    /// nil: a dash.
    let text: Text
    let sorted: @Sendable (_ rows: [ProcessRow], _ ascending: Bool) -> [ProcessRow]
    /// #3116: more about the numbers, for the tooltip of the header.
    var about: String?

    /// #3198: about a value that is only said to be so; its cell is drawn like one without a value.
    var unsure: Text?
    /// #3198: what stands where there is no value. Empty: and nothing says why.
    var none = ProcessCellContent.dash

    /// #3230: the smallest number it can write, where a smaller one is not to look like none; a number that is a name, a date.
    var least: Double?, isCode = false

    /// #3196: the value of a row and the text of any such value; nil: a text.
    var number: Number?
    struct Number: Sendable {
        let value: @Sendable (ProcessRow) -> Double?, text: @Sendable (Double) -> String?
    }

    /// #3196: for the tree. `sums`: the numbers that rows show in place of their own. Two that look the same are equal, so that
    /// a level does not move with every reading for a difference that nobody sees.
    func ordered(_ rows: [ProcessRow], _ ascending: Bool, _ sums: [ProcessIdentity: Double]) -> [ProcessRow] {
        guard let number else { return sorted(rows, ascending) }
        return Self.sort(rows, ascending) { row in
            (sums[row.id] ?? number.value(row)).flatMap { value in (tiny(value) ?? number.text(value)).map { Shown(value: value, text: $0) } }
        }
    }
    private struct Shown: Comparable {
        let value: Double, text: String
        static func == (a: Self, b: Self) -> Bool { a.text == b.text }
        static func < (a: Self, b: Self) -> Bool { a.text != b.text && a.value < b.value }
    }

    /// #3124: what 100 % is.
    static let aboutCore = "100% is one core. A program that keeps several busy has more."
    static let aboutMac = "100% is all cores of this Mac."
    /// #3641
    static let aboutPorts = "Connections of this program to macOS and to other programs. A number that only grows can mean a leak."
    func saying(_ about: String) -> Self {
        var spec = self
        spec.about = about
        return spec
    }

    static func words<Key: Comparable & Sendable>(
        _ title: String, _ name: String? = nil, width: CGFloat, isUsual: Bool = false, reads: ProcessReads = [], lacking: Text? = nil,
        text: @escaping Text, key: @escaping @Sendable (ProcessRow) -> Key?
    ) -> Self {
        Self(title: title, name: name ?? title, width: width, isText: true, isUsual: isUsual, isRate: false, reads: reads,
             lacking: lacking, note: nil, total: nil, text: text, sorted: { sort($0, $1, by: key) })
    }

    /// #3088: a column of the facts that are read once per process. `none`: why a given fact has no text. Yes stands
    /// before No, as in "Runs as root".
    static func fact<Value>(
        _ title: String, _ name: String? = nil, width: CGFloat, reads: ProcessReads,
        _ place: KeyPath<ProcessFacts, ProcessAnswer<Value>> & Sendable, isYesNo: Bool = false,
        none: @escaping @Sendable (Value) -> String = { _ in refused }, text: @escaping @Sendable (Value) -> String?
    ) -> Self {
        let shown: Text = { $0.facts[keyPath: place].value.flatMap(text).map(ProcessText.shown) }
        return words(title, name, width: width, reads: reads, lacking: { row in
            switch row.facts[keyPath: place] {
            case .notAsked: tooEarly
            case .late: notComing
            case .missing: noCall
            case .refused: reads == .bundle ? noPath : nil
            case .given(let value): none(value)
            }
        }, text: shown, key: { row in shown(row).map { isYesNo ? ($0 == "Yes" ? "0" : "1") : ProcessFormat.folded($0) } })
    }

    /// #3198
    static var session: Self {
        var spec = words("Agent Session", width: 130, reads: .sessions, text: { $0.session?.text }, key: { $0.session.map { ProcessFormat.folded($0.text) } })
        spec.about = "The Agent Session that a program runs in. Point at a name for the memory of the whole session."
        spec.unsure = { row in row.session.flatMap { $0.master == nil ? $0.tip : nil } }
        spec.note = { $0.session?.tip }
        spec.none = ""
        return spec
    }

    /// #3369: a program without a window has an empty cell, as an agent session does.
    static var windowTitle: Self {
        @Sendable func text(_ row: ProcessRow) -> String? {
            guard case .title(let title, let more) = row.window else { return nil }
            return ProcessText.shown(title) + (more > 0 ? " +\(more)" : "")
        }
        var spec = words("Window Title", "Title of the front window", width: 220, reads: .windows, text: { text($0) }, key: { text($0).map(ProcessFormat.folded) })
        spec.about = "The title of the program's front window, and how many more windows with a title it has."
        spec.none = ""
        return spec
    }

    /// #3092: the past of this value. Its order, its text and why there is none are those of the value of now.
    func graph(_ title: String, width: CGFloat, isUsual: Bool = false, reads: ProcessReads) -> Self {
        Self(title: title, name: title, width: width, isText: false, isUsual: isUsual, isRate: isRate, reads: reads, lacking: lacking, note: note,
             total: nil, text: text, sorted: sorted, about: about, least: least, number: number)
    }

    /// A value that is not finite is none.
    static func number(
        _ title: String, _ name: String? = nil, width: CGFloat, isUsual: Bool = false, isRate: Bool = false, reads: ProcessReads = [],
        lacking: Text? = nil, note: Text? = nil, total: ProcessTotal? = nil, text: @escaping @Sendable (Double) -> String?,
        value: @escaping @Sendable (ProcessRow) -> Double?
    ) -> Self {
        let known: @Sendable (ProcessRow) -> Double? = { value($0).flatMap { $0.isFinite ? $0 : nil } }
        return Self(title: title, name: name ?? title, width: width, isText: false, isUsual: isUsual, isRate: isRate,
                    reads: reads.union(total?.reads ?? []), lacking: lacking, note: note, total: total?.shown(text),
                    text: { known($0).flatMap(text) }, sorted: { sort($0, $1, by: known) }, number: Number(value: known, text: text))
    }

    /// #3116: told of every program, whoever it belongs to.
    static func gpu(
        _ title: String, _ name: String? = nil, width: CGFloat, isUsual: Bool = false, isRate: Bool = false, total: ProcessTotal? = nil, about: String,
        text: @escaping @Sendable (Double) -> String?, value: @escaping @Sendable (ProcessGPU) -> Double?
    ) -> Self {
        var spec = number(title, name, width: width, isUsual: isUsual, isRate: isRate, reads: .gpu, lacking: lackingGPU, total: total, text: text) {
            $0.gpu.value.flatMap(value)
        }
        spec.about = about
        return spec
    }

    /// #3507
    static func network(_ title: String, _ name: String? = nil, isRate: Bool = false, about: String, value: @escaping @Sendable (ProcessNetwork) -> Double?) -> Self {
        number(title, name, width: isRate ? 100 : 90, isRate: isRate, reads: .network, lacking: lackingNetwork,
               note: { row in isRate ? nil : row.network.value.map { countedSince($0.since) } },
               text: isRate ? StatsFormat.rateMenu : StatsFormat.bytes) { $0.network.value.flatMap(value) }.saying(about)
    }

    /// #3201: the root helper told the CPU of this program and nothing of its memory and disk.
    static let lackingUsage: @Sendable (ProcessRow) -> String? = { row in row.numbers.flatMap { $0.memory == nil ? refused : nil } }

    /// #3089: a number that macOS refuses for other users' programs and tells of their group. The process's own always wins; the
    /// group's stands in only while the program is alone there. `together`: the text for the number that several share.
    /// `ownLacks`: why there is no value although the process's own numbers are known.
    static func counted(
        _ title: String, _ name: String? = nil, width: CGFloat, isUsual: Bool = false, isRate: Bool = false, isEnergy: Bool = false,
        isDisk: Bool = false,
        ownLacks: String? = nil, total: ProcessTotal? = nil, text: @escaping @Sendable (Double) -> String?, together: (@Sendable (Double) -> String?)? = nil,
        own: @escaping @Sendable (ProcessRow) -> Double?, group: @escaping @Sendable (ProcessGroup) -> Double?
    ) -> Self {
        number(title, name, width: width, isUsual: isUsual, isRate: isRate, reads: .coalitions, lacking: { row in
            if let numbers = row.numbers { return isEnergy && numbers.energy == nil ? refused : ownLacks ?? (isDisk ? lackingUsage(row) : nil) }
            guard let all = row.group else { return nil }
            switch all.usage {
            case .late: return notComing
            case .notAsked, .missing, .refused: return nil      // as if there were no groups
            case .given(let usage):
                if all.members > 1 {
                    let shared = group(all).flatMap { $0.isFinite ? (together ?? text)($0) : nil }
                    return "Shared by \(all.members) processes" + (shared.map { ": \($0) together" } ?? "")
                }
                if !all.isComplete { return notComing }
                return isRate && !(isEnergy && usage.energy == nil) ? tooEarly : nil
            }
        }, note: { $0.numbers == nil ? countedTogether : nil }, total: total, text: text) { row in
            if row.numbers != nil { return own(row) }
            guard let all = row.group, all.isOne, !isRate || all.hasOwnRates else { return nil }
            return group(all)
        }
    }

    /// #3089: one number for an app with its helpers; each of them shows it.
    static func app(
        _ title: String, _ name: String, width: CGFloat, isRate: Bool = false, reads: ProcessReads,
        text: @escaping @Sendable (Double) -> String?, counter: @escaping @Sendable (CoalitionUsage) -> UInt64? = { $0.cpuTicks },
        value: @escaping @Sendable (ProcessGroup) -> Double?
    ) -> Self {
        let isMemory = reads == .appMembers
        return number(title, name, width: width, isRate: isRate, reads: reads, lacking: { row in
            if row.state == .zombie { return refused }
            guard let all = row.group else {
                return switch row.facts.ids {
                case .late: notComing
                case .missing: noCall
                case .refused: refused
                case .notAsked, .given: tooEarly
                }
            }
            return switch all.usage {
            case .late: notComing
            case _ where isMemory: refused
            case .notAsked: tooEarly
            case .missing: noCall
            case .refused: refused
            case .given(let usage): counter(usage) == nil ? refused : tooEarly
            }
        }, note: { row in
            guard let all = row.group else { return nil }
            let others = all.members - 1
            let together = others > 0 ? "Together with \(others) other process\(others == 1 ? "" : "es")" : nil
            let missing = isMemory && all.membersWithoutMemory > 0
                ? "The memory of \(all.membersWithoutMemory) of them is not known" : nil
            let said = [together, missing].compactMap { $0 }
            return said.isEmpty ? nil : said.joined(separator: ". ")
        }, text: text) { $0.group.flatMap(value) }
    }

    /// Why `text` is nil for this row.
    func missing(_ row: ProcessRow, isOwn: Bool) -> String {
        if let reason = lacking?(row) { return reason }
        let isGiven: Bool? = if reads.contains(.files) { row.openFiles.isGiven }
            else if reads.contains(.ports) { row.ports.isGiven }
            else if reads.contains(.task) { row.task.isGiven }
            else if reads.contains(.children) { row.children.map { _ in true } }
            else if reads.contains(.network) { false }
            else if !reads.isDisjoint(with: .facts) { false }       // `lacking` has said everything else; so it has of an app
            else { row.numbers != nil }
        return switch isGiven {
        case nil: Self.tooEarly
        case false?: isOwn ? Self.refused : Self.refusedOther
        case true?: isRate ? Self.tooEarly : Self.refused
        }
    }

    /// Rows without a value go last both ways. The key is made once per row: folding a name is slow.
    private static func sort<Key: Comparable>(_ rows: [ProcessRow], _ ascending: Bool, by key: (ProcessRow) -> Key?) -> [ProcessRow] {
        rows.map { (row: $0, key: key($0)) }.sorted { a, b in
            switch (a.key, b.key) {
            case let (x?, y?) where x != y: return ascending ? x < y : x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return FlatTree.older(a.row, b.row)
            }
        }.map(\.row)
    }
}

private extension ProcessAnswer {
    /// nil: not asked.
    var isGiven: Bool? {
        switch self {
        case .notAsked, .late: nil
        case .refused, .missing: false
        case .given: true
        }
    }
}

/// The texts of the columns that StatsFormat has none for.
enum ProcessFormat {
    static let cores = Double(max(ProcessInfo.processInfo.processorCount, 1))

    /// A locale's own comparison for each pair costs many times more than folding once.
    @Sendable static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    @Sendable static func whole(_ value: Double) -> String? { Int(exactly: value.rounded()).map { String($0) } }

    /// #3233: a path with the home folder as "~". Only its text is looked at.
    @Sendable static func folder(_ path: String) -> String { ProcessText.shown((path as NSString).abbreviatingWithTildeInPath) }
    @Sendable static func lackingFolder(_ row: ProcessRow) -> String? {
        guard case .not(let why) = row.workingFolder else { return ProcessColumnSpec.tooEarly }
        return ProcessGeneralContent.text(why)
    }

    /// With a tenth.
    @Sendable static func percent(_ share: Double) -> String? { String(format: "%.1f%%", share * 100) }

    /// #3116: of the GPU or, #3124, of the whole Mac, of which most programs use little.
    @Sendable static func share(_ share: Double) -> String? { String(format: "%.2f%%", share * 100) }

    @Sendable static func watts(_ watts: Double) -> String? {
        let small = max(watts, 0) * 1_000
        return small < 999.5 ? String(format: "%.0f mW", small) : String(format: "%.1f W", watts)
    }

    /// In the unit of a battery: 1 Wh is 3,600 J.
    @Sendable static func energy(_ joules: Double) -> String? {
        let small = max(joules, 0) / 3.6
        return small < 999.5 ? String(format: "%.0f mWh", small) : String(format: "%.1f Wh", small / 1_000)
    }

    @Sendable static func change(_ bytes: Double) -> String? {
        let text = StatsFormat.bytes(abs(bytes))
        return text == StatsFormat.bytes(0) ? text : (bytes < 0 ? "\u{2212}" : "+") + text
    }

    @Sendable static func date(_ seconds: Double) -> String? {
        Date(timeIntervalSince1970: seconds).formatted(date: .numeric, time: .standard)
    }

    /// The two largest units.
    @Sendable static func span(_ seconds: Double) -> String? {
        guard let all = Int(exactly: seconds.rounded(.down)), all >= 0 else { return nil }
        let (days, hours, minutes) = (all / 86_400, all / 3_600 % 24, all / 60 % 60)
        if days > 0 { return "\(days) d \(hours) h" }
        if hours > 0 { return "\(hours) h \(minutes) min" }
        return minutes > 0 ? "\(minutes) min \(all % 60) s" : "\(all) s"
    }

    /// Minutes, seconds and hundredths; from an hour on hours, minutes and seconds.
    @Sendable static func cpuTime(_ seconds: Double) -> String? {
        guard let all = Int(exactly: (seconds * 100).rounded(.down)), all >= 0 else { return nil }
        let (hours, minutes, rest) = (all / 360_000, all / 6_000 % 60, all / 100 % 60)
        return hours > 0 ? String(format: "%ld:%02ld:%02ld", hours, minutes, rest)
            : String(format: "%ld:%02ld.%02ld", minutes, rest, all % 100)
    }

    @Sendable static func yesNo(_ value: Bool) -> String? { value ? "Yes" : "No" }

    /// What the kernel says about the running program. No file was checked, so no word here promises more.
    @Sendable static func signer(_ signing: ProcessSigning) -> String? {
        switch signing.signer {
        case .apple: "Apple"
        case .developer: "Developer" + (signing.team.map { " (\($0))" } ?? "")
        case .adHoc: "Ad hoc"
        case .none: "Not signed"
        case .unknown: signing.isBroken ? "Broken signature" : "Not known"
        }
    }

    /// #3232: numbers too long to be read whole. #3381: what the smaller unit would round up to 1000 has the larger one.
    @Sendable static func count(_ value: Double) -> String? {
        for (size, unit, rounded) in [(1e12, "T", 5e6), (1e9, "G", 5e3), (1e6, "M", 0.5)] where value >= size - rounded { return String(format: "%.2f %@", value / size, unit) }
        return whole(value)
    }

    @Sendable static func architecture(_ architecture: ProcessArchitecture) -> String {
        switch architecture {
        case .apple: "Apple"
        case .rosetta: "Intel (Rosetta)"
        case .intel: "Intel"
        }
    }

    @Sendable static func responsible(_ owner: ProcessResponsible) -> String? {
        owner.name.map { "\($0) (\(owner.pid))" } ?? "PID \(owner.pid)"
    }

    @Sendable static func state(_ state: ProcessState) -> String? {
        switch state {
        case .starting: "Starting"
        case .running: "Running"
        case .sleeping: "Sleeping"
        case .stopped: "Stopped"
        case .zombie: "Ended"
        case .unknown: nil
        }
    }
}
