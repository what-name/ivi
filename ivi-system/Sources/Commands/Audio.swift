import ArgumentParser
import CoreAudio

struct Audio: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "System audio control.",
        subcommands: [Get.self, Set.self, Mute.self, Devices.self, Output.self, Input.self, InputVolume.self]
    )
}

// MARK: - CoreAudio helpers

private func getDefaultDevice(input: Bool) -> AudioDeviceID? {
    var deviceID = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address, 0, nil, &size, &deviceID
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
    return deviceID
}

private func setDefaultDevice(_ deviceID: AudioDeviceID, input: Bool) -> Bool {
    var id = deviceID
    let size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectSetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address, 0, nil, size, &id
    )
    return status == noErr
}

private func getDeviceStringProperty(_ device: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
    guard status == noErr, let cf = value else { return nil }
    return cf.takeUnretainedValue() as String
}

private func getDeviceName(_ device: AudioDeviceID) -> String? {
    getDeviceStringProperty(device, selector: kAudioDevicePropertyDeviceNameCFString)
}

private func getDeviceUID(_ device: AudioDeviceID) -> String? {
    getDeviceStringProperty(device, selector: kAudioDevicePropertyDeviceUID)
}

private func deviceHasChannels(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    let status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
    guard status == noErr, size > 0 else { return false }

    let bufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: Int(size))
    defer { bufferList.deallocate() }
    let status2 = AudioObjectGetPropertyData(device, &address, 0, nil, &size, bufferList)
    guard status2 == noErr else { return false }

    let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
    for buffer in buffers {
        if buffer.mNumberChannels > 0 { return true }
    }
    return false
}

struct AudioDeviceInfo {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let hasInput: Bool
    let hasOutput: Bool
}

private func getAllDevices() -> [AudioDeviceInfo] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)

    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs)

    return deviceIDs.compactMap { id in
        guard let name = getDeviceName(id), let uid = getDeviceUID(id) else { return nil }
        let hasInput = deviceHasChannels(id, scope: kAudioObjectPropertyScopeInput)
        let hasOutput = deviceHasChannels(id, scope: kAudioObjectPropertyScopeOutput)
        guard hasInput || hasOutput else { return nil }
        return AudioDeviceInfo(id: id, name: name, uid: uid, hasInput: hasInput, hasOutput: hasOutput)
    }
}

private func findDevice(named query: String, requireOutput: Bool = false, requireInput: Bool = false) -> AudioDeviceInfo? {
    let devices = getAllDevices()
    let lowered = query.lowercased()
    return devices.first { device in
        let nameMatch = device.name.lowercased().contains(lowered)
        let typeMatch = (!requireOutput || device.hasOutput) && (!requireInput || device.hasInput)
        return nameMatch && typeMatch
    }
}

private func getVolume(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Float32? {
    var volume: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume)
    guard status == noErr else { return nil }
    return volume
}

private func setVolume(_ device: AudioDeviceID, _ value: Float32, scope: AudioObjectPropertyScope) -> Bool {
    var volume = value
    let size = UInt32(MemoryLayout<Float32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectSetPropertyData(device, &address, 0, nil, size, &volume)
    return status == noErr
}

private func getMuted(_ device: AudioDeviceID) -> Bool? {
    var muted: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted)
    guard status == noErr else { return nil }
    return muted != 0
}

private func setMuted(_ device: AudioDeviceID, _ mute: Bool) -> Bool {
    var muted: UInt32 = mute ? 1 : 0
    let size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectSetPropertyData(device, &address, 0, nil, size, &muted)
    return status == noErr
}

// MARK: - Subcommands

extension Audio {

    // ivi-system audio get → full status
    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Get audio status."
        )

        mutating func run() throws {
            guard let outputDevice = getDefaultDevice(input: false),
                  let outputName = getDeviceName(outputDevice) else {
                throw ExitError("Could not find default output device.")
            }
            let volume = getVolume(outputDevice, scope: kAudioObjectPropertyScopeOutput)
                .map { Int(round($0 * 100)) } ?? 0
            let muted = getMuted(outputDevice) ?? false

            let inputDevice = getDefaultDevice(input: true)
            let inputName = inputDevice.flatMap { getDeviceName($0) } ?? "none"
            let inputVol = inputDevice.flatMap { getVolume($0, scope: kAudioObjectPropertyScopeInput) }
                .map { Int(round($0 * 100)) }

            print("Volume: \(volume), Muted: \(muted ? "yes" : "no")")
            print("Output: \(outputName)")
            print("Input: \(inputName)\(inputVol != nil ? " (volume: \(inputVol!))" : "")")
        }
    }

    // ivi-system audio set 75 → set output volume
    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set output volume (0-100)."
        )

        @Argument(help: "Volume level 0-100.")
        var level: Int

        mutating func run() throws {
            guard (0...100).contains(level) else {
                throw ValidationError("Volume must be 0-100.")
            }
            guard let device = getDefaultDevice(input: false) else {
                throw ExitError("Could not find default output device.")
            }
            guard setVolume(device, Float32(level) / 100.0, scope: kAudioObjectPropertyScopeOutput) else {
                throw ExitError("Could not set volume.")
            }
            if level > 0 {
                _ = setMuted(device, false)
            }
            let muted = getMuted(device) ?? false
            print("Volume: \(level), Muted: \(muted ? "yes" : "no")")
        }
    }

    // ivi-system audio mute → toggle mute
    struct Mute: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Toggle mute."
        )

        mutating func run() throws {
            guard let device = getDefaultDevice(input: false) else {
                throw ExitError("Could not find default output device.")
            }
            guard let currentMuted = getMuted(device) else {
                throw ExitError("Could not read mute state.")
            }
            guard setMuted(device, !currentMuted) else {
                throw ExitError("Could not toggle mute.")
            }
            let volume = getVolume(device, scope: kAudioObjectPropertyScopeOutput)
                .map { Int(round($0 * 100)) } ?? 0
            print("Volume: \(volume), Muted: \(!currentMuted ? "yes" : "no")")
        }
    }

    // ivi-system audio devices → list all audio devices
    struct Devices: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List audio devices."
        )

        mutating func run() throws {
            let devices = getAllDevices()
            let defaultOutput = getDefaultDevice(input: false)
            let defaultInput = getDefaultDevice(input: true)

            guard !devices.isEmpty else {
                throw ExitError("No audio devices found.")
            }

            for device in devices {
                var type: String
                if device.hasInput && device.hasOutput {
                    type = "input/output"
                } else if device.hasInput {
                    type = "input"
                } else {
                    type = "output"
                }

                var markers: [String] = []
                if device.id == defaultOutput { markers.append("default output") }
                if device.id == defaultInput { markers.append("default input") }
                let suffix = markers.isEmpty ? "" : " [\(markers.joined(separator: ", "))]"

                print("- \(device.name) (\(type))\(suffix)")
            }
        }
    }

    // ivi-system audio output "AirPods" → switch default output device
    struct Output: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Switch default output device."
        )

        @Argument(help: "Device name (partial match).")
        var name: String

        mutating func run() throws {
            guard let device = findDevice(named: name, requireOutput: true) else {
                let available = getAllDevices()
                    .filter { $0.hasOutput }
                    .map { "  - \($0.name)" }
                    .joined(separator: "\n")
                throw ExitError("No output device matching \"\(name)\".\nAvailable output devices:\n\(available)")
            }
            guard setDefaultDevice(device.id, input: false) else {
                throw ExitError("Could not switch output to \"\(device.name)\".")
            }
            print("Output: \(device.name)")
        }
    }

    // ivi-system audio input "MacBook Pro Microphone" → switch default input device
    struct Input: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Switch default input device."
        )

        @Argument(help: "Device name (partial match).")
        var name: String

        mutating func run() throws {
            guard let device = findDevice(named: name, requireInput: true) else {
                let available = getAllDevices()
                    .filter { $0.hasInput }
                    .map { "  - \($0.name)" }
                    .joined(separator: "\n")
                throw ExitError("No input device matching \"\(name)\".\nAvailable input devices:\n\(available)")
            }
            guard setDefaultDevice(device.id, input: true) else {
                throw ExitError("Could not switch input to \"\(device.name)\".")
            }
            print("Input: \(device.name)")
        }
    }

    // ivi-system audio input-volume get/set → control input volume
    struct InputVolume: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "input-volume",
            abstract: "Get or set input (microphone) volume.",
            subcommands: [InputVolumeGet.self, InputVolumeSet.self]
        )
    }
}

struct InputVolumeGet: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Get input volume."
    )

    mutating func run() throws {
        guard let device = getDefaultDevice(input: true),
              let name = getDeviceName(device) else {
            throw ExitError("Could not find default input device.")
        }
        guard let volume = getVolume(device, scope: kAudioObjectPropertyScopeInput) else {
            throw ExitError("Could not read input volume.")
        }
        print("Input volume: \(Int(round(volume * 100))), Device: \(name)")
    }
}

struct InputVolumeSet: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set input volume (0-100)."
    )

    @Argument(help: "Volume level 0-100.")
    var level: Int

    mutating func run() throws {
        guard (0...100).contains(level) else {
            throw ValidationError("Input volume must be 0-100.")
        }
        guard let device = getDefaultDevice(input: true),
              let name = getDeviceName(device) else {
            throw ExitError("Could not find default input device.")
        }
        guard setVolume(device, Float32(level) / 100.0, scope: kAudioObjectPropertyScopeInput) else {
            throw ExitError("Could not set input volume.")
        }
        print("Input volume: \(level), Device: \(name)")
    }
}

// MARK: - Error helper

struct ExitError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) {
        self.description = message
    }
}
