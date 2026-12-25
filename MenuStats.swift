// MenuStats: live CPU, memory, GPU, network, temperature and battery displays for the menu bar.
// Build with ./build.sh (needs Apple's Command Line Tools, not full Xcode).

import Cocoa
import IOKit
import IOKit.ps
import ServiceManagement

// MARK: - Settings you may want to change

let updateInterval: TimeInterval = 2      // seconds between readings
let historyLength = 60                    // readings kept per graph (60 x 2 s = 2 min)
let miniGraphWidth: CGFloat = 30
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

// MARK: - Drawing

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

func drawGraph(_ series: [Series], in rect: NSRect, range: ClosedRange<Double>, lineWidth: CGFloat) {
    NSColor.labelColor.withAlphaComponent(0.10).setFill()
    NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()

    let area = rect.insetBy(dx: 1, dy: 1)
    let step = area.width / CGFloat(max(1, historyLength - 1))
    let span = range.upperBound - range.lowerBound

    for item in series {
        let offset = historyLength - item.values.count   // newest reading at the right edge
        var segments: [[NSPoint]] = [[]]
        for (i, value) in item.values.enumerated() {
            guard let value = value else {
                if !segments[segments.count - 1].isEmpty { segments.append([]) }
                continue
            }
            let fraction = min(1, max(0, (value - range.lowerBound) / span))
            segments[segments.count - 1].append(
                NSPoint(x: area.minX + CGFloat(i + offset) * step, y: area.minY + CGFloat(fraction) * area.height))
        }
        for points in segments where points.count > 1 {
            let line = NSBezierPath()
            line.move(to: points[0])
            for point in points.dropFirst() { line.line(to: point) }

            if series.count == 1, let fill = line.copy() as? NSBezierPath {
                fill.line(to: NSPoint(x: points[points.count - 1].x, y: area.minY))
                fill.line(to: NSPoint(x: points[0].x, y: area.minY))
                fill.close()
                item.color.withAlphaComponent(0.30).setFill()
                fill.fill()
            }
            line.lineWidth = lineWidth
            line.lineJoinStyle = .round
            if item.dashed { line.setLineDash([3, 2], count: 2, phase: 0) }
            item.color.setStroke()
            line.stroke()
        }
    }
}

func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, align: NSTextAlignment = .left) {
    let style = NSMutableParagraphStyle()
    style.alignment = align
    style.lineBreakMode = .byTruncatingTail
    (text as NSString).draw(in: rect, withAttributes: [
        .font: font, .foregroundColor: color, .paragraphStyle: style,
    ])
}

func menuBarImage(for metric: Metric, sampler: Sampler, appearance: NSAppearance) -> NSImage {
    let series = sampler.series(for: metric)
    let small = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
    let caption = NSFont.systemFont(ofSize: 7.5, weight: .semibold)
    let large = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    let height: CGFloat = 22

    let lines: [String]
    let textWidth: CGFloat
    var twoLines = true   // two equal lines, rather than a caption over a large number
    switch metric {
    case .network:
        lines = ["↓ " + shortRateText(series[0].latest), "↑ " + shortRateText(series[1].latest)]
        textWidth = 37
    case .temperature:
        lines = ["CPU " + degreesText(series[0].latest), "GPU " + degreesText(series[1].latest)]
        textWidth = 45
    case .battery:
        lines = ["SoC " + percentText(sampler.batteryInfo.charge), wattsText(series[0].latest)]
        textWidth = 48
    default:
        lines = [metric == .memory ? "MEM" : metric.title, percentText(series[0].latest)]
        textWidth = 32
        twoLines = false
    }

    let stacked = twoLines
    let image = NSImage(size: NSSize(width: textWidth + miniGraphWidth + 3, height: height), flipped: false) { _ in
        appearance.performAsCurrentDrawingAppearance {
            if !stacked {
                drawText(lines[0], in: NSRect(x: 0, y: 12, width: textWidth, height: 10),
                         font: caption, color: NSColor.labelColor.withAlphaComponent(0.7))
                drawText(lines[1], in: NSRect(x: 0, y: 0, width: textWidth, height: 14),
                         font: large, color: .labelColor)
            } else {
                drawText(lines[0], in: NSRect(x: 0, y: 11, width: textWidth, height: 11),
                         font: small, color: .labelColor)
                drawText(lines[1], in: NSRect(x: 0, y: 0, width: textWidth, height: 11),
                         font: small, color: .labelColor)
            }
            drawGraph(series, in: NSRect(x: textWidth + 2, y: 3, width: miniGraphWidth, height: 16),
                      range: graphRange(for: metric, series), lineWidth: 1)
        }
        return true
    }
    image.isTemplate = false   // keep the colours
    return image
}

// MARK: - Dropdown

final class PanelView: NSView {
    static let width: CGFloat = 300
    private static let maxDetailRows = 6

    let sampler: Sampler
    var metric: Metric = .cpu { didSet { resize() } }
    var apps: [(String, String)]?
    let loginButton = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
    let monitorButton = NSButton(title: "Activity Monitor", target: nil, action: nil)
    let quitButton = NSButton(title: "Quit", target: nil, action: nil)

    override var isFlipped: Bool { return true }

    init(sampler: Sampler) {
        self.sampler = sampler
        super.init(frame: NSRect(x: 0, y: 0, width: PanelView.width, height: 100))
        for button in [loginButton, monitorButton, quitButton] {
            button.controlSize = .small
            button.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
            addSubview(button)
        }
        monitorButton.bezelStyle = .rounded
        quitButton.bezelStyle = .rounded
        resize()
    }

    // The dropdown is only as tall as the open metric needs.
    private func resize() {
        let rows = min(PanelView.maxDetailRows, sampler.details(for: metric).count)
        let appSpace: CGFloat = TopApps.heading(for: metric) == nil ? 0 : 30 + CGFloat(appLimit) * 18
        let height = 176 + CGFloat(rows) * 18 + appSpace + 50
        setFrameSize(NSSize(width: PanelView.width, height: height))
        let y = height - 36
        loginButton.frame = NSRect(x: 12, y: y, width: 110, height: 24)
        monitorButton.frame = NSRect(x: 122, y: y, width: 112, height: 24)
        quitButton.frame = NSRect(x: 236, y: y, width: 54, height: 24)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let inner = PanelView.width - 28
        let body = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let bold = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let tiny = NSFont.systemFont(ofSize: 10)
        let series = sampler.series(for: metric)
        let range = graphRange(for: metric, series)

        drawText(metric.title, in: NSRect(x: 14, y: 12, width: inner, height: 20),
                 font: NSFont.systemFont(ofSize: 14, weight: .semibold), color: .labelColor)

        // The graph helper expects y pointing up, so flip just this region.
        let graph = NSRect(x: 14, y: 40, width: inner, height: 110)
        NSGraphicsContext.saveGraphicsState()
        let flip = NSAffineTransform()
        flip.translateX(by: 0, yBy: graph.minY + graph.maxY)
        flip.scaleX(by: 1, yBy: -1)
        flip.concat()
        drawGraph(series, in: graph, range: range, lineWidth: 1.5)
        NSGraphicsContext.restoreGraphicsState()

        let scale: String
        switch metric {
        case .network: scale = rateText(range.upperBound)
        case .temperature: scale = degreesText(range.upperBound)
        case .battery: scale = String(format: "%.0f W", range.upperBound)
        default: scale = "100%"
        }
        drawText(scale, in: NSRect(x: 18, y: 42, width: 100, height: 14), font: tiny, color: .secondaryLabelColor)

        // Legend and time span
        var x: CGFloat = 14
        if series.count > 1 {
            for item in series {
                let key = NSBezierPath()
                key.move(to: NSPoint(x: x, y: 161))
                key.line(to: NSPoint(x: x + 16, y: 161))
                key.lineWidth = 2
                if item.dashed { key.setLineDash([3, 2], count: 2, phase: 0) }
                item.color.setStroke()
                key.stroke()
                drawText(item.name, in: NSRect(x: x + 20, y: 154, width: 60, height: 14), font: tiny, color: .labelColor)
                x += 84
            }
        }
        drawText("Last \(Int(Double(historyLength) * updateInterval / 60)) min",
                 in: NSRect(x: 14, y: 154, width: inner, height: 14), font: tiny, color: .secondaryLabelColor, align: .right)

        var y: CGFloat = 176
        func row(_ left: String, _ right: String) {
            drawText(left, in: NSRect(x: 14, y: y, width: 165, height: 17), font: body, color: .secondaryLabelColor)
            drawText(right, in: NSRect(x: 14 + inner - 150, y: y, width: 150, height: 17),
                     font: body, color: .labelColor, align: .right)
            y += 18
        }
        for (name, value) in sampler.details(for: metric).prefix(PanelView.maxDetailRows) { row(name, value) }

        guard let heading = TopApps.heading(for: metric) else { return }
        y += 10
        drawText(heading, in: NSRect(x: 14, y: y, width: inner, height: 17), font: bold, color: .labelColor)
        y += 20
        if let apps = apps {
            if apps.isEmpty { row("Nothing active right now", "") }
            for (name, value) in apps { row(name, value) }
        } else {
            row("Loading…", "")
        }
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
        panel.metric = metric
        panel.apps = nil
        popover.contentSize = panel.frame.size
        panel.loginButton.state = SMAppService.mainApp.status == .enabled ? .on : .off
        panel.needsDisplay = true
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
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
