import AppKit
import AudioToolbox
import Darwin
import Foundation
import Observation
import OSLog

private actor TopologyPHALSnapshotReader {
    private let hal: SystemCoreAudioHAL

    init(hal: SystemCoreAudioHAL) {
        self.hal = hal
    }

    func read() -> (HALOutputSnapshot, HALProcessSnapshot, [String: (volume: Float, isMuted: Bool)]) {
        let outputs = hal.outputSnapshot()
        let processes = hal.processSnapshot()
        var controls: [String: (volume: Float, isMuted: Bool)] = [:]
        controls.reserveCapacity(outputs.deviceIDsByUID.count)
        for (uid, deviceID) in outputs.deviceIDsByUID {
            controls[uid] = (
                volume: deviceID.readOutputVolumeScalar(),
                isMuted: deviceID.readMuteState()
            )
        }
        return (outputs, processes, controls)
    }
}

enum AudioAppPresentationHost {
    private static let webKitAuxiliaryBundleIDs: Set<String> = [
        "com.apple.WebKit.GPU",
        "com.apple.WebKit.Networking",
        "com.apple.WebKit.WebContent"
    ]

    static func isWebKitAuxiliary(bundleID: String?) -> Bool {
        bundleID.map(webKitAuxiliaryBundleIDs.contains) == true
    }

    static func matchingHostName(
        for auxiliaryName: String?,
        candidateNames: [String]
    ) -> String? {
        guard let auxiliaryName, !auxiliaryName.isEmpty else { return nil }
        return candidateNames
            .filter { candidate in
                guard !candidate.isEmpty, auxiliaryName.hasPrefix(candidate) else { return false }
                if auxiliaryName.count == candidate.count { return true }
                let boundary = auxiliaryName[auxiliaryName.index(auxiliaryName.startIndex, offsetBy: candidate.count)]
                return boundary.isWhitespace || boundary == "(" || boundary == "-" || boundary == "·"
            }
            .max(by: { $0.count < $1.count })
    }

    static func bundleID(forAudioOwnerBundleID bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        if bundleID.hasPrefix("org.mozilla.firefoxdeveloperedition.") {
            return "org.mozilla.firefoxdeveloperedition"
        }
        if bundleID.hasPrefix("org.mozilla.firefox.") {
            return "org.mozilla.firefox"
        }
        let lowercased = bundleID.lowercased()
        if let helperRange = lowercased.range(of: ".helper.", options: .backwards) {
            return String(bundleID[..<helperRange.lowerBound])
        }
        if lowercased.hasSuffix(".helper") {
            let endIndex = bundleID.index(bundleID.endIndex, offsetBy: -".helper".count)
            return endIndex > bundleID.startIndex ? String(bundleID[..<endIndex]) : nil
        }
        return nil
    }
}

/// The sole UI-facing audio controller. It translates public AppKit and HAL
/// facts into stable route identities, while all Process Tap/AUHAL lifecycle
/// work stays in the topology-P backend actor.
@Observable
@MainActor
final class TopologyPAudioEngine {
    private static let panoramaLogger = Logger(
        subsystem: "io.github.feijinloeng.audioswitch",
        category: "panorama"
    )
    private static let routeLogger = Logger(
        subsystem: "io.github.feijinloeng.audioswitch",
        category: "route"
    )

    let permission: AudioPermissionManager
    let settingsManager: SettingsManager
    private let panoramaGroupStore: PanoramaGroupConfigurationStore

    private let hal: SystemCoreAudioHAL
    private let halSnapshotReader: TopologyPHALSnapshotReader
    private let processCatalog = CoreAudioProcessCatalog()
    private let ownerResolver = ProcessOwnerResolver()
    private let backend: TopologyPBackend
    private let routeBackend: DecoupledClockBridgedBackend
    private let panoramaComposer: PanoramaMacTopologyComposer
    private let transactions: AudioRouteTransactionExecutor
    private let coordinator: RouteCoordinator

    private var groupsByIdentity: [AppIdentity: [AudioProcessGroup]] = [:]
    private var appsByPID: [pid_t: AudioApp] = [:]
    private var descriptorsByUID: [String: OutputDeviceDescriptor] = [:]
    private var outputControlsByUID: [String: OutputControlState] = [:]
    private var previousOutputSnapshotByUID: [String: OutputDeviceDescriptor]?
    private var previousOutputSnapshotEpoch: UInt64?
    private var outputDeviceConnectionOrder = OutputDeviceConnectionOrder()
    private var routeRequestTokens: [AppIdentity: UUID] = [:]
    /// The last process-object generation committed to every managed route.
    /// A process list change can replace one app's opaque Core Audio handle
    /// without affecting another app, so reconciliation stays per identity.
    private var managedGroupsByIdentity: [AppIdentity: [AudioProcessGroup]] = [:]
    private var panoramaRoutesByIdentity: [AppIdentity: PanoramaMacRouteResources] = [:]
    private var panoramaDelayPreviewTasks: [PanoramaEndpointID: Task<Void, Never>] = [:]
    private var recoveringPanoramaIdentities = Set<AppIdentity>()
    /// A transient Core Audio disconnect must never overwrite the
    /// user's panorama choice. While a safe local fallback is active, retain
    /// that choice and resume panorama as soon as the selected topology returns.
    private var panoramaFallbackIdentities = Set<AppIdentity>()
    private var panoramaFailureDeadlines: [AppIdentity: ContinuousClock.Instant] = [:]
    private let panoramaFailureGracePeriod: Duration = .seconds(5)
    private struct EndpointIsolationKey: Hashable {
        let identity: AppIdentity
        let deviceUID: String
    }

    private var isolatingPanoramaEndpoints = Set<EndpointIsolationKey>()
    private var pendingRemovalBindingTokens = Set<UUID>()
    private var reconcilingManagedIdentities = Set<AppIdentity>()
    private var recoveringDisconnectedManagedIdentities = Set<AppIdentity>()
    private let bluetoothOutputPrewarmer: BluetoothOutputPrewarmer
    private var isPopoverOpen = false
    private var bluetoothAVRCPGuard: BluetoothAVRCPPlaybackGuard?
    private var bluetoothGuardReconcileTask: Task<Void, Never>?
    private var stopTeardownTask: Task<Void, Never>?
    private var presentationByPID: [pid_t: AppPresentation] = [:]
#if DEBUG
    private static let routeDiagnosticsLogger = Logger(
        subsystem: "io.github.feijinloeng.audioswitch",
        category: "route-diagnostics"
    )
    private var routeDiagnosticsTasks: [AppIdentity: Task<Void, Never>] = [:]
#endif
    private var refreshTask: Task<Void, Never>?
    private var processPollingTask: Task<Void, Never>?
    private var isStarted = false
    private var halRefreshGeneration: UInt64 = 0

    private struct AppPresentation {
        let bundleID: String?
        let name: String
        let icon: NSImage
    }

    private struct OutputControlState {
        let volume: Float
        let isMuted: Bool
    }

    var displayableApps: [DisplayableApp] = []
    var outputDevices: [AudioDevice] = []
    /// Changes whenever Core Audio reports that an output device's volume or
    /// mute state may have changed. Rows use this to re-read the physical
    /// device state rather than maintaining an application-local copy.
    private(set) var outputStateRevision: UInt64 = 0
    private(set) var defaultOutputDeviceUID: String = ""
    private(set) var panoramaGroupConfiguration: PanoramaGroupConfiguration
    private(set) var isPanoramaGroupConfigurationReadOnly = false
    private(set) var panoramaGroupPersistenceError: String?
    var onOutputDeviceDisconnected: ((String) -> Void)?

    init(
        permission: AudioPermissionManager,
        settingsManager: SettingsManager,
        hal: SystemCoreAudioHAL = SystemCoreAudioHAL()
    ) {
        self.permission = permission
        self.settingsManager = settingsManager
        self.hal = hal
        halSnapshotReader = TopologyPHALSnapshotReader(hal: hal)
        let panoramaGroupStore = PanoramaGroupConfigurationStore(
            storageURL: PanoramaGroupConfigurationStore.defaultStorageURL
        )
        self.panoramaGroupStore = panoramaGroupStore
        panoramaGroupConfiguration = PanoramaGroupConfiguration(members: [])
        let backend = TopologyPBackend(hal: hal)
        self.backend = backend
        let routeBackend = DecoupledClockBridgedBackend(
            capture: backend,
            output: backend,
            binding: backend
        )
        self.routeBackend = routeBackend
        panoramaComposer = PanoramaMacTopologyComposer(
            capture: backend,
            output: backend,
            binding: backend
        )
        transactions = AudioRouteTransactionExecutor(backend: routeBackend)
        coordinator = RouteCoordinator(initialHALEpoch: hal.serviceEpoch)
        bluetoothOutputPrewarmer = BluetoothOutputPrewarmer(hal: hal)
        panoramaGroupStore.onPersistenceErrorChanged = { [weak self] error in
            self?.panoramaGroupPersistenceError = error
        }
        bluetoothAVRCPGuard = BluetoothAVRCPPlaybackGuard { [weak self] in
            guard let self else { return .empty }
            return await self.makeBluetoothAVRCPGuardSnapshot()
        }
        settingsManager.onPerAppStoreLoaded = { [weak self] in
            self?.refresh()
        }
        panoramaGroupStore.onLoaded = { [weak self, panoramaGroupStore] in
            guard let self else { return }
            self.isPanoramaGroupConfigurationReadOnly = panoramaGroupStore.isReadOnly
            let sanitized = Self.sanitizedPanoramaConfiguration(
                panoramaGroupStore.configuration
            )
            if sanitized != panoramaGroupStore.configuration,
               !panoramaGroupStore.isReadOnly {
                panoramaGroupStore.save(sanitized)
            }
            self.panoramaGroupConfiguration = sanitized
            self.refresh()
        }
        refresh()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        if settingsManager.appSettings.enableBluetoothAVRCPGuard {
            bluetoothAVRCPGuard?.start()
        }
        hal.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handle(event)
            }
        }
        refresh()
        startProcessPolling()
    }

    func setBluetoothAVRCPGuardEnabled(_ enabled: Bool) {
        if enabled {
            guard isStarted else { return }
            bluetoothAVRCPGuard?.start()
            scheduleBluetoothAVRCPGuardReconcile()
        } else {
            bluetoothGuardReconcileTask?.cancel()
            bluetoothGuardReconcileTask = nil
            bluetoothAVRCPGuard?.stop()
        }
    }

    func setOutputDeviceDisconnectHandler(_ handler: ((String) -> Void)?) {
        onOutputDeviceDisconnected = handler
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        halRefreshGeneration &+= 1
        bluetoothGuardReconcileTask?.cancel()
        bluetoothGuardReconcileTask = nil
        bluetoothAVRCPGuard?.stop()
        refreshTask?.cancel()
        refreshTask = nil
        processPollingTask?.cancel()
        processPollingTask = nil
        for task in panoramaDelayPreviewTasks.values { task.cancel() }
        panoramaDelayPreviewTasks.removeAll()
#if DEBUG
        cancelAllRouteDiagnostics()
#endif
        hal.stopObserving()
        isPopoverOpen = false
        bluetoothOutputPrewarmer.stopAll()
        routeRequestTokens.removeAll()
        managedGroupsByIdentity.removeAll()
        recoveringPanoramaIdentities.removeAll()
        panoramaFallbackIdentities.removeAll()
        panoramaFailureDeadlines.removeAll()
        let panoramaRoutes = panoramaRoutesByIdentity
        panoramaRoutesByIdentity.removeAll()
        pendingRemovalBindingTokens.removeAll()
        reconcilingManagedIdentities.removeAll()
        recoveringDisconnectedManagedIdentities.removeAll()
        isolatingPanoramaEndpoints.removeAll()
        let priorTeardown = stopTeardownTask
        stopTeardownTask = Task { [transactions, panoramaComposer] in
            await priorTeardown?.value
            await transactions.invalidateAllForCoreAudioServiceRestart()
            for route in panoramaRoutes.values {
                await panoramaComposer.teardown(route)
            }
        }
    }

    func refresh() {
        halRefreshGeneration &+= 1
        let generation = halRefreshGeneration
        Task { [weak self, halSnapshotReader] in
            let (outputSnapshot, processSnapshot, controls) = await halSnapshotReader.read()
            guard let self, self.halRefreshGeneration == generation else { return }
            self.applySnapshot(outputSnapshot, processSnapshot: processSnapshot, controls: controls)
        }
    }

    private func refreshNow() async {
        halRefreshGeneration &+= 1
        let generation = halRefreshGeneration
        let (outputSnapshot, processSnapshot, controls) = await halSnapshotReader.read()
        guard halRefreshGeneration == generation else { return }
        applySnapshot(outputSnapshot, processSnapshot: processSnapshot, controls: controls)
    }

    private func applySnapshot(
        _ outputSnapshot: HALOutputSnapshot,
        processSnapshot: HALProcessSnapshot,
        controls: [String: (volume: Float, isMuted: Bool)]
    ) {
        refreshOutputs(snapshot: outputSnapshot, controls: controls)
        guard processSnapshot.isAvailable else { return }
        refreshProcesses(snapshot: processSnapshot)
        guard isStarted else { return }
        reconcileDisconnectedManagedRoutes()
        reconcilePanoramaEndpointIsolation()
        reconcilePanoramaFailureRecovery()
        scheduleBluetoothAVRCPGuardReconcile()
    }

    func setOutputVolume(for app: AudioApp, to volume: Float) -> Bool {
        guard !isPanoramaGroupActive(for: app) else { return false }
        guard let device = outputVolumeDevice(for: app) else { return false }
        guard device.id.setOutputVolumeScalar(volume) else { return false }
        refreshOutputControls(for: device)
        return true
    }

    func getOutputVolume(for app: AudioApp) -> Float {
        guard !isPanoramaGroupActive(for: app) else { return 1 }
        guard let device = outputVolumeDevice(for: app) else { return 1 }
        return outputControlsByUID[device.uid]?.volume ?? 1
    }

    /// The mute switch belonging to the selected physical output device.
    /// This is deliberately separate from the per-binding render mute used
    /// during panorama endpoint transitions; ordinary playback mirrors macOS.
    func getOutputMute(for app: AudioApp) -> Bool {
        guard !isPanoramaGroupActive(for: app),
              let device = outputVolumeDevice(for: app) else { return false }
        return outputControlsByUID[device.uid]?.isMuted ?? false
    }

    @discardableResult
    func setOutputMute(for app: AudioApp, to muted: Bool) -> Bool {
        guard !isPanoramaGroupActive(for: app),
              let device = outputVolumeDevice(for: app) else { return false }
        guard device.id.setMuteState(muted) else { return false }
        refreshOutputControls(for: device)
        return true
    }

    func getPanoramaEndpointVolume(_ endpointID: PanoramaEndpointID) -> Float {
        switch endpointID {
        case let .macDevice(uid):
            return outputControlsByUID[uid]?.volume ?? 1
        }
    }

    @discardableResult
    func setPanoramaEndpointVolume(_ endpointID: PanoramaEndpointID, to volume: Float) -> Bool {
        guard volume.isFinite else { return false }
        let clampedVolume = min(max(volume, 0), 1)
        switch endpointID {
        case let .macDevice(uid):
            guard let device = outputDevices.first(where: { $0.uid == uid }) else { return false }
            guard device.id.setOutputVolumeScalar(clampedVolume) else { return false }
            refreshOutputControls(for: device)
            return true
        }
    }

    func getPanoramaEndpointMute(_ endpointID: PanoramaEndpointID) -> Bool {
        switch endpointID {
        case let .macDevice(uid):
            return outputControlsByUID[uid]?.isMuted ?? false
        }
    }

    @discardableResult
    func setPanoramaEndpointMute(_ endpointID: PanoramaEndpointID, to muted: Bool) -> Bool {
        switch endpointID {
        case let .macDevice(uid):
            guard let device = outputDevices.first(where: { $0.uid == uid }) else { return false }
            guard device.id.setMuteState(muted) else { return false }
            refreshOutputControls(for: device)
            return true
        }
    }

    func getDeviceForApp(_ pid: pid_t) -> String? {
        guard let app = appsByPID[pid], let identity = AppIdentity(bundleID: app.bundleID) else { return nil }
        guard case let .device(uid) = settingsManager.desiredRoute(for: identity) else { return nil }
        return uid
    }

    var panoramaEndpointCandidates: [PanoramaEndpointCandidate] {
        outputDevices.map { device in
            PanoramaEndpointCandidate(
                id: .macDevice(uid: device.uid),
                name: device.name,
                transport: Self.panoramaTransport(for: device),
                availability: .available
            )
        }
    }

    func isPanoramaGroupActive(for app: AudioApp) -> Bool {
        guard let identity = AppIdentity(bundleID: app.bundleID) else { return false }
        return panoramaRoutesByIdentity[identity] != nil
    }

    func routeAppToPanoramaGroup(_ app: AudioApp) async -> Bool {
        guard isStarted, let identity = AppIdentity(bundleID: app.bundleID) else { return false }
        let requestToken = UUID()
        routeRequestTokens[identity] = requestToken
        defer {
            if routeRequestTokens[identity] == requestToken {
                routeRequestTokens.removeValue(forKey: identity)
            }
        }
        panoramaFallbackIdentities.remove(identity)
        panoramaFailureDeadlines.removeValue(forKey: identity)
        await refreshNow()
        guard isStarted, routeRequestTokens[identity] == requestToken,
              let currentApp = appsByPID[app.id] else { return false }
        return await apply(
            desired: .panoramaGroup,
            for: currentApp,
            identity: identity,
            routeRequestToken: requestToken
        )
    }

    func stopPanoramaGroup(for app: AudioApp) async -> Bool {
        guard isStarted, let identity = AppIdentity(bundleID: app.bundleID) else { return false }
        let requestToken = UUID()
        routeRequestTokens[identity] = requestToken
        defer {
            if routeRequestTokens[identity] == requestToken {
                routeRequestTokens.removeValue(forKey: identity)
            }
        }
        panoramaFallbackIdentities.remove(identity)
        panoramaFailureDeadlines.removeValue(forKey: identity)
        await refreshNow()
        guard isStarted, routeRequestTokens[identity] == requestToken,
              let currentApp = appsByPID[app.id] else { return false }
        let fallbackRoute: DesiredRoute
        if let lastUID = settingsManager.lastSuccessfulSingleDeviceRoute(for: identity),
           descriptorsByUID[lastUID]?.readiness.isPreflightReady == true {
            fallbackRoute = .device(uid: lastUID)
        } else {
            fallbackRoute = .followSystemDefault
        }
        return await apply(
            desired: fallbackRoute,
            for: currentApp,
            identity: identity,
            routeRequestToken: requestToken
        )
    }

    func savePanoramaGroupConfiguration(_ configuration: PanoramaGroupConfiguration) {
        let sanitizedConfiguration = Self.sanitizedPanoramaConfiguration(configuration)
        for task in panoramaDelayPreviewTasks.values {
            task.cancel()
        }
        panoramaDelayPreviewTasks.removeAll()
        let changedMembership = panoramaGroupConfiguration.members.map(\.endpointID)
            != sanitizedConfiguration.members.map(\.endpointID)
        let changedTiming = hasChangedTiming(
            from: panoramaGroupConfiguration,
            to: sanitizedConfiguration
        )
        let previousConfiguration = panoramaGroupConfiguration
        panoramaGroupStore.save(sanitizedConfiguration)
        guard !panoramaGroupStore.isReadOnly else { return }
        panoramaGroupConfiguration = sanitizedConfiguration
        reconcilePanoramaFailureRecovery()
        publishPanoramaMemberControls()
        guard changedMembership || changedTiming else { return }
        if changedTiming, !changedMembership {
            publishActivePanoramaDelays(from: sanitizedConfiguration)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.applyPanoramaMembershipChanges(
                from: previousConfiguration,
                to: sanitizedConfiguration
            )
        }
    }

    func retryPanoramaGroupPersistence() {
        panoramaGroupStore.retryPersistence()
    }

    /// Applies an endpoint add/remove to active panorama routes without tearing
    /// down the whole route. A pure single local macDevice add or remove is
    /// hot-swapped with a fade (join starts silent then ramps in; remove fades
    /// out then isolates). Any other change falls back to a full rebuild.
    private func applyPanoramaMembershipChanges(
        from oldConfiguration: PanoramaGroupConfiguration,
        to newConfiguration: PanoramaGroupConfiguration
    ) async {
        let oldIDs = Set(oldConfiguration.members.map(\.endpointID))
        let newIDs = Set(newConfiguration.members.map(\.endpointID))
        let added = newIDs.subtracting(oldIDs)
        let removed = oldIDs.subtracting(newIDs)
        let identities = Array(panoramaRoutesByIdentity.keys)

        for identity in identities {
            guard isStarted,
                  routeRequestTokens[identity] == nil,
                  appsByPID.values.contains(where: {
                      AppIdentity(bundleID: $0.bundleID) == identity
                  }) else { continue }
            let requestToken = UUID()
            routeRequestTokens[identity] = requestToken
            defer {
                if routeRequestTokens[identity] == requestToken {
                    routeRequestTokens.removeValue(forKey: identity)
                }
            }

            if added.count == 1, removed.isEmpty,
               let addedID = added.first,
               case let .macDevice(uid) = addedID,
               let descriptor = descriptorsByUID[uid] {
                await applyPanoramaEndpointAdd(
                    uid: uid,
                    descriptor: descriptor,
                    delayMilliseconds: newConfiguration.member(for: addedID)?.manualDelayMilliseconds ?? 0,
                    identity: identity,
                    routeRequestToken: requestToken
                )
                continue
            }
            if removed.count == 1, added.isEmpty,
               let removedID = removed.first,
               case let .macDevice(uid) = removedID,
               newConfiguration.members.count >= 2,
               panoramaRoutesByIdentity[identity] != nil {
                await applyPanoramaEndpointRemove(
                    uid: uid,
                    identity: identity,
                    routeRequestToken: requestToken
                )
                continue
            }
            guard let app = appsByPID.values.first(where: {
                AppIdentity(bundleID: $0.bundleID) == identity
            }) else { continue }
            _ = await applyPanoramaGroup(
                for: app,
                identity: identity,
                routeRequestToken: requestToken
            )
        }
    }

    /// Hot-swaps one local output into a running panorama route and fades it in.
    private func applyPanoramaEndpointAdd(
        uid: String,
        descriptor: OutputDeviceDescriptor,
        delayMilliseconds: Int,
        identity: AppIdentity,
        routeRequestToken: UUID
    ) async {
        guard isCurrentRouteRequest(routeRequestToken, for: identity),
              let current = panoramaRoutesByIdentity[identity] else { return }
        do {
            let updated = try await panoramaComposer.addEndpoint(
                device: descriptor,
                delayMilliseconds: delayMilliseconds,
                to: current
            )
            guard isCurrentRouteRequest(routeRequestToken, for: identity),
                  isInstalledPanoramaRoute(current, for: identity) else {
                await retireStalePanoramaResources(updated, for: identity)
                return
            }
            // The joining render session starts at gain 0. Publishing full gain
            // ramps it in over the render core's ~140ms fade.
            let newBindings = updated.bindings
                .filter { updatedAssignment in
                    !current.bindings.contains(where: {
                        $0.binding.token == updatedAssignment.binding.token
                    })
                }
                .map(\.binding)
            for binding in newBindings {
                await backend.publish(controls: panoramaBindingControls(), to: binding)
            }
            guard isCurrentRouteRequest(routeRequestToken, for: identity),
                  isInstalledPanoramaRoute(current, for: identity) else {
                await retireStalePanoramaResources(updated, for: identity)
                return
            }
            panoramaRoutesByIdentity[identity] = updated
            bluetoothOutputPrewarmer.stop(uids: [uid])
            refreshPanoramaRouteDiagnostics(identity: identity)
            Self.panoramaLogger.notice(
                "panoramaTrace hot-swap added device=\(uid, privacy: .private) identity=\(identity.persistenceKey, privacy: .private)"
            )
        } catch {
            // Fail-safe: the old route is retained untouched.
            Self.panoramaLogger.error(
                "panoramaTrace hot-swap add failed device=\(uid, privacy: .private) error=\(String(describing: error), privacy: .private)"
            )
        }
    }

    /// Fades one local output out, then isolates it from the running route.
    private func applyPanoramaEndpointRemove(
        uid: String,
        identity: AppIdentity,
        routeRequestToken: UUID
    ) async {
        guard isCurrentRouteRequest(routeRequestToken, for: identity),
              let current = panoramaRoutesByIdentity[identity] else { return }
        let removedBindings = current.bindings
            .filter { $0.output.deviceUID == uid }
            .map(\.binding)
        guard !removedBindings.isEmpty else { return }
        let removedTokens = Set(removedBindings.map(\.token))
        pendingRemovalBindingTokens.formUnion(removedTokens)
        defer { pendingRemovalBindingTokens.subtract(removedTokens) }
        // Fade out first: publish muted so the render ramps gain to zero.
        for binding in removedBindings {
            await backend.publish(
                controls: RouteBindingControls(gain: 1, muted: true),
                to: binding
            )
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard isCurrentRouteRequest(routeRequestToken, for: identity),
              isInstalledPanoramaRoute(current, for: identity) else {
            if let installed = panoramaRoutesByIdentity[identity] {
                let installedBindingTokens = Set(installed.bindings.map(\.binding.token))
                for binding in removedBindings
                where installedBindingTokens.contains(binding.token) {
                    await backend.publish(controls: panoramaBindingControls(), to: binding)
                }
            }
            return
        }
        do {
            let updated = try await panoramaComposer.isolate(
                endpointUID: uid,
                from: current
            )
            guard isCurrentRouteRequest(routeRequestToken, for: identity),
                  isInstalledPanoramaRoute(current, for: identity) else {
                await retireStalePanoramaResources(updated, for: identity)
                return
            }
            panoramaRoutesByIdentity[identity] = updated
            refreshPanoramaRouteDiagnostics(identity: identity)
            scheduleBluetoothAVRCPGuardReconcile()
            Self.panoramaLogger.notice(
                "panoramaTrace hot-swap removed device=\(uid, privacy: .private) identity=\(identity.persistenceKey, privacy: .private)"
            )
        } catch {
            // Restore gain if isolate failed so the speaker stays audible.
            for binding in removedBindings {
                await backend.publish(controls: panoramaBindingControls(), to: binding)
            }
            Self.panoramaLogger.error(
                "panoramaTrace hot-swap remove failed device=\(uid, privacy: .private) error=\(String(describing: error), privacy: .private)"
            )
        }
    }

    private func isInstalledPanoramaRoute(
        _ route: PanoramaMacRouteResources,
        for identity: AppIdentity
    ) -> Bool {
        guard let installed = panoramaRoutesByIdentity[identity] else { return false }
        return Set(installed.outputs.map(\.token)) == Set(route.outputs.map(\.token))
            && Set(installed.captures.map(\.token)) == Set(route.captures.map(\.token))
            && Set(installed.bindings.map(\.binding.token)) == Set(route.bindings.map(\.binding.token))
    }

    /// A stale panorama operation may still own resources that are not part of
    /// the currently installed route. Retire only those orphans; resources
    /// already shared with the installed route must remain live.
    private func retireStalePanoramaResources(
        _ candidate: PanoramaMacRouteResources,
        for identity: AppIdentity
    ) async {
        guard let installed = panoramaRoutesByIdentity[identity] else {
            await panoramaComposer.teardown(candidate)
            return
        }
        let installedOutputTokens = Set(installed.outputs.map(\.token))
        let installedCaptureTokens = Set(installed.captures.map(\.token))
        let installedBindingTokens = Set(installed.bindings.map(\.binding.token))
        let orphaned = PanoramaMacRouteResources(
            outputs: candidate.outputs.filter {
                !installedOutputTokens.contains($0.token)
            },
            captures: candidate.captures.filter {
                !installedCaptureTokens.contains($0.token)
            },
            bindings: candidate.bindings.filter {
                !installedBindingTokens.contains($0.binding.token)
            }
        )
        guard !orphaned.outputs.isEmpty
                || !orphaned.captures.isEmpty
                || !orphaned.bindings.isEmpty else {
            return
        }

        let sharedCaptureTokens = Set(candidate.captures.map(\.token))
            .intersection(installedCaptureTokens)
        for capture in installed.captures
        where sharedCaptureTokens.contains(capture.token) {
            let targets = installed.bindings
                .filter { $0.capture.token == capture.token }
                .map { RouteBindingTarget($0.binding) }
            guard !targets.isEmpty else { return }
            do {
                let publication = try await backend.publishBindings(targets, for: capture)
                try await backend.acknowledge(publication)
            } catch {
                // 无法证明共享采集回调已离开旧快照时，宁可保留内存也
                // 不能释放可能仍被借用的实时 binding。
                return
            }
        }
        await panoramaComposer.teardown(orphaned)
    }

    /// Restarts per-device route diagnostics so a hot-swapped endpoint is
    /// monitored. No-op in release builds.
    private func refreshPanoramaRouteDiagnostics(identity: AppIdentity) {
#if DEBUG
        guard let route = panoramaRoutesByIdentity[identity] else {
            cancelRouteDiagnostics(for: identity)
            return
        }
        let byOutput = Dictionary(
            grouping: route.bindings,
            by: { $0.output.deviceUID }
        )
        startRouteDiagnostics(
            for: identity,
            devices: byOutput.map { deviceUID, assignments in
                (deviceUID: deviceUID, bindings: assignments.map(\.binding))
            }
        )
#endif
    }

    /// Debounced drag-preview path. It deliberately bypasses persistence and
    /// publishes only to an already-running endpoint delay line.
    func previewPanoramaDelay(endpointID: PanoramaEndpointID, milliseconds: Int) {
        let clamped = min(
            max(milliseconds, 0),
            PanoramaGroupMember.maximumManualDelayMilliseconds
        )
        panoramaDelayPreviewTasks[endpointID]?.cancel()
        panoramaDelayPreviewTasks[endpointID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard let self, !Task.isCancelled else { return }
            await self.publishActivePanoramaDelay(
                endpointID: endpointID,
                milliseconds: clamped
            )
            self.panoramaDelayPreviewTasks[endpointID] = nil
        }
    }

    private func publishActivePanoramaDelays(
        from configuration: PanoramaGroupConfiguration
    ) {
        for member in configuration.members {
            Task { @MainActor [weak self] in
                await self?.publishActivePanoramaDelay(
                    endpointID: member.endpointID,
                    milliseconds: member.manualDelayMilliseconds
                )
            }
        }
    }

    private func publishActivePanoramaDelay(
        endpointID: PanoramaEndpointID,
        milliseconds: Int
    ) async {
        switch endpointID {
        case let .macDevice(uid):
            for resources in panoramaRoutesByIdentity.values {
                try? await panoramaComposer.updateManualDelay(
                    endpointUID: uid,
                    milliseconds: milliseconds,
                    in: resources
                )
            }
        }
    }

    func beginBluetoothOutputPrewarm() {
        isPopoverOpen = true
        bluetoothOutputPrewarmer.beginSession(targets: readyBluetoothPrewarmTargets())
    }

    func refreshBluetoothOutputPrewarm() {
        guard isPopoverOpen else { return }
        bluetoothOutputPrewarmer.refreshSession(targets: readyBluetoothPrewarmTargets())
    }

    func endBluetoothOutputPrewarm() {
        isPopoverOpen = false
        bluetoothOutputPrewarmer.endSession()
    }

    private func readyBluetoothPrewarmTargets() -> [BluetoothPrewarmTarget] {
        BluetoothPrewarmPolicy.targets(
            from: descriptorsByUID.values,
            serviceEpoch: hal.serviceEpoch
        )
    }

    func routeAppWithRetry(_ app: AudioApp, to deviceUID: String?) async -> Bool {
        guard isStarted, let identity = AppIdentity(bundleID: app.bundleID) else { return false }
        let requestToken = UUID()
        routeRequestTokens[identity] = requestToken
        defer {
            if routeRequestTokens[identity] == requestToken {
                routeRequestTokens.removeValue(forKey: identity)
            }
        }

        let desired = deviceUID.map { DesiredRoute.device(uid: $0) } ?? .followSystemDefault
        let targetReady: Bool
        if let deviceUID {
            targetReady = descriptorsByUID[deviceUID]?.readiness.isPreflightReady == true
        } else {
            targetReady = !defaultOutputDeviceUID.isEmpty
                && descriptorsByUID[defaultOutputDeviceUID]?.readiness.isPreflightReady == true
        }
        if targetReady,
           let currentApp = appsByPID[app.id],
           groupsByIdentity[identity]?.isEmpty == false {
            let didApply = await apply(
                desired: desired,
                for: currentApp,
                identity: identity,
                routeRequestToken: requestToken
            )
            guard routeRequestTokens[identity] == requestToken else { return false }
            if didApply {
                return true
            }
        }
        for delay in [Duration.zero, .milliseconds(500), .seconds(1)] {
            if delay != .zero { try? await Task.sleep(for: delay) }
            guard isStarted, routeRequestTokens[identity] == requestToken else { return false }
            await refreshNow()
            guard isStarted, routeRequestTokens[identity] == requestToken,
                  let currentApp = appsByPID[app.id] else { return false }
            let didApply = await apply(
                desired: desired,
                for: currentApp,
                identity: identity,
                routeRequestToken: requestToken
            )
            guard routeRequestTokens[identity] == requestToken else { return false }
            if didApply {
                return true
            }
        }
        return false
    }

    func pinApp(_ app: AudioApp) {
        settingsManager.pinApp(
            app.persistenceIdentifier,
            info: PinnedAppInfo(
                persistenceIdentifier: app.persistenceIdentifier,
                displayName: app.name,
                bundleID: app.bundleID
            )
        )
        rebuildDisplayableApps()
    }

    func unpinApp(_ identifier: String) {
        settingsManager.unpinApp(identifier)
        rebuildDisplayableApps()
    }

    func isPinned(_ app: AudioApp) -> Bool {
        settingsManager.isPinned(app.persistenceIdentifier)
    }

    func ignoreApp(_ app: AudioApp) {
        settingsManager.ignoreApp(
            app.persistenceIdentifier,
            info: IgnoredAppInfo(
                persistenceIdentifier: app.persistenceIdentifier,
                displayName: app.name,
                bundleID: app.bundleID
            )
        )
        if let identity = AppIdentity(bundleID: app.bundleID) {
            let cancellationToken = UUID()
            routeRequestTokens[identity] = cancellationToken
#if DEBUG
            cancelRouteDiagnostics(for: identity)
#endif
            managedGroupsByIdentity.removeValue(forKey: identity)
            reconcilingManagedIdentities.remove(identity)
            recoveringDisconnectedManagedIdentities.remove(identity)
            recoveringPanoramaIdentities.remove(identity)
            panoramaFallbackIdentities.remove(identity)
            panoramaFailureDeadlines.removeValue(forKey: identity)
            isolatingPanoramaEndpoints = isolatingPanoramaEndpoints.filter { $0.identity != identity }
            let panoramaRoute = panoramaRoutesByIdentity.removeValue(forKey: identity)
            Task { [transactions, panoramaComposer, weak self] in
                await transactions.teardown(identity: identity)
                if let panoramaRoute {
                    await panoramaComposer.teardown(panoramaRoute)
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.routeRequestTokens[identity] == cancellationToken {
                        self.routeRequestTokens.removeValue(forKey: identity)
                    }
                    self.scheduleBluetoothAVRCPGuardReconcile()
                }
            }
        }
        refresh()
    }

    func unignoreApp(_ identifier: String) {
        settingsManager.unignoreApp(identifier)
        refresh()
    }

    private func refreshOutputs(
        snapshot: HALOutputSnapshot,
        controls: [String: (volume: Float, isMuted: Bool)]
    ) {
        // 系统 HAL 快照的设备 UID 理论上唯一，但防御重复 UID 以免整 App 崩溃
        // （与 refreshProcesses 的重复 PID 崩溃同类）。
        let currentSnapshotByUID = Dictionary(
            snapshot.devices.map { ($0.uid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // Establish the first snapshot as a baseline, and suppress disconnect
        // alerts across a Core Audio service restart where the full device list
        // may be temporarily rebuilt.
        if previousOutputSnapshotEpoch == snapshot.serviceEpoch,
           let previousOutputSnapshotByUID {
            for (uid, previous) in previousOutputSnapshotByUID
            where previous.readiness.isPreflightReady
                && currentSnapshotByUID[uid]?.readiness.isPreflightReady != true {
                onOutputDeviceDisconnected?(previous.name)
            }
        }
        let previousSnapshot = previousOutputSnapshotByUID
        let previousEpoch = previousOutputSnapshotEpoch
        previousOutputSnapshotByUID = currentSnapshotByUID
        previousOutputSnapshotEpoch = snapshot.serviceEpoch
        descriptorsByUID = currentSnapshotByUID
        defaultOutputDeviceUID = snapshot.defaultDeviceUID ?? ""
        let readyTargets = BluetoothPrewarmPolicy.targets(
            from: currentSnapshotByUID.values,
            serviceEpoch: snapshot.serviceEpoch
        )
        bluetoothOutputPrewarmer.retainOnly(uids: Set(readyTargets.map(\.uid)))
        if isPopoverOpen {
            let newlyReady = BluetoothPrewarmPolicy.newlyReadyTargets(
                previous: previousSnapshot,
                current: currentSnapshotByUID,
                previousEpoch: previousEpoch,
                currentEpoch: snapshot.serviceEpoch
            )
            if !newlyReady.isEmpty {
                bluetoothOutputPrewarmer.prewarm(targets: newlyReady)
            }
        }
        let discoveredDevices: [AudioDevice] = snapshot.devices.compactMap { descriptor in
            guard let deviceID = snapshot.deviceIDsByUID[descriptor.uid] else { return nil }
            return AudioDevice(
                id: deviceID,
                uid: descriptor.uid,
                name: descriptor.name,
                transport: snapshot.transportTypesByUID[descriptor.uid] ?? .unknown
            )
        }
        outputDevices = outputDeviceConnectionOrder.ordered(discoveredDevices)
        outputControlsByUID = controls.mapValues {
            OutputControlState(volume: $0.volume, isMuted: $0.isMuted)
        }
    }

    private func refreshOutputControls(for device: AudioDevice) {
        outputControlsByUID[device.uid] = OutputControlState(
            volume: device.id.readOutputVolumeScalar(),
            isMuted: device.id.readMuteState()
        )
        outputStateRevision &+= 1
    }

    private static func sanitizedPanoramaConfiguration(
        _ configuration: PanoramaGroupConfiguration
    ) -> PanoramaGroupConfiguration {
        PanoramaGroupConfiguration(members: configuration.members.filter { member in
            guard case let .macDevice(uid) = member.endpointID else { return true }
            return InternalCoreAudioDevicePolicy.isSelectableOutput(uid: uid)
        })
    }

    private func reconcilePanoramaFailureRecovery() {
        guard isStarted else { return }
        let identities = Set(panoramaRoutesByIdentity.keys).union(panoramaFallbackIdentities)
        let clock = ContinuousClock()
        let now = clock.now
        for identity in identities {
            let action = PanoramaFaultRecoveryPlanner.action(
                configuration: panoramaGroupConfiguration,
                candidates: panoramaEndpointCandidates,
                lastSuccessfulSingleDeviceUID: settingsManager.lastSuccessfulSingleDeviceRoute(for: identity)
            )
            switch action {
            case .remainActive:
                panoramaFailureDeadlines.removeValue(forKey: identity)
                guard panoramaFallbackIdentities.contains(identity),
                      routeRequestTokens[identity] == nil,
                      let app = appsByPID.values.first(where: {
                          AppIdentity(bundleID: $0.bundleID) == identity
                      }),
                      reconcilingManagedIdentities.insert(identity).inserted else { continue }
                let requestToken = UUID()
                routeRequestTokens[identity] = requestToken
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        self.reconcilingManagedIdentities.remove(identity)
                        if self.routeRequestTokens[identity] == requestToken {
                            self.routeRequestTokens.removeValue(forKey: identity)
                        }
                    }
                    guard self.isStarted else { return }
                    _ = await self.applyPanoramaGroup(
                        for: app,
                        identity: identity,
                        routeRequestToken: requestToken
                    )
                }
                continue
            case let .fallBackToSingleDevice(uid):
                guard panoramaRoutesByIdentity[identity] != nil else { continue }
                let desired = DesiredRoute.device(uid: uid)
                guard let deadline = panoramaFailureDeadlines[identity] else {
                    panoramaFailureDeadlines[identity] = now.advanced(by: panoramaFailureGracePeriod)
                    Self.panoramaLogger.notice(
                        "Panorama endpoint snapshot is temporarily unavailable; retaining the route during the recovery grace period"
                    )
                    continue
                }
                guard now >= deadline else { continue }
                beginPanoramaFallback(for: identity, app: app(for: identity), desired: desired)
            case .fallBackToSystemDefault:
                guard panoramaRoutesByIdentity[identity] != nil else { continue }
                guard let deadline = panoramaFailureDeadlines[identity] else {
                    panoramaFailureDeadlines[identity] = now.advanced(by: panoramaFailureGracePeriod)
                    Self.panoramaLogger.notice(
                        "Panorama endpoint snapshot is temporarily unavailable; retaining the route during the recovery grace period"
                    )
                    continue
                }
                guard now >= deadline else { continue }
                beginPanoramaFallback(for: identity, app: app(for: identity), desired: .followSystemDefault)
            }
        }
    }

    private func beginPanoramaFallback(
        for identity: AppIdentity,
        app: AudioApp?,
        desired: DesiredRoute
    ) {
        guard isStarted,
              routeRequestTokens[identity] == nil,
              let app,
              recoveringPanoramaIdentities.insert(identity).inserted else { return }
        let requestToken = UUID()
        routeRequestTokens[identity] = requestToken
        panoramaFallbackIdentities.insert(identity)
        panoramaFailureDeadlines.removeValue(forKey: identity)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.recoveringPanoramaIdentities.remove(identity)
                if self.routeRequestTokens[identity] == requestToken {
                    self.routeRequestTokens.removeValue(forKey: identity)
                }
            }
            guard self.isStarted else { return }
            // Keep the persisted route as `.panoramaGroup`: this is a live
            // safety fallback, not an instruction from the user to abandon it.
            if !(await self.apply(
                desired: desired,
                for: app,
                identity: identity,
                persistDesiredRoute: false,
                routeRequestToken: requestToken
            )), desired != .followSystemDefault, self.isStarted {
                _ = await self.apply(
                    desired: .followSystemDefault,
                    for: app,
                    identity: identity,
                    persistDesiredRoute: false,
                    routeRequestToken: requestToken
                )
            }
        }
    }

    private func app(for identity: AppIdentity) -> AudioApp? {
        appsByPID.values.first { AppIdentity(bundleID: $0.bundleID) == identity }
    }

    /// A physical local endpoint can disappear while other local branches are
    /// still healthy. If two or more endpoints remain live, remove only the
    /// disconnected branches and keep panorama running. If only one endpoint
    /// remains, exit panorama onto that surviving single device so the UI
    /// collapses back to ordinary playback. All-endpoint loss stays on the
    /// grace-period fallback path in `reconcilePanoramaFailureRecovery`.
    private func reconcilePanoramaEndpointIsolation() {
        guard isStarted else { return }
        let readyOutputUIDs = Set(
            descriptorsByUID.values.compactMap { descriptor in
                descriptor.readiness.isPreflightReady ? descriptor.uid : nil
            }
        )
        for (identity, route) in panoramaRoutesByIdentity {
            guard routeRequestTokens[identity] == nil else { continue }
            let action = PanoramaActiveRouteDisconnectPlanner.action(
                activeOutputUIDs: route.outputs.map(\.deviceUID),
                readyOutputUIDs: readyOutputUIDs
            )
            switch action {
            case .none, .exitToSystemDefault:
                continue
            case let .isolate(missingUIDs):
                let keys = missingUIDs.map {
                    EndpointIsolationKey(identity: identity, deviceUID: $0)
                }
                guard keys.allSatisfy({ !isolatingPanoramaEndpoints.contains($0) }) else {
                    continue
                }
                isolatingPanoramaEndpoints.formUnion(keys)
                let requestToken = UUID()
                routeRequestTokens[identity] = requestToken
                Task { @MainActor [weak self, panoramaComposer] in
                    guard let self else { return }
                    defer {
                        self.isolatingPanoramaEndpoints.subtract(keys)
                        if self.routeRequestTokens[identity] == requestToken {
                            self.routeRequestTokens.removeValue(forKey: identity)
                        }
                    }
                    guard self.isStarted,
                          self.isCurrentRouteRequest(requestToken, for: identity),
                          var current = self.panoramaRoutesByIdentity[identity] else { return }
                    do {
                        for missingUID in missingUIDs {
                            let isolated = try await panoramaComposer.isolate(
                                endpointUID: missingUID,
                                from: current
                            )
                            guard self.isStarted,
                                  self.isCurrentRouteRequest(requestToken, for: identity),
                                  self.isInstalledPanoramaRoute(current, for: identity) else {
                                await self.retireStalePanoramaResources(isolated, for: identity)
                                return
                            }
                            self.panoramaRoutesByIdentity[identity] = isolated
                            current = isolated
                        }
                        self.refreshPanoramaRouteDiagnostics(identity: identity)
                        self.scheduleBluetoothAVRCPGuardReconcile()
                        Self.panoramaLogger.notice(
                            "panoramaTrace isolated disconnected endpoint(s) count=\(missingUIDs.count, privacy: .public) remaining=\(current.outputs.count, privacy: .public) identity=\(identity.persistenceKey, privacy: .private)"
                        )
                    } catch {
                        Self.panoramaLogger.error(
                            "panoramaTrace endpoint isolation failed error=\(String(describing: error), privacy: .private)"
                        )
                        self.reconcilePanoramaFailureRecovery()
                    }
                }
            case let .exitToSingleDevice(remainingUID):
                let requestToken = UUID()
                routeRequestTokens[identity] = requestToken
                panoramaFallbackIdentities.remove(identity)
                panoramaFailureDeadlines.removeValue(forKey: identity)
                Self.panoramaLogger.notice(
                    "panoramaTrace only one endpoint remains; exiting panorama to single device uid=\(remainingUID, privacy: .private) identity=\(identity.persistenceKey, privacy: .private)"
                )
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.routeRequestTokens[identity] == requestToken {
                            self.routeRequestTokens.removeValue(forKey: identity)
                        }
                    }
                    guard self.isStarted,
                          self.isCurrentRouteRequest(requestToken, for: identity) else { return }
                    let desired = DesiredRoute.device(uid: remainingUID)
                    guard let app = self.app(for: identity) else {
                        await self.teardownPanoramaRoute(for: identity)
                        self.settingsManager.setDesiredRoute(desired, for: identity)
                        return
                    }
                    let switched = await self.apply(
                        desired: desired,
                        for: app,
                        identity: identity,
                        persistDesiredRoute: true,
                        routeRequestToken: requestToken
                    )
                    guard !switched,
                          self.isStarted,
                          self.isCurrentRouteRequest(requestToken, for: identity) else { return }
                    let defaulted = await self.apply(
                        desired: .followSystemDefault,
                        for: app,
                        identity: identity,
                        persistDesiredRoute: true,
                        routeRequestToken: requestToken
                    )
                    if !defaulted {
                        await self.teardownPanoramaRoute(for: identity)
                        self.settingsManager.setDesiredRoute(desired, for: identity)
                    }
                }
            }
        }
    }

    private func refreshProcesses(snapshot processSnapshot: HALProcessSnapshot) {
        // NSWorkspace can transiently report an invalid PID (for example -1
        // while an application is launching or terminating) and can list the
        // same PID twice. Building dictionaries from that raw list with
        // `uniqueKeysWithValues` would crash the whole app, so keep only valid
        // PIDs and let a duplicate collapse to a single entry.
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier > 0 }
        let audioProcessPIDs = Set(processSnapshot.processes.map(\.pid))
        let applicationFacts = Dictionary(
            running.map {
                ($0.processIdentifier, DisplayableApplicationFact(
                    pid: $0.processIdentifier,
                    bundleID: $0.bundleIdentifier,
                    isDisplayableGUI: $0.activationPolicy == .regular && $0.bundleURL?.pathExtension == "app",
                    isDirectAudioOwner: audioProcessPIDs.contains($0.processIdentifier)
                        && Self.isDirectAudioOwner($0)
                ))
            },
            uniquingKeysWith: { first, _ in first }
        )
        let allGroups = processCatalog.replace(
            snapshot: processSnapshot,
            resolver: ownerResolver,
            applicationsByPID: applicationFacts,
            parentPID: Self.parentPID,
            processStartTime: Self.processStartTime
        )
        let groups = allGroups.filter {
            AudioAppEligibility.isRoutable(bundleID: $0.key.app.bundleID)
        }
        groupsByIdentity = Dictionary(grouping: groups.values, by: { $0.instanceID.app })

        let runningByPID = Dictionary(
            running.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let runningPIDs = Set(runningByPID.keys)
        presentationByPID = presentationByPID.filter { runningPIDs.contains($0.key) }
        var refreshed: [pid_t: AudioApp] = [:]
        for group in groups.values {
            let instance = group.instanceID
            guard let runningApp = runningByPID[instance.ownerPID],
                  !settingsManager.isIgnored(instance.app.persistenceKey) else { continue }
            let presentation: AppPresentation
            if let cached = presentationByPID[instance.ownerPID],
               cached.bundleID == instance.app.bundleID {
                presentation = cached
            } else {
                let hostPresentation = Self.presentationHost(
                    for: instance.app.bundleID,
                    runningApplication: runningApp,
                    runningApplications: running,
                    workspace: .shared
                )
                let refreshedPresentation = AppPresentation(
                    bundleID: instance.app.bundleID,
                    name: hostPresentation?.name
                        ?? runningApp.localizedName
                        ?? instance.app.persistenceKey,
                    icon: hostPresentation?.icon
                        ?? runningApp.icon
                        ?? NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil)
                        ?? NSImage()
                )
                presentationByPID[instance.ownerPID] = refreshedPresentation
                presentation = refreshedPresentation
            }
            refreshed[instance.ownerPID] = AudioApp(
                id: instance.ownerPID,
                name: presentation.name,
                icon: presentation.icon,
                bundleID: instance.app.bundleID
            )
        }
        appsByPID = refreshed
        rebuildDisplayableApps()
        reconcileManagedRoutes()
    }

    private func rebuildDisplayableApps() {
        let active = appsByPID.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let activeIdentifiers = Set(active.map(\.persistenceIdentifier))
        let pinnedActive = active.filter { settingsManager.isPinned($0.persistenceIdentifier) }.map(DisplayableApp.active)
        let pinnedInactive = settingsManager.getPinnedAppInfo()
            .filter { !activeIdentifiers.contains($0.persistenceIdentifier) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            .map(DisplayableApp.pinnedInactive)
        let unpinned = active.filter { !settingsManager.isPinned($0.persistenceIdentifier) }.map(DisplayableApp.active)
        displayableApps = pinnedActive + pinnedInactive + unpinned
    }

    private func apply(
        desired: DesiredRoute,
        for app: AudioApp,
        identity: AppIdentity,
        persistDesiredRoute: Bool = true,
        routeRequestToken: UUID? = nil
    ) async -> Bool {
        guard isStarted, isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }
        if persistDesiredRoute, desired != .panoramaGroup {
            panoramaFallbackIdentities.remove(identity)
            panoramaFailureDeadlines.removeValue(forKey: identity)
        }
        if desired == .panoramaGroup {
            return await applyPanoramaGroup(
                for: app,
                identity: identity,
                routeRequestToken: routeRequestToken
            )
        }
        let defaultSelection = DefaultOutputSelection(
            deviceUID: defaultOutputDeviceUID.isEmpty ? nil : defaultOutputDeviceUID,
            generation: hal.serviceEpoch
        )
        let plannedOperation = operation(desired: desired, defaultSelection: defaultSelection)
        let managedDevice: OutputDeviceDescriptor?
        let managedGroups: [AudioProcessGroup]
        switch plannedOperation {
        case .nativePassThrough:
            managedDevice = nil
            managedGroups = []
        case .managed:
            guard let device = targetDevice(for: desired) else { return false }
            guard await permission.requestPermissionIfNeeded() else { return false }
            guard isStarted, isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }
            let groups = groupsByIdentity[identity] ?? []
            guard !groups.isEmpty else { return false }
            managedDevice = device
            managedGroups = groups
        }

        // Only tear down the live panorama route after validating target,
        // authorization probe, and active process groups.
        await teardownPanoramaRoute(for: identity)
        guard isStarted, isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }

        let state = await coordinator.request(
            identity: identity,
            desired: desired,
            defaultSelection: defaultSelection
        )
        guard isStarted, isCurrentRouteRequest(routeRequestToken, for: identity),
              let requestID = state.requestID else { return false }

        switch plannedOperation {
        case .nativePassThrough:
#if DEBUG
            cancelRouteDiagnostics(for: identity)
#endif
            await transactions.teardown(identity: identity)
            guard isStarted, isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }
            managedGroupsByIdentity.removeValue(forKey: identity)
            reconcilingManagedIdentities.remove(identity)
            let committed = await coordinator.commit(
                    identity: identity,
                    requestID: requestID,
                    halEpoch: hal.serviceEpoch,
                    defaultSelection: defaultSelection,
                    effectiveByInstance: [:]
                  )
            guard committed,
                  isStarted,
                  isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }
            if persistDesiredRoute {
                settingsManager.setDesiredRoute(desired, for: identity)
            }
            scheduleBluetoothAVRCPGuardReconcile()
            return true
        case .managed:
            guard let device = managedDevice else {
                await coordinator.failRequest(identity: identity, requestID: requestID, failure: .routePreparationFailed)
                return false
            }
            let authorizationState = await coordinator.resolveAuthorization(
                identity: identity,
                requestID: requestID,
                allowed: true
            )
            guard isStarted,
                  isCurrentRouteRequest(routeRequestToken, for: identity),
                  authorizationState.requestID == requestID,
                  authorizationState.phase == .preflighting else { return false }
            let groups = managedGroups
            let outcome = await transactions.execute(BackendRouteRequest(
                identity: identity,
                requestID: requestID,
                targetDevice: device,
                groups: groups,
                bufferProfile: .profile(for: device),
                halEpoch: hal.serviceEpoch
            ))
            guard isStarted, isCurrentRouteRequest(routeRequestToken, for: identity) else {
                if case .committed = outcome {
                    await rollbackCommittedRouteIfLatest(identity: identity, requestID: requestID)
                }
                return false
            }
            guard case let .committed(deviceUID) = outcome else {
                if case let .failed(failure) = outcome {
                    permission.recordRouteFailure(failure)
                    await coordinator.failRequest(identity: identity, requestID: requestID, failure: failure)
                }
                return false
            }
            guard let active = await transactions.activeRoute(for: identity) else {
                await rollbackCommittedRouteIfLatest(identity: identity, requestID: requestID)
                await coordinator.failRequest(identity: identity, requestID: requestID, failure: .routePreparationFailed)
                return false
            }
            guard isCurrentRouteRequest(routeRequestToken, for: identity) else {
                await rollbackCommittedRouteIfLatest(identity: identity, requestID: requestID)
                return false
            }
            permission.markAuthorized()
#if DEBUG
            if let timing = await transactions.latestTiming(for: identity) {
                Self.routeDiagnosticsLogger.debug(
                    "routeTiming device=\(timing.deviceUID, privacy: .private) prepare=\(timing.prepareDuration.formatted(), privacy: .public) commit=\(timing.commitDuration.formatted(), privacy: .public) priorTeardown=\(timing.priorTeardownDuration.formatted(), privacy: .public)"
                )
            }
            startRouteDiagnostics(
                for: identity,
                devices: [(deviceUID: deviceUID, bindings: active.bindings)]
            )
#endif
            let effective = Dictionary(uniqueKeysWithValues: groups.map {
                ($0.instanceID, EffectiveRoute(binding: .managed(deviceUID: deviceUID), health: .active))
            })
            let committed = await coordinator.commit(
                identity: identity,
                requestID: requestID,
                halEpoch: hal.serviceEpoch,
                defaultSelection: defaultSelection,
                effectiveByInstance: effective
            )
            guard committed,
                  isCurrentRouteRequest(routeRequestToken, for: identity) else {
                await rollbackCommittedRouteIfLatest(identity: identity, requestID: requestID)
                return false
            }
            if persistDesiredRoute {
                settingsManager.setDesiredRoute(desired, for: identity)
            }
            if case let .device(uid) = desired {
                settingsManager.setLastSuccessfulSingleDeviceRoute(uid: uid, for: identity)
            }
            managedGroupsByIdentity[identity] = groups
            bluetoothOutputPrewarmer.stop(uids: [deviceUID])
            scheduleBluetoothAVRCPGuardReconcile()
            return true
        }
    }

    private func isCurrentRouteRequest(_ requestToken: UUID?, for identity: AppIdentity) -> Bool {
        guard !settingsManager.isIgnored(identity.persistenceKey) else { return false }
        guard let requestToken else { return routeRequestTokens[identity] == nil }
        return routeRequestTokens[identity] == requestToken
    }

    private func rollbackCommittedRouteIfLatest(
        identity: AppIdentity,
        requestID: UUID
    ) async {
        guard await transactions.latestRequestID(for: identity) == requestID else { return }
        await transactions.teardown(identity: identity)
    }

    private func applyPanoramaGroup(
        for app: AudioApp,
        identity: AppIdentity,
        routeRequestToken: UUID? = nil
    ) async -> Bool {
        guard isCurrentRouteRequest(routeRequestToken, for: identity),
              await permission.requestPermissionIfNeeded() else { return false }
        guard let topology = panoramaTopology() else {
            Self.panoramaLogger.error("Panorama start rejected: selected endpoint topology is not executable")
            return false
        }
        guard !topology.localOutputs.isEmpty else {
            Self.panoramaLogger.error("Panorama start rejected: no local output is available")
            return false
        }
        guard let groups = groupsByIdentity[identity], !groups.isEmpty else {
            Self.panoramaLogger.error("Panorama start rejected: the selected app has no active audio process group")
            return false
        }

        let priorDesired = settingsManager.desiredRoute(for: identity)
        let hadSingleDeviceRoute = await transactions.activeRoute(for: identity) != nil
        guard isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }
        let previousPanoramaRoute = panoramaRoutesByIdentity[identity]
        Self.panoramaLogger.notice(
            "panoramaTrace activation requested identity=\(identity.persistenceKey, privacy: .private) groups=\(groups.count, privacy: .public) replacingRoute=\(previousPanoramaRoute != nil, privacy: .public)"
        )
        if hadSingleDeviceRoute {
            // Process Tap ownership cannot be shared with the legacy
            // single-output transaction. This is an explicit user route
            // change, so release that route before building the panorama.
            await transactions.teardown(identity: identity)
            guard isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }
        }

        if let previous = panoramaRoutesByIdentity.removeValue(forKey: identity) {
            await panoramaComposer.teardown(previous)
            guard isCurrentRouteRequest(routeRequestToken, for: identity) else { return false }
        }

        var activatedRoute: PanoramaMacRouteResources?
        do {
            let route = try await panoramaComposer.activate(
                PanoramaMacRouteRequest(
                    identity: identity,
                    groups: groups,
                    outputs: topology.localOutputs,
                    delayMillisecondsByOutputUID: topology.localDelayMillisecondsByUID
                )
            )
            activatedRoute = route
            guard isCurrentRouteRequest(routeRequestToken, for: identity) else {
                await panoramaComposer.teardown(route)
                return false
            }
            for assignment in route.bindings {
                await backend.publish(
                    controls: panoramaBindingControls(),
                    to: assignment.binding
                )
                guard isCurrentRouteRequest(routeRequestToken, for: identity) else {
                    await panoramaComposer.teardown(route)
                    return false
                }
            }
            guard isCurrentRouteRequest(routeRequestToken, for: identity) else {
                await panoramaComposer.teardown(route)
                return false
            }
            panoramaRoutesByIdentity[identity] = route
            managedGroupsByIdentity[identity] = groups
            bluetoothOutputPrewarmer.stop(uids: Set(route.outputs.map(\.deviceUID)))
            permission.markAuthorized()
            panoramaFallbackIdentities.remove(identity)
            panoramaFailureDeadlines.removeValue(forKey: identity)
            settingsManager.setDesiredRoute(.panoramaGroup, for: identity)
            scheduleBluetoothAVRCPGuardReconcile()
            Self.panoramaLogger.notice(
                "panoramaTrace activation committed identity=\(identity.persistenceKey, privacy: .private)"
            )
            // 每台输出设备的配置延迟参考（用于极限测试的延迟评估）。
            // 全景基准 pre-roll 固定为 1000ms（48000 帧），手动延迟在其上叠加。
            for (uid, delayMilliseconds) in topology.localDelayMillisecondsByUID {
                Self.panoramaLogger.notice(
                    "panoramaTrace output profile device=\(uid, privacy: .private) delayMilliseconds=\(delayMilliseconds, privacy: .public) basePreRollMilliseconds=1000"
                )
            }
#if DEBUG
            let panoramaBindingsByOutputUID = Dictionary(
                grouping: route.bindings,
                by: { $0.output.deviceUID }
            )
            startRouteDiagnostics(
                for: identity,
                devices: panoramaBindingsByOutputUID.map { deviceUID, assignments in
                    (deviceUID: deviceUID, bindings: assignments.map(\.binding))
                }
            )
#endif
            return true
        } catch {
            guard isCurrentRouteRequest(routeRequestToken, for: identity) else {
                if let activatedRoute {
                    await panoramaComposer.teardown(activatedRoute)
                }
                return false
            }
            if let permissionFailure = error as? TapOnlyCaptureSession.Failure,
               permissionFailure.isTapAuthorizationDenied {
                permission.recordRouteFailure(.capturePermissionDenied)
            }
            Self.panoramaLogger.error(
                "Panorama activation failed: \(String(describing: error), privacy: .private)"
            )
            if let activatedRoute {
                await panoramaComposer.teardown(activatedRoute)
            }
            if hadSingleDeviceRoute, priorDesired != .panoramaGroup {
                let restoredPriorRoute = await apply(
                    desired: priorDesired,
                    for: app,
                    identity: identity,
                    persistDesiredRoute: false,
                    routeRequestToken: routeRequestToken
                )
                if !restoredPriorRoute {
                    _ = await apply(
                        desired: .followSystemDefault,
                        for: app,
                        identity: identity,
                        persistDesiredRoute: false,
                        routeRequestToken: routeRequestToken
                    )
                }
            } else if previousPanoramaRoute != nil || priorDesired == .panoramaGroup {
                // A rebuild must never leave a previously playing app muted
                // with no live route. Fall through to native default while
                // keeping the persisted panorama choice for later recovery.
                panoramaFallbackIdentities.insert(identity)
                let fellBack = await apply(
                    desired: .followSystemDefault,
                    for: app,
                    identity: identity,
                    persistDesiredRoute: false,
                    routeRequestToken: routeRequestToken
                )
                if !fellBack {
                    panoramaFallbackIdentities.remove(identity)
                }
            }
            return false
        }
    }

    private func teardownPanoramaRoute(for identity: AppIdentity) async {
#if DEBUG
        cancelRouteDiagnostics(for: identity)
#endif
        Self.panoramaLogger.notice(
            "panoramaTrace tearing down panorama route identity=\(identity.persistenceKey, privacy: .private)"
        )
        if let route = panoramaRoutesByIdentity.removeValue(forKey: identity) {
            await panoramaComposer.teardown(route)
        }
        scheduleBluetoothAVRCPGuardReconcile()
    }

    /// Core Audio can recreate an app's process object when another player
    /// pauses, resumes, or changes helpers. A muted Tap bound to the old object
    /// then owns silence, so replace only that app's route through the existing
    /// transaction handoff. No action here touches a different app identity.
    private func reconcileManagedRoutes() {
        let actions = ManagedRouteReconciliation.actions(
            previous: managedGroupsByIdentity,
            current: groupsByIdentity
        )
        for action in actions {
            switch action {
            case let .teardown(identity):
#if DEBUG
                cancelRouteDiagnostics(for: identity)
#endif
                managedGroupsByIdentity[identity] = []
                reconcilingManagedIdentities.remove(identity)
                // A paused app has no process object to rebuild from. Keep an
                // active panorama fan-out alive (it sends silence) until the
                // process returns, instead of tearing down the user's route.
                guard panoramaRoutesByIdentity[identity] == nil,
                      !panoramaFallbackIdentities.contains(identity) else { continue }
                let requestToken = UUID()
                routeRequestTokens[identity] = requestToken
                Task { [transactions, coordinator, weak self] in
                    await transactions.teardown(identity: identity)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if self.routeRequestTokens[identity] == requestToken {
                            self.routeRequestTokens.removeValue(forKey: identity)
                        }
                        if self.managedGroupsByIdentity[identity]?.isEmpty == true {
                            Task { await coordinator.forget(identity) }
                        }
                        self.scheduleBluetoothAVRCPGuardReconcile()
                    }
                }

            case let .rebuild(identity):
                // A temporary fallback retains the user's panorama intent.
                // Recovery is driven by `reconcilePanoramaFailureRecovery` so
                // process polling cannot race it with a stale desired route.
                guard !panoramaFallbackIdentities.contains(identity),
                      routeRequestTokens[identity] == nil else { continue }
                if panoramaRoutesByIdentity[identity] != nil {
                    Self.panoramaLogger.notice(
                        "panoramaTrace process-group generation changed; rebuilding active panorama route identity=\(identity.persistenceKey, privacy: .private)"
                    )
                }
                guard let app = appsByPID.values.first(where: {
                          AppIdentity(bundleID: $0.bundleID) == identity
                      }),
                      reconcilingManagedIdentities.insert(identity).inserted else { continue }
                let requestToken = UUID()
                routeRequestTokens[identity] = requestToken
                let desired = settingsManager.desiredRoute(for: identity)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        self.reconcilingManagedIdentities.remove(identity)
                        if self.routeRequestTokens[identity] == requestToken {
                            self.routeRequestTokens.removeValue(forKey: identity)
                        }
                    }
                    _ = await self.apply(
                        desired: desired,
                        for: app,
                        identity: identity,
                        routeRequestToken: requestToken
                    )
                }
            }
        }
    }

    /// A muted Process Tap must never outlive its physical output device.
    /// When a managed route targets an output that is no longer present, drop
    /// the tap and fall back to native system playback without overwriting the
    /// user's persisted device preference.
    private func reconcileDisconnectedManagedRoutes() {
        guard isStarted else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isStarted else { return }
            for identity in await self.transactions.activeIdentities() {
                guard self.isStarted,
                      self.panoramaRoutesByIdentity[identity] == nil,
                      !self.reconcilingManagedIdentities.contains(identity),
                      self.routeRequestTokens[identity] == nil,
                      self.recoveringDisconnectedManagedIdentities.insert(identity).inserted else {
                    continue
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.recoveringDisconnectedManagedIdentities.remove(identity) }
                    guard self.isStarted,
                          self.routeRequestTokens[identity] == nil,
                          !self.settingsManager.isIgnored(identity.persistenceKey),
                          let active = await self.transactions.activeRoute(for: identity),
                          self.descriptorsByUID[active.output.deviceUID]?.readiness.isPreflightReady != true,
                          let app = self.app(for: identity) else {
                        return
                    }
                    guard self.isStarted,
                          self.routeRequestTokens[identity] == nil,
                          !self.settingsManager.isIgnored(identity.persistenceKey),
                          let current = await self.transactions.activeRoute(for: identity),
                          current.output.token == active.output.token else {
                        return
                    }
                    let requestToken = UUID()
                    self.routeRequestTokens[identity] = requestToken
                    defer {
                        if self.routeRequestTokens[identity] == requestToken {
                            self.routeRequestTokens.removeValue(forKey: identity)
                        }
                    }
                    let fellBack = await self.apply(
                        desired: .followSystemDefault,
                        for: app,
                        identity: identity,
                        persistDesiredRoute: false,
                        routeRequestToken: requestToken
                    )
                    if fellBack {
                        Self.routeLogger.notice(
                            "Managed route target disappeared; fell back to system default uid=\(active.output.deviceUID, privacy: .private)"
                        )
                    }
                }
            }
        }
    }

    private func panoramaBindingControls() -> RouteBindingControls {
        RouteBindingControls(
            // Panorama only fans audio out. Loudness and mute state belong to
            // each endpoint's own operating-system audio controls.
            gain: 1,
            muted: false
        )
    }

    private func hasChangedTiming(
        from previous: PanoramaGroupConfiguration,
        to current: PanoramaGroupConfiguration
    ) -> Bool {
        let previousTiming = Dictionary(
            previous.members.map { ($0.endpointID, $0.manualDelayMilliseconds) },
            uniquingKeysWith: { first, _ in first }
        )
        let currentTiming = Dictionary(
            current.members.map { ($0.endpointID, $0.manualDelayMilliseconds) },
            uniquingKeysWith: { first, _ in first }
        )
        return previousTiming != currentTiming
    }

    private func publishPanoramaMemberControls() {
        let excludedTokens = pendingRemovalBindingTokens
        for (identity, route) in panoramaRoutesByIdentity {
            guard appsByPID.values.contains(where: {
                AppIdentity(bundleID: $0.bundleID) == identity
            }) else { continue }
            let activeAssignments = route.bindings.filter {
                !excludedTokens.contains($0.binding.token)
            }
            guard !activeAssignments.isEmpty else { continue }
            Task { [backend] in
                for assignment in activeAssignments {
                    await backend.publish(
                        controls: panoramaBindingControls(),
                        to: assignment.binding
                    )
                }
            }
        }
    }

    private func outputVolumeDevice(for app: AudioApp) -> AudioDevice? {
        OutputVolumeDeviceResolver.device(
            configuredDeviceUID: getDeviceForApp(app.id),
            systemDefaultUID: defaultOutputDeviceUID,
            devices: outputDevices
        )
    }

    private func targetDevice(for desired: DesiredRoute) -> OutputDeviceDescriptor? {
        switch desired {
        case let .device(uid):
            return descriptorsByUID[uid]?.readiness.isPreflightReady == true ? descriptorsByUID[uid] : nil
        case .followSystemDefault:
            guard !defaultOutputDeviceUID.isEmpty else { return nil }
            return descriptorsByUID[defaultOutputDeviceUID]?.readiness.isPreflightReady == true
                ? descriptorsByUID[defaultOutputDeviceUID]
                : nil
        case .panoramaGroup:
            return nil
        }
    }

    private struct PanoramaResolvedTopology {
        let plan: PanoramaTopologyPlan
        let localOutputs: [OutputDeviceDescriptor]
        let localDelayMillisecondsByUID: [String: Int]
    }

    private func panoramaTopology() -> PanoramaResolvedTopology? {
        let candidates = panoramaEndpointCandidates
        // A remembered endpoint can disappear between sessions. Keep that
        // choice in the saved configuration so it can return automatically,
        // but do not let an offline endpoint prevent the connected speakers
        // from starting a panorama route.
        let executableConfiguration = Self.executablePanoramaConfiguration(
            panoramaGroupConfiguration,
            candidates: candidates
        )
        guard case let .success(plan) = PanoramaTopologyPlanner.makePlan(
            configuration: executableConfiguration,
            candidates: candidates
        ) else {
            return nil
        }
        let descriptors = plan.localEndpoints.compactMap { candidate -> OutputDeviceDescriptor? in
            guard case let .macDevice(uid) = candidate.id else { return nil }
            return descriptorsByUID[uid]
        }
        guard descriptors.count == plan.localEndpoints.count,
              // `SystemCoreAudioHAL.outputSnapshot()` reports every live
              // physical output as `formatReady`. Actual IO readiness is
              // established below by output.prepare/start, which already
              // propagates the precise Core Audio failure.
              descriptors.allSatisfy({ $0.readiness.isPreflightReady }) else {
            return nil
        }
        guard !descriptors.isEmpty else { return nil }
        // Manual delay is intentionally direct: the user listens to the two
        // outputs and delays the earlier one. No microphone measurement or
        // inferred latency can block panorama playback.
        let localDelayMillisecondsByUID = Dictionary(uniqueKeysWithValues: plan.localEndpoints.compactMap {
            endpoint -> (String, Int)? in
            guard case let .macDevice(uid) = endpoint.id else { return nil }
            return (
                uid,
                executableConfiguration.member(for: endpoint.id)?.manualDelayMilliseconds ?? 0
            )
        })
        return PanoramaResolvedTopology(
            plan: plan,
            localOutputs: descriptors,
            localDelayMillisecondsByUID: localDelayMillisecondsByUID
        )
    }

    static func executablePanoramaConfiguration(
        _ configuration: PanoramaGroupConfiguration,
        candidates: [PanoramaEndpointCandidate]
    ) -> PanoramaGroupConfiguration {
        let availableIDs = Set(candidates.compactMap { candidate -> PanoramaEndpointID? in
            guard case .available = candidate.availability else { return nil }
            return candidate.id
        })
        return PanoramaGroupConfiguration(
            members: configuration.members.filter { availableIDs.contains($0.endpointID) }
        )
    }

    /// Classifies outputs strictly from Core Audio transport type so a
    /// Bluetooth speaker cannot bypass the 3-Bluetooth radio admission limit
    /// via a spoofed device name containing "Mac Speaker".
    static func panoramaTransport(for device: AudioDevice) -> PanoramaEndpointTransport {
        switch device.transport {
        case .builtIn:
            return .builtIn
        case .bluetooth, .bluetoothLE:
            return .bluetooth
        default:
            return .wired
        }
    }

    private func handle(_ event: CoreAudioHALEvent) {
        switch event {
        case .serviceRestarted:
            bluetoothOutputPrewarmer.stopAll()
            outputStateRevision &+= 1
            refreshTask?.cancel()
            refreshTask = nil
            bluetoothGuardReconcileTask?.cancel()
            bluetoothGuardReconcileTask = nil
            bluetoothAVRCPGuard?.reconcile(with: .empty)
            for task in panoramaDelayPreviewTasks.values { task.cancel() }
            panoramaDelayPreviewTasks.removeAll()
            routeRequestTokens.removeAll()
            managedGroupsByIdentity.removeAll()
            recoveringPanoramaIdentities.removeAll()
            panoramaFallbackIdentities.removeAll()
            panoramaFailureDeadlines.removeAll()
            reconcilingManagedIdentities.removeAll()
            recoveringDisconnectedManagedIdentities.removeAll()
            isolatingPanoramaEndpoints.removeAll()
            pendingRemovalBindingTokens.removeAll()
            let stalePanoramaRoutes = panoramaRoutesByIdentity
            panoramaRoutesByIdentity.removeAll()
#if DEBUG
            cancelAllRouteDiagnostics()
#endif
            Task { @MainActor [weak self, transactions, panoramaComposer, coordinator, hal] in
                await transactions.invalidateAllForCoreAudioServiceRestart()
                for route in stalePanoramaRoutes.values {
                    await panoramaComposer.teardown(route)
                }
                await coordinator.handleServiceRestart(newHALEpoch: hal.serviceEpoch)
                self?.refresh()
            }
        case .deviceListChanged, .defaultOutputChanged, .deviceConfigurationChanged:
            outputStateRevision &+= 1
            scheduleRefresh()
        case .processListChanged:
            scheduleRefresh()
        }
    }

    /// Core Audio can deliver continuous device and process notifications while
    /// a stream is active. Refreshing every event monopolizes the main actor
    /// and prevents a user-initiated route transaction from running.
    private func scheduleRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.refresh()
            self.refreshTask = nil
        }
    }

    /// Playing state is polled off the audio callback path. Core Audio can
    /// report frequent per-process changes while frames are being rendered.
    private func startProcessPolling() {
        processPollingTask?.cancel()
        processPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }

                guard let self, !Task.isCancelled else { return }
                self.refresh()
            }
        }
    }

#if DEBUG
    /// Debug-only, control-plane sampling. It reads monotonic atomics every
    /// three seconds and never runs in a Core Audio capture/render callback.
    private func startRouteDiagnostics(
        for identity: AppIdentity,
        devices: [(deviceUID: String, bindings: [ActiveBinding])]
    ) {
        cancelRouteDiagnostics(for: identity)
        let routeBackend = backend
        routeDiagnosticsTasks[identity] = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    return
                }
                for (deviceUID, bindings) in devices {
                    guard !Task.isCancelled,
                          let output = await routeBackend.outputMetrics(deviceUID: deviceUID),
                          let render = await routeBackend.renderMetrics(deviceUID: deviceUID) else {
                        continue
                    }
                    if render.maximumCallbackFrames > render.supportedCallbackFrames {
                        Self.routeDiagnosticsLogger.error(
                            "AUHAL callback exceeded configured frame limit device=\(deviceUID, privacy: .private) frames=\(render.maximumCallbackFrames, privacy: .public) limit=\(render.supportedCallbackFrames, privacy: .public)"
                        )
                    }
                    for binding in bindings {
                        guard let metrics = await routeBackend.bindingMetrics(binding) else { continue }
                        Self.routeDiagnosticsLogger.info(
                            "routeHeartbeat device=\(deviceUID, privacy: .private) rate=\(output.sampleRate, privacy: .public) queued=\(metrics.queuedFrames, privacy: .public) underrun=\(metrics.underrunFrames, privacy: .public) overrun=\(metrics.overrunFrames, privacy: .public) lowWatermark=\(render.lowWatermarkEventCount, privacy: .public) recovery=\(render.recoveryEventCount, privacy: .public) partialUnderrun=\(render.partialUnderrunFrames, privacy: .public) minFill=\(render.minimumEffectiveFillFrames, privacy: .public) maxFill=\(render.maximumEffectiveFillFrames, privacy: .public) producerSample=\(metrics.lastProducerSampleTime, privacy: .public) renderSample=\(render.lastCallbackSampleTime, privacy: .public) captureCallbacks=\(metrics.producerCallbackCount, privacy: .public) renderCallbacks=\(render.callbackCount, privacy: .public) renderMaxTicks=\(render.maximumRenderTicks, privacy: .public) callbackMaxFrames=\(render.maximumCallbackFrames, privacy: .public) renderPeak=\(render.latestPeak, privacy: .public)"
                        )
                    }
                }
            }
        }
    }

    private func cancelRouteDiagnostics(for identity: AppIdentity) {
        routeDiagnosticsTasks.removeValue(forKey: identity)?.cancel()
    }

    private func cancelAllRouteDiagnostics() {
        routeDiagnosticsTasks.values.forEach { $0.cancel() }
        routeDiagnosticsTasks.removeAll()
    }
#endif

    private func scheduleBluetoothAVRCPGuardReconcile() {
        guard isStarted,
              settingsManager.appSettings.enableBluetoothAVRCPGuard,
              bluetoothGuardReconcileTask == nil else { return }
        bluetoothGuardReconcileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.bluetoothGuardReconcileTask = nil }
            guard self.isStarted, self.settingsManager.appSettings.enableBluetoothAVRCPGuard else { return }
            let snapshot = await self.makeBluetoothAVRCPGuardSnapshot()
            guard !Task.isCancelled, self.isStarted, self.settingsManager.appSettings.enableBluetoothAVRCPGuard else { return }
            self.bluetoothAVRCPGuard?.reconcile(with: snapshot)
        }
    }

    private func makeBluetoothAVRCPGuardSnapshot() async -> BluetoothAVRCPGuardSnapshot {
        let bluetoothDeviceUIDs = Set(
            descriptorsByUID.values
                .filter { $0.transport == .bluetooth }
                .map(\.uid)
        )
        guard !bluetoothDeviceUIDs.isEmpty else { return .empty }

        let appNamesByKey = Dictionary(
            appsByPID.values.compactMap { app -> (String, String)? in
                guard let identity = AppIdentity(bundleID: app.bundleID) else { return nil }
                return (identity.persistenceKey, app.name)
            },
            uniquingKeysWith: { first, _ in first }
        )

        let activity = await backend.bluetoothPlaybackActivity(
            bluetoothDeviceUIDs: bluetoothDeviceUIDs
        )
        if activity.hasActiveRoute {
            let activeBluetoothAppKeys = Set(activity.activeAppPersistenceKeys)
            let hasCompetingAudioApp = groupsByIdentity.keys.contains {
                !activeBluetoothAppKeys.contains($0.persistenceKey)
            }
            let appNames = activity.activeAppPersistenceKeys.compactMap { appNamesByKey[$0] }
            let title = appNames.isEmpty ? "音频切换" : appNames.joined(separator: " · ")
            let deviceNames = activity.activeDeviceUIDs
                .sorted()
                .compactMap { descriptorsByUID[$0]?.name }
            let subtitle = deviceNames.joined(separator: " · ")
            return BluetoothAVRCPGuardSnapshot(
                source: .managedCapture(activity.captureActivity),
                hasCompetingAudioApp: hasCompetingAudioApp,
                metadata: BluetoothAVRCPGuardMetadata(title: title, subtitle: subtitle)
            )
        }

        // Case 2: System default output is Bluetooth and an unrouted app is
        // playing natively to it while another app is split onto a non-Bluetooth
        // route managed by this app.
        guard !defaultOutputDeviceUID.isEmpty,
              let defaultDescriptor = descriptorsByUID[defaultOutputDeviceUID],
              defaultDescriptor.transport == .bluetooth else {
            return .empty
        }

        var activeNonBluetoothManagedIdentities = Set<AppIdentity>()
        var rememberedNonBluetoothManagedIdentities = Set<AppIdentity>()
        for identity in managedGroupsByIdentity.keys {
            guard panoramaRoutesByIdentity[identity] == nil else { continue }
            if case let .device(uid) = settingsManager.desiredRoute(for: identity),
               let descriptor = descriptorsByUID[uid],
               descriptor.transport != .bluetooth {
                rememberedNonBluetoothManagedIdentities.insert(identity)
                if await transactions.activeRoute(for: identity) != nil {
                    activeNonBluetoothManagedIdentities.insert(identity)
                }
            }
        }

        let isHolding = bluetoothAVRCPGuard?.isHolding == true
        let hasSplitNonBluetoothRouting = !activeNonBluetoothManagedIdentities.isEmpty
            || (isHolding && !rememberedNonBluetoothManagedIdentities.isEmpty)
        guard hasSplitNonBluetoothRouting else { return .empty }

        let nativeBluetoothAppKeys = groupsByIdentity.keys
            .filter {
                !rememberedNonBluetoothManagedIdentities.contains($0)
                    && panoramaRoutesByIdentity[$0] == nil
            }
            .map(\.persistenceKey)
            .sorted()
        guard !nativeBluetoothAppKeys.isEmpty else { return .empty }

        let appNames = nativeBluetoothAppKeys.compactMap { appNamesByKey[$0] }
        let title = appNames.isEmpty ? "音频切换" : appNames.joined(separator: " · ")
        return BluetoothAVRCPGuardSnapshot(
            source: .nativeDefaultOutput,
            hasCompetingAudioApp: !activeNonBluetoothManagedIdentities.isEmpty,
            metadata: BluetoothAVRCPGuardMetadata(title: title, subtitle: defaultDescriptor.name)
        )
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }

    private static func processStartTime(of pid: pid_t) -> UInt64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec >= 0, start.tv_usec >= 0 else { return nil }
        return UInt64(start.tv_sec) &* 1_000_000 &+ UInt64(start.tv_usec)
    }

    private static func presentationHost(
        for audioOwnerBundleID: String?,
        runningApplication: NSRunningApplication,
        runningApplications: [NSRunningApplication],
        workspace: NSWorkspace
    ) -> (name: String?, icon: NSImage)? {
        let regularApplications = runningApplications.filter {
            $0.activationPolicy == .regular
        }
        if AudioAppPresentationHost.isWebKitAuxiliary(bundleID: audioOwnerBundleID) {
            if let hostName = AudioAppPresentationHost.matchingHostName(
                for: runningApplication.localizedName,
                candidateNames: regularApplications.compactMap(\.localizedName)
            ), let host = regularApplications.first(where: {
                $0.localizedName == hostName
            }), let icon = host.icon {
                return (host.localizedName, icon)
            }
        }

        guard let hostBundleID = AudioAppPresentationHost.bundleID(
            forAudioOwnerBundleID: audioOwnerBundleID
        ) else { return nil }

        if let runningHost = regularApplications.first(where: {
            $0.bundleIdentifier == hostBundleID
        }), let icon = runningHost.icon {
            return (runningHost.localizedName, icon)
        }

        guard let applicationURL = workspace.urlForApplication(
            withBundleIdentifier: hostBundleID
        ) else { return nil }
        let bundle = Bundle(url: applicationURL)
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
        return (name, workspace.icon(forFile: applicationURL.path))
    }

    /// WebKit WebContent and similar XPC audio producers are registered in
    /// AppKit as accessory applications. They may be launched by `launchd`,
    /// so their parent chain never reaches the browser or host app. Limit the
    /// fallback to actual XPC-style auxiliary processes to avoid surfacing
    /// ordinary background services as routable apps.
    private static func isDirectAudioOwner(_ application: NSRunningApplication) -> Bool {
        guard application.activationPolicy == .accessory,
              let bundleURL = application.bundleURL else { return false }
        return bundleURL.pathExtension.caseInsensitiveCompare("xpc") == .orderedSame
    }
}
