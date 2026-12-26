import XCTest
@testable import AudioSwitchHarness

final class AudioRouteTransactionExecutorTests: XCTestCase {
    func testCommitAndTeardownOwnActiveRoute() async {
        let backend = FakeAudioRoutingBackend()
        let executor = AudioRouteTransactionExecutor(backend: backend)
        let identity = TestFixture.identity()
        let groups = [TestFixture.group(identity: identity)]
        let request = TestFixture.request(
            identity: identity,
            deviceUID: "speaker-a",
            groups: groups
        )

        let outcome = await executor.execute(request)
        XCTAssertEqual(outcome, .committed(deviceUID: "speaker-a"))
        let activeBefore = await executor.activeRoute(for: identity)
        XCTAssertEqual(activeBefore?.output.deviceUID, "speaker-a")

        await executor.teardown(identity: identity)
        let activeAfter = await executor.activeRoute(for: identity)
        XCTAssertNil(activeAfter)
        let stats = await backend.stats()
        XCTAssertEqual(stats.prepareCalls, 1)
        XCTAssertEqual(stats.commitCalls, 1)
        XCTAssertEqual(stats.teardownCalls, 1)
    }

    func testNewerRequestCancelsPreparingRouteAndRollsItBack() async throws {
        let backend = FakeAudioRoutingBackend()
        let executor = AudioRouteTransactionExecutor(backend: backend)
        let identity = TestFixture.identity()
        let groups = [TestFixture.group(identity: identity)]
        let first = TestFixture.request(
            identity: identity,
            deviceUID: "speaker-a",
            groups: groups
        )
        let second = TestFixture.request(
            identity: identity,
            deviceUID: "speaker-b",
            groups: groups
        )
        await backend.setPrepareBehavior(.suspendThenSucceed)

        let firstTask = Task { await executor.execute(first) }
        await backend.waitForPrepareEntry()
        let secondTask = Task { await executor.execute(second) }
        try await waitUntilLatestRequest(executor, identity: identity, requestID: second.requestID)
        await backend.releasePrepare()

        let firstOutcome = await firstTask.value
        let secondOutcome = await secondTask.value
        XCTAssertEqual(firstOutcome, .cancelled)
        XCTAssertEqual(secondOutcome, .committed(deviceUID: "speaker-b"))
        let stats = await backend.stats()
        XCTAssertEqual(stats.prepareCalls, 2)
        XCTAssertEqual(stats.rollbackCalls, 1)
        XCTAssertEqual(stats.commitCalls, 1)
        XCTAssertEqual(stats.teardownCalls, 0)
        let active = await executor.activeRoute(for: identity)
        XCTAssertEqual(active?.output.deviceUID, "speaker-b")
    }

    func testTeardownWaitsForPreparingRouteAndRollsItBack() async throws {
        let backend = FakeAudioRoutingBackend()
        let executor = AudioRouteTransactionExecutor(backend: backend)
        let identity = TestFixture.identity()
        let groups = [TestFixture.group(identity: identity)]
        let request = TestFixture.request(
            identity: identity,
            deviceUID: "speaker-a",
            groups: groups
        )
        await backend.setPrepareBehavior(.suspendThenSucceed)

        let executeTask = Task { await executor.execute(request) }
        await backend.waitForPrepareEntry()
        let teardownTask = Task { await executor.teardown(identity: identity) }
        try await Task.sleep(for: .milliseconds(50))
        await backend.releasePrepare()

        let outcome = await executeTask.value
        await teardownTask.value
        XCTAssertEqual(outcome, .cancelled)
        let stats = await backend.stats()
        XCTAssertEqual(stats.rollbackCalls, 1)
        XCTAssertEqual(stats.teardownCalls, 0)
        let active = await executor.activeRoute(for: identity)
        XCTAssertNil(active)
    }

    func testPermissionFailureIsDistinguishedFromOrdinaryPrepareFailure() async {
        let backend = FakeAudioRoutingBackend()
        let executor = AudioRouteTransactionExecutor(backend: backend)
        let identity = TestFixture.identity()
        let groups = [TestFixture.group(identity: identity)]
        let request = TestFixture.request(
            identity: identity,
            deviceUID: "speaker-a",
            groups: groups
        )

        await backend.setPrepareBehavior(.permissionDenied)
        let permissionOutcome = await executor.execute(request)
        XCTAssertEqual(permissionOutcome, .failed(.capturePermissionDenied))

        await backend.setPrepareBehavior(.fail)
        let ordinaryOutcome = await executor.execute(request)
        XCTAssertEqual(ordinaryOutcome, .failed(.routePreparationFailed))
    }

    func testDeviceChangeUsesHandoffAndFinalizesOldRoute() async {
        let backend = FakeAudioRoutingBackend()
        let executor = AudioRouteTransactionExecutor(backend: backend)
        let identity = TestFixture.identity()
        let groups = [TestFixture.group(identity: identity)]
        let first = TestFixture.request(
            identity: identity,
            deviceUID: "speaker-a",
            groups: groups
        )
        let second = TestFixture.request(
            identity: identity,
            deviceUID: "speaker-b",
            groups: groups
        )

        let firstOutcome = await executor.execute(first)
        let secondOutcome = await executor.execute(second)
        XCTAssertEqual(firstOutcome, .committed(deviceUID: "speaker-a"))
        XCTAssertEqual(secondOutcome, .committed(deviceUID: "speaker-b"))
        let stats = await backend.stats()
        XCTAssertEqual(stats.handoffPrepareCalls, 1)
        XCTAssertEqual(stats.finalizeHandoffCalls, 1)
        XCTAssertEqual(stats.teardownCalls, 0)
        let active = await executor.activeRoute(for: identity)
        XCTAssertEqual(active?.output.deviceUID, "speaker-b")
    }

    func testDecoupledClockBridgedBackendPreparePublishesBindingsToCaptureFanout() async throws {
        let mock = MockPanoramaBackend()
        let bridged = DecoupledClockBridgedBackend(
            capture: mock,
            output: mock,
            binding: mock
        )
        let identity = TestFixture.identity("com.example.single-route")
        let group = TestFixture.group(identity: identity)
        let request = TestFixture.request(
            identity: identity,
            deviceUID: "BuiltInSpeakerDevice",
            groups: [group]
        )

        let prepared = try await bridged.prepare(request)
        XCTAssertEqual(prepared.captures.count, 1)
        XCTAssertEqual(prepared.bindings.count, 1)

        let events = await mock.events()
        let captureToken = prepared.captures[0].token
        let bindingToken = prepared.bindings[0].token
        XCTAssertEqual(events.publishedTargetsByCapture[captureToken], [[bindingToken]])

        await bridged.rollback(prepared)
    }

    private func waitUntilLatestRequest(
        _ executor: AudioRouteTransactionExecutor,
        identity: AppIdentity,
        requestID: UUID
    ) async throws {
        for _ in 0..<200 {
            if await executor.latestRequestID(for: identity) == requestID {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("newer request did not enter the transaction actor")
    }
}
