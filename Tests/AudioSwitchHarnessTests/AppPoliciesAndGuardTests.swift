import XCTest
@testable import AudioSwitchHarness

@MainActor
private final class MockBluetoothAVRCPNowPlayingClient: BluetoothAVRCPNowPlayingClient {
    enum Event: Equatable {
        case claim(BluetoothAVRCPGuardMetadata)
        case update(BluetoothAVRCPGuardMetadata)
        case pulsePaused
        case resign
    }

    var events: [Event] = []

    func claimPlaying(metadata: BluetoothAVRCPGuardMetadata) {
        events.append(.claim(metadata))
    }

    func updateMetadata(_ metadata: BluetoothAVRCPGuardMetadata) {
        events.append(.update(metadata))
    }

    func pulsePausedBeforeReclaim() {
        events.append(.pulsePaused)
    }

    func resign() {
        events.append(.resign)
    }
}

final class AppPoliciesAndGuardTests: XCTestCase {
    func testAudioAppEligibilityFiltersNilXcodeAndSelf() {
        XCTAssertFalse(AudioAppEligibility.isRoutable(bundleID: nil))
        XCTAssertFalse(AudioAppEligibility.isRoutable(bundleID: "com.apple.dt.Xcode"))
        XCTAssertFalse(AudioAppEligibility.isRoutable(bundleID: "io.github.feijinloeng.audioswitch"))
        XCTAssertTrue(AudioAppEligibility.isRoutable(bundleID: "com.apple.Music"))
    }

    func testInternalCoreAudioDevicePolicyFiltersDefaultAggregate() {
        XCTAssertFalse(InternalCoreAudioDevicePolicy.isSelectableOutput(uid: "CADefaultDeviceAggregate-123"))
        XCTAssertTrue(InternalCoreAudioDevicePolicy.isSelectableOutput(uid: "BuiltInSpeakerDevice"))
    }

    func testRouteBindingControlsClampAndReplaceNonFiniteGain() {
        XCTAssertEqual(RouteBindingControls(gain: 1.5, muted: false).gain, 1.0)
        XCTAssertEqual(RouteBindingControls(gain: -0.2, muted: true).gain, 0.0)
        XCTAssertEqual(RouteBindingControls(gain: .nan, muted: false).gain, 1.0)
        XCTAssertEqual(RouteBindingControls(gain: .infinity, muted: false).gain, 1.0)
    }

    func testAudioSignalActivityMeterDetectsThresholdAndIgnoresNonFinite() {
        let meter = AudioSignalActivityMeter(audibleThreshold: 0.01)
        var samples = [Float](repeating: 0, count: 16 * 2)
        samples[0] = .nan
        samples[1] = .infinity
        samples[2 * 2] = 0.5 // frame 2 must be detected (stride = 1)
        samples.withUnsafeBufferPointer { buffer in
            meter.recordStereoInterleaved(buffer.baseAddress!, frameCount: 16, hostTicks: 100)
        }
        XCTAssertEqual(meter.snapshot().latestPeak, 0.5)
        XCTAssertEqual(meter.snapshot().lastAudibleHostTicks, 100)

        samples[2 * 2] = 0
        samples[8 * 2] = -0.25
        samples.withUnsafeBufferPointer { buffer in
            meter.recordStereoInterleaved(buffer.baseAddress!, frameCount: 16, hostTicks: 250)
        }
        XCTAssertEqual(meter.snapshot().latestPeak, 0.25)
        XCTAssertEqual(meter.snapshot().lastAudibleHostTicks, 250)
    }

    func testVolumeSliderClampedFiniteUnitAndMeterGuards() {
        XCTAssertEqual(VolumeSlider.clampedFiniteUnit(.nan, fallback: 0.25), 0.25)
        XCTAssertEqual(VolumeSlider.clampedFiniteUnit(.infinity, fallback: 0), 0)
        XCTAssertEqual(VolumeSlider.clampedFiniteUnit(-0.5), 0)
        XCTAssertEqual(VolumeSlider.clampedFiniteUnit(1.5), 1)
        XCTAssertEqual(VolumeSlider.clampedFiniteUnit(0.4), 0.4)
        XCTAssertEqual(AudioSignalActivityClock.ticks(forSeconds: .infinity), 0)
        XCTAssertEqual(AudioSignalActivityClock.ticks(forSeconds: .nan), 0)
        XCTAssertEqual(AudioSignalActivityClock.ticks(forSeconds: -1), 0)
        let fallbackMeter = AudioSignalActivityMeter(audibleThreshold: .nan)
        let quietSamples: [Float] = [0.001, 0.001]
        quietSamples.withUnsafeBufferPointer { buffer in
            fallbackMeter.recordStereoInterleaved(buffer.baseAddress!, frameCount: 1, hostTicks: 42)
        }
        XCTAssertEqual(fallbackMeter.snapshot().lastAudibleHostTicks, 42)
    }

    func testDeviceOrderingPinsBuiltInFirstAndHandlesDuplicates() {
        let externalA = AudioDevice(id: 1, uid: "usb-a", name: "USB A", transport: .usb)
        let builtIn = AudioDevice(id: 2, uid: "builtin", name: "MacBook Pro扬声器", transport: .builtIn)
        let externalB = AudioDevice(id: 3, uid: "bt-b", name: "AirPods Pro", transport: .bluetooth)
        let duplicateA = AudioDevice(id: 4, uid: "usb-a", name: "USB A Dup", transport: .usb)
        let spoofedNameBT = AudioDevice(id: 5, uid: "bt-mac-speaker", name: "Mac Speaker BT", transport: .bluetooth)
        XCTAssertFalse(spoofedNameBT.isBuiltInOutput)

        var order = OutputDeviceConnectionOrder()
        let first = order.ordered([externalA, builtIn, externalB, duplicateA])
        XCTAssertEqual(first.map(\.uid), ["builtin", "usb-a", "bt-b"])

        let second = order.ordered([externalB, builtIn, externalA])
        XCTAssertEqual(second.map(\.uid), ["builtin", "usb-a", "bt-b"])

        XCTAssertEqual(
            DevicePickerPresentation.ordered([externalB, externalA, builtIn]).map(\.uid),
            ["builtin", "bt-b", "usb-a"]
        )
        XCTAssertEqual(DevicePickerPresentation.iconName(for: builtIn), "laptopcomputer")
        XCTAssertEqual(DevicePickerPresentation.iconName(for: externalB), "headphones")
        XCTAssertEqual(DevicePickerPresentation.iconName(for: externalA), "hifispeaker.fill")

        let macCandidate = PanoramaEndpointCandidate(
            id: .macDevice(uid: "BuiltInSpeakerDevice"),
            name: "MacBook Pro扬声器",
            transport: .wired,
            availability: .available
        )
        let spoofedBTCandidate = PanoramaEndpointCandidate(
            id: .macDevice(uid: "bt-builtin-spoof"),
            name: "Speaker",
            transport: .bluetooth,
            availability: .available
        )
        XCTAssertEqual(DevicePickerPresentation.iconName(for: macCandidate), "laptopcomputer")
        XCTAssertEqual(DevicePickerPresentation.iconName(for: spoofedBTCandidate), "hifispeaker.fill")
    }

    @MainActor
    func testBluetoothAVRCPGuardClaimsUpdatesAndResigns() {
        let mock = MockBluetoothAVRCPNowPlayingClient()
        let guardController = BluetoothAVRCPPlaybackGuard(
            nowPlayingClient: mock,
            configuration: .production,
            nowHostTicks: { 1_000 },
            snapshotProvider: { .empty }
        )
        guardController.start()
        defer { guardController.stop() }

        let firstMetadata = BluetoothAVRCPGuardMetadata(title: "Music", subtitle: "Artist A")
        guardController.reconcile(
            with: BluetoothAVRCPGuardSnapshot(
                source: .nativeDefaultOutput,
                hasCompetingAudioApp: true,
                metadata: firstMetadata
            )
        )
        XCTAssertTrue(guardController.isHolding)
        XCTAssertEqual(mock.events, [.claim(firstMetadata)])

        let secondMetadata = BluetoothAVRCPGuardMetadata(title: "Music", subtitle: "Artist B")
        guardController.reconcile(
            with: BluetoothAVRCPGuardSnapshot(
                source: .nativeDefaultOutput,
                hasCompetingAudioApp: true,
                metadata: secondMetadata
            )
        )
        XCTAssertEqual(mock.events, [.claim(firstMetadata), .update(secondMetadata)])

        guardController.reconcile(with: .empty)
        XCTAssertFalse(guardController.isHolding)
        XCTAssertEqual(
            mock.events,
            [.claim(firstMetadata), .update(secondMetadata), .resign]
        )
    }
}
