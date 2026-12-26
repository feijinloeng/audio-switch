import AudioToolbox
import CoreAudio
import Dispatch
import Foundation
import os
import RealtimeCore
import Synchronization

private let captureLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "TapCapture")

/// Coalesces capture-callback completions into a control-plane event. The
/// callback only merges data into a Dispatch source when at least one waiter
/// is actively registered, avoiding steady-state task churn during playback.
actor CaptureProgressNotifier {
    private var generation: UInt64 = 0
    private var waiters: [UUID: CheckedContinuation<UInt64?, Never>] = [:]
    nonisolated private let activeWaiterCount = Atomic<Int>(0)

    nonisolated var hasActiveWaiters: Bool {
        activeWaiterCount.load(ordering: .relaxed) > 0
    }

    func currentGeneration() -> UInt64 {
        generation
    }

    func waitForProgress(after observedGeneration: UInt64) async -> UInt64? {
        guard generation <= observedGeneration else { return generation }
        let waiterID = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if generation > observedGeneration {
                    continuation.resume(returning: generation)
                } else {
                    waiters[waiterID] = continuation
                    activeWaiterCount.store(waiters.count, ordering: .relaxed)
                }
            }
        }, onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        })
    }

    func signal() {
        generation &+= 1
        if generation == 0 { generation = 1 }
        let pendingWaiters = waiters
        waiters.removeAll()
        activeWaiterCount.store(0, ordering: .relaxed)
        for continuation in pendingWaiters.values {
            continuation.resume(returning: generation)
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        if let continuation = waiters.removeValue(forKey: waiterID) {
            activeWaiterCount.store(waiters.count, ordering: .relaxed)
            continuation.resume(returning: nil)
        }
    }
}

/// Owns the tap-only capture half of topology P. Capture and playback remain
/// in separate clock domains with no physical output UID or output AudioUnit.
final class TapOnlyCaptureSession {
    enum Failure: Error {
        case noProcessObjects
        case osStatus(OSStatus)
        case tapAuthorizationDenied(OSStatus)
        case unavailableTapFormat
        case unavailableTapUID
        case unavailableCaptureFanout

        var isTapAuthorizationDenied: Bool {
            if case .tapAuthorizationDenied = self {
                return true
            }
            return false
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let callbackContext: CaptureCallbackContext?
    let progressNotifier: CaptureProgressNotifier
    private(set) var didConfirmProducerDetached = false

    private(set) var tapFormat: AudioStreamBasicDescription?
    private(set) var isRunning = false

    var signalActivity: AudioSignalActivitySnapshot {
        callbackContext?.signalActivity ?? .silent
    }

    init(progressNotifier: CaptureProgressNotifier = CaptureProgressNotifier()) {
        self.progressNotifier = progressNotifier
        callbackContext = CaptureCallbackContext(
            progressNotifier: progressNotifier
        )
    }

    deinit { _ = stop() }

    func start(
        processObjectIDs: [AudioObjectID],
        label: String,
        maxCallbackFrames: UInt32 = 16_384
    ) throws {
        guard !isRunning else { return }
        guard !processObjectIDs.isEmpty else { throw Failure.noProcessObjects }
        guard let preparedContext = callbackContext else {
            throw Failure.unavailableCaptureFanout
        }
        didConfirmProducerDetached = false

        let description = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &createdTapID)
        guard status == noErr, createdTapID != kAudioObjectUnknown else {
            if status == kAudioDevicePermissionsError {
                throw Failure.tapAuthorizationDenied(status)
            }
            throw Failure.osStatus(status)
        }
        tapID = createdTapID

        do {
            let format = try readTapFormat(tapID)
            tapFormat = format
            let preparedAdapter = try PreparedCaptureAdapter(
                sourceFormat: format,
                maximumOutputFrames: maxCallbackFrames
            )
            guard preparedContext.prepare(adapter: preparedAdapter) else {
                throw Failure.unavailableCaptureFanout
            }
            let tapUID = try readTapUID(tapID)
            let sanitizedLabel = String(label.prefix(64))
            let aggregateUID = UUID().uuidString
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey as String: "音频切换-TopologyP-Capture-\(sanitizedLabel)",
                kAudioAggregateDeviceUIDKey as String: aggregateUID,
                kAudioAggregateDeviceIsPrivateKey as String: true,
                kAudioAggregateDeviceTapAutoStartKey as String: true,
                // This is deliberately a tap-only list. Do not add a target
                // device, default device, master, clock, or sub-device here.
                kAudioAggregateDeviceTapListKey as String: [
                    [
                        kAudioSubTapUIDKey as String: tapUID,
                        kAudioSubTapDriftCompensationKey as String: false,
                    ],
                ],
            ]
            var createdAggregateID = AudioObjectID(kAudioObjectUnknown)
            status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &createdAggregateID)
            guard status == noErr, createdAggregateID != kAudioObjectUnknown else {
                throw Failure.osStatus(status)
            }
            aggregateDeviceID = createdAggregateID

            status = AudioDeviceCreateIOProcID(
                aggregateDeviceID,
                Self.captureIOProc,
                Unmanaged.passUnretained(preparedContext).toOpaque(),
                &ioProcID
            )
            guard status == noErr, let ioProcID else { throw Failure.osStatus(status) }

            status = AudioDeviceStart(aggregateDeviceID, ioProcID)
            guard status == noErr else { throw Failure.osStatus(status) }
            isRunning = true
        } catch {
            _ = stop()
            throw error
        }
    }

    /// Idempotent fixed inverse order: stop IO → destroy IOProc → join
    /// conversion worker → shut down fan-out (checking quiescence) → mark
    /// producer detached → destroy private Aggregate → destroy Tap.
    @discardableResult
    func stop() -> Bool {
        defer { callbackContext?.signalControlPlaneProgress(force: true) }
        var ioProcStopped = true
        if let ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            let stopStatus = AudioDeviceStop(aggregateDeviceID, ioProcID)
            if stopStatus != noErr {
                captureLogger.error("AudioDeviceStop failed: \(Int32(stopStatus))")
            }
            let destroyStatus = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            if destroyStatus != noErr {
                captureLogger.error("AudioDeviceDestroyIOProcID failed: \(Int32(destroyStatus))")
                ioProcStopped = false
            } else {
                self.ioProcID = nil
            }
        }
        if ioProcStopped {
            callbackContext?.stopConversionDelivery()
        }
        let shutdownConfirmed = callbackContext?.beginShutdown() ?? true
        if ioProcStopped && shutdownConfirmed {
            callbackContext?.markProducerDetached()
            didConfirmProducerDetached = true
        } else {
            captureLogger.error("Tap shutdown incomplete (ioProcStopped=\(ioProcStopped), shutdownConfirmed=\(shutdownConfirmed))")
        }
        if ioProcStopped {
            if aggregateDeviceID != kAudioObjectUnknown {
                let status = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
                if status != noErr {
                    captureLogger.error("AudioHardwareDestroyAggregateDevice failed: \(Int32(status))")
                } else {
                    aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
                }
            }
            if tapID != kAudioObjectUnknown {
                let status = AudioHardwareDestroyProcessTap(tapID)
                if status != noErr {
                    captureLogger.error("AudioHardwareDestroyProcessTap failed: \(Int32(status))")
                } else {
                    tapID = AudioObjectID(kAudioObjectUnknown)
                }
            }
        } else {
            captureLogger.error("Skipping aggregate/tap destruction because IOProc failed to stop cleanly")
        }
        tapFormat = nil
        isRunning = false
        return didConfirmProducerDetached
    }

    /// Backend-actor publication used by output handoff preparation. Failed
    /// validation or allocation leaves the last committed snapshot intact.
    func publishCaptureBindings(
        _ bindings: [OpaquePointer],
        generation: UInt64
    ) -> Bool {
        callbackContext?.publish(bindings: bindings, generation: generation) ?? false
    }

    /// Backend-actor proof that the Process Tap callback has moved to the
    /// requested immutable snapshot generation.
    func acknowledgeCaptureBindings(generation: UInt64) -> Bool {
        callbackContext?.acknowledge(generation: generation) ?? false
    }

    private static let captureIOProc: AudioDeviceIOProc = {
        _, _, inputData, inputTime, _, _, clientData in
        guard let clientData else { return noErr }
        let context = Unmanaged<CaptureCallbackContext>.fromOpaque(clientData).takeUnretainedValue()
        _ = context.write(input: inputData, timestamp: inputTime)
        return noErr
    }

    private func readTapFormat(_ tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        let expectedSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr, size == expectedSize else { throw Failure.unavailableTapFormat }
        return format
    }

    private func readTapUID(_ tapID: AudioObjectID) throws -> String {
        var value: Unmanaged<CFString>?
        let expectedSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var size = expectedSize
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, size == expectedSize, let value else { throw Failure.unavailableTapUID }
        return value.takeRetainedValue() as String
    }
}

/// The IOProc retains only an unretained pointer to this session-owned arena.
/// `TapOnlyCaptureSession.stop()` unregisters IO before releasing it; binding
/// reclamation additionally waits for the producer gate proof.
final class CaptureCallbackContext {
    private var adapter: PreparedCaptureAdapter?
    private let fanout: OpaquePointer
    private let progressNotifier: CaptureProgressNotifier
    private let progressSource: DispatchSourceUserDataAdd

    var signalActivity: AudioSignalActivitySnapshot {
        adapter?.signalActivity ?? .silent
    }

    init?(
        progressNotifier: CaptureProgressNotifier = CaptureProgressNotifier()
    ) {
        guard let fanout = ypq_capture_fanout_create() else { return nil }
        let published = ypq_capture_fanout_publish(fanout, nil, 0, 1)
        guard published else {
            ypq_capture_fanout_destroy(fanout)
            return nil
        }
        self.fanout = fanout
        self.progressNotifier = progressNotifier
        let source = DispatchSource.makeUserDataAddSource(
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [progressNotifier] in
            Task { await progressNotifier.signal() }
        }
        self.progressSource = source
        source.resume()
    }

    deinit {
        adapter?.stopRealtimeDelivery()
        progressSource.cancel()
        ypq_capture_fanout_destroy(fanout)
    }

    func prepare(adapter: PreparedCaptureAdapter) -> Bool {
        guard self.adapter == nil,
              adapter.prepareRealtimeDelivery(toFanout: fanout) else { return false }
        adapter.setConversionProgressHandler { [weak self] in
            self?.signalControlPlaneProgress()
        }
        self.adapter = adapter
        return true
    }

    func publish(bindings: [OpaquePointer], generation: UInt64) -> Bool {
        let nullableBindings = bindings.map(Optional.some)
        return nullableBindings.withUnsafeBufferPointer {
            ypq_capture_fanout_publish(
                fanout,
                $0.baseAddress,
                UInt32($0.count),
                generation
            )
        }
    }

    func acknowledge(generation: UInt64) -> Bool {
        ypq_capture_fanout_acknowledge(fanout, generation)
    }

    func signalControlPlaneProgress(force: Bool = false) {
        guard force || progressNotifier.hasActiveWaiters else { return }
        progressSource.add(data: 1)
    }

    func beginShutdown() -> Bool {
        ypq_capture_fanout_begin_shutdown(fanout)
    }

    func stopConversionDelivery() {
        adapter?.stopRealtimeDelivery()
    }

    func markProducerDetached() {
        ypq_capture_fanout_mark_producer_detached(fanout)
    }

    func write(
        input: UnsafePointer<AudioBufferList>,
        timestamp: UnsafePointer<AudioTimeStamp>?
    ) -> UInt32 {
        if let timestamp {
            ypq_capture_fanout_record_producer_timestamp(
                fanout,
                timestamp.pointee.mSampleTime,
                timestamp.pointee.mHostTime
            )
        }
        guard let adapter else {
            signalControlPlaneProgress()
            return 0
        }
        let writtenFrames = adapter.write(input: input, toFanout: fanout)
        if !adapter.usesAudioConverter || writtenFrames == 0 {
            signalControlPlaneProgress()
        }
        return writtenFrames
    }
}
