import Foundation

private struct PanoramaGroupFileRecord: Codable, Sendable {
    static let currentVersion = 1
    let version: Int
    let configuration: PanoramaGroupConfiguration
}

private struct PanoramaGroupFileHeader: Decodable {
    let version: Int
}

private struct PanoramaGroupLoadResult: Sendable {
    let record: PanoramaGroupFileRecord?
    let isReadOnly: Bool
    let error: String?
}

private actor PanoramaGroupPersistence {
    private let url: URL

    init(url: URL) {
        self.url = url
    }

    func load() -> PanoramaGroupLoadResult {
        let data: Data
        do {
            guard let loadedData = try AtomicJSONFile.readBoundedRegularFile(at: url) else {
                return PanoramaGroupLoadResult(record: nil, isReadOnly: false, error: nil)
            }
            data = loadedData
        } catch {
            return PanoramaGroupLoadResult(
                record: nil,
                isReadOnly: true,
                error: "无法读取全景组配置；为保护原文件，当前已禁止保存。\(error.localizedDescription)"
            )
        }

        guard let header = try? JSONDecoder().decode(PanoramaGroupFileHeader.self, from: data),
              header.version >= 0 else {
            return quarantineCorruptFile()
        }

        if header.version > PanoramaGroupFileRecord.currentVersion {
            let compatibleRecord = try? JSONDecoder().decode(PanoramaGroupFileRecord.self, from: data)
            return PanoramaGroupLoadResult(
                record: compatibleRecord,
                isReadOnly: true,
                error: "此全景组配置由较新版本创建（格式版本 \(header.version)）。当前版本已只读打开，不会覆盖原文件。"
            )
        }

        guard let record = try? JSONDecoder().decode(PanoramaGroupFileRecord.self, from: data) else {
            return quarantineCorruptFile()
        }
        return PanoramaGroupLoadResult(record: record, isReadOnly: false, error: nil)
    }

    private func quarantineCorruptFile() -> PanoramaGroupLoadResult {
        do {
            let quarantineURL = try AtomicJSONFile.quarantine(url: url)
            return PanoramaGroupLoadResult(
                record: nil,
                isReadOnly: false,
                error: "全景组文件已损坏，已隔离为 \(quarantineURL.lastPathComponent)"
            )
        } catch {
            return PanoramaGroupLoadResult(
                record: nil,
                isReadOnly: true,
                error: "全景组文件无法读取且未能隔离；为保护原文件，当前已禁止保存。\(error.localizedDescription)"
            )
        }
    }

    func save(_ record: PanoramaGroupFileRecord) -> String? {
        AtomicJSONFile.write(record, to: url, backupFileName: "panorama-group.backup.json")
    }
}

/// Main actor owns the live snapshot; all JSON and filesystem work is
/// serialized by `PanoramaGroupPersistence` away from UI and audio control.
@MainActor
final class PanoramaGroupConfigurationStore {
    private let persistence: PanoramaGroupPersistence
    private var persistenceTask: Task<String?, Never>?
    private var saveGeneration: UInt64 = 0
    private var hasLocalMutationBeforeLoad = false
    private var preLoadUpsertedMembers: [PanoramaEndpointID: PanoramaGroupMember] = [:]
    private var preLoadRemovedIDs: Set<PanoramaEndpointID> = []
    private(set) var isReadOnly = false
    private(set) var configuration = PanoramaGroupConfiguration(members: [])
    private(set) var isLoaded = false
    private(set) var persistenceError: String? {
        didSet { onPersistenceErrorChanged?(persistenceError) }
    }
    var onPersistenceErrorChanged: ((String?) -> Void)? {
        didSet { onPersistenceErrorChanged?(persistenceError) }
    }
    var onLoaded: (() -> Void)? {
        didSet { if isLoaded { onLoaded?() } }
    }

    init(storageURL: URL) {
        persistence = PanoramaGroupPersistence(url: storageURL)
        Task { [weak self, persistence] in
            let result = await persistence.load()
            guard let self else { return }
            let hadLocalMutationBeforeLoad = self.hasLocalMutationBeforeLoad
            let upserted = self.preLoadUpsertedMembers
            let removed = self.preLoadRemovedIDs
            let preLoadOrder = self.configuration.members.map(\.endpointID)
            self.isReadOnly = result.isReadOnly
            if let record = result.record {
                if result.isReadOnly || !hadLocalMutationBeforeLoad {
                    self.configuration = record.configuration
                } else {
                    self.configuration = Self.applyingPreLoadMutations(
                        to: record.configuration,
                        upserted: upserted,
                        removed: removed,
                        order: preLoadOrder
                    )
                }
            }
            self.persistenceError = result.error
            self.isLoaded = true
            self.hasLocalMutationBeforeLoad = false
            self.preLoadUpsertedMembers.removeAll()
            self.preLoadRemovedIDs.removeAll()
            self.onLoaded?()
            if hadLocalMutationBeforeLoad, !self.isReadOnly {
                self.persist(self.configuration)
            }
        }
    }

    static var defaultStorageURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("音频切换", isDirectory: true)
            .appendingPathComponent("panorama-group.json")
    }

    func save(_ configuration: PanoramaGroupConfiguration) {
        guard !isReadOnly else { return }
        let previousIDs = Set(self.configuration.members.map(\.endpointID))
        self.configuration = configuration
        guard isLoaded else {
            hasLocalMutationBeforeLoad = true
            let currentIDs = Set(configuration.members.map(\.endpointID))
            for removedID in previousIDs.subtracting(currentIDs) {
                preLoadRemovedIDs.insert(removedID)
                preLoadUpsertedMembers.removeValue(forKey: removedID)
            }
            for member in configuration.members {
                preLoadUpsertedMembers[member.endpointID] = member
                preLoadRemovedIDs.remove(member.endpointID)
            }
            return
        }
        persist(configuration)
    }

    func retryPersistence() {
        guard !isReadOnly, isLoaded else { return }
        persist(configuration)
    }

    private func persist(_ configuration: PanoramaGroupConfiguration) {
        let record = PanoramaGroupFileRecord(
            version: PanoramaGroupFileRecord.currentVersion,
            configuration: configuration
        )
        saveGeneration &+= 1
        let generation = saveGeneration
        let previous = persistenceTask
        let persistence = self.persistence
        let task = Task.detached(priority: .utility) {
            _ = await previous?.value
            return await persistence.save(record)
        }
        persistenceTask = task
        Task { @MainActor [weak self] in
            let error = await task.value
            guard let self, self.saveGeneration == generation else { return }
            self.persistenceError = error
        }
    }

    private static func applyingPreLoadMutations(
        to stored: PanoramaGroupConfiguration,
        upserted: [PanoramaEndpointID: PanoramaGroupMember],
        removed: Set<PanoramaEndpointID>,
        order: [PanoramaEndpointID]
    ) -> PanoramaGroupConfiguration {
        var members = stored.members.filter { !removed.contains($0.endpointID) }
        for endpointID in order {
            guard let localMember = upserted[endpointID] else { continue }
            if let index = members.firstIndex(where: { $0.endpointID == endpointID }) {
                members[index] = localMember
            } else {
                members.append(localMember)
            }
        }
        return PanoramaGroupConfiguration(members: members)
    }
}
