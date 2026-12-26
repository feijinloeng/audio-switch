import AudioToolbox
import Foundation
import os

private let deviceVolumeLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "DeviceVolume")

extension AudioDeviceID {

    // MARK: - 读取音量

    /// 读取设备音量（0.0 ~ 1.0）。
    /// 按优先级尝试多个策略：
    /// 1. VirtualMainVolume（系统音量滑块使用的 selector）
    /// 2. VolumeScalar 主通道
    /// 3. VolumeScalar 左声道
    func readOutputVolumeScalar() -> Float {
        let addresses = [
            AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 1
            ),
        ]
        let expectedSize = UInt32(MemoryLayout<Float32>.size)
        for var address in addresses where AudioObjectHasProperty(self, &address) {
            var volume: Float32 = 1.0
            var size = expectedSize
            let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &volume)
            if status == noErr, size == expectedSize, volume.isFinite {
                return Swift.max(0.0, Swift.min(1.0, volume))
            }
            if status != noErr {
                deviceVolumeLogger.debug("readOutputVolumeScalar(\(self)): selector \(address.mSelector) status \(Int32(status))")
            }
        }
        return 1.0
    }

    // MARK: - 设置音量

    /// 设置设备音量（0.0 ~ 1.0）。
    /// 拒绝非有限浮点值；优先使用 VirtualMainVolume / 主通道，回退到全部可用输出声道。
    func setOutputVolumeScalar(_ volume: Float) -> Bool {
        guard volume.isFinite else {
            deviceVolumeLogger.error("setOutputVolumeScalar(\(self)): rejected non-finite volume")
            return false
        }
        let clampedVolume = Swift.max(0.0, Swift.min(1.0, volume))
        let mainAddresses = [
            AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
        ]
        let size = UInt32(MemoryLayout<Float32>.size)
        for var address in mainAddresses where AudioObjectHasProperty(self, &address) {
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(self, &address, &settable) == noErr,
                  settable.boolValue else { continue }
            var volumeValue: Float32 = clampedVolume
            let status = AudioObjectSetPropertyData(self, &address, 0, nil, size, &volumeValue)
            if status == noErr {
                return true
            }
            deviceVolumeLogger.debug("setOutputVolumeScalar(\(self)): selector \(address.mSelector) status \(Int32(status))")
        }

        let channels = Swift.max(2, outputChannelCountForControls())
        var attempted = 0
        var succeeded = 0
        for element in 1 ... AudioObjectPropertyElement(channels) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(self, &address) else { continue }
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(self, &address, &settable) == noErr,
                  settable.boolValue else { continue }
            attempted += 1
            var volumeValue: Float32 = clampedVolume
            let status = AudioObjectSetPropertyData(self, &address, 0, nil, size, &volumeValue)
            if status == noErr {
                succeeded += 1
            } else {
                deviceVolumeLogger.debug("setOutputVolumeScalar(\(self)): ch \(element) status \(Int32(status))")
            }
        }
        return attempted > 0 && succeeded == attempted
    }

    // MARK: - 静音

    func readMuteState() -> Bool {
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var mainAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(self, &mainAddress) {
            var muted: UInt32 = 0
            var size = expectedSize
            if AudioObjectGetPropertyData(self, &mainAddress, 0, nil, &size, &muted) == noErr,
               size == expectedSize {
                return muted != 0
            }
        }

        let channels = Swift.max(2, outputChannelCountForControls())
        var foundChannel = false
        for element in 1 ... AudioObjectPropertyElement(channels) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(self, &address) else { continue }
            var muted: UInt32 = 0
            var size = expectedSize
            if AudioObjectGetPropertyData(self, &address, 0, nil, &size, &muted) == noErr,
               size == expectedSize {
                foundChannel = true
                if muted == 0 {
                    return false
                }
            }
        }
        return foundChannel
    }

    func setMuteState(_ muted: Bool) -> Bool {
        let size = UInt32(MemoryLayout<UInt32>.size)
        var mainAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(self, &mainAddress) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(self, &mainAddress, &settable) == noErr,
               settable.boolValue {
                var value: UInt32 = muted ? 1 : 0
                let status = AudioObjectSetPropertyData(self, &mainAddress, 0, nil, size, &value)
                if status == noErr {
                    return true
                }
                deviceVolumeLogger.debug("setMuteState(\(self)): main status \(Int32(status))")
            }
        }

        let channels = Swift.max(2, outputChannelCountForControls())
        var attempted = 0
        var succeeded = 0
        for element in 1 ... AudioObjectPropertyElement(channels) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(self, &address) else { continue }
            var settable: DarwinBoolean = false
            guard AudioObjectIsPropertySettable(self, &address, &settable) == noErr,
                  settable.boolValue else { continue }
            attempted += 1
            var value: UInt32 = muted ? 1 : 0
            let status = AudioObjectSetPropertyData(self, &address, 0, nil, size, &value)
            if status == noErr {
                succeeded += 1
            } else {
                deviceVolumeLogger.debug("setMuteState(\(self)): ch \(element) status \(Int32(status))")
            }
        }
        return attempted > 0 && succeeded == attempted
    }

    private func outputChannelCountForControls() -> Int {
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<UInt32>.size),
              size <= 1_048_576 else {
            return 0
        }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
        defer { storage.deallocate() }
        var actualSize = size
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &actualSize, storage) == noErr else {
            return 0
        }
        return AudioBufferList.safeTotalChannels(from: storage, byteCount: Int(Swift.min(actualSize, size)))
    }
}
