// #3437: this Mac at one moment, for the command system.get: the readers of System Information, asked once and let go.
// No timer, nothing kept, and nothing of the root helper. The name of a network and serial numbers are not read.

import Foundation

package struct MacMoment: Sendable {
    package var facts: SystemFacts?
    /// As macOS writes it: "27.3.1".
    package var version = ""
    /// Over 1, 5 and 15 minutes; empty: not known.
    package var load: [Double] = []
    package var uptime: Int?
    package var memory: MemorySample?, power: PowerSample?, battery: BatterySample?, heat: MacHeat?
    /// nil: the list was not given.
    package var volumes: [DiskVolume]?
    package init() {}

    /// Takes half a second: the parts of the chip tell their power only from one reading to the next. Never on the main thread.
    @Sendable package static func live() -> MacMoment {
        var now = MacMoment(), cpu = CPUReader(frequency: false), memory = MemoryReader(), disk = DiskReader(smart: false), battery = BatteryReader()
        let power = PowerReader(), os = ProcessInfo.processInfo.operatingSystemVersion
        _ = power.read()
        now.facts = .current
        now.version = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        if let read = try? cpu.read() {
            now.load = read.loadAverage
            now.uptime = read.uptimeSeconds > 0 ? read.uptimeSeconds : nil
        }
        now.memory = try? memory.read()
        now.volumes = (try? disk.read())?.volumes
        now.battery = try? battery.read()
        let heat = TemperatureReader().read(all: true, isNew: true)
        now.heat = heat.isTold ? heat : nil
        Thread.sleep(forTimeInterval: 0.5)
        now.power = power.read()
        return now
    }
}
