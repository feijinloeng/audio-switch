import AudioToolbox
import Foundation
import os

private let deviceInfoLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "DeviceInfo")

extension AudioDeviceID {
    private func readCFStringProperty(
        selector: AudioObjectPropertySelector,
        label: String,
        fallback: String
    ) -> String {
        let expectedSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var reportedSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(self, &address, 0, nil, &reportedSize)
        guard sizeStatus == noErr, reportedSize == expectedSize else {
            if sizeStatus != noErr {
                deviceInfoLogger.error("\(label)(\(self)): size failed with status \(Int32(sizeStatus))")
            }
            return fallback
        }
        var value: Unmanaged<CFString>?
        var size = expectedSize
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        guard status == noErr,
              size == expectedSize,
              let cfStr = value?.takeRetainedValue() else {
            deviceInfoLogger.error("\(label)(\(self)): failed with status \(Int32(status))")
            return fallback
        }
        return cfStr as String
    }

    func readDeviceName() -> String {
        readCFStringProperty(
            selector: kAudioDevicePropertyDeviceNameCFString,
            label: "readDeviceName",
            fallback: "Unknown Device"
        )
    }

    func readDeviceUID() -> String {
        readCFStringProperty(
            selector: kAudioDevicePropertyDeviceUID,
            label: "readDeviceUID",
            fallback: ""
        )
    }

    func readTransportType() -> TransportType {
        var type: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &type) == noErr,
              size == expectedSize else {
            return .unknown
        }
        return TransportType(rawValue: type) ?? .unknown
    }

    func isAlive() -> Bool {
        var alive: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &alive) == noErr,
              size == expectedSize else {
            return false
        }
        return alive != 0
    }

    func isDeviceHidden() -> Bool {
        var hidden: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIsHidden,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &hidden) == noErr,
              size == expectedSize else {
            return false
        }
        return hidden != 0
    }

    func isRunningSomewhere() -> Bool {
        var running: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &running) == noErr,
              size == expectedSize else {
            return false
        }
        return running != 0
    }

}

enum TransportType: UInt32, Sendable {
    case builtIn = 0x6275696C
    case bluetooth = 0x626c7565
    case bluetoothLE = 0x626c6565
    case usb = 0x75736220
    case unknown = 0
}
