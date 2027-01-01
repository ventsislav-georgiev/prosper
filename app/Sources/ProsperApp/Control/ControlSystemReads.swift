import Foundation
import ProsperControl
import StatsCore

// #3437: system.get, system.history and disk.health. What is told and what is not stands in ControlMacReads. The name of a
// network, a serial number and the model's identifier are not even read for them.

extension ControlProcesses {
    nonisolated private static let mostSensors = 120, mostDisks = 50, noWord = "this Mac does not tell it"

    // MARK: system.get

    static func system() async throws -> ControlJSON {
        let read = macTools.moment
        return answer(try await inTime { read() })
    }

    nonisolated private static func answer(_ now: MacMoment) -> ControlJSON {
        var answer = ProcessAnswerObject()
        func number(_ value: Double?) -> ControlJSON? { value.flatMap { $0.isFinite ? .number($0) : nil } }
        func count(_ value: Int) -> ControlJSON? { value > 0 ? shown(value) : nil }
        func bytes(_ value: UInt64) -> ControlJSON { .number(Double(value)) }
        /// Without what is not known; with nothing left it is not known itself.
        func group(_ name: String, _ parts: [String: ControlJSON?], _ why: String = noWord) {
            let known = parts.compactMapValues { $0 }
            if known.isEmpty { return answer.miss(name, why) }
            answer.put(name, .object(known))
            for part in parts.keys.filter({ known[$0] == nil }).sorted() { answer.miss("\(name).\(part)", why) }
        }

        answer.put("macOS", now.version.isEmpty ? nil : now.version, noWord)
        let machine = now.facts.map { SystemMachine($0) } ?? SystemMachine()
        answer.put("chip", machine.chip.isEmpty ? nil : machine.chip, noWord)
        group("cores", ["physical": count(machine.cores), "logical": count(machine.logical), "performance": count(machine.performance), "efficiency": count(machine.efficiency)])
        if let memory = now.memory {
            let pressure: ControlJSON? = switch memory.pressureLevel {
            case 1: .string("normal")
            case 2: .string("warning")
            case 4: .string("critical")
            default: nil
            }
            group("memory", [
                "totalBytes": memory.total > 0 ? bytes(memory.total) : nil, "usedBytes": bytes(memory.used), "appBytes": bytes(memory.app), "wiredBytes": bytes(memory.wired),
                "compressedBytes": bytes(memory.compressed), "cachedBytes": bytes(memory.cached), "freeBytes": bytes(memory.free),
                "swapUsedBytes": bytes(memory.swapUsed), "swapTotalBytes": bytes(memory.swapTotal), "pressure": pressure,
            ])
        } else { answer.miss("memory", "macOS did not tell it") }
        if now.load.count == 3, now.load.allSatisfy(\.isFinite) { answer.put("load", .array(now.load.map { .number(($0 * 100).rounded() / 100) })) } else { answer.miss("load", "macOS did not tell it") }
        answer.put("uptimeSeconds", now.uptime.map { Double($0) }, "macOS did not tell it")

        let power = now.power
        group("watts", ["wholeMac": number(power?.wholeMacWatts), "chip": number(power?.chipWatts), "cpu": number(power?.cpuWatts), "gpu": number(power?.gpuWatts),
                        "neuralEngine": number(power?.aneWatts), "memory": number(power?.dramWatts), "adapter": number(power?.adapterWatts)])
        if let battery = now.battery {
            let charge = (0...1).contains(battery.charge) ? (battery.charge * 100).rounded() : nil
            group("battery", ["chargePercent": number(charge), "isCharging": .bool(battery.isCharging), "isPluggedIn": .bool(battery.isPluggedIn)])
        } else { answer.miss("battery", "there is none, or it did not answer") }

        let sensors = now.heat?.sensors ?? []
        if sensors.isEmpty { answer.miss("temperatures", noWord) } else {
            answer.put("temperatures", .array(sensors.prefix(mostSensors).map { .object(["name": shown($0.name), "celsius": .number(($0.celsius * 10).rounded() / 10)]) }))
            answer.put("temperaturesLeftOut", shown(max(sensors.count - mostSensors, 0)))
        }
        let fans = (now.heat?.fans ?? []).compactMap { number($0.rpm?.rounded()) }
        if fans.isEmpty { answer.miss("fans", "there are none, or this Mac does not tell of them") } else { answer.put("fans", .array(fans.map { .object(["rpm": $0]) })) }

        if let volumes = now.volumes {
            answer.put("disks", .array(volumes.prefix(mostDisks).map { disk in
                var one: [String: ControlJSON] = ["name": shown(disk.name), "path": shown(path: disk.mountPath), "fileSystem": shown(disk.fileSystem), "isInternal": .bool(disk.isInternal)]
                if disk.total > 0 { (one["totalBytes"], one["freeBytes"]) = (bytes(disk.total), bytes(min(disk.free, disk.total))) }
                if disk.total > 0, let now = disk.freeNow { one["freeNowBytes"] = bytes(min(now, disk.total)) }
                return .object(one)
            }))
            answer.put("disksLeftOut", shown(max(volumes.count - mostDisks, 0)))
        } else { answer.miss("disks", "macOS did not give the list of disks") }
        return answer.json
    }

    // MARK: system.history

    enum MacSeries: String, CaseIterable, Sendable {
        case cpu, memory, disk, network, gpu, power, battery, temperatures

        typealias Value = (name: String, of: (MacSample) -> Double?)
        var values: [Value] {
            func percent(_ part: Double?) -> Double? { part.map { $0 * 100 } }
            return switch self {
            case .cpu: [("systemPercent", { percent($0.cpuSystem) }), ("userPercent", { percent($0.cpuUser) })]
            case .memory: [("usedBytes", \.memoryUsed), ("swapUsedBytes", \.swapUsed)]
            case .disk: [("readBytesPerSecond", \.diskRead), ("writtenBytesPerSecond", \.diskWrite)]
            case .network: [("receivedBytesPerSecond", \.netReceived), ("sentBytesPerSecond", \.netSent)]
            case .gpu: [("percent", { percent($0.gpu) }), ("memoryBytes", \.gpuMemory)]
            case .power: [("wholeMacWatts", \.powerWhole), ("chipWatts", \.powerTotal), ("cpuWatts", \.powerCPU), ("gpuWatts", \.powerGPU), ("neuralEngineWatts", \.powerANE), ("memoryWatts", \.powerMemory)]
            case .battery: [("chargePercent", { percent($0.charge) }), ("watts", \.batteryWatts)]
            case .temperatures: [("hottestCPUCelsius", \.hottestCPU), ("hottestGPUCelsius", \.hottestGPU), ("fan1RPM", \.fan1), ("fan2RPM", \.fan2)]
            }
        }
    }

    static func systemHistory(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        guard let what = MacSeries(rawValue: try ControlSessions.required(args, "what")) else { throw ControlError("argument 'what' must be one of \(MacSeries.allCases.map(\.rawValue).joined(separator: ", "))") }
        let minutes = try ProcessQuery.whole(args, "minutes", 1...1_440) ?? 10
        guard isOn() else { throw ControlError(off) }
        let all = macTools.history().samples().samples, from = now().addingTimeInterval(-60 * Double(minutes))
        var answer = ProcessAnswerObject()
        guard let first = all.first, let last = all.last else {
            answer.put("readings", shown(0))
            answer.miss("series", "nothing is kept: the history grows only while a window of Process Inspector is open, and a command starts none")
            return answer.json
        }
        let wanted = all.filter { $0.time >= from }, size = max((wanted.count + mostPoints - 1) / mostPoints, 1)
        let points = stride(from: 0, to: wanted.count, by: size).map { wanted[$0..<min($0 + size, wanted.count)] }
        answer.put("since", shown(first.time))
        answer.put("newest", shown(last.time))
        answer.put("readings", shown(wanted.count))
        answer.put("olderReadings", shown(all.count - wanted.count))
        answer.put("readingsPerPoint", shown(size))
        var series: [String: ControlJSON] = ["time": .array(points.map { $0.first.map { shown($0.time) } ?? .null })]
        for value in what.values {
            let means = points.map { some -> Double? in
                let known = some.compactMap(value.of).filter(\.isFinite)
                return known.isEmpty ? nil : ((known.reduce(0, +) / Double(known.count)) * 10).rounded() / 10
            }
            if means.contains(where: { $0 != nil }) { series[value.name] = .array(means.map { $0.map { .number($0) } ?? .null }) }
            else { answer.miss(value.name, "no window read it in this time, or this Mac does not tell it") }
        }
        answer.put("series", .object(series))
        return answer.json
    }

    // MARK: disk.health

    static func diskHealth() async throws -> ControlJSON {
        let read = macTools.health
        var answer = ProcessAnswerObject()
        guard let smart = try await inTime({ read() }) else {
            answer.miss("health", "this disk tells nothing about its health, as some external disks and virtual Macs do")
            return answer.json
        }
        /// A count that is more than its room is no number.
        func bytes(_ count: UInt64) -> Double? { count == .max ? nil : Double(count) }
        answer.put("healthPercent", shown(smart.healthPercent))
        answer.put("usedPercent", shown(smart.percentUsed))
        answer.put("sparePercent", shown(smart.spare))
        answer.put("spareLimitPercent", shown(smart.spareLimit))
        answer.put("celsius", smart.celsius, "the disk does not tell it")
        answer.put("writtenBytes", bytes(smart.totalWritten), "the disk's count is no number")
        answer.put("readBytes", bytes(smart.totalRead), "the disk's count is no number")
        answer.put("hoursOn", .number(Double(smart.powerOnHours)))
        answer.put("timesOn", .number(Double(smart.powerCycles)))
        answer.put("unsafeShutdowns", .number(Double(smart.unsafeShutdowns)))
        answer.put("errors", .number(Double(smart.mediaErrors)))
        let warning = SystemHealthText.warning(smart)
        answer.put("hasWarning", .bool(warning != nil))
        if let warning { answer.put("warning", .string(warning)) }
        return answer.json
    }
}
