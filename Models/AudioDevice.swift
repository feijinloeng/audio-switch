import AppKit
import AudioToolbox

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: TransportType

    func hash(into hasher: inout Hasher) {
        hasher.combine(uid)
    }

    static func == (lhs: AudioDevice, rhs: AudioDevice) -> Bool {
        lhs.uid == rhs.uid
    }

    static func isBuiltInOutputUID(_ uid: String) -> Bool {
        let normalizedUID = uid.lowercased()
        return normalizedUID.contains("builtin") || normalizedUID.contains("built-in")
    }

    var isBuiltInOutput: Bool {
        if transport == .builtIn { return true }
        if transport == .bluetooth || transport == .bluetoothLE { return false }

        return Self.isBuiltInOutputUID(uid)
    }
}

struct OutputDeviceConnectionOrder {
    private var externalUIDs: [String] = []

    static func builtInFirst(_ devices: [AudioDevice]) -> [AudioDevice] {
        devices.filter(\.isBuiltInOutput)
            + devices.filter { !$0.isBuiltInOutput }
    }

    mutating func ordered(_ devices: [AudioDevice]) -> [AudioDevice] {
        let builtInDevices = devices.filter(\.isBuiltInOutput)
        let externalDevices = devices.filter { !$0.isBuiltInOutput }
        // 设备 UID 来自系统发现，防御重复 UID 避免字典断言崩溃。
        let externalByUID = Dictionary(
            externalDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        externalUIDs.removeAll { externalByUID[$0] == nil }
        for device in externalDevices where !externalUIDs.contains(device.uid) {
            externalUIDs.append(device.uid)
        }

        return builtInDevices + externalUIDs.compactMap { externalByUID[$0] }
    }
}

enum OutputVolumeDeviceResolver {
    static func device(
        configuredDeviceUID: String?,
        systemDefaultUID: String,
        devices: [AudioDevice]
    ) -> AudioDevice? {
        let targetUID = configuredDeviceUID ?? systemDefaultUID
        return devices.first { $0.uid == targetUID }
    }
}
