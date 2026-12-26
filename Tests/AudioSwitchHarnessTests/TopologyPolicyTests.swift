import AudioToolbox
import XCTest
@testable import AudioSwitchHarness

final class TopologyPolicyTests: XCTestCase {
    func testPreRollWaitAndAlignmentPolicies() {
        XCTAssertEqual(PreRollWaitPolicy.timeoutMilliseconds(minimumFrames: 0), 250)
        XCTAssertEqual(PreRollWaitPolicy.timeoutMilliseconds(minimumFrames: 48_000), 1_250)
        XCTAssertEqual(PreRollWaitPolicy.timeoutMilliseconds(minimumFrames: 96_000), 2_250)
        XCTAssertEqual(PreRollAlignmentPolicy.discardFrames(queuedFrames: 600, desiredFrames: 480), 120)
        XCTAssertEqual(PreRollAlignmentPolicy.discardFrames(queuedFrames: 400, desiredFrames: 480), 0)
    }

    func testRenderEligibilityRequiresActiveClaimAndBinding() {
        let activeClaim = UUID()
        let inactiveClaim = UUID()
        let eligibleBinding = UUID()
        let inactiveBinding = UUID()
        let unclaimedBinding = UUID()
        let bindings = [
            OutputClaimBindingState(
                bindingToken: eligibleBinding,
                outputClaimToken: activeClaim,
                isActive: true
            ),
            OutputClaimBindingState(
                bindingToken: inactiveBinding,
                outputClaimToken: activeClaim,
                isActive: false
            ),
            OutputClaimBindingState(
                bindingToken: unclaimedBinding,
                outputClaimToken: inactiveClaim,
                isActive: true
            ),
        ]

        XCTAssertEqual(
            OutputClaimRenderEligibility.eligibleBindingTokens(
                bindings,
                activeOutputClaims: [activeClaim]
            ),
            [eligibleBinding]
        )
    }

    func testRenderSnapshotOnlyReplacesBorrowedBindingsAndRecordsSuccess() throws {
        let borrowed = UUID()
        let retained = UUID()
        let replacement = UUID()
        var snapshot = OutputRenderSnapshotState(renderedBindingTokens: [borrowed, retained])

        var performed = false
        let skipped = snapshot.replaceIfNeeded(
            removing: [UUID()],
            publishing: [retained],
            perform: { performed = true }
        )
        XCTAssertFalse(skipped)
        XCTAssertFalse(performed)
        XCTAssertEqual(snapshot.renderedBindingTokens, [borrowed, retained])

        let replaced = snapshot.replaceIfNeeded(
            removing: [borrowed],
            publishing: [retained, replacement],
            perform: { performed = true }
        )
        XCTAssertTrue(replaced)
        XCTAssertTrue(performed)
        XCTAssertEqual(snapshot.renderedBindingTokens, [retained, replacement])
    }

    func testRenderSnapshotDoesNotRecordFailedReplacement() {
        enum ReplacementError: Error { case failed }

        let borrowed = UUID()
        var snapshot = OutputRenderSnapshotState(renderedBindingTokens: [borrowed])
        XCTAssertThrowsError(
            try snapshot.replaceIfNeeded(
                removing: [borrowed],
                publishing: [],
                perform: { throw ReplacementError.failed }
            )
        )
        XCTAssertEqual(snapshot.renderedBindingTokens, [borrowed])
    }

    func testCaptureFormatPreparationSelectsDirectAndConverterPaths() throws {
        XCTAssertEqual(
            try CaptureFormatAdapter.prepare(source: CaptureFormatAdapter.canonicalFormat),
            .directCanonical
        )

        var mono = CaptureFormatAdapter.canonicalFormat
        mono.mBytesPerPacket = UInt32(MemoryLayout<Float>.size)
        mono.mBytesPerFrame = UInt32(MemoryLayout<Float>.size)
        mono.mChannelsPerFrame = 1
        XCTAssertEqual(
            try CaptureFormatAdapter.prepare(source: mono),
            .audioConverter(ChannelMapper.StereoMap(leftSourceChannel: 0, rightSourceChannel: 0))
        )
    }

    func testChannelMapperRejectsUnsupportedLayout() throws {
        XCTAssertEqual(
            try ChannelMapper.preferredStereoMap(inputChannels: 6),
            ChannelMapper.StereoMap(leftSourceChannel: 0, rightSourceChannel: 1)
        )
        XCTAssertThrowsError(try ChannelMapper.preferredStereoMap(inputChannels: 9))
    }

    func testSharedOutputProfilePolicyAllowsSameProfileAndRejectsConflicts() {
        let sharedPanorama = OutputDeviceSessionProfilePolicy.resolveCommitProfile(
            existingSessionProfile: .panorama,
            selectedProfiles: [.panorama, .panorama],
            existingManualDelayMilliseconds: 250
        )
        XCTAssertEqual(sharedPanorama?.profile, .panorama)
        XCTAssertEqual(sharedPanorama?.manualDelayMilliseconds, 250)

        let conflictingSingleDevice = OutputDeviceSessionProfilePolicy.resolveCommitProfile(
            existingSessionProfile: .panorama,
            selectedProfiles: [.panorama, .wiredDefault],
            existingManualDelayMilliseconds: 250
        )
        XCTAssertNil(conflictingSingleDevice)

        let mismatchedExistingSession = OutputDeviceSessionProfilePolicy.resolveCommitProfile(
            existingSessionProfile: .wiredDefault,
            selectedProfiles: [.panorama],
            existingManualDelayMilliseconds: 250
        )
        XCTAssertNil(mismatchedExistingSession)

        let reusedForSingleDevice = OutputDeviceSessionProfilePolicy.resolveCommitProfile(
            existingSessionProfile: nil,
            selectedProfiles: [.wiredDefault],
            existingManualDelayMilliseconds: 250
        )
        XCTAssertEqual(reusedForSingleDevice?.profile, .wiredDefault)
        XCTAssertEqual(reusedForSingleDevice?.manualDelayMilliseconds, 0)

        XCTAssertTrue(
            OutputDeviceSessionProfilePolicy.isCompatible(.panorama, with: .panorama)
        )
        XCTAssertFalse(
            OutputDeviceSessionProfilePolicy.isCompatible(.wiredDefault, with: .panorama)
        )
    }

    func testBluetoothPrewarmPolicyFiltersToReadyBluetoothDevicesAndDetectsReconnects() {
        let btReady = OutputDeviceDescriptor(
            uid: "bt-1",
            name: "Speaker",
            readiness: .formatReady,
            nominalSampleRate: 44_100,
            channelCount: 2,
            transport: .bluetooth
        )
        let btUnavailable = OutputDeviceDescriptor(
            uid: "bt-2",
            name: "Offline Speaker",
            readiness: .unavailable,
            nominalSampleRate: 44_100,
            channelCount: 2,
            transport: .bluetooth
        )
        let wired = OutputDeviceDescriptor(
            uid: "BuiltInSpeakerDevice",
            name: "Mac Speaker",
            readiness: .formatReady,
            nominalSampleRate: 48_000,
            channelCount: 2,
            transport: .builtIn
        )
        let btBadRate = OutputDeviceDescriptor(
            uid: "bt-3",
            name: "Invalid",
            readiness: .formatReady,
            nominalSampleRate: 0,
            channelCount: 2,
            transport: .bluetooth
        )

        let targets = BluetoothPrewarmPolicy.targets(
            from: [btReady, btUnavailable, wired, btBadRate, btReady],
            serviceEpoch: 3
        )
        XCTAssertEqual(
            targets,
            [
                BluetoothPrewarmTarget(
                    uid: "bt-1",
                    sampleRate: 44_100,
                    channelCount: 2,
                    serviceEpoch: 3
                )
            ]
        )

        let newlyReady = BluetoothPrewarmPolicy.newlyReadyTargets(
            previous: ["bt-1": btUnavailable],
            current: ["bt-1": btReady, "BuiltInSpeakerDevice": wired],
            previousEpoch: 3,
            currentEpoch: 3
        )
        XCTAssertEqual(newlyReady.map(\.uid), ["bt-1"])

        let acrossRestart = BluetoothPrewarmPolicy.newlyReadyTargets(
            previous: ["bt-1": btUnavailable],
            current: ["bt-1": btReady],
            previousEpoch: 3,
            currentEpoch: 4
        )
        XCTAssertTrue(acrossRestart.isEmpty)
    }

    func testBluetoothOutputPrewarmerCoalescesCancelsAndStopsOnCooldownAndTTL() throws {
        final class FakeSession: BluetoothPrewarmSessionHandle, @unchecked Sendable {
            let lock = NSLock()
            let deviceID: AudioDeviceID
            var startCount = 0
            var stopCount = 0
            let onStart: (@Sendable () -> Void)?
            let shouldFailStart: Bool
            let blockStart: DispatchSemaphore?

            init(
                deviceID: AudioDeviceID,
                shouldFailStart: Bool = false,
                blockStart: DispatchSemaphore? = nil,
                onStart: (@Sendable () -> Void)? = nil
            ) {
                self.deviceID = deviceID
                self.shouldFailStart = shouldFailStart
                self.blockStart = blockStart
                self.onStart = onStart
            }

            func start(shouldCancel: () -> Bool) -> Bool {
                lock.lock()
                startCount += 1
                lock.unlock()
                onStart?()
                blockStart?.wait()
                if shouldFailStart || shouldCancel() {
                    return false
                }
                return true
            }

            func stop() {
                lock.lock()
                stopCount += 1
                lock.unlock()
            }

            var counts: (start: Int, stop: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (startCount, stopCount)
            }
        }

        final class SessionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [FakeSession] = []

            func append(_ session: FakeSession) {
                lock.lock()
                items.append(session)
                lock.unlock()
            }

            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return items.count
            }

            var first: FakeSession? {
                lock.lock()
                defer { lock.unlock() }
                return items.first
            }

            var last: FakeSession? {
                lock.lock()
                defer { lock.unlock() }
                return items.last
            }
        }

        let createdSessions = SessionBox()
        let startedExpectation = expectation(description: "session started")
        startedExpectation.expectedFulfillmentCount = 1

        let prewarmer = BluetoothOutputPrewarmer(
            resolveDeviceID: { uid in uid == "bt-1" ? 42 : (uid == "bt-2" ? 43 : nil) },
            sessionFactory: { deviceID, _ in
                let session = FakeSession(deviceID: deviceID) {
                    if deviceID == 42 { startedExpectation.fulfill() }
                }
                createdSessions.append(session)
                return session
            },
            closeCooldownSeconds: 0.12,
            maxSessionSeconds: 0.35
        )

        let target1 = BluetoothPrewarmTarget(
            uid: "bt-1",
            sampleRate: 44_100,
            channelCount: 2,
            serviceEpoch: 1
        )
        // Beginning twice keeps a single session; closing and quickly reopening cancels cooldown.
        prewarmer.beginSession(targets: [target1])
        prewarmer.beginSession(targets: [target1])
        wait(for: [startedExpectation], timeout: 2.0)
        prewarmer.endSession()
        Thread.sleep(forTimeInterval: 0.04)
        prewarmer.beginSession(targets: [target1])
        Thread.sleep(forTimeInterval: 0.14)

        XCTAssertEqual(createdSessions.count, 1)
        let first = try XCTUnwrap(createdSessions.first)
        XCTAssertEqual(first.counts.start, 1)
        XCTAssertEqual(first.counts.stop, 0)

        // Disconnecting removes and stops the slot immediately.
        prewarmer.retainOnly(uids: [])
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertGreaterThanOrEqual(first.counts.stop, 1)

        // TTL expires even if the session stays open.
        let ttlStarted = expectation(description: "ttl session started")
        let ttlPrewarmer = BluetoothOutputPrewarmer(
            resolveDeviceID: { _ in 99 },
            sessionFactory: { deviceID, _ in
                let session = FakeSession(deviceID: deviceID) { ttlStarted.fulfill() }
                createdSessions.append(session)
                return session
            },
            closeCooldownSeconds: 5.0,
            maxSessionSeconds: 0.12
        )
        ttlPrewarmer.beginSession(targets: [target1])
        wait(for: [ttlStarted], timeout: 2.0)
        Thread.sleep(forTimeInterval: 0.25)
        let ttlSession = try XCTUnwrap(createdSessions.last)
        XCTAssertGreaterThanOrEqual(ttlSession.counts.stop, 1)

        // Cancelling while start() is blocked cleans up as soon as start() returns.
        let gate = DispatchSemaphore(value: 0)
        let inFlightStarted = expectation(description: "in-flight start entered")
        let inFlightPrewarmer = BluetoothOutputPrewarmer(
            resolveDeviceID: { _ in 77 },
            sessionFactory: { deviceID, _ in
                let session = FakeSession(deviceID: deviceID, blockStart: gate) {
                    inFlightStarted.fulfill()
                }
                createdSessions.append(session)
                return session
            },
            closeCooldownSeconds: 5.0,
            maxSessionSeconds: 5.0
        )
        inFlightPrewarmer.beginSession(targets: [target1])
        wait(for: [inFlightStarted], timeout: 2.0)
        inFlightPrewarmer.stopAll()
        gate.signal()
        Thread.sleep(forTimeInterval: 0.1)
        let inFlightSession = try XCTUnwrap(createdSessions.last)
        XCTAssertGreaterThanOrEqual(inFlightSession.counts.stop, 1)
    }
}
