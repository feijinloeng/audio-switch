import XCTest
@testable import AudioSwitchHarness

final class AudioPermissionManagerTests: XCTestCase {
    @MainActor
    func testDeniedRecoveryTransitions() async {
        var openSettingsCount = 0
        let manager = AudioPermissionManager {
            openSettingsCount += 1
        }
        XCTAssertEqual(manager.status, .notDetermined)
        let initiallyAllowed = await manager.requestPermissionIfNeeded()
        XCTAssertTrue(initiallyAllowed)

        manager.recordCaptureFailure()
        XCTAssertEqual(manager.status, .denied)
        let allowedWhileDenied = await manager.requestPermissionIfNeeded()
        XCTAssertTrue(allowedWhileDenied)
        XCTAssertEqual(manager.status, .notDetermined)
        XCTAssertFalse(manager.showsAuthorizationGuidance)

        let resetStatus = manager.resetDeniedForProbe()
        XCTAssertEqual(resetStatus, .notDetermined)
        XCTAssertEqual(manager.status, .notDetermined)
        let allowedAfterReset = await manager.requestPermissionIfNeeded()
        XCTAssertTrue(allowedAfterReset)

        manager.recordCaptureFailure()
        manager.openSystemAudioRecordingSettings()
        XCTAssertEqual(openSettingsCount, 1)
        XCTAssertEqual(manager.status, .notDetermined)
        XCTAssertFalse(manager.showsAuthorizationGuidance)
    }

    @MainActor
    func testOnlyAuthorizationFailureChangesPermissionState() {
        let manager = AudioPermissionManager {}
        manager.markAuthorized()

        manager.recordRouteFailure(.routePreparationFailed)
        XCTAssertEqual(manager.status, .authorized)
        manager.recordRouteFailure(.deviceUnavailable(uid: "speaker"))
        XCTAssertEqual(manager.status, .authorized)

        manager.recordRouteFailure(.capturePermissionDenied)
        XCTAssertEqual(manager.status, .denied)
    }
}

@MainActor
final class SettingsManagerPersistenceTests: XCTestCase {
    func testFlushWritesLatestDebouncedSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "AudioSwitchHarnessTests-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("perapp.json")
        let manager = SettingsManager(storageURL: url, saveDelay: 10)
        try await waitUntilLoaded(manager)

        let identity = TestFixture.identity("com.example.flush")
        manager.setDesiredRoute(.device(uid: "speaker-old"), for: identity)
        manager.setDesiredRoute(.device(uid: "speaker-final"), for: identity)
        manager.setDeviceAlias("Desk Speaker", for: "speaker-final")

        await manager.flush()

        let data = try Data(contentsOf: url)
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let preferences = try XCTUnwrap(
            root["routePreferences"] as? [String: Any]
        )
        let record = try XCTUnwrap(
            preferences[identity.persistenceKey] as? [String: Any]
        )
        XCTAssertEqual(record["kind"] as? String, "device")
        XCTAssertEqual(record["deviceUID"] as? String, "speaker-final")
        XCTAssertEqual(
            root["deviceAliases"] as? [String: String],
            ["speaker-final": "Desk Speaker"]
        )
        XCTAssertEqual(try posixPermissions(at: url), 0o600)

        manager.setDeviceAlias("Updated Speaker", for: "speaker-final")
        await manager.flush()
        let backupURL = directory.appendingPathComponent("perapp.backup.json")
        XCTAssertEqual(try posixPermissions(at: url), 0o600)
        if FileManager.default.fileExists(atPath: backupURL.path) {
            XCTAssertEqual(try posixPermissions(at: backupURL), 0o600)
        }
        let updatedData = try Data(contentsOf: url)
        let updatedRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: updatedData) as? [String: Any]
        )
        XCTAssertEqual(
            updatedRoot["deviceAliases"] as? [String: String],
            ["speaker-final": "Updated Speaker"]
        )
    }

    func testPreLoadMutationPersistsWhenFileDoesNotExist() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("perapp.json")
        let identity = TestFixture.identity("com.example.preload")

        let manager = SettingsManager(storageURL: url, saveDelay: 10)
        manager.setDesiredRoute(.device(uid: "early-speaker"), for: identity)
        try await waitUntilLoaded(manager)
        await manager.flush()

        let reopened = SettingsManager(storageURL: url, saveDelay: 10)
        try await waitUntilLoaded(reopened)
        XCTAssertEqual(reopened.desiredRoute(for: identity), .device(uid: "early-speaker"))
    }

    func testUnreadablePerAppFileEntersReadOnlyMode() async throws {
        guard geteuid() != 0 else {
            throw XCTSkip("root can read chmod 000 files")
        }
        let directory = try makeTemporaryDirectory()
        let url = directory.appendingPathComponent("perapp.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let original = Data("{\"version\":2,\"routePreferences\":{}}".utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        let manager = SettingsManager(storageURL: url, saveDelay: 0)
        try await waitUntilLoaded(manager)
        XCTAssertTrue(manager.isPerAppStoreReadOnly)
        XCTAssertNotNil(manager.perAppPersistenceError)

        manager.setDeviceAlias("Should Not Overwrite", for: "speaker")
        await manager.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testFlushBeforeLoadDoesNotOverwriteExistingFile() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("perapp.json")
        let identity = TestFixture.identity("com.example.existing")

        let writer = SettingsManager(storageURL: url, saveDelay: 10)
        try await waitUntilLoaded(writer)
        writer.setDesiredRoute(.device(uid: "existing-speaker"), for: identity)
        writer.setDeviceAlias("Keep Me", for: "existing-speaker")
        await writer.flush()

        let manager = SettingsManager(storageURL: url, saveDelay: 10)
        await manager.flush()
        XCTAssertTrue(manager.isPerAppStoreLoaded)
        XCTAssertEqual(manager.desiredRoute(for: identity), .device(uid: "existing-speaker"))
        XCTAssertEqual(manager.deviceAlias(for: "  existing-speaker  "), "Keep Me")
    }

    func testPreLoadDeletionTombstonesRemoveStoredItems() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("perapp.json")
        let identity = TestFixture.identity("com.example.tombstone")

        let writer = SettingsManager(storageURL: url, saveDelay: 10)
        try await waitUntilLoaded(writer)
        writer.pinApp(
            identity.persistenceKey,
            info: PinnedAppInfo(
                persistenceIdentifier: identity.persistenceKey,
                displayName: "App",
                bundleID: identity.bundleID
            )
        )
        writer.ignoreApp(
            identity.persistenceKey,
            info: IgnoredAppInfo(
                persistenceIdentifier: identity.persistenceKey,
                displayName: "App",
                bundleID: identity.bundleID
            )
        )
        writer.setDeviceAlias("Old Alias", for: "speaker-1")
        await writer.flush()

        let reopened = SettingsManager(storageURL: url, saveDelay: 10)
        reopened.unpinApp(identity.persistenceKey)
        reopened.unignoreApp(identity.persistenceKey)
        reopened.setDeviceAlias("", for: "speaker-1")
        try await waitUntilLoaded(reopened)
        XCTAssertFalse(reopened.isPinned(identity.persistenceKey))
        XCTAssertFalse(reopened.isIgnored(identity.persistenceKey))
        XCTAssertNil(reopened.deviceAlias(for: "speaker-1"))
    }

    func testAtomicJSONFileRejectsSymlinkAndOversizedFile() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target.json")
        let link = directory.appendingPathComponent("link.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try AtomicJSONFile.readBoundedRegularFile(at: link, maxBytes: 1024))
        let large = directory.appendingPathComponent("large.json")
        try Data(repeating: 0x20, count: 128).write(to: large)
        XCTAssertThrowsError(try AtomicJSONFile.readBoundedRegularFile(at: large, maxBytes: 64))
    }

    func testUnknownAppSettingsLogLevelPreservesOtherFields() throws {
        let payload = Data(
            """
            {"launchOnStartup":true,"showDeviceDisconnectAlerts":false,"logLevel":999}
            """.utf8
        )
        let decoded = try JSONDecoder().decode(AppSettings.self, from: payload)
        XCTAssertTrue(decoded.launchOnStartup)
        XCTAssertFalse(decoded.showDeviceDisconnectAlerts)
        XCTAssertEqual(decoded.logLevel, .info)
    }

    private func waitUntilLoaded(_ manager: SettingsManager) async throws {
        for _ in 0..<300 {
            if manager.isPerAppStoreLoaded {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("settings store did not finish loading")
    }
}

@MainActor
final class PanoramaGroupConfigurationStoreTests: XCTestCase {
    func testPreLoadMutationMergesWithStoredMembers() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("panorama-group.json")

        let stored = PanoramaGroupConfiguration(members: [
            PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-a"), manualDelayMilliseconds: 10),
            PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-b"), manualDelayMilliseconds: 20),
        ])
        let initialStore = PanoramaGroupConfigurationStore(storageURL: url)
        try await waitUntilLoaded(initialStore)
        initialStore.save(stored)
        try await waitUntil { FileManager.default.fileExists(atPath: url.path) }

        let reloaded = PanoramaGroupConfigurationStore(storageURL: url)
        reloaded.save(
            PanoramaGroupConfiguration(members: [
                PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-a"), manualDelayMilliseconds: 50),
                PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-c"), manualDelayMilliseconds: 30),
            ])
        )
        try await waitUntilLoaded(reloaded)

        XCTAssertEqual(
            reloaded.configuration.members,
            [
                PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-a"), manualDelayMilliseconds: 50),
                PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-b"), manualDelayMilliseconds: 20),
                PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-c"), manualDelayMilliseconds: 30),
            ]
        )
    }

    func testSaveFailureSurfacesPersistenceErrorAndRetryClears() async throws {
        guard geteuid() != 0 else {
            throw XCTSkip("root can write chmod 500 directories")
        }
        let directory = try makeTemporaryDirectory()
        let lockedDir = directory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: lockedDir.path
            )
            try? FileManager.default.removeItem(at: directory)
        }
        let url = lockedDir.appendingPathComponent("panorama-group.json")
        let store = PanoramaGroupConfigurationStore(storageURL: url)
        try await waitUntilLoaded(store)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: lockedDir.path
        )
        let config = PanoramaGroupConfiguration(members: [
            PanoramaGroupMember(endpointID: .macDevice(uid: "speaker-a"), manualDelayMilliseconds: 15),
        ])
        store.save(config)
        try await waitUntil { store.persistenceError != nil }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: lockedDir.path
        )
        store.retryPersistence()
        try await waitUntil {
            store.persistenceError == nil && FileManager.default.fileExists(atPath: url.path)
        }
        XCTAssertEqual(try posixPermissions(at: url), 0o600)
    }

    func testCorruptPanoramaFileIsQuarantinedWith0600Permissions() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("panorama-group.json")
        try Data("{not valid json".utf8).write(to: url)

        let store = PanoramaGroupConfigurationStore(storageURL: url)
        try await waitUntilLoaded(store)
        XCTAssertFalse(store.isReadOnly)
        XCTAssertNotNil(store.persistenceError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        let quarantined = try XCTUnwrap(entries.first { $0.lastPathComponent.contains(".corrupt-") })
        XCTAssertEqual(try posixPermissions(at: quarantined), 0o600)
    }

    private func waitUntilLoaded(_ store: PanoramaGroupConfigurationStore) async throws {
        try await waitUntil { store.isLoaded }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition was not satisfied in time")
    }
}

private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "AudioSwitchHarnessTests-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    return directory
}

private func posixPermissions(at url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
}
