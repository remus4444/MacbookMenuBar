// MenuStats: live CPU, memory, GPU, network, temperature and battery displays for the menu bar.
// Build with ./build.sh (needs Apple's Command Line Tools, not full Xcode).

import Cocoa
import IOKit
import IOKit.ps
import ServiceManagement

// MARK: - Settings you may want to change

let updateInterval: TimeInterval = 2      // seconds between readings
let historyLength = 60                    // readings kept per graph (60 x 2 s = 2 min)
let miniGraphWidth: CGFloat = 34
let appLimit = 5                          // apps listed in each dropdown
let temperatureRange: ClosedRange<Double> = 30...100   // graph scale in °C

// Colour order: R, G, B, C, Y, M, then the same again with dashed lines.
// Slightly lightened so blue stays readable on a dark menu bar.
let palette: [NSColor] = [
    NSColor(srgbRed: 1.00, green: 0.27, blue: 0.23, alpha: 1),
    NSColor(srgbRed: 0.20, green: 0.80, blue: 0.35, alpha: 1),
    NSColor(srgbRed: 0.25, green: 0.52, blue: 1.00, alpha: 1),
    NSColor(srgbRed: 0.15, green: 0.80, blue: 0.90, alpha: 1),
    NSColor(srgbRed: 0.95, green: 0.78, blue: 0.10, alpha: 1),
    NSColor(srgbRed: 0.95, green: 0.35, blue: 0.90, alpha: 1),
]

// MARK: - Data model

enum Metric: String, CaseIterable {
    case cpu, memory, gpu, network, temperature, battery

    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "Memory"
        case .gpu: return "GPU"
        case .network: return "Network"
        case .temperature: return "Temperatures"
        case .battery: return "Battery"
        }
    }
}

final class Series {
    let name: String
    let color: NSColor
    let dashed: Bool
    private(set) var values: [Double?] = []

    init(_ name: String, index: Int) {
        self.name = name
        self.color = palette[index % palette.count]
        self.dashed = (index / palette.count) % 2 == 1
    }

    func add(_ value: Double?) {
        values.append(value)
        if values.count > historyLength { values.removeFirst(values.count - historyLength) }
    }

    var latest: Double? { return values.last ?? nil }
    var peak: Double? { return values.compactMap { $0 }.max() }
}

// MARK: - Formatting

func percentText(_ v: Double?) -> String {
    guard let v = v else { return "–" }
    return String(format: "%.0f%%", v)
}

func degreesText(_ v: Double?) -> String {
    guard let v = v else { return "–" }
    return String(format: "%.0f°", v)
}

func wattsText(_ v: Double?) -> String {
    guard let v = v else { return "–" }
    return String(format: "%.1f W", v)
}

func minutesText(_ v: Int?) -> String {
    guard let v = v else { return "–" }
    return String(format: "%d:%02d", v / 60, v % 60)
}

func bytesText(_ v: Double) -> String {
    let gb = v / 1_073_741_824
    if gb >= 1 { return String(format: "%.1f GB", gb) }
    return String(format: "%.0f MB", v / 1_048_576)
}

func rateText(_ v: Double?) -> String {
    guard let v = v else { return "–" }
    if v >= 1_000_000 { return String(format: "%.1f MB/s", v / 1_000_000) }
    return String(format: "%.0f KB/s", v / 1_000)
}

func shortRateText(_ v: Double?) -> String {
    guard let v = v else { return "–" }
    if v >= 99_950_000 { return String(format: "%.0fM", v / 1_000_000) }
    if v >= 999_500 { return String(format: "%.1fM", v / 1_000_000) }
    return String(format: "%.0fK", v / 1_000)
}

// MARK: - SMC (temperature and fan sensors)

final class SMC {
    // Byte offsets in the 80-byte structure the AppleSMC driver expects.
    private let size = 80
    private let offKey = 0, offDataSize = 28, offDataType = 32
    private let offResult = 40, offCommand = 42, offBytes = 48
    private var connection: io_connect_t = 0
    private var info: [String: (size: UInt32, type: String)] = [:]
    private var missing: Set<String> = []

    init?() {
        let service = IOServiceGetMatchingService(0, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { IOServiceClose(connection) }

    private func put(_ value: UInt32, _ buffer: inout [UInt8], _ at: Int) {
        // Both Intel and Apple silicon Macs are little-endian.
        for i in 0..<4 { buffer[at + i] = UInt8((value >> UInt32(8 * i)) & 0xff) }
    }

    private func get(_ buffer: [UInt8], _ at: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(buffer[at + i]) << UInt32(8 * i) }
        return v
    }

    private func call(_ input: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: size)
        var outputSize = size
        let status = IOConnectCallStructMethod(connection, 2, input, size, &output, &outputSize)
        guard status == KERN_SUCCESS, output[offResult] == 0 else { return nil }
        return output
    }

    func read(_ key: String) -> Double? {
        if missing.contains(key) { return nil }
        let code = key.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }

        if info[key] == nil {
            var request = [UInt8](repeating: 0, count: size)
            put(code, &request, offKey)
            request[offCommand] = 9   // get key info
            guard let reply = call(request) else { missing.insert(key); return nil }
            let raw = get(reply, offDataType)
            let chars = [24, 16, 8, 0].map { UInt8((raw >> UInt32($0)) & 0xff) }
            info[key] = (get(reply, offDataSize), String(decoding: chars, as: UTF8.self))
        }
        guard let known = info[key] else { return nil }

        var request = [UInt8](repeating: 0, count: size)
        put(code, &request, offKey)
        put(known.size, &request, offDataSize)
        request[offCommand] = 5   // read key
        guard let reply = call(request) else { return nil }
        return SMC.decode(Array(reply[offBytes..<(offBytes + 4)]), type: known.type)
    }

    static func decode(_ b: [UInt8], type: String) -> Double? {
        switch type {
        case "flt ":
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            let v = Double(Float(bitPattern: bits))
            return v.isFinite ? v : nil
        case "ui8 ":
            return Double(b[0])
        default:
            // Fixed point, such as sp78, sp96 or fpe2: the last hex digit is the number of fraction bits.
            guard type.hasPrefix("sp") || type.hasPrefix("fp"),
                  let last = type.last, let bits = last.hexDigitValue else { return nil }
            let raw = UInt16(b[0]) << 8 | UInt16(b[1])
            let value = type.hasPrefix("sp") ? Double(Int16(bitPattern: raw)) : Double(raw)
            return value / Double(1 << bits)
        }
    }

    private func temperature(_ key: String) -> Double? {
        guard let v = read(key), v > 5, v < 125 else { return nil }
        return v
    }

    // Hottest CPU core, or the best whole-chip sensor if cores aren't exposed.
    func cpuTemperature() -> Double? {
        let cores = (0...9).compactMap { temperature("TC\($0)C") }
        if let hottest = cores.max() { return hottest }
        for key in ["TC0D", "TC0E", "TC0F", "TCXC", "TCAD", "TC0P"] {
            if let v = temperature(key) { return v }
        }
        return nil
    }

    // Discrete GPU first; falls back to the graphics built into the Intel CPU.
    func gpuTemperature() -> Double? {
        for key in ["TG0D", "TGDD", "TG0P", "TCGC"] {
            if let v = temperature(key) { return v }
        }
        return nil
    }

    // Power used by the whole Mac, and power arriving from the charger, in watts.
    func systemPower() -> Double? { return power("PSTR") }
    func adapterPower() -> Double? { return power("PDTR") }

    private func power(_ key: String) -> Double? {
        guard let v = read(key), v > 0.1, v < 400 else { return nil }
        return v
    }

    func fanSpeeds() -> [Double] {
        return (0...3).compactMap { read("F\($0)Ac") }
    }
}

// MARK: - Readings

struct MemoryInfo {
    var used = 0.0, app = 0.0, wired = 0.0, compressed = 0.0, swap = 0.0
}

struct BatteryInfo {
    var charge: Double?          // percent, as macOS reports it
    var isCharging = false
    var pluggedIn = false
    var minutesLeft: Int?        // to empty, or to full while charging
    var watts: Double?           // positive while charging, negative while discharging
    var health: Double?
    var cycles: Int?
}

final class Sampler {
    let cpu = Series("CPU", index: 0)
    let memory = Series("Memory", index: 1)
    let gpu = Series("GPU", index: 2)
    let down = Series("Download", index: 3)
    let up = Series("Upload", index: 4)
    let cpuTemp = Series("CPU", index: 5)
    let gpuTemp = Series("GPU", index: 6)
    let power = Series("Power draw", index: 7)

    private(set) var userLoad: Double?
    private(set) var systemLoad: Double?
    private(set) var memoryInfo = MemoryInfo()
    private(set) var totalDown = 0.0
    private(set) var totalUp = 0.0
    private(set) var fans: [Double] = []
    private(set) var batteryInfo = BatteryInfo()
    private(set) var adapterWatts: Double?
    let physicalMemory = Double(ProcessInfo.processInfo.physicalMemory)

    private let smc = SMC()
    private let host = mach_host_self()
    private var lastTicks: [UInt32]?
    private var lastBytes: [String: (down: UInt32, up: UInt32)] = [:]
    private var lastNetworkTime: TimeInterval?

    func series(for metric: Metric) -> [Series] {
        switch metric {
        case .cpu: return [cpu]
        case .memory: return [memory]
        case .gpu: return [gpu]
        case .network: return [down, up]
        case .temperature: return [cpuTemp, gpuTemp]
        case .battery: return [power]
        }
    }

    func sample() {
        sampleCPU()
        sampleMemory()
        gpu.add(readGPU())
        sampleNetwork()
        cpuTemp.add(smc?.cpuTemperature())
        gpuTemp.add(smc?.gpuTemperature())
        fans = smc?.fanSpeeds() ?? []
        batteryInfo = readBattery()
        adapterWatts = batteryInfo.pluggedIn ? smc?.adapterPower() : nil
        power.add(powerDraw())
    }

    // What the Mac is using, whether it runs from the battery or the charger.
    private func powerDraw() -> Double? {
        if let total = smc?.systemPower() { return total }
        if let watts = batteryInfo.watts, !batteryInfo.pluggedIn { return max(0, -watts) }
        if let input = adapterWatts { return max(0, input - (batteryInfo.watts ?? 0)) }
        return nil
    }

    private func readBattery() -> BatteryInfo {
        var result = BatteryInfo()

        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for source in sources {
                guard let d = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                      d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
                if let now = d[kIOPSCurrentCapacityKey] as? Double, let full = d[kIOPSMaxCapacityKey] as? Double, full > 0 {
                    result.charge = now / full * 100
                }
                result.isCharging = d[kIOPSIsChargingKey] as? Bool ?? false
                result.pluggedIn = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
                let key = result.isCharging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
                if result.isCharging || !result.pluggedIn, let minutes = d[key] as? Int, minutes > 0 {
                    result.minutesLeft = minutes   // -1 means macOS is still estimating
                }
            }
        }

        let service = IOServiceGetMatchingService(0, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return result }
        defer { IOObjectRelease(service) }
        func number(_ key: String) -> NSNumber? {
            guard let property = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else { return nil }
            return property.takeRetainedValue() as? NSNumber
        }
        if let millivolts = number("Voltage"), let milliamps = number("InstantAmperage") ?? number("Amperage") {
            // Discharge current can arrive as an unsigned number, so read it back as signed.
            result.watts = millivolts.doubleValue / 1000 * Double(milliamps.int64Value) / 1000
        }
        // MaxCapacity is a percentage on newer Macs, so prefer the raw mAh value.
        if let full = number("AppleRawMaxCapacity") ?? number("MaxCapacity"),
           let design = number("DesignCapacity"), design.doubleValue > 0, full.doubleValue > 100 {
            result.health = full.doubleValue / design.doubleValue * 100
        }
        result.cycles = number("CycleCount")?.intValue
        return result
    }

    private func sampleCPU() {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { cpu.add(nil); return }
        // Order: user, system, idle, nice
        let now: [UInt32] = [load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3]
        defer { lastTicks = now }
        guard let last = lastTicks else { return }
        let delta = zip(now, last).map { Double($0 &- $1) }
        let total = delta.reduce(0, +)
        guard total > 0 else { return }
        let user = (delta[0] + delta[3]) / total * 100
        let system = delta[1] / total * 100
        userLoad = user
        systemLoad = system
        cpu.add(user + system)
    }

    private func sampleMemory() {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { memory.add(nil); return }
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        let page = Double(pageSize)

        var result = MemoryInfo()
        result.app = max(0, Double(stats.internal_page_count) - Double(stats.purgeable_count)) * page
        result.wired = Double(stats.wire_count) * page
        result.compressed = Double(stats.compressor_page_count) * page
        result.used = result.app + result.wired + result.compressed

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            result.swap = Double(swap.xsu_used)
        }
        memoryInfo = result
        memory.add(min(100, result.used / physicalMemory * 100))
    }

    // Busiest GPU, for Macs with both integrated and discrete graphics.
    private func readGPU() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(0, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var best: Double?
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            guard let property = IORegistryEntryCreateCFProperty(
                    service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
                  let stats = property.takeRetainedValue() as? [String: Any] else { continue }
            for key in ["Device Utilization %", "GPU Activity(%)"] {
                if let n = stats[key] as? NSNumber {
                    best = max(best ?? 0, min(100, n.doubleValue))
                    break
                }
            }
        }
        return best
    }

    private func sampleNetwork() {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { down.add(nil); up.add(nil); return }
        defer { freeifaddrs(first) }

        var current: [String: (down: UInt32, up: UInt32)] = [:]
        var cursor = first
        while let entry = cursor {
            let item = entry.pointee
            cursor = item.ifa_next
            guard let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_LINK,
                  let raw = item.ifa_data else { continue }
            let name = String(cString: item.ifa_name)
            // Physical links only, so VPN traffic isn't counted twice.
            guard name.hasPrefix("en") else { continue }
            let data = raw.assumingMemoryBound(to: if_data.self).pointee
            current[name] = (data.ifi_ibytes, data.ifi_obytes)
        }

        let now = ProcessInfo.processInfo.systemUptime
        defer { lastBytes = current; lastNetworkTime = now }
        guard let last = lastNetworkTime, now > last else { return }

        var received = 0.0, sent = 0.0
        for (name, value) in current {
            guard let previous = lastBytes[name] else { continue }
            // Counters are 32-bit; wrapping subtraction handles rollover.
            let d = value.down &- previous.down
            let u = value.up &- previous.up
            if d < 0x8000_0000 { received += Double(d) }
            if u < 0x8000_0000 { sent += Double(u) }
        }
        totalDown += received
        totalUp += sent
        down.add(received / (now - last))
        up.add(sent / (now - last))
    }

    func details(for metric: Metric) -> [(String, String)] {
        switch metric {
        case .cpu:
            var load = [Double](repeating: 0, count: 3)
            getloadavg(&load, 3)
            return [
                ("User", percentText(userLoad)),
                ("System", percentText(systemLoad)),
                ("Load average", String(format: "%.2f  %.2f  %.2f", load[0], load[1], load[2])),
                ("Temperature", degreesText(cpuTemp.latest)),
            ]
        case .memory:
            return [
                ("Used", "\(bytesText(memoryInfo.used)) of \(bytesText(physicalMemory))"),
                ("App memory", bytesText(memoryInfo.app)),
                ("Wired", bytesText(memoryInfo.wired)),
                ("Compressed", bytesText(memoryInfo.compressed)),
                ("Swap used", bytesText(memoryInfo.swap)),
            ]
        case .gpu:
            return [
                ("Usage", percentText(gpu.latest)),
                ("Recent peak", percentText(gpu.peak)),
                ("Temperature", degreesText(gpuTemp.latest)),
            ]
        case .network:
            return [
                ("Download", rateText(down.latest)),
                ("Upload", rateText(up.latest)),
                ("Downloaded since launch", bytesText(totalDown)),
                ("Uploaded since launch", bytesText(totalUp)),
            ]
        case .temperature:
            var rows = [("CPU", degreesText(cpuTemp.latest)), ("GPU", degreesText(gpuTemp.latest))]
            for (i, rpm) in fans.enumerated() {
                rows.append(("Fan \(i + 1)", String(format: "%.0f rpm", rpm)))
            }
            return rows
        case .battery:
            let b = batteryInfo
            var flow = "–"
            if let watts = b.watts {
                flow = abs(watts) < 0.05 ? "Idle" : wattsText(abs(watts)) + (watts > 0 ? " charging" : " discharging")
            }
            return [
                ("SoC", percentText(b.charge)),
                ("Power draw", wattsText(power.latest)),
                ("Battery", flow),
                b.pluggedIn ? ("Charger input", wattsText(adapterWatts)) : ("Recent peak draw", wattsText(power.peak)),
                (b.isCharging ? "Time to full" : "Time left", minutesText(b.minutesLeft)),
                ("Health", percentText(b.health) + (b.cycles.map { ", \($0) cycles" } ?? "")),
            ]
        }
    }
}

// MARK: - Top apps

enum TopApps {
    // nil means macOS can't rank apps by this metric, so the dropdown leaves the list out.
    static func heading(for metric: Metric) -> String? {
        switch metric {
        case .cpu: return "Top apps by CPU"
        case .memory: return "Top apps by memory"
        case .gpu: return gpuIsRankable ? "Top apps by GPU" : nil
        case .network: return "Top apps by network"
        case .temperature: return nil
        case .battery: return "Top apps by energy impact"
        }
    }

    // Slow (runs a system tool or waits between two readings), so call it off the main thread.
    static func fetch(for metric: Metric, limit: Int = appLimit) -> [(String, String)] {
        let ranked: [(String, Double)]
        let format: (Double) -> String
        switch metric {
        case .cpu, .memory:
            let byMemory = metric == .memory
            ranked = parsePS(run("/bin/ps", ["-Axo", "pcpu=,rss=,comm="]), byMemory: byMemory)
            format = byMemory ? bytesText : { String(format: "%.1f%%", $0) }
        case .gpu:
            ranked = gpuUse()
            format = { String(format: "%.1f%%", $0) }
        case .network:
            ranked = parseNettop(run("/usr/bin/nettop", ["-P", "-x", "-L", "2", "-s", "1", "-J", "bytes_in,bytes_out"]))
            format = { rateText($0) }
        case .battery:
            ranked = parseTop(run("/usr/bin/top", ["-l", "2", "-s", "1", "-n", "40", "-o", "power", "-stats", "pid,power"]),
                              names: appNames())
            format = { String(format: "%.1f", $0) }
        case .temperature:
            return []
        }
        return ranked.prefix(limit).map { ($0.0, format($0.1)) }
    }

    private static func appNames() -> [Int: String] {
        var names: [Int: String] = [:]
        for line in run("/bin/ps", ["-Axo", "pid=,comm="]).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = Int(parts[0]) else { continue }
            names[pid] = appName(parts[1].trimmingCharacters(in: .whitespaces))
        }
        return names
    }

    private static func ranked(_ values: [Int: Double], names: [Int: String]) -> [(String, Double)] {
        var totals: [String: Double] = [:]
        for (pid, value) in values where value > 0 {
            guard let name = pid == 0 ? "kernel_task" : names[pid] else { continue }
            totals[name, default: 0] += value
        }
        return totals.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }

    // Energy impact, the same kind of score Activity Monitor shows. top's first
    // sample is always zero, so only the last one counts.
    static func parseTop(_ text: String, names: [Int: String]) -> [(String, Double)] {
        var values: [Int: Double] = [:]
        var inTable = false
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.first == "PID" {
                values = [:]
                inTable = true
            } else if inTable, parts.count == 2, let pid = Int(parts[0].filter { $0.isNumber }), let power = Double(parts[1]) {
                values[pid] = power
            } else {
                inTable = false
            }
        }
        return ranked(values, names: names)
    }

    // Some graphics drivers don't report GPU time per app.
    private static let gpuIsRankable = gpuTimes().values.contains { $0 > 0 }

    private static func gpuUse() -> [(String, Double)] {
        let start = ProcessInfo.processInfo.systemUptime
        let before = gpuTimes()
        Thread.sleep(forTimeInterval: 1)
        let after = gpuTimes()
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1_000_000_000
        var percent: [Int: Double] = [:]
        for (pid, time) in after {
            if let earlier = before[pid], time > earlier { percent[pid] = (time - earlier) / elapsed * 100 }
        }
        return ranked(percent, names: appNames())
    }

    // Nanoseconds of GPU time per process, from the graphics driver's registry entries.
    private static func gpuTimes() -> [Int: Double] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(0, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var times: [Int: Double] = [:]
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            var clients: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(service, "IOService", &clients) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(clients) }
            while true {
                let client = IOIteratorNext(clients)
                if client == 0 { break }
                defer { IOObjectRelease(client) }
                func property(_ key: String) -> Any? {
                    return IORegistryEntryCreateCFProperty(client, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                // Looks like "pid 161, WindowServer"
                guard let creator = property("IOUserClientCreator") as? String, creator.hasPrefix("pid "),
                      let pid = Int(creator.dropFirst(4).prefix { $0.isNumber }) else { continue }
                if let time = property("accumulatedGPUTime") as? NSNumber {
                    times[pid, default: 0] += time.doubleValue
                } else if let usage = property("AppUsage") as? [[String: Any]] {
                    for entry in usage {
                        times[pid, default: 0] += (entry["accumulatedGPUTime"] as? NSNumber)?.doubleValue ?? 0
                    }
                }
            }
        }
        return times
    }

    static func parsePS(_ text: String, byMemory: Bool) -> [(String, Double)] {
        var totals: [String: Double] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let cpu = Double(parts[0]), let rss = Double(parts[1]) else { continue }
            let path = parts[2].trimmingCharacters(in: .whitespaces)
            totals[appName(path), default: 0] += byMemory ? rss * 1024 : cpu
        }
        return totals.filter { $0.value > 0 }.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }

    // Groups helper processes under the app that owns them.
    static func appName(_ path: String) -> String {
        let pieces = path.split(separator: "/").map(String.init)
        if let bundle = pieces.first(where: { $0.hasSuffix(".app") }) { return String(bundle.dropLast(4)) }
        return pieces.last ?? path
    }

    // Two readings one second apart; the difference is bytes per second.
    static func parseNettop(_ text: String) -> [(String, Double)] {
        var samples: [[String: Double]] = []
        var nameColumn = 0, inColumn = 1, outColumn = 2
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            if let i = fields.firstIndex(of: "bytes_in"), let o = fields.firstIndex(of: "bytes_out") {
                inColumn = i
                outColumn = o
                nameColumn = fields.firstIndex(of: "") ?? 0
                samples.append([:])
                continue
            }
            guard !samples.isEmpty, fields.count > max(nameColumn, inColumn, outColumn),
                  let received = Double(fields[inColumn]), let sent = Double(fields[outColumn]) else { continue }
            samples[samples.count - 1][fields[nameColumn]] = received + sent
        }
        guard samples.count >= 2 else { return [] }
        let before = samples[samples.count - 2], after = samples[samples.count - 1]
        var totals: [String: Double] = [:]
        for (process, bytes) in after {
            let change = bytes - (before[process] ?? 0)
            guard change > 0 else { continue }
            var name = process
            if let dot = process.lastIndex(of: ".") { name = String(process[..<dot]) }
            totals[name, default: 0] += change
        }
        return totals.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }

    private static func run(_ tool: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["LC_ALL": "C"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Graph scale

func graphRange(for metric: Metric, _ series: [Series]) -> ClosedRange<Double> {
    switch metric {
    case .network:
        let peak = series.compactMap { $0.peak }.max() ?? 0
        return 0...max(100_000, peak * 1.1)   // never zooms in past 100 KB/s
    case .temperature:
        return temperatureRange
    case .battery:
        let peak = series.compactMap { $0.peak }.max() ?? 0
        return 0...max(30, peak * 1.1)
    default:
        return 0...100
    }
}

// MARK: - Drawing helpers

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
    return NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: alpha)
}

// Single line of text, centred vertically on its capital letters so every font lines up.
@discardableResult
func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, align: NSTextAlignment = .left) -> CGFloat {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    var shown = text
    var width = (shown as NSString).size(withAttributes: attributes).width
    while width > rect.width + 0.5, shown.count > 2 {
        shown = String(shown.dropLast(shown.hasSuffix("…") ? 2 : 1)) + "…"
        width = (shown as NSString).size(withAttributes: attributes).width
    }
    let x: CGFloat
    switch align {
    case .right: x = rect.maxX - width
    case .center: x = rect.midX - width / 2
    default: x = rect.minX
    }
    let flipped = NSGraphicsContext.current?.isFlipped ?? false
    let baseline = rect.midY + (flipped ? font.capHeight / 2 : -font.capHeight / 2)
    (shown as NSString).draw(with: NSRect(x: x, y: baseline, width: 0, height: 0), options: [], attributes: attributes)
    return width
}

func drawLine(from: NSPoint, to: NSPoint, color: NSColor, width: CGFloat = 1, dash: [CGFloat] = []) {
    let line = NSBezierPath()
    line.move(to: from)
    line.line(to: to)
    line.lineWidth = width
    if !dash.isEmpty { line.setLineDash(dash, count: dash.count, phase: 0) }
    color.setStroke()
    line.stroke()
}

// Vertical gradient that ignores view flipping: `start` is painted at `y0`, `end` at `y1`.
func fillGradient(_ rect: NSRect, from start: NSColor, at y0: CGFloat, to end: NSColor, at y1: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: rect).addClip()
    NSGradient(starting: start, ending: end)?.draw(
        from: NSPoint(x: rect.minX, y: y0), to: NSPoint(x: rect.minX, y: y1),
        options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
    NSGraphicsContext.restoreGraphicsState()
}

func fraction(_ value: Double, _ range: ClosedRange<Double>) -> CGFloat {
    return CGFloat(min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound))))
}

// Unbroken runs of readings as points, newest at the right edge.
func graphPoints(_ item: Series, in rect: NSRect, range: ClosedRange<Double>) -> [[NSPoint]] {
    let step = rect.width / CGFloat(max(1, historyLength - 1))
    let offset = historyLength - item.values.count
    var runs: [[NSPoint]] = [[]]
    for (i, value) in item.values.enumerated() {
        guard let value = value else {
            if !runs[runs.count - 1].isEmpty { runs.append([]) }
            continue
        }
        runs[runs.count - 1].append(NSPoint(x: rect.minX + CGFloat(i + offset) * step,
                                            y: rect.minY + fraction(value, range) * rect.height))
    }
    return runs.filter { $0.count > 1 }
}

// MARK: - Theme: Silk wave

enum Theme {
    static let panelTop = rgb(38, 42, 64)
    static let panelBottom = rgb(22, 24, 38)
    static let label = rgb(195, 202, 232)
    static let value = rgb(244, 246, 255)
    static let heading = value
    static let appName = label
    static let rule = NSColor.white.withAlphaComponent(0.25)
    static let menuCaption = rgb(185, 193, 226)
    static let buttonBorder = NSColor.white.withAlphaComponent(0.45)
    static let buttonText = value
    static let buttonRadius: CGFloat = 12
    static let rowSize: CGFloat = 11.5
    static let rowsTop: CGFloat = 176
    static let menuCaptionSize: CGFloat = 7
    static let menuSmall: CGFloat = 8.5
    static let menuLarge: CGFloat = 11.5
    static let valueWidth: CGFloat = 34
    static let rateWidth: CGFloat = 38
    static let pairWidth: CGFloat = 48

    static let checkboxFont = NSFont.systemFont(ofSize: 11, weight: .light)   // Hiragino gets clipped in a checkbox

    static func font(_ size: CGFloat, bold: Bool) -> NSFont {
        return NSFont(name: bold ? "HiraginoSans-W5" : "HiraginoSans-W3", size: size)
            ?? NSFont.systemFont(ofSize: size, weight: bold ? .regular : .light)
    }
}

// MARK: - Graphs

func smoothPath(_ points: [NSPoint]) -> NSBezierPath {
    let path = NSBezierPath()
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    path.move(to: points[0])
    for i in 1..<points.count {
        let middle = (points[i - 1].x + points[i].x) / 2
        path.curve(to: points[i], controlPoint1: NSPoint(x: middle, y: points[i - 1].y),
                   controlPoint2: NSPoint(x: middle, y: points[i].y))
    }
    return path
}

// A coloured glow with a thin white core.
func drawSilk(_ series: [Series], in rect: NSRect, range: ClosedRange<Double>, scale: CGFloat, filled: Bool) {
    for item in series {
        for points in graphPoints(item, in: rect, range: range) {
            let path = smoothPath(points)
            if filled, let area = path.copy() as? NSBezierPath {
                area.line(to: NSPoint(x: points[points.count - 1].x, y: rect.minY))
                area.line(to: NSPoint(x: points[0].x, y: rect.minY))
                area.close()
                item.color.withAlphaComponent(0.14).setFill()
                area.fill()
            }
            path.lineWidth = 3.5 * scale
            item.color.withAlphaComponent(0.28).setStroke()
            path.stroke()
            if item.dashed { path.setLineDash([3 * scale, 3 * scale], count: 2, phase: 0) }
            path.lineWidth = 1.4 * scale
            item.color.setStroke()
            path.stroke()
            path.lineWidth = 0.5 * scale
            NSColor.white.withAlphaComponent(0.85).setStroke()
            path.stroke()
        }
    }
}

func drawMiniGraph(_ series: [Series], in rect: NSRect, range: ClosedRange<Double>, metric: Metric) {
    drawLine(from: NSPoint(x: rect.minX, y: rect.minY + 0.5), to: NSPoint(x: rect.maxX, y: rect.minY + 0.5),
             color: NSColor.labelColor.withAlphaComponent(0.3), width: 0.5)
    drawSilk(series, in: rect.insetBy(dx: 1, dy: 1.5), range: range, scale: 1, filled: false)
}

// MARK: - Menu bar

func menuBarImage(for metric: Metric, sampler: Sampler, appearance: NSAppearance) -> NSImage {
    let series = sampler.series(for: metric)
    let height: CGFloat = 22
    // Tinted captions only read well on a dark menu bar.
    let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

    let lines: [String]
    let textWidth: CGFloat
    var twoLines = true   // two equal lines, rather than a caption over a large number
    switch metric {
    case .network:
        lines = ["↓ " + shortRateText(series[0].latest), "↑ " + shortRateText(series[1].latest)]
        textWidth = Theme.rateWidth
    case .temperature:
        lines = ["CPU " + degreesText(series[0].latest), "GPU " + degreesText(series[1].latest)]
        textWidth = Theme.pairWidth
    case .battery:
        lines = ["SoC " + percentText(sampler.batteryInfo.charge), wattsText(series[0].latest)]
        textWidth = Theme.pairWidth
    default:
        lines = [metric == .memory ? "MEM" : metric.title, percentText(series[0].latest)]
        textWidth = Theme.valueWidth
        twoLines = false
    }

    let stacked = twoLines
    let image = NSImage(size: NSSize(width: textWidth + miniGraphWidth + 5, height: height), flipped: false) { _ in
        appearance.performAsCurrentDrawingAppearance {
            let caption = isDark ? Theme.menuCaption : NSColor.labelColor.withAlphaComponent(0.7)
            if stacked {
                drawText(lines[0], in: NSRect(x: 0, y: 11, width: textWidth, height: 10),
                         font: Theme.font(Theme.menuSmall, bold: true),
                         color: metric == .battery ? caption : .labelColor)
                drawText(lines[1], in: NSRect(x: 0, y: 1, width: textWidth, height: 10),
                         font: Theme.font(Theme.menuSmall, bold: true), color: .labelColor)
            } else {
                drawText(lines[0], in: NSRect(x: 0, y: 13, width: textWidth, height: 8),
                         font: Theme.font(Theme.menuCaptionSize, bold: true), color: caption)
                drawText(lines[1], in: NSRect(x: 0, y: 1, width: textWidth, height: 12),
                         font: Theme.font(Theme.menuLarge, bold: true), color: .labelColor)
            }
            drawMiniGraph(series, in: NSRect(x: textWidth + 3, y: 2, width: miniGraphWidth, height: 18),
                          range: graphRange(for: metric, series), metric: metric)
        }
        return true
    }
    image.isTemplate = false   // keep the colours
    return image
}

// MARK: - Dropdown controls

final class OutlineButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                 xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius)
        if isHighlighted {
            Theme.buttonBorder.withAlphaComponent(0.35).setFill()
            shape.fill()
        }
        Theme.buttonBorder.setStroke()
        shape.stroke()
        drawText(title, in: bounds, font: Theme.font(11, bold: false), color: Theme.buttonText, align: .center)
    }
}

// One icon in the row that switches between metrics.
final class TabButton: NSButton {
    let metric: Metric
    var isSelected = false { didSet { needsDisplay = true } }

    init(metric: Metric) {
        self.metric = metric
        super.init(frame: .zero)
        title = metric.title
        isBordered = false
        toolTip = metric.title
        setAccessibilityLabel(metric.title)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var symbol: String {
        switch metric {
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .gpu: return "square.stack.3d.up"
        case .network: return "arrow.up.arrow.down"
        case .temperature: return "thermometer.medium"
        case .battery: return "battery.75"
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = NSColor.white.withAlphaComponent(isSelected ? 1 : (isHighlighted ? 0.9 : 0.6))
        let style = NSImage.SymbolConfiguration(pointSize: isSelected ? 20 : 14, weight: .light)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        if let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(style) {
            let frame = NSRect(x: bounds.midX - icon.size.width / 2, y: 13 - icon.size.height / 2,
                               width: icon.size.width, height: icon.size.height)
            NSGraphicsContext.saveGraphicsState()
            if isSelected {
                let glow = NSShadow()
                glow.shadowColor = rgb(200, 212, 255, 0.9)
                glow.shadowBlurRadius = 7
                glow.set()
            }
            icon.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
        if isSelected {
            let name = metric == .temperature ? "Temps" : metric.title
            drawText(name, in: NSRect(x: 0, y: 29, width: bounds.width, height: 12),
                     font: Theme.font(9.5, bold: true), color: Theme.value, align: .center)
        }
    }
}


// MARK: - Dropdown

final class PanelView: NSView {
    static let width: CGFloat = 300
    private static let margin: CGFloat = 16
    private static let rowHeight: CGFloat = 18
    private static let maxDetailRows = 6

    let sampler: Sampler
    var metric: Metric = .cpu { didSet { resize() } }
    var apps: [(String, String)]?
    var onSelect: ((Metric) -> Void)?
    private let tabs = Metric.allCases.map { TabButton(metric: $0) }
    let loginButton = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
    let monitorButton = OutlineButton(title: "Activity Monitor", target: nil, action: nil)
    let quitButton = OutlineButton(title: "Quit", target: nil, action: nil)
    private let backdrop = NSView()

    private var inner: CGFloat { return PanelView.width - 2 * PanelView.margin }
    override var isFlipped: Bool { return true }

    init(sampler: Sampler) {
        self.sampler = sampler
        super.init(frame: NSRect(x: 0, y: 0, width: PanelView.width, height: 100))
        appearance = NSAppearance(named: .darkAqua)
        loginButton.controlSize = .small
        loginButton.attributedTitle = NSAttributedString(string: "Open at login", attributes: [
            .font: Theme.checkboxFont, .foregroundColor: Theme.value,
        ])
        for button in [loginButton, monitorButton, quitButton] { addSubview(button) }
        for tab in tabs {
            tab.target = self
            tab.action = #selector(pick(_:))
            addSubview(tab)
        }
        resize()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // Colours the popover's arrow to match the panel.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        backdrop.removeFromSuperview()
        guard let frameView = window?.contentView?.superview else { return }
        backdrop.frame = frameView.bounds
        backdrop.autoresizingMask = [.width, .height]
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = Theme.panelTop.cgColor
        frameView.addSubview(backdrop, positioned: .below, relativeTo: nil)
    }

    // The dropdown is only as tall as the open metric needs.
    private func resize() {
        let rows = min(PanelView.maxDetailRows, sampler.details(for: metric).count)
        let appSpace: CGFloat = TopApps.heading(for: metric) == nil
            ? 0 : 28 + CGFloat(appLimit) * PanelView.rowHeight
        let height = Theme.rowsTop + CGFloat(rows) * PanelView.rowHeight + appSpace + 56
        setFrameSize(NSSize(width: PanelView.width, height: height))
        let y = height - 36
        loginButton.frame = NSRect(x: PanelView.margin - 2, y: y, width: 110, height: 24)
        monitorButton.frame = NSRect(x: 132, y: y, width: 106, height: 24)
        quitButton.frame = NSRect(x: 244, y: y, width: 40, height: 24)
        let tabWidth = PanelView.width / CGFloat(tabs.count) - 2
        for (i, tab) in tabs.enumerated() {
            tab.isSelected = tab.metric == metric
            tab.frame = NSRect(x: 6 + CGFloat(i) * tabWidth, y: 10, width: tabWidth, height: 42)
        }
    }

    // The current reading. Metrics with two lines get a colour key beside each value.
    private func drawHeadline(in rect: NSRect, size: CGFloat, align: NSTextAlignment) {
        let series = sampler.series(for: metric)
        guard series.count > 1 else {
            let value = metric == .battery ? wattsText(series[0].latest) : percentText(series[0].latest)
            drawText(value, in: rect, font: Theme.font(size, bold: false), color: Theme.value, align: align)
            return
        }
        let font = Theme.font(12, bold: true)
        let parts = series.map { item -> String in
            metric == .network ? rateText(item.latest) : item.name + " " + degreesText(item.latest)
        }
        let widths = parts.map { ($0 as NSString).size(withAttributes: [.font: font]).width }
        let total = widths.reduce(0, +) + CGFloat(parts.count) * 18 + CGFloat(parts.count - 1) * 12
        var x = align == .right ? rect.maxX - total : rect.minX
        for (i, part) in parts.enumerated() {
            drawLine(from: NSPoint(x: x, y: rect.midY), to: NSPoint(x: x + 13, y: rect.midY),
                     color: series[i].color, width: 2.5, dash: series[i].dashed ? [3, 2] : [])
            drawText(part, in: NSRect(x: x + 18, y: rect.minY, width: widths[i] + 1, height: rect.height),
                     font: font, color: Theme.value)
            x += 18 + widths[i] + 12
        }
    }

    // Runs `body` with y pointing up inside `rect`.
    private func upright(_ rect: NSRect, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let flip = NSAffineTransform()
        flip.translateX(by: 0, yBy: rect.minY + rect.maxY)
        flip.scaleX(by: 1, yBy: -1)
        flip.concat()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawScale(x: CGFloat, y: CGFloat) {
        let top = graphRange(for: metric, sampler.series(for: metric)).upperBound
        let text: String
        switch metric {
        case .network: text = rateText(top)
        case .temperature: text = degreesText(top)
        case .battery: text = String(format: "%.0f W", top)
        default: text = "100%"
        }
        drawText(text, in: NSRect(x: x, y: y, width: 80, height: 12), font: Theme.font(9, bold: false), color: Theme.label)
    }

    @objc private func pick(_ sender: TabButton) { onSelect?(sender.metric) }

    private func drawTop() {
        fillGradient(bounds, from: Theme.panelTop, at: 0, to: Theme.panelBottom, at: bounds.maxY)
        let margin = PanelView.margin
        drawHeadline(in: NSRect(x: margin, y: 60, width: 200, height: 26), size: 23, align: .left)
        drawText("Last \(Int(Double(historyLength) * updateInterval / 60)) min",
                 in: NSRect(x: margin, y: 66, width: inner, height: 16),
                 font: Theme.font(9.5, bold: false), color: Theme.label, align: .right)

        let series = sampler.series(for: metric)
        let graph = NSRect(x: margin, y: 96, width: inner, height: 64)
        upright(graph) {
            // Faint echoes of the first line, drifting above it.
            for (squash, lift, alpha) in [(0.45, 0.26, 0.14), (0.7, 0.12, 0.26)] as [(CGFloat, CGFloat, CGFloat)] {
                for run in graphPoints(series[0], in: graph, range: graphRange(for: metric, series)) {
                    let echo = smoothPath(run.map {
                        NSPoint(x: $0.x, y: graph.minY + ($0.y - graph.minY) * squash + graph.height * lift)
                    })
                    echo.lineWidth = 0.6
                    NSColor.white.withAlphaComponent(alpha).setStroke()
                    echo.stroke()
                }
            }
            drawSilk(series, in: graph, range: graphRange(for: metric, series), scale: 1.7, filled: series.count == 1)
        }
        drawScale(x: margin, y: 92)

        let rule = NSBezierPath(rect: NSRect(x: margin, y: 168, width: inner, height: 0.7))
        NSGradient(starting: NSColor.white.withAlphaComponent(0.8), ending: NSColor.white.withAlphaComponent(0.1))?
            .draw(in: rule, angle: 0)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawTop()

        let margin = PanelView.margin
        let font = Theme.font(Theme.rowSize, bold: false)
        var y = Theme.rowsTop
        func row(_ left: String, _ right: String, _ color: NSColor) {
            let height = PanelView.rowHeight
            let used = drawText(right, in: NSRect(x: margin + 100, y: y, width: inner - 100, height: height),
                                font: font, color: Theme.value, align: .right)
            drawText(left, in: NSRect(x: margin, y: y, width: inner - used - 8, height: height), font: font, color: color)
            y += height
        }
        for (name, value) in sampler.details(for: metric).prefix(PanelView.maxDetailRows) { row(name, value, Theme.label) }

        if let heading = TopApps.heading(for: metric) {
            y += 8
            drawText(heading, in: NSRect(x: margin, y: y, width: inner, height: 18),
                     font: Theme.font(Theme.rowSize, bold: true), color: Theme.heading)
            y += 20
            if let apps = apps {
                if apps.isEmpty { row("Nothing active right now", "", Theme.appName) }
                for (name, value) in apps { row(name, value, Theme.appName) }
            } else {
                row("Loading…", "", Theme.appName)
            }
        }
        drawLine(from: NSPoint(x: margin, y: bounds.height - 46.5), to: NSPoint(x: margin + inner, y: bounds.height - 46.5),
                 color: Theme.rule)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let sampler = Sampler()
    private var items: [(metric: Metric, item: NSStatusItem)] = []
    private let popover = NSPopover()
    private var panel: PanelView!
    private var timer: Timer?
    private var fetching: Metric?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // New items appear to the left, so add in reverse to read CPU → Battery.
        for metric in Metric.allCases.reversed() {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.autosaveName = "MenuStats." + metric.rawValue
            item.button?.target = self
            item.button?.action = #selector(clicked(_:))
            item.button?.toolTip = metric.title
            item.button?.setAccessibilityLabel(metric.title)
            items.append((metric, item))
        }

        panel = PanelView(sampler: sampler)
        panel.loginButton.target = self
        panel.loginButton.action = #selector(toggleLogin)
        panel.monitorButton.target = self
        panel.monitorButton.action = #selector(openActivityMonitor)
        panel.quitButton.target = NSApp
        panel.quitButton.action = #selector(NSApplication.terminate(_:))
        let controller = NSViewController()
        controller.view = panel
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
        panel.onSelect = { [weak self] in self?.show($0) }

        tick()
        let timer = Timer(timeInterval: updateInterval, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = updateInterval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        sampler.sample()
        for (metric, item) in items {
            guard let button = item.button else { continue }
            button.image = menuBarImage(for: metric, sampler: sampler, appearance: button.effectiveAppearance)
        }
        if popover.isShown {
            panel.needsDisplay = true
            refreshApps()
        }
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        guard let metric = items.first(where: { $0.item.button === sender })?.metric else { return }
        if popover.isShown {
            popover.performClose(nil)
            if panel.metric == metric { return }
        }
        show(metric)
        panel.loginButton.state = SMAppService.mainApp.status == .enabled ? .on : .off
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }

    private func show(_ metric: Metric) {
        panel.metric = metric
        panel.apps = nil
        popover.contentSize = panel.frame.size
        panel.needsDisplay = true
        refreshApps()
    }

    private func refreshApps() {
        let metric = panel.metric
        guard TopApps.heading(for: metric) != nil, fetching != metric else { return }
        fetching = metric
        DispatchQueue.global(qos: .utility).async {
            let apps = TopApps.fetch(for: metric)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.fetching == metric { self.fetching = nil }
                guard self.panel.metric == metric else { return }
                self.panel.apps = apps
                self.panel.needsDisplay = true
            }
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
        panel.loginButton.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
        popover.performClose(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no Dock icon
app.run()
