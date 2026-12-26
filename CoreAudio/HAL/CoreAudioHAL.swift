import AudioToolbox
import Foundation

struct HALOutputSnapshot: Equatable, Sendable {
    let devices: [OutputDeviceDescriptor]
    let defaultDeviceUID: String?
    let serviceEpoch: UInt64
    let deviceIDsByUID: [String: AudioDeviceID]
    let transportTypesByUID: [String: TransportType]

    init(
        devices: [OutputDeviceDescriptor],
        defaultDeviceUID: String?,
        serviceEpoch: UInt64,
        deviceIDsByUID: [String: AudioDeviceID] = [:],
        transportTypesByUID: [String: TransportType] = [:]
    ) {
        self.devices = devices
        self.defaultDeviceUID = defaultDeviceUID
        self.serviceEpoch = serviceEpoch
        self.deviceIDsByUID = deviceIDsByUID
        self.transportTypesByUID = transportTypesByUID
    }
}

enum OutputDeviceReadiness: Int, Equatable, Sendable {
    case alive
    case formatReady
    case unavailable

    var isPreflightReady: Bool { self == .formatReady }
}

enum OutputDeviceTransport: Equatable, Sendable {
    case builtIn
    case bluetooth
    case other
}

struct OutputDeviceDescriptor: Equatable, Sendable {
    let uid: String
    let name: String
    let readiness: OutputDeviceReadiness
    let nominalSampleRate: Double
    let channelCount: Int
    let transport: OutputDeviceTransport
}

enum CoreAudioHALEvent: Equatable, Sendable {
    case deviceListChanged
    case defaultOutputChanged
    case deviceConfigurationChanged
    case processListChanged
    case serviceRestarted
}

/// Opaque, epoch-scoped reference to a Core Audio process object. It never
/// exposes an `AudioObjectID` to preference, UI, or route-domain code.
struct ProcessObjectHandle: Hashable, Sendable {
    fileprivate let token: UInt64
    let halEpoch: UInt64

    init(token: UInt64 = UInt64.random(in: .min ... .max), halEpoch: UInt64 = 0) {
        self.token = token
        self.halEpoch = halEpoch
    }
}

struct HALAudioProcessDescriptor: Equatable, Sendable {
    let handle: ProcessObjectHandle
    let pid: pid_t
    let bundleID: String?
    let isRunningOutput: Bool?
    let isRunning: Bool?

    init(
        handle: ProcessObjectHandle = ProcessObjectHandle(),
        pid: pid_t,
        bundleID: String?,
        isRunningOutput: Bool?,
        isRunning: Bool?
    ) {
        self.handle = handle
        self.pid = pid
        self.bundleID = bundleID
        self.isRunningOutput = isRunningOutput
        self.isRunning = isRunning
    }
}

struct HALProcessSnapshot: Equatable, Sendable {
    let processes: [HALAudioProcessDescriptor]
    let serviceEpoch: UInt64
    let isAvailable: Bool

    init(
        processes: [HALAudioProcessDescriptor],
        serviceEpoch: UInt64,
        isAvailable: Bool = true
    ) {
        self.processes = processes
        self.serviceEpoch = serviceEpoch
        self.isAvailable = isAvailable
    }
}
