import AudioToolbox
import Foundation
import os

private let audioPropertyLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "AudioProperty")

extension AudioBufferList {
    /// Bounds-checked channel sum for an `AudioBufferList` populated by Core Audio HAL.
    static func safeTotalChannels(from storage: UnsafeRawPointer, byteCount: Int) -> Int {
        guard byteCount >= MemoryLayout<UInt32>.size,
              let buffersOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers),
              byteCount >= buffersOffset else {
            return 0
        }
        let bufferCount = Int(storage.load(as: UInt32.self))
        let availableBytes = byteCount - buffersOffset
        let (requiredBytes, mulOverflow) = bufferCount.multipliedReportingOverflow(
            by: MemoryLayout<AudioBuffer>.stride
        )
        guard !mulOverflow, requiredBytes <= availableBytes else {
            return 0
        }
        var total = 0
        for index in 0..<bufferCount {
            let offset = buffersOffset + index * MemoryLayout<AudioBuffer>.stride
            let buffer = storage.advanced(by: offset).load(as: AudioBuffer.self)
            let (next, addOverflow) = total.addingReportingOverflow(Int(buffer.mNumberChannels))
            if addOverflow {
                return Int.max
            }
            total = next
        }
        return total
    }
}

extension AudioObjectID {
    private static let maximumArrayPropertyBytes: UInt32 = 16 * 1024 * 1024

    private static func readObjectIDArrayProperty(
        selector: AudioObjectPropertySelector,
        label: String
    ) -> [AudioObjectID]? {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        let stride = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        for _ in 0..<4 {
            var size: UInt32 = 0
            let sizeStatus = AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size)
            guard sizeStatus == noErr else {
                audioPropertyLogger.error("\(label): failed to get property data size: \(Int32(sizeStatus))")
                return nil
            }
            guard size > 0 else { return [] }
            guard size <= maximumArrayPropertyBytes, size % stride == 0 else {
                audioPropertyLogger.error("\(label): invalid property data size: \(size)")
                return nil
            }
            let allocatedCount = Int(size / stride)
            var values = [AudioObjectID](repeating: 0, count: allocatedCount)
            var actualSize = size
            let status = AudioObjectGetPropertyData(systemObject, &address, 0, nil, &actualSize, &values)
            if status == kAudioHardwareBadPropertySizeError {
                continue
            }
            guard status == noErr else {
                audioPropertyLogger.error("\(label): failed to get property data: \(Int32(status))")
                return nil
            }
            let returnedBytes = Swift.min(actualSize, size)
            guard returnedBytes % stride == 0 else {
                return nil
            }
            let actualCount = Int(returnedBytes / stride)
            return actualCount == allocatedCount ? values : Array(values.prefix(actualCount))
        }
        audioPropertyLogger.error("\(label): property size kept changing")
        return nil
    }

    // MARK: - 设备属性

    static func allAudioDevices() -> [AudioDeviceID] {
        readObjectIDArrayProperty(
            selector: kAudioHardwarePropertyDevices,
            label: "allAudioDevices"
        ) ?? []
    }

    static func defaultOutputDevice() -> AudioDeviceID {
        var id: AudioDeviceID = 0
        let expectedSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        guard status == noErr, size == expectedSize else {
            audioPropertyLogger.error("defaultOutputDevice: failed to get property data: \(Int32(status))")
            return kAudioObjectUnknown
        }
        return id
    }

    // MARK: - 进程对象属性 (macOS 14+)

    /// 获取系统中所有已注册的音频进程对象。
    /// 使用 kAudioHardwarePropertyProcessObjectList 查询系统对象。
    static func readProcessList() -> [AudioObjectID]? {
        readObjectIDArrayProperty(
            selector: kAudioHardwarePropertyProcessObjectList,
            label: "readProcessList"
        )
    }

    /// 读取音频进程对象的 PID。
    var processPID: pid_t? {
        var pid: pid_t = 0
        let expectedSize = UInt32(MemoryLayout<pid_t>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &pid)
        return (status == noErr && size == expectedSize && pid > 0) ? pid : nil
    }

    /// 读取音频进程是否正在运行。
    var processIsRunning: Bool? {
        var running: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunning,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &running)
        return (status == noErr && size == expectedSize) ? running != 0 : nil
    }

    /// 读取音频进程当前是否有输出 IO；用于排除只在录音的应用。
    var processIsRunningOutput: Bool? {
        var running: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &running)
        return (status == noErr && size == expectedSize) ? running != 0 : nil
    }

    /// 读取音频进程的 Bundle ID。
    var processBundleID: String? {
        let expectedSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var reportedSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &reportedSize) == noErr,
              reportedSize == expectedSize else {
            return nil
        }
        var bundleID: Unmanaged<CFString>?
        var size = expectedSize
        let status = withUnsafeMutablePointer(to: &bundleID) { ptr in
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, ptr)
        }
        guard status == noErr,
              size == expectedSize,
              let cfStr = bundleID?.takeRetainedValue() else { return nil }
        return cfStr as String
    }
}
