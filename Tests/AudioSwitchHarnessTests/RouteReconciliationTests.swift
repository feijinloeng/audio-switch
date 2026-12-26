import XCTest
@testable import AudioSwitchHarness

final class RouteReconciliationTests: XCTestCase {
    func testManagedRouteReconciliationRebuildsChangedAndTearsDownMissingGroups() {
        let unchanged = TestFixture.group(identity: TestFixture.identity("com.example.unchanged"))
        let changedIdentity = TestFixture.identity("com.example.changed")
        let priorChanged = TestFixture.group(identity: changedIdentity, processToken: 10)
        let currentChanged = TestFixture.group(identity: changedIdentity, processToken: 11)
        let removed = TestFixture.identity("com.example.removed")

        XCTAssertEqual(
            ManagedRouteReconciliation.actions(
                previous: [
                    unchanged.instanceID.app: [unchanged],
                    changedIdentity: [priorChanged],
                    removed: [TestFixture.group(identity: removed)],
                ],
                current: [
                    unchanged.instanceID.app: [unchanged],
                    changedIdentity: [currentChanged],
                ]
            ),
            [.rebuild(changedIdentity), .teardown(removed)]
        )
    }

    func testProcessOwnerResolverFollowsBoundedParentChainAndRejectsCycles() {
        let resolver = ProcessOwnerResolver()
        let application = DisplayableApplicationFact(
            pid: 100,
            bundleID: "com.example.player",
            isDisplayableGUI: true
        )
        let process = HALAudioProcessDescriptor(
            handle: ProcessObjectHandle(token: 1, halEpoch: 4),
            pid: 200,
            bundleID: nil,
            isRunningOutput: true,
            isRunning: true
        )

        let resolved = resolver.resolve(
            process,
            applicationsByPID: [100: application],
            parentPID: { $0 == 200 ? 100 : nil }
        )
        XCTAssertEqual(resolved?.processPID, 200)
        XCTAssertEqual(resolved?.instanceID.ownerPID, 100)

        let cycle = resolver.resolve(
            process,
            applicationsByPID: [:],
            parentPID: { $0 == 200 ? 201 : 200 }
        )
        XCTAssertNil(cycle)
    }

    func testProcessCatalogKeepsUnknownPlaybackStateButDropsExplicitlyStoppedOutput() {
        let catalog = CoreAudioProcessCatalog()
        let identity = TestFixture.identity()
        let instance = AppInstanceID(app: identity, ownerPID: 100, launchGeneration: 1)
        let playing = HALAudioProcessDescriptor(
            handle: ProcessObjectHandle(token: 1, halEpoch: 2),
            pid: 101,
            bundleID: identity.bundleID,
            isRunningOutput: nil,
            isRunning: nil
        )
        let stoppedOutput = HALAudioProcessDescriptor(
            handle: ProcessObjectHandle(token: 2, halEpoch: 2),
            pid: 102,
            bundleID: identity.bundleID,
            isRunningOutput: false,
            isRunning: true
        )

        let groups = catalog.replace(
            processes: [playing, stoppedOutput],
            serviceEpoch: 2,
            ownersByProcessPID: [101: instance, 102: instance]
        )

        XCTAssertEqual(groups[instance]?.processObjects, [playing.handle])
        XCTAssertEqual(groups[instance]?.generation, 1)
    }

    func testRouteCoordinatorRejectsStaleRequestAndCommitsCurrentManagedRoute() async {
        let coordinator = RouteCoordinator(initialHALEpoch: 7)
        let identity = TestFixture.identity()
        let selection = DefaultOutputSelection(deviceUID: "speaker", generation: 7)

        let stale = await coordinator.request(
            identity: identity,
            desired: .device(uid: "old-speaker"),
            defaultSelection: selection
        )
        guard let staleID = stale.requestID else {
            XCTFail("managed request should enter authorization")
            return
        }

        let current = await coordinator.request(
            identity: identity,
            desired: .device(uid: "speaker"),
            defaultSelection: selection
        )
        guard let currentID = current.requestID else {
            XCTFail("managed request should enter authorization")
            return
        }

        let staleResolution = await coordinator.resolveAuthorization(
            identity: identity,
            requestID: staleID,
            allowed: true
        )
        XCTAssertEqual(staleResolution.requestID, currentID)

        let preflight = await coordinator.resolveAuthorization(
            identity: identity,
            requestID: currentID,
            allowed: true
        )
        XCTAssertEqual(preflight.phase, .preflighting)

        let instance = AppInstanceID(app: identity, ownerPID: 100, launchGeneration: 1)
        let committed = await coordinator.commit(
            identity: identity,
            requestID: currentID,
            halEpoch: 7,
            defaultSelection: nil,
            effectiveByInstance: [
                instance: EffectiveRoute(
                    binding: .managed(deviceUID: "speaker"),
                    health: .active
                )
            ]
        )
        XCTAssertTrue(committed)

        let staleCommit = await coordinator.commit(
            identity: identity,
            requestID: staleID,
            halEpoch: 7,
            defaultSelection: nil,
            effectiveByInstance: [:]
        )
        XCTAssertFalse(staleCommit)
    }

    func testManagedRouteReconciliationIsOrderIndependent() {
        let identity = TestFixture.identity("com.example.order")
        let groupA = TestFixture.group(identity: identity, pid: 100, processToken: 1)
        let groupB = TestFixture.group(identity: identity, pid: 101, processToken: 2)
        XCTAssertEqual(
            ManagedRouteReconciliation.actions(
                previous: [identity: [groupA, groupB]],
                current: [identity: [groupB, groupA]]
            ),
            []
        )
    }

    func testProcessOwnerResolverPreservesDirectOwnerOnCycleAndTracksStartTime() {
        let resolver = ProcessOwnerResolver()
        let app = DisplayableApplicationFact(
            pid: 100,
            bundleID: "com.example.player",
            isDisplayableGUI: true
        )
        let process = HALAudioProcessDescriptor(
            handle: ProcessObjectHandle(token: 1, halEpoch: 1),
            pid: 100,
            bundleID: "com.example.player",
            isRunningOutput: true,
            isRunning: true
        )
        let resolvedFirst = resolver.resolve(
            process,
            applicationsByPID: [100: app],
            parentPID: { $0 == 100 ? 100 : nil },
            processStartTime: { _ in 1_000 }
        )
        let resolvedReused = resolver.resolve(
            process,
            applicationsByPID: [100: app],
            parentPID: { $0 == 100 ? 100 : nil },
            processStartTime: { _ in 2_000 }
        )
        XCTAssertNotNil(resolvedFirst)
        XCTAssertNotNil(resolvedReused)
        XCTAssertNotEqual(
            resolvedFirst?.instanceID.launchGeneration,
            resolvedReused?.instanceID.launchGeneration
        )
    }

    func testRouteCoordinatorIgnoresUnknownIdentityAndSupportsFailRequest() async {
        let coordinator = RouteCoordinator(initialHALEpoch: 1)
        let unknown = TestFixture.identity("com.example.unknown")
        let missing = await coordinator.resolveAuthorization(
            identity: unknown,
            requestID: UUID(),
            allowed: true
        )
        XCTAssertEqual(missing.phase, .idle)
        let missingCommit = await coordinator.commit(
            identity: unknown,
            requestID: UUID(),
            halEpoch: 1,
            defaultSelection: nil,
            effectiveByInstance: [:]
        )
        XCTAssertFalse(missingCommit)

        let identity = TestFixture.identity("com.example.fail")
        let started = await coordinator.request(
            identity: identity,
            desired: .device(uid: "speaker"),
            defaultSelection: DefaultOutputSelection(deviceUID: "speaker", generation: 1)
        )
        guard let requestID = started.requestID else {
            return XCTFail("expected request ID")
        }
        await coordinator.failRequest(
            identity: identity,
            requestID: requestID,
            failure: .routePreparationFailed
        )
        let afterFailCommit = await coordinator.commit(
            identity: identity,
            requestID: requestID,
            halEpoch: 1,
            defaultSelection: nil,
            effectiveByInstance: [:]
        )
        XCTAssertFalse(afterFailCommit)
        let afterFailAuth = await coordinator.resolveAuthorization(
            identity: identity,
            requestID: requestID,
            allowed: true
        )
        XCTAssertEqual(afterFailAuth.phase, .failed)
    }
}
