import XCTest
@testable import AudioSwitchHarness

final class PanoramaMacTopologyComposerTests: XCTestCase {
    func testActivateRollbackDiscardsEveryPreparedBindingAndStopsEveryResource() async {
        let backend = MockPanoramaBackend()
        let composer = makeComposer(backend)
        let identity = TestFixture.identity()
        let groups = [TestFixture.group(identity: identity)]
        let request = PanoramaMacRouteRequest(
            identity: identity,
            groups: groups,
            outputs: [
                TestFixture.descriptor(uid: "speaker-a"),
                TestFixture.descriptor(uid: "speaker-b"),
            ]
        )
        await backend.setFailures(commit: true)

        do {
            _ = try await composer.activate(request)
            XCTFail("commit failure should abort activation")
        } catch {}

        let events = await backend.events()
        XCTAssertEqual(events.preparedBindingTokens.count, 2)
        XCTAssertEqual(
            Set(events.discardedBindingTokens),
            Set(events.preparedBindingTokens)
        )
        XCTAssertTrue(events.tornDownBindingTokens.isEmpty)
        XCTAssertEqual(
            Set(events.stoppedOutputTokens),
            Set(events.preparedOutputTokens)
        )
        XCTAssertEqual(events.stoppedCaptureTokens.count, 1)
    }

    func testAddEndpointCommitFailureDiscardsPreparedBindings() async throws {
        let backend = MockPanoramaBackend()
        let composer = makeComposer(backend)
        let identity = TestFixture.identity()
        let group = TestFixture.group(identity: identity)
        let initial = try await composer.activate(
            PanoramaMacRouteRequest(
                identity: identity,
                groups: [group],
                outputs: [
                    TestFixture.descriptor(uid: "speaker-a"),
                    TestFixture.descriptor(uid: "speaker-b"),
                ]
            )
        )
        await backend.resetEvents()
        await backend.setFailures(commit: true)

        do {
            _ = try await composer.addEndpoint(
                device: TestFixture.descriptor(uid: "speaker-c"),
                delayMilliseconds: 0,
                to: initial
            )
            XCTFail("commit failure should abort addEndpoint")
        } catch {}

        let events = await backend.events()
        let outputToken = await backend.lastOutputToken()
        let newOutput = try XCTUnwrap(outputToken)
        XCTAssertEqual(events.preparedBindingTokens.count, 1)
        XCTAssertEqual(
            Set(events.discardedBindingTokens),
            Set(events.preparedBindingTokens)
        )
        XCTAssertTrue(events.tornDownBindingTokens.isEmpty)
        XCTAssertEqual(events.stoppedOutputTokens, [newOutput])
        XCTAssertTrue(
            Set(events.stoppedOutputTokens)
                .isDisjoint(with: Set(initial.outputs.map(\.token)))
        )
    }

    func testAddEndpointActivationFailureRestoresFanoutAndRetiresNewBinding() async throws {
        let backend = MockPanoramaBackend()
        let composer = makeComposer(backend)
        let identity = TestFixture.identity()
        let groups = [
            TestFixture.group(identity: identity, pid: 100, processToken: 1),
            TestFixture.group(identity: identity, pid: 101, processToken: 2),
        ]
        let initial = try await composer.activate(
            PanoramaMacRouteRequest(
                identity: identity,
                groups: groups,
                outputs: [
                    TestFixture.descriptor(uid: "speaker-a"),
                    TestFixture.descriptor(uid: "speaker-b"),
                ]
            )
        )
        await backend.resetEvents()
        await backend.setFailures(activation: true)

        do {
            _ = try await composer.addEndpoint(
                device: TestFixture.descriptor(uid: "speaker-c"),
                delayMilliseconds: 25,
                to: initial
            )
            XCTFail("activation failure should abort addEndpoint")
        } catch {}

        let events = await backend.events()
        let outputToken = await backend.lastOutputToken()
        let newOutput = try XCTUnwrap(outputToken)
        XCTAssertEqual(events.preparedBindingTokens.count, 2)
        XCTAssertEqual(
            Set(events.tornDownBindingTokens),
            Set(events.preparedBindingTokens)
        )
        XCTAssertTrue(events.discardedBindingTokens.isEmpty)
        XCTAssertEqual(events.stoppedOutputTokens, [newOutput])
        for capture in initial.captures {
            let originalTargets = initial.bindings
                .filter { $0.capture.token == capture.token }
                .map(\.binding.token)
            let publications = events.publishedTargetsByCapture[capture.token] ?? []
            XCTAssertEqual(publications.count, 2)
            XCTAssertEqual(publications[0].count, originalTargets.count + 1)
            XCTAssertEqual(publications[1], originalTargets)
        }
    }

    func testActivateValidatesTopologyBeforePreparingResources() async {
        let backend = MockPanoramaBackend()
        let composer = makeComposer(backend)
        let identity = TestFixture.identity()
        let request = PanoramaMacRouteRequest(
            identity: identity,
            groups: [TestFixture.group(identity: identity)],
            outputs: [TestFixture.descriptor(uid: "only-one")]
        )

        do {
            _ = try await composer.activate(request)
            XCTFail("single endpoint panorama must be rejected")
        } catch let error as PanoramaMacTopologyError {
            XCTAssertEqual(error, .outputCountOutOfRange(actual: 1))
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let events = await backend.events()
        XCTAssertTrue(events.preparedOutputTokens.isEmpty)
        XCTAssertTrue(events.preparedBindingTokens.isEmpty)
    }

    func testAddEndpointEnforcesMaximumCountAndDuplicateGroupsRejected() async throws {
        let backend = MockPanoramaBackend()
        let composer = makeComposer(backend)
        let identity = TestFixture.identity()
        let duplicateGroup = TestFixture.group(identity: identity, pid: 100, processToken: 1)

        do {
            _ = try await composer.activate(
                PanoramaMacRouteRequest(
                    identity: identity,
                    groups: [duplicateGroup, duplicateGroup],
                    outputs: [
                        TestFixture.descriptor(uid: "speaker-a"),
                        TestFixture.descriptor(uid: "speaker-b"),
                    ]
                )
            )
            XCTFail("duplicate groups must be rejected")
        } catch {}

        var route = try await composer.activate(
            PanoramaMacRouteRequest(
                identity: identity,
                groups: [duplicateGroup],
                outputs: [
                    TestFixture.descriptor(uid: "speaker-a"),
                    TestFixture.descriptor(uid: "speaker-b"),
                ]
            )
        )
        route = try await composer.addEndpoint(
            device: TestFixture.descriptor(uid: "speaker-c"),
            delayMilliseconds: 0,
            to: route
        )
        route = try await composer.addEndpoint(
            device: TestFixture.descriptor(uid: "speaker-d"),
            delayMilliseconds: 0,
            to: route
        )
        do {
            _ = try await composer.addEndpoint(
                device: TestFixture.descriptor(uid: "speaker-e"),
                delayMilliseconds: 0,
                to: route
            )
            XCTFail("fifth endpoint must be rejected")
        } catch let error as PanoramaMacTopologyError {
            XCTAssertEqual(error, .outputCountOutOfRange(actual: 5))
        }
    }

    private func makeComposer(
        _ backend: MockPanoramaBackend
    ) -> PanoramaMacTopologyComposer {
        PanoramaMacTopologyComposer(
            capture: backend,
            output: backend,
            binding: backend
        )
    }
}
