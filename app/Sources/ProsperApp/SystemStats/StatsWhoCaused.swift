// #3240: what the Stats popup says about programs: the rows of its lists, and who was first at a point of a chart.

import SwiftUI
import StatsCore

/// The words of the rows of CPU, memory, GPU and battery.
enum StatsRowWords {
    static func column(_ module: StatsModule, inWatts: Bool) -> (name: String, tip: String) {
        switch module {
        case .memory: ("Memory", "The memory each program uses")
        case .battery where inWatts: ("Power", "The power of the processor for each program now, as macOS counts it. What the GPU uses for it is not in it.")
        case .battery: ("Energy", "A score without a unit, from CPU use and wakeups: this Mac does not tell watts for each program")
        case .gpu: ("Usage", "Share of the whole GPU")
        default: ("Usage", "100% is one core. A program that keeps several busy has more.")
        }
    }

    static func value(_ row: ProcInfo, _ module: StatsModule) -> String {
        switch module {
        case .memory: StatsFormat.bytes(Double(row.memory))
        case .battery: energy(row.energyShown, isScore: row.watts == nil)
        case .gpu: ProcessFormat.share(row.gpu) ?? "—"
        default: StatsFormat.percent(row.cpu)
        }
    }

    static func energy(_ value: Double, isScore: Bool) -> String {
        isScore ? String(format: "%.1f", value) : ProcessFormat.watts(value) ?? "—"
    }

    /// #3634: under the list of the network, where the rows of some programs are older than those of the others.
    static func others(_ others: NetOthers) -> String? {
        switch others {
        case .alike: nil
        case .awaited: "macOS and other users: sampling…"
        case .read(let seconds): "macOS and other users: \(seconds.isFinite ? Int(min(max(seconds, 1), 86_400)) : 1) s ago"
        }
    }
    /// In the place of an empty list.
    static func noNetwork(_ others: NetOthers) -> String {
        if case .read = others { "No program uses the network now" } else { "Sampling…" }
    }

    /// The whole name, which the row may cut, and in the popup of the CPU the fast cores in the words of the Process Inspector.
    static func tip(_ row: ProcInfo, _ module: StatsModule) -> String {
        let name = "\(row.name) (pid \(row.pid))"
        guard module == .cpu, let share = row.fastShare, let text = ProcessFormat.percent(share) else { return name }
        return name + "\nFast cores: \(text) of its CPU time since the start"
    }

    /// Instead of the rows.
    static func empty(_ module: StatsModule, _ snapshot: StatsSnapshot) -> String {
        guard module == .gpu, let answer = snapshot.topByGPU else { return "Sampling…" }
        return answer == .missing ? "This Mac does not tell the GPU use of each program" : "No program uses the GPU"
    }
}

/// Points at a chart and says who was first there. It lies over the chart and takes no room of its own; without the pointer
/// it draws nothing.
struct StatsWhoCaused: ViewModifier {
    struct Words: Equatable { let head: String, name: String, value: String, tip: String }

    let key: String
    /// Of the points the chart draws now, the first at its left edge and the last at its right.
    let count: Int
    let moments: [StatsMoment?]
    /// Where the pointer is, from the left edge. The chart moves on under it.
    @State var x: CGFloat?

    init(key: String, count: Int, moments: [StatsMoment?], x: CGFloat? = nil) {
        (self.key, self.count, self.moments) = (key, count, moments)
        _x = State(initialValue: x)
    }

    func body(content: Content) -> some View {
        content.overlay {
            GeometryReader { room in
                let width = room.size.width
                let place = x.flatMap { Self.place($0, width: width, count: count) }
                let words = place.map { Self.words(key, moments.indices.contains($0) ? moments[$0] : nil) }
                let isLeft = (x ?? 0) < width / 2
                ZStack(alignment: isLeft ? .topTrailing : .topLeading) {
                    Color.clear
                    if let place, let words {
                        Rectangle().fill(Neon.textSecondary).frame(width: 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .offset(x: min(width * CGFloat(place) / CGFloat(max(count - 1, 1)), max(width - 1, 0)))
                        chip(words).frame(maxWidth: width * 0.8, alignment: isLeft ? .trailing : .leading).padding(sz(3))
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let at) = phase { x = at.x } else { x = nil }
                }
                .help(words?.tip ?? "")
            }
        }
    }

    private func chip(_ words: Words) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(words.head).foregroundStyle(Neon.textSecondary)
            HStack(spacing: sz(6)) {
                Text(words.name).lineLimit(1).truncationMode(.middle)
                Text(words.value).monospacedDigit().fixedSize()
            }
            .foregroundStyle(Neon.textPrimary)
        }
        .font(Neon.font(10))
        .padding(.horizontal, sz(5)).padding(.vertical, sz(2))
        .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
        .allowsHitTesting(false)
    }

    /// The point next to the pointer. nil: there is no chart yet.
    static func place(_ x: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard count > 1, width > 0, x.isFinite, width.isFinite else { return nil }
        let share = min(max(Double(x / width), 0), 1)
        return Int(exactly: (share * Double(count - 1)).rounded())
    }

    static func words(_ key: String, _ moment: StatsMoment?) -> Words {
        guard let moment else {
            return Words(head: "No record of this moment", name: "Programs are noted while a popup is open", value: "",
                         tip: "No record of this moment: which program was first is noted only while a popup of System Stats is open.")
        }
        let time = moment.time.formatted(date: .omitted, time: .standard)
        // ProcSampler reads the memory and the traffic of the person's own programs only; the chart is of the whole Mac.
        let isOwn = key == "memory" || key == "disk.write"
        guard let leader = moment.leader else {
            return Words(head: time, name: "No program noted", value: "", tip: "\(time): no program had a number then, or none used anything." + (isOwn ? " Programs of the system are not told here." : ""))
        }
        let (value, what): (String, String) = switch key {
        case "memory": (StatsFormat.bytes(leader.value), "used most memory of your own programs")
        case "disk.write": (StatsFormat.rateMenu(leader.value), "read and wrote most of your own programs")
        case "gpu": (ProcessFormat.share(leader.value) ?? "—", "used most of the GPU")
        case "power" where leader.isScore: ("score " + StatsRowWords.energy(leader.value, isScore: true), "used most energy")
        case "power": (StatsRowWords.energy(leader.value, isScore: false), "used most processor power")
        default: (StatsFormat.percent(leader.value), "used most CPU, where 100% is one core")
        }
        return Words(head: time, name: leader.name, value: value, tip: "\(time): \(leader.name) (pid \(leader.pid)) \(what): \(value)")
    }
}
