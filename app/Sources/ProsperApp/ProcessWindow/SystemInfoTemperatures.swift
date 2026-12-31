import StatsCore
import SwiftUI

// #3143: the section Temperatures, with the fans. It only looks: nothing here changes how a fan runs.

extension ProcessGraphData.Series {
    static let fanOne = Self(name: "Fan 1", color: .memory)
    static let fanTwo = Self(name: "Fan 2", color: .swap)
}

extension SystemReading {
    var hasHeat: Bool { latest.hasHeat ?? true }
    var hasFans: Bool { latest.hasFans ?? true }

    /// One line, or two that cross each other. What this Mac never told has none.
    private func lines(_ title: String, _ all: [(series: ProcessGraphData.Series, value: Value)], unit: ProcessGraphUnit, scale: ProcessGraphScale) -> ProcessGraphData {
        let told = all.filter { one in samples.contains { $0[keyPath: one.value] != nil } }
        guard let last = told.last ?? all.first else { return ProcessGraphData(title: title, first: .chipCPU) }
        var data = graph(title, last.series, last.value, unit: unit, scale: scale)
        guard told.count > 1, let first = told.first else { return data }
        (data.whole, data.areLines) = (first.series, true)
        for place in data.samples.indices { data.samples[place].whole = samples[place][keyPath: first.value] }
        return data
    }

    var temperatureGraph: ProcessGraphData {
        lines("Temperatures", [(.chipCPU, \.hottestCPU), (.chipGPU, \.hottestGPU)], unit: .celsius, scale: .fixed(110))
    }

    /// The first two; the box has all.
    var fanGraph: ProcessGraphData {
        let most = latest.heat?.fans.compactMap(\.highest).max()
        return lines("Fans", [(.fanOne, \.fan1), (.fanTwo, \.fan2)], unit: .rpm, scale: most.map { .fixed($0) } ?? .peak(floor: 1_000))
    }

    /// Adds the newest reading to the highest ones.
    mutating func notePeaks() {
        for one in SystemSensor.named(latest.heat?.sensors ?? []) { peaks[one.name] = max(peaks[one.name] ?? one.celsius, one.celsius) }
    }
}

extension SystemSection {
    static let temperatures = SystemSection(name: "Temperatures", parts: [.temperatures, .sensors], isThere: { $0.hasHeat }, series: { $0.temperatureGraph },
                                            values: { ["CPU \(SystemText.text($0.newest?.hottestCPU, .celsius))", "GPU \(SystemText.text($0.newest?.hottestGPU, .celsius))"] },
                                            page: { AnyView(SystemTemperaturesPage(reading: $0)) })
}

/// A line of the table.
struct SystemSensor: Equatable, Identifiable {
    let name: String, now: String, highest: String
    var id: String { name }
    @MainActor var spoken: String { SystemSensorTable.columns.map { "\($0.id) \($0.value(self))" }.joined(separator: ", ") }

    static let source = "From the chip's own sensors; Apple does not describe them"

    /// Two sensors of one name are told apart by a number.
    static func named(_ sensors: [TempSensor]) -> [TempSensor] {
        var seen: [String: Int] = [:]
        return sensors.map { one in
            let count = (seen[one.name] ?? 0) + 1
            seen[one.name] = count
            return count == 1 ? one : TempSensor(name: "\(one.name) (\(count))", celsius: one.celsius)
        }
    }

    /// In the order of System Stats: processor, GPU, memory, then the rest.
    static func all(_ reading: SystemReading) -> [SystemSensor] {
        named(reading.latest.heat?.sensors ?? []).map {
            SystemSensor(name: $0.name, now: StatsFormat.tempWhole($0.celsius), highest: StatsFormat.tempWhole(max($0.celsius, reading.peaks[$0.name] ?? $0.celsius)))
        }
    }
}

extension SystemFigures {
    static let noFan = "This Mac has no fan"

    static func fans(_ reading: SystemReading) -> [SystemFigures] {
        let fans = reading.latest.heat?.fans ?? []
        let rows = fans.map { fan in
            let limits = fan.lowest.flatMap { low in fan.highest.map { "It runs at \(ProcessGraphUnit.rpm.text(low)) to \(ProcessGraphUnit.rpm.text($0))" } }
            return Row(name: "Fan \(fan.id + 1)", value: SystemText.text(fan.rpm, .rpm),
                       tip: "Turns a minute, as the fan itself tells them. 0: it stands still. \(limits ?? "This Mac does not tell its limits")")
        }
        let empty = reading.hasFans ? Row(name: "Speed", value: ProcessCellContent.dash, tip: "No reading of the fans")
            : Row(name: noFan, value: "", tip: "This Mac is cooled without a fan, or does not tell of one")
        return [SystemFigures(title: "Fans", rows: rows.isEmpty ? [empty] : rows)]
    }
}

extension SystemBigValues {
    static func temperatures(_ reading: SystemReading) -> [One] {
        func one(_ part: String, _ value: Double?, _ what: String) -> One {
            One(name: "Hottest \(part) sensor", spoken: "Hottest \(part) sensor", value: SystemText.text(value, .celsius),
                tip: "The hottest of the sensors in \(what). \(SystemSensor.source)")
        }
        return [one("CPU", reading.newest?.hottestCPU, "the processor"), one("GPU", reading.newest?.hottestGPU, "the GPU")]
    }
}

/// Every named sensor; what has no room is scrolled to, also with Page Up and Page Down. The looks are those of `SystemAdapterTable`.
struct SystemSensorTable: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let rows: [SystemSensor]
    /// The lines that are seen at once, also when there are fewer sensors.
    let lines: Int

    static let least = 4
    /// Between the columns, which have their own room: the longest name fits at the smallest size.
    static let gap: CGFloat = 1

    /// Half of what a page is higher than the smallest one goes to the table, the rest to the graphs.
    @MainActor static func lines(_ height: CGFloat) -> Int {
        let more = (height - sz(450)) / 2 / SystemAdapterTable.line
        return least + (more.isFinite ? Int(min(max(more, 0), 60)) : 0)
    }

    struct Column: Identifiable {
        let id: String, tip: String, width: CGFloat, value: (SystemSensor) -> String
    }
    static let columns = [
        Column(id: "Now", tip: "The temperature now, read every 5 seconds at most", width: 48, value: \.now),
        Column(id: "Highest", tip: "The highest since this window has read it", width: 48, value: \.highest),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(Self.gap)) {
                Text("Sensor").frame(maxWidth: .infinity, alignment: .leading).help(SystemSensor.source)
                ForEach(Self.columns) { column in Text(column.id).frame(width: sz(column.width), alignment: .trailing).help(column.tip) }
            }
            .lineLimit(1)
            .font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary)
            .padding(.horizontal, sz(6)).padding(.vertical, sz(3))
            .padding(.trailing, SystemAdapterTable.bar(rows.count, most: lines))
            .accessibilityHidden(true)          // each line says it
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if rows.isEmpty {
                Text("No sensor is told.").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).frame(height: SystemAdapterTable.line * CGFloat(lines))
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 0) { ForEach(rows) { row($0) } }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: SystemAdapterTable.line * CGFloat(lines))
            }
        }
        .background(Neon.card)
        .overlay(Rectangle().stroke(Neon.stroke, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sensors")
    }

    private func row(_ row: SystemSensor) -> some View {
        HStack(spacing: sz(Self.gap)) {
            Text(row.name).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Self.columns) { Text($0.value(row)).frame(width: sz($0.width), alignment: .trailing) }
        }
        .lineLimit(1)
        .font(Font(SystemAdapterTable.font)).foregroundStyle(Neon.textPrimary)
        .padding(.horizontal, sz(6)).frame(height: SystemAdapterTable.line)
        .contentShape(Rectangle())
        .help("\(row.name)\n\(SystemSensor.source)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.spoken)
    }
}

struct SystemTemperaturesPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading
    static let none = "This Mac gives no temperatures and has no fan."
    static let side = "By the chip's own sensors"
    static var boxWidth: CGFloat { sz(140) }

    var body: some View {
        if reading.hasHeat {
            GeometryReader { place in
                SystemPage(title: "Temperatures", side: Self.side) {
                    SystemPageGraph(label: "Temperature:", data: reading.temperatureGraph, legend: [.chipCPU, .chipGPU])
                    if reading.hasFans {
                        SystemPageGraph(label: "Fans:", data: reading.fanGraph, legend: reading.fanGraph.areLines ? [.fanOne, .fanTwo] : [])
                    }
                } numbers: {
                    SystemBigValues(all: SystemBigValues.temperatures(reading))
                    HStack(alignment: .top, spacing: sz(6)) {
                        SystemFigureBoxes(groups: SystemFigures.fans(reading)).frame(width: Self.boxWidth)
                        SystemSensorTable(rows: SystemSensor.all(reading), lines: SystemSensorTable.lines(place.size.height))
                    }
                }
            }
        } else {
            SystemPage(title: "Temperatures", side: "") {
                Text(Self.none).font(Neon.font(13)).foregroundStyle(Neon.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } numbers: { EmptyView() }
        }
    }
}
