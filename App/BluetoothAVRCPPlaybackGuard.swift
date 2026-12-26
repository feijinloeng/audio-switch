import Foundation
import MediaPlayer
import notify
import OSLog

struct BluetoothAVRCPGuardMetadata: Equatable, Sendable {
    let title: String
    let subtitle: String
}

enum BluetoothPlaybackSource: Equatable, Sendable {
    case none
    case managedCapture(AudioSignalActivitySnapshot)
    case nativeDefaultOutput

    var isActive: Bool {
        if case .none = self { return false }
        return true
    }

    func isAudible(within window: TimeInterval, now: UInt64) -> Bool {
        switch self {
        case .none:
            return false
        case let .managedCapture(capture):
            return capture.wasAudible(within: window, now: now)
        case .nativeDefaultOutput:
            return true
        }
    }

    func isAudible(after referenceHostTicks: UInt64) -> Bool {
        switch self {
        case .none:
            return false
        case let .managedCapture(capture):
            return capture.wasAudible(after: referenceHostTicks)
        case .nativeDefaultOutput:
            return true
        }
    }
}

struct BluetoothAVRCPGuardSnapshot: Equatable, Sendable {
    static let empty = BluetoothAVRCPGuardSnapshot(
        source: .none,
        hasCompetingAudioApp: false,
        metadata: BluetoothAVRCPGuardMetadata(title: "音频切换", subtitle: "")
    )

    let source: BluetoothPlaybackSource
    let hasCompetingAudioApp: Bool
    let metadata: BluetoothAVRCPGuardMetadata
}

@MainActor
protocol BluetoothAVRCPNowPlayingClient: AnyObject {
    func claimPlaying(metadata: BluetoothAVRCPGuardMetadata)
    func updateMetadata(_ metadata: BluetoothAVRCPGuardMetadata)
    func pulsePausedBeforeReclaim()
    func resign()
}

/// Public MediaPlayer adapter for keeping macOS `mediaremoted` (and therefore
/// `bluetoothd`'s AVRCP `RemoteMediaInfoMac`) in the `playing` state while a
/// Bluetooth-routed app is actively streaming audio alongside another app that
/// pauses on a different output device.
@MainActor
final class SystemBluetoothAVRCPNowPlayingClient: BluetoothAVRCPNowPlayingClient {
    private let infoCenter = MPNowPlayingInfoCenter.default()
    private let commandCenter = MPRemoteCommandCenter.shared()
    nonisolated(unsafe) private var playCommandTarget: Any?
    nonisolated(unsafe) private var delayedUnknownStateTask: Task<Void, Never>?

    deinit {
        delayedUnknownStateTask?.cancel()
        if let target = playCommandTarget {
            let center = MPRemoteCommandCenter.shared()
            MainActor.assumeIsolated {
                center.playCommand.removeTarget(target)
                center.playCommand.isEnabled = false
            }
        }
    }

    func claimPlaying(metadata: BluetoothAVRCPGuardMetadata) {
        delayedUnknownStateTask?.cancel()
        delayedUnknownStateTask = nil
        if playCommandTarget == nil {
            playCommandTarget = commandCenter.playCommand.addTarget { _ in .success }
        }
        commandCenter.playCommand.isEnabled = true
        infoCenter.nowPlayingInfo = makeNowPlayingInfo(metadata: metadata)
        infoCenter.playbackState = .playing
    }

    func updateMetadata(_ metadata: BluetoothAVRCPGuardMetadata) {
        guard playCommandTarget != nil else { return }
        infoCenter.nowPlayingInfo = makeNowPlayingInfo(metadata: metadata)
    }

    func pulsePausedBeforeReclaim() {
        delayedUnknownStateTask?.cancel()
        delayedUnknownStateTask = nil
        infoCenter.playbackState = .paused
    }

    func resign() {
        delayedUnknownStateTask?.cancel()
        delayedUnknownStateTask = nil
        // Drop `CanBeNowPlaying` BEFORE clearing `playbackState`. Otherwise
        // `mediaremoted` publishes `Unknown` (`stopped`) while we are still
        // the active Now Playing client, causing a spurious AVRCP `stopped`.
        if let target = playCommandTarget {
            commandCenter.playCommand.removeTarget(target)
            playCommandTarget = nil
        }
        commandCenter.playCommand.isEnabled = false
        infoCenter.nowPlayingInfo = nil
        delayedUnknownStateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled, self.playCommandTarget == nil else { return }
            self.infoCenter.playbackState = .unknown
        }
    }

    private func makeNowPlayingInfo(metadata: BluetoothAVRCPGuardMetadata) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: metadata.title,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if !metadata.subtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = metadata.subtitle
        }
        return info
    }
}

/// Prevents macOS `bluetoothd` from sending AVRCP `playback state 'paused'` to
/// a Bluetooth speaker when an unrelated app on another output pauses while a
/// Bluetooth-routed app is still streaming audio.
///
/// macOS maintains a single system-wide `ActiveNowPlayingClient` in
/// `mediaremoted`, and `bluetoothd` mirrors that client's playback state over
/// AVRCP to connected A2DP speakers. Smart/AVRCP-gated speakers mute their A2DP
/// audio output on AVRCP `paused` even while A2DP packets continue streaming.
///
/// Behavior:
/// - When only Bluetooth-routed app(s) are playing, the guard stays inactive so
///   Control Center and media keys stay directly attached to the music player.
/// - As soon as another audio app competes for Now Playing while a Bluetooth
///   route is actively capturing non-silent audio, the guard takes and holds
///   `ActiveNowPlayingClient` in `.playing` so pausing the other app emits zero
///   AVRCP `paused` notifications.
/// - Once all Bluetooth routes stop or capture digital silence for
///   `silenceReleaseInterval`, the guard resigns cleanly.
@MainActor
final class BluetoothAVRCPPlaybackGuard {
    struct Configuration: Sendable {
        let silenceReleaseInterval: TimeInterval
        let reclaimPulseDelay: Duration
        let reactiveConfirmDelay: Duration
        let reactiveAudioAfterNotificationMargin: TimeInterval
        let silenceMonitorInterval: Duration
        let reclaimCooldown: TimeInterval
        let selfNotificationWindow: TimeInterval
        let claimSettleWindow: TimeInterval

        static let production = Configuration(
            silenceReleaseInterval: 1.0,
            reclaimPulseDelay: .milliseconds(15),
            reactiveConfirmDelay: .milliseconds(80),
            reactiveAudioAfterNotificationMargin: 0.04,
            silenceMonitorInterval: .milliseconds(200),
            reclaimCooldown: 0.06,
            selfNotificationWindow: 0.5,
            claimSettleWindow: 0.05
        )
    }

    private static let logger = Logger(
        subsystem: "io.github.feijinloeng.audioswitch",
        category: "bluetooth-avrcp-guard"
    )
    private static let activePlayerPathNotification =
        "com.apple.MediaRemote.activePlayerPathDidChange"
    private static let isPlayingNotification =
        "com.apple.MediaRemote.nowPlayingApplicationIsPlayingDidChange"

    private let nowPlayingClient: any BluetoothAVRCPNowPlayingClient
    private let configuration: Configuration
    private let nowHostTicks: @Sendable () -> UInt64
    private let snapshotProvider: @MainActor () async -> BluetoothAVRCPGuardSnapshot

    private var isStarted = false
    private(set) var isHolding = false
    private(set) var isSystemActiveClient = false
    private var lastMetadata: BluetoothAVRCPGuardMetadata?

    private var expectedSelfPathEvents = 0
    private var expectedSelfPathDeadlineTicks: UInt64 = 0
    private var selfIsPlayingDeadlineTicks: UInt64 = 0
    private var lastClaimHostTicks: UInt64 = 0
    private var lastExternalNotificationTicks: UInt64 = 0

    nonisolated(unsafe) private var activePathNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    nonisolated(unsafe) private var isPlayingNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    private var activePathTask: Task<Void, Never>?
    private var reclaimTask: Task<Void, Never>?
    private var reclaimTaskID: UUID?
    private var reactiveConfirmTask: Task<Void, Never>?
    private var silenceMonitorTask: Task<Void, Never>?
    private var silenceMonitorTaskID: UUID?

    deinit {
        activePathTask?.cancel()
        reclaimTask?.cancel()
        reactiveConfirmTask?.cancel()
        silenceMonitorTask?.cancel()
        if activePathNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(activePathNotifyToken)
        }
        if isPlayingNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(isPlayingNotifyToken)
        }
    }

    init(
        nowPlayingClient: (any BluetoothAVRCPNowPlayingClient)? = nil,
        configuration: Configuration = .production,
        nowHostTicks: @escaping @Sendable () -> UInt64 = { AudioSignalActivityClock.nowHostTicks() },
        snapshotProvider: @escaping @MainActor () async -> BluetoothAVRCPGuardSnapshot
    ) {
        self.nowPlayingClient = nowPlayingClient ?? SystemBluetoothAVRCPNowPlayingClient()
        self.configuration = configuration
        self.nowHostTicks = nowHostTicks
        self.snapshotProvider = snapshotProvider
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        registerDarwinNotifications()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        unregisterDarwinNotifications()
        activePathTask?.cancel()
        activePathTask = nil
        reclaimTask?.cancel()
        reclaimTask = nil
        reclaimTaskID = nil
        reactiveConfirmTask?.cancel()
        reactiveConfirmTask = nil
        silenceMonitorTask?.cancel()
        silenceMonitorTask = nil
        silenceMonitorTaskID = nil
        resignIfHolding(reason: "engineStopped")
        expectedSelfPathEvents = 0
        expectedSelfPathDeadlineTicks = 0
        selfIsPlayingDeadlineTicks = 0
        lastClaimHostTicks = 0
        lastExternalNotificationTicks = 0
    }

    /// Reconciles guard state with the latest route and process inventory.
    func reconcile(with snapshot: BluetoothAVRCPGuardSnapshot) {
        guard isStarted else { return }
        let now = nowHostTicks()

        guard snapshot.source.isActive else {
            activePathTask?.cancel()
            activePathTask = nil
            reclaimTask?.cancel()
            reclaimTask = nil
            reclaimTaskID = nil
            reactiveConfirmTask?.cancel()
            reactiveConfirmTask = nil
            resignIfHolding(reason: "noBluetoothRoute")
            return
        }

        let isCaptureAudible = snapshot.source.isAudible(
            within: configuration.silenceReleaseInterval,
            now: now
        )

        if isHolding {
            if !isCaptureAudible {
                resignIfHolding(reason: "bluetoothCaptureSilent")
                return
            }
            if !isSystemActiveClient {
                reclaimOrClaim(metadata: snapshot.metadata, reason: "reconcileReclaim")
                return
            }
            if lastMetadata != snapshot.metadata {
                lastMetadata = snapshot.metadata
                nowPlayingClient.updateMetadata(snapshot.metadata)
            }
            ensureSilenceMonitorRunning()
            return
        }

        // Proactive mode: if another audio app is active alongside an audible
        // Bluetooth route, claim ActiveNowPlayingClient before that app pauses
        // so zero AVRCP `paused` notifications are ever emitted.
        if isCaptureAudible && snapshot.hasCompetingAudioApp {
            claimNow(metadata: snapshot.metadata, reason: "coexistingAudioApp")
        }
    }

    func handleActivePlayerPathDidChange() {
        guard isStarted else { return }
        let now = nowHostTicks()
        if consumeSelfPathNotificationIfExpected(now: now) {
            return
        }
        guard allowExternalNotification(now: now) else { return }

        // Another app became ActiveNowPlayingClient.
        let wasActive = isSystemActiveClient
        isSystemActiveClient = false

        activePathTask?.cancel()
        activePathTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.isStarted else { return }
            let snapshot = await self.snapshotProvider()
            guard !Task.isCancelled, self.isStarted else { return }
            let checkNow = self.nowHostTicks()
            guard snapshot.source.isActive,
                  snapshot.source.isAudible(
                      within: self.configuration.silenceReleaseInterval,
                      now: checkNow
                  ) else {
                if self.isHolding {
                    self.resignIfHolding(reason: "externalTakeoverWhileBluetoothSilent")
                }
                return
            }
            self.reclaimOrClaim(
                metadata: snapshot.metadata,
                reason: wasActive ? "externalTakeover" : "anotherPlayerActivated"
            )
        }
    }

    func handleIsPlayingDidChange() {
        guard isStarted else { return }
        let notificationTicks = nowHostTicks()
        if selfIsPlayingDeadlineTicks > 0,
           !Self.hasReachedDeadline(now: notificationTicks, deadline: selfIsPlayingDeadlineTicks) {
            return
        }
        // If we are already holding ActiveNowPlayingClient, this transition
        // cannot be a Bluetooth-silencing pause of our client.
        if isHolding && isSystemActiveClient {
            return
        }
        guard allowExternalNotification(now: notificationTicks) else { return }

        reactiveConfirmTask?.cancel()
        reactiveConfirmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.configuration.reactiveConfirmDelay > .zero {
                try? await Task.sleep(for: self.configuration.reactiveConfirmDelay)
            }
            guard !Task.isCancelled, self.isStarted else { return }
            if self.isHolding && self.isSystemActiveClient {
                return
            }
            let snapshot = await self.snapshotProvider()
            guard !Task.isCancelled, self.isStarted else { return }
            if self.isHolding && self.isSystemActiveClient {
                return
            }
            let requiredTicks = notificationTicks
                &+ AudioSignalActivityClock.ticks(
                    forSeconds: self.configuration.reactiveAudioAfterNotificationMargin
                )
            guard snapshot.source.isActive,
                  snapshot.source.isAudible(after: requiredTicks) else {
                return
            }
            self.reclaimOrClaim(
                metadata: snapshot.metadata,
                reason: "reactivePauseProtection"
            )
        }
    }

    private func reclaimOrClaim(
        metadata: BluetoothAVRCPGuardMetadata,
        reason: String
    ) {
        if !isHolding {
            claimNow(metadata: metadata, reason: reason)
            return
        }
        // Invariant: only pulse `.paused` when another app currently owns
        // `ActiveNowPlayingClient` (`!isSystemActiveClient`), so `mediaremoted`
        // never emits an AVRCP `paused` notification for our pulse.
        guard !isSystemActiveClient else {
            if lastMetadata != metadata {
                lastMetadata = metadata
                nowPlayingClient.updateMetadata(metadata)
            }
            return
        }
        guard reclaimTaskID == nil else { return }

        let now = nowHostTicks()
        let sinceLastClaim = AudioSignalActivityClock.elapsedSeconds(
            from: lastClaimHostTicks,
            to: now
        )
        let cooldownRemaining = max(0, configuration.reclaimCooldown - sinceLastClaim)

        let taskID = UUID()
        reclaimTaskID = taskID
        reclaimTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.reclaimTaskID == taskID {
                    self.reclaimTask = nil
                    self.reclaimTaskID = nil
                }
            }
            if cooldownRemaining > 0 {
                try? await Task.sleep(for: .seconds(cooldownRemaining))
                guard !Task.isCancelled, self.isStarted, self.isHolding, !self.isSystemActiveClient else {
                    return
                }
            }
            self.nowPlayingClient.pulsePausedBeforeReclaim()
            if self.configuration.reclaimPulseDelay > .zero {
                try? await Task.sleep(for: self.configuration.reclaimPulseDelay)
            }
            guard !Task.isCancelled, self.isStarted, self.isHolding, !self.isSystemActiveClient else { return }
            let fresh = await self.snapshotProvider()
            guard !Task.isCancelled, self.isStarted, self.isHolding, !self.isSystemActiveClient else { return }
            let checkNow = self.nowHostTicks()
            guard fresh.source.isActive,
                  fresh.source.isAudible(
                      within: self.configuration.silenceReleaseInterval,
                      now: checkNow
                  ) else {
                self.resignIfHolding(reason: "bluetoothSilentBeforeReclaim")
                return
            }
            self.claimNow(metadata: fresh.metadata, reason: "\(reason)-reclaim")
        }
    }

    private func claimNow(
        metadata: BluetoothAVRCPGuardMetadata,
        reason: String
    ) {
        let now = nowHostTicks()
        let selfWindowTicks = AudioSignalActivityClock.ticks(
            forSeconds: configuration.selfNotificationWindow
        )
        if !isSystemActiveClient {
            expectedSelfPathEvents = min(expectedSelfPathEvents + 1, 2)
            expectedSelfPathDeadlineTicks = now &+ selfWindowTicks
        }
        selfIsPlayingDeadlineTicks = now &+ selfWindowTicks
        lastClaimHostTicks = now
        isHolding = true
        isSystemActiveClient = true
        lastMetadata = metadata
        nowPlayingClient.claimPlaying(metadata: metadata)
        ensureSilenceMonitorRunning()
        Self.logger.notice(
            "AVRCP playback guard claimed reason=\(reason, privacy: .public) title=\(metadata.title, privacy: .private)"
        )
    }

    private func resignIfHolding(reason: String) {
        activePathTask?.cancel()
        activePathTask = nil
        reclaimTask?.cancel()
        reclaimTask = nil
        reclaimTaskID = nil
        reactiveConfirmTask?.cancel()
        reactiveConfirmTask = nil
        silenceMonitorTask?.cancel()
        silenceMonitorTask = nil
        silenceMonitorTaskID = nil
        guard isHolding else { return }

        let now = nowHostTicks()
        let selfWindowTicks = AudioSignalActivityClock.ticks(
            forSeconds: configuration.selfNotificationWindow
        )
        if isSystemActiveClient {
            expectedSelfPathEvents = min(expectedSelfPathEvents + 1, 2)
            expectedSelfPathDeadlineTicks = now &+ selfWindowTicks
        }
        selfIsPlayingDeadlineTicks = now &+ selfWindowTicks
        isHolding = false
        isSystemActiveClient = false
        lastMetadata = nil
        nowPlayingClient.resign()
        Self.logger.notice(
            "AVRCP playback guard resigned reason=\(reason, privacy: .public)"
        )
    }

    private func ensureSilenceMonitorRunning() {
        guard silenceMonitorTaskID == nil else { return }
        let taskID = UUID()
        silenceMonitorTaskID = taskID
        silenceMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.silenceMonitorTaskID == taskID {
                    self.silenceMonitorTask = nil
                    self.silenceMonitorTaskID = nil
                }
            }
            while !Task.isCancelled && self.isStarted && self.isHolding {
                do {
                    try await Task.sleep(for: self.configuration.silenceMonitorInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isStarted, self.isHolding else { return }
                let snapshot = await self.snapshotProvider()
                guard !Task.isCancelled, self.isStarted, self.isHolding else { return }
                self.reconcile(with: snapshot)
            }
        }
    }

    private static func hasReachedDeadline(now: UInt64, deadline: UInt64) -> Bool {
        Int64(bitPattern: now &- deadline) >= 0
    }

    private func allowExternalNotification(now: UInt64) -> Bool {
        if lastExternalNotificationTicks > 0,
           AudioSignalActivityClock.elapsedSeconds(
               from: lastExternalNotificationTicks,
               to: now
           ) < 0.05 {
            return false
        }
        lastExternalNotificationTicks = now
        return true
    }

    private func consumeSelfPathNotificationIfExpected(now: UInt64) -> Bool {
        if lastClaimHostTicks > 0,
           AudioSignalActivityClock.elapsedSeconds(from: lastClaimHostTicks, to: now)
               < configuration.claimSettleWindow {
            if expectedSelfPathEvents > 0 {
                expectedSelfPathEvents -= 1
                if expectedSelfPathEvents == 0 {
                    expectedSelfPathDeadlineTicks = 0
                }
            }
            return true
        }
        guard expectedSelfPathEvents > 0 else { return false }
        if !Self.hasReachedDeadline(now: now, deadline: expectedSelfPathDeadlineTicks) {
            expectedSelfPathEvents -= 1
            if expectedSelfPathEvents == 0 {
                expectedSelfPathDeadlineTicks = 0
            }
            return true
        }
        expectedSelfPathEvents = 0
        expectedSelfPathDeadlineTicks = 0
        return false
    }

    private func registerDarwinNotifications() {
        unregisterDarwinNotifications()

        var pathToken: Int32 = NOTIFY_TOKEN_INVALID
        let pathStatus = notify_register_dispatch(
            Self.activePlayerPathNotification,
            &pathToken,
            .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleActivePlayerPathDidChange()
            }
        }
        if pathStatus == NOTIFY_STATUS_OK {
            activePathNotifyToken = pathToken
        } else {
            Self.logger.warning("Failed to register activePlayerPath notification status=\(pathStatus, privacy: .public)")
        }

        var playingToken: Int32 = NOTIFY_TOKEN_INVALID
        let playingStatus = notify_register_dispatch(
            Self.isPlayingNotification,
            &playingToken,
            .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleIsPlayingDidChange()
            }
        }
        if playingStatus == NOTIFY_STATUS_OK {
            isPlayingNotifyToken = playingToken
        } else {
            Self.logger.warning("Failed to register isPlaying notification status=\(playingStatus, privacy: .public)")
        }
    }

    private func unregisterDarwinNotifications() {
        if activePathNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(activePathNotifyToken)
            activePathNotifyToken = NOTIFY_TOKEN_INVALID
        }
        if isPlayingNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(isPlayingNotifyToken)
            isPlayingNotifyToken = NOTIFY_TOKEN_INVALID
        }
    }
}
