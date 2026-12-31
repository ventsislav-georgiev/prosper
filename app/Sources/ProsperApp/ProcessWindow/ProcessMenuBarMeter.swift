import AppKit
import StatsCore
import SwiftUI

/// #3440: the part of the small window that a click on a meter asks for.
enum ProcessMenuBarSection: String, Sendable, CaseIterable { case graphs, cpu, memory, disk, network, gpu }

/// One meter of the item: what it measures and how it looks. The raw values are what is stored.
struct ProcessMenuBarMeter: Hashable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case cpu, memory, disk, network, gpu, gpuMemory, pressure, temperature

        var title: String {
            switch self {
            case .cpu: "CPU"
            case .memory: "Memory"
            case .disk: "Disk"
            case .network: "Network"
            case .gpu: "GPU"
            case .gpuMemory: "GPU Memory"
            case .pressure: "Memory Pressure"
            case .temperature: "Temperature"
            }
        }
        var forms: [Form] { self == .cpu ? [.graph, .bar, .number] : [.graph, .number] }
        var part: ProcessMenuBarPart {
            switch self {
            case .cpu: .cpu
            case .memory: .memory
            case .disk: .disk
            case .network: .network
            case .gpu, .gpuMemory: .gpu
            case .pressure: .pressure
            case .temperature: .temperature
            }
        }
        var section: ProcessMenuBarSection {
            switch self {
            case .cpu, .temperature: .cpu
            case .memory, .pressure: .memory
            case .disk: .disk
            case .network: .network
            case .gpu, .gpuMemory: .gpu
            }
        }
        /// As in System Information.
        var colors: (first: ProcessGraphColor, second: ProcessGraphColor) {
            switch self {
            case .cpu: (.cpuSystem, .cpuUser)
            case .memory: (.memory, .memory)
            case .disk, .network: (.read, .write)
            case .gpu, .gpuMemory: (.gpu, .gpu)
            case .pressure: (.swap, .swap)
            case .temperature: (.cpuUser, .cpuUser)
            }
        }
    }
    enum Form: String, CaseIterable, Sendable {
        case graph, bar, number
        var title: String {
            switch self {
            case .graph: "Graph"
            case .bar: "Bar"
            case .number: "Number"
            }
        }
    }
    let kind: Kind, form: Form

    static let all = Kind.allCases.flatMap { kind in kind.forms.map { ProcessMenuBarMeter(kind: kind, form: $0) } }
    var title: String { "\(kind.title) \(form.title)" }
    var stored: String { "\(kind.rawValue).\(form.rawValue)" }

    /// The two parts, one above the other; nil: a gap.
    func values(_ sample: ProcessMenuBarSample, memory: Double) -> (first: Double, second: Double)? {
        func of(_ value: Double?, _ whole: Double = 1) -> (Double, Double)? {
            guard let value, value.isFinite, value >= 0, whole > 0 else { return nil }
            return (value / whole, 0)
        }
        func both(_ first: Double?, _ second: Double?) -> (Double, Double)? {
            guard let first, let second, first >= 0, second >= 0, (first + second).isFinite else { return nil }
            return (first, second)
        }
        let mac = sample.mac
        switch kind {
        case .cpu: return both(mac.cpuSystem, mac.cpuUser)
        case .memory: return of(mac.memoryUsed, memory)
        case .disk: return both(mac.diskRead, mac.diskWrite)
        case .network: return both(mac.netReceived, mac.netSent)
        case .gpu: return of(mac.gpu)
        case .gpuMemory: return of(mac.gpuMemory, memory)
        case .pressure: return of(sample.pressure)
        case .temperature: return of(Self.hottest(mac))
        }
    }
    static func hottest(_ mac: MacSample) -> Double? { [mac.hottestCPU, mac.hottestGPU].compactMap { $0 }.max() }

    var scale: ProcessGraphScale {
        switch kind {
        case .disk, .network: .peak(floor: 1_048_576)
        case .temperature: .fixed(110)
        default: .fixed(1)
        }
    }

    /// The number, and the widest one there is: its room.
    func number(_ sample: ProcessMenuBarSample?, memory: Double) -> String {
        guard let sample, let value = values(sample, memory: memory) else { return ProcessCellContent.dash }
        switch kind {
        case .disk, .network: return StatsFormat.rateMenu(value.first + value.second)
        case .temperature: return StatsFormat.temp(value.first)
        default: return StatsFormat.percent(min(1, value.first + value.second))
        }
    }
    var widest: String {
        switch kind {
        case .disk, .network: "999.9 MB/s"
        case .temperature: "100\u{B0}"
        default: "100%"
        }
    }

    /// Its line in the tip.
    func line(_ sample: ProcessMenuBarSample?, memory: Double) -> String {
        guard let sample, let value = values(sample, memory: memory) else { return "\(kind.title): \(ProcessCellContent.dash)" }
        let all = SystemText.text(value.first + value.second, .percent)
        switch kind {
        case .cpu, .gpu, .pressure: return "\(kind.title): \(all)"
        case .memory: return "\(kind.title): \(SystemText.text(sample.mac.memoryUsed, .bytes)) (\(all))"
        case .gpuMemory: return "\(kind.title): \(SystemText.text(sample.mac.gpuMemory, .bytes))"
        case .disk: return "\(kind.title): \(StatsFormat.rateMenu(value.first)) read, \(StatsFormat.rateMenu(value.second)) written"
        case .network: return "\(kind.title): \(StatsFormat.rateMenu(value.first)) received, \(StatsFormat.rateMenu(value.second)) sent"
        case .temperature: return "\(kind.title): \(StatsFormat.tempWhole(value.first))"
        }
    }
}

extension ProcessMenuBarMeter {
    init?(stored: String) {
        guard let meter = Self.all.first(where: { $0.stored == stored }) else { return nil }
        self = meter
    }
}

/// What the person chose: whether there is an item, and its meters from left to right. Without a meter it is a plain icon.
struct ProcessMenuBarChoice: Equatable, Sendable {
    static let usual = [ProcessMenuBarMeter(kind: .cpu, form: .graph)]
    var isOn = false, meters = usual

    var parts: Set<ProcessMenuBarPart> { Set(meters.map(\.kind.part)) }

    /// A name that is not known, or stands there twice, is left out; what is no list at all is the usual one.
    static func meters(stored: Any?) -> [ProcessMenuBarMeter] {
        guard let names = stored as? [String] else { return usual }
        var seen: Set<ProcessMenuBarMeter> = []
        return names.compactMap(ProcessMenuBarMeter.init(stored:)).filter { seen.insert($0).inserted }
    }

    mutating func toggle(_ meter: ProcessMenuBarMeter) {
        if let place = meters.firstIndex(of: meter) { meters.remove(at: place) } else { meters.append(meter) }
    }
    mutating func move(_ meter: ProcessMenuBarMeter, by steps: Int) {
        guard let place = meters.firstIndex(of: meter), meters.indices.contains(place + steps) else { return }
        meters.swapAt(place, place + steps)
    }
}

/// All that is drawn, so that two of them that are equal are the same picture.
struct ProcessMenuBarPicture: Equatable, Sendable {
    static let height = 16, samples = 14, step = 2, barWidth = 7, gap = 5
    static let graphWidth = samples * step

    /// Half points from below: the first part, and both together.
    struct Column: Equatable, Sendable { let first: Int, total: Int }
    enum Shape: Equatable, Sendable {
        /// The newest is the last; nil: a gap.
        case graph([Column?]), bar(Column?), number(String)
    }
    struct Paint: Equatable, Sendable { let red: Double, green: Double, blue: Double }
    struct Inks: Equatable, Sendable { let first: Paint, second: Paint }
    struct Part: Equatable, Sendable {
        let shape: Shape, width: Int
        let onDark: Inks, onLight: Inks
    }
    let parts: [Part], isStrong: Bool

    var width: Int { parts.reduce(0) { $0 + $1.width } + max(0, parts.count - 1) * Self.gap }

    @MainActor
    init(_ meters: [ProcessMenuBarMeter], _ all: [ProcessMenuBarSample], memory: Double, isStrong: Bool) {
        self.isStrong = isStrong
        parts = meters.map { meter in
            let shown = Array(all.suffix(Self.samples)), values = shown.map { meter.values($0, memory: memory) }
            let top = ProcessGraphPlot.top(meter.scale, peak: values.reduce(0) { max($0, $1.map { $0.first + $0.second } ?? 0) })
            func column(_ value: (first: Double, second: Double)?) -> Column? {
                value.map { Column(first: Self.level($0.first, top), total: Self.level($0.first + $0.second, top)) }
            }
            let shape: Shape, width: Int
            switch meter.form {
            case .graph: (shape, width) = (.graph(values.map(column)), Self.graphWidth)
            case .bar: (shape, width) = (.bar(values.last.flatMap(column)), Self.barWidth)
            case .number: (shape, width) = (.number(meter.number(shown.last, memory: memory)), Self.room(meter.widest))
            }
            let colors = meter.kind.colors
            @MainActor func inks(_ isDark: Bool) -> Inks {
                Inks(first: Self.readable(colors.first.color, isDark: isDark, isStrong: isStrong),
                     second: Self.readable(colors.second.color, isDark: isDark, isStrong: isStrong))
            }
            return Part(shape: shape, width: width, onDark: inks(true), onLight: inks(false))
        }
    }

    static func level(_ value: Double, _ top: Double) -> Int {
        let share = value / top
        guard share.isFinite, share > 0 else { return 0 }
        return Int((min(1, share) * Double(2 * height)).rounded())
    }

    /// A colour of the graphs is made for a card of the theme. Here it is mixed with white or black until it reads on the bar.
    @MainActor
    static func readable(_ color: NSColor, isDark: Bool, isStrong: Bool) -> Paint {
        let ground: Color = isDark ? .black : .white, text: NSColor = isDark ? .white : .black
        let base = color.usingColorSpace(.sRGB) ?? text, least = isStrong ? 7.0 : 4.5
        for part in stride(from: 0.0, through: 1, by: 0.1) {
            guard let mixed = base.blended(withFraction: part, of: text)?.usingColorSpace(.sRGB) else { break }
            if ThemeRuntime.contrastRatio(Color(nsColor: mixed), ground) >= least {
                return Paint(red: mixed.redComponent, green: mixed.greenComponent, blue: mixed.blueComponent)
            }
        }
        return isDark ? Paint(red: 1, green: 1, blue: 1) : Paint(red: 0, green: 0, blue: 0)
    }

    // MARK: drawing

    static func font() -> NSFont { .monospacedDigitSystemFont(ofSize: 11, weight: .medium) }
    /// A point more than the text needs.
    static func room(_ text: String) -> Int {
        Int(NSAttributedString(string: text, attributes: [.font: font()]).size().width.rounded(.up)) + 1
    }

    /// It is drawn when the bar draws, so for its pixels and for its own light or dark look, which can be another than the app's.
    func image() -> NSImage {
        let picture = self
        let image = NSImage(size: NSSize(width: width, height: Self.height), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // The text macOS writes there now: white on a dark bar.
            let text = NSColor.labelColor.usingColorSpace(.sRGB)
            picture.draw(in: context, isDark: (text?.redComponent ?? 0) > 0.5)
            return true
        }
        image.cacheMode = .never
        image.isTemplate = false
        return image
    }

    func draw(in context: CGContext, isDark: Bool) {
        // One pixel a point: whole points only, so that no edge is a grey line.
        let isFine = abs(context.userSpaceToDeviceSpaceTransform.d) >= 1.5
        func points(_ half: Int) -> CGFloat { isFine ? CGFloat(half) / 2 : CGFloat((half + 1) / 2) }
        func fill(_ paint: Paint, _ alpha: Double = 1) {
            context.setFillColor(CGColor(srgbRed: paint.red, green: paint.green, blue: paint.blue, alpha: alpha))
        }
        let text = isDark ? Paint(red: 1, green: 1, blue: 1) : Paint(red: 0, green: 0, blue: 0), high = CGFloat(Self.height)
        var x = 0
        for part in parts {
            let inks = isDark ? part.onDark : part.onLight, place = CGRect(x: CGFloat(x), y: 0, width: CGFloat(part.width), height: high)
            func stack(_ column: Column, _ from: CGFloat, _ width: CGFloat) {
                let first = points(column.first), total = points(column.total)
                fill(inks.first)
                context.fill(CGRect(x: from, y: 0, width: width, height: first))
                fill(inks.second)
                context.fill(CGRect(x: from, y: first, width: width, height: max(0, total - first)))
            }
            func plate() {
                fill(text, isStrong ? 0.3 : 0.15)
                context.fill(place)
            }
            switch part.shape {
            case .graph(let columns):
                plate()
                for (back, column) in columns.reversed().enumerated() {
                    if let column { stack(column, place.maxX - CGFloat((back + 1) * Self.step), CGFloat(Self.step)) }
                }
            case .bar(let column):
                plate()
                if let column { stack(column, place.minX, place.width) }
            case .number(let number):
                let color = NSColor(srgbRed: inks.second.red, green: inks.second.green, blue: inks.second.blue, alpha: 1)
                let words = NSAttributedString(string: number, attributes: [.font: Self.font(), .foregroundColor: color]), size = words.size()
                words.draw(at: NSPoint(x: place.maxX - size.width.rounded(.up), y: ((high - size.height) / 2).rounded()))
            }
            x += part.width + Self.gap
        }
    }
}
