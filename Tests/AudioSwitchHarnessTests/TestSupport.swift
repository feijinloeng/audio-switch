import AudioToolbox
import Foundation
@testable import AudioSwitchHarness

enum TestFixture {
    static func identity(_ bundleID: String = "com.example.player") -> AppIdentity {
        guard let identity = AppIdentity(bundleID: bundleID) else {
            preconditionFailure("invalid test bundle identifier")
        }
        return identity
    }

    static func group(
        identity: AppIdentity,
        pid: pid_t = 100,
        launchGeneration: UInt64 = 1,
        processToken: UInt64 = 1
    ) -> AudioProcessGroup {
        AudioProcessGroup(
            instanceID: AppInstanceID(
                app: identity,
                ownerPID: pid,
                launchGeneration: launchGeneration
            ),
            processObjects: [ProcessObjectHandle(token: processToken)],
            generation: 1
        )
    }

    static func descriptor(
        uid: String,
        sampleRate: Double = 48_000,
        transport: OutputDeviceTransport = .builtIn
    ) -> OutputDeviceDescriptor {
        OutputDeviceDescriptor(
            uid: uid,
            name: uid,
            readiness: .formatReady,
            nominalSampleRate: sampleRate,
            channelCount: 2,
            transport: transport
        )
    }

    static func request(
        identity: AppIdentity,
        deviceUID: String,
        groups: [AudioProcessGroup],
        sampleRate: Double = 48_000,
        halEpoch: UInt64 = 0
    ) -> BackendRouteRequest {
        let device = descriptor(uid: deviceUID, sampleRate: sampleRate)
        return BackendRouteRequest(
            identity: identity,
            requestID: UUID(),
            targetDevice: device,
            groups: groups,
            bufferProfile: .profile(for: device),
            halEpoch: halEpoch
        )
    }
}

actor FakeAudioRoutingBackend: AudioRoutingBackend {
    enum PrepareBehavior: Sendable {
        case succeed
        case fail
        case permissionDenied
        case suspendThenSucceed
    }

    struct Stats: Equatable, Sendable {
        let prepareCalls: Int
        let handoffPrepareCalls: Int
        let commitCalls: Int
        let rollbackCalls: Int
        let teardownCalls: Int
        let finalizeHandoffCalls: Int
    }

    private var prepareCalls = 0
    private var handoffPrepareCalls = 0
    private var commitCalls = 0
    private var rollbackCalls = 0
    private var teardownCalls = 0
    private var finalizeHandoffCalls = 0
    private var behavior: PrepareBehavior = .succeed
    private var prepareRelease: CheckedContinuation<Void, Never>?
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasEnteredPrepare = false

    func setPrepareBehavior(_ behavior: PrepareBehavior) {
        self.behavior = behavior
        hasEnteredPrepare = false
    }

    func waitForPrepareEntry() async {
        if hasEnteredPrepare {
            return
        }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func releasePrepare() {
        prepareRelease?.resume()
        prepareRelease = nil
    }

    func stats() -> Stats {
        Stats(
            prepareCalls: prepareCalls,
            handoffPrepareCalls: handoffPrepareCalls,
            commitCalls: commitCalls,
            rollbackCalls: rollbackCalls,
            teardownCalls: teardownCalls,
            finalizeHandoffCalls: finalizeHandoffCalls
        )
    }

    func prepare(_ request: BackendRouteRequest) async throws -> PreparedRouteResources {
        prepareCalls += 1
        try await waitAtPrepareBoundaryIfNeeded()
        return preparedResources(for: request, handoffFrom: nil)
    }

    func prepareHandoff(
        from current: ActiveRouteResources,
        request: BackendRouteRequest
    ) async throws -> PreparedRouteResources {
        handoffPrepareCalls += 1
        try await waitAtPrepareBoundaryIfNeeded()
        return preparedResources(for: request, handoffFrom: current)
    }

    private func waitAtPrepareBoundaryIfNeeded() async throws {
        switch behavior {
        case .succeed:
            return
        case .fail:
            behavior = .succeed
            throw RouteTransactionBackendError.prepareFailed
        case .permissionDenied:
            behavior = .succeed
            throw TapOnlyCaptureSession.Failure.tapAuthorizationDenied(
                kAudioHardwareIllegalOperationError
            )
        case .suspendThenSucceed:
            behavior = .succeed
            hasEnteredPrepare = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { continuation in
                prepareRelease = continuation
            }
        }
    }

    private func preparedResources(
        for request: BackendRouteRequest,
        handoffFrom current: ActiveRouteResources?
    ) -> PreparedRouteResources {
        let output = ActiveOutput(
            deviceUID: request.targetDevice.uid,
            token: UUID()
        )
        let captures: [ActiveCapture]
        if let current {
            captures = current.captures
        } else {
            captures = request.groups.map {
                ActiveCapture(instanceID: $0.instanceID, token: UUID())
            }
        }
        let bindings = captures.map {
            PreparedBinding(instanceID: $0.instanceID, token: UUID())
        }
        return PreparedRouteResources(
            output: output,
            captures: captures,
            bindings: bindings,
            handoffFrom: current,
            handoffPreRollFrames: current == nil
                ? nil
                : request.bufferProfile.preRollFrames
        )
    }

    func commit(
        _ prepared: PreparedRouteResources,
        requestID: UUID
    ) async throws -> ActiveRouteResources {
        commitCalls += 1
        return ActiveRouteResources(
            output: prepared.output,
            captures: prepared.captures,
            bindings: prepared.bindings.map {
                ActiveBinding(instanceID: $0.instanceID, token: $0.token)
            }
        )
    }

    func rollback(_ prepared: PreparedRouteResources) async {
        rollbackCalls += 1
    }

    func finalizeHandoff(
        old: ActiveRouteResources,
        new: ActiveRouteResources
    ) async throws {
        finalizeHandoffCalls += 1
    }

    func teardown(_ active: ActiveRouteResources) async {
        teardownCalls += 1
    }
}

actor MockPanoramaBackend:
    CaptureSessionBackend,
    OutputSessionBackend,
    RouteBindingBackend
{
    enum Failure: Error, Sendable {
        case commit
        case activate
        case preRoll
    }

    struct Events: Equatable, Sendable {
        let preparedOutputTokens: [UUID]
        let stoppedOutputTokens: [UUID]
        let discardedOutputTokens: [UUID]
        let activatedOutputTokens: [UUID]
        let preparedBindingTokens: [UUID]
        let discardedBindingTokens: [UUID]
        let tornDownBindingTokens: [UUID]
        let publishedTargetsByCapture: [UUID: [[UUID]]]
        let stoppedCaptureTokens: [UUID]
        let discardedCaptureTokens: [UUID]
    }

    private var generation: UInt64 = 0
    private var failCommit = false
    private var failActivation = false
    private var failPreRoll = false
    private var lastPreparedOutputToken: UUID?
    private var preparedOutputTokens: [UUID] = []
    private var stoppedOutputTokens: [UUID] = []
    private var discardedOutputTokens: [UUID] = []
    private var activatedOutputTokens: [UUID] = []
    private var preparedBindingTokens: [UUID] = []
    private var discardedBindingTokens: [UUID] = []
    private var tornDownBindingTokens: [UUID] = []
    private var publishedTargetsByCapture: [UUID: [[UUID]]] = [:]
    private var stoppedCaptureTokens: [UUID] = []
    private var discardedCaptureTokens: [UUID] = []

    func setFailures(commit: Bool = false, activation: Bool = false, preRoll: Bool = false) {
        failCommit = commit
        failActivation = activation
        failPreRoll = preRoll
    }

    func resetEvents() {
        preparedOutputTokens.removeAll()
        stoppedOutputTokens.removeAll()
        discardedOutputTokens.removeAll()
        activatedOutputTokens.removeAll()
        preparedBindingTokens.removeAll()
        discardedBindingTokens.removeAll()
        tornDownBindingTokens.removeAll()
        publishedTargetsByCapture.removeAll()
        stoppedCaptureTokens.removeAll()
        discardedCaptureTokens.removeAll()
    }

    func events() -> Events {
        Events(
            preparedOutputTokens: preparedOutputTokens,
            stoppedOutputTokens: stoppedOutputTokens,
            discardedOutputTokens: discardedOutputTokens,
            activatedOutputTokens: activatedOutputTokens,
            preparedBindingTokens: preparedBindingTokens,
            discardedBindingTokens: discardedBindingTokens,
            tornDownBindingTokens: tornDownBindingTokens,
            publishedTargetsByCapture: publishedTargetsByCapture,
            stoppedCaptureTokens: stoppedCaptureTokens,
            discardedCaptureTokens: discardedCaptureTokens
        )
    }

    func lastOutputToken() -> UUID? {
        lastPreparedOutputToken
    }

    func prepare(
        app: AppIdentity,
        instance: AppInstanceID,
        group: AudioProcessGroup
    ) async throws -> PreparedCapture {
        PreparedCapture(instanceID: instance, token: UUID())
    }

    func discard(_ capture: PreparedCapture) async {
        discardedCaptureTokens.append(capture.token)
    }

    func start(_ capture: PreparedCapture) async throws -> ActiveCapture {
        ActiveCapture(instanceID: capture.instanceID, token: capture.token)
    }

    func stop(_ capture: ActiveCapture) async {
        stoppedCaptureTokens.append(capture.token)
    }

    func publishBindings(
        _ bindings: [RouteBindingTarget],
        for capture: ActiveCapture
    ) async throws -> CaptureBindingPublication {
        generation &+= 1
        publishedTargetsByCapture[capture.token, default: []].append(
            bindings.map(\.token)
        )
        return CaptureBindingPublication(
            instanceID: capture.instanceID,
            captureToken: capture.token,
            generation: generation
        )
    }

    func acknowledge(_ publication: CaptureBindingPublication) async throws {}

    func prepare(device: OutputDeviceDescriptor) async throws -> PreparedOutput {
        let token = UUID()
        lastPreparedOutputToken = token
        preparedOutputTokens.append(token)
        return PreparedOutput(deviceUID: device.uid, token: token)
    }

    func discard(_ output: PreparedOutput) async {
        discardedOutputTokens.append(output.token)
    }

    func start(_ output: PreparedOutput) async throws -> ActiveOutput {
        ActiveOutput(deviceUID: output.deviceUID, token: output.token)
    }

    func activate(
        _ output: ActiveOutput,
        bindings: [ActiveBinding],
        initialGain: Float
    ) async throws {
        if failActivation {
            throw Failure.activate
        }
        activatedOutputTokens.append(output.token)
    }

    func setManualDelay(
        milliseconds: Int,
        for output: ActiveOutput
    ) async throws {}

    func stop(_ output: ActiveOutput) async {
        stoppedOutputTokens.append(output.token)
    }

    func prepare(
        capture: PreparedCapture,
        output: ActiveOutput,
        profile: BufferProfile
    ) async throws -> PreparedBinding {
        let token = UUID()
        preparedBindingTokens.append(token)
        return PreparedBinding(instanceID: capture.instanceID, token: token)
    }

    func discard(_ binding: PreparedBinding) async {
        discardedBindingTokens.append(binding.token)
    }

    func commit(
        _ bindings: [PreparedBinding],
        requestID: UUID
    ) async throws -> [ActiveBinding] {
        if failCommit {
            throw Failure.commit
        }
        return bindings.map {
            ActiveBinding(instanceID: $0.instanceID, token: $0.token)
        }
    }

    func waitForPreRoll(
        _ bindings: [ActiveBinding],
        minimumFrames: UInt32
    ) async throws {
        if failPreRoll {
            throw Failure.preRoll
        }
    }

    func alignPreRoll(
        _ bindings: [ActiveBinding],
        additionalFramesByBindingToken: [UUID: UInt32]
    ) async throws {}

    func teardown(_ binding: ActiveBinding) async {
        tornDownBindingTokens.append(binding.token)
    }
}
