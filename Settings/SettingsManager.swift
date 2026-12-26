import Foundation
import Dispatch
import os

/// 所有按应用存储的持久化数据，序列化为单个 JSON 文件以支持原子写入。
/// version 用于在升级时自动迁移旧数据，避免因结构变更导致数据丢失。
private struct PerAppStore: Codable, Sendable {
    /// 数据格式版本号。当前版本 == 4。设备别名为可选字段，旧 v4 文件可直接读取。
    static let currentVersion = 4
    var version: Int = PerAppStore.currentVersion
    var pinned: [String: PinnedAppInfo] = [:]
    var ignored: [String: IgnoredAppInfo] = [:]
    var devicePriority: [String] = []
    var deviceAliases: [String: String] = [:]
    var routePreferences: [String: RoutePreferenceRecord] = [:]
    /// The recovery destination for a panorama group that loses every
    /// endpoint. It is intentionally separate from the desired route, which
    /// can remain `.panoramaGroup` while this preserves the user's last
    /// confirmed single-device choice.
    var lastSuccessfulSingleDeviceUIDs: [String: String] = [:]

    private enum CodingKeys: String, CodingKey {
        case version, pinned, ignored, devicePriority, deviceAliases, routePreferences, lastSuccessfulSingleDeviceUIDs
    }

    init(
        version: Int = PerAppStore.currentVersion,
        pinned: [String: PinnedAppInfo] = [:],
        ignored: [String: IgnoredAppInfo] = [:],
        devicePriority: [String] = [],
        deviceAliases: [String: String] = [:],
        routePreferences: [String: RoutePreferenceRecord] = [:],
        lastSuccessfulSingleDeviceUIDs: [String: String] = [:]
    ) {
        self.version = version
        self.pinned = pinned
        self.ignored = ignored
        self.devicePriority = devicePriority
        self.deviceAliases = deviceAliases
        self.routePreferences = routePreferences
        self.lastSuccessfulSingleDeviceUIDs = lastSuccessfulSingleDeviceUIDs
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        pinned = try values.decodeIfPresent([String: PinnedAppInfo].self, forKey: .pinned) ?? [:]
        ignored = try values.decodeIfPresent([String: IgnoredAppInfo].self, forKey: .ignored) ?? [:]
        devicePriority = try values.decodeIfPresent([String].self, forKey: .devicePriority) ?? []
        deviceAliases = try values.decodeIfPresent([String: String].self, forKey: .deviceAliases) ?? [:]
        routePreferences = try values.decodeIfPresent([String: RoutePreferenceRecord].self, forKey: .routePreferences) ?? [:]
        lastSuccessfulSingleDeviceUIDs = try values.decodeIfPresent([String: String].self, forKey: .lastSuccessfulSingleDeviceUIDs) ?? [:]
    }

    func applying(
        local: PerAppStore,
        removedPinned: Set<String>,
        removedIgnored: Set<String>,
        removedAliases: Set<String>
    ) -> PerAppStore {
        var merged = self
        for key in removedPinned { merged.pinned.removeValue(forKey: key) }
        for key in removedIgnored { merged.ignored.removeValue(forKey: key) }
        for key in removedAliases { merged.deviceAliases.removeValue(forKey: key) }
        merged.pinned.merge(local.pinned) { _, new in new }
        merged.ignored.merge(local.ignored) { _, new in new }
        merged.deviceAliases.merge(local.deviceAliases) { _, new in new }
        merged.routePreferences.merge(local.routePreferences) { _, new in new }
        merged.lastSuccessfulSingleDeviceUIDs.merge(local.lastSuccessfulSingleDeviceUIDs) { _, new in new }
        if !local.devicePriority.isEmpty { merged.devicePriority = local.devicePriority }
        return merged
    }
}

private struct PerAppStoreLoadResult: Sendable {
    let store: PerAppStore
    let isReadOnly: Bool
    let didMigrate: Bool
}

private struct LegacyPerAppStore: Codable, Sendable {
    var pinned: [String: PinnedAppInfo] = [:]
    var ignored: [String: IgnoredAppInfo] = [:]
    var devicePriority: [String] = []
}

private actor PerAppStorePersistence {
    private let url: URL

    init(url: URL) {
        self.url = url
    }

    func load() -> (PerAppStoreLoadResult?, String?) {
        do {
            guard let data = try AtomicJSONFile.readBoundedRegularFile(at: url) else {
                return (nil, nil)
            }
            if let result = Self.decode(data) { return (result, nil) }
            let quarantineURL = try AtomicJSONFile.quarantine(url: url)
            return (nil, "设置文件已损坏，已隔离为 \(quarantineURL.lastPathComponent)")
        } catch {
            return (
                PerAppStoreLoadResult(
                    store: PerAppStore(),
                    isReadOnly: true,
                    didMigrate: false
                ),
                error.localizedDescription
            )
        }
    }

    func save(_ store: PerAppStore) -> String? {
        AtomicJSONFile.write(store, to: url, backupFileName: "perapp.backup.json")
    }

    private static func decode(_ data: Data) -> PerAppStoreLoadResult? {
        if let store = try? JSONDecoder().decode(PerAppStore.self, from: data) {
            guard store.version >= 0 else { return nil }
            if store.version == PerAppStore.currentVersion {
                return PerAppStoreLoadResult(store: store, isReadOnly: false, didMigrate: false)
            }
            if store.version > PerAppStore.currentVersion {
                return PerAppStoreLoadResult(store: store, isReadOnly: true, didMigrate: false)
            }
            var migrated = store
            migrated.version = PerAppStore.currentVersion
            return PerAppStoreLoadResult(store: migrated, isReadOnly: false, didMigrate: true)
        }
        guard let legacy = try? JSONDecoder().decode(LegacyPerAppStore.self, from: data) else {
            return nil
        }
        return PerAppStoreLoadResult(
            store: PerAppStore(
                pinned: legacy.pinned,
                ignored: legacy.ignored,
                devicePriority: legacy.devicePriority
            ),
            isReadOnly: false,
            didMigrate: true
        )
    }
}

@Observable
@MainActor
final class SettingsManager {
    private let logger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "Settings")
    private let perAppStoreURL: URL
    private let saveDelay: TimeInterval
    private let persistence: PerAppStorePersistence

    var appSettings: AppSettings {
        didSet {
            guard appSettings != oldValue else { return }
            saveAppSettings()
        }
    }

    // MARK: - 设置数据

    private var store = PerAppStore()
    /// A newer on-disk schema is preserved verbatim until a compatible app can
    /// open it. No user interaction in this version may overwrite it.
    private(set) var isPerAppStoreReadOnly = false
    /// Disk failures never roll back an already-committed audio transaction;
    /// callers can present this state as "not saved" instead.
    private(set) var perAppPersistenceError: String?

    /// savePerApp 的防抖工作项
    private var savePerAppTask: Task<Void, Never>?
    /// 初始异步加载任务；flush 必须先等待它完成，避免用空初始态覆盖磁盘文件。
    private var loadTask: Task<Void, Never>?
    /// 所有落盘任务按创建顺序串行化，flush 等待到最新快照真正写完。
    private var persistenceTask: Task<String?, Never>?
    private var saveGeneration: UInt64 = 0
    private var hasLocalMutationsBeforeLoad = false
    private var preLoadRemovedPinned: Set<String> = []
    private var preLoadRemovedIgnored: Set<String> = []
    private var preLoadRemovedAliases: Set<String> = []
    private(set) var isPerAppStoreLoaded = false
    var onPerAppStoreLoaded: (() -> Void)? {
        didSet {
            if isPerAppStoreLoaded { onPerAppStoreLoaded?() }
        }
    }

    // MARK: - 存储路径

    private static var defaultPerAppStoreURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("音频切换", isDirectory: true)
            .appendingPathComponent("perapp.json")
    }

    init(storageURL: URL? = nil, saveDelay: TimeInterval = 0.3) {
        self.perAppStoreURL = storageURL ?? Self.defaultPerAppStoreURL
        self.saveDelay = max(0, saveDelay)
        self.persistence = PerAppStorePersistence(url: self.perAppStoreURL)
        self.appSettings = Self.loadAppSettings()
        loadTask = Task { [weak self, persistence] in
            let (loaded, error) = await persistence.load()
            guard let self else { return }
            if let loaded {
                self.store = loaded.isReadOnly
                    ? loaded.store
                    : loaded.store.applying(
                        local: self.hasLocalMutationsBeforeLoad ? self.store : PerAppStore(),
                        removedPinned: self.preLoadRemovedPinned,
                        removedIgnored: self.preLoadRemovedIgnored,
                        removedAliases: self.preLoadRemovedAliases
                    )
                self.isPerAppStoreReadOnly = loaded.isReadOnly
                if loaded.isReadOnly {
                    Log.warning(self.logger, "检测到更高版本或不可读的 per-app 设置，以只读模式打开")
                } else if loaded.didMigrate || self.hasLocalMutationsBeforeLoad {
                    self.persistCurrentStore()
                }
            } else if self.hasLocalMutationsBeforeLoad {
                self.persistCurrentStore()
            }
            self.hasLocalMutationsBeforeLoad = false
            self.preLoadRemovedPinned.removeAll()
            self.preLoadRemovedIgnored.removeAll()
            self.preLoadRemovedAliases.removeAll()
            self.perAppPersistenceError = error
            self.isPerAppStoreLoaded = true
            self.onPerAppStoreLoaded?()
        }
    }

    // MARK: - 稳定逐应用路由偏好

    /// Returns only a record that satisfies the on-disk wire-format invariants.
    /// Invalid records remain in the source file for diagnosis and are not
    /// silently replaced by an empty configuration.
    func routePreference(for identity: AppIdentity) -> RoutePreferenceRecord? {
        guard let record = store.routePreferences[identity.persistenceKey],
              record.validatedDesiredRoute() != nil else {
            return nil
        }
        return record
    }

    func desiredRoute(for identity: AppIdentity) -> DesiredRoute {
        routePreference(for: identity)?.validatedDesiredRoute() ?? .followSystemDefault
    }

    /// Persists an explicit user choice. Callers must invoke this only after a
    /// future route transaction has committed; this legacy manager does not
    /// perform audio routing itself.
    func setDesiredRoute(_ route: DesiredRoute, for identity: AppIdentity) {
        store.routePreferences[identity.persistenceKey] = RoutePreferenceRecord(desiredRoute: route)
        savePerApp()
    }

    func lastSuccessfulSingleDeviceRoute(for identity: AppIdentity) -> String? {
        let uid = store.lastSuccessfulSingleDeviceUIDs[identity.persistenceKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return uid?.isEmpty == false ? uid : nil
    }

    func setLastSuccessfulSingleDeviceRoute(uid: String, for identity: AppIdentity) {
        let normalized = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        store.lastSuccessfulSingleDeviceUIDs[identity.persistenceKey] = normalized
        savePerApp()
    }

    // MARK: - 固定和忽略

    func pinApp(_ identifier: String, info: PinnedAppInfo) {
        if !isPerAppStoreLoaded {
            preLoadRemovedPinned.remove(identifier)
        }
        store.pinned[identifier] = info
        savePerApp()
    }
    func unpinApp(_ identifier: String) {
        if !isPerAppStoreLoaded {
            preLoadRemovedPinned.insert(identifier)
        }
        store.pinned.removeValue(forKey: identifier)
        savePerApp()
    }
    func isPinned(_ identifier: String) -> Bool { store.pinned[identifier] != nil }
    func getPinnedAppInfo() -> [PinnedAppInfo] { Array(store.pinned.values) }

    func ignoreApp(_ identifier: String, info: IgnoredAppInfo) {
        if !isPerAppStoreLoaded {
            preLoadRemovedIgnored.remove(identifier)
        }
        store.ignored[identifier] = info
        savePerApp()
    }
    func unignoreApp(_ identifier: String) {
        if !isPerAppStoreLoaded {
            preLoadRemovedIgnored.insert(identifier)
        }
        store.ignored.removeValue(forKey: identifier)
        savePerApp()
    }
    func isIgnored(_ identifier: String) -> Bool { store.ignored[identifier] != nil }

    // MARK: - 输出设备别名

    func deviceAlias(for uid: String) -> String? {
        let normalizedUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedUID.isEmpty else { return nil }
        let alias = store.deviceAliases[normalizedUID]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return alias?.isEmpty == false ? alias : nil
    }

    /// An empty alias restores the device's hardware-provided display name.
    func setDeviceAlias(_ alias: String, for uid: String) {
        let normalizedUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedUID.isEmpty else { return }

        let normalizedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedAlias.isEmpty {
            if !isPerAppStoreLoaded {
                preLoadRemovedAliases.insert(normalizedUID)
            }
            store.deviceAliases.removeValue(forKey: normalizedUID)
        } else {
            if !isPerAppStoreLoaded {
                preLoadRemovedAliases.remove(normalizedUID)
            }
            store.deviceAliases[normalizedUID] = String(normalizedAlias.prefix(32))
        }
        savePerApp()
    }

    // MARK: - 持久化（基于文件的原子写入）

    private static func loadAppSettings() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: "appSettings") else {
            return AppSettings()
        }
        do {
            return try JSONDecoder().decode(AppSettings.self, from: data)
        } catch {
            Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "Settings")
                .warning("AppSettings 解码失败，已回退默认设置")
            return AppSettings()
        }
    }

    private func saveAppSettings() {
        guard let data = try? JSONEncoder().encode(appSettings) else { return }
        UserDefaults.standard.set(data, forKey: "appSettings")
    }

    private func savePerApp() {
        guard !isPerAppStoreReadOnly else { return }
        if !isPerAppStoreLoaded {
            hasLocalMutationsBeforeLoad = true
            return
        }
        savePerAppTask?.cancel()
        savePerAppTask = Task { [weak self] in
            guard let self else { return }
            if self.saveDelay > 0 {
                try? await Task.sleep(for: .seconds(self.saveDelay))
            }
            guard !Task.isCancelled else { return }
            self.persistCurrentStore()
        }
    }

    func flush() async {
        savePerAppTask?.cancel()
        savePerAppTask = nil
        if let loadTask {
            await loadTask.value
        }
        guard !isPerAppStoreReadOnly else { return }
        saveGeneration &+= 1
        let generation = saveGeneration
        let task = enqueuePersistence(store)
        let error = await task.value
        if saveGeneration == generation {
            perAppPersistenceError = error
        }
    }

    /// 通过 `AtomicJSONFile.write` 执行 mkstemp + fsync + POSIX rename 原子替换。
    private func persistCurrentStore() {
        guard !isPerAppStoreReadOnly else { return }
        saveGeneration &+= 1
        let generation = saveGeneration
        let task = enqueuePersistence(store)
        Task { @MainActor [weak self] in
            let error = await task.value
            guard let self, self.saveGeneration == generation else { return }
            self.perAppPersistenceError = error
            if let error {
                Log.error(self.logger, "持久化 per-app 设置失败: \(error)")
            }
        }
    }

    private func enqueuePersistence(_ snapshot: PerAppStore) -> Task<String?, Never> {
        let previous = persistenceTask
        let persistence = self.persistence
        let task = Task.detached(priority: .utility) {
            _ = await previous?.value
            return await persistence.save(snapshot)
        }
        persistenceTask = task
        return task
    }
}

struct IgnoredAppInfo: Codable, Equatable, Sendable {
    let persistenceIdentifier: String
    let displayName: String
    let bundleID: String?
}
