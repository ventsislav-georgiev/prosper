import StatsCore
import SwiftUI

// #3142: the sections Power and Battery. Both only look: nothing here can change how the Mac charges or runs.

extension ProcessGraphData.Series {
    static let chipCPU = Self(name: "CPU", color: .cpuUser)
    static let chipGPU = Self(name: "GPU", color: .graphics)
    static let chipNeural = Self(name: "Neural engine", color: .neural)
    static let batteryIn = Self(name: "In", color: .read)
    static let batteryOut = Self(name: "Out", color: .write)
}

extension SystemReading {
    /// The three parts on each other. The line of the time has the chip's own total, which may have more in it than the three.
    var powerGraph: ProcessGraphData {
        var data = graph("Power", .chipCPU, \.powerCPU, .chipGPU, \.powerGPU, unit: .watts, scale: .peak(floor: 5))
        data.third = .chipNeural
        data.sum = "Together"
        for (place, sample) in zip(data.samples.indices, samples) {
            data.samples[place].third = sample.powerANE
            data.samples[place].note = sample.powerTotal.map { "\(SystemPowerText.all) \(SystemText.text($0, .watts))" }
        }
        return data
    }

    var chargeGraph: ProcessGraphData {
        graph("Battery", .init(name: "Charge", color: .charge), \.charge, unit: .charge, scale: .fixed(1))
    }

    /// Up in both directions; only one of the two is ever above 0.
    var batteryWattsGraph: ProcessGraphData {
        ProcessGraphData(title: "Battery power", first: .batteryIn, second: .batteryOut, unit: .watts, scale: .peak(floor: 5), samples: samples.map { sample in
            ProcessGraphSample(time: sample.time, first: sample.batteryWatts.map { max(0, $0) }, second: sample.batteryWatts.map { max(0, -$0) })
        }, newest: taken)
    }

    /// The highest total the graphs still have.
    var highestPower: Double? { samples.compactMap(\.powerTotal).max() }
}

extension SystemSection {
    static let power = SystemSection(name: "Power", isThere: { $0.hasPower }, series: { $0.powerGraph },
                                     values: { [SystemText.text($0.newest?.powerTotal, .watts)] }, page: { AnyView(SystemPowerPage(reading: $0)) })

    static let battery = SystemSection(name: "Battery", isThere: { $0.hasBattery }, series: { $0.chargeGraph }, values: {
        [SystemText.text($0.newest?.charge, .charge), SystemPowerText.state($0.latest.battery)]
    }, page: { AnyView(SystemBatteryPage(reading: $0)) })
}

enum SystemPowerText {
    static let all = "All of the chip"
    static let byTheChip = "Measured by the chip, not at the plug"
    static let allTip = "What the chip says it uses itself: CPU, GPU, neural engine and memory. The screen, the disk and the rest of the Mac are not in it, "
        + "so a meter at the plug shows more."

    /// "3:12 left", "0:45 until full", "Full", "Not charging", "Calculating…"
    static func state(_ battery: BatterySample?) -> String {
        guard let battery else { return ProcessCellContent.dash }
        // 65,535 is what a battery's chip says when it does not know.
        func time(_ minutes: Int) -> String? {
            (1..<65_535).contains(minutes) ? String(format: "%d:%02d", minutes / 60, minutes % 60) : nil
        }
        if battery.isCharging { return time(battery.timeToFull).map { "\($0) until full" } ?? (battery.charge >= 1 ? "Full" : "Calculating\u{2026}") }
        if battery.isPluggedIn { return battery.charge >= 1 ? "Full" : "Not charging" }
        return time(battery.timeToEmpty).map { "\($0) left" } ?? "Calculating\u{2026}"
    }

    /// With its sign. nil, and what is no number, is a dash.
    static func signed(_ value: Double?, _ format: String) -> String {
        guard let value, value.isFinite else { return ProcessCellContent.dash }
        let text = String(format: format, value)
        // "-0.0" is 0.
        return text.hasPrefix("-") && !text.contains(where: { ("1"..."9").contains($0) }) ? String(text.dropFirst()) : text
    }

    static func adapter(_ battery: BatterySample?) -> String {
        guard let battery else { return ProcessCellContent.dash }
        guard battery.isPluggedIn else { return "Not connected" }
        return battery.adapterWatts.isFinite && battery.adapterWatts > 0 ? String(format: "%.0f W", battery.adapterWatts) : "Connected"
    }
}

extension SystemFigures {
    @MainActor static func power(_ reading: SystemReading, locale: Locale = .current) -> [SystemFigures] {
        let now = reading.newest, memory = reading.latest.power?.dramWatts ?? 0
        func watts(_ name: String, _ value: Double?, _ tip: String) -> Row { Row(name: name, value: SystemText.text(value, .watts), tip: tip) }
        // The history may begin before anybody asked for the power.
        let first = reading.samples.first { $0.powerTotal != nil }?.time
        let since = first.map { SystemText.since($0, now: now?.time ?? Date(), locale: locale) } ?? "Since the start"
        let covered = reading.covered(\.powerTotal)
        return [
            SystemFigures(title: "Now", rows: [
                watts("CPU", now?.powerCPU, "What the processor uses now"),
                watts("GPU", now?.powerGPU, "What the GPU uses now"),
                watts("Neural engine", now?.powerANE, "What the neural engine uses now: the part for machine learning"),
            ] + (memory.isFinite && memory > 0 ? [watts("Memory", memory, "What the memory uses now")] : [])
                + [watts(SystemPowerText.all, now?.powerTotal, SystemPowerText.allTip)]),
            SystemFigures(title: since, rows: [
                watts("Average", covered.map { $0.sum / $0.seconds }, "All of the chip on average, since the graph begins. Times without a reading are left out"),
                watts("Highest", reading.highestPower, "The highest second of all of the chip, since the graph begins"),
                Row(name: "Energy used", value: covered.flatMap { ProcessFormat.energy($0.sum) } ?? ProcessCellContent.dash,
                    tip: "Used by all of the chip since the graph begins. Times without a reading are left out"),
            ]),
        ]
    }

    @MainActor static func battery(_ reading: SystemReading, locale: Locale = .current) -> [SystemFigures] {
        let battery = reading.latest.battery, dash = ProcessCellContent.dash
        func capacity(_ value: Int?) -> String { value.flatMap { $0 > 0 ? "\($0.formatted(.number.locale(locale))) mAh" : nil } ?? dash }
        // Without a capacity the reader's health and cycles are only its defaults.
        let isKnown = (battery?.maxCapacity ?? 0) > 0
        let temperature = battery.flatMap { $0.temperature.isFinite ? StatsFormat.tempDetail($0.temperature) : nil }
        return [
            SystemFigures(title: "Now", rows: [
                Row(name: "Power", value: SystemPowerText.signed(reading.newest?.batteryWatts, "%.1f W"), tip: "What goes into the battery. Below 0: what the Mac takes from it"),
                Row(name: "Voltage", value: SystemPowerText.signed(battery?.voltage, "%.2f V"), tip: "The voltage of the battery"),
                Row(name: "Current", value: SystemPowerText.signed(battery?.amperage, "%.2f A"), tip: "The current into the battery. Below 0: out of it"),
                Row(name: "Temperature", value: temperature ?? dash, tip: "The temperature of the battery"),
            ]),
            SystemFigures(title: "Battery", rows: [
                Row(name: "Health", value: isKnown ? SystemText.text(battery?.health, .charge) : dash, tip: "How much it holds when full, of what it held when it was new"),
                Row(name: "Cycles", value: isKnown ? battery.map { $0.cycleCount.formatted(.number.locale(locale)) } ?? dash : dash,
                    tip: "How many times a whole charge was used, also in parts"),
                Row(name: "Full charge", value: capacity(battery?.maxCapacity), tip: "What it holds now when it is full"),
                Row(name: "As designed", value: capacity(battery?.designCapacity), tip: "What it was made to hold"),
            ]),
            SystemFigures(title: "Adapter", rows: [
                Row(name: "Power", value: SystemPowerText.adapter(battery), tip: "What the connected adapter can give at most"),
            ]),
        ]
    }
}

/// One or two large values under the graphs, as on the page of the processor.
struct SystemBigValues: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)

    struct One: Equatable, Identifiable {
        /// Empty: the value says it alone. `spoken` is what VoiceOver calls it.
        let name: String, spoken: String, value: String, tip: String
        var id: String { spoken }
    }
    let all: [One]

    static func power(_ reading: SystemReading) -> [One] {
        [One(name: SystemPowerText.all, spoken: SystemPowerText.all, value: SystemText.text(reading.newest?.powerTotal, .watts), tip: SystemPowerText.allTip),
         One(name: "Highest", spoken: "Highest", value: SystemText.text(reading.highestPower, .watts),
             tip: "The highest second of all of the chip, since the graph begins")]
    }
    static func battery(_ reading: SystemReading) -> [One] {
        [One(name: "Charge", spoken: "Charge", value: SystemText.text(reading.newest?.charge, .charge), tip: "How full the battery is"),
         One(name: "", spoken: "Time", value: SystemPowerText.state(reading.latest.battery),
             tip: "How long the battery lasts, or takes until it is full, as macOS estimates it. Hours and minutes")]
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(14)) {
            ForEach(all) { one in
                HStack(spacing: sz(6)) {
                    if !one.name.isEmpty { Text("\(one.name):") }
                    Text(one.value).monospacedDigit()
                }
                .fixedSize()
                .contentShape(Rectangle())
                .help(one.tip)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(one.spoken)
                .accessibilityValue(one.value)
            }
        }
        .font(Neon.font(15)).foregroundStyle(Neon.textPrimary)
    }
}

/// A colour and what it stands for; the graph itself says the numbers.
struct SystemLegendItem: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let series: ProcessGraphData.Series

    var body: some View {
        HStack(spacing: sz(5)) {
            RoundedRectangle(cornerRadius: 2).fill(Color(nsColor: series.color.color)).frame(width: sz(9), height: sz(9))
            Text(series.name).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
        }
        .help("\(series.name): the colour of its part of the graph")
    }
}

struct SystemPowerPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading
    static let none = "This Mac gives no numbers for its power."
    static let legend: [ProcessGraphData.Series] = [.chipCPU, .chipGPU, .chipNeural]

    var body: some View {
        if reading.hasPower {
            SystemPage(title: "Power", side: SystemPowerText.byTheChip) {
                SystemPageGraph(label: "Used by the chip:", data: reading.powerGraph, legend: Self.legend)
            } numbers: {
                SystemBigValues(all: SystemBigValues.power(reading))
                SystemFigureBoxes(groups: SystemFigures.power(reading))
            }
        } else {
            SystemPage(title: "Power", side: "") {
                Text(Self.none).font(Neon.font(13)).foregroundStyle(Neon.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } numbers: { EmptyView() }
        }
    }
}

struct SystemBatteryPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading
    static let none = "This Mac has no battery."

    static func side(_ battery: BatterySample?) -> String {
        battery.map { $0.isPluggedIn ? "On the adapter" : "On battery" } ?? ""
    }

    static func graphs(_ reading: SystemReading) -> (charge: ProcessGraphData, watts: ProcessGraphData) {
        var charge = reading.chargeGraph, watts = reading.batteryWattsGraph
        charge.corner = SystemText.text(reading.newest?.charge, .charge)
        watts.corner = SystemPowerText.signed(reading.newest?.batteryWatts, "%.1f W")
        return (charge, watts)
    }

    var body: some View {
        if reading.hasBattery {
            let graphs = Self.graphs(reading)
            SystemPage(title: "Battery", side: Self.side(reading.latest.battery)) {
                SystemPageGraph(label: "Charge:", data: graphs.charge)
                SystemPageGraph(label: "Power:", data: graphs.watts, legend: [.batteryIn, .batteryOut])
            } numbers: {
                SystemBigValues(all: SystemBigValues.battery(reading))
                SystemFigureBoxes(groups: SystemFigures.battery(reading))
            }
        } else {
            SystemPage(title: "Battery", side: "") {
                Text(Self.none).font(Neon.font(13)).foregroundStyle(Neon.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } numbers: { EmptyView() }
        }
    }
}
