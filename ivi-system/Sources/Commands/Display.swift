import ArgumentParser
import CoreGraphics
import Foundation
import IOKit
import DDCBridge

// Standard DDC addresses
private let DDC_ADDR_STANDARD: UInt32 = 0x37  // USB-C / DisplayPort
private let DDC_ADDR_HDMI_M1:  UInt32 = 0xB7  // M1 HDMI (MCDP29xx converter)
private let DDC_DATA_ADDR:     UInt32 = 0x51
private let VCP_BRIGHTNESS:    UInt8  = 0x10
private let DDC_READ_RETRIES   = 5
private let DDC_WRITE_CYCLES   = 3

// Built-in display brightness (private Apple API)
@_silgen_name("DisplayServicesGetBrightness")
private func DisplayServicesGetBrightness(_ display: CGDirectDisplayID, _ brightness: UnsafeMutablePointer<Float>) -> Int32

@_silgen_name("DisplayServicesSetBrightness")
private func DisplayServicesSetBrightness(_ display: CGDirectDisplayID, _ brightness: Float) -> Int32

struct Display: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Display brightness control.",
        subcommands: [Get.self, Set.self, List.self]
    )
}

// MARK: - Subcommands

extension Display {

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Get brightness for all displays.")

        mutating func run() throws {
            var found = false

            if let brightness = getBuiltinBrightness() {
                print("Built-in: \(brightness)%")
                found = true
            }

            if let ext = findExternalDDC() {
                found = true
                if let value = ddcReadBrightness(service: ext.service, address: ext.address) {
                    print("\(ext.name): \(value)%")
                } else {
                    print("\(ext.name): connected, DDC write works but read unavailable")
                }
            } else if getCGExternalCount() > 0 {
                let name = resolveExternalDisplayName() ?? "External"
                print("\(name): connected but DDC not available")
                found = true
            }

            if !found {
                throw ExitError("No displays found.")
            }
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Set display brightness (0-100).")

        @Argument(help: "Brightness level 0-100.")
        var level: Int

        @Argument(help: "Display name: 'builtin' or omit for auto.")
        var name: String?

        mutating func run() throws {
            guard (0...100).contains(level) else {
                throw ValidationError("Brightness must be 0-100.")
            }

            if let name = name, name.lowercased().hasPrefix("built") {
                try setBuiltinBrightness(level)
                return
            }

            // Auto-target: prefer external DDC, fall back to built-in
            if let ext = findExternalDDC() {
                try setExternalBrightness(ext, level: level)
            } else if getCGExternalCount() > 0 {
                let name = resolveExternalDisplayName() ?? "External"
                throw ExitError("\(name): connected but DDC not available. Monitor or connection does not support DDC.")
            } else {
                try setBuiltinBrightness(level)
            }
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List all displays with brightness and DDC status.")

        mutating func run() throws {
            var found = false

            if let builtinID = getBuiltinDisplayID() {
                found = true
                let brightness = getBuiltinBrightness()
                let brightnessStr = brightness != nil ? "\(brightness!)%" : "unavailable"
                let mode = CGDisplayCopyDisplayMode(builtinID)
                let res = mode != nil ? "\(mode!.pixelWidth)x\(mode!.pixelHeight)" : "unknown"
                print("Built-in — brightness: \(brightnessStr), resolution: \(res)")
            }

            if let ext = findExternalDDC() {
                found = true
                if let value = ddcReadBrightness(service: ext.service, address: ext.address) {
                    print("\(ext.name) — brightness: \(value)%, DDC: yes (addr 0x\(String(ext.address, radix: 16)))")
                } else {
                    print("\(ext.name) — brightness: write-only, DDC: yes (addr 0x\(String(ext.address, radix: 16)))")
                }
            } else if getCGExternalCount() > 0 {
                let name = resolveExternalDisplayName() ?? "External"
                print("\(name) — DDC: no")
                found = true
            }

            if !found {
                throw ExitError("No displays found.")
            }
        }
    }
}

// MARK: - DDC I2C implementation

private struct ExternalDDC {
    let name: String
    let service: AnyObject  // IOAVService (CFTypeRef)
    let address: UInt32     // 0x37 or 0xB7
}

/// Try to find a working DDC connection to an external display.
/// Tests M1 HDMI address (0xB7) first, then standard (0x37).
private func findExternalDDC() -> ExternalDDC? {
    guard let serviceUnmanaged = IOAVServiceCreate(kCFAllocatorDefault) else { return nil }
    let service = serviceUnmanaged.takeRetainedValue()

    let name = resolveExternalDisplayName() ?? "External"

    // Try M1 HDMI address first (MCDP29xx converter chip).
    // On M1 HDMI, 0x37 also responds on I2C but DDC commands are ignored.
    // 0xB7 only exists on M1 HDMI hardware, so if it responds, use it.
    if ddcProbe(service: service, address: DDC_ADDR_HDMI_M1) {
        return ExternalDDC(name: name, service: service, address: DDC_ADDR_HDMI_M1)
    }

    // Standard DDC address (USB-C / DisplayPort / M2 Pro+ HDMI)
    if ddcProbe(service: service, address: DDC_ADDR_STANDARD) {
        return ExternalDDC(name: name, service: service, address: DDC_ADDR_STANDARD)
    }

    return nil
}

/// Probe whether DDC works at a given address.
private func ddcProbe(service: AnyObject, address: UInt32) -> Bool {
    var data: [UInt8] = [0x82, 0x01, VCP_BRIGHTNESS, 0]
    data[3] = 0x6E ^ data[0] ^ data[1] ^ data[2]

    let wr = IOAVServiceWriteI2C(service, address, DDC_DATA_ADDR, &data, 4)
    guard wr == kIOReturnSuccess else { return false }

    usleep(50000)

    var reply = [UInt8](repeating: 0, count: 12)
    let rd = IOAVServiceReadI2C(service, address, DDC_DATA_ADDR, &reply, 12)
    guard rd == kIOReturnSuccess else { return false }

    // Check for non-empty response. Empty DDC frame = repeating 3-byte pattern.
    let hasData = reply[3] != reply[0] || reply[4] != reply[1] || reply[5] != reply[2]
    return hasData
}

/// Write DDC VCP brightness value (0-100).
private func ddcWriteBrightness(service: AnyObject, address: UInt32, value: UInt8) -> Bool {
    var data: [UInt8] = [0x84, 0x03, VCP_BRIGHTNESS, 0x00, value, 0]
    data[5] = 0x6E ^ 0x51 ^ data[0] ^ data[1] ^ data[2] ^ data[3] ^ data[4]

    for _ in 0..<DDC_WRITE_CYCLES {
        usleep(10000)
        let r = IOAVServiceWriteI2C(service, address, DDC_DATA_ADDR, &data, 6)
        if r != kIOReturnSuccess { return false }
    }
    return true
}

/// Read DDC brightness with retries. Returns 0-100 or nil.
private func ddcReadBrightness(service: AnyObject, address: UInt32) -> Int? {
    for attempt in 0..<DDC_READ_RETRIES {
        // Send "get VCP" request
        var data: [UInt8] = [0x82, 0x01, VCP_BRIGHTNESS, 0]
        data[3] = 0x6E ^ data[0] ^ data[1] ^ data[2]

        let wr = IOAVServiceWriteI2C(service, address, DDC_DATA_ADDR, &data, 4)
        guard wr == kIOReturnSuccess else { continue }

        // Longer delay on later attempts
        usleep(UInt32(50000 + attempt * 30000))

        var reply = [UInt8](repeating: 0, count: 12)
        let rd = IOAVServiceReadI2C(service, address, DDC_DATA_ADDR, &reply, 12)
        guard rd == kIOReturnSuccess else { continue }

        // Standard DDC reply: byte[2] == 0x02, byte[3] == 0x00 (no error)
        if reply[2] == 0x02 && reply[3] == 0x00 {
            let max = (UInt16(reply[6]) << 8) | UInt16(reply[7])
            let cur = (UInt16(reply[8]) << 8) | UInt16(reply[9])
            if max > 0 {
                return clamp(Int(round(Double(cur) / Double(max) * 100)), 0, 100)
            }
            return clamp(Int(cur), 0, 100)
        }

        // MCDP29xx fallback: non-standard reply, try single-byte parsing (m1ddc style)
        let maxByte = reply[7]
        let curByte = reply[9]
        if maxByte > 0 && curByte <= maxByte {
            return clamp(Int(round(Double(curByte) / Double(maxByte) * 100)), 0, 100)
        }
    }

    return nil
}

// MARK: - External display helpers

private func setExternalBrightness(_ ext: ExternalDDC, level: Int) throws {
    guard ddcWriteBrightness(service: ext.service, address: ext.address, value: UInt8(level)) else {
        throw ExitError("\(ext.name): DDC write failed. Could not set brightness.")
    }
    print("\(ext.name): \(level)%")
}

/// Resolve external display product name via CoreDisplay, with retry.
private func resolveExternalDisplayName() -> String? {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    guard count > 0 else { return nil }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)

    for id in ids.prefix(Int(count)) {
        guard CGDisplayIsBuiltin(id) == 0 else { continue }

        // Try up to 3 times — CoreDisplay can be intermittent
        for _ in 0..<3 {
            if let infoUnmanaged = CoreDisplay_DisplayCreateInfoDictionary(id) {
                let dict = infoUnmanaged.takeRetainedValue() as NSDictionary
                if let names = dict[kDisplayProductName] as? NSDictionary,
                   let name = names.allValues.first as? String, !name.isEmpty {
                    return name
                }
            }
            usleep(10000)
        }
    }
    return nil
}

// MARK: - Built-in display helpers

private func getBuiltinDisplayID() -> CGDirectDisplayID? {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    guard count > 0 else { return nil }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    return ids.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 })
}

private func getBuiltinBrightness() -> Int? {
    guard let id = getBuiltinDisplayID() else { return nil }
    var brightness: Float = 0
    let result = DisplayServicesGetBrightness(id, &brightness)
    return result == 0 ? Int(round(brightness * 100)) : nil
}

private func setBuiltinBrightness(_ level: Int) throws {
    guard let id = getBuiltinDisplayID() else {
        throw ExitError("No built-in display found.")
    }
    let result = DisplayServicesSetBrightness(id, Float(level) / 100.0)
    guard result == 0 else {
        throw ExitError("Built-in display: could not set brightness.")
    }
    print("Built-in: \(level)%")
}

private func getCGExternalCount() -> Int {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    guard count > 0 else { return 0 }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    return ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }.count
}

private func clamp(_ value: Int, _ low: Int, _ high: Int) -> Int {
    min(max(value, low), high)
}
