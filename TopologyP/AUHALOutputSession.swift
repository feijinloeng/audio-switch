import AudioToolbox
import Foundation
import os
import RealtimeCore

private let auhalLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "AUHALOutput")

/// Owns one AUHAL render session for a physical output device. All bindings
/// targeting the same physical device share this session; each binding keeps
/// its own ASRC and clock-bridge state in the immutable render snapshot.
final class AUHALOutputSession {
    struct RenderMetrics: Equatable, Sendable {
        let callbackCount: UInt64
        let maximumRenderTicks: UInt64
        let maximumCallbackFrames: UInt32
        let lowWatermarkEventCount: UInt64
        let recoveryEventCount: UInt64
        let partialUnderrunFrames: UInt64
        let minimumEffectiveFillFrames: UInt32
        let maximumEffectiveFillFrames: UInt32
        let lastCallbackSampleTime: Double
        let latestPeak: Float
        let lastAudibleHostTicks: UInt64
        let supportedCallbackFrames: UInt32
    }
    enum Failure: Error {
        case unavailableComponent
        case osStatus(OSStatus)
        case realtimePreparationFailed
        case realtimeSnapshotReplacementTimedOut
    }

    private var unit: AudioUnit?
    private(set) var isRunning = false
    private let deviceID: AudioDeviceID
    private let clientSampleRate: Double
    private let deviceRenderHost: OpaquePointer
    private let maxCallbackFrames: UInt32
    private var manualDelayMilliseconds: Int
    private let signalActivityMeter = AudioSignalActivityMeter()

    /// One physical device owns this one AUHAL session even when several app
    /// bindings target it. Each binding receives its own ASRC/clock state in
    /// the prepared device render snapshot.
    init(
        deviceID: AudioDeviceID,
        clientSampleRate: Double,
        bindings: [OpaquePointer],
        profile: BufferProfile,
        maxCallbackFrames: UInt32,
        manualDelayMilliseconds: Int = 0,
        primeDelay: Bool = true
    ) throws {
        guard profile.isValid,
              !bindings.isEmpty,
              maxCallbackFrames > 0,
              clientSampleRate.isFinite,
              (8_000...384_000).contains(clientSampleRate) else {
            throw Failure.realtimePreparationFailed
        }
        let nullableBindings = bindings.map(Optional.some)
        let createdSession = nullableBindings.withUnsafeBufferPointer { buffer in
            ypq_device_render_session_create_with_watermarks(
                buffer.baseAddress,
                UInt32(bindings.count),
                profile.capacityFrames,
                maxCallbackFrames,
                clientSampleRate,
                profile.targetFrames,
                profile.preRollFrames,
                profile.lowFrames,
                profile.highFrames
            )
        }
        let clampedDelay = min(
            max(manualDelayMilliseconds, 0),
            PanoramaGroupMember.maximumManualDelayMilliseconds
        )
        let maximumDelayFrames = UInt32(
            clientSampleRate * Double(PanoramaGroupMember.maximumManualDelayMilliseconds) / 1_000
        )
        let initialDelayFrames = UInt32(clientSampleRate * Double(clampedDelay) / 1_000)
        let transitionFrames = max(1, UInt32(clientSampleRate * 0.03))
        guard let createdSession else {
            throw Failure.realtimePreparationFailed
        }
        let configured = ypq_device_render_session_configure_delay(
            createdSession,
            maximumDelayFrames,
            initialDelayFrames,
            transitionFrames
        )
        let primed = !primeDelay || initialDelayFrames == 0
            || ypq_device_render_session_prime_delay(createdSession, initialDelayFrames)
        if !configured || !primed {
            ypq_device_render_session_destroy(createdSession)
            throw Failure.realtimePreparationFailed
        }
        guard let createdHost = ypq_device_render_host_create(createdSession) else {
            ypq_device_render_session_destroy(createdSession)
            throw Failure.realtimePreparationFailed
        }
        self.deviceID = deviceID
        self.clientSampleRate = clientSampleRate
        self.deviceRenderHost = createdHost
        self.maxCallbackFrames = maxCallbackFrames
        self.manualDelayMilliseconds = clampedDelay
    }

    func start() throws {
        guard !isRunning else { return }
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw Failure.unavailableComponent
        }
        var createdUnit: AudioUnit?
        var status = AudioComponentInstanceNew(component, &createdUnit)
        guard status == noErr, let createdUnit else { throw Failure.osStatus(status) }
        unit = createdUnit

        do {
            var inputEnabled: UInt32 = 0
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input,
                1,
                &inputEnabled,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard status == noErr else { throw Failure.osStatus(status) }

            var outputEnabled: UInt32 = 1
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &outputEnabled,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard status == noErr else { throw Failure.osStatus(status) }

            var selectedDevice = deviceID
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &selectedDevice,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else { throw Failure.osStatus(status) }

            var maximumFramesPerSlice = maxCallbackFrames
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maximumFramesPerSlice,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard status == noErr else { throw Failure.osStatus(status) }

            var format = AudioStreamBasicDescription(
                mSampleRate: clientSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size * 2),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size * 2),
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &format,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            )
            guard status == noErr else { throw Failure.osStatus(status) }

            var callback = AURenderCallbackStruct(
                inputProc: Self.render,
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
            )
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            guard status == noErr else { throw Failure.osStatus(status) }

            status = AudioUnitInitialize(createdUnit)
            guard status == noErr else { throw Failure.osStatus(status) }
            status = AudioOutputUnitStart(createdUnit)
            guard status == noErr else { throw Failure.osStatus(status) }
            isRunning = true
        } catch {
            stop()
            throw error
        }
    }

    /// Fixed inverse order: stop AUHAL → unregister render callback →
    /// uninitialize → dispose → release prepared realtime state.
    func stop() {
        guard let unit else { return }
        if isRunning {
            let stopStatus = AudioOutputUnitStop(unit)
            if stopStatus != noErr {
                auhalLogger.error("AudioOutputUnitStop failed: \(Int32(stopStatus))")
            }
        }
        var emptyCallback = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
        let cbStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &emptyCallback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        if cbStatus != noErr {
            auhalLogger.error("Unregister render callback failed: \(Int32(cbStatus))")
        }
        let uninitStatus = AudioUnitUninitialize(unit)
        if uninitStatus != noErr {
            auhalLogger.error("AudioUnitUninitialize failed: \(Int32(uninitStatus))")
        }
        let disposeStatus = AudioComponentInstanceDispose(unit)
        if disposeStatus != noErr {
            auhalLogger.error("AudioComponentInstanceDispose failed: \(Int32(disposeStatus))")
        }
        self.unit = nil
        isRunning = false
    }

    /// Control-plane snapshot only; the callback updates lock-free atomics.
    func renderMetrics() -> RenderMetrics? {
        let activity = signalActivityMeter.snapshot()
        return RenderMetrics(
            callbackCount: ypq_device_render_host_render_callback_count(deviceRenderHost),
            maximumRenderTicks: ypq_device_render_host_maximum_render_ticks(deviceRenderHost),
            maximumCallbackFrames: ypq_device_render_host_maximum_callback_frames(deviceRenderHost),
            lowWatermarkEventCount: ypq_device_render_host_low_watermark_event_count(deviceRenderHost),
            recoveryEventCount: ypq_device_render_host_recovery_event_count(deviceRenderHost),
            partialUnderrunFrames: ypq_device_render_host_partial_underrun_frames(deviceRenderHost),
            minimumEffectiveFillFrames: ypq_device_render_host_minimum_effective_fill_frames(deviceRenderHost),
            maximumEffectiveFillFrames: ypq_device_render_host_maximum_effective_fill_frames(deviceRenderHost),
            lastCallbackSampleTime: ypq_device_render_host_last_callback_sample_time(deviceRenderHost),
            latestPeak: activity.latestPeak,
            lastAudibleHostTicks: activity.lastAudibleHostTicks,
            supportedCallbackFrames: maxCallbackFrames
        )
    }

    /// Control-plane-only immutable snapshot replacement. The host keeps the
    /// old session alive until all admitted callbacks have left it, so an
    /// output callback never observes freed ASRC or scratch state.
    func replaceBindings(_ bindings: [OpaquePointer], profile: BufferProfile) throws {
        guard profile.isValid,
              !bindings.isEmpty,
              maxCallbackFrames > 0 else {
            throw Failure.realtimePreparationFailed
        }
        let nullableBindings = bindings.map(Optional.some)
        let replacement = nullableBindings.withUnsafeBufferPointer { buffer in
            ypq_device_render_session_create_with_watermarks(
                buffer.baseAddress,
                UInt32(bindings.count),
                profile.capacityFrames,
                maxCallbackFrames,
                clientSampleRate,
                profile.targetFrames,
                profile.preRollFrames,
                profile.lowFrames,
                profile.highFrames
            )
        }
        let maximumDelayFrames = UInt32(
            clientSampleRate * Double(PanoramaGroupMember.maximumManualDelayMilliseconds) / 1_000
        )
        let initialDelayFrames = UInt32(
            clientSampleRate * Double(manualDelayMilliseconds) / 1_000
        )
        guard let replacement else {
            throw Failure.realtimePreparationFailed
        }
        if !ypq_device_render_session_configure_delay(
               replacement,
               maximumDelayFrames,
               initialDelayFrames,
               max(1, UInt32(clientSampleRate * 0.03))
           ) {
            ypq_device_render_session_destroy(replacement)
            throw Failure.realtimePreparationFailed
        }
        // The host primes this replacement only after closing its callback
        // gate and waiting for the prior render to quiesce.
        guard ypq_device_render_host_replace(deviceRenderHost, replacement, 250_000) else {
            ypq_device_render_session_destroy(replacement)
            throw Failure.realtimeSnapshotReplacementTimedOut
        }
    }

    /// One atomic target publication; AUHAL remains started and the callback
    /// crossfades between delay read heads over 30 ms.
    func setManualDelay(milliseconds: Int) {
        let clamped = min(
            max(milliseconds, 0),
            PanoramaGroupMember.maximumManualDelayMilliseconds
        )
        manualDelayMilliseconds = clamped
        let frames = UInt32(clientSampleRate * Double(clamped) / 1_000)
        ypq_device_render_host_set_delay_frames(deviceRenderHost, frames)
    }

    func acknowledgeSnapshotRemoval(generation: UInt64) {
        ypq_device_render_host_acknowledge_snapshot_removal(deviceRenderHost, generation)
    }

    deinit {
        stop()
        ypq_device_render_host_destroy(deviceRenderHost)
    }

    private static let render: AURenderCallback = {
        refCon, _, timestamp, _, frameCount, ioData in
        guard let ioData else { return noErr }
        let bufferList = ioData.pointee
        guard bufferList.mNumberBuffers == 1,
              let data = bufferList.mBuffers.mData else { return noErr }
        let bytes = Int(bufferList.mBuffers.mDataByteSize)
        let (requiredBytes, overflow) = Int(frameCount).multipliedReportingOverflow(
            by: MemoryLayout<Float>.size * 2
        )
        guard bufferList.mBuffers.mNumberChannels == 2,
              !overflow,
              requiredBytes <= bytes,
              Int(bitPattern: data) % MemoryLayout<Float>.alignment == 0 else {
            if bytes > 0 {
                memset(data, 0, bytes)
            }
            return noErr
        }
        let session = Unmanaged<AUHALOutputSession>.fromOpaque(refCon).takeUnretainedValue()
        let samples = data.assumingMemoryBound(to: Float.self)
        ypq_device_render_host_record_callback_timestamp(
            session.deviceRenderHost,
            timestamp.pointee.mSampleTime,
            timestamp.pointee.mHostTime
        )
        ypq_device_render_host_render(
            session.deviceRenderHost,
            samples,
            frameCount
        )
        session.signalActivityMeter.recordStereoInterleaved(
            samples,
            frameCount: frameCount
        )
        return noErr
    }
}

struct BluetoothPrewarmTarget: Equatable, Sendable {
    let uid: String
    let sampleRate: Double
    let channelCount: Int
    let serviceEpoch: UInt64
}

enum BluetoothPrewarmPolicy {
    static let closeCooldownSeconds: TimeInterval = 5.0
    static let maxSessionSeconds: TimeInterval = 20.0

    static func targets(
        from descriptors: some Sequence<OutputDeviceDescriptor>,
        serviceEpoch: UInt64
    ) -> [BluetoothPrewarmTarget] {
        var seen = Set<String>()
        return descriptors.compactMap { descriptor in
            guard descriptor.transport == .bluetooth,
                  descriptor.readiness.isPreflightReady,
                  descriptor.nominalSampleRate.isFinite,
                  (8_000...384_000).contains(descriptor.nominalSampleRate),
                  descriptor.channelCount > 0,
                  seen.insert(descriptor.uid).inserted else {
                return nil
            }
            return BluetoothPrewarmTarget(
                uid: descriptor.uid,
                sampleRate: descriptor.nominalSampleRate,
                channelCount: descriptor.channelCount,
                serviceEpoch: serviceEpoch
            )
        }
    }

    static func newlyReadyTargets(
        previous: [String: OutputDeviceDescriptor]?,
        current: [String: OutputDeviceDescriptor],
        previousEpoch: UInt64?,
        currentEpoch: UInt64
    ) -> [BluetoothPrewarmTarget] {
        guard previousEpoch == currentEpoch, let previous else { return [] }
        let added = current.values.filter { descriptor in
            descriptor.transport == .bluetooth
                && descriptor.readiness.isPreflightReady
                && previous[descriptor.uid]?.readiness.isPreflightReady != true
        }
        return targets(from: added, serviceEpoch: currentEpoch)
    }
}

protocol BluetoothPrewarmSessionHandle: AnyObject, Sendable {
    /// Starts silent output IO on the caller's background queue.
    /// `shouldCancel` is checked before and immediately after `AudioOutputUnitStart`.
    /// Returns `true` if silent IO is actively running and owned by this handle.
    func start(shouldCancel: () -> Bool) -> Bool
    /// Stops and disposes the underlying output session; idempotent.
    func stop()
}

private final class SilentAUHALPrewarmSession: BluetoothPrewarmSessionHandle, @unchecked Sendable {
    private let deviceID: AudioDeviceID
    private let sampleRate: Double
    private var unit: AudioUnit?
    private var isRunning = false

    init(deviceID: AudioDeviceID, sampleRate: Double) {
        self.deviceID = deviceID
        self.sampleRate = sampleRate
    }

    deinit {
        stop()
    }

    func start(shouldCancel: () -> Bool) -> Bool {
        guard !shouldCancel(), deviceID.isAlive(), !deviceID.isRunningSomewhere() else {
            return false
        }
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            return false
        }
        var createdUnit: AudioUnit?
        guard AudioComponentInstanceNew(component, &createdUnit) == noErr,
              let createdUnit else {
            return false
        }
        unit = createdUnit

        var inputEnabled: UInt32 = 0
        var outputEnabled: UInt32 = 1
        var selectedDevice = deviceID
        var maximumFramesPerSlice: UInt32 = 16_384
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size * 2),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size * 2),
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var callback = AURenderCallbackStruct(
            inputProc: Self.silentRender,
            inputProcRefCon: nil
        )
        let configured =
            AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input,
                1,
                &inputEnabled,
                UInt32(MemoryLayout<UInt32>.size)
            ) == noErr
            && AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output,
                0,
                &outputEnabled,
                UInt32(MemoryLayout<UInt32>.size)
            ) == noErr
            && AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &selectedDevice,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            ) == noErr
            && AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maximumFramesPerSlice,
                UInt32(MemoryLayout<UInt32>.size)
            ) == noErr
            && AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &format,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            ) == noErr
            && AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            ) == noErr
            && AudioUnitInitialize(createdUnit) == noErr

        guard configured, !shouldCancel() else {
            stop()
            return false
        }
        guard AudioOutputUnitStart(createdUnit) == noErr else {
            stop()
            return false
        }
        isRunning = true
        if shouldCancel() {
            stop()
            return false
        }
        return true
    }

    func stop() {
        guard let unit else { return }
        if isRunning {
            _ = AudioOutputUnitStop(unit)
            isRunning = false
        }
        var emptyCallback = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
        _ = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &emptyCallback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        _ = AudioUnitUninitialize(unit)
        _ = AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    private static let silentRender: AURenderCallback = {
        _, _, _, _, _, ioData in
        guard let ioData else { return noErr }
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        for index in 0..<buffers.count {
            if let data = buffers[index].mData, buffers[index].mDataByteSize > 0 {
                memset(data, 0, Int(buffers[index].mDataByteSize))
            }
        }
        return noErr
    }
}

/// Temporarily wakes idle Bluetooth output devices with a silent `HALOutput`
/// unit while the menu bar popover is open, hiding Bluetooth A2DP Sniff→Active
/// (`AVDTP_Start`) latency without keeping speakers active in the background.
final class BluetoothOutputPrewarmer: @unchecked Sendable {
    private final class Slot: @unchecked Sendable {
        let target: BluetoothPrewarmTarget
        let queue: DispatchQueue
        private let stateLock = NSLock()
        private var isCancelled = false
        private var session: (any BluetoothPrewarmSessionHandle)?

        init(target: BluetoothPrewarmTarget) {
            self.target = target
            self.queue = DispatchQueue(
                label: "io.github.feijinloeng.audioswitch.bt-prewarm",
                qos: .utility
            )
        }

        func markCancelled() {
            stateLock.lock()
            isCancelled = true
            stateLock.unlock()
        }

        var cancelled: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return isCancelled
        }

        func start(
            resolveDeviceID: @escaping @Sendable (String) -> AudioDeviceID?,
            sessionFactory: @escaping @Sendable (AudioDeviceID, Double) -> any BluetoothPrewarmSessionHandle,
            onFinished: @escaping @Sendable (Slot) -> Void
        ) {
            queue.async { [self] in
                guard !cancelled, let deviceID = resolveDeviceID(target.uid) else {
                    onFinished(self)
                    return
                }
                let created = sessionFactory(deviceID, target.sampleRate)
                session = created
                let started = created.start { [self] in self.cancelled }
                if !started || cancelled {
                    created.stop()
                    session = nil
                    onFinished(self)
                }
            }
        }

        func stop() {
            markCancelled()
            queue.async { [self] in
                session?.stop()
                session = nil
            }
        }
    }

    private let lock = NSLock()
    private let timerQueue = DispatchQueue(
        label: "io.github.feijinloeng.audioswitch.bt-prewarm-timers",
        qos: .utility
    )
    private let resolveDeviceID: @Sendable (String) -> AudioDeviceID?
    private let sessionFactory: @Sendable (AudioDeviceID, Double) -> any BluetoothPrewarmSessionHandle
    private let closeCooldownSeconds: TimeInterval
    private let maxSessionSeconds: TimeInterval

    private var slotsByUID: [String: Slot] = [:]
    private var cooldownWorkItem: DispatchWorkItem?
    private var ttlWorkItem: DispatchWorkItem?

    init(
        hal: SystemCoreAudioHAL,
        closeCooldownSeconds: TimeInterval = BluetoothPrewarmPolicy.closeCooldownSeconds,
        maxSessionSeconds: TimeInterval = BluetoothPrewarmPolicy.maxSessionSeconds
    ) {
        self.resolveDeviceID = { [hal] uid in hal.resolveOutputDeviceID(uid: uid) }
        self.sessionFactory = { deviceID, sampleRate in
            SilentAUHALPrewarmSession(deviceID: deviceID, sampleRate: sampleRate)
        }
        self.closeCooldownSeconds = closeCooldownSeconds
        self.maxSessionSeconds = maxSessionSeconds
    }

    init(
        resolveDeviceID: @escaping @Sendable (String) -> AudioDeviceID?,
        sessionFactory: @escaping @Sendable (AudioDeviceID, Double) -> any BluetoothPrewarmSessionHandle,
        closeCooldownSeconds: TimeInterval = BluetoothPrewarmPolicy.closeCooldownSeconds,
        maxSessionSeconds: TimeInterval = BluetoothPrewarmPolicy.maxSessionSeconds
    ) {
        self.resolveDeviceID = resolveDeviceID
        self.sessionFactory = sessionFactory
        self.closeCooldownSeconds = closeCooldownSeconds
        self.maxSessionSeconds = maxSessionSeconds
    }

    deinit {
        stopAll()
    }

    func beginSession(targets: [BluetoothPrewarmTarget]) {
        refreshSession(targets: targets)
    }

    func refreshSession(targets: [BluetoothPrewarmTarget]) {
        let toStop: [Slot]
        let toStart: [Slot]
        lock.lock()
        cooldownWorkItem?.cancel()
        cooldownWorkItem = nil
        scheduleTTLLocked()
        (toStop, toStart) = reconcileSlotsLocked(for: targets, pruneMissing: true)
        lock.unlock()

        stopAndStart(toStop: toStop, toStart: toStart)
    }

    func prewarm(targets: [BluetoothPrewarmTarget]) {
        guard !targets.isEmpty else { return }
        let toStop: [Slot]
        let toStart: [Slot]
        lock.lock()
        scheduleTTLLocked()
        (toStop, toStart) = reconcileSlotsLocked(for: targets, pruneMissing: false)
        lock.unlock()

        stopAndStart(toStop: toStop, toStart: toStart)
    }

    func endSession() {
        lock.lock()
        cooldownWorkItem?.cancel()
        guard !slotsByUID.isEmpty else {
            ttlWorkItem?.cancel()
            ttlWorkItem = nil
            cooldownWorkItem = nil
            lock.unlock()
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            self?.stopAll()
        }
        cooldownWorkItem = workItem
        let delay = closeCooldownSeconds
        lock.unlock()

        timerQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func retainOnly(uids: Set<String>) {
        let toStop: [Slot]
        lock.lock()
        var removed: [Slot] = []
        for uid in Array(slotsByUID.keys) where !uids.contains(uid) {
            if let slot = slotsByUID.removeValue(forKey: uid) {
                removed.append(slot)
            }
        }
        if slotsByUID.isEmpty {
            cooldownWorkItem?.cancel()
            cooldownWorkItem = nil
            ttlWorkItem?.cancel()
            ttlWorkItem = nil
        }
        toStop = removed
        lock.unlock()

        for slot in toStop {
            slot.stop()
        }
    }

    func stop(uids: Set<String>) {
        guard !uids.isEmpty else { return }
        let toStop: [Slot]
        lock.lock()
        var removed: [Slot] = []
        for uid in uids {
            if let slot = slotsByUID.removeValue(forKey: uid) {
                removed.append(slot)
            }
        }
        if slotsByUID.isEmpty {
            cooldownWorkItem?.cancel()
            cooldownWorkItem = nil
            ttlWorkItem?.cancel()
            ttlWorkItem = nil
        }
        toStop = removed
        lock.unlock()

        for slot in toStop {
            slot.stop()
        }
    }

    func stopAll() {
        let toStop: [Slot]
        lock.lock()
        cooldownWorkItem?.cancel()
        cooldownWorkItem = nil
        ttlWorkItem?.cancel()
        ttlWorkItem = nil
        toStop = Array(slotsByUID.values)
        slotsByUID.removeAll()
        lock.unlock()

        for slot in toStop {
            slot.stop()
        }
    }

    private func scheduleTTLLocked() {
        ttlWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.stopAll()
        }
        ttlWorkItem = workItem
        timerQueue.asyncAfter(deadline: .now() + maxSessionSeconds, execute: workItem)
    }

    private func reconcileSlotsLocked(
        for targets: [BluetoothPrewarmTarget],
        pruneMissing: Bool
    ) -> (toStop: [Slot], toStart: [Slot]) {
        var toStop: [Slot] = []
        var toStart: [Slot] = []
        let targetUIDs = Set(targets.map(\.uid))

        if pruneMissing {
            for uid in Array(slotsByUID.keys) where !targetUIDs.contains(uid) {
                if let slot = slotsByUID.removeValue(forKey: uid) {
                    toStop.append(slot)
                }
            }
        }

        for target in targets {
            if let existing = slotsByUID[target.uid] {
                if existing.target == target, !existing.cancelled {
                    continue
                }
                slotsByUID.removeValue(forKey: target.uid)
                toStop.append(existing)
            }
            let created = Slot(target: target)
            slotsByUID[target.uid] = created
            toStart.append(created)
        }
        return (toStop, toStart)
    }

    private func stopAndStart(toStop: [Slot], toStart: [Slot]) {
        for slot in toStop {
            slot.stop()
        }
        for slot in toStart {
            slot.start(
                resolveDeviceID: resolveDeviceID,
                sessionFactory: sessionFactory
            ) { [weak self] finished in
                self?.removeSlotIfCurrent(finished)
            }
        }
    }

    private func removeSlotIfCurrent(_ finished: Slot) {
        lock.lock()
        if slotsByUID[finished.target.uid] === finished {
            slotsByUID.removeValue(forKey: finished.target.uid)
            if slotsByUID.isEmpty {
                cooldownWorkItem?.cancel()
                cooldownWorkItem = nil
                ttlWorkItem?.cancel()
                ttlWorkItem = nil
            }
        }
        lock.unlock()
    }
}
