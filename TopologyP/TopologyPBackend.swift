import AudioToolbox
import Foundation
import os
import RealtimeCore

private let backendLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "TopologyPBackend")

enum PreRollWaitPolicy {
    /// Panorama buffers are expressed on the shared 48 kHz program timeline.
    /// Waiting a fixed 250 ms can never fill its one-second pre-roll, so derive
    /// the deadline from the requested frame count and retain a scheduling
    /// margin for Core Audio callback startup.
    static func timeoutMilliseconds(minimumFrames: UInt32) -> Int64 {
        let timelineFramesPerSecond: UInt64 = 48_000
        let frameMilliseconds = (
            UInt64(minimumFrames) * 1_000 + timelineFramesPerSecond - 1
        ) / timelineFramesPerSecond
        return Int64(max(250, frameMilliseconds + 250))
    }
}

enum PreRollAlignmentPolicy {
    static func discardFrames(queuedFrames: UInt32, desiredFrames: UInt32) -> UInt32 {
        queuedFrames > desiredFrames ? queuedFrames - desiredFrames : 0
    }
}

struct OutputClaimBindingState: Equatable, Sendable {
    let bindingToken: UUID
    let outputClaimToken: UUID
    let isActive: Bool
}

enum OutputClaimRenderEligibility {
    static func eligibleBindingTokens(
        _ bindings: [OutputClaimBindingState],
        activeOutputClaims: Set<UUID>
    ) -> Set<UUID> {
        Set(bindings.compactMap { binding in
            binding.isActive && activeOutputClaims.contains(binding.outputClaimToken)
                ? binding.bindingToken
                : nil
        })
    }
}

enum OutputDeviceSessionProfilePolicy {
    static func resolveCommitProfile(
        existingSessionProfile: BufferProfile?,
        selectedProfiles: [BufferProfile],
        existingManualDelayMilliseconds: Int
    ) -> (profile: BufferProfile, manualDelayMilliseconds: Int)? {
        guard let renderProfile = selectedProfiles.first,
              selectedProfiles.allSatisfy({ $0 == renderProfile }) else {
            return nil
        }
        if let existingSessionProfile, existingSessionProfile != renderProfile {
            return nil
        }
        let manualDelay = renderProfile == .panorama ? existingManualDelayMilliseconds : 0
        return (renderProfile, manualDelay)
    }

    static func isCompatible(
        _ profile: BufferProfile,
        with renderProfile: BufferProfile
    ) -> Bool {
        profile == renderProfile
    }
}

/// Control-plane proof of the binding tokens currently borrowed by the
/// immutable AUHAL render snapshot. Claim removal records the replacement
/// before binding retirement runs, so retirement cannot rebuild the same
/// physical-device snapshot a second time and reset unaffected ASRC state.
struct OutputRenderSnapshotState: Equatable, Sendable {
    private(set) var renderedBindingTokens: Set<UUID>

    init(renderedBindingTokens: Set<UUID> = []) {
        self.renderedBindingTokens = renderedBindingTokens
    }

    func requiresReplacement(removing bindingTokens: Set<UUID>) -> Bool {
        !renderedBindingTokens.isDisjoint(with: bindingTokens)
    }

    func requiresReplacement(publishing bindingTokens: Set<UUID>) -> Bool {
        renderedBindingTokens != bindingTokens
    }

    mutating func recordPublished(_ bindingTokens: Set<UUID>) {
        renderedBindingTokens = bindingTokens
    }

    /// Executes one physical snapshot replacement only when at least one of
    /// the removed bindings is still borrowed by the published snapshot.
    /// Recording happens after the replacement succeeds, so a failed
    /// replacement never creates a false reclamation proof.
    @discardableResult
    mutating func replaceIfNeeded(
        removing bindingTokens: Set<UUID>,
        publishing replacementTokens: Set<UUID>,
        perform: () throws -> Void
    ) rethrows -> Bool {
        guard requiresReplacement(removing: bindingTokens) else {
            return false
        }
        try perform()
        recordPublished(replacementTokens)
        return true
    }
}

/// Concrete topology-P resource owner. Its actor isolation serializes Core
/// Audio lifecycle work; render and capture callbacks touch only C++ binding
/// state. The app composition root constructs this as its single backend.
actor TopologyPBackend: CaptureSessionBackend, OutputSessionBackend, RouteBindingBackend {
    struct OutputMetrics: Equatable, Sendable {
        let sampleRate: Double
        let formatID: UInt32
        let formatFlags: UInt32
        let channels: UInt32
        let bytesPerFrame: UInt32
    }

    struct BindingMetrics: Equatable, Sendable {
        let producerCallbackCount: UInt64
        let queuedFrames: UInt32
        let overrunFrames: UInt64
        let underrunFrames: UInt64
        let lastProducerSampleTime: Double
    }

    struct BluetoothPlaybackActivity: Equatable, Sendable {
        static let none = BluetoothPlaybackActivity(
            activeDeviceUIDs: [],
            activeAppPersistenceKeys: [],
            captureActivity: .silent,
            renderActivity: .silent
        )

        let activeDeviceUIDs: Set<String>
        let activeAppPersistenceKeys: [String]
        let captureActivity: AudioSignalActivitySnapshot
        let renderActivity: AudioSignalActivitySnapshot

        var hasActiveRoute: Bool { !activeDeviceUIDs.isEmpty }
    }

    private final class CaptureResource {
        let instanceID: AppInstanceID
        let processObjectIDs: [AudioObjectID]
        let label: String
        let progressNotifier = CaptureProgressNotifier()
        var session: TapOnlyCaptureSession?
        var bindingSnapshotGeneration: UInt64 = 1

        init(instanceID: AppInstanceID, processObjectIDs: [AudioObjectID], label: String) {
            self.instanceID = instanceID
            self.processObjectIDs = processObjectIDs
            self.label = label
        }
    }

    private final class OutputResource {
        let deviceUID: String
        let deviceID: AudioDeviceID
        let clientFormat: AudioStreamBasicDescription
        var session: AUHALOutputSession?
        var snapshotGeneration: UInt64 = 0
        var activeOutputClaims: Set<UUID> = []
        var profile: BufferProfile?
        var manualDelayMilliseconds = 0
        var renderSnapshot = OutputRenderSnapshotState()
        var isRetired = false

        init(deviceUID: String, deviceID: AudioDeviceID, clientFormat: AudioStreamBasicDescription) {
            self.deviceUID = deviceUID
            self.deviceID = deviceID
            self.clientFormat = clientFormat
        }
    }

    private final class BindingResource {
        let token: UUID
        let pointer: OpaquePointer
        let captureToken: UUID
        let output: OutputResource
        let outputClaimToken: UUID
        let profile: BufferProfile
        var isActive = false

        init(
            token: UUID,
            pointer: OpaquePointer,
            captureToken: UUID,
            output: OutputResource,
            outputClaimToken: UUID,
            profile: BufferProfile
        ) {
            self.token = token
            self.pointer = pointer
            self.captureToken = captureToken
            self.output = output
            self.outputClaimToken = outputClaimToken
            self.profile = profile
        }
    }

    private let hal: SystemCoreAudioHAL
    private let maxCallbackFrames: UInt32
    private var captures: [UUID: CaptureResource] = [:]
    /// Each transaction owns a distinct output claim token. Claims that name
    /// the same stable UID deliberately share exactly one physical resource.
    private var outputs: [UUID: OutputResource] = [:]
    private var outputResourcesByUID: [String: OutputResource] = [:]
    private var bindings: [UUID: BindingResource] = [:]
    private var pendingBindingRetirementTokens: Set<UUID> = []
    private var retirementRetryAttempt = 0
    private var retirementRetryTask: Task<Void, Never>?

    init(hal: SystemCoreAudioHAL, maxCallbackFrames: UInt32 = 16_384) {
        self.hal = hal
        self.maxCallbackFrames = max(1, maxCallbackFrames)
    }

    func prepare(
        app: AppIdentity,
        instance: AppInstanceID,
        group: AudioProcessGroup
    ) throws -> PreparedCapture {
        guard group.instanceID == instance,
              let objectIDs = hal.resolveProcessObjectIDs(for: Array(group.processObjects)),
              !objectIDs.isEmpty else {
            throw RouteTransactionBackendError.prepareFailed
        }
        let capture = PreparedCapture(instanceID: instance, token: UUID())
        captures[capture.token] = CaptureResource(
            instanceID: instance,
            processObjectIDs: objectIDs,
            label: app.persistenceKey
        )
        return capture
    }

    func discard(_ capture: PreparedCapture) {
        guard let resource = captures[capture.token], resource.session == nil else { return }
        captures.removeValue(forKey: capture.token)
    }

    func start(_ capture: PreparedCapture) throws -> ActiveCapture {
        guard let captureResource = captures[capture.token],
              captureResource.session == nil else {
            throw RouteTransactionBackendError.prepareFailed
        }
        let session = TapOnlyCaptureSession(progressNotifier: captureResource.progressNotifier)
        do {
            try session.start(
                processObjectIDs: captureResource.processObjectIDs,
                label: captureResource.label,
                maxCallbackFrames: maxCallbackFrames
            )
        } catch {
            // `stop` seals the producer gate even if startup failed after an
            // IOProc was registered, leaving binding reclamation to teardown.
            _ = session.stop()
            throw error
        }
        captureResource.session = session
        return ActiveCapture(instanceID: capture.instanceID, token: capture.token)
    }

    func stop(_ capture: ActiveCapture) {
        guard let resource = captures[capture.token] else { return }
        if let session = resource.session {
            _ = session.stop()
        }
        resource.session = nil
        releaseCaptureResourceIfUnused(capture.token)
    }

    func publishBindings(
        _ bindingTargets: [RouteBindingTarget],
        for capture: ActiveCapture
    ) throws -> CaptureBindingPublication {
        guard !bindingTargets.isEmpty,
              Set(bindingTargets.map(\.token)).count == bindingTargets.count,
              let captureResource = captures[capture.token],
              let session = captureResource.session,
              bindingTargets.allSatisfy({ target in
                  target.instanceID == capture.instanceID
                      && captureToken(for: target.token) == capture.token
              }) else {
            throw RouteTransactionBackendError.commitFailed
        }
        let pointers = bindingTargets.compactMap { bindingPointer(for: $0.token) }
        guard pointers.count == bindingTargets.count else {
            throw RouteTransactionBackendError.commitFailed
        }
        var generation = captureResource.bindingSnapshotGeneration &+ 1
        if generation == 0 {
            generation = 1
        }
        guard session.publishCaptureBindings(pointers, generation: generation) else {
            throw RouteTransactionBackendError.commitFailed
        }
        captureResource.bindingSnapshotGeneration = generation
        return CaptureBindingPublication(
            instanceID: capture.instanceID,
            captureToken: capture.token,
            generation: generation
        )
    }

    private func captureToken(for bindingToken: UUID) -> UUID? {
        bindings[bindingToken]?.captureToken
    }

    private func bindingPointer(for bindingToken: UUID) -> OpaquePointer? {
        bindings[bindingToken]?.pointer
    }

    func acknowledge(_ publication: CaptureBindingPublication) async throws {
        guard let captureResource = captures[publication.captureToken],
              captureResource.bindingSnapshotGeneration >= publication.generation,
              let session = captureResource.session else {
            throw RouteTransactionBackendError.commitFailed
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(250))
        let notifier = captureResource.progressNotifier
        var observedProgress = await notifier.currentGeneration()
        while true {
            guard let currentResource = captures[publication.captureToken],
                  currentResource === captureResource,
                  currentResource.bindingSnapshotGeneration >= publication.generation,
                  currentResource.session === session else {
                throw RouteTransactionBackendError.commitFailed
            }
            if session.acknowledgeCaptureBindings(generation: publication.generation) {
                return
            }
            observedProgress = try await waitForCaptureProgress(
                notifier: notifier,
                after: observedProgress,
                until: deadline
            )
        }
    }

    func prepare(device: OutputDeviceDescriptor) throws -> PreparedOutput {
        guard let deviceID = hal.resolveOutputDeviceID(uid: device.uid) else {
            throw RouteTransactionBackendError.prepareFailed
        }
        let clientFormat: AudioStreamBasicDescription
        do {
            clientFormat = try DeviceFormatNegotiator.clientFormat(for: device)
        } catch {
            throw RouteTransactionBackendError.prepareFailed
        }
        let output = PreparedOutput(deviceUID: device.uid, token: UUID())
        let resource: OutputResource
        if let existing = outputResourcesByUID[device.uid] {
            if existing.deviceID == deviceID,
               existing.clientFormat.mSampleRate == clientFormat.mSampleRate,
               existing.clientFormat.mFormatID == clientFormat.mFormatID,
               existing.clientFormat.mFormatFlags == clientFormat.mFormatFlags,
               existing.clientFormat.mChannelsPerFrame == clientFormat.mChannelsPerFrame,
               existing.clientFormat.mBytesPerFrame == clientFormat.mBytesPerFrame,
               !existing.isRetired {
                resource = existing
            } else if existing.activeOutputClaims.isEmpty && existing.session == nil {
                invalidateOutputResource(existing)
                resource = OutputResource(
                    deviceUID: device.uid,
                    deviceID: deviceID,
                    clientFormat: clientFormat
                )
            } else {
                // Never tear down another active app's live AUHAL output
                // session from `prepare(device:)`; let reconciliation handle
                // the device/format transition explicitly.
                backendLogger.error("Refusing to replace active output session for format/device change")
                throw RouteTransactionBackendError.prepareFailed
            }
        } else {
            resource = OutputResource(
                deviceUID: device.uid,
                deviceID: deviceID,
                clientFormat: clientFormat
            )
        }
        outputResourcesByUID[device.uid] = resource
        outputs[output.token] = resource
        return output
    }

    func discard(_ output: PreparedOutput) {
        guard let resource = outputs[output.token],
              !resource.activeOutputClaims.contains(output.token) else { return }
        outputs.removeValue(forKey: output.token)
        releaseOutputResourceIfUnused(resource)
    }

    /// This is a logical ownership transition. AUHAL starts only in
    /// `activate`, after all bindings are known, so a physical device receives
    /// precisely one device-wide render session rather than one per app.
    func start(_ output: PreparedOutput) throws -> ActiveOutput {
        guard let resource = outputs[output.token] else { throw RouteTransactionBackendError.prepareFailed }
        resource.activeOutputClaims.insert(output.token)
        return ActiveOutput(deviceUID: output.deviceUID, token: output.token)
    }

    func activate(
        _ output: ActiveOutput,
        bindings activeBindings: [ActiveBinding],
        initialGain: Float = 1
    ) throws {
        guard let outputResource = outputs[output.token],
              outputResource.activeOutputClaims.contains(output.token) else {
            throw RouteTransactionBackendError.commitFailed
        }
        let selected = renderEligibleBindings(for: outputResource)
        guard activeBindings.allSatisfy({ active in
            guard let resource = bindings[active.token] else { return false }
            return resource.output === outputResource
                && resource.outputClaimToken == output.token
                && selected.contains { $0 === resource }
        }),
              let resolution = OutputDeviceSessionProfilePolicy.resolveCommitProfile(
                  existingSessionProfile: outputResource.session == nil ? nil : outputResource.profile,
                  selectedProfiles: selected.map(\.profile),
                  existingManualDelayMilliseconds: outputResource.manualDelayMilliseconds
              ) else {
            // A physical output has one buffer profile and one device delay
            // line. Reject the conflicting claim before touching the current
            // snapshot, so another app keeps its working output session.
            throw RouteTransactionBackendError.commitFailed
        }
        let renderProfile = resolution.profile
        let manualDelayMilliseconds = resolution.manualDelayMilliseconds

        let normalizedInitialGain = initialGain.isFinite
            ? min(max(initialGain, 0), 1)
            : 0
        for active in activeBindings {
            guard let resource = bindings[active.token] else {
                throw RouteTransactionBackendError.commitFailed
            }
            ypq_route_binding_publish_controls(
                resource.pointer,
                normalizedInitialGain,
                false
            )
        }

        let selectedTokens = Set(selected.map(\.token))
        if let existingSession = outputResource.session {
            if outputResource.renderSnapshot.requiresReplacement(publishing: selectedTokens) {
                try existingSession.replaceBindings(selected.map(\.pointer), profile: renderProfile)
            }
            existingSession.setManualDelay(milliseconds: manualDelayMilliseconds)
        } else {
            let session = try AUHALOutputSession(
                deviceID: outputResource.deviceID,
                clientSampleRate: outputResource.clientFormat.mSampleRate,
                bindings: selected.map(\.pointer),
                profile: renderProfile,
                maxCallbackFrames: maxCallbackFrames,
                manualDelayMilliseconds: manualDelayMilliseconds
            )
            do {
                try session.start()
            } catch {
                session.stop()
                throw error
            }
            outputResource.session = session
        }
        outputResource.profile = renderProfile
        outputResource.manualDelayMilliseconds = manualDelayMilliseconds
        outputResource.renderSnapshot.recordPublished(selectedTokens)
    }

    func setManualDelay(milliseconds: Int, for output: ActiveOutput) throws {
        guard let resource = outputs[output.token],
              resource.activeOutputClaims.contains(output.token) else {
            throw RouteTransactionBackendError.commitFailed
        }
        if let profile = resource.profile, profile != .panorama {
            throw RouteTransactionBackendError.commitFailed
        }
        let clamped = min(
            max(milliseconds, 0),
            PanoramaGroupMember.maximumManualDelayMilliseconds
        )
        resource.manualDelayMilliseconds = clamped
        resource.session?.setManualDelay(milliseconds: clamped)
    }

    func stop(_ output: ActiveOutput) {
        guard let outputResource = outputs[output.token] else { return }
        outputResource.activeOutputClaims.remove(output.token)
        outputs.removeValue(forKey: output.token)
        guard outputResource.activeOutputClaims.isEmpty else {
            removeStoppedClaimFromRenderSnapshot(
                output.token,
                outputResource: outputResource
            )
            releaseOutputResourceIfUnused(outputResource)
            return
        }

        outputResource.session?.stop()
        outputResource.snapshotGeneration = Self.nextGeneration(after: outputResource.snapshotGeneration)
        outputResource.session?.acknowledgeSnapshotRemoval(generation: outputResource.snapshotGeneration)
        outputResource.session = nil
        outputResource.profile = nil
        outputResource.renderSnapshot.recordPublished([])
        for resource in bindings.values where resource.output === outputResource {
            ypq_route_binding_acknowledge_snapshot_removal(resource.pointer, outputResource.snapshotGeneration)
        }
        releaseOutputResourceIfUnused(outputResource)
    }

    func renderMetrics(deviceUID: String) -> AUHALOutputSession.RenderMetrics? {
        outputResourcesByUID[deviceUID]?.session?.renderMetrics()
    }

    /// Snapshots active Bluetooth output routes and the capture/render signal
    /// levels feeding them so control-plane guards can distinguish live audio
    /// from paused silence.
    func bluetoothPlaybackActivity(
        bluetoothDeviceUIDs: Set<String>
    ) -> BluetoothPlaybackActivity {
        guard !bluetoothDeviceUIDs.isEmpty else { return .none }
        var activeDeviceUIDs = Set<String>()
        var activeAppKeys = Set<String>()
        var maxCapturePeak: Float = 0
        var latestCaptureAudibleTicks: UInt64 = 0
        var maxRenderPeak: Float = 0
        var latestRenderAudibleTicks: UInt64 = 0

        for deviceUID in bluetoothDeviceUIDs {
            guard let output = outputResourcesByUID[deviceUID],
                  let session = output.session,
                  !output.activeOutputClaims.isEmpty else {
                continue
            }
            activeDeviceUIDs.insert(deviceUID)
            if let render = session.renderMetrics() {
                if render.latestPeak > maxRenderPeak {
                    maxRenderPeak = render.latestPeak
                }
                if render.lastAudibleHostTicks > latestRenderAudibleTicks {
                    latestRenderAudibleTicks = render.lastAudibleHostTicks
                }
            }
            for binding in renderEligibleBindings(for: output)
            where output.renderSnapshot.renderedBindingTokens.contains(binding.token) {
                guard let capture = captures[binding.captureToken],
                      let captureSession = capture.session else {
                    continue
                }
                activeAppKeys.insert(capture.label)
                let captureSignal = captureSession.signalActivity
                if captureSignal.latestPeak > maxCapturePeak {
                    maxCapturePeak = captureSignal.latestPeak
                }
                if captureSignal.lastAudibleHostTicks > latestCaptureAudibleTicks {
                    latestCaptureAudibleTicks = captureSignal.lastAudibleHostTicks
                }
            }
        }

        return BluetoothPlaybackActivity(
            activeDeviceUIDs: activeDeviceUIDs,
            activeAppPersistenceKeys: activeAppKeys.sorted(),
            captureActivity: AudioSignalActivitySnapshot(
                latestPeak: maxCapturePeak,
                lastAudibleHostTicks: latestCaptureAudibleTicks
            ),
            renderActivity: AudioSignalActivitySnapshot(
                latestPeak: maxRenderPeak,
                lastAudibleHostTicks: latestRenderAudibleTicks
            )
        )
    }

    func outputMetrics(deviceUID: String) -> OutputMetrics? {
        guard let format = outputResourcesByUID[deviceUID]?.clientFormat else { return nil }
        return OutputMetrics(
            sampleRate: format.mSampleRate,
            formatID: format.mFormatID,
            formatFlags: format.mFormatFlags,
            channels: format.mChannelsPerFrame,
            bytesPerFrame: format.mBytesPerFrame
        )
    }

    func bindingMetrics(_ binding: ActiveBinding) -> BindingMetrics? {
        guard let resource = bindings[binding.token] else { return nil }
        return BindingMetrics(
            producerCallbackCount: ypq_route_binding_producer_callback_count(resource.pointer),
            queuedFrames: ypq_route_binding_available_frames(resource.pointer),
            overrunFrames: ypq_route_binding_overrun_frames(resource.pointer),
            underrunFrames: ypq_route_binding_underrun_frames(resource.pointer),
            lastProducerSampleTime: ypq_route_binding_last_producer_sample_time(resource.pointer)
        )
    }

    /// Updates a committed binding in place. The C API publishes bounded
    /// controls atomically, so this actor method never recreates a Tap,
    /// aggregate device, AUHAL unit, or render snapshot for slider changes.
    func publish(controls: RouteBindingControls, to binding: ActiveBinding) {
        guard let resource = bindings[binding.token], resource.isActive else { return }
        ypq_route_binding_publish_controls(
            resource.pointer,
            controls.gain,
            controls.muted
        )
    }

    func prepare(
        capture: PreparedCapture,
        output: ActiveOutput,
        profile: BufferProfile
    ) throws -> PreparedBinding {
        guard profile.isValid,
              captures[capture.token] != nil,
              let outputResource = outputs[output.token],
              !outputResource.isRetired,
              outputResource.activeOutputClaims.contains(output.token),
              let pointer = ypq_route_binding_create(profile.capacityFrames) else {
            throw RouteTransactionBackendError.prepareFailed
        }
        let binding = PreparedBinding(instanceID: capture.instanceID, token: UUID())
        bindings[binding.token] = BindingResource(
            token: binding.token,
            pointer: pointer,
            captureToken: capture.token,
            output: outputResource,
            outputClaimToken: output.token,
            profile: profile
        )
        return binding
    }

    func discard(_ binding: PreparedBinding) {
        finalizeBinding(token: binding.token)
    }

    func commit(_ prepared: [PreparedBinding], requestID: UUID) throws -> [ActiveBinding] {
        guard !prepared.isEmpty,
              prepared.allSatisfy({ bindings[$0.token] != nil }) else {
            throw RouteTransactionBackendError.commitFailed
        }
        return prepared.map { binding in
            bindings[binding.token]?.isActive = true
            return ActiveBinding(instanceID: binding.instanceID, token: binding.token)
        }
    }

    func waitForPreRoll(
        _ activeBindings: [ActiveBinding],
        minimumFrames: UInt32
    ) async throws {
        guard !activeBindings.isEmpty,
              activeBindings.allSatisfy({ bindings[$0.token]?.isActive == true }) else {
            throw RouteTransactionBackendError.commitFailed
        }
        guard minimumFrames > 0 else { return }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(
            by: .milliseconds(
                PreRollWaitPolicy.timeoutMilliseconds(minimumFrames: minimumFrames)
            )
        )
        var observedProgressByCapture: [UUID: UInt64] = [:]
        for activeBinding in activeBindings {
            guard let resource = bindings[activeBinding.token],
                  let captureResource = captures[resource.captureToken] else {
                throw RouteTransactionBackendError.commitFailed
            }
            observedProgressByCapture[resource.captureToken] = await captureResource.progressNotifier.currentGeneration()
        }
        while true {
            var waitingNotifier: (captureToken: UUID, notifier: CaptureProgressNotifier, observed: UInt64)?
            guard activeBindings.allSatisfy({ activeBinding in
                guard let resource = bindings[activeBinding.token],
                      resource.isActive,
                      !resource.output.isRetired,
                      resource.output.activeOutputClaims.contains(resource.outputClaimToken),
                      captures[resource.captureToken]?.session != nil else {
                    return false
                }
                return true
            }) else {
                throw RouteTransactionBackendError.commitFailed
            }
            let ready = activeBindings.allSatisfy { activeBinding in
                guard let resource = bindings[activeBinding.token] else {
                    return false
                }
                let isReady = ypq_route_binding_available_frames(resource.pointer) >= minimumFrames
                    || ypq_route_binding_produced_frames(resource.pointer) >= minimumFrames
                if !isReady, waitingNotifier == nil, let captureResource = captures[resource.captureToken] {
                    waitingNotifier = (
                        resource.captureToken,
                        captureResource.progressNotifier,
                        observedProgressByCapture[resource.captureToken] ?? 0
                    )
                }
                return isReady
            }
            if ready { return }
            guard let target = waitingNotifier else {
                throw RouteTransactionBackendError.commitFailed
            }
            let nextGeneration = try await waitForCaptureProgress(
                notifier: target.notifier,
                after: target.observed,
                until: deadline
            )
            observedProgressByCapture[target.captureToken] = nextGeneration
        }
    }

    /// All panorama branches are filled until the most-delayed endpoint is
    /// ready. Without this trim every branch starts with the same queue depth,
    /// and the clock bridge would need minutes to drift toward a large manual
    /// offset. Drop only the older surplus frames from the less-delayed
    /// branches so every output starts at its own requested timeline offset.
    func alignPreRoll(
        _ activeBindings: [ActiveBinding],
        additionalFramesByBindingToken: [UUID: UInt32] = [:]
    ) throws {
        guard !activeBindings.isEmpty,
              activeBindings.allSatisfy({ bindings[$0.token]?.isActive == true }) else {
            throw RouteTransactionBackendError.commitFailed
        }
        var scratch = [Float](repeating: 0, count: Int(maxCallbackFrames) * 2)
        for activeBinding in activeBindings {
            guard let resource = bindings[activeBinding.token],
                  !resource.output.renderSnapshot.renderedBindingTokens.contains(resource.token) else {
                throw RouteTransactionBackendError.commitFailed
            }
            let additionalFrames = additionalFramesByBindingToken[activeBinding.token] ?? 0
            let (desired, overflow) = resource.profile.preRollFrames.addingReportingOverflow(additionalFrames)
            let clampedDesired = overflow ? UInt32.max : desired
            var remaining = PreRollAlignmentPolicy.discardFrames(
                queuedFrames: ypq_route_binding_available_frames(resource.pointer),
                desiredFrames: clampedDesired
            )
            while remaining > 0 {
                let chunk = min(remaining, maxCallbackFrames)
                let discarded = scratch.withUnsafeMutableBufferPointer {
                    ypq_route_binding_read_unmetered(resource.pointer, $0.baseAddress, chunk)
                }
                guard discarded > 0 else { break }
                remaining -= discarded
            }
        }
    }

    /// Races a real capture callback against the transaction deadline. This
    /// does not poll the atomics: each wake-up is caused by a callback
    /// completion, and the caller validates resource ownership again before
    /// committing the next lifecycle step.
    private func waitForCaptureProgress(
        notifier: CaptureProgressNotifier,
        after observedProgress: UInt64,
        until deadline: ContinuousClock.Instant
    ) async throws -> UInt64 {
        return try await withThrowingTaskGroup(of: UInt64.self) { group in
            group.addTask {
                guard let progressed = await notifier.waitForProgress(after: observedProgress) else {
                    throw CancellationError()
                }
                return progressed
            }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                throw RouteTransactionBackendError.commitFailed
            }
            defer { group.cancelAll() }
            guard let progressed = try await group.next() else {
                throw RouteTransactionBackendError.commitFailed
            }
            return progressed
        }
    }

    func teardown(_ binding: ActiveBinding) {
        finalizeBinding(token: binding.token)
    }

    /// The caller has already stopped the output (consumer) and capture
    /// (producer). If a platform callback has not yet quiesced, retaining the
    /// allocation is intentionally safer than freeing it; a later lifecycle
    /// retry can call this method again.
    private func finalizeBinding(token: UUID) {
        guard let resource = bindings[token] else {
            pendingBindingRetirementTokens.remove(token)
            return
        }
        _ = ypq_route_binding_begin_retirement(resource.pointer)
        ypq_route_binding_mark_producer_detached(resource.pointer)

        let output = resource.output
        if output.session != nil,
           !output.activeOutputClaims.isEmpty,
           output.renderSnapshot.requiresReplacement(removing: [token]) {
            let remaining = renderEligibleBindings(
                for: output,
                excludingBindingToken: token
            )
            let renderProfile = output.profile
            let compatibleRemaining = remaining.filter {
                guard let renderProfile else { return false }
                return OutputDeviceSessionProfilePolicy.isCompatible($0.profile, with: renderProfile)
            }
            if compatibleRemaining.isEmpty {
                output.session?.stop()
                output.session = nil
                output.profile = nil
                output.renderSnapshot.recordPublished([])
            } else {
                do {
                    try output.renderSnapshot.replaceIfNeeded(
                        removing: [token],
                        publishing: Set(compatibleRemaining.map(\.token))
                    ) {
                        try output.session?.replaceBindings(
                            compatibleRemaining.map(\.pointer),
                            profile: renderProfile ?? compatibleRemaining[0].profile
                        )
                    }
                } catch {
                    // Keep the old immutable snapshot and retain this binding;
                    // freeing it after an unsuccessful replacement would risk a
                    // callback dereferencing released realtime state.
                    pendingBindingRetirementTokens.insert(token)
                    scheduleBindingRetirementRetry()
                    return
                }
            }
        }
        output.snapshotGeneration = Self.nextGeneration(after: output.snapshotGeneration)
        ypq_route_binding_acknowledge_snapshot_removal(resource.pointer, output.snapshotGeneration)
        if ypq_route_binding_discard_sealed_tail(resource.pointer),
           ypq_route_binding_ready_to_reclaim(resource.pointer, output.snapshotGeneration),
           ypq_route_binding_finish_retirement(resource.pointer) {
            ypq_route_binding_destroy(resource.pointer)
            bindings.removeValue(forKey: token)
            pendingBindingRetirementTokens.remove(token)
            if pendingBindingRetirementTokens.isEmpty {
                retirementRetryAttempt = 0
            }
            releaseCaptureResourceIfUnused(resource.captureToken)
            releaseOutputResourceIfUnused(output)
        } else {
            pendingBindingRetirementTokens.insert(token)
            scheduleBindingRetirementRetry()
        }
    }

    private static let maximumRetirementRetryAttempts = 10

    private static func nextGeneration(after current: UInt64) -> UInt64 {
        let next = current &+ 1
        return next == 0 ? 1 : next
    }

    private func scheduleBindingRetirementRetry() {
        guard retirementRetryTask == nil,
              !pendingBindingRetirementTokens.isEmpty,
              retirementRetryAttempt < Self.maximumRetirementRetryAttempts else {
            if retirementRetryAttempt >= Self.maximumRetirementRetryAttempts,
               !pendingBindingRetirementTokens.isEmpty {
                backendLogger.error("Binding retirement exceeded retry cap; retaining \(self.pendingBindingRetirementTokens.count) bindings safely")
            }
            return
        }
        let delaySeconds = min(15, 1 << min(retirementRetryAttempt, 4))
        retirementRetryAttempt += 1
        retirementRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.completeScheduledRetirementRetry()
        }
    }

    private func completeScheduledRetirementRetry() {
        retirementRetryTask = nil
        retryPendingBindingRetirements()
    }

    private func retryPendingBindingRetirements() {
        for token in Array(pendingBindingRetirementTokens) {
            finalizeBinding(token: token)
        }
        scheduleBindingRetirementRetry()
    }

    private func renderEligibleBindings(
        for output: OutputResource,
        excludingBindingToken: UUID? = nil
    ) -> [BindingResource] {
        let candidates = bindings.compactMap { token, resource -> OutputClaimBindingState? in
            guard resource.output === output, token != excludingBindingToken else {
                return nil
            }
            return OutputClaimBindingState(
                bindingToken: token,
                outputClaimToken: resource.outputClaimToken,
                isActive: resource.isActive
            )
        }
        let eligibleTokens = OutputClaimRenderEligibility.eligibleBindingTokens(
            candidates,
            activeOutputClaims: output.activeOutputClaims
        )
        return eligibleTokens
            .sorted { $0.uuidString < $1.uuidString }
            .compactMap { bindings[$0] }
    }

    /// Removing one logical route claim must synchronously remove its bindings
    /// from the shared physical AUHAL snapshot. A failed capture restoration
    /// may retain those allocations, but it never retains render eligibility.
    private func removeStoppedClaimFromRenderSnapshot(
        _ stoppedClaimToken: UUID,
        outputResource: OutputResource
    ) {
        let removed = bindings.values.filter {
            $0.output === outputResource
                && $0.outputClaimToken == stoppedClaimToken
                && $0.isActive
        }
        let remaining = renderEligibleBindings(for: outputResource)
        let removedTokens = Set(removed.map(\.token))
        var excludedTokens = Set<UUID>()

        if let session = outputResource.session {
            if !outputResource.renderSnapshot.requiresReplacement(
                removing: removedTokens
            ) {
                // A prior coalesced claim removal already published the exact
                // remaining snapshot. Binding retirement must not replace it
                // again and reset unaffected bindings' ASRC/pre-roll state.
            } else if let renderProfile = outputResource.profile {
                let compatibleRemaining = remaining.filter {
                    OutputDeviceSessionProfilePolicy.isCompatible($0.profile, with: renderProfile)
                }
                let compatibleTokens = Set(compatibleRemaining.map(\.token))
                excludedTokens = Set(remaining.map(\.token)).subtracting(compatibleTokens)
                if compatibleRemaining.isEmpty {
                    session.stop()
                    outputResource.session = nil
                    outputResource.profile = nil
                    outputResource.renderSnapshot.recordPublished([])
                } else {
                    do {
                        try outputResource.renderSnapshot.replaceIfNeeded(
                            removing: removedTokens,
                            publishing: compatibleTokens
                        ) {
                            try session.replaceBindings(
                                compatibleRemaining.map(\.pointer),
                                profile: renderProfile
                            )
                        }
                    } catch {
                        // If the live host cannot replace its snapshot, stop
                        // that host before rebuilding the compatible claims.
                        session.stop()
                        outputResource.session = nil
                        outputResource.profile = nil
                        do {
                            let replacement = try AUHALOutputSession(
                                deviceID: outputResource.deviceID,
                                clientSampleRate: outputResource.clientFormat.mSampleRate,
                                bindings: compatibleRemaining.map(\.pointer),
                                profile: renderProfile,
                                maxCallbackFrames: maxCallbackFrames,
                                manualDelayMilliseconds: outputResource.manualDelayMilliseconds,
                                primeDelay: false
                            )
                            try replacement.start()
                            outputResource.session = replacement
                            outputResource.profile = renderProfile
                            outputResource.renderSnapshot.recordPublished(compatibleTokens)
                        } catch {
                            backendLogger.error("Failed to rebuild shared output session after claim removal")
                            outputResource.session = nil
                            outputResource.profile = nil
                            outputResource.renderSnapshot.recordPublished([])
                            excludedTokens.formUnion(compatibleTokens)
                        }
                    }
                }
            } else {
                session.stop()
                outputResource.session = nil
                outputResource.profile = nil
                outputResource.renderSnapshot.recordPublished([])
            }
        } else {
            outputResource.renderSnapshot.recordPublished([])
        }

        outputResource.snapshotGeneration = Self.nextGeneration(after: outputResource.snapshotGeneration)
        for resource in removed + bindings.values.filter({
            $0.output === outputResource && excludedTokens.contains($0.token)
        }) {
            ypq_route_binding_acknowledge_snapshot_removal(
                resource.pointer,
                outputResource.snapshotGeneration
            )
        }
    }

    private func releaseOutputResourceIfUnused(_ resource: OutputResource) {
        guard resource.session == nil,
              resource.activeOutputClaims.isEmpty,
              !outputs.values.contains(where: { $0 === resource }),
              !bindings.values.contains(where: { $0.output === resource }) else {
            return
        }
        if outputResourcesByUID[resource.deviceUID] === resource {
            outputResourcesByUID.removeValue(forKey: resource.deviceUID)
        }
    }

    private func releaseCaptureResourceIfUnused(_ captureToken: UUID) {
        guard let resource = captures[captureToken],
              resource.session == nil,
              !bindings.values.contains(where: { $0.captureToken == captureToken }) else {
            return
        }
        captures.removeValue(forKey: captureToken)
    }

    private func invalidateOutputResource(_ resource: OutputResource) {
        resource.isRetired = true
        resource.session?.stop()
        resource.snapshotGeneration = Self.nextGeneration(after: resource.snapshotGeneration)
        resource.session?.acknowledgeSnapshotRemoval(generation: resource.snapshotGeneration)
        resource.session = nil
        resource.profile = nil
        resource.renderSnapshot.recordPublished([])
        for binding in bindings.values where binding.output === resource {
            ypq_route_binding_acknowledge_snapshot_removal(
                binding.pointer,
                resource.snapshotGeneration
            )
        }

        let retiredTokens = outputs.compactMap { token, mapped -> UUID? in
            mapped === resource ? token : nil
        }
        for token in retiredTokens {
            outputs.removeValue(forKey: token)
        }
        resource.activeOutputClaims.removeAll()
        if outputResourcesByUID[resource.deviceUID] === resource {
            outputResourcesByUID.removeValue(forKey: resource.deviceUID)
        }
    }

}
