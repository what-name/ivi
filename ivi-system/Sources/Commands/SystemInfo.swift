import ArgumentParser
import CoreGraphics
import Foundation
import IOKit.ps
import SystemConfiguration

struct SystemInfo: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "system-info",
        abstract: "System information."
    )

    mutating func run() throws {
        // macOS version
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let osString = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"
        let build = sysctlString("kern.osversion") ?? "unknown"
        print("macOS: \(osString) (\(build))")

        // Hardware
        let cpu = sysctlString("machdep.cpu.brand_string") ?? "unknown"
        let cores = ProcessInfo.processInfo.processorCount
        let activeCores = ProcessInfo.processInfo.activeProcessorCount
        print("CPU: \(cpu.trimmingCharacters(in: .whitespaces))")
        print("Cores: \(activeCores) active / \(cores) total")

        // RAM
        let totalRAM = ProcessInfo.processInfo.physicalMemory
        let totalGB = Double(totalRAM) / 1_073_741_824
        let usedGB = getUsedMemoryGB()
        if let used = usedGB {
            print("RAM: \(String(format: "%.1f", used)) / \(String(format: "%.0f", totalGB)) GB used")
        } else {
            print("RAM: \(String(format: "%.0f", totalGB)) GB total")
        }

        // Disk
        if let (total, free) = getDiskSpace() {
            let totalDisk = String(format: "%.0f", total)
            let freeDisk = String(format: "%.0f", free)
            print("Disk: \(freeDisk) / \(totalDisk) GB free")
        }

        // Battery
        if let battery = getBatteryInfo() {
            var parts = ["Battery: \(battery.level)%"]
            if battery.charging { parts.append("charging") }
            if battery.acPower { parts.append("on AC") } else { parts.append("on battery") }
            if let timeRemaining = battery.timeRemaining {
                let hours = timeRemaining / 60
                let mins = timeRemaining % 60
                if hours > 0 {
                    parts.append("\(hours)h \(mins)m remaining")
                } else {
                    parts.append("\(mins)m remaining")
                }
            }
            print(parts.joined(separator: ", "))

            // Battery health
            if let health = getBatteryHealth() {
                print("Battery health: \(health.healthPercent)%, \(health.cycleCount) cycles (design: \(health.designCapacity) mAh, current max: \(health.currentMaxCapacity) mAh)")
            }
        }

        // Displays
        let displays = getDisplayInfo()
        if !displays.isEmpty {
            for display in displays {
                print("Display: \(display)")
            }
        }

        // Uptime
        let uptimeSeconds = ProcessInfo.processInfo.systemUptime
        let uptimeHours = Int(uptimeSeconds) / 3600
        let uptimeMins = (Int(uptimeSeconds) % 3600) / 60
        if uptimeHours >= 24 {
            let days = uptimeHours / 24
            let remainingHours = uptimeHours % 24
            print("Uptime: \(days)d \(remainingHours)h \(uptimeMins)m")
        } else {
            print("Uptime: \(uptimeHours)h \(uptimeMins)m")
        }

        // Thermal
        let thermal = ProcessInfo.processInfo.thermalState
        let thermalString: String
        switch thermal {
        case .nominal: thermalString = "nominal"
        case .fair: thermalString = "fair"
        case .serious: thermalString = "serious"
        case .critical: thermalString = "critical"
        @unknown default: thermalString = "unknown"
        }
        print("Thermal: \(thermalString)")

        // Hostname
        let hostname = sysctlString("kern.hostname") ?? ProcessInfo.processInfo.hostName
        let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? hostname
        print("Hostname: \(computerName)")

        // Network
        if let ip = getLocalIP() {
            print("Local IP: \(ip)")
        }

        // User
        print("User: \(NSUserName())")

        // Top processes by CPU
        if let top = getTopProcesses() {
            let totalCPU = cores * 100
            print("Top processes (100% = one core, \(totalCPU)% = all \(cores) cores):")
            for proc in top {
                print("  \(proc)")
            }
        }
    }
}

// MARK: - sysctl helper

private func sysctlString(_ name: String) -> String? {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    guard size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    sysctlbyname(name, &buffer, &size, nil, 0)
    return String(cString: buffer)
}

// MARK: - Memory

private func getUsedMemoryGB() -> Double? {
    // Match Activity Monitor: Used = App Memory + Wired + Compressed
    // App Memory = (internal - purgeable), Wired = wire_count, Compressed = compressor_page_count
    // internal = active + inactive + speculative + throttled + compressor - (wired + compressor overlap)
    // Simplification: used = active + wired + compressed + inactive + speculative - purgeable - (cached files)
    // Actually: Activity Monitor "Memory Used" = total - cached files - free
    // Where cached files = purgeable + external pages (file-backed inactive)
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    let pageSize = Double(vm_kernel_page_size)

    // App memory (internal pages minus purgeable)
    let appMemory = (Double(stats.internal_page_count) - Double(stats.purgeable_count)) * pageSize
    // Wired (kernel, not swappable)
    let wired = Double(stats.wire_count) * pageSize
    // Compressed
    let compressed = Double(stats.compressor_page_count) * pageSize

    let used = appMemory + wired + compressed
    return max(used / 1_073_741_824, 0)
}

// MARK: - Disk

private func getDiskSpace() -> (totalGB: Double, freeGB: Double)? {
    guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/") else { return nil }
    guard let total = attrs[.systemSize] as? Int64,
          let free = attrs[.systemFreeSize] as? Int64 else { return nil }
    return (Double(total) / 1_073_741_824, Double(free) / 1_073_741_824)
}

// MARK: - Battery

struct BatteryInfo {
    let level: Int
    let charging: Bool
    let acPower: Bool
    let timeRemaining: Int? // minutes
}

private func getBatteryInfo() -> BatteryInfo? {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [Any],
          let first = sources.first,
          let desc = IOPSGetPowerSourceDescription(snapshot, first as CFTypeRef)?.takeUnretainedValue() as? [String: Any]
    else { return nil }

    let level = desc[kIOPSCurrentCapacityKey] as? Int ?? 0
    let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
    let powerSource = desc[kIOPSPowerSourceStateKey] as? String
    let acPower = powerSource == kIOPSACPowerValue

    var timeRemaining: Int? = nil
    let timeToEmpty = desc[kIOPSTimeToEmptyKey] as? Int
    let timeToFull = desc[kIOPSTimeToFullChargeKey] as? Int
    if charging, let ttf = timeToFull, ttf > 0 {
        timeRemaining = ttf
    } else if !charging, let tte = timeToEmpty, tte > 0 {
        timeRemaining = tte
    }

    return BatteryInfo(level: level, charging: charging, acPower: acPower, timeRemaining: timeRemaining)
}

// MARK: - Battery health

struct BatteryHealth {
    let cycleCount: Int
    let designCapacity: Int
    let currentMaxCapacity: Int
    let healthPercent: Int
}

private func getBatteryHealth() -> BatteryHealth? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }

    func getInt(_ key: String) -> Int? {
        guard let ref = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else { return nil }
        return ref.takeRetainedValue() as? Int
    }

    guard let cycleCount = getInt("CycleCount"),
          let designCapacity = getInt("DesignCapacity"),
          let currentMax = getInt("AppleRawMaxCapacity") else { return nil }

    let healthPercent = designCapacity > 0 ? Int(round(Double(currentMax) / Double(designCapacity) * 100)) : 0
    return BatteryHealth(cycleCount: cycleCount, designCapacity: designCapacity, currentMaxCapacity: currentMax, healthPercent: healthPercent)
}

// MARK: - Displays

private func getDisplayInfo() -> [String] {
    var displayCount: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &displayCount)
    guard displayCount > 0 else { return [] }

    var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
    CGGetActiveDisplayList(displayCount, &displays, &displayCount)

    return displays.compactMap { displayID in
        let isBuiltin = CGDisplayIsBuiltin(displayID) != 0
        let typeStr = isBuiltin ? "built-in" : "external"

        // Get real hardware pixels from the display mode
        guard let mode = CGDisplayCopyDisplayMode(displayID) else {
            let width = CGDisplayPixelsWide(displayID)
            let height = CGDisplayPixelsHigh(displayID)
            return "\(width)x\(height) (\(typeStr))"
        }

        let pixelWidth = mode.pixelWidth
        let pixelHeight = mode.pixelHeight
        let logicalWidth = mode.width
        let logicalHeight = mode.height

        let scaleFactor = logicalWidth > 0 ? pixelWidth / logicalWidth : 1
        let retinaStr = scaleFactor > 1 ? " @\(scaleFactor)x Retina" : ""

        return "\(pixelWidth)x\(pixelHeight)\(retinaStr) (\(typeStr))"
    }
}

// MARK: - Top processes

private func getTopProcesses() -> [String]? {
    let pipe = Pipe()
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/ps")
    task.arguments = ["-eo", "pcpu,pmem,comm", "-r"]
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return nil }

    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()

    guard let output = String(data: data, encoding: .utf8) else { return nil }

    let lines = output.components(separatedBy: "\n").dropFirst() // skip header
    var results: [String] = []
    for line in lines.prefix(8) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }
        let cols = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard cols.count >= 3 else { continue }
        let cpu = String(cols[0])
        let mem = String(cols[1])
        let fullCommand = String(cols[2])

        // Get just the binary name
        let name: String
        if let lastSlash = fullCommand.lastIndex(of: "/") {
            name = String(fullCommand[fullCommand.index(after: lastSlash)...])
        } else {
            name = fullCommand
        }

        guard let cpuVal = Double(cpu), cpuVal > 0.5 else { continue }
        results.append("\(name) — CPU: \(cpu)%, MEM: \(mem)%")
    }
    return results.isEmpty ? nil : results
}

// MARK: - Network

private func getLocalIP() -> String? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }

    for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let interface = ptr.pointee
        let family = interface.ifa_addr.pointee.sa_family
        guard family == UInt8(AF_INET) else { continue } // IPv4 only

        let name = String(cString: interface.ifa_name)
        // Prefer en0 (WiFi) or en1, skip lo0 and others
        guard name.hasPrefix("en") else { continue }

        var addr = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = getnameinfo(
            interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
            &addr, socklen_t(addr.count),
            nil, 0, NI_NUMERICHOST
        )
        if result == 0 {
            return String(cString: addr)
        }
    }
    return nil
}
