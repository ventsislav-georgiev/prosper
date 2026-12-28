import StatsCore
import SwiftUI

// #3142: the sections Power and Battery. Both only look: nothing here can change how the Mac charges or runs.

extension ProcessGraphData.Series {
    static let chipCPU = Self(name: "CPU", color: .cpuUser)
    static let chipGPU = Self(name: "GPU", color: .graphics)
    static let chipNeural = Self(name: "Neural engine", color: .neural)
    static let chipMemory = Self(name: "Memory", color: .memory)
    static let wholeMac = Self(name: "Whole Mac", color: .whole)
    static let batteryIn = Self(name: "In", color: .read)
    static let batteryOut = Self(name: "Out", color: .write)
}

extension SystemReading {
    /// #3146: this Mac tells the watts of all of it. Then they are the line, the values and the energy, also where it also tells
    /// those of its chip: one reading without them is a gap, not a fall to the chip alone.
    var isWholeMac: Bool { samples.contains { $0.powerWhole != nil } }
    var powerLine: Value { isWholeMac ? \.powerWhole : \.powerTotal }
    /// #3146: the parts this Mac tells, from the bottom of the stack up.
    var powerParts: [(series: ProcessGraphData.Series, value: Value)] {
        let all: [(series: ProcessGraphData.Series, value: Value)] = [(.chipCPU, \.powerCPU), (.chipGPU, \.powerGPU), (.chipNeural, \.powerANE), (.chipMemory, \.powerMemory)]
        return all.filter { part in samples.contains { $0[keyPath: part.value] != nil } }
    }

    /// The parts on each other. Their sum is all of the chip; where the whole Mac is told, it is a line of its own around them.
    var powerGraph: ProcessGraphData {
        let parts = powerParts, isWhole = isWholeMac
        func series(_ place: Int) -> ProcessGraphData.Series? { parts.indices.contains(place) ? parts[place].series : nil }
        func value(_ sample: MacSample, _ place: Int) -> Double? { parts.indices.contains(place) ? sample[keyPath: parts[place].value] : nil }
        var data = ProcessGraphData(title: "Power", first: series(0) ?? .chipCPU, second: series(1), third: series(2), fourth: series(3),
                                    unit: .watts, scale: .peak(floor: 5), newest: taken)
        if isWhole { (data.whole, data.rest) = (.wholeMac, SystemPowerText.rest) }
        data.sum = SystemPowerText.all
        data.samples = samples.map {
            ProcessGraphSample(time: $0.time, first: value($0, 0), second: value($0, 1), third: value($0, 2), fourth: value($0, 3), whole: $0.powerWhole)
        }
        return data
    }
    /// What the colours of the graph mean.
    var powerLegend: [ProcessGraphData.Series] { (isWholeMac ? [.wholeMac] : []) + powerParts.map(\.series) }

    var chargeGraph: ProcessGraphData {
        graph("Battery", .init(name: "Charge", color: .charge), \.charge, unit: .charge, scale: .fixed(1))
    }

    /// Up in both directions; only one of the two is ever above 0.
    var batteryWattsGraph: ProcessGraphData {
        ProcessGraphData(title: "Battery power", first: .batteryIn, second: .batteryOut, unit: .watts, scale: .peak(floor: 5), samples: samples.map { sample in
            ProcessGraphSample(time: sample.time, first: sample.batteryWatts.map { max(0, $0) }, second: sample.batteryWatts.map { max(0, -$0) })
        }, newest: taken)
    }

    /// The highest the history still has.
    var highestPower: Double? {
        let line = powerLine
        return samples.compactMap { $0[keyPath: line] }.max()
    }
}

extension SystemSection {
    static let power = SystemSection(name: "Power", isThere: { $0.hasPower }, series: { $0.powerGraph },
                                     values: { [SystemText.text($0.newest?[keyPath: $0.powerLine], .watts)] }, page: { AnyView(SystemPowerPage(reading: $0)) })

    static let battery = SystemSection(name: "Battery", isThere: { $0.hasBattery }, series: { $0.chargeGraph }, values: {
        [SystemText.text($0.newest?.charge, .charge), SystemPowerText.state($0.latest.battery)]
    }, page: { AnyView(SystemBatteryPage(reading: $0)) })
}

enum SystemPowerText {
    static let all = "All of the chip"
    static let whole = "Whole Mac", rest = "Everything else"
    /// #3143: the Mac's own sensor (PSTR) follows the adapter's (PDTR) about a second later.
    static let adapterTip = "What comes in from the power adapter now, for the Mac and for its battery. After a change the whole Mac follows about a second later."
    static let wholeTip = "What the Mac's own power sensor says all of it uses. Apple does not describe this sensor, so take it as a good estimate."
    static let notTold = "Not told by this Mac"
    static let allTip = "What the chip says it uses itself: CPU, GPU, neural engine and memory. The screen, the disk and the rest of the Mac are not in it, "
        + "so a meter at the plug shows more."

    /// #3146: over the graph. Short for the whole Mac: five colours stand beside it in the smallest window.
    static func used(_ reading: SystemReading) -> String { reading.isWholeMac ? "Used:" : "Used by the chip:" }

    /// #3146: what is measured, at the upper right of the page.
    static func side(_ reading: SystemReading) -> String {
        guard reading.isWholeMac else { return "Measured by the chip, not at the plug" }
        return reading.samples.contains { $0.powerTotal != nil } ? "The whole Mac, and what its chip counts" : "The whole Mac, by its own sensor"
    }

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
        let now = reading.newest, isWhole = reading.isWholeMac, line = reading.powerLine, what = isWhole ? "the whole Mac" : "all of the chip"
        func watts(_ name: String, _ value: Double?, _ tip: String) -> Row { Row(name: name, value: SystemText.text(value, .watts), tip: tip) }
        let tips = ["CPU": "What the processor uses now", "GPU": "What the GPU uses now", "Memory": "What the memory uses now",
                    "Neural engine": "What the neural engine uses now: the part for machine learning"]
        var rows: [Row] = isWhole ? [watts(SystemPowerText.whole, now?.powerWhole, SystemPowerText.wholeTip)] : []
        if let adapter = reading.latest.power?.adapterWatts, adapter > 0 {
            rows.append(watts("From the adapter", adapter, SystemPowerText.adapterTip))
        }
        rows += reading.powerParts.map { watts($0.series.name, now?[keyPath: $0.value], tips[$0.series.name] ?? "") }
        if !isWhole { rows.append(watts(SystemPowerText.all, now?.powerTotal, SystemPowerText.allTip)) }
        // The parts are known one reading after the whole Mac, so a single one says nothing yet.
        let last = reading.samples.suffix(2)
        if isWhole, last.count == 2, last.allSatisfy({ $0.powerWhole != nil && $0.powerTotal == nil }) {
            let isGPU = reading.powerParts.contains { $0.series == .chipGPU }
            rows.append(Row(name: isGPU ? "Other parts" : "Its parts", value: SystemPowerText.notTold,
                            tip: "The chip of this Mac does not say what its processor, neural engine and memory use"))
        }
        // The history may begin before anybody asked for the power.
        let first = reading.samples.first { $0[keyPath: line] != nil }?.time
        let since = first.map { SystemText.since($0, now: now?.time ?? Date(), locale: locale) } ?? "Since the start"
        let covered = reading.covered(line), gaps = "Times without a reading are left out"
        return [
            SystemFigures(title: "Now", rows: rows),
            SystemFigures(title: since, rows: [
                Row(name: "Of", value: isWhole ? SystemPowerText.whole : SystemPowerText.all, tip: "The three values below are those of \(what)"),
                watts("Average", covered.map { $0.sum / $0.seconds }, "What \(what) used on average since then. \(gaps)"),
                watts("Highest", reading.highestPower, "The highest reading of \(what) since then. The graph shows as much of that time as fits"),
                Row(name: "Energy used", value: covered.flatMap { ProcessFormat.energy($0.sum) } ?? ProcessCellContent.dash,
                    tip: "What \(what) used since then, all together. \(gaps)"),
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
        let isWhole = reading.isWholeMac, name = isWhole ? SystemPowerText.whole : SystemPowerText.all
        return [One(name: name, spoken: name, value: SystemText.text(reading.newest?[keyPath: reading.powerLine], .watts),
                    tip: isWhole ? SystemPowerText.wholeTip : SystemPowerText.allTip),
                One(name: "Highest", spoken: "Highest", value: SystemText.text(reading.highestPower, .watts),
                    tip: "The highest reading of \(isWhole ? "the whole Mac" : "all of the chip") the history still has, about 8 minutes. The graph shows as much of it as fits")]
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

    var body: some View {
        if reading.hasPower {
            SystemPage(title: "Power", side: SystemPowerText.side(reading)) {
                SystemPageGraph(label: SystemPowerText.used(reading), data: reading.powerGraph, legend: reading.powerLegend)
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
