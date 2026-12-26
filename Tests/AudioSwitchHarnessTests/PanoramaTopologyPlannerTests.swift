import XCTest
@testable import AudioSwitchHarness

final class PanoramaTopologyPlannerTests: XCTestCase {
    func testValidSelectionBecomesExecutablePlanInUserOrder() throws {
        let candidates = [
            candidate("speaker-a", .builtIn),
            candidate("speaker-b", .wired),
        ]
        let configuration = configuration(["speaker-b", "speaker-a"])

        let plan = try PanoramaTopologyPlanner.makePlan(
            configuration: configuration,
            candidates: candidates
        ).get()
        XCTAssertEqual(
            plan.localEndpoints.map(\.id),
            [.macDevice(uid: "speaker-b"), .macDevice(uid: "speaker-a")]
        )
        XCTAssertEqual(plan.targetBufferFrames, 48_000)
    }

    func testPlannerRejectsInvalidMembershipAndAvailability() {
        let candidates = [
            candidate("speaker-a", .builtIn),
            candidate("speaker-b", .wired),
            candidate("speaker-c", .wired),
        ]
        XCTAssertEqual(
            PanoramaTopologyPlanner.makePlan(
                configuration: configuration(["speaker-a"]),
                candidates: candidates
            ),
            .failure(.memberCountOutOfRange(actual: 1))
        )
        XCTAssertEqual(
            PanoramaTopologyPlanner.makePlan(
                configuration: configuration(["speaker-a", "speaker-a"]),
                candidates: candidates
            ),
            .failure(.duplicateEndpoint(id: .macDevice(uid: "speaker-a")))
        )
        XCTAssertEqual(
            PanoramaTopologyPlanner.makePlan(
                configuration: configuration(["speaker-a", "missing"]),
                candidates: candidates
            ),
            .failure(.selectedEndpointMissing(id: .macDevice(uid: "missing")))
        )

        var unavailable = candidates
        unavailable[1] = PanoramaEndpointCandidate(
            id: .macDevice(uid: "speaker-b"),
            name: "speaker-b",
            transport: .wired,
            availability: .unavailable(reason: "disconnected")
        )
        XCTAssertEqual(
            PanoramaTopologyPlanner.makePlan(
                configuration: configuration(["speaker-a", "speaker-b"]),
                candidates: unavailable
            ),
            .failure(
                .endpointUnavailable(
                    id: .macDevice(uid: "speaker-b"),
                    reason: "disconnected"
                )
            )
        )
    }

    func testPlannerEnforcesBluetoothAndEndpointLimits() {
        let fourBluetooth = (0..<4).map {
            candidate("bt-\($0)", .bluetooth)
        }
        let configuration = configuration(["bt-0", "bt-1", "bt-2", "bt-3"])
        XCTAssertEqual(
            PanoramaTopologyPlanner.makePlan(
                configuration: configuration,
                candidates: fourBluetooth
            ),
            .failure(.tooManyMacBluetoothEndpoints(actual: 4))
        )
    }

    func testSelectionConstraintExplainsDisabledEndpoint() {
        let bluetooth = candidate("bt-new", .bluetooth)
        let selected = [
            candidate("bt-1", .bluetooth),
            candidate("bt-2", .bluetooth),
            candidate("bt-3", .bluetooth),
            candidate("speaker-a", .builtIn),
        ]
        XCTAssertEqual(
            PanoramaSelectionConstraint.disabledReason(
                for: bluetooth,
                selected: selected
            ),
            "最多选择 4 路"
        )

        let selectedThreeBluetooth = Array(selected.prefix(3))
        XCTAssertEqual(
            PanoramaSelectionConstraint.disabledReason(
                for: bluetooth,
                selected: selectedThreeBluetooth
            ),
            "这台 Mac 最多同时使用 3 个蓝牙输出"
        )
    }

    func testFaultRecoveryUsesRememberedFallbackOnlyWhenAllEndpointsFail() {
        let configuration = configuration(["speaker-a", "speaker-b"])
        let healthy = [
            candidate("speaker-a", .builtIn),
            candidate("speaker-b", .wired),
        ]
        XCTAssertEqual(
            PanoramaFaultRecoveryPlanner.action(
                configuration: configuration,
                candidates: healthy,
                lastSuccessfulSingleDeviceUID: "remembered"
            ),
            .remainActive(healthyEndpointCount: 2)
        )

        let oneHealthy = [
            candidate("speaker-a", .builtIn),
            PanoramaEndpointCandidate(
                id: .macDevice(uid: "speaker-b"),
                name: "speaker-b",
                transport: .wired,
                availability: .unavailable(reason: "unplugged")
            ),
        ]
        XCTAssertEqual(
            PanoramaFaultRecoveryPlanner.action(
                configuration: configuration,
                candidates: oneHealthy,
                lastSuccessfulSingleDeviceUID: "remembered"
            ),
            .remainActive(healthyEndpointCount: 1)
        )

        XCTAssertEqual(
            PanoramaFaultRecoveryPlanner.action(
                configuration: configuration,
                candidates: [],
                lastSuccessfulSingleDeviceUID: "remembered"
            ),
            .fallBackToSingleDevice(uid: "remembered")
        )
        XCTAssertEqual(
            PanoramaFaultRecoveryPlanner.action(
                configuration: configuration,
                candidates: [],
                lastSuccessfulSingleDeviceUID: nil
            ),
            .fallBackToSystemDefault
        )
    }

    func testActiveRouteDisconnectPlannerStepsDownUntilSingleDevice() {
        XCTAssertEqual(
            PanoramaActiveRouteDisconnectPlanner.action(
                activeOutputUIDs: ["a", "b", "c"],
                readyOutputUIDs: ["a", "b", "c"]
            ),
            .none
        )
        // 3 -> 2: isolate disconnected branch and stay in panorama.
        XCTAssertEqual(
            PanoramaActiveRouteDisconnectPlanner.action(
                activeOutputUIDs: ["a", "b", "c"],
                readyOutputUIDs: ["a", "b"]
            ),
            .isolate(missingUIDs: ["c"])
        )
        // 4 -> 2: isolate both disconnected branches and stay in panorama.
        XCTAssertEqual(
            PanoramaActiveRouteDisconnectPlanner.action(
                activeOutputUIDs: ["a", "b", "c", "d"],
                readyOutputUIDs: ["a", "d"]
            ),
            .isolate(missingUIDs: ["b", "c"])
        )
        // 2 -> 1: exit panorama onto the sole surviving speaker.
        XCTAssertEqual(
            PanoramaActiveRouteDisconnectPlanner.action(
                activeOutputUIDs: ["a", "b"],
                readyOutputUIDs: ["b"]
            ),
            .exitToSingleDevice(uid: "b")
        )
        // 3 -> 1: exit panorama onto the sole surviving speaker.
        XCTAssertEqual(
            PanoramaActiveRouteDisconnectPlanner.action(
                activeOutputUIDs: ["a", "b", "c"],
                readyOutputUIDs: ["c"]
            ),
            .exitToSingleDevice(uid: "c")
        )
        // 2 -> 0: all endpoints lost.
        XCTAssertEqual(
            PanoramaActiveRouteDisconnectPlanner.action(
                activeOutputUIDs: ["a", "b"],
                readyOutputUIDs: []
            ),
            .exitToSystemDefault
        )
    }

    private func candidate(
        _ uid: String,
        _ transport: PanoramaEndpointTransport
    ) -> PanoramaEndpointCandidate {
        PanoramaEndpointCandidate(
            id: .macDevice(uid: uid),
            name: uid,
            transport: transport,
            availability: .available
        )
    }

    private func configuration(_ uids: [String]) -> PanoramaGroupConfiguration {
        PanoramaGroupConfiguration(
            members: uids.map {
                PanoramaGroupMember(endpointID: .macDevice(uid: $0))
            }
        )
    }
}
