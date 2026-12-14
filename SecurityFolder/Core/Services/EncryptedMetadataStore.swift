import Foundation

enum EncryptedMetadataStoreError: LocalizedError {
    case invalidManifest

    var errorDescription: String? {
        switch self {
        case .invalidManifest:
            return String(localized: "元数据索引已损坏，无法读取。")
        }
    }
}

struct SpaceMetadataSnapshot {
    let albums: [VaultAlbum]
    let items: [VaultItem]
}

final class EncryptedMetadataStore {
    nonisolated static let shared = EncryptedMetadataStore()

    private let fileManager = FileManager.default
    private let cryptoService = VaultCryptoService.shared
    private let customDocumentsDirectory: URL?

    init(documentsDirectory: URL? = nil) {
        self.customDocumentsDirectory = documentsDirectory
    }

    func loadSnapshot(for space: VaultSpaceKind) throws -> SpaceMetadataSnapshot {
        let manifestURL = manifestURL(for: space)
        guard fileManager.fileExists(atPath: manifestURL.path(percentEncoded: false)) else {
            return SpaceMetadataSnapshot(albums: defaultAlbums(for: space), items: [])
        }

        guard try cryptoService.isEncryptedVaultFile(at: manifestURL) else {
            throw EncryptedMetadataStoreError.invalidManifest
        }

        let manifestData = try cryptoService.decryptedData(forEncryptedFileAt: manifestURL, space: space)
        let manifest = try JSONDecoder.metadataDecoder.decode(EncryptedMetadataManifest.self, from: manifestData)
        let (snapshot, didRewriteSpacePrefix) = try buildSnapshot(from: manifest, for: space)
        if didRewriteSpacePrefix {
            try? saveSnapshot(space: space, albums: snapshot.albums, items: snapshot.items)
        }
        return snapshot
    }

    func saveSnapshot(space: VaultSpaceKind, albums: [VaultAlbum], items: [VaultItem]) throws {
        let manifest = EncryptedMetadataManifest(
            version: 1,
            albums: albums.map { album in
                EncryptedAlbumRecord(
                    id: album.id,
                    name: album.name,
                    kindRawValue: album.kindRawValue,
                    coverItemID: album.coverItemID,
                    coverImageRelativePath: album.coverImageRelativePath,
                    coverSymbolName: album.coverSymbolName,
                    sortOptionRawValue: album.sortOptionRawValue,
                    customOrderedItemIDs: album.customOrderedUUIDs,
                    showsCover: album.showsCover,
                    libraryOrderIndex: album.libraryOrderIndex,
                    colorRawValue: album.colorRawValue
                )
            },
            items: items.map { item in
                EncryptedItemRecord(
                    id: item.id,
                    name: item.name,
                    createdAt: item.createdAt,
                    importedAt: item.importedAt,
                    lastExportedAt: item.lastExportedAt,
                    originalCapturedAt: item.originalCapturedAt,
                    updatedAt: item.updatedAt,
                    videoDuration: item.videoDuration,
                    mediaKindRawValue: item.mediaKindRawValue,
                    isInTrash: item.isInTrash,
                    isArchived: item.isArchived,
                    isStrongProtected: item.isStrongProtected,
                    relativePath: item.relativePath,
                    originalFilename: item.originalFilename,
                    contentTypeIdentifier: item.contentTypeIdentifier,
                    locationLatitude: item.locationLatitude,
                    locationLongitude: item.locationLongitude,
                    albumIDs: item.albums.map(\.id),
                    livePhotoCompanionRelativePath: item.livePhotoCompanionRelativePath,
                    trashedAt: item.trashedAt
                )
            }
        )

        let manifestData = try JSONEncoder.metadataEncoder.encode(manifest)
        try ensureDirectoryExists(manifestURL(for: space).deletingLastPathComponent())
        try cryptoService.encryptPlaintextData(manifestData, to: manifestURL(for: space), space: space)
    }

    private func buildSnapshot(
        from manifest: EncryptedMetadataManifest,
        for space: VaultSpaceKind
    ) throws -> (snapshot: SpaceMetadataSnapshot, didRewriteSpacePrefix: Bool) {
        guard manifest.version == 1 else {
            throw EncryptedMetadataStoreError.invalidManifest
        }

        let currentPrefix = space == .spaceA ? "VaultStorage/Space_A/" : "VaultStorage/Space_B/"
        let otherPrefix = space == .spaceA ? "VaultStorage/Space_B/" : "VaultStorage/Space_A/"
        var didRewriteSpacePrefix = false

        let albums = manifest.albums.map { record in
            let normalizedCoverPath = record.coverImageRelativePath.map {
                normalizeSpacePrefix(
                    $0,
                    currentPrefix: currentPrefix,
                    otherPrefix: otherPrefix,
                    didRewrite: &didRewriteSpacePrefix
                )
            }
            return VaultAlbum(
                id: record.id,
                name: record.name,
                kind: MediaAlbumKind(rawValue: record.kindRawValue) ?? .custom,
                space: space,
                coverItemID: record.coverItemID,
                coverImageRelativePath: normalizedCoverPath,
                coverSymbolName: record.coverSymbolName,
                sortOption: AlbumSortOption(rawValue: record.sortOptionRawValue) ?? .newestFirst,
                customOrderedItemIDs: record.customOrderedItemIDs,
                showsCover: record.showsCover,
                libraryOrderIndex: record.libraryOrderIndex,
                colorRawValue: record.colorRawValue
            )
        }
        var seenAlbumIDs = Set<UUID>()
        let uniqueAlbums = albums.filter { seenAlbumIDs.insert($0.id).inserted }
        let albumsByID = Dictionary(uniqueAlbums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let items = manifest.items.map { record in
            let normalizedRelativePath = normalizeSpacePrefix(
                record.relativePath,
                currentPrefix: currentPrefix,
                otherPrefix: otherPrefix,
                didRewrite: &didRewriteSpacePrefix
            )
            let normalizedCompanionPath = record.livePhotoCompanionRelativePath.map {
                normalizeSpacePrefix(
                    $0,
                    currentPrefix: currentPrefix,
                    otherPrefix: otherPrefix,
                    didRewrite: &didRewriteSpacePrefix
                )
            }
            return VaultItem(
                id: record.id,
                name: record.name,
                createdAt: record.createdAt,
                importedAt: record.importedAt,
                lastExportedAt: record.lastExportedAt,
                originalCapturedAt: record.originalCapturedAt,
                updatedAt: record.updatedAt,
                mediaKind: MediaKind(rawValue: record.mediaKindRawValue) ?? .photo,
                space: space,
                isInTrash: record.isInTrash,
                isArchived: record.isArchived,
                isStrongProtected: record.isStrongProtected,
                relativePath: normalizedRelativePath,
                originalFilename: record.originalFilename,
                contentTypeIdentifier: record.contentTypeIdentifier,
                locationLatitude: record.locationLatitude,
                locationLongitude: record.locationLongitude,
                albums: record.albumIDs.compactMap { albumsByID[$0] },
                livePhotoCompanionRelativePath: normalizedCompanionPath,
                videoDuration: record.videoDuration,
                // Items trashed before trashedAt existed fall back to their last update time.
                trashedAt: record.trashedAt ?? (record.isInTrash ? record.updatedAt : nil)
            )
        }

        let itemsByAlbumID = Dictionary(grouping: items.flatMap { item in
            item.albums.map { ($0.id, item) }
        }, by: \.0)
        for album in uniqueAlbums {
            album.items = itemsByAlbumID[album.id]?.map(\.1) ?? []
        }

        let snapshot = SpaceMetadataSnapshot(albums: normalizedAlbums(uniqueAlbums, for: space), items: items)
        return (snapshot, didRewriteSpacePrefix)
    }

    private func normalizeSpacePrefix(
        _ path: String,
        currentPrefix: String,
        otherPrefix: String,
        didRewrite: inout Bool
    ) -> String {
        guard path.hasPrefix(otherPrefix) else {
            return path
        }
        didRewrite = true
        return currentPrefix + path.dropFirst(otherPrefix.count)
    }

    private func normalizedAlbums(_ albums: [VaultAlbum], for space: VaultSpaceKind) -> [VaultAlbum] {
        let existingKinds = Set(albums.map(\.kind))
        let defaults = defaultAlbums(for: space).filter { !existingKinds.contains($0.kind) }
        return albums + defaults
    }

    private func defaultAlbums(for space: VaultSpaceKind) -> [VaultAlbum] {
        [
            VaultAlbum(name: MediaAlbumKind.allPhotos.systemDisplayName ?? "All Photos", kind: .allPhotos, space: space, libraryOrderIndex: 0),
            VaultAlbum(name: MediaAlbumKind.allVideos.systemDisplayName ?? "All Videos", kind: .allVideos, space: space, libraryOrderIndex: 1),
            VaultAlbum(name: MediaAlbumKind.archive.systemDisplayName ?? "Archive", kind: .archive, space: space, libraryOrderIndex: 10_001),
            VaultAlbum(name: MediaAlbumKind.trash.systemDisplayName ?? "Trash", kind: .trash, space: space, libraryOrderIndex: 10_000),
        ]
    }

    private func manifestURL(for space: VaultSpaceKind) -> URL {
        let directoryName = space == .spaceA ? "Space_A" : "Space_B"
        return documentsDirectory
            .appendingPathComponent("VaultStorage")
            .appendingPathComponent(directoryName)
            .appendingPathComponent("metadata.manifest")
    }

    private var documentsDirectory: URL {
        customDocumentsDirectory ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func ensureDirectoryExists(_ url: URL) throws {
        if !fileManager.fileExists(atPath: url.path(percentEncoded: false)) {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        excludeFromBackup(documentsDirectory.appendingPathComponent("VaultStorage", isDirectory: true))
        excludeFromBackup(url)
    }

    private func excludeFromBackup(_ url: URL) {
        var resourceURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? resourceURL.setResourceValues(values)
    }
}

private struct EncryptedMetadataManifest: Codable {
    let version: Int
    let albums: [EncryptedAlbumRecord]
    let items: [EncryptedItemRecord]
}

private struct EncryptedAlbumRecord: Codable {
    let id: UUID
    let name: String
    let kindRawValue: String
    let coverItemID: UUID?
    let coverImageRelativePath: String?
    let coverSymbolName: String?
    let sortOptionRawValue: String
    let customOrderedItemIDs: [UUID]
    let showsCover: Bool
    let libraryOrderIndex: Int
    let colorRawValue: String?
}

private struct EncryptedItemRecord: Codable {
    let id: UUID
    let name: String
    let createdAt: Date
    let importedAt: Date
    let lastExportedAt: Date?
    let originalCapturedAt: Date?
    let updatedAt: Date
    let videoDuration: Double?
    let mediaKindRawValue: String
    let isInTrash: Bool
    let isArchived: Bool
    let isStrongProtected: Bool
    let relativePath: String
    let originalFilename: String
    let contentTypeIdentifier: String
    let locationLatitude: Double?
    let locationLongitude: Double?
    let albumIDs: [UUID]
    /// Vault-relative path of the companion MOV for a Live Photo.
    /// Optional so that manifests written by older app versions decode cleanly.
    let livePhotoCompanionRelativePath: String?
    let trashedAt: Date?
}

private extension JSONEncoder {
    static var metadataEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var metadataDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
