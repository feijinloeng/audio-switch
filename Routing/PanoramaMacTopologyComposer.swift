import Foundation
import os

private let panoramaComposerLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "PanoramaComposer")

/// The panorama topology request. Every endpoint is a Core Audio output
/// device on this Mac.
struct PanoramaMacRouteRequest: Sendable {
    let identity: AppIdentity
    let groups: [AudioProcessGroup]
    let outputs: [OutputDeviceDescriptor]
    let profile: BufferProfile
    let delayMillisecondsByOutputUID: [String: Int]

    init(
        identity: AppIdentity,
        groups: [AudioProcessGroup],
        outputs: [OutputDeviceDescriptor],
        profile: BufferProfile = .panorama,
        delayMillisecondsByOutputUID: [String: Int] = [:]
    ) {
        self.identity = identity
        self.groups = groups
        self.outputs = outputs
        self.profile = profile
        self.delayMillisecondsByOutputUID = delayMillisecondsByOutputUID
    }
}

struct PanoramaMacActiveBinding: Sendable {
    let binding: ActiveBinding
    let capture: ActiveCapture
    let output: ActiveOutput
}

struct PanoramaMacRouteResources: Sendable {
    let outputs: [ActiveOutput]
    let captures: [ActiveCapture]
    let bindings: [PanoramaMacActiveBinding]
    let profile: BufferProfile

    init(
        outputs: [ActiveOutput],
        captures: [ActiveCapture],
        bindings: [PanoramaMacActiveBinding],
        profile: BufferProfile = .panorama
    ) {
        self.outputs = outputs
        self.captures = captures
        self.bindings = bindings
        self.profile = profile
    }
}

enum PanoramaMacTopologyError: Error, Equatable, Sendable {
    case outputCountOutOfRange(actual: Int)
    case duplicateOutput(uid: String)
    case outputNotReady(uid: String)
    case noCaptureGroups
    case invalidBufferProfile
    case lifecycleFailed
    case endpointNotActive(uid: String)
    case cannotIsolateLastEndpoint
}

/// Builds the one-capture-to-many-output branch of the panorama topology.
/// Every selected output receives a distinct binding (and hence its own
/// ASRC/clock bridge), while each Process Tap publishes the same source
/// frames to all of those bindings through its immutable fan-out snapshot.
struct PanoramaMacTopologyComposer: Sendable {
    private let capture: any CaptureSessionBackend
    private let output: any OutputSessionBackend
    private let binding: any RouteBindingBackend

    init(
        capture: any CaptureSessionBackend,
        output: any OutputSessionBackend,
        binding: any RouteBindingBackend
    ) {
        self.capture = capture
        self.output = output
        self.binding = binding
    }

    func activate(_ request: PanoramaMacRouteRequest) async throws -> PanoramaMacRouteResources {
        try validate(request)

        var activeOutputs: [ActiveOutput] = []
        var preparedCaptures: [PreparedCapture] = []
        var activeCaptures: [ActiveCapture] = []
        var preparedAssignments: [(capture: PreparedCapture, output: ActiveOutput, binding: PreparedBinding)] = []
        var committedBindingsByToken: [UUID: ActiveBinding] = [:]
        var activeAssignments: [PanoramaMacActiveBinding] = []

        do {
            for device in request.outputs {
                let preparedOutput = try await output.prepare(device: device)
                do {
                    activeOutputs.append(try await output.start(preparedOutput))
                } catch {
                    await output.discard(preparedOutput)
                    throw error
                }
            }

            for group in request.groups.sorted(by: Self.order) {
                preparedCaptures.append(
                    try await capture.prepare(
                        app: request.identity,
                        instance: group.instanceID,
                        group: group
                    )
                )
            }

            for preparedCapture in preparedCaptures {
                for activeOutput in activeOutputs {
                    preparedAssignments.append(
                        (
                                capture: preparedCapture,
                                output: activeOutput,
                                binding: try await binding.prepare(
                                    capture: preparedCapture,
                                    output: activeOutput,
                                    profile: request.profile
                                )
                        )
                    )
                }
            }

            for preparedCapture in preparedCaptures {
                activeCaptures.append(try await capture.start(preparedCapture))
            }

            let committedBindings = try await binding.commit(
                preparedAssignments.map(\.binding),
                requestID: UUID()
            )
            let committedByToken = Dictionary(
                committedBindings.map { ($0.token, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            committedBindingsByToken = committedByToken
            guard committedByToken.count == preparedAssignments.count else {
                throw PanoramaMacTopologyError.lifecycleFailed
            }
            let capturesByToken = Dictionary(
                activeCaptures.map { ($0.token, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            guard capturesByToken.count == activeCaptures.count else {
                throw PanoramaMacTopologyError.lifecycleFailed
            }
            activeAssignments = try preparedAssignments.map { assignment in
                guard let activeCapture = capturesByToken[assignment.capture.token],
                      let activeBinding = committedByToken[assignment.binding.token] else {
                    throw PanoramaMacTopologyError.lifecycleFailed
                }
                return PanoramaMacActiveBinding(
                    binding: activeBinding,
                    capture: activeCapture,
                    output: assignment.output
                )
            }

            for activeCapture in activeCaptures {
                let targets = activeAssignments
                    .filter { $0.capture.token == activeCapture.token }
                    .map { RouteBindingTarget($0.binding) }
                guard targets.count == activeOutputs.count else {
                    throw PanoramaMacTopologyError.lifecycleFailed
                }
                _ = try await capture.publishBindings(targets, for: activeCapture)
            }

            let delayFramesByOutputUID = Dictionary(
                request.outputs.map { output in
                    (
                        output.uid,
                        Self.manualDelayFrames(
                            milliseconds: request.delayMillisecondsByOutputUID[output.uid] ?? 0
                        )
                    )
                },
                uniquingKeysWith: { first, _ in first }
            )
            let additionalFramesByBindingToken = Dictionary(
                activeAssignments.map { assignment in
                    (
                        assignment.binding.token,
                        delayFramesByOutputUID[assignment.output.deviceUID] ?? 0
                    )
                },
                uniquingKeysWith: { first, _ in first }
            )
            try await binding.waitForPreRoll(
                activeAssignments.map(\.binding),
                minimumFrames: request.profile.preRollFrames
                    + (delayFramesByOutputUID.values.max() ?? 0)
            )
            try await binding.alignPreRoll(
                activeAssignments.map(\.binding),
                additionalFramesByBindingToken: additionalFramesByBindingToken
            )

            for activeOutput in activeOutputs {
                let outputBindings = activeAssignments
                    .filter { $0.output.token == activeOutput.token }
                    .map(\.binding)
                guard outputBindings.count == activeCaptures.count else {
                    throw PanoramaMacTopologyError.lifecycleFailed
                }
                try await output.setManualDelay(
                    milliseconds: request.delayMillisecondsByOutputUID[activeOutput.deviceUID] ?? 0,
                    for: activeOutput
                )
                try await output.activate(activeOutput, bindings: outputBindings)
            }

            return PanoramaMacRouteResources(
                outputs: activeOutputs,
                captures: activeCaptures,
                bindings: activeAssignments,
                profile: request.profile
            )
        } catch {
            for activeOutput in activeOutputs.reversed() {
                await output.stop(activeOutput)
            }
            for activeCapture in activeCaptures.reversed() {
                await capture.stop(activeCapture)
            }
            for assignment in preparedAssignments.reversed() {
                if let active = committedBindingsByToken[assignment.binding.token] {
                    await binding.teardown(active)
                } else {
                    await binding.discard(assignment.binding)
                }
            }
            let activeCaptureTokens = Set(activeCaptures.map(\.token))
            for preparedCapture in preparedCaptures.reversed() where !activeCaptureTokens.contains(preparedCapture.token) {
                await capture.discard(preparedCapture)
            }
            throw error
        }
    }

    /// Publishes runtime delay targets to already-running physical outputs.
    /// No capture, binding, render snapshot, or AUHAL lifecycle is changed.
    func updateManualDelay(
        endpointUID: String,
        milliseconds: Int,
        in resources: PanoramaMacRouteResources
    ) async throws {
        guard let activeOutput = resources.outputs.first(where: {
            $0.deviceUID == endpointUID
        }) else {
            throw PanoramaMacTopologyError.endpointNotActive(uid: endpointUID)
        }
        try await output.setManualDelay(milliseconds: milliseconds, for: activeOutput)
    }

    func teardown(_ resources: PanoramaMacRouteResources) async {
        for activeOutput in resources.outputs.reversed() {
            await output.stop(activeOutput)
        }
        for activeCapture in resources.captures.reversed() {
            await capture.stop(activeCapture)
        }
        for assignment in resources.bindings.reversed() {
            await binding.teardown(assignment.binding)
        }
    }

    /// Hot-swaps one local output into an already-active panorama route. The
    /// existing outputs, captures, and bindings are untouched; the joining
    /// output starts silent (`initialGain: 0`) so the engine can fade it in.
    /// On failure every newly prepared resource is rolled back and the original
    /// route is returned untouched.
    func addEndpoint(
        device: OutputDeviceDescriptor,
        delayMilliseconds: Int,
        to resources: PanoramaMacRouteResources
    ) async throws -> PanoramaMacRouteResources {
        guard device.readiness.isPreflightReady else {
            throw PanoramaMacTopologyError.outputNotReady(uid: device.uid)
        }
        guard !resources.outputs.contains(where: { $0.deviceUID == device.uid }) else {
            throw PanoramaMacTopologyError.duplicateOutput(uid: device.uid)
        }
        guard resources.outputs.count < PanoramaTopologyLimits.maximumMacEndpointCount else {
            throw PanoramaMacTopologyError.outputCountOutOfRange(actual: resources.outputs.count + 1)
        }
        let profile = resources.profile
        let delayFrames = Self.manualDelayFrames(milliseconds: delayMilliseconds)
        guard profile.isValid,
              profile.preRollFrames.addingReportingOverflow(delayFrames).partialValue <= profile.capacityFrames,
              !profile.preRollFrames.addingReportingOverflow(delayFrames).overflow else {
            throw PanoramaMacTopologyError.invalidBufferProfile
        }
        let orderedCaptures = resources.captures.sorted { lhs, rhs in
            if lhs.instanceID.ownerPID != rhs.instanceID.ownerPID {
                return lhs.instanceID.ownerPID < rhs.instanceID.ownerPID
            }
            return lhs.instanceID.launchGeneration < rhs.instanceID.launchGeneration
        }

        let preparedOutput = try await output.prepare(device: device)
        let activeOutput: ActiveOutput
        do {
            activeOutput = try await output.start(preparedOutput)
        } catch {
            await output.discard(preparedOutput)
            throw error
        }

        var preparedByCaptureToken: [(capture: ActiveCapture, prepared: PreparedBinding)] = []
        var preparedBindings: [PreparedBinding] = []
        var activeBindings: [ActiveBinding] = []
        var assignments: [PanoramaMacActiveBinding] = []
        var rollbackTargetsByCaptureToken: [
            UUID: (capture: ActiveCapture, targets: [RouteBindingTarget])
        ] = [:]
        do {
            for capture in orderedCaptures {
                let prepared = try await binding.prepare(
                    capture: PreparedCapture(instanceID: capture.instanceID, token: capture.token),
                    output: activeOutput,
                    profile: profile
                )
                preparedByCaptureToken.append((capture: capture, prepared: prepared))
                preparedBindings.append(prepared)
            }
            activeBindings = try await binding.commit(preparedBindings, requestID: UUID())
            let activeByToken = Dictionary(
                activeBindings.map { ($0.token, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            guard activeByToken.count == preparedBindings.count else {
                throw PanoramaMacTopologyError.lifecycleFailed
            }
            assignments = try preparedByCaptureToken.map { pair in
                guard let active = activeByToken[pair.prepared.token] else {
                    throw PanoramaMacTopologyError.lifecycleFailed
                }
                return PanoramaMacActiveBinding(binding: active, capture: pair.capture, output: activeOutput)
            }

            // Re-publish each capture fan-out so it now also feeds the joining
            // binding. Existing bindings keep their queue and ASRC state.
            for activeCapture in orderedCaptures {
                let originalTargets = resources.bindings
                    .filter { $0.capture.token == activeCapture.token }
                    .map { RouteBindingTarget($0.binding) }
                guard !originalTargets.isEmpty,
                      let newAssignment = assignments.first(where: {
                          $0.capture.token == activeCapture.token
                      }) else {
                    throw PanoramaMacTopologyError.lifecycleFailed
                }
                let targets = originalTargets + [RouteBindingTarget(newAssignment.binding)]
                let publication = try await capture.publishBindings(targets, for: activeCapture)
                // Record rollback only once `publishBindings` succeeded for this capture.
                rollbackTargetsByCaptureToken[activeCapture.token] = (
                    capture: activeCapture,
                    targets: originalTargets
                )
                try await capture.acknowledge(publication)
            }

            let additionalFramesByBindingToken = Dictionary(
                activeBindings.map { ($0.token, delayFrames) },
                uniquingKeysWith: { first, _ in first }
            )
            try await binding.waitForPreRoll(
                activeBindings,
                minimumFrames: profile.preRollFrames + delayFrames
            )
            try await binding.alignPreRoll(
                activeBindings,
                additionalFramesByBindingToken: additionalFramesByBindingToken
            )

            try await output.setManualDelay(milliseconds: delayMilliseconds, for: activeOutput)
            // Start silent so the engine can publish gain 1 and fade the new
            // speaker in over the render core's gain ramp.
            try await output.activate(
                activeOutput,
                bindings: activeBindings,
                initialGain: 0
            )
        } catch {
            // Restore every capture snapshot that may have seen a joining
            // binding, then wait until its callback has left the newer snapshot
            // before retiring that binding. If restore/acknowledgement fails,
            // keep that binding allocated: retaining memory on this exceptional
            // path is safer than freeing an address a live callback may use.
            var capturesSafeToRetire: Set<UUID> = []
            for activeCapture in orderedCaptures.reversed() {
                guard let rollback = rollbackTargetsByCaptureToken[activeCapture.token] else {
                    continue
                }
                do {
                    let publication = try await capture.publishBindings(
                        rollback.targets,
                        for: rollback.capture
                    )
                    try await capture.acknowledge(publication)
                    capturesSafeToRetire.insert(activeCapture.token)
                } catch {
                    // Keep all new bindings for this capture in the backend.
                }
            }

            for active in activeBindings.reversed() {
                if let assignment = assignments.first(where: {
                    $0.binding.token == active.token
                }),
                   rollbackTargetsByCaptureToken[assignment.capture.token] != nil,
                   !capturesSafeToRetire.contains(assignment.capture.token) {
                    continue
                }
                await binding.teardown(active)
            }
            let activeTokens = Set(activeBindings.map(\.token))
            for prepared in preparedBindings.reversed()
            where !activeTokens.contains(prepared.token) {
                await binding.discard(prepared)
            }
            await output.stop(activeOutput)
            throw error
        }

        return PanoramaMacRouteResources(
            outputs: resources.outputs + [activeOutput],
            captures: resources.captures,
            bindings: resources.bindings + assignments,
            profile: profile
        )
    }

    /// Removes one unhealthy local endpoint without touching the remaining
    /// captures or outputs. Publication moves every capture fan-out away from
    /// the endpoint before its AUHAL claim and binding memory are retired.
    /// A caller may therefore keep the last healthy endpoint audible in the
    /// documented degraded state.
    func isolate(
        endpointUID: String,
        from resources: PanoramaMacRouteResources
    ) async throws -> PanoramaMacRouteResources {
        let removedOutputs = resources.outputs.filter { $0.deviceUID == endpointUID }
        guard !removedOutputs.isEmpty else {
            throw PanoramaMacTopologyError.endpointNotActive(uid: endpointUID)
        }
        let remainingOutputs = resources.outputs.filter { $0.deviceUID != endpointUID }
        guard !remainingOutputs.isEmpty else {
            throw PanoramaMacTopologyError.cannotIsolateLastEndpoint
        }
        let removedTokens = Set(removedOutputs.map(\.token))
        let remainingBindings = resources.bindings.filter {
            !removedTokens.contains($0.output.token)
        }
        let removedBindings = resources.bindings.filter {
            removedTokens.contains($0.output.token)
        }

        var rollbackTargetsByCaptureToken: [UUID: [RouteBindingTarget]] = [:]
        var publishedCaptures: [ActiveCapture] = []
        do {
            for activeCapture in resources.captures {
                let targets = remainingBindings
                    .filter { $0.capture.token == activeCapture.token }
                    .map { RouteBindingTarget($0.binding) }
                guard !targets.isEmpty else {
                    throw PanoramaMacTopologyError.lifecycleFailed
                }
                rollbackTargetsByCaptureToken[activeCapture.token] = resources.bindings
                    .filter { $0.capture.token == activeCapture.token }
                    .map { RouteBindingTarget($0.binding) }
                let publication = try await capture.publishBindings(targets, for: activeCapture)
                publishedCaptures.append(activeCapture)
                try await capture.acknowledge(publication)
            }
        } catch {
            for activeCapture in publishedCaptures.reversed() {
                guard let targets = rollbackTargetsByCaptureToken[activeCapture.token] else {
                    continue
                }
                do {
                    let publication = try await capture.publishBindings(targets, for: activeCapture)
                    try await capture.acknowledge(publication)
                } catch {
                    // Keep every binding allocated if snapshot restoration
                    // cannot be proven; freeing one may race a live callback.
                    panoramaComposerLogger.error("Failed to restore capture snapshot during endpoint isolation")
                }
            }
            throw error
        }

        for outputToStop in removedOutputs.reversed() {
            await output.stop(outputToStop)
        }
        for bindingToRetire in removedBindings.reversed() {
            await binding.teardown(bindingToRetire.binding)
        }
        return PanoramaMacRouteResources(
            outputs: remainingOutputs,
            captures: resources.captures,
            bindings: remainingBindings,
            profile: resources.profile
        )
    }

    private func validate(_ request: PanoramaMacRouteRequest) throws {
        // 2026-08-14 极限测试验证：本机输出最多 4 路（3 蓝牙 + 本机扬声器）可稳定播放。
        guard (2 ... PanoramaTopologyLimits.maximumMacEndpointCount)
            .contains(request.outputs.count) else {
            throw PanoramaMacTopologyError.outputCountOutOfRange(actual: request.outputs.count)
        }
        guard !request.groups.isEmpty,
              Set(request.groups.map(\.instanceID)).count == request.groups.count else {
            throw PanoramaMacTopologyError.noCaptureGroups
        }
        let maxDelayFrames = request.outputs.map {
            Self.manualDelayFrames(milliseconds: request.delayMillisecondsByOutputUID[$0.uid] ?? 0)
        }.max() ?? 0
        let (requiredFrames, framesOverflow) = request.profile.preRollFrames.addingReportingOverflow(maxDelayFrames)
        guard request.profile.isValid,
              !framesOverflow,
              requiredFrames <= request.profile.capacityFrames else {
            throw PanoramaMacTopologyError.invalidBufferProfile
        }
        var seenUIDs = Set<String>()
        for output in request.outputs {
            guard seenUIDs.insert(output.uid).inserted else {
                throw PanoramaMacTopologyError.duplicateOutput(uid: output.uid)
            }
            // Discovery can prove format viability, but only the real output
            // backend can prove that AUHAL IO starts. Accept the production
            // snapshot here and let prepare/start propagate the exact failure.
            guard output.readiness.isPreflightReady else {
                throw PanoramaMacTopologyError.outputNotReady(uid: output.uid)
            }
        }
    }

    private static func manualDelayFrames(milliseconds: Int) -> UInt32 {
        UInt32(
            min(
                max(milliseconds, 0),
                PanoramaGroupMember.maximumManualDelayMilliseconds
            ) * 48
        )
    }

    private static func order(_ lhs: AudioProcessGroup, _ rhs: AudioProcessGroup) -> Bool {
        if lhs.instanceID.ownerPID != rhs.instanceID.ownerPID {
            return lhs.instanceID.ownerPID < rhs.instanceID.ownerPID
        }
        return lhs.instanceID.launchGeneration < rhs.instanceID.launchGeneration
    }
}
