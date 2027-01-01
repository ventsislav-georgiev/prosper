// The popover shown when a menu-bar item is clicked. Modelled 1:1 on the
// exelban/Stats module popups: a header strip (a constant bar-chart glyph · the
// centred module title · a settings gear), a row of circular gauges for the
// primary metric(s), a centred-divider "Usage history" chart with per-core bars
// beneath it, centred "Details"/"Frequency"/"Average load" sections with
// colour-dot legends, and a "Top processes" list with real app icons — painted
// in the Prosper neon palette. The sensors popup also hosts the fan readout AND
// its per-fan Automatic/Manual control (confirmation-gated inline), so nothing
// about the fans lives in the settings pane. The controller flips on the
// expensive top-process scan only while this is open.

import SwiftUI
import AppKit
import os
import StatsCore
import ProsperEngineKernel

/// Load/cluster legend colours, matched to exelban's CPU popup.
private enum LoadColor {
    static let system = Color(red: 0.98, green: 0.27, blue: 0.22)   // red
    static let user   = Neon.blue                                   // blue
    static let idle   = Neon.textSecondary.opacity(0.55)            // grey
    static let eff    = Color(red: 0.12, green: 0.78, blue: 0.74)   // teal — E-cluster
    static let perf   = Color(red: 0.46, green: 0.42, blue: 0.95)   // purple — P-cluster
}

/// #3019: the process behind a selected row. macOS can give its pid to another process while the row stays selected, so
/// the ✕ ends this one or nothing. #3029: `identity` is the sampled row's, never read at the click, when the pid can
/// already be another process's.
struct PickedProcess {
    let pid: Int32
    let name: String
    let identity: ProcessIdentity?

    /// 0 = the sample could not read it: no process started then, so `quit` refuses and never signals blindly.
    var start: UInt64 { identity?.startedMicroseconds ?? 0 }

    /// Asks it to quit; nil when asked, else why not.
    func quit(kill: (pid_t, UInt64) -> String? = { KillProcessSupport.kill(pid: $0, force: false, expectedStart: $1) }) -> String? {
        kill(pid, start)
    }
}

/// The selected row of a process list and the order its table is pinned to.
struct ProcessSelection {
    /// nil = nothing selected and the table is live.
    private(set) var picked: PickedProcess?
    /// Row order frozen at selection time (pids, most-important first).
    private(set) var pinnedPIDs: [Int32]?

    /// Selects the row, or unselects it when it is the selected one.
    mutating func click(_ row: PickedProcess, in rows: [Int32]) {
        if picked?.pid == row.pid { self = ProcessSelection(); return }
        if pinnedPIDs == nil { pinnedPIDs = rows }
        picked = row
    }

    /// #3029: a later sample shows another process under the selected pid. A start time missing on either side says
    /// nothing, so the row stays selected; the ✕ still checks.
    func isReplaced(in rows: [ProcessIdentity?]) -> Bool {
        guard let mine = picked?.identity else { return false }
        return rows.contains { $0.map { $0.pid == mine.pid && $0 != mine } ?? false }
    }
}

extension StatsSnapshot {
    /// The processes behind the rows of this module's popup.
    func listedProcesses(_ module: StatsModule) -> [ProcessIdentity?] {
        switch module {
        case .cpu: return topByCPU?.map(\.identity) ?? []
        case .memory: return topByMemory?.map(\.identity) ?? []
        case .battery: return topByPower?.map(\.identity) ?? []
        case .disk: return topByDisk?.map(\.identity) ?? []
        case .network: return topByNetwork?.map(\.identity) ?? []
        case .gpu: return topByGPU?.value?.map(\.identity) ?? []
        case .power, .sensors: return []
        }
    }
}

struct StatsPopupView: View {
    let module: StatsModule
    @ObservedObject var store: StatsStore

    private let facts = SystemFacts.current

    /// Live fan readout for the sensors popover. Refreshed every few store ticks
    /// while open — an unprivileged SMC open/close, never the write path.
    @State private var fans: [FanReading] = []
    @State private var fanTick = 0
    @State private var fanReadInFlight = false

    /// One unprivileged SMC read on a background task; result hops back to main.
    /// Coalesced: a read still in flight skips the kick (SMC mailbox is serial anyway).
    private func refreshFans() {
        guard !fanReadInFlight else { return }
        fanReadInFlight = true
        Task.detached(priority: .utility) {
            let r = FanInfo.read()
            await MainActor.run {
                fans = r
                fanReadInFlight = false
                if !fanBusy, !pendingManual {
                    fanManual = Preferences.fanManualEnabled
                    // The user's in-flight drag owns the targets until its debounced
                    // commit lands in the store — re-seeding here mid-drag is what
                    // snapped the slider back to the previous speed.
                    fanTargets = fanOwner.display(store: Preferences.fanTargets)
                }
            }
        }
    }

    // Fan manual control (sensors popup only). Default OFF, opt-in, confirmation-
    // gated inline (a modal alert would dismiss the transient popover).
    @State private var fanManual = Preferences.fanManualEnabled
    @State private var fanTargets = Preferences.fanTargets
    @State private var pendingManual = false
    @State private var fanCommitWork: DispatchWorkItem?
    @State private var fanBusy = false           // engage in flight (daemon round-trip)
    @State private var fanError: String?         // last engage failure, shown inline
    @State private var fanOwner = FanTargetOwner()   // user-vs-store ownership of fanTargets

    // MARK: Process-list selection (the kill affordance)
    //
    // Clicking a row selects it, which does two things: it reveals an ✕ on that
    // row, and it PINS the table — the rows keep the order they had at that
    // moment, so a refresh can't slide the ✕ out from under the cursor. Values
    // keep updating; a process that exits still leaves. Clicking the same row
    // again (or the ✕ after a kill) unpins. The kill itself goes through
    // `KillProcessSupport`, the same guard seam the killproc extension calls.

    @State private var selection = ProcessSelection()
    /// Result of the last kill attempt, shown under the table.
    @State private var killNote: String?

    /// Whether the Kill Process extension is enabled — the kill button is its
    /// feature, so it obeys the same switch in Settings › Extensions.
    private var killEnabled: Bool {
        SettingsHooks.shared.extensionRegistry?.record(id: "com.prosper.killproc")?.enabled == true
    }

    /// Rows in the pinned order while a row is selected, untouched otherwise.
    /// Processes that appeared since the pin are appended in their current order.
    private func pinnedRows<T>(_ rows: [T], _ pid: (T) -> Int32) -> [T] {
        guard let order = selection.pinnedPIDs else { return rows }
        var byPID = Dictionary(rows.map { (pid($0), $0) }, uniquingKeysWith: { a, _ in a })
        var out = order.compactMap { byPID.removeValue(forKey: $0) }
        out.append(contentsOf: rows.filter { byPID[pid($0)] != nil })
        return out
    }

    private func killSelected(_ picked: PickedProcess) {
        guard killEnabled else {
            killNote = "Kill Process must be enabled in Settings › Extensions."
            return
        }
        if let why = picked.quit() {
            killNote = "Can't quit \(picked.name): \(why)."
        } else {
            killNote = "Asked \(picked.name) to quit."
            selection = ProcessSelection()
        }
    }

    /// A process row plus its selection behaviour and, when selected, the ✕.
    private func killableRow<V: View>(_ row: PickedProcess, order: [Int32],
                                      @ViewBuilder content: () -> V) -> some View {
        HStack(spacing: sz(6)) {
            content()
            if let picked = selection.picked, picked.pid == row.pid {
                Button { killSelected(picked) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(Neon.font(12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(killEnabled ? Neon.magenta : Neon.textSecondary.opacity(0.5))
                .help(killEnabled ? "Quit \(picked.name) (pid \(picked.pid))"
                                  : "Kill Process must be enabled in Settings › Extensions")
            }
        }
        .padding(.horizontal, sz(4))
        .padding(.vertical, sz(1))
        .background(RoundedRectangle(cornerRadius: sz(4))
            .fill(selection.picked?.pid == row.pid ? Neon.cardHi : .clear))
        .contentShape(Rectangle())
        .onTapGesture {
            killNote = nil
            selection.click(row, in: order)
        }
    }

    /// Sensor the user pinned as the headline (menu bar + big readout); nil = auto.
    @State private var headlineSensor = Preferences.sensorsHeadlineSensor
    @State private var namedOrder = Preferences.sensorsNamedOrder

    var body: some View {
        VStack(alignment: .leading, spacing: sz(12)) {
            header
            primary
            historySection
            detail
            if module == .cpu || module == .memory || module == .battery || module == .gpu { topProcesses }
            if module == .network { networkProcesses }
            if module == .disk { diskProcesses }
            if let killNote {
                Text(killNote)
                    .font(Neon.font(.caption))
                    .foregroundStyle(Neon.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(sz(16))
        .frame(width: sz(320))
        .background(Neon.bgTop)
        .foregroundStyle(Neon.textPrimary)
        .onAppear { if module == .sensors { refreshFans() } }
        .onReceive(store.$snapshot) { snapshot in
            if selection.isReplaced(in: snapshot.listedProcesses(module)) { selection = ProcessSelection() }
            guard module == .sensors else { return }
            // Every 3rd tick, off-main: an SMC open/read/close is a full IOKit round
            // trip — cheap, but not main-thread-per-second cheap. 3 ticks still tracks
            // real RPM closely enough to expose a fan ignoring a manual write. While
            // manual is on (or an engage is in flight) poll EVERY tick: the RPM ramp
            // is the only feedback the user gets that the engage took, and reclaim
            // detection should flip the UI within a second, not three.
            fanTick += 1
            if fanManual || fanBusy || fanTick % 3 == 0 { refreshFans() }
        }
    }

    // MARK: - Header (bar-chart glyph · centred title · settings gear)

    private var header: some View {
        ZStack {
            Text(title)
                .font(Neon.font(15, weight: .bold, design: .rounded))
                .frame(maxWidth: .infinity)
            HStack {
                Image(systemName: "chart.bar.fill")
                    .font(Neon.font(13, weight: .semibold))
                    .foregroundStyle(Neon.blue)
                Spacer()
                Button {
                    LiveExtensionHostServices.shared.settingsOpener?("system-stats")
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(Neon.font(13, weight: .semibold))
                        .foregroundStyle(Neon.textSecondary)
                }
                .buttonStyle(.plain)
                .help("System Stats settings")
            }
        }
    }

    private var title: String {
        switch module {
        case .cpu: "CPU"; case .memory: "Memory"; case .disk: "Disk"
        case .network: "Network"
        case .gpu: "GPU"; case .power: "Power"
        case .sensors: "Sensors"; case .battery: "Battery"
        }
    }

    // MARK: - Primary metric display (gauges / glyph / readout)

    @ViewBuilder
    private var primary: some View {
        switch module {
        case .cpu: cpuGauges
        case .memory: memoryGauges
        case .disk: diskGauges
        case .gpu: gpuGauges
        case .battery: batteryPrimary
        case .network: networkPrimary
        case .power: powerPrimary
        case .sensors: bigReadout
        }
    }

    private var ringColor: Color {
        store.style.config(module).rampColor(module.rampValue(store.snapshot) ?? 0)
    }

    /// CPU's three donuts: temperature · usage (system/user split) · 1-min load.
    private var cpuGauges: some View {
        let c = store.snapshot.cpu
        return HStack(spacing: sz(16)) {
            if let t = maxTemp {
                StatsRing(value: min(1, max(0, (t - 30) / 70)), color: tempColor(t),
                          lineWidth: sz(6), label: StatsFormat.temp(t))       // "105 °C" has no room in the ring
                    .frame(width: sz(58), height: sz(58))
            }
            SegmentedRing(
                segments: [(c?.system ?? 0, LoadColor.system), (c?.user ?? 0, LoadColor.user)],
                lineWidth: sz(8),
                label: c.map { StatsFormat.percent($0.total) } ?? "—")
                .frame(width: sz(74), height: sz(74))
            if let l = load1 {
                StatsRing(value: min(1, l / Double(max(facts.logicalCores, 1))),
                          color: Neon.blue, lineWidth: sz(6),
                          label: String(format: "%.2f", l))
                    .frame(width: sz(58), height: sz(58))
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Memory: a pressure half-gauge (left) + a segmented app/wired/compressed
    /// usage donut (right), matching exelban's RAM popup.
    private var memoryGauges: some View {
        let m = store.snapshot.memory
        let total = Double(m?.total ?? 0)
        func frac(_ v: UInt64?) -> Double { total > 0 ? Double(v ?? 0) / total : 0 }
        return HStack(spacing: sz(24)) {
            PressureGauge(fraction: m?.pressure ?? 0, state: m?.pressureState ?? "—")
                .frame(width: sz(120), height: sz(78))
            SegmentedRing(
                segments: [(frac(m?.app), Neon.blue),
                           (frac(m?.wired), .orange),
                           (frac(m?.compressed), LoadColor.system)],
                lineWidth: sz(8),
                label: m.map { StatsFormat.percent($0.usedFraction) } ?? "—")
                .frame(width: sz(78), height: sz(78))
        }
        .frame(maxWidth: .infinity)
    }

    /// GPU: render · utilization (big) · tiler donuts, single-colour like exelban.
    private var gpuGauges: some View {
        let g = store.snapshot.gpu
        return HStack(spacing: sz(16)) {
            if let r = g?.renderUtil, !r.isNaN {
                StatsRing(value: r, color: Neon.blue, lineWidth: sz(6), label: StatsFormat.percent(r))
                    .frame(width: sz(58), height: sz(58))
            }
            StatsRing(value: g?.utilization ?? 0, color: ringColor, lineWidth: sz(8),
                      label: g.map { StatsFormat.percent($0.utilization) } ?? "—")
                .frame(width: sz(74), height: sz(74))
            if let t = g?.tilerUtil, !t.isNaN {
                StatsRing(value: t, color: Neon.blue, lineWidth: sz(6), label: StatsFormat.percent(t))
                    .frame(width: sz(58), height: sz(58))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var maxTemp: Double? { store.snapshot.headlineTemperature(pinned: Preferences.sensorsHeadlineSensor) }
    private var load1: Double? {
        guard let l = store.snapshot.cpu?.loadAverage, l.count == 3 else { return nil }
        return l[0]
    }

    private func tempColor(_ c: Double) -> Color {
        store.style.config(.sensors).rampColor(min(1, max(0, (c - 30) / 70)))
    }

    /// A large centred battery glyph (green when on power), the charge percent, and
    /// a state pill — exelban's battery popup.
    private var batteryPrimary: some View {
        let b = store.snapshot.battery
        let onPower = b?.isCharging == true || b?.isPluggedIn == true
        return VStack(spacing: sz(8)) {
            BigBattery(charge: b?.charge ?? 0, charging: b?.isCharging ?? false,
                       onPower: onPower)
                .frame(width: sz(150), height: sz(74))
            HStack(alignment: .firstTextBaseline, spacing: sz(1)) {
                Text("\(Int(((b?.charge ?? 0) * 100).rounded()))")
                    .font(Neon.font(34, weight: .bold, design: .rounded).monospacedDigit())
                Text("%").font(Neon.font(15, weight: .semibold)).foregroundStyle(Neon.textSecondary)
            }
            if let b {
                StatusBadge(text: batteryState(b),
                            color: onPower ? .green : Neon.textSecondary,
                            symbol: b.isCharging ? "bolt.fill" : (b.isPluggedIn ? "powerplug.fill" : nil))
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Download (left) and Upload (right): big rate, small unit, a colour dot + label
    /// beneath — exelban's network header.
    private var networkPrimary: some View {
        let n = store.snapshot.network
        let cfg = store.style.config(.network)
        return HStack(spacing: sz(40)) {
            channelBig(n?.downloadBytesPerSec ?? 0, "Download", cfg.down.color)
            channelBig(n?.uploadBytesPerSec ?? 0, "Upload", cfg.up.color)
        }
        .frame(maxWidth: .infinity)
    }

    private func channelBig(_ rate: Double, _ label: String, _ color: Color) -> some View {
        let parts = StatsFormat.rateMenu(rate).split(separator: " ", maxSplits: 1)
        return VStack(spacing: sz(2)) {
            HStack(alignment: .firstTextBaseline, spacing: sz(3)) {
                Text(parts.first.map(String.init) ?? "0")
                    .font(Neon.font(24, weight: .bold, design: .rounded).monospacedDigit())
                Text(parts.count > 1 ? String(parts[1]) : "B/s")
                    .font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary)
            }
            HStack(spacing: sz(5)) {
                Circle().fill(color).frame(width: sz(8), height: sz(8))
                Text(label).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
        }
    }

    /// Disk: boot-volume capacity donut on the left, live Read/Write rates right —
    /// the same `channelBig` readouts the network popup uses.
    private var diskGauges: some View {
        let d = store.snapshot.disk
        let cfg = store.style.config(.disk)
        return HStack(spacing: sz(24)) {
            StatsRing(value: d?.usedFraction ?? 0, color: ringColor, lineWidth: sz(8),
                      label: d.map { StatsFormat.percent($0.usedFraction) } ?? "—")
                .frame(width: sz(74), height: sz(74))
            channelBig(d?.readBytesPerSec ?? 0, "Read", cfg.down.color)
            channelBig(d?.writeBytesPerSec ?? 0, "Write", cfg.up.color)
        }
        .frame(maxWidth: .infinity)
    }

    private var bigReadout: some View {
        Text(module.primaryText(store.snapshot, showUnit: true))
            .font(Neon.font(28, weight: .bold, design: .rounded).monospacedDigit())
            .foregroundStyle(ringColor)
            .frame(maxWidth: .infinity)
    }

    /// #3146: the number, and of what it is.
    private var powerPrimary: some View {
        let shown = PowerRows.headline(store.snapshot.power)
        return VStack(spacing: sz(2)) {
            Text(shown.value).font(Neon.font(28, weight: .bold, design: .rounded).monospacedDigit()).foregroundStyle(ringColor)
            if !shown.name.isEmpty { Text(shown.name).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary) }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .help(shown.tip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shown.name.isEmpty ? "Power" : shown.name)
        .accessibilityValue(shown.value)
    }

    // MARK: - Usage history chart (single, or dual up/down for network)

    @ViewBuilder
    private var historySection: some View {
        switch module {
        case .network:
            section("Usage history")
            networkChart
        case .disk:
            section("Activity history")
            diskChart
        case .cpu:
            if let key = module.historyKey {
                section("Usage history")
                areaChart(store.history(key), ringColor, maxV(key)).modifier(whoCaused(key))
                if let c = store.snapshot.cpu, !c.perCore.isEmpty { coreBars(c.perCore) }
            }
        default:
            if let key = module.historyKey {
                section("Usage history")
                areaChart(store.history(key), ringColor, maxV(key)).modifier(whoCaused(key))
            }
        }
    }

    /// #3240: pointing at the chart names the program that was first there.
    private func whoCaused(_ key: String) -> StatsWhoCaused {
        StatsWhoCaused(key: key, count: store.history(key).count, moments: store.snapshot.moments[key] ?? [])
    }

    private func maxV(_ key: String) -> Double {
        key == "power" ? max(store.history(key).max() ?? 1, 0.0001) : 1.0
    }

    private func areaChart(_ values: [Double], _ color: Color, _ maxV: Double,
                           xMax: Int? = nil, lineOnly: Bool = false) -> some View {
        // Hand-drawn in a Canvas, NOT Swift Charts. Swift Charts' first synchronous
        // layout (which `.preferredContentSize` forces on every freshly-built popover
        // hosting controller) cost ~2s per open — the whole popover felt frozen. A
        // Canvas area+line is the same picture for a fraction of the cost and matches
        // the network chart's renderer. X pinned to `upper` so overlaid charts share
        // one time axis; Y normalised 0…1 against maxV (Canvas y grows downward).
        let upper = CGFloat(max((xMax ?? values.count) - 1, 1))
        return Canvas { ctx, size in
            guard values.count > 1 else { return }
            func pt(_ i: Int) -> CGPoint {
                let frac = CGFloat(min(1, max(0, values[i] / maxV)))
                return CGPoint(x: size.width * CGFloat(i) / upper, y: size.height - frac * size.height)
            }
            var line = Path()
            line.move(to: pt(0))
            for i in 1..<values.count { line.addLine(to: pt(i)) }
            if !lineOnly {
                var area = line
                area.addLine(to: CGPoint(x: size.width * CGFloat(values.count - 1) / upper, y: size.height))
                area.addLine(to: CGPoint(x: pt(0).x, y: size.height))
                area.closeSubpath()
                ctx.fill(area, with: .color(color.opacity(0.18)))
            }
            ctx.stroke(line, with: .color(color), lineWidth: 1.5)
        }
        .frame(height: sz(70))
    }

    // Mirrored about the centre line — upload fills upward, download downward — both
    // normalised to the SAME shared peak so KB/s and MB/s heights are comparable.
    // The per-direction peak rates within the visible window label top-left/bottom-left.
    private var networkChart: some View {
        let up = store.history("net.up"), down = store.history("net.down")
        let cfg = store.style.config(.network)
        let upPeak = up.max() ?? 0, downPeak = down.max() ?? 0
        let peak = max(upPeak, downPeak)
        return ZStack(alignment: .leading) {
            MirrorNetChart(up: up, upColor: cfg.up.color,
                           down: down, downColor: cfg.down.color, peak: peak)
                .frame(height: sz(90))
            VStack(alignment: .leading) {
                chartPeakLabel("↑ " + StatsFormat.rateMenu(upPeak))
                Spacer()
                chartPeakLabel("↓ " + StatsFormat.rateMenu(downPeak))
            }
            .padding(sz(4))
        }
        .frame(height: sz(90))
    }

    /// Same mirrored renderer as the network chart: writes fill upward, reads
    /// downward, both against one shared peak.
    private var diskChart: some View {
        let write = store.history("disk.write"), read = store.history("disk.read")
        let cfg = store.style.config(.disk)
        let writePeak = write.max() ?? 0, readPeak = read.max() ?? 0
        return ZStack(alignment: .leading) {
            MirrorNetChart(up: write, upColor: cfg.up.color,
                           down: read, downColor: cfg.down.color,
                           peak: max(writePeak, readPeak))
                .frame(height: sz(90))
            VStack(alignment: .leading) {
                chartPeakLabel("W " + StatsFormat.rateMenu(writePeak))
                Spacer()
                chartPeakLabel("R " + StatsFormat.rateMenu(readPeak))
            }
            .padding(sz(4))
        }
        .frame(height: sz(90))
        .modifier(whoCaused("disk.write"))
    }

    // Peak-rate chip readable over the chart fill.
    private func chartPeakLabel(_ s: String) -> some View {
        Text(s)
            .font(Neon.font(10).monospacedDigit())
            .foregroundStyle(Neon.textPrimary)
            .padding(.horizontal, sz(4)).padding(.vertical, sz(1))
            .background(RoundedRectangle(cornerRadius: sz(3)).fill(.black.opacity(0.45)))
    }

    // MARK: - Per-module detail

    @ViewBuilder
    private var detail: some View {
        switch module {
        case .cpu:    if let c = store.snapshot.cpu { cpuDetail(c) }
        case .memory: if let m = store.snapshot.memory { memDetail(m) }
        case .disk:   if let d = store.snapshot.disk { diskDetail(d) }
        case .network: if let n = store.snapshot.network { netDetail(n) }
        case .gpu:    if let g = store.snapshot.gpu { gpuDetail(g) }
        case .power:  if let p = store.snapshot.power { powerDetail(p) }
        case .sensors: sensorDetail
        case .battery: if let b = store.snapshot.battery { batteryDetail(b) }
        }
    }

    private func cpuDetail(_ c: CPUSample) -> some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            section("Details")
            legend(LoadColor.system, "System", StatsFormat.percent(c.system))
            legend(LoadColor.user, "User", StatsFormat.percent(c.user))
            legend(LoadColor.idle, "Idle", StatsFormat.percent(c.idle))
            if !c.efficiency.isNaN { legend(LoadColor.eff, "Efficiency cores", StatsFormat.percent(c.efficiency)) }
            if !c.performance.isNaN { legend(LoadColor.perf, "Performance cores", StatsFormat.percent(c.performance)) }
            if c.uptimeSeconds > 0 { kv("Uptime", uptimeText(c.uptimeSeconds)) }

            if c.loadAverage.count == 3 {
                section("Average load")
                kv("1 minute", String(format: "%.2f", c.loadAverage[0]))
                kv("5 minutes", String(format: "%.2f", c.loadAverage[1]))
                kv("15 minutes", String(format: "%.2f", c.loadAverage[2]))
            }

            if !c.freqE.isNaN || !c.freqP.isNaN {
                section("Frequency")
                if let all = allCoreFreq(c) { kv("All cores", String(format: "%.0f MHz", all)) }
                if !c.freqE.isNaN { legend(LoadColor.eff, "Efficiency cores", String(format: "%.0f MHz", c.freqE * 1000)) }
                if !c.freqP.isNaN { legend(LoadColor.perf, "Performance cores", String(format: "%.0f MHz", c.freqP * 1000)) }
            }
        }
    }

    /// Core-count-weighted blend of the two cluster frequencies, in MHz.
    private func allCoreFreq(_ c: CPUSample) -> Double? {
        let e = Double(facts.efficiencyCores), p = Double(facts.performanceCores)
        switch (c.freqE.isNaN, c.freqP.isNaN) {
        case (false, false) where e + p > 0: return (c.freqE * e + c.freqP * p) / (e + p) * 1000
        case (false, true): return c.freqE * 1000
        case (true, false): return c.freqP * 1000
        default: return nil
        }
    }

    private func uptimeText(_ s: Int) -> String {
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    private func memDetail(_ m: MemorySample) -> some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            section("Details")
            kv("Used", StatsFormat.bytes(Double(m.used)))
            StackedBar(segments: [(Double(m.app), Neon.blue),
                                  (Double(m.wired), .orange),
                                  (Double(m.compressed), LoadColor.system)],
                       total: Double(m.total))
            legend(Neon.blue, "App", StatsFormat.bytes(Double(m.app)))
            legend(.orange, "Wired", StatsFormat.bytes(Double(m.wired)))
            legend(LoadColor.system, "Compressed", StatsFormat.bytes(Double(m.compressed)))
            legend(LoadColor.idle, "Free", StatsFormat.bytes(Double(m.free)))
            if m.swapTotal > 0 {
                kv("Swap", "\(StatsFormat.bytes(Double(m.swapUsed))) / \(StatsFormat.bytes(Double(m.swapTotal)))")
            } else {
                kv("Swap", StatsFormat.bytes(Double(m.swapUsed)))
            }
        }
    }

    private func netDetail(_ n: NetworkSample) -> some View {
        let cfg = store.style.config(.network)
        let lat = store.snapshot.netLatency
        let link = store.snapshot.netLink
        return VStack(alignment: .leading, spacing: sz(6)) {
            if !store.snapshot.connectivity.isEmpty {
                section("Connectivity history")
                ConnectivityGrid(history: store.snapshot.connectivity, up: cfg.down.color)
            }
            section("Details")
            legend(cfg.up.color, "Total upload", StatsFormat.bytes(Double(n.totalUploaded)))
            legend(cfg.down.color, "Total download", StatsFormat.bytes(Double(n.totalDownloaded)))
            if let lat {
                kvBadge("Internet connection") {
                    StatusBadge(text: lat.reachable ? "UP" : "DOWN",
                                color: lat.reachable ? Color.green : LoadColor.system,
                                symbol: lat.reachable ? "arrow.up" : "arrow.down")
                }
                if !lat.latencyMs.isNaN { kv("Latency", String(format: "%.0f ms", lat.latencyMs)) }
                if !lat.jitterMs.isNaN { kv("Jitter", String(format: "%.0f ms", lat.jitterMs)) }
            }
            if n.interfaceName != nil || n.ssid != nil || link?.macAddress != nil {
                section("Interface")
                kvBadge("Status") {
                    StatusBadge(text: "UP", color: Color.green, symbol: "arrow.up")
                }
                if let i = n.interfaceName {
                    kv("Interface", n.ssid != nil ? "Wi-Fi (\(i))" : i)
                }
                if let mac = link?.macAddress { kv("Physical address", mac) }
                if let s = n.ssid {
                    kv("Network", link?.rssi.map { "\(s) (\($0))" } ?? s)
                }
            }
            if n.ipv4 != nil || link?.publicIP != nil {
                section("Address")
                if let ip = n.ipv4 { kv("Local IP", ip) }
                if let pub = link?.publicIP {
                    kv("Public IP", flag(link?.countryCode).map { "\($0) \(pub)" } ?? pub)
                }
            }
        }
    }

    private func diskDetail(_ d: DiskSample) -> some View {
        let cfg = store.style.config(.disk)
        return VStack(alignment: .leading, spacing: sz(6)) {
            section("Details")
            legend(cfg.down.color, "Read this session", StatsFormat.bytes(Double(d.totalRead)))
            legend(cfg.up.color, "Written this session", StatsFormat.bytes(Double(d.totalWritten)))

            // NVMe SMART — boot disk only, absent on non-NVMe machines.
            if let s = d.smart {
                section("Health")
                StackedBar(segments: [(Double(s.healthPercent),
                                       cfg.rampColor(1 - Double(s.healthPercent) / 100))],
                           total: 100)
                if let warning = SystemHealthText.warning(s) { SystemHealthWarning(text: warning) }
                kv("Drive health", "\(s.healthPercent)%")
                kv("Spare", "\(s.spare)%")
                if let c = s.celsius { kv("Temperature", StatsFormat.tempWhole(c)) }
                kv("Lifetime read", StatsFormat.bytes(Double(s.totalRead)))
                kv("Lifetime written", StatsFormat.bytes(Double(s.totalWritten)))
                kv("Power on", "\(s.powerOnHours) h")
                kv("Power cycles", "\(s.powerCycles)")
                kv("Unsafe shutdowns", "\(s.unsafeShutdowns)")
                kv("Media errors", "\(s.mediaErrors)")
            }

            section("Volumes")
            ForEach(d.volumes, id: \.mountPath) { v in
                VStack(alignment: .leading, spacing: sz(4)) {
                    HStack {
                        Text(v.name).font(Neon.font(.caption, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: sz(8))
                        if v.isRemovable {
                            StatusBadge(text: "Removable", color: Neon.blue, symbol: "eject.fill")
                        } else if !v.isInternal {
                            StatusBadge(text: "External", color: Neon.blue, symbol: "externaldrive.fill")
                        }
                    }
                    StackedBar(segments: [(Double(v.used), cfg.rampColor(v.usedFraction))],
                               total: Double(v.total))
                    kv("\(StatsFormat.bytes(Double(v.used))) of \(StatsFormat.bytes(Double(v.total)))",
                       "\(StatsFormat.bytes(Double(v.free))) free")
                    kv("Format", v.fileSystem)
                    kv("Device", v.bsdName)
                }
                .padding(.bottom, sz(2))
            }
        }
    }

    /// ISO-3166 alpha-2 → regional-indicator flag emoji ("BG" → 🇧🇬). nil if absent/malformed.
    private func flag(_ iso2: String?) -> String? {
        guard let iso2, iso2.count == 2 else { return nil }
        var s = ""
        for u in iso2.uppercased().unicodeScalars {
            guard u.value >= 65, u.value <= 90, let r = Unicode.Scalar(127397 + u.value) else { return nil }
            s.unicodeScalars.append(r)
        }
        return s
    }

    private func gpuDetail(_ g: GPUSample) -> some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            section("Details")
            kv("Model", facts.chipName)
            if g.coreCount > 0 { kv("Cores", "\(g.coreCount)") }
            kv("Utilization", StatsFormat.percent(g.utilization))
            if !g.renderUtil.isNaN { kv("Render utilization", StatsFormat.percent(g.renderUtil)) }
            if !g.tilerUtil.isNaN { kv("Tiler utilization", StatsFormat.percent(g.tilerUtil)) }
            // ANE has no public residency channel; derive a rough utilization from its
            // power draw vs a peak estimate. ponytail: heuristic divisor, tune if it
            // reads wrong on other chips — there's no exact source to compare against.
            if let use = PowerRows.neuralUse(store.snapshot.power) {
                kv("ANE utilization", StatsFormat.percent(use))
            }
            if g.usedMemory > 0 { kv("VRAM in use", StatsFormat.bytes(Double(g.usedMemory))) }
            if !g.fps.isNaN && g.fps > 0 { kv("FPS", String(format: "%.0f", g.fps)) }
        }
    }

    private func powerDetail(_ p: PowerSample) -> some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            section("Details")
            ForEach(PowerRows.details(p), id: \.name) { row in
                kv(row.name, row.value)
                    .contentShape(Rectangle())
                    .help(row.tip)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.name)
                    .accessibilityValue(row.value)
            }
        }
    }

    private var sensorDetail: some View {
        // Named order = the order the sensors resolve in (CPU cores, GPU, memory,
        // misc, aggregates last) — exelban's grouped list. Value order = ours.
        let raw = store.snapshot.temperatures ?? []
        let temps = namedOrder ? raw : raw.sorted { $0.celsius > $1.celsius }
        return VStack(alignment: .leading, spacing: sz(6)) {
            if !fans.isEmpty { fanSection }
            if !temps.isEmpty {
                section("Temperature")
                headlinePicker(temps)
                orderPicker
                // offset id, not name: duplicate sensor names (e.g. several "PMU tdie") are common.
                let rows = ForEach(Array(temps.enumerated()), id: \.offset) { _, t in kv(t.name, StatsFormat.tempWhole(t.celsius)) }
                if temps.count > 8 {
                    ScrollView { VStack(spacing: sz(6)) { rows } }.frame(maxHeight: sz(180))
                } else {
                    rows
                }
            }
            let vi = store.snapshot.powerSensors ?? []
            let volts = vi.filter { $0.unit == .volt }
            let amps = vi.filter { $0.unit == .amp }
            if !volts.isEmpty {
                section("Voltage")
                ForEach(Array(volts.enumerated()), id: \.offset) { _, v in kv(v.name, StatsFormat.volts(v.value)) }
            }
            if !amps.isEmpty {
                section("Current")
                ForEach(Array(amps.enumerated()), id: \.offset) { _, a in kv(a.name, StatsFormat.amps(a.value)) }
            }
        }
    }

    // MARK: - Fans (readout + ONE synced Automatic/Manual control, like exelban/Stats)

    // Fans are governed together, not individually: one Automatic|Manual segmented
    // control plus min/max quick buttons drive every fan off a single 0…1 fraction
    // (each fan mapped into its own min…max range). Matches Stats' "sync" behaviour
    // and keeps the popover compact. The write path is still per-fan under the hood.

    private var fansAdjustable: [FanReading] { fans.filter { $0.max > $0.min } }

    @ViewBuilder
    private var fanSection: some View {
        section("Fans")
        ForEach(fans) { fan in fanReadout(fan) }

        let adj = fansAdjustable
        if !adj.isEmpty {
            let manual = fanManual && !fanTargets.isEmpty
            // Auto|Manual on its own line; the two quick buttons (min / max) sit to the
            // right and only act once manual is engaged.
            HStack(spacing: sz(6)) {
                // Segment tracks INTENT, not just the committed state: the moment Manual
                // is clicked it stays selected through confirm → enabling → success. Else
                // the bound value never left 0 during the multi-second engage and the
                // segment snapped straight back to Automatic ("resets instantly"). Locked
                // while a write is in flight so it can't be toggled mid-unlock.
                Picker("", selection: Binding(
                    get: { (manual || pendingManual || fanBusy) ? 1 : 0 },
                    set: { sel in sel == 1 ? selectManualAll() : selectAutoAll() })) {
                        Text("Automatic").tag(0)
                        Text("Manual").tag(1)
                    }
                    .labelsHidden().pickerStyle(.segmented).controlSize(.large)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(fanBusy)
                Button { applyFraction(0) } label: { Image(systemName: "minus.circle").font(Neon.font(18)) }
                    .buttonStyle(.plain).foregroundStyle(manual ? Neon.textPrimary : Neon.textSecondary.opacity(0.4))
                    .disabled(!manual).help("Quietest (minimum RPM)")
                Button { applyFraction(1) } label: { Image(systemName: "snowflake").font(Neon.font(18)) }
                    .buttonStyle(.plain).foregroundStyle(manual ? Neon.blueBright : Neon.textSecondary.opacity(0.4))
                    .disabled(!manual).help("Full speed (maximum RPM)")
            }
            .frame(maxWidth: .infinity)
            if manual {
                Slider(value: Binding(get: { fanFraction }, set: { applyFraction($0) }), in: 0...1,
                       onEditingChanged: { dragging in
                           fanOwner.isDragging = dragging
                           FanControlHelper.userAdjusting = dragging
                       })
                    .controlSize(.mini)
                fanTicks
                HStack {
                    Text(StatsFormat.percent(fanFraction))
                        .font(Neon.font(10).monospacedDigit()).foregroundStyle(Neon.textSecondary)
                    Spacer()
                    Text("all fans").font(Neon.font(10)).foregroundStyle(Neon.textSecondary)
                }
            }
        }

        if pendingManual && !fanBusy {
            Text("Manual fan control writes speeds to hardware as root. Too low can "
                 + "overheat. Fans reset to automatic on sleep, quit, or disable.")
                .font(Neon.font(10)).foregroundStyle(Neon.textSecondary).padding(.top, sz(2))
            HStack {
                Button("Cancel") { pendingManual = false }
                    .buttonStyle(.plain).foregroundStyle(Neon.textSecondary)
                Spacer()
                Button("Enable manual") { confirmManualAll() }
                    .foregroundStyle(.red)
            }
            .font(Neon.font(.caption, weight: .semibold))
        }

        // Progress is its own block (NOT gated on pendingManual): confirmManualAll clears
        // pendingManual on click, and unlocking the SMC fan controller takes up to ~15s
        // (Ftst → thermalmonitord yield → spaced mode-key retries). Show a live spinner so
        // the click is never a dead button.
        if fanBusy {
            HStack(spacing: sz(6)) {
                ProgressView().controlSize(.small)
                Text("Enabling manual control…")
                    .font(Neon.font(.caption, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            }
            .padding(.top, sz(2))
            Text("Unlocking the fan controller can take up to ~15 seconds.")
                .font(Neon.font(10)).foregroundStyle(Neon.textSecondary)
        }

        if let err = fanError {
            Text(err).font(Neon.font(10)).foregroundStyle(.red).padding(.top, sz(2))
        } else if fanManual, !fanBusy, let wait = FanReclaimRecovery.pendingText(
            manualIntent: Preferences.fanManualEnabled, readings: fans, targets: fanTargets,
            tooHot: FanControlHelper.pendingTooHot) {
            // #737: a preset the overheat latch refused; recovery applies it, no click needed.
            Text(wait).font(Neon.font(10)).foregroundStyle(Neon.textSecondary).padding(.top, sz(2))
        }
    }

    /// Thin bars under the fan slider at every 5 % (taller at 10 %), each a click
    /// target that jumps all fans to that speed. Placed by the mini knob's radius
    /// so they line up with the knob's travel rather than the track ends.
    private var fanTicks: some View {
        let inset: CGFloat = 5.5   // mini slider knob radius
        return GeometryReader { g in
            let cell = (g.size.width - 2 * inset) / 20
            ForEach(0...20, id: \.self) { i in
                let major = i % 2 == 0
                Rectangle()
                    .fill(Neon.textSecondary.opacity(major ? 0.7 : 0.35))
                    .frame(width: 1, height: major ? 6 : 3)
                    .frame(width: cell, height: 10, alignment: .top)
                    .contentShape(Rectangle())
                    .position(x: inset + CGFloat(i) * cell, y: 5)
                    .onTapGesture { applyFraction(Double(i) / 20) }
                    .help("\(i * 5)%")
            }
        }
        .frame(height: 10)
    }

    /// Live per-fan bar — ALWAYS the real measured RPM (`F{i}Ac`), never the slider
    /// target. The bar/percent must reflect what the hardware is actually doing so a
    /// fan that isn't responding to a manual write reads honestly (stays put) instead
    /// of optimistically tracking the drag. RPM number shown so it's unambiguous.
    private func fanReadout(_ fan: FanReading) -> some View {
        // Normalize into the fan's operating range (min…max), same basis as the slider
        // fraction (line ~641) and exelban/Stats — else readout % and slider % disagree.
        let pct = fan.max > fan.min ? Swift.min(1, Swift.max(0, ((fan.current ?? 0) - fan.min) / (fan.max - fan.min))) : 0
        let target = (fanManual ? fanTargets[fan.id] : nil)
        return HStack(spacing: sz(8)) {
            Text("Fan \(fan.id + 1)").font(Neon.font(.caption, weight: .bold))
            FanBar(fraction: pct)
            // Show the manual target alongside actual so a non-responding fan is obvious
            // (e.g. "1200 → 3000 rpm" while the bar sits at 1200).
            Text(Self.fanReadoutText(current: fan.current, target: target))
                .font(Neon.font(10).monospacedDigit()).foregroundStyle(Neon.textSecondary)
            Text(Self.fanPercentText(current: fan.current, fraction: pct))
                .font(Neon.font(.caption, weight: .semibold).monospacedDigit())
        }
    }

    /// #1223 (F1215-a): the readout's rpm text. Int() only on a value checked here (a NaN, an infinity or
    /// 1e300 traps it); anything else reads "no reading" (current) or is left out (target).
    nonisolated static func fanReadoutText(current: Double?, target: Double?) -> String {
        let now = rpmText(current)
        guard let to = rpmText(target) else { return now.map { "\($0) rpm" } ?? "no reading" }
        return "\(now ?? "no reading") → \(to) rpm"
    }

    nonisolated private static func rpmText(_ v: Double?) -> String? {
        guard let v, v.isFinite, v >= 0, v < 20_000 else { return nil }
        return String(Int(v))
    }

    /// N1223-b: the percent beside the readout: a dash for a fan with no reading (its bar sits at 0), not "0%".
    nonisolated static func fanPercentText(current: Double?, fraction: Double) -> String {
        rpmText(current) == nil ? "—" : StatsFormat.percent(fraction)
    }

    /// Shared 0…1 fraction across all adjustable fans (mean of each fan's position in
    /// its own range). Drives the sync slider and the percent readout.
    private var fanFraction: Double {
        let fs = fansAdjustable.compactMap { f -> Double? in
            guard let t = fanTargets[f.id] else { return nil }
            return (t - f.min) / (f.max - f.min)
        }
        guard !fs.isEmpty else { return 0 }
        return Swift.min(1, Swift.max(0, fs.reduce(0, +) / Double(fs.count)))   // #1223: percent() does Int()
    }

    private func selectManualAll() {
        if fanManual { applyFraction(fanFraction) }            // already engaged
        else if Preferences.fanManualConsent { confirmManualAll() }  // acknowledged before → straight to engage
        else { pendingManual = true }                          // first time → inline confirm
    }

    /// Turn manual on (post-confirmation): seed every fan at its current RPM, then
    /// AWAIT the daemon. Only flip the UI to "manual" if the privileged write actually
    /// engaged — otherwise the popover lied (helper not installed/approved). The first
    /// `setManual` is what triggers helper registration + the macOS approval prompt.
    /// Run an engage with a hard wall-clock ceiling. If it exceeds `seconds` (e.g. a
    /// wedged SMAppService registration), return `.unavailable` so the UI resolves. The
    /// orphaned op can't be cancelled and may still engage later (the helper pins the fan
    /// and the reclaim timer re-arms) behind a card that says it failed — so a late
    /// `.engaged` is released (#255), unless a newer engage is still in flight (it shares the
    /// registration and owns the fans). A newer engage that already failed owns nothing (#263); one
    /// that fails later releases through `firstEngageLanded`. R1215-1: with manual on too, as a reset
    /// without teardown (`sleepSafeRelease`): the ceiling may have won before the pin was even sent,
    /// so firstEngageLanded's reset went out ahead of it; the recovery re-applies the saved targets.
    /// `release` is the test seam.
    @MainActor static func withFanTimeout(_ seconds: Double, _ op: @escaping @Sendable () async -> FanManualReply,
                                          release: @escaping @MainActor @Sendable () async -> Void = { await FanControlHelper.sleepSafeRelease() }) async -> FanManualReply {
        Self.engageGeneration += 1
        let gen = Self.engageGeneration
        let reply = await Self.raceFanTimeout(seconds, op) { @MainActor in
            guard Self.shouldReleaseLateEngage(generation: gen, current: Self.engageGeneration,
                                               lastFailed: Self.failedEngageGeneration) else { return }
            await release()
        }
        if reply != .engaged { Self.failedEngageGeneration = gen }
        return reply
    }

    @MainActor private static var engageGeneration = 0
    @MainActor private static var failedEngageGeneration = 0

    /// Release unless a newer engage is still in flight (R1215-1: manual on no longer holds it).
    nonisolated static func shouldReleaseLateEngage(generation: Int, current: Int, lastFailed: Int) -> Bool {
        generation == current || lastFailed == current
    }

    /// Not a task group: a group awaits every child before returning, so a non-cancellable
    /// hung op() would hold the ceiling hostage (#249). Unstructured tasks race to resume
    /// one continuation; the loser's resume is dropped, the sleep is cancelled, op() is
    /// left to finish on its own; if it engages after the ceiling won, `lateEngaged` runs.
    nonisolated static func raceFanTimeout(_ seconds: Double, _ op: @escaping @Sendable () async -> FanManualReply,
                                           lateEngaged: @escaping @Sendable () async -> Void = {}) async -> FanManualReply {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        var timer: Task<Void, Never>?
        let result = await withCheckedContinuation { (cont: CheckedContinuation<FanManualReply, Never>) in
            let finish: @Sendable (FanManualReply) -> Bool = { reply in
                guard resumed.withLock({ let first = !$0; $0 = true; return first }) else { return false }
                cont.resume(returning: reply)
                return true
            }
            Task {   // deliberately never cancelled or awaited: see above
                let reply = await op()
                if !finish(reply), reply == .engaged { await lateEngaged() }
            }
            timer = Task { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); _ = finish(.unavailable) }
        }
        timer?.cancel()
        return result
    }

    private func confirmManualAll() {
        pendingManual = false
        Preferences.fanManualConsent = true   // remember the acknowledgement; don't re-prompt on re-engage
        guard let targets = Self.manualSeed(saved: Preferences.fanTargets, fans: fansAdjustable) else {
            // #1223: nothing pinned; with manual on, Automatic (R1223-1) so the text stays true.
            fanError = Self.unreadFanText
            Self.refuseUnreadInline { selectAutoAll() }   // R1230-1, as refuseUnreadFans
            return
        }
        fanError = nil
        fanBusy = true
        let automatic = FanControlHelper.automaticGeneration   // entry 982: which drop the status line names
        Task {
            guard !targets.isEmpty else { fanBusy = false; return }
            // Engage ONE fan first. This is what registers/approves the helper and runs
            // the daemon's full AS unlock (Ftst + 3s thermalmonitord yield + spaced mode-
            // key retries) — far slower than a steady commit, so give it a ceiling that
            // clears the daemon's worst case instead of timing out mid-dance and lying.
            // If it fails, the helper isn't available — bail now rather than repeat the
            // same long wait per fan. On success the connection + unlock are live, so the
            // remaining fans commit instantly at the default ceiling.
            // Overall wall-clock watchdog. setManual's own ceiling only bounds the XPC
            // call; the registration/approval step before it (SMAppService smd IPC,
            // plus a drift re-register after a Sparkle update) is unbounded and can
            // hang there — which is exactly a stuck "Enabling…" with no daemon log,
            // since the call never reaches the daemon. Race the whole engage so the
            // button always resolves and surfaces the actionable error.
            // A live helper replying false is its overheat latch (#209: the settle window, or a
            // pin below macOS's speed, #586), not a missing helper.
            // popupEngage captures the generation and the sleeping flag at the click: a sleep
            // anywhere after it, or a click while asleep, leaves the pref unsaved (#345, #390).
            let (saved, reply) = await Self.engageManual(targets)
            fanBusy = false
            guard saved else {
                fanError = Self.unsavedClickText(reply, automaticChosen: automatic != FanControlHelper.automaticGeneration)
                return
            }
            fanManual = true
            fanTargets = targets
            fanOwner = FanTargetOwner()
            refreshFans()   // the pending line reads the fans: no stale pre-engage frame
        }
    }

    /// Entry 982 (QA #91): the status line of a Manual click that saved nothing. A failed engage names its reply; a click
    /// dropped with its fans engaged (a sleep since the click, or Automatic chosen on the phone meanwhile; popupEngage
    /// handed the pins back) says why, where it used to leave the line empty.
    static func unsavedClickText(_ reply: FanManualReply, automaticChosen: Bool) -> String {
        if let text = reply.errorText { return text }
        return automaticChosen ? droppedForAutomaticText : droppedForSleepText
    }

    nonisolated static let droppedForSleepText =
        "The Mac went to sleep while manual control was turning on, so macOS keeps running the fans. Try again."
    nonisolated static let droppedForAutomaticText =
        "Automatic was chosen while manual control was turning on, so macOS keeps running the fans."

    /// Hand every fan back to the OS. Default: full reset + tear the daemon
    /// connection down. With the fast-re-engage pref: per-fan auto that keeps the
    /// controller unlock AND the connection alive, so flipping back to Manual is
    /// near-instant (the daemon supervises the held unlock like a pin).
    private func selectAutoAll() {
        fanManual = false
        fanTargets = [:]
        fanOwner = FanTargetOwner()
        Self.selectAuto(fanIDs: fansAdjustable.map(\.id))
    }

    /// The popup's Automatic without the view state, shared with the phone's "Fans: Auto"
    /// (#724): manual intent off, saved targets cleared, then every fan back to macOS. The
    /// Task is the helper half; the popup leaves it running, the phone awaits it. The phone
    /// passes `presentModal: false` (#728): no approval modal on an unattended Mac.
    @discardableResult
    @MainActor static func selectAuto(fanIDs ids: [Int], presentModal: Bool = true) -> Task<Void, Never> {
        FanControlHelper.automaticGeneration &+= 1   // R1223-a: an engage in flight on either surface saves nothing
        FanControlHelper.clearTripHold()   // entry 981: Automatic ends the post-trip hold
        Preferences.fanManualEnabled = false
        Preferences.fanTargets = [:]
        FanControlHelper.userAdjusting = false
        if Preferences.fanHoldUnlock {
            return Task { for i in ids { _ = await FanControlHelper.setAuto(i, presentModal: presentModal) } }
        }
        return Task { await FanControlHelper.resetAll(teardown: true) }
    }

    /// The popup's Manual engage, from the targets to the saved pref, shared with the phone's
    /// "Fans: Manual" (#724) so both get the same lifecycle: popupEngage's sleep/generation
    /// checks, the 45 s ceiling and its late release, the recovery lifecycle setManualReply arms.
    /// `firstReply`/`engage` are the test seams (the first fan's engage and every other fan's).
    @MainActor static func engageManual(
        _ targets: [Int: Double],
        firstReply: @escaping @Sendable (Int, Double) async -> FanManualReply = {
            await FanControlHelper.setManualReply($0, rpm: $1, timeout: FanControlHelper.firstEngageTimeout) },
        engage: (Int, Double) async -> FanManualReply = {   // entry 982: a hung registration ends at the ceiling
            await FanControlHelper.setManualReply($0, rpm: $1, registrationCeiling: FanControlHelper.laterEngageCeiling) }
    ) async -> (saved: Bool, reply: FanManualReply) {
        guard let first = FanControlHelper.engageOrder(targets).first else { return (false, .unavailable) }
        return await FanControlHelper.popupEngage(targets, first: first.key, engageFirst: {
            await Self.withFanTimeout(45) { await firstReply(first.key, first.value) }
        }, engage: engage)
    }

    /// Map a single 0…1 fraction onto every fan's own range and commit them together.
    /// Only the in-memory @State updates per drag frame; the defaults persist rides
    /// the debounced commit (writing defaults per frame churned disk for no reader).
    private func applyFraction(_ frac: Double) {
        let f = Swift.min(1, Swift.max(0, frac))
        var t = fanTargets
        for fan in fansAdjustable { t[fan.id] = fan.min + f * (fan.max - fan.min) }
        fanOwner.userSet(t, store: Preferences.fanTargets)
        fanTargets = t
        commitAll(t)
    }

    /// A slider commit's outcome by `FanCommit`'s one rule (#1033): landed, or every fan handed to
    /// macOS by savePreset with `targets` (the latch, #737) or `previous` (no reply, write failure) as
    /// the pending preset, or released when Automatic turned manual off meanwhile. Returns the targets
    /// the slider shows now (nil = leave it) and the status line. Runs on main; `reset` (savePreset's
    /// handback) and `release` run in main-actor Tasks.
    @MainActor static func settleCommit(_ replies: [FanManualReply], _ targets: [Int: Double], previous: [Int: Double],
                                        reset: @escaping @MainActor () async -> Void = { _ = await FanControlHelper.resetAll() },
                                        release: @escaping @MainActor () async -> Void = { await FanControlHelper.sleepSafeRelease() })
        -> (shown: [Int: Double]?, error: String?) {
        switch FanCommit.decide(replies, fans: targets.count, manualEnabled: Preferences.fanManualEnabled) {
        case .landed:
            FanControlHelper.presetPending = false
            return (targets, nil)
        case .keepNew:
            FanControlHelper.savePreset(targets, reset: reset)
            return (targets, nil)   // the pending line says it
        case .keepPrevious(let reply):
            FanControlHelper.savePreset(previous, reset: reset)
            return (previous, reply.errorText)
        case .release:
            Task { await release() }
            return (nil, nil)
        }
    }

    /// The slider burst (#926: stops at the first fan that does not engage), up to settleCommit. F1230-a:
    /// `automatic` is captured at the commit. Automatic chosen since, on either surface, sends no further pin
    /// and hands back what landed (lateEngageLanded: held only while a newer engage is in flight, which owns
    /// the fans, #282), here, before the caller's view guard that an Automatic moves; nil = nothing to settle.
    /// `engage` is the test seam; its wrapper runs on main inside engageAll.
    @MainActor static func commitBurst(_ targets: [Int: Double], since automatic: Int,
                                       engage: (Int, Double) async -> FanManualReply = {
                                           await FanControlHelper.setManualReply($0, rpm: $1) }) async -> [FanManualReply]? {
        let replies = await FanControlHelper.engageAll(targets) { i, rpm in
            guard automatic == FanControlHelper.automaticGeneration else { return .unavailable }   // stops the loop
            return await engage(i, rpm)
        }
        guard automatic == FanControlHelper.automaticGeneration else {
            FanControlHelper.lateEngageLanded(true)
            return nil
        }
        return replies
    }

    /// The Manual click's seed: every adjustable fan at its current speed in its range, over the saved
    /// targets. #1223: nil when any fan has no usable reading - the whole click is refused, never a split
    /// with that fan on macOS and the others pinned (#1033's rule).
    nonisolated static func manualSeed(saved: [Int: Double], fans: [FanReading]) -> [Int: Double]? {
        var t = saved
        for f in fans {
            guard let v = f.current else { return nil }
            t[f.id] = Swift.min(Swift.max(v, f.min), f.max)
        }
        return t
    }

    /// #1223: the refusal of a Manual request (the popup's click, the phone's "Fans: Manual") when a fan has
    /// no usable reading. Pins nothing. With manual already on it ends in Automatic by the Automatic path
    /// (`selectAuto`: manual off saved, every fan handed back, awaited), so "macOS keeps running the fans"
    /// stays true (R1223-1: a reset alone was re-pinned by the reclaim recovery a tick later). With manual
    /// off nothing is called or saved, but the Automatic counter moves (R1230-1): an engage in flight on the other
    /// surface then saves nothing and hands its pins back, so the text stays true. The popup does the same inline.
    nonisolated static let unreadFanText = "Couldn’t read a fan’s speed, so macOS keeps running the fans. Try again."

    @MainActor static func refuseUnreadFans(fanIDs: [Int], presentModal: Bool = true) async -> String {
        if Preferences.fanManualEnabled { await selectAuto(fanIDs: fanIDs, presentModal: presentModal).value }
        else { FanControlHelper.automaticGeneration &+= 1 }   // R1230-1: an engage in flight elsewhere saves nothing
        return unreadFanText
    }

    /// R1233-1: the save of commitAll's work item, on main. Returns the targets saved before it (the last ASKED
    /// targets, not the last landed, R1215-2). An Automatic since the commit (`automatic`, captured there) saves
    /// nothing: manual is off, and commitBurst sends no pin.
    @MainActor static func saveCommit(_ targets: [Int: Double], since automatic: Int) -> [Int: Double] {
        let previous = Preferences.fanTargets
        if automatic == FanControlHelper.automaticGeneration { Preferences.fanTargets = targets }
        return previous
    }

    /// R1233-2: the popup's inline unread-fan refusal (confirmManualAll), as refuseUnreadFans: with manual on it
    /// ends in Automatic (the view's `selectAutoAll`); with manual off only the Automatic counter moves (R1230-1).
    @MainActor static func refuseUnreadInline(manualEnabled: Bool = Preferences.fanManualEnabled, selectAutoAll: () -> Void) {
        if manualEnabled { selectAutoAll() } else { FanControlHelper.automaticGeneration &+= 1 }
    }

    /// Debounce BOTH the slow root SMC writes and the UserDefaults persist: a slider
    /// drag emits a value per frame, and neither the daemon nor defaults should see
    /// that stream — one burst on settle sets all fans and persists the final targets.
    private func commitAll(_ targets: [Int: Double]) {
        fanCommitWork?.cancel()
        FanControlHelper.userAdjusting = true
        let automatic = FanControlHelper.automaticGeneration   // F1230-a: at the commit, before the burst's first pin
        let work = DispatchWorkItem {
            let previous = MainActor.assumeIsolated { Self.saveCommit(targets, since: automatic) }   // run on the main queue
            // The gesture is settled (0.4 s since the last frame); let reclaim
            // recovery arm again. A still-live drag re-raises it on its next frame.
            Task { @MainActor in FanControlHelper.userAdjusting = false }
            Task { @MainActor in
                // #926: stops at the first fan that does not engage.
                // F1230-a: nil = an Automatic since the commit; commitBurst handed back what landed.
                guard let replies = await Self.commitBurst(targets, since: automatic) else { return }
                // A newer drag/commit owns the slider (and the status line) now; its own outcome decides.
                guard fanTargets == targets, !fanOwner.isDragging else { return }
                let (shown, error) = Self.settleCommit(replies, targets, previous: previous)
                fanError = error
                guard let shown, shown != targets else { return }
                fanTargets = shown
                fanOwner = FanTargetOwner()
            }
        }
        fanCommitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func batteryDetail(_ b: BatterySample) -> some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            section("Details")
            kv("Source", b.isPluggedIn ? "AC Power" : "Battery")
            if b.isCharging {
                kv("Time to charge", b.timeToFull > 0 ? timeText(b.timeToFull) : "Calculating…")
            } else if b.isPluggedIn {
                kv("Time to charge", "Fully charged")
            } else if b.timeToEmpty > 0 {
                kv("Time remaining", timeText(b.timeToEmpty))
            }
            kv("Power", StatsFormat.watts(abs(b.powerWatts)))
            if !b.amperage.isNaN { kv("Current", String(format: "%.0f mA", abs(b.amperage) * 1000)) }
            if !b.voltage.isNaN { kv("Voltage", String(format: "%.2f V", b.voltage)) }

            section("Battery")
            if b.maxCapacity > 0 {
                HStack {
                    Text("Max capacity").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    Spacer()
                    Text("Designed capacity").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                }
                StackedBar(segments: [(b.health.isNaN ? 1 : b.health, .green)], total: 1)
            }
            if !b.health.isNaN { kv("Health", StatsFormat.percent(b.health)) }
            kv("Cycles", "\(b.cycleCount)")
            if !b.temperature.isNaN { kv("Temperature", StatsFormat.tempWhole(b.temperature)) }

            section("Power adapter")
            HStack {
                Text("Is charging").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                Spacer()
                StatusBadge(text: b.isCharging ? "Yes" : "No",
                            color: b.isCharging ? .green : LoadColor.system, symbol: nil)
            }
            if b.adapterWatts > 0 { kv("Power", StatsFormat.watts(b.adapterWatts)) }
        }
    }

    private func batteryState(_ b: BatterySample) -> String {
        b.isCharging ? "Charging" : (b.isPluggedIn ? "Plugged in" : "On battery")
    }

    private func timeText(_ minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes) min"
    }

    // MARK: - Per-core histogram (clustered colours: E teal, P purple)

    private func coreBars(_ cores: [Double]) -> some View {
        let eCount = facts.efficiencyCores
        return HStack(alignment: .bottom, spacing: sz(2)) {
            ForEach(cores.indices, id: \.self) { i in
                let v = max(0, min(1, cores[i]))
                // ponytail: host_processor_info lists E-cluster cores first on Apple
                // Silicon, so the first eCount indices are efficiency cores.
                let color = (eCount > 0 && i < eCount) ? LoadColor.eff : LoadColor.perf
                RoundedRectangle(cornerRadius: sz(2))
                    .fill(color.opacity(0.35 + 0.65 * v))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(sz(3), sz(30) * CGFloat(v)))
            }
        }
        .frame(height: sz(30), alignment: .bottom)
    }

    // MARK: - Top processes (CPU / RAM / GPU / battery), with real app icons

    private var topProcesses: some View {
        // Battery ranks by ENERGY: watts where macOS tells them (#3240), else the relative score Activity Monitor
        // shows in its "Energy" tab. The others keep their own axes.
        let all: [ProcInfo]? = switch module {
        case .memory: store.snapshot.topByMemory
        case .battery: store.snapshot.topByPower
        case .gpu: store.snapshot.topByGPU?.value
        default: store.snapshot.topByCPU
        }
        let procs = all.map { pinnedRows($0, \.pid) }
        let column = StatsRowWords.column(module, inWatts: procs?.first?.watts != nil)
        return VStack(alignment: .leading, spacing: sz(5)) {
            section("Top processes")
            HStack {
                Text("Process").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                Spacer()
                Text(column.name).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).help(column.tip)
            }
            if let procs, !procs.isEmpty {
                ForEach(procs, id: \.pid) { p in
                    procRow(p, StatsRowWords.value(p, module), order: procs.map(\.pid))
                }
            } else {
                Text(StatsRowWords.empty(module, store.snapshot)).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func procRow(_ p: ProcInfo, _ value: String, order: [Int32]) -> some View {
        killableRow(PickedProcess(pid: p.pid, name: p.name, identity: p.identity), order: order) {
            HStack(spacing: sz(7)) {
                ProcessIcon(pid: p.pid)
                Text(p.name).font(Neon.font(.caption)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                Spacer(minLength: sz(8))
                Text(value).font(Neon.font(.caption, weight: .semibold).monospacedDigit())
            }
            .help(StatsRowWords.tip(p, module))
        }
    }

    /// Per-process network throughput (NetProcessReader): name + down/up rate columns,
    /// each column headed by its colour dot. exelban's network "Top processes".
    private var networkProcesses: some View {
        let procs = store.snapshot.topByNetwork.map { pinnedRows($0, \.pid) }
        let cfg = store.style.config(.network)
        return VStack(alignment: .leading, spacing: sz(5)) {
            section("Top processes")
            HStack(spacing: sz(8)) {
                Text("Process").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                Spacer(minLength: sz(8))
                Circle().fill(cfg.down.color).frame(width: sz(7), height: sz(7))
                Text("Download").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    .frame(width: sz(64), alignment: .trailing)
                Circle().fill(cfg.up.color).frame(width: sz(7), height: sz(7))
                Text("Upload").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    .frame(width: sz(64), alignment: .trailing)
            }
            if let procs, !procs.isEmpty {
                ForEach(procs, id: \.pid) { p in
                    ioProcRow(PickedProcess(pid: p.pid, name: p.name, identity: p.identity),
                              in: p.downBytesPerSec, out: p.upBytesPerSec,
                              order: procs.map(\.pid))
                }
                if let words = StatsRowWords.others(store.snapshot.networkOthers) {
                    Text(words).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).lineLimit(1)
                        .help("Your own programs are read at each update. The programs of macOS and of other users take longer to read, so they are read again only every few seconds.")
                }
            } else {
                Text(StatsRowWords.noNetwork(store.snapshot.networkOthers)).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
        }
    }

    /// Two-rate process row (in/out columns) shared by the network and disk tables.
    private func ioProcRow(_ row: PickedProcess, in inRate: Double, out outRate: Double,
                           order: [Int32]) -> some View {
        killableRow(row, order: order) {
            HStack(spacing: sz(7)) {
                ProcessIcon(pid: row.pid)
                Text(row.name).font(Neon.font(.caption)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                Spacer(minLength: sz(8))
                Text(StatsFormat.rateMenu(inRate))
                    .font(Neon.font(.caption, weight: .semibold).monospacedDigit())
                    .frame(width: sz(71), alignment: .trailing)
                Text(StatsFormat.rateMenu(outRate))
                    .font(Neon.font(.caption, weight: .semibold).monospacedDigit())
                    .frame(width: sz(71), alignment: .trailing)
            }
        }
    }

    /// Per-process disk I/O (libproc `ri_diskio_*`): name + read/write rate columns.
    /// Unprivileged libproc can't read root-owned daemons, so this table is the user's
    /// own processes — the ones a "why is my disk thrashing" question is usually about.
    private var diskProcesses: some View {
        let procs = store.snapshot.topByDisk.map { pinnedRows($0, \.pid) }
        let cfg = store.style.config(.disk)
        return VStack(alignment: .leading, spacing: sz(5)) {
            section("Top processes")
            HStack(spacing: sz(8)) {
                Text("Process").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                Spacer(minLength: sz(8))
                Circle().fill(cfg.down.color).frame(width: sz(7), height: sz(7))
                Text("Read").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    .frame(width: sz(64), alignment: .trailing)
                Circle().fill(cfg.up.color).frame(width: sz(7), height: sz(7))
                Text("Write").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    .frame(width: sz(64), alignment: .trailing)
            }
            if let procs, !procs.isEmpty {
                ForEach(procs, id: \.pid) { ioProcRow(PickedProcess(pid: $0.pid, name: $0.name, identity: $0.identity),
                                                      in: $0.diskRead, out: $0.diskWrite,
                                                      order: procs.map(\.pid)) }
            } else {
                // nil = the first sample hasn't landed; empty = sampled, disk is idle.
                Text(procs == nil ? "Sampling…" : "No disk activity")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
        }
    }

    // MARK: - Shared rows

    /// Centred section header — a small-caps title flanked by hairline rules,
    /// matching exelban's divider style.
    private func section(_ t: String) -> some View {
        HStack(spacing: sz(8)) {
            rule
            Text(t.uppercased())
                .font(Neon.font(10, weight: .semibold)).tracking(sz(0.6))
                .foregroundStyle(Neon.textSecondary).fixedSize()
            rule
        }
        .padding(.top, sz(2))
    }

    private var rule: some View {
        Rectangle().fill(Neon.textSecondary.opacity(0.22)).frame(height: 1)
    }

    /// A detail row prefixed with a colour dot — exelban's legend style.
    private func legend(_ color: Color, _ k: String, _ v: String) -> some View {
        HStack(spacing: sz(7)) {
            Circle().fill(color).frame(width: sz(8), height: sz(8))
            Text(k).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).lineLimit(1)
            Spacer(minLength: sz(8))
            Text(v).font(Neon.font(.caption, weight: .semibold).monospacedDigit())
        }
    }

    /// Lets the user pin which sensor drives the headline (menu bar + big readout),
    /// exelban-style. "Auto" picks the hottest live sensor (skipping the static
    /// calibration reference that otherwise pegs the value). A pinned sensor that
    /// later disappears falls back to Auto automatically (headlineTemperature returns
    /// the auto value when the name isn't found).
    private func headlinePicker(_ temps: [TempSensor]) -> some View {
        HStack {
            Text("Headline").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            Spacer(minLength: sz(8))
            StatsChoiceMenu(id: StatsChoiceMenu.headlineID, choices: Self.headlineChoices(temps, headlineSensor)) { sel in
                let v = sel.isEmpty ? nil : sel
                headlineSensor = v
                Preferences.sensorsHeadlineSensor = v
            }
        }
    }

    /// #1540: the Headline menu's snapshot: "" is Auto.
    static func headlineChoices(_ temps: [TempSensor], _ pinned: String?) -> StatsChoiceMenu.Choices {
        .init(options: [.init(title: "Auto (hottest)", tag: "")] + temps.map { .init(title: $0.name, tag: $0.name) },
              selected: pinned ?? "", label: pinned ?? "Auto (hottest)")
    }

    /// Temperature list order: hottest-first (ours) or the named resolve order
    /// (CPU cores, GPU, memory, misc — exelban's grouped list, aggregates last).
    private var orderPicker: some View {
        HStack {
            Text("Order").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            Spacer(minLength: sz(8))
            StatsChoiceMenu(id: StatsChoiceMenu.orderID, choices: Self.orderChoices(namedOrder)) { sel in
                namedOrder = sel == "name"
                Preferences.sensorsNamedOrder = namedOrder
            }
        }
    }

    /// #1540: the Order menu's snapshot.
    static func orderChoices(_ named: Bool) -> StatsChoiceMenu.Choices {
        .init(options: [.init(title: "Hottest first", tag: "hottest"), .init(title: "By name", tag: "name")],
              selected: named ? "name" : "hottest", label: named ? "By name" : "Hottest first")
    }

    private func kv(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).lineLimit(1)
            Spacer(minLength: sz(8))
            Text(v).font(Neon.font(.caption, weight: .semibold).monospacedDigit())
        }
    }

    /// kv whose trailing value is a view (a status badge), not text.
    private func kvBadge<V: View>(_ k: String, @ViewBuilder _ trailing: () -> V) -> some View {
        HStack {
            Text(k).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).lineLimit(1)
            Spacer(minLength: sz(8))
            trailing()
        }
    }
}

/// #3146: what the popup of Power says, in the words of System Information. What the Mac does not tell has no row.
enum PowerRows {
    struct Row: Equatable { let name: String, value: String, tip: String }

    /// Rough full-load ANE power for util estimation — no residency channel exists.
    /// ponytail: calibration knob; Apple-silicon ANE peaks roughly here, tune per chip.
    static let neuralPeak: Double = 8
    /// 0...1; nil: its watts are not told, or it rests.
    static func neuralUse(_ power: PowerSample?) -> Double? { power?.aneWatts.flatMap { $0 > 0.01 ? min(1, $0 / neuralPeak) : nil } }

    static func headline(_ power: PowerSample?) -> Row {
        guard let power, let watts = power.watts else { return Row(name: "", value: "—", tip: "This Mac tells no watts, or not yet") }
        let isWhole = power.wholeMacWatts != nil
        return Row(name: isWhole ? SystemPowerText.whole : "Chip", value: StatsFormat.watts(watts), tip: isWhole ? SystemPowerText.wholeTip : SystemPowerText.allTip)
    }

    static func details(_ power: PowerSample) -> [Row] {
        [(SystemPowerText.whole, power.wholeMacWatts, SystemPowerText.wholeTip),
         ("From the adapter", power.adapterWatts.flatMap { $0 > 0 ? $0 : nil }, SystemPowerText.adapterTip),
         ("CPU", power.cpuWatts, "What the processor uses now"), ("GPU", power.gpuWatts, "What the GPU uses now"),
         ("Neural engine", power.aneWatts, "What the neural engine uses now: the part for machine learning"),
         ("Memory", power.dramWatts, "What the memory uses now"), ("Chip", power.chipWatts, SystemPowerText.allTip)]
            .compactMap { name, watts, tip in watts.map { Row(name: name, value: StatsFormat.watts($0), tip: tip) } }
    }
}

// MARK: - Fan bar, process icon, battery glyph, stacked bar

/// A thin capsule track filled to `fraction` — exelban's fan-speed bar.
private struct FanBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Neon.textSecondary.opacity(0.2))
                Capsule().fill(Neon.blue)
                    .frame(width: g.size.width * CGFloat(min(1, max(0, fraction))))
            }
        }
        .frame(height: sz(5))
    }
}

/// The running app's Dock icon for a pid, or a neutral glyph for daemons that
/// have none. Looked up live — the lookup is cheap and the list is short.
private struct ProcessIcon: View {
    let pid: Int32
    var body: some View {
        if let icon = NSRunningApplication(processIdentifier: pid)?.icon {
            Image(nsImage: icon).resizable().interpolation(.high)
                .frame(width: sz(15), height: sz(15))
        } else {
            Image(systemName: "terminal")
                .font(Neon.font(10))
                .foregroundStyle(Neon.textSecondary)
                .frame(width: sz(15), height: sz(15))
        }
    }
}

/// The large battery glyph for the popup header: a rounded outline + nub, filled
/// green when on power (with a plug/bolt) else neon, scaled to its frame.
private struct BigBattery: View {
    let charge: Double
    let charging: Bool
    let onPower: Bool

    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let bodyW = g.size.width - h * 0.12
            let fill = onPower ? Color.green : Neon.blue
            HStack(spacing: h * 0.04) {
                ZStack {
                    RoundedRectangle(cornerRadius: h * 0.28)
                        .stroke(Neon.faded(Neon.textSecondary, 0.6), lineWidth: h * 0.07)
                    RoundedRectangle(cornerRadius: h * 0.2)
                        .fill(fill)
                        .padding(h * 0.12)
                        .scaleEffect(x: CGFloat(min(1, max(0.02, charge))), anchor: .leading)
                    if onPower {
                        Image(systemName: charging ? "bolt.fill" : "powerplug.fill")
                            .font(.system(size: h * 0.42, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: bodyW)
                RoundedRectangle(cornerRadius: h * 0.06)
                    .fill(Neon.faded(Neon.textSecondary, 0.6))
                    .frame(width: h * 0.08, height: h * 0.34)
            }
        }
    }
}

/// A grid of small squares — one per reachability sample (green = up, red = down),
/// oldest→newest. exelban's connectivity history. Shows the most recent `cols × rows`.
private struct ConnectivityGrid: View {
    let history: [Bool]
    let up: Color
    private let cols = 30, rows = 2

    var body: some View {
        let cap = cols * rows
        let recent = Array(history.suffix(cap))
        return VStack(alignment: .leading, spacing: sz(2)) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: sz(2)) {
                    ForEach(0..<cols, id: \.self) { col in
                        let i = row * cols + col
                        let on = i < recent.count ? recent[i] : nil
                        RoundedRectangle(cornerRadius: sz(1))
                            .fill(on == nil ? Neon.textSecondary.opacity(0.12)
                                  : (on! ? up : LoadColor.system))
                            .frame(height: sz(7))
                    }
                }
            }
        }
    }
}

/// exelban's RAM pressure half-gauge: a 180° green→yellow→red arc with a needle at
/// `fraction`, and the textual state below.
private struct PressureGauge: View {
    let fraction: Double
    let state: String

    var body: some View {
        VStack(spacing: sz(2)) {
            Canvas { ctx, size in
                let lw = size.height * 0.14
                let r = min(size.width / 2, size.height) - lw
                let c = CGPoint(x: size.width / 2, y: size.height - lw / 2)
                // Arc spans 180°→360° (left to right across the top). Draw three zones.
                let zones: [(Double, Double, Color)] = [
                    (180, 240, .green), (240, 300, .yellow), (300, 360, LoadColor.system)]
                for (a0, a1, col) in zones {
                    var p = Path()
                    p.addArc(center: c, radius: r,
                             startAngle: .degrees(a0), endAngle: .degrees(a1), clockwise: false)
                    ctx.stroke(p, with: .color(col), style: StrokeStyle(lineWidth: lw, lineCap: .butt))
                }
                // Needle.
                let f = min(1, max(0, fraction))
                let ang = (180 + 180 * f) * .pi / 180
                let tip = CGPoint(x: c.x + cos(ang) * r, y: c.y + sin(ang) * r)
                var needle = Path()
                needle.move(to: c); needle.addLine(to: tip)
                ctx.stroke(needle, with: .color(Neon.blue), style: StrokeStyle(lineWidth: lw * 0.6, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - lw * 0.5, y: c.y - lw * 0.5, width: lw, height: lw)),
                         with: .color(Neon.blue))
            }
            Text(state).font(Neon.font(.caption, weight: .semibold)).foregroundStyle(Neon.textPrimary)
        }
    }
}

/// A small pill badge (status / state), optionally with a leading symbol.
private struct StatusBadge: View {
    let text: String
    let color: Color
    let symbol: String?

    var body: some View {
        HStack(spacing: sz(3)) {
            if let symbol { Image(systemName: symbol).font(Neon.font(9, weight: .bold)) }
            Text(text).font(Neon.font(.caption, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, sz(8)).padding(.vertical, sz(2))
        .background(Capsule().fill(color.opacity(0.18)))
    }
}

/// Mirrored network history: upload fills upward from the centre, download
/// downward, both normalised to one shared peak so the two halves are comparable.
private struct MirrorNetChart: View {
    let up: [Double]; let upColor: Color
    let down: [Double]; let downColor: Color
    let peak: Double

    var body: some View {
        Canvas { ctx, size in
            let mid = size.height / 2
            let maxV = Swift.max(peak, 0.0001)
            func fillArea(_ vals: [Double], _ color: Color, up: Bool) {
                guard vals.count > 1 else { return }
                let n = vals.count
                var p = Path()
                p.move(to: CGPoint(x: 0, y: mid))
                for i in 0..<n {
                    let x = size.width * CGFloat(i) / CGFloat(n - 1)
                    let frac = CGFloat(min(1, max(0, vals[i] / maxV)))
                    let y = up ? mid - frac * mid : mid + frac * mid
                    p.addLine(to: CGPoint(x: x, y: y))
                }
                p.addLine(to: CGPoint(x: size.width, y: mid))
                p.closeSubpath()
                ctx.fill(p, with: .color(color.opacity(0.5)))
                ctx.stroke(p, with: .color(color), lineWidth: 1)
            }
            fillArea(up, upColor, up: true)
            fillArea(down, downColor, up: false)
        }
    }
}

/// A horizontal usage bar split into coloured segments over `total`; the unused
/// remainder shows dim. Widths are computed against the live geometry width.
private struct StackedBar: View {
    let segments: [(Double, Color)]
    let total: Double
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { g in
            HStack(spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    Rectangle().fill(seg.1)
                        .frame(width: total > 0 ? g.size.width * CGFloat(max(0, seg.0) / total) : 0)
                }
                Rectangle().fill(Neon.textSecondary.opacity(0.15))
            }
        }
        .frame(height: sz(height))
        .clipShape(RoundedRectangle(cornerRadius: sz(height / 2)))
    }
}

/// #1540: a sensors dropdown (Headline, Order) with an inline Picker. The stats store publishes on every sample, so
/// the menu is a StableMenu: rebuilt only when its choices change, never by a sample.
struct StatsChoiceMenu: View {
    struct Choices: Equatable {
        struct Option: Equatable { var title: String; var tag: String }
        var options: [Option]
        var selected: String
        var label: String
    }
    static let headlineID = "stats.headline", orderID = "stats.order"
    let id: String
    let choices: Choices
    let choose: (String) -> Void

    var body: some View {
        StableMenu(id, entries: choices, run: choose) { c, run in
            Picker("", selection: Binding(get: { c.selected }, set: { run($0) })) {
                ForEach(Array(c.options.enumerated()), id: \.offset) { _, o in Text(o.title).tag(o.tag) }
            }
            .labelsHidden().pickerStyle(.inline)
        } label: { c in
            Text(c.label).font(Neon.font(.caption, weight: .semibold)).lineLimit(1)
        }
        .menuStyle(.borderlessButton).fixedSize()
    }
}
