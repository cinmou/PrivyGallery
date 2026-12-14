import Foundation
import Combine
import SwiftUI

struct MediaExportPreparationResult {
    let items: [ExportedMediaItem]
    let failedCount: Int

    var urls: [URL] {
        items.flatMap(\.allURLs)
    }
}

private struct ExportItemSnapshot: Sendable {
    let id: UUID
    let relativePath: String
    let companionRelativePath: String?
    let originalFilename: String
    let mediaKind: MediaKind
    let space: VaultSpaceKind
}

@MainActor
final class MediaLibraryViewModel: ObservableObject {
    static let maximumBatchImportCount = 50

    let space: VaultSpaceKind

    @Published private(set) var mediaPresentationRevision = 0
    @Published var isDraggingVaultItems = false
    @Published var albums: [VaultAlbum] = []
    @Published var items: [VaultItem] = []
    @Published var librarySortOption: LibraryAlbumSortOption = .manual
    @Published var lastErrorMessage: String?
    @Published var isImportingMedia = false
    @Published var importProgressTitle = ""
    @Published var importProgressDetail = ""
    @Published var importProgressValue: Double = 0
    @Published var importResultSummary: MediaImportResultSummary?
    @Published var isMembershipUpsellPresented = false

    let coverSymbols = [
        "heart",
        "heart.fill",
        "star",
        "star.fill",
        "lock",
        "lock.shield",
        "key",
        "person",
        "person.crop.square",
        "person.2",
        "briefcase",
        "house",
        "building.2",
        "car",
        "airplane",
        "tram",
        "bicycle",
        "doc",
        "doc.text",
        "folder",
        "tray.full",
        "film",
        "video",
        "camera",
        "photo",
        "music.note",
        "headphones",
        "book",
        "bookmark",
        "tag",
        "gift",
        "cart",
        "creditcard",
        "banknote",
        "calendar",
        "clock",
        "location",
        "map",
        "globe",
        "cloud",
        "sun.max",
        "moon",
        "leaf",
        "flame",
        "bolt",
        "pawprint",
        "gamecontroller",
        "paintpalette",
        "archivebox"
    ]

    private let metadataStore: EncryptedMetadataStore
    private let fileStorage: VaultFileStorageService
    private var activeImportTask: Task<Void, Never>?
    private var reservedCaptureQuotaCount = 0
    private var durationReadAttempts = Set<UUID>()
    private var importedSystemAssetIdentifiersBySummaryID: [UUID: [String]] = [:]
    private var lockObserver: NSObjectProtocol?

    init(
        space: VaultSpaceKind,
        metadataStore: EncryptedMetadataStore? = nil,
        fileStorage: VaultFileStorageService? = nil
    ) {
        self.space = space
        self.metadataStore = metadataStore ?? .shared
        self.fileStorage = fileStorage ?? .shared

        if let storedSortOption = LibraryAlbumSortOption(rawValue: UserDefaults.standard.string(forKey: librarySortOptionKey) ?? "") {
            self.librarySortOption = storedSortOption
        }

        lockObserver = NotificationCenter.default.addObserver(
            forName: .vaultDidLock,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleVaultDidLock()
            }
        }

        bootstrapIfNeeded()
        refresh()
        importSharedPendingItemsIfNeeded()
    }

    deinit {
        if let lockObserver {
            NotificationCenter.default.removeObserver(lockObserver)
        }
    }

    private func handleVaultDidLock() {
        activeImportTask?.cancel()
        activeImportTask = nil
        isImportingMedia = false
        isDraggingVaultItems = false
        reservedCaptureQuotaCount = 0
        importResultSummary = nil
        importedSystemAssetIdentifiersBySummaryID.removeAll()
        durationReadAttempts.removeAll()
        let oldAlbums = albums
        let oldItems = items
        albums.removeAll()
        items.removeAll()
        breakModelReferenceCycles(albums: oldAlbums, items: oldItems)
        SystemPhotoImporterSheet.cleanupAllTemporaryDirectories()
        DroppedMediaImportSupport.cleanupAllTemporaryDirectories()
        VaultCameraCaptureSupport.cleanupAllTemporaryDirectories()
    }

    private func breakModelReferenceCycles(albums oldAlbums: [VaultAlbum], items oldItems: [VaultItem]) {
        for album in oldAlbums {
            album.items.removeAll()
        }
        for item in oldItems {
            item.albums.removeAll()
        }
    }

    var canShowRealData: Bool {
        true
    }

    var secureFeatureEnabled: Bool {
        guard SubscriptionManager.shared.currentTier == .fullMember else {
            return false
        }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: AppSettingsKey.advancedDataProtectionEnabled) == nil {
            return AppSettingsKey.defaultAdvancedDataProtectionEnabled
        }
        return defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled)
    }

    var mediaAlbums: [AlbumCellModel] {
        guard canShowRealData else { return [] }

        return sortedLibraryAlbums(visibleLibraryAlbums)
        .map { album in
            let itemCount = filteredItemCount(for: album)
            let cover = resolvedCover(for: album)

            return AlbumCellModel(
                id: album.id,
                title: album.displayName,
                subtitle: itemCountText(itemCount),
                coverTitle: cover.title,
                coverItem: cover.item,
                coverImageRelativePath: album.coverImageRelativePath,
                systemImage: cover.systemImage ?? defaultSystemImage(for: album),
                allowsDeletion: !album.isSystemAlbum,
                usesRowStyle: false,
                isSecureAlbum: album.isSecureAlbum,
                color: album.color
            )
        }
    }

    var trashAlbum: AlbumCellModel? {
        guard canShowRealData, let album = albums.first(where: { $0.kind == .trash }) else {
            return nil
        }

        let trashItems = items.filter(\.isInTrash)
        return AlbumCellModel(
            id: album.id,
            title: album.displayName,
            subtitle: itemCountText(trashItems.count),
            coverTitle: nil,
            coverItem: nil,
            coverImageRelativePath: nil,
            systemImage: "trash",
            allowsDeletion: false,
            usesRowStyle: true,
            isSecureAlbum: false
        )
    }

    var archiveAlbum: AlbumCellModel? {
        guard canShowRealData, let album = albums.first(where: { $0.kind == .archive }) else {
            return nil
        }

        let archiveItems = items.filter { $0.isArchived && !$0.isInTrash }
        return AlbumCellModel(
            id: album.id,
            title: album.displayName,
            subtitle: itemCountText(archiveItems.count),
            coverTitle: nil,
            coverItem: nil,
            coverImageRelativePath: nil,
            systemImage: "archivebox",
            allowsDeletion: false,
            usesRowStyle: true,
            isSecureAlbum: false
        )
    }

    func refresh() {
        do {
            let previousAlbums = albums
            let previousItems = items
            let snapshot = try metadataStore.loadSnapshot(for: space)
            albums = snapshot.albums
            mediaPresentationRevision &+= 1
            let insertedRequiredAlbums = ensureRequiredAlbumsPresent()
            let fetchedItems = snapshot.items
            items = fetchedItems
            breakModelReferenceCycles(albums: previousAlbums, items: previousItems)
            let didNormalizePaths = normalizeStoredPaths(in: fetchedItems)
            migratePlaintextFilesIfNeeded(in: fetchedItems)
            let purgedItemIDs = purgeExpiredTrashItems(in: fetchedItems)
            items = fetchedItems.filter { !purgedItemIDs.contains($0.id) }
            if insertedRequiredAlbums || didNormalizePaths || !purgedItemIDs.isEmpty {
                try persistCurrentState()
            }
            syncSharedImportAppState()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func album(for id: UUID) -> VaultAlbum? {
        albums.first(where: { $0.id == id })
    }

    // Search only decrypted metadata in the current space. No persistent search index.
    func searchItems(query: MediaSearchQuery, albumID: UUID, wholeSpace: Bool) async -> [VaultItem] {
        let candidates: [VaultItem]
        if wholeSpace {
            candidates = items.filter {
                $0.space == space && !$0.isInTrash && !$0.isArchived && !$0.isStrongProtected
            }
        } else {
            candidates = mediaItems(for: albumID).filter { $0.space == space }
        }
        let documents = candidates.map {
            MediaSearchDocument(id: $0.id, name: $0.name, filename: $0.originalFilename,
                                kindRawValue: $0.mediaKindRawValue, capturedAt: $0.originalCapturedAt,
                                importedAt: $0.importedAt)
        }
        let worker = Task.detached(priority: .userInitiated) {
            MediaSearchDocument.matchingIDs(in: documents, query: query, newestImportFirst: wholeSpace)
        }
        let ids = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    func searchAlbums(text: String) -> [VaultAlbum] {
        let needle = MediaSearchQuery.normalize(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        return albums.filter {
            $0.space == space && $0.kind == .custom && MediaSearchQuery.normalize($0.name).contains(needle)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func mediaItems(for albumID: UUID) -> [VaultItem] {
        guard let album = album(for: albumID) else { return [] }
        return items(for: album)
    }

    func mediaItems(for albumID: UUID, limit: Int) -> [VaultItem] {
        guard let album = album(for: albumID) else { return [] }
        return items(for: album, limit: limit)
    }

    func mediaItemsPage(for albumID: UUID, limit: Int) -> MediaItemsPage {
        guard let album = album(for: albumID) else {
            return MediaItemsPage(items: [], totalCount: 0)
        }
        #if DEBUG
        return MediaPerformanceLog.measure(
            "viewModel.mediaItemsPage",
            "album=\(MediaPerformanceLog.idHash(albumID)) limit=\(limit) totalItems=\(items.count)"
        ) {
            itemsPage(for: album, limit: limit)
        }
        #else
        return itemsPage(for: album, limit: limit)
        #endif
    }

    func mediaItemCount(for albumID: UUID) -> Int {
        guard let album = album(for: albumID) else { return 0 }
        return filteredItemCount(for: album)
    }

    func sortOption(for albumID: UUID) -> AlbumSortOption {
        album(for: albumID)?.sortOption ?? .newestFirst
    }

    func createAlbum(named name: String) {
        createAlbum(named: name, kind: .custom)
    }

    func createSecureAlbum(named name: String) {
        guard secureFeatureEnabled else { return }
        createAlbum(named: name, kind: .secureCustom)
    }

    private func createAlbum(named name: String, kind: MediaAlbumKind) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canShowRealData else { return }

        let fallbackName = kind.defaultAlbumName ?? String(localized: "新建相册")
        let resolvedName = availableAlbumName(for: trimmed.isEmpty ? fallbackName : trimmed)

        let nextOrderIndex = (albums.map(\.libraryOrderIndex).max() ?? 0) + 1
        albums.append(
            VaultAlbum(
                name: resolvedName,
                kind: kind,
                space: space,
                libraryOrderIndex: nextOrderIndex
            )
        )
        saveAndRefresh()
    }

    func deleteAlbum(id: UUID) {
        guard let targetAlbum = albums.first(where: { $0.id == id }),
              isUserManagedAlbum(targetAlbum) else {
            return
        }


        for item in items where item.albums.contains(where: { $0.id == targetAlbum.id }) {
            item.albums.removeAll { $0.id == targetAlbum.id }
            item.updatedAt = .now
        }

        let oldCoverPath = targetAlbum.coverImageRelativePath
        targetAlbum.items.removeAll()
        targetAlbum.coverItemID = nil
        targetAlbum.coverImageRelativePath = nil
        targetAlbum.coverSymbolName = nil
        targetAlbum.showsCover = false

        albums.removeAll { $0.id == targetAlbum.id }
        removeCoverImageFileIfUnreferenced(oldCoverPath, excludingAlbumID: targetAlbum.id)
        saveAndRefresh()
    }

    func renameAlbum(id: UUID, to newName: String) {
        guard let album = album(for: id) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)

        guard (album.kind == .custom || album.kind == .secureCustom), !trimmed.isEmpty, trimmed != album.name else { return }
        guard !albums.contains(where: { $0.id != id && $0.name == trimmed }) else { return }

        album.name = trimmed
        saveAndRefresh()
    }

    func loadMissingVideoDurations(itemIDs: [UUID]) async {
        var didChange = false
        defer {
            if didChange {
                do { try persistCurrentState() }
                catch { lastErrorMessage = error.localizedDescription }
            }
        }
        for id in itemIDs {
            guard !Task.isCancelled else { return }
            guard let item = items.first(where: { $0.id == id }),
                  item.mediaKind == .video, item.videoDuration == nil,
                  !item.isStrongProtected, !durationReadAttempts.contains(id) else { continue }
            durationReadAttempts.insert(id)
            let path = item.relativePath
            let duration = await VideoDurationReader.read(relativePath: path, originalFilename: item.originalFilename, space: space)
            guard !Task.isCancelled else {
                durationReadAttempts.remove(id)
                return
            }
            guard let duration, let currentItem = items.first(where: { $0.id == id }),
                  currentItem.relativePath == path, !currentItem.isStrongProtected else { continue }
            currentItem.videoDuration = duration
            mediaPresentationRevision &+= 1
            didChange = true
        }
    }

    func setAlbumColor(id: UUID, color: AlbumColor?) {
        guard let album = album(for: id), !album.isSystemAlbum,
              album.colorRawValue != color?.rawValue else { return }
        let previousColor = album.colorRawValue
        album.colorRawValue = color?.rawValue
        do {
            try persistCurrentState()
            refresh()
        } catch {
            album.colorRawValue = previousColor
            lastErrorMessage = error.localizedDescription
        }
    }

    func duplicateAlbum(id: UUID) {
        guard let sourceAlbum = album(for: id),
              sourceAlbum.kind == .custom || sourceAlbum.kind == .secureCustom else { return }

        let duplicatedAlbum = VaultAlbum(
            name: availableAlbumCopyName(for: sourceAlbum.name),
            kind: sourceAlbum.kind,
            space: space,
            coverItemID: sourceAlbum.coverItemID,
            coverImageRelativePath: sourceAlbum.coverImageRelativePath,
            coverSymbolName: sourceAlbum.coverSymbolName,
            sortOption: sourceAlbum.sortOption,
            customOrderedItemIDs: sourceAlbum.customOrderedUUIDs,
            showsCover: sourceAlbum.showsCover,
            libraryOrderIndex: (albums.map(\.libraryOrderIndex).max() ?? 0) + 1,
            colorRawValue: sourceAlbum.colorRawValue
        )

        for item in items where item.albums.contains(where: { $0.id == sourceAlbum.id }) {
            item.albums.append(duplicatedAlbum)
        }
        duplicatedAlbum.items = items.filter { $0.albums.contains(where: { $0.id == duplicatedAlbum.id }) }
        albums.append(duplicatedAlbum)
        saveAndRefresh()
    }

    func assignCover(albumID: UUID) {
        guard let targetAlbum = album(for: albumID) else { return }
        guard !targetAlbum.isSecureAlbum else { return }
        let oldCoverPath = targetAlbum.coverImageRelativePath
        let albumItems = filteredItems(for: targetAlbum)
        targetAlbum.coverItemID = albumItems.first?.id
        targetAlbum.coverImageRelativePath = nil
        targetAlbum.coverSymbolName = nil
        targetAlbum.showsCover = true
        removeCoverImageFileIfUnreferenced(oldCoverPath, excludingAlbumID: targetAlbum.id)
        saveAndRefresh()
    }

    func setImportedCoverImage(_ image: UIImage, for albumID: UUID) {
        guard let targetAlbum = album(for: albumID) else { return }
        guard !targetAlbum.isSecureAlbum else { return }

        do {
            let oldCoverPath = targetAlbum.coverImageRelativePath
            let newCoverPath = try fileStorage.storeAlbumCoverImage(image, albumID: albumID, space: space)
            targetAlbum.coverImageRelativePath = newCoverPath
            targetAlbum.coverItemID = nil
            targetAlbum.coverSymbolName = nil
            targetAlbum.showsCover = true
            if oldCoverPath != newCoverPath {
                removeCoverImageFileIfUnreferenced(oldCoverPath, excludingAlbumID: targetAlbum.id)
            }
            saveAndRefresh()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func clearCover(albumID: UUID) {
        guard let targetAlbum = album(for: albumID) else { return }
        let oldCoverPath = targetAlbum.coverImageRelativePath
        targetAlbum.coverItemID = nil
        targetAlbum.coverImageRelativePath = nil
        targetAlbum.coverSymbolName = nil
        targetAlbum.showsCover = false
        removeCoverImageFileIfUnreferenced(oldCoverPath, excludingAlbumID: targetAlbum.id)
        saveAndRefresh()
    }

    func setCoverSymbol(_ symbolName: String, for albumID: UUID) {
        guard let targetAlbum = album(for: albumID) else { return }
        guard !targetAlbum.isSecureAlbum else { return }
        let oldCoverPath = targetAlbum.coverImageRelativePath
        targetAlbum.coverSymbolName = symbolName
        targetAlbum.coverItemID = nil
        targetAlbum.coverImageRelativePath = nil
        targetAlbum.showsCover = true
        removeCoverImageFileIfUnreferenced(oldCoverPath, excludingAlbumID: targetAlbum.id)
        saveAndRefresh()
    }

    private func removeCoverImageFileIfUnreferenced(_ relativePath: String?, excludingAlbumID: UUID) {
        guard let relativePath else { return }
        let stillReferenced = albums.contains { $0.id != excludingAlbumID && $0.coverImageRelativePath == relativePath }
        guard !stillReferenced else { return }
        try? fileStorage.removeFile(relativePath: relativePath)
    }

    func setLibrarySortOption(_ option: LibraryAlbumSortOption) {
        librarySortOption = option
        UserDefaults.standard.set(option.rawValue, forKey: librarySortOptionKey)
    }

    func orderedLibraryAlbums() -> [VaultAlbum] {
        sortedLibraryAlbums(visibleLibraryAlbums)
    }

    func moveLibraryAlbums(from source: IndexSet, to destination: Int) {
        var ordered = orderedLibraryAlbums()
        moveElements(in: &ordered, from: source, to: destination)

        for (index, album) in ordered.enumerated() {
            album.libraryOrderIndex = index
        }

        librarySortOption = .custom
        saveAndRefresh()
    }

    func importFiles(_ urls: [URL], directlyInto albumID: UUID, deleteSourceFilesAfterImport: Bool = false) {
        let cleanupStagedFiles = {
            if deleteSourceFilesAfterImport {
                DroppedMediaImportSupport.cleanupTemporaryFiles(urls)
            }
        }
        guard canShowRealData else {
            cleanupStagedFiles()
            return
        }
        guard validateBatchImportCount(urls.count) else {
            cleanupStagedFiles()
            return
        }
        guard checkImportQuota(requestedCount: urls.count) else {
            cleanupStagedFiles()
            return
        }

        startImport(totalCount: urls.count, albumID: albumID, sourceDescription: String(localized: "文件"))
        activeImportTask = Task { @MainActor [weak self] in
            defer { cleanupStagedFiles() }
            guard let self else { return }
            do {
                let summary = try await self.importFileURLs(
                    urls,
                    directlyInto: albumID,
                    deleteSourceFilesAfterImport: deleteSourceFilesAfterImport
                )
                self.finishImport(with: summary)
            } catch is CancellationError {
                self.cancelImportState(message: String(localized: "导入已停止。"))
            } catch {
                self.failImport(with: error.localizedDescription)
            }
        }
    }

    func importPickerAssets(_ pickerAssets: [ImportedPickerAsset], directlyInto albumID: UUID) {
        let cleanupPickerFiles = {
            SystemPhotoImporterSheet.cleanupTemporaryFiles(for: pickerAssets)
        }
        guard canShowRealData else {
            cleanupPickerFiles()
            return
        }
        guard !pickerAssets.isEmpty else {
            lastErrorMessage = String(localized: "没有读取到可导入的照片或视频数据。")
            return
        }
        guard validateBatchImportCount(pickerAssets.count) else {
            cleanupPickerFiles()
            return
        }

        guard checkImportQuota(requestedCount: pickerAssets.count) else {
            cleanupPickerFiles()
            return
        }

        startImport(totalCount: pickerAssets.count, albumID: albumID, sourceDescription: String(localized: "系统相册"))
        activeImportTask = Task { @MainActor [weak self] in
            defer { cleanupPickerFiles() }
            guard let self else { return }
            do {
                let result = try await self.importPickerAssetPayloads(pickerAssets, directlyInto: albumID)
                self.finishImport(with: result.summary, importedSystemAssetIdentifiers: result.importedSystemAssetIdentifiers)
            } catch is CancellationError {
                self.cancelImportState(message: String(localized: "导入已停止。"))
            } catch {
                self.failImport(with: error.localizedDescription)
            }
        }
    }

    func consumeImportedSystemAssetIdentifiers(for summaryID: UUID) -> [String] {
        importedSystemAssetIdentifiersBySummaryID.removeValue(forKey: summaryID) ?? []
    }

    func canImportAdditionalItems(_ requestedCount: Int) -> Bool {
        validateBatchImportCount(requestedCount) && checkImportQuota(requestedCount: requestedCount)
    }

    func presentMembershipUpsell() {
        isMembershipUpsellPresented = true
        lastErrorMessage = nil
    }

    /// 供内置连拍相机在按下快门前原子预占免费版配额，避免高速连拍突破限额。
    func reserveCaptureQuotaSlot() -> Bool {
        guard canShowRealData else { return false }
        if SubscriptionManager.shared.currentTier == .fullMember {
            return true
        }
        let sharedState = SharedImportStore.shared.appState
        let currentCount: Int
        switch space {
        case .spaceA:
            currentCount = items.count + sharedState.spaceBCount
        case .spaceB:
            currentCount = sharedState.spaceACount + items.count
        }
        guard currentCount + reservedCaptureQuotaCount < SharedImportConstants.freeMediaLimit else {
            return false
        }
        reservedCaptureQuotaCount += 1
        return true
    }

    func releaseReservedCaptureQuotaSlot() {
        reservedCaptureQuotaCount = max(0, reservedCaptureQuotaCount - 1)
    }

    func importCapturedPhoto(
        data: Data,
        fileExtension: String,
        capturedAt: Date,
        directlyInto albumID: UUID?,
        consumingReservedQuota: Bool
    ) async -> Bool {
        defer {
            if consumingReservedQuota {
                releaseReservedCaptureQuotaSlot()
            }
        }
        guard canShowRealData else { return false }

        let targetSpace = space
        let storage = fileStorage
        let displayName = VaultCameraCaptureSupport.captureDisplayName(prefix: "IMG", date: capturedAt)
        do {
            let storedFile = try await Task.detached(priority: .userInitiated) {
                try storage.importCapturedPhotoData(
                    data,
                    fileExtension: fileExtension,
                    displayName: displayName,
                    capturedAt: capturedAt,
                    space: targetSpace
                )
            }.value
            return commitCapturedMedia(storedFile, directlyInto: albumID, fallbackCapturedAt: capturedAt)
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func importCapturedVideo(
        at sourceURL: URL,
        capturedAt: Date,
        directlyInto albumID: UUID?,
        consumingReservedQuota: Bool
    ) async -> Bool {
        defer {
            VaultCameraCaptureSupport.cleanupTemporaryFile(sourceURL)
            if consumingReservedQuota {
                releaseReservedCaptureQuotaSlot()
            }
        }
        guard canShowRealData else { return false }

        let targetSpace = space
        let storage = fileStorage
        let displayName = VaultCameraCaptureSupport.captureDisplayName(prefix: "VID", date: capturedAt)
        do {
            let storedFile = try await Task.detached(priority: .userInitiated) {
                try await storage.importCapturedVideoFile(
                    from: sourceURL,
                    displayName: displayName,
                    capturedAt: capturedAt,
                    space: targetSpace
                )
            }.value
            return commitCapturedMedia(storedFile, directlyInto: albumID, fallbackCapturedAt: capturedAt)
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    private func commitCapturedMedia(
        _ storedFile: StoredMediaFile,
        directlyInto albumID: UUID?,
        fallbackCapturedAt: Date
    ) -> Bool {
        guard canShowRealData,
              VaultCryptoService.shared.temporaryExportGeneration(for: space) != nil else {
            try? fileStorage.removeFile(relativePath: storedFile.relativePath)
            return false
        }

        let resolvedAlbumID = albumID ?? albums.first(where: { $0.kind == .allPhotos })?.id
        let importIntoStrongProtection = resolvedAlbumID.flatMap { album(for: $0)?.kind.isSecure } == true
        let item = VaultItem(
            name: availableItemName(for: storedFile.displayName),
            createdAt: .now,
            importedAt: .now,
            lastExportedAt: nil,
            originalCapturedAt: storedFile.originalCapturedAt ?? fallbackCapturedAt,
            mediaKind: storedFile.mediaKind,
            space: space,
            relativePath: storedFile.relativePath,
            originalFilename: storedFile.originalFilename,
            contentTypeIdentifier: storedFile.contentTypeIdentifier,
            locationLatitude: nil,
            locationLongitude: nil,
            videoDuration: storedFile.videoDuration
        )

        if let resolvedAlbumID, let targetAlbum = userAlbum(for: resolvedAlbumID) {
            item.albums.append(targetAlbum)
        }
        if importIntoStrongProtection {
            enableStrongProtection(for: item)
        }

        items.append(item)
        do {
            try persistCurrentState()
            refresh()
            return true
        } catch {
            items.removeAll { $0.id == item.id }
            try? fileStorage.removeFile(relativePath: storedFile.relativePath)
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func cancelImport() {
        activeImportTask?.cancel()
    }

    func exportItem(for itemID: UUID) -> ExportedMediaItem? {
        guard let item = items.first(where: { $0.id == itemID }) else { return nil }
        guard let stillURL = try? fileStorage.decryptedTemporaryURL(
            for: item.relativePath,
            originalFilename: item.originalFilename,
            space: item.space
        ), FileManager.default.fileExists(atPath: stillURL.path(percentEncoded: false)) else {
            return nil
        }

        var companionVideoURL: URL?
        if let companionPath = item.livePhotoCompanionRelativePath {
            let companionFilename = MediaExportSupport.companionExportFilename(
                for: item.originalFilename,
                companionRelativePath: companionPath
            )
            if let decryptedCompanion = try? fileStorage.decryptedTemporaryURL(
                for: companionPath,
                originalFilename: companionFilename,
                space: item.space
            ), FileManager.default.fileExists(atPath: decryptedCompanion.path(percentEncoded: false)) {
                companionVideoURL = decryptedCompanion
            }
        }

        item.lastExportedAt = .now
        try? persistCurrentState()
        return ExportedMediaItem(
            stillURL: stillURL,
            companionVideoURL: companionVideoURL,
            mediaKind: item.mediaKind
        )
    }

    func exportURL(for itemID: UUID) -> URL? {
        exportItem(for: itemID)?.stillURL
    }

    func prepareExportURLs(
        for itemIDs: Set<UUID>,
        progress: (@MainActor (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> MediaExportPreparationResult {
        let selectedItems = items.filter { itemIDs.contains($0.id) }
        let total = selectedItems.count
        guard total > 0 else {
            return MediaExportPreparationResult(items: [], failedCount: 0)
        }

        let snapshots = selectedItems.map { item in
            ExportItemSnapshot(
                id: item.id,
                relativePath: item.relativePath,
                companionRelativePath: item.livePhotoCompanionRelativePath,
                originalFilename: item.originalFilename,
                mediaKind: item.mediaKind,
                space: item.space
            )
        }
        let storage = fileStorage
        var exportedItems: [ExportedMediaItem] = []
        var exportedItemIDs = Set<UUID>()
        var failedCount = 0

        progress?(0, total)
        for (index, snapshot) in snapshots.enumerated() {
            let exportedItem: ExportedMediaItem? = await Task.detached(priority: .utility) {
                guard let stillURL = try? storage.decryptedTemporaryURL(
                    for: snapshot.relativePath,
                    originalFilename: snapshot.originalFilename,
                    space: snapshot.space
                ), FileManager.default.fileExists(atPath: stillURL.path(percentEncoded: false)) else {
                    return nil
                }

                var companionVideoURL: URL?
                if let companionPath = snapshot.companionRelativePath {
                    let companionFilename = MediaExportSupport.companionExportFilename(
                        for: snapshot.originalFilename,
                        companionRelativePath: companionPath
                    )
                    if let decryptedCompanion = try? storage.decryptedTemporaryURL(
                        for: companionPath,
                        originalFilename: companionFilename,
                        space: snapshot.space
                    ), FileManager.default.fileExists(atPath: decryptedCompanion.path(percentEncoded: false)) {
                        companionVideoURL = decryptedCompanion
                    }
                }

                return ExportedMediaItem(
                    stillURL: stillURL,
                    companionVideoURL: companionVideoURL,
                    mediaKind: snapshot.mediaKind
                )
            }.value

            if let exportedItem {
                exportedItems.append(exportedItem)
                exportedItemIDs.insert(snapshot.id)
            } else {
                failedCount += 1
            }
            progress?(index + 1, total)
        }

        if !exportedItems.isEmpty {
            let exportedAt = Date.now
            for item in selectedItems where exportedItemIDs.contains(item.id) {
                item.lastExportedAt = exportedAt
            }
            try? persistCurrentState()
        }

        return MediaExportPreparationResult(items: exportedItems, failedCount: failedCount)
    }

    func markDragExportPrepared(itemID: UUID, relativePath: String, generation: Int) {
        guard VaultCryptoService.shared.temporaryExportGeneration(for: space) == generation,
              let item = items.first(where: { $0.id == itemID && $0.relativePath == relativePath }),
              !item.isInTrash, !item.isStrongProtected else { return }
        item.lastExportedAt = .now
        try? persistCurrentState()
    }

    func clearExportedTemporaryURLs(_ urls: [URL]) {
        for url in urls {
            fileStorage.clearDecryptedTemporaryURLIfManaged(url)
        }
    }

    func dismissError() {
        lastErrorMessage = nil
    }

    func dismissMembershipUpsell() {
        isMembershipUpsellPresented = false
    }

    func dismissImportResult() {
        importResultSummary = nil
    }

    func renameItem(id: UUID, to newName: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.name else { return }

        item.name = availableItemName(for: trimmed, excluding: item.id)
        item.updatedAt = .now
        saveAndRefresh()
    }

    func details(for itemID: UUID) -> MediaItemDetailInfo? {
        guard let item = items.first(where: { $0.id == itemID }) else { return nil }

        return MediaItemDetailInfo(
            id: item.id,
            title: item.name,
            mediaKindTitle: item.mediaKind.title,
            originalFilename: item.originalFilename,
            contentTypeIdentifier: item.contentTypeIdentifier,
            byteCount: fileStorage.byteCount(for: item.relativePath),
            importedAt: item.importedAt,
            lastExportedAt: item.lastExportedAt,
            originalCapturedAt: item.originalCapturedAt,
            locationLatitude: item.locationLatitude,
            locationLongitude: item.locationLongitude
        )
    }

    func trashRemainingDays(for item: VaultItem) -> Int {
        let retentionDays = trashRetentionDays
        let elapsedDays = Calendar.current.dateComponents([.day], from: item.trashedAt ?? item.updatedAt, to: .now).day ?? 0
        return max(retentionDays - elapsedDays, 0)
    }

    func handleDeletion(of itemID: UUID, from albumID: UUID) {
        guard let sourceAlbum = album(for: albumID),
              let item = items.first(where: { $0.id == itemID }) else {
            return
        }

        switch sourceAlbum.kind {
        case .allPhotos, .allVideos:
            moveItemToTrash(item)
        case .custom:
            item.albums.removeAll { $0.id == sourceAlbum.id }
            item.updatedAt = .now
        case .secureLibrary:
            removeFromStrongProtection(itemIDs: Set([itemID]))
            return
        case .secureCustom:
            item.albums.removeAll { $0.id == sourceAlbum.id }
            item.updatedAt = .now
        case .trash:
            permanentlyDelete(item)
        case .archive:
            moveItemToTrash(item)
        }

        saveAndRefresh()
    }

    func handleDeletion(of itemIDs: Set<UUID>, from albumID: UUID) {
        guard !itemIDs.isEmpty,
              let sourceAlbum = album(for: albumID) else {
            return
        }

        batchDeleteLog("batchDelete.start", "count=\(itemIDs.count) albumKind=\(sourceAlbum.kind.rawValue)")
        let targetItems = items.filter { itemIDs.contains($0.id) }
        guard !targetItems.isEmpty else {
            batchDeleteLog("batchDelete.metadataMutation.done", "count=0")
            return
        }

        switch sourceAlbum.kind {
        case .allPhotos, .allVideos, .archive:
            moveItemsToTrash(targetItems)
        case .custom:
            for item in targetItems {
                item.albums.removeAll { $0.id == sourceAlbum.id }
                item.updatedAt = .now
            }
        case .secureLibrary:
            removeFromStrongProtection(itemIDs: Set(targetItems.map(\.id)))
            return
        case .secureCustom:
            for item in targetItems {
                item.albums.removeAll { $0.id == sourceAlbum.id }
                item.updatedAt = .now
            }
        case .trash:
            batchDeleteLog("batchDelete.fileCleanup.start", "count=\(targetItems.count)")
            for item in targetItems {
                permanentlyDelete(item)
            }
            batchDeleteLog("batchDelete.fileCleanup.finish", "count=\(targetItems.count)")
        }

        batchDeleteLog("batchDelete.metadataMutation.done", "count=\(targetItems.count)")
        saveAndRefreshWithBatchDeleteLogs()
    }

    func moveDuplicateItemsToTrash(_ itemIDs: Set<UUID>) {
        let targetItems = items.filter {
            itemIDs.contains($0.id) && !$0.isInTrash && !$0.isArchived && !$0.isStrongProtected
        }
        guard !targetItems.isEmpty else { return }
        moveItemsToTrash(targetItems)
        saveAndRefreshWithBatchDeleteLogs()
    }

    private func moveItemsToTrash(_ targetItems: [VaultItem]) {
        batchDeleteLog("batchDelete.fileCleanup.start", "count=\(targetItems.count)")
        for item in targetItems {
            moveItemToTrash(item)
        }
        batchDeleteLog("batchDelete.fileCleanup.finish", "count=\(targetItems.count)")
    }

    func restoreFromTrash(itemID: UUID) {
        restoreFromTrash(itemIDs: Set([itemID]))
    }

    func restoreFromTrash(itemIDs: Set<UUID>) {
        let targets = items.filter { itemIDs.contains($0.id) && $0.isInTrash }
        guard !targets.isEmpty else { return }

        var needsSave = false
        for item in targets {
            do {
                let restoredPath = try fileStorage.restoreFromTrash(relativePath: item.relativePath, space: item.space)
                if let companionPath = item.livePhotoCompanionRelativePath {
                    do {
                        item.livePhotoCompanionRelativePath = try fileStorage.restoreFromTrash(relativePath: companionPath, space: item.space)
                    } catch {
                        do {
                            item.relativePath = try fileStorage.moveToTrash(relativePath: restoredPath, space: item.space)
                        } catch {
                            // Keep the actual path so the item can be retried from Trash.
                            item.relativePath = restoredPath
                            needsSave = true
                            throw error
                        }
                        throw error
                    }
                }
                item.relativePath = restoredPath
                item.isInTrash = false
                item.trashedAt = nil
                item.updatedAt = .now
                needsSave = true
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        if needsSave {
            saveAndRefresh()
        }
    }

    func archive(itemIDs: Set<UUID>) {
        for item in items where itemIDs.contains(item.id) {
            item.isArchived = true
            item.isInTrash = false
            item.trashedAt = nil
            item.updatedAt = .now
        }
        saveAndRefresh()
    }

    func unarchive(itemID: UUID) {
        unarchive(itemIDs: Set([itemID]))
    }

    func unarchive(itemIDs: Set<UUID>) {
        let targets = items.filter { itemIDs.contains($0.id) && $0.isArchived }
        guard !targets.isEmpty else { return }
        for item in targets {
            item.isArchived = false
            item.updatedAt = .now
        }
        saveAndRefresh()
    }

    func duplicate(itemIDs: Set<UUID>) {
        let sourceItems = items.filter { itemIDs.contains($0.id) }
        guard !sourceItems.isEmpty, checkImportQuota(requestedCount: sourceItems.count) else { return }

        struct DuplicateSnapshot: Sendable {
            let name: String
            let originalCapturedAt: Date?
            let mediaKind: MediaKind
            let space: VaultSpaceKind
            let isStrongProtected: Bool
            let relativePath: String
            let originalFilename: String
            let contentTypeIdentifier: String
            let locationLatitude: Double?
            let locationLongitude: Double?
            let albumIDs: [UUID]
            let livePhotoCompanionRelativePath: String?
            let videoDuration: Double?
        }

        struct DuplicatedOutput: Sendable {
            let snapshot: DuplicateSnapshot
            let relativePath: String
            let companionRelativePath: String?
        }

        let snapshots = sourceItems.map { item in
            DuplicateSnapshot(
                name: item.name,
                originalCapturedAt: item.originalCapturedAt,
                mediaKind: item.mediaKind,
                space: item.space,
                isStrongProtected: item.isStrongProtected,
                relativePath: item.relativePath,
                originalFilename: item.originalFilename,
                contentTypeIdentifier: item.contentTypeIdentifier,
                locationLatitude: item.locationLatitude,
                locationLongitude: item.locationLongitude,
                albumIDs: item.albums.map(\.id),
                livePhotoCompanionRelativePath: item.livePhotoCompanionRelativePath,
                videoDuration: item.videoDuration
            )
        }
        let storage = fileStorage

        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (outputs: [DuplicatedOutput], errorMessage: String?) in
                var outputs: [DuplicatedOutput] = []
                outputs.reserveCapacity(snapshots.count)
                do {
                    for snapshot in snapshots {
                        let storedFile = try storage.duplicateFile(at: snapshot.relativePath, space: snapshot.space)
                        let duplicatedCompanionPath: String?
                        if let companionPath = snapshot.livePhotoCompanionRelativePath {
                            do {
                                duplicatedCompanionPath = try storage.duplicateFile(at: companionPath, space: snapshot.space).relativePath
                            } catch {
                                try? storage.removeFile(relativePath: storedFile.relativePath)
                                throw error
                            }
                        } else {
                            duplicatedCompanionPath = nil
                        }
                        outputs.append(DuplicatedOutput(
                            snapshot: snapshot,
                            relativePath: storedFile.relativePath,
                            companionRelativePath: duplicatedCompanionPath
                        ))
                    }
                    return (outputs, nil)
                } catch {
                    return (outputs, error.localizedDescription)
                }
            }.value

            if !result.outputs.isEmpty {
                let albumsByID = Dictionary(uniqueKeysWithValues: albums.map { ($0.id, $0) })
                for output in result.outputs {
                    let s = output.snapshot
                    let resolvedAlbums = s.albumIDs.compactMap { albumsByID[$0] }
                    let duplicate = VaultItem(
                        name: availableItemName(for: copyName(for: s.name)),
                        createdAt: .now,
                        importedAt: .now,
                        lastExportedAt: nil,
                        originalCapturedAt: s.originalCapturedAt,
                        updatedAt: .now,
                        mediaKind: s.mediaKind,
                        space: s.space,
                        isInTrash: false,
                        isArchived: false,
                        isStrongProtected: s.isStrongProtected,
                        relativePath: output.relativePath,
                        originalFilename: s.originalFilename,
                        contentTypeIdentifier: s.contentTypeIdentifier,
                        locationLatitude: s.locationLatitude,
                        locationLongitude: s.locationLongitude,
                        albums: resolvedAlbums,
                        livePhotoCompanionRelativePath: output.companionRelativePath,
                        videoDuration: s.videoDuration
                    )
                    items.append(duplicate)
                }
                saveAndRefresh()
            }

            if let errorMessage = result.errorMessage {
                lastErrorMessage = errorMessage
            }
        }
    }

    func handleInternalMediaDrop(itemIDs: Set<UUID>, sourceAlbumID: UUID?, targetAlbumID: UUID) {
        guard !itemIDs.isEmpty,
              sourceAlbumID != targetAlbumID,
              let targetAlbum = album(for: targetAlbumID),
              targetAlbum.space == space else {
            return
        }

        let targetItems = items.filter { itemIDs.contains($0.id) && $0.space == space }
        guard !targetItems.isEmpty else { return }

        switch targetAlbum.kind {
        case .trash:
            let movable = targetItems.filter { !$0.isStrongProtected }
            if movable.isEmpty {
                lastErrorMessage = String(localized: "强加密项目不支持移入回收站，请先移出强加密媒体库或直接永久删除。")
                return
            }
            for item in movable {
                moveItemToTrash(item)
            }
            saveAndRefresh()

        case .archive:
            let archivableIDs = Set(targetItems.filter { !$0.isStrongProtected && !$0.isInTrash }.map(\.id))
            guard !archivableIDs.isEmpty else { return }
            archive(itemIDs: archivableIDs)

        case .custom:
            let eligibleIDs = Set(targetItems.filter { !$0.isStrongProtected }.map(\.id))
            guard !eligibleIDs.isEmpty else { return }
            let trashedIDs = Set(targetItems.filter { eligibleIDs.contains($0.id) && $0.isInTrash }.map(\.id))
            if !trashedIDs.isEmpty {
                restoreFromTrash(itemIDs: trashedIDs)
            }
            guard let targetAlbum = album(for: targetAlbumID) else { return }
            var changed = false
            for item in items where eligibleIDs.contains(item.id) && !item.isInTrash {
                let alreadyBelongs = item.albums.contains { $0.id == targetAlbumID }
                guard item.isArchived || !alreadyBelongs else { continue }
                item.isArchived = false
                if !alreadyBelongs {
                    item.albums.append(targetAlbum)
                }
                item.updatedAt = .now
                changed = true
            }
            if changed {
                saveAndRefresh()
            }

        case .secureCustom:
            guard secureFeatureEnabled else { return }
            let eligible = targetItems.filter { $0.isStrongProtected && !$0.isInTrash }
            guard !eligible.isEmpty else {
                lastErrorMessage = String(localized: "只有强加密项目才能拖入强加密相册。")
                return
            }
            var changed = false
            for item in eligible where !item.albums.contains(where: { $0.id == targetAlbum.id }) {
                item.albums.append(targetAlbum)
                item.updatedAt = .now
                changed = true
            }
            if changed {
                saveAndRefresh()
            }

        case .allPhotos, .allVideos:
            let eligible = targetItems.filter {
                !$0.isStrongProtected && ($0.mediaKind == .video) == (targetAlbum.kind == .allVideos)
            }
            let trashedIDs = Set(eligible.filter(\.isInTrash).map(\.id))
            if !trashedIDs.isEmpty {
                restoreFromTrash(itemIDs: trashedIDs)
            }
            let archivedIDs = Set(eligible.filter { $0.isArchived && !$0.isInTrash }.map(\.id))
            if !archivedIDs.isEmpty {
                unarchive(itemIDs: archivedIDs)
            }

        case .secureLibrary:
            guard secureFeatureEnabled else { return }
            let eligibleIDs = Set(targetItems.filter { !$0.isStrongProtected && !$0.isInTrash }.map(\.id))
            guard !eligibleIDs.isEmpty else { return }
            enableStrongProtection(itemIDs: eligibleIDs)
        }
    }

    func albumSelectionOptions(for itemIDs: Set<UUID>, currentAlbumID: UUID) -> [AlbumSelectionOption] {
        guard let currentAlbum = album(for: currentAlbumID) else { return [] }
        let selectedItems = items.filter { itemIDs.contains($0.id) }
        let canTargetSecureAlbums = currentAlbum.kind == .secureLibrary || currentAlbum.kind == .secureCustom

        return albums
            .filter { candidate in
                guard candidate.kind == .custom || candidate.kind == .secureCustom else { return false }
                guard secureFeatureEnabled || candidate.kind == .custom else { return false }
                if canTargetSecureAlbums {
                    return candidate.kind == .secureCustom
                }
                return candidate.kind == .custom
            }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            .map { album in
                AlbumSelectionOption(
                    id: album.id,
                    title: album.displayName,
                    isSelected: !selectedItems.isEmpty && selectedItems.allSatisfy { item in item.albums.contains { $0.id == album.id } },
                    color: album.color,
                    isMixed: selectedItems.contains { item in item.albums.contains { $0.id == album.id } } && !selectedItems.allSatisfy { item in item.albums.contains { $0.id == album.id } }
                )
            }
    }

    func setMembership(of itemIDs: Set<UUID>, changes: [UUID: Bool], currentAlbumID: UUID) {
        guard !changes.isEmpty, let currentAlbum = album(for: currentAlbumID) else { return }

        let availableAlbumIDs = Set(
            albumSelectionOptions(for: itemIDs, currentAlbumID: currentAlbumID)
                .map(\.id)
        )

        for item in items where itemIDs.contains(item.id) {
            let mutableAlbumIDs = Set(item.albums.map(\.id))

            for album in albums where availableAlbumIDs.contains(album.id) {
                guard let shouldInclude = changes[album.id] else { continue }
                if shouldInclude {
                    guard mutableAlbumIDs.contains(album.id) == false else { continue }

                    if currentAlbum.kind == .secureLibrary || currentAlbum.kind == .secureCustom {
                        guard item.isStrongProtected, album.kind == .secureCustom else { continue }
                    } else {
                        guard !item.isStrongProtected, album.kind == .custom else { continue }
                    }

                    item.albums.append(album)
                } else {
                    item.albums.removeAll { $0.id == album.id }
                }
            }

            item.updatedAt = .now
        }

        saveAndRefresh()
    }

    func enableStrongProtection(itemIDs: Set<UUID>) {
        guard secureFeatureEnabled, !itemIDs.isEmpty else { return }
        for item in items where itemIDs.contains(item.id) {
            enableStrongProtection(for: item)
            item.updatedAt = .now
        }
        VaultCryptoService.shared.clearTemporaryFilesPreservingKeys()
        MediaThumbnailService.shared.clearCache()
        saveAndRefresh()
    }

    func removeFromStrongProtection(itemIDs: Set<UUID>) {
        guard !itemIDs.isEmpty else { return }
        let secureAlbumIDs = Set(albums.filter(\.isSecureAlbum).map(\.id))
        for item in items where itemIDs.contains(item.id) {
            item.isStrongProtected = false
            item.albums.removeAll { secureAlbumIDs.contains($0.id) }
            item.updatedAt = .now
        }
        VaultCryptoService.shared.clearTemporaryFilesPreservingKeys()
        MediaThumbnailService.shared.clearCache()
        saveAndRefresh()
    }

    func permanentlyDeleteStrongProtected(itemIDs: Set<UUID>) {
        guard !itemIDs.isEmpty else { return }
        let targetItems = items.filter { itemIDs.contains($0.id) && $0.isStrongProtected }
        batchDeleteLog("batchDelete.start", "count=\(targetItems.count) albumKind=strongProtected")
        batchDeleteLog("batchDelete.fileCleanup.start", "count=\(targetItems.count)")
        for item in targetItems {
            permanentlyDelete(item)
            fileStorage.clearDecryptedTemporaryFile(for: item.relativePath)
            MediaThumbnailService.shared.removeCachedThumbnail(for: item.id)
        }
        batchDeleteLog("batchDelete.fileCleanup.finish", "count=\(targetItems.count)")
        batchDeleteLog("batchDelete.metadataMutation.done", "count=\(targetItems.count)")
        saveAndRefreshWithBatchDeleteLogs()
    }

    func setSortOption(_ option: AlbumSortOption, for albumID: UUID) {
        guard let targetAlbum = album(for: albumID) else { return }
        targetAlbum.sortOption = option
        if option == .custom {
            refreshCustomOrder(for: albumID)
        }
        saveAndRefresh()
    }

    func moveItems(in albumID: UUID, from source: IndexSet, to destination: Int) {
        guard let targetAlbum = album(for: albumID) else { return }

        var orderedIDs = customOrderedIDs(for: albumID)
        orderedIDs.move(fromOffsets: source, toOffset: destination)
        targetAlbum.customOrderedUUIDs = orderedIDs
        targetAlbum.sortOption = .custom
        saveAndRefresh()
    }
    
    /// 检查导入配额，免费用户超过上限时整批阻断并展示会员引导。
    /// 限额基于两个空间的合计可见媒体数，而非单个空间。
    private func checkImportQuota(requestedCount: Int) -> Bool {
        if SubscriptionManager.shared.currentTier == .fullMember {
            return true
        }

        let limit = SharedImportConstants.freeMediaLimit
        // Use the cross-space combined count so that 12 items in space A and
        // 8 items in space B together exhaust the 20-item free allowance.
        let sharedState = SharedImportStore.shared.appState
        let currentCount = sharedState.spaceACount + sharedState.spaceBCount

        guard currentCount < limit, currentCount + requestedCount <= limit else {
            isMembershipUpsellPresented = true
            lastErrorMessage = nil
            return false
        }

        return true
    }

    private func validateBatchImportCount(_ requestedCount: Int) -> Bool {
        guard requestedCount <= Self.maximumBatchImportCount else {
            lastErrorMessage = String.localizedStringWithFormat(
                String(localized: "为了避免批量导入时占用过多内存，单次最多只能导入 %lld 个项目。"),
                Self.maximumBatchImportCount
            )
            isMembershipUpsellPresented = false
            return false
        }

        return true
    }

    private func moveElements<T>(in array: inout [T], from source: IndexSet, to destination: Int) {
        array.move(fromOffsets: source, toOffset: destination)
    }

    private func ensureRequiredAlbumsPresent() -> Bool {
        var inserted = false

        if albums.contains(where: { $0.kind == .secureLibrary }) == false {
            albums.append(
                VaultAlbum(
                    name: MediaAlbumKind.secureLibrary.systemDisplayName ?? "Strong Protection Library",
                    kind: .secureLibrary,
                    space: space,
                    libraryOrderIndex: 2
                )
            )
            inserted = true
        }

        return inserted
    }

    private func bootstrapIfNeeded() {
        do {
            let snapshot = try metadataStore.loadSnapshot(for: space)
            if !snapshot.albums.isEmpty || !snapshot.items.isEmpty {
                return
            }

            let bootstrapAlbums = [
                VaultAlbum(name: MediaAlbumKind.allPhotos.systemDisplayName ?? "All Photos", kind: .allPhotos, space: space, libraryOrderIndex: 0),
                VaultAlbum(name: MediaAlbumKind.allVideos.systemDisplayName ?? "All Videos", kind: .allVideos, space: space, libraryOrderIndex: 1),
                VaultAlbum(name: MediaAlbumKind.secureLibrary.systemDisplayName ?? "Strong Protection Library", kind: .secureLibrary, space: space, libraryOrderIndex: 2),
                VaultAlbum(name: MediaAlbumKind.trash.systemDisplayName ?? "Trash", kind: .trash, space: space, libraryOrderIndex: 10_000),
                VaultAlbum(name: MediaAlbumKind.archive.systemDisplayName ?? "Archive", kind: .archive, space: space, libraryOrderIndex: 10_001)
            ]

            try metadataStore.saveSnapshot(space: space, albums: bootstrapAlbums, items: [])
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func moveItemToTrash(_ item: VaultItem) {
        do {
            if !item.isInTrash {
                item.relativePath = try fileStorage.moveToTrash(relativePath: item.relativePath, space: item.space)
                if let companionPath = item.livePhotoCompanionRelativePath,
                   let trashedPath = try? fileStorage.moveToTrash(relativePath: companionPath, space: item.space) {
                    item.livePhotoCompanionRelativePath = trashedPath
                }
                item.trashedAt = .now
            }
            item.isInTrash = true
            item.isArchived = false
            item.updatedAt = .now
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func permanentlyDelete(_ item: VaultItem) {
        do {
            fileStorage.clearDecryptedTemporaryFile(for: item.relativePath)
            if let companionPath = item.livePhotoCompanionRelativePath {
                fileStorage.clearDecryptedTemporaryFile(for: companionPath)
            }
            MediaThumbnailService.shared.removeCachedThumbnail(for: item.id)
            try fileStorage.removeFile(relativePath: item.relativePath)
            if let companionPath = item.livePhotoCompanionRelativePath {
                try fileStorage.removeFile(relativePath: companionPath)
            }
            item.albums.removeAll()
            items.removeAll { $0.id == item.id }
            for album in albums {
                album.items.removeAll { $0.id == item.id }
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func purgeExpiredTrashItems(in fetchedItems: [VaultItem]) -> Set<UUID> {
        var purgedItemIDs = Set<UUID>()

        for item in fetchedItems where item.isInTrash && trashRemainingDays(for: item) <= 0 {
            permanentlyDelete(item)
            if !items.contains(where: { $0.id == item.id }) {
                purgedItemIDs.insert(item.id)
            }
        }

        return purgedItemIDs
    }

    private func userAlbum(for id: UUID) -> VaultAlbum? {
        guard let album = album(for: id),
              album.kind == .custom || album.kind == .secureCustom else { return nil }
        return album
    }

    private func enableStrongProtection(for item: VaultItem) {
        item.isStrongProtected = true
        item.isArchived = false
        item.isInTrash = false
        item.trashedAt = nil
        item.albums.removeAll { $0.kind == .custom }
    }

    private func startImport(totalCount: Int, albumID: UUID, sourceDescription: String) {
        isImportingMedia = true
        importProgressTitle = String(localized: "准备导入")
        importProgressDetail = String.localizedStringWithFormat(
            String(localized: "正在从%1$@读取 %2$lld 个项目到 %3$@"),
            sourceDescription,
            totalCount,
            album(for: albumID)?.displayName ?? String(localized: "当前相册")
        )
        importProgressValue = 0
        importResultSummary = nil
        lastErrorMessage = nil
    }

    private func importFileURLs(
        _ urls: [URL],
        directlyInto albumID: UUID,
        deleteSourceFilesAfterImport: Bool = false,
        onFileImported: ((Int) -> Void)? = nil
    ) async throws -> MediaImportResultSummary {
        let importIntoStrongProtection = album(for: albumID)?.kind.isSecure == true
        var photoCount = 0
        var videoCount = 0
        var didFinish = false
        defer {
            // A stopped or failed batch still keeps the files that were already encrypted.
            if !didFinish, photoCount + videoCount > 0, !items.isEmpty {
                saveAndRefresh()
            }
        }

        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            defer {
                if deleteSourceFilesAfterImport {
                    DroppedMediaImportSupport.cleanupTemporaryFiles([url])
                }
            }
            updateImportProgress(
                title: String(localized: "正在加密导入"),
                detail: String.localizedStringWithFormat(String(localized: "正在处理 %@"), url.lastPathComponent),
                currentIndex: index,
                totalCount: urls.count
            )

            let storedFile = try await fileStorage.importFile(from: url, space: space)
            let item = VaultItem(
                name: availableItemName(for: storedFile.displayName),
                createdAt: .now,
                importedAt: .now,
                lastExportedAt: nil,
                originalCapturedAt: storedFile.originalCapturedAt,
                mediaKind: storedFile.mediaKind,
                space: space,
                relativePath: storedFile.relativePath,
                originalFilename: storedFile.originalFilename,
                contentTypeIdentifier: storedFile.contentTypeIdentifier,
                locationLatitude: storedFile.locationLatitude,
                locationLongitude: storedFile.locationLongitude,
                videoDuration: storedFile.videoDuration
            )

            if let targetAlbum = userAlbum(for: albumID) {
                item.albums.append(targetAlbum)
            }
            if importIntoStrongProtection {
                enableStrongProtection(for: item)
            }

            switch storedFile.mediaKind {
            case .photo, .livePhoto: photoCount += 1
            case .video: videoCount += 1
            }

            items.append(item)
            onFileImported?(index)
            updateImportProgress(
                title: String(localized: "写入媒体索引"),
                detail: String.localizedStringWithFormat(String(localized: "已完成 %1$lld / %2$lld"), index + 1, urls.count),
                currentIndex: index + 1,
                totalCount: urls.count
            )
        }

        didFinish = true
        try persistCurrentState()
        refresh()
        return MediaImportResultSummary(photoCount: photoCount, videoCount: videoCount)
    }

    private func importPickerAssetPayloads(
        _ pickerAssets: [ImportedPickerAsset],
        directlyInto albumID: UUID
    ) async throws -> (summary: MediaImportResultSummary, importedSystemAssetIdentifiers: [String]) {
        let importIntoStrongProtection = album(for: albumID)?.kind.isSecure == true
        var photoCount = 0
        var videoCount = 0
        var importedSystemAssetIdentifiers: [String] = []
        var didFinish = false
        defer {
            // A stopped or failed batch still keeps the files that were already encrypted.
            if !didFinish, photoCount + videoCount > 0, !items.isEmpty {
                saveAndRefresh()
            }
        }
        var nextImportedMediaNumber = nextImportedMediaOrdinal()

        for (index, pickerAsset) in pickerAssets.enumerated() {
            try Task.checkCancellation()
            defer {
                SystemPhotoImporterSheet.cleanupTemporaryFiles(for: [pickerAsset])
            }
            let fallbackName = "Imported Media \(nextImportedMediaNumber)"
            nextImportedMediaNumber += 1
            updateImportProgress(
                title: String(localized: "正在加密导入"),
                detail: String.localizedStringWithFormat(String(localized: "正在处理 %@"), fallbackName),
                currentIndex: index,
                totalCount: pickerAssets.count
            )

            let fileURL = pickerAsset.fileURL
            let storedFile = try await fileStorage.importFile(from: fileURL, space: space)

            // Import the companion video for Live Photos, then clean up the temp file.
            var companionRelativePath: String? = nil
            if let companionURL = pickerAsset.companionVideoURL {
                do {
                    companionRelativePath = try fileStorage.importCompanionFile(from: companionURL, space: space)
                } catch {
                    try? fileStorage.removeFile(relativePath: storedFile.relativePath)
                    throw error
                }
            }

            let effectiveMediaKind: MediaKind = (companionRelativePath != nil) ? .livePhoto : storedFile.mediaKind

            let item = VaultItem(
                name: fallbackName,
                createdAt: .now,
                importedAt: .now,
                lastExportedAt: nil,
                originalCapturedAt: storedFile.originalCapturedAt,
                mediaKind: effectiveMediaKind,
                space: space,
                relativePath: storedFile.relativePath,
                originalFilename: storedFile.originalFilename,
                contentTypeIdentifier: storedFile.contentTypeIdentifier,
                locationLatitude: storedFile.locationLatitude,
                locationLongitude: storedFile.locationLongitude,
                livePhotoCompanionRelativePath: companionRelativePath,
                videoDuration: storedFile.videoDuration
            )

            if let targetAlbum = userAlbum(for: albumID) {
                item.albums.append(targetAlbum)
            }
            if importIntoStrongProtection {
                enableStrongProtection(for: item)
            }

            switch effectiveMediaKind {
            case .photo, .livePhoto: photoCount += 1
            case .video: videoCount += 1
            }

            items.append(item)
            if let assetID = pickerAsset.assetIdentifier, !assetID.isEmpty {
                importedSystemAssetIdentifiers.append(assetID)
            }
            updateImportProgress(
                title: String(localized: "写入媒体索引"),
                detail: String.localizedStringWithFormat(String(localized: "已完成 %1$lld / %2$lld"), index + 1, pickerAssets.count),
                currentIndex: index + 1,
                totalCount: pickerAssets.count
            )
        }

        didFinish = true
        try persistCurrentState()
        refresh()
        return (
            summary: MediaImportResultSummary(photoCount: photoCount, videoCount: videoCount),
            importedSystemAssetIdentifiers: importedSystemAssetIdentifiers
        )
    }

    private func updateImportProgress(title: String, detail: String, currentIndex: Int, totalCount: Int) {
        importProgressTitle = title
        importProgressDetail = detail
        let safeTotal = max(totalCount, 1)
        importProgressValue = min(max(Double(currentIndex) / Double(safeTotal), 0), 1)
    }

    private func finishImport(
        with summary: MediaImportResultSummary,
        importedSystemAssetIdentifiers: [String] = []
    ) {
        activeImportTask = nil
        isImportingMedia = false
        importProgressValue = 1
        if !importedSystemAssetIdentifiers.isEmpty {
            importedSystemAssetIdentifiersBySummaryID[summary.id] = importedSystemAssetIdentifiers
        }
        importResultSummary = summary
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func failImport(with message: String) {
        activeImportTask = nil
        isImportingMedia = false
        lastErrorMessage = message
    }

    private func cancelImportState(message: String) {
        activeImportTask = nil
        isImportingMedia = false
        lastErrorMessage = message
    }

    func importSharedPendingItemsIfNeeded() {
        let store = SharedImportStore.shared
        let pendingEntries = store.pendingEntries.filter { $0.spaceRawValue == space.rawValue }
        guard !pendingEntries.isEmpty, !isImportingMedia else { return }
        guard validateBatchImportCount(pendingEntries.count) else { return }
        guard checkImportQuota(requestedCount: pendingEntries.count) else { return }
        guard let albumID = albums.first(where: { $0.kind == .allPhotos })?.id ?? albums.first?.id else { return }

        startImport(totalCount: pendingEntries.count, albumID: albumID, sourceDescription: String(localized: "分享扩展"))
        activeImportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var importedEntries: [SharedImportQueueEntry] = []
            var photoCount = 0
            var videoCount = 0
            var lastSkippedError: String?
            var didFinish = false
            defer {
                if !didFinish, !importedEntries.isEmpty, !self.items.isEmpty {
                    do {
                        try self.persistCurrentState()
                        store.removeEntries(importedEntries)
                        self.refresh()
                    } catch {
                        self.lastErrorMessage = error.localizedDescription
                    }
                }
            }

            do {
                for (index, entry) in pendingEntries.enumerated() {
                    try Task.checkCancellation()
                    self.updateImportProgress(
                        title: String(localized: "正在加密导入"),
                        detail: String.localizedStringWithFormat(String(localized: "正在处理 %@"), entry.originalFilename),
                        currentIndex: index,
                        totalCount: pendingEntries.count
                    )

                    do {
                        let url = try store.fileURL(for: entry)
                        let storedFile = try await self.fileStorage.importFile(from: url, space: self.space)
                        var companionRelativePath: String?
                        if let companionURL = try store.companionFileURL(for: entry),
                           FileManager.default.fileExists(atPath: companionURL.path(percentEncoded: false)) {
                            do {
                                companionRelativePath = try self.fileStorage.importCompanionFile(from: companionURL, space: self.space)
                            } catch {
                                try? self.fileStorage.removeFile(relativePath: storedFile.relativePath)
                                throw error
                            }
                        }
                        let effectiveMediaKind: MediaKind = (companionRelativePath != nil) ? .livePhoto : storedFile.mediaKind
                        let item = VaultItem(
                            name: self.availableItemName(for: storedFile.displayName),
                            createdAt: .now,
                            importedAt: .now,
                            lastExportedAt: nil,
                            originalCapturedAt: storedFile.originalCapturedAt,
                            mediaKind: effectiveMediaKind,
                            space: self.space,
                            relativePath: storedFile.relativePath,
                            originalFilename: storedFile.originalFilename,
                            contentTypeIdentifier: storedFile.contentTypeIdentifier,
                            locationLatitude: storedFile.locationLatitude,
                            locationLongitude: storedFile.locationLongitude,
                            livePhotoCompanionRelativePath: companionRelativePath,
                            videoDuration: storedFile.videoDuration
                        )

                        switch effectiveMediaKind {
                        case .photo, .livePhoto: photoCount += 1
                        case .video: videoCount += 1
                        }

                        self.items.append(item)
                        importedEntries.append(entry)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if self.shouldPreserveSharedQueueEntry(on: error) {
                            throw error
                        }
                        lastSkippedError = error.localizedDescription
                        store.removeEntries([entry])
                    }

                    self.updateImportProgress(
                        title: String(localized: "写入媒体索引"),
                        detail: String.localizedStringWithFormat(String(localized: "已完成 %1$lld / %2$lld"), index + 1, pendingEntries.count),
                        currentIndex: index + 1,
                        totalCount: pendingEntries.count
                    )
                }

                didFinish = true
                if !importedEntries.isEmpty {
                    try self.persistCurrentState()
                    store.removeEntries(importedEntries)
                    self.refresh()
                    self.finishImport(with: MediaImportResultSummary(photoCount: photoCount, videoCount: videoCount))
                } else if let lastSkippedError {
                    self.failImport(with: lastSkippedError)
                } else {
                    self.activeImportTask = nil
                    self.isImportingMedia = false
                }
            } catch is CancellationError {
                self.cancelImportState(message: String(localized: "分享导入已停止。"))
            } catch {
                self.failImport(with: error.localizedDescription)
            }
        }
    }

    private func shouldPreserveSharedQueueEntry(on error: Error) -> Bool {
        if case .keyUnavailable = error as? VaultCryptoError {
            return true
        }
        if let sharedError = error as? SharedImportError, case .appGroupUnavailable = sharedError {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC) {
            return true
        }
        return false
    }

    private func saveAndRefresh() {
        do {
            try persistCurrentState()
            refresh()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func saveAndRefreshWithBatchDeleteLogs() {
        do {
            batchDeleteLog("batchDelete.save.begin", "albums=\(albums.count) items=\(items.count)")
            try persistCurrentState()
            batchDeleteLog("batchDelete.save.finish", "albums=\(albums.count) items=\(items.count)")
            batchDeleteLog("batchDelete.refresh.begin", "")
            refresh()
            batchDeleteLog("batchDelete.refresh.finish", "albums=\(albums.count) items=\(items.count)")
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func persistCurrentState() throws {
        try metadataStore.saveSnapshot(space: space, albums: albums, items: items)
        syncSharedImportAppState()
    }

    private func batchDeleteLog(_ name: String, _ details: String) {
        #if DEBUG
        let suffix = details.isEmpty ? "" : " \(details)"
        print("[MediaLibraryDebug] \(name)\(suffix)")
        #endif
    }

    private func normalizeStoredPaths(in fetchedItems: [VaultItem]) -> Bool {
        var didChange = false

        for item in fetchedItems {
            let normalizedPath = fileStorage.normalizedRelativePath(for: item.relativePath)
            if normalizedPath != item.relativePath {
                item.relativePath = normalizedPath
                item.updatedAt = .now
                didChange = true
            }
        }

        return didChange
    }

    private func migratePlaintextFilesIfNeeded(in fetchedItems: [VaultItem]) {
        for item in fetchedItems {
            do {
                try fileStorage.migrateFileToEncryptedStorageIfNeeded(relativePath: item.relativePath, space: item.space)
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }
        for album in albums {
            guard let coverPath = album.coverImageRelativePath else { continue }
            _ = try? fileStorage.migrateFileToEncryptedStorageIfNeeded(relativePath: coverPath, space: space)
        }
    }

    private func items(for album: VaultAlbum, limit: Int? = nil) -> [VaultItem] {
        if let limit {
            return itemsPage(for: album, limit: limit).items
        }

        let filteredItems = filteredItems(for: album)
        let sortedItems: [VaultItem]

        switch album.sortOption {
        case .newestFirst:
            sortedItems = filteredItems.sorted { $0.createdAt > $1.createdAt }
        case .oldestFirst:
            sortedItems = filteredItems.sorted { $0.createdAt < $1.createdAt }
        case .nameAscending:
            sortedItems = filteredItems.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .nameDescending:
            sortedItems = filteredItems.sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .custom:
            let rank = customRank(for: album)
            sortedItems = filteredItems.sorted {
                let left = rank[$0.id] ?? .max
                let right = rank[$1.id] ?? .max
                if left != right {
                    return left < right
                }
                return $0.createdAt > $1.createdAt
            }
        }

        guard let limit, sortedItems.count > limit else {
            return sortedItems
        }
        return Array(sortedItems.prefix(limit))
    }

    private func itemsPage(for album: VaultAlbum, limit: Int) -> MediaItemsPage {
        let safeLimit = max(limit, 0)
        guard safeLimit > 0 else {
            return MediaItemsPage(items: [], totalCount: filteredItemCount(for: album))
        }

        #if DEBUG
        let albumDetails = "album=\(MediaPerformanceLog.idHash(album.id)) limit=\(safeLimit) sort=\(album.sortOption)"
        return MediaPerformanceLog.measure("viewModel.itemsPage.filterSort", albumDetails) {
            itemsPageBody(for: album, limit: safeLimit)
        }
        #else
        return itemsPageBody(for: album, limit: safeLimit)
        #endif
    }

    private func itemsPageBody(for album: VaultAlbum, limit safeLimit: Int) -> MediaItemsPage {
        switch album.sortOption {
        case .newestFirst:
            return topItemsPage(for: album, limit: safeLimit) { $0.createdAt > $1.createdAt }
        case .oldestFirst:
            return topItemsPage(for: album, limit: safeLimit) { $0.createdAt < $1.createdAt }
        case .nameAscending:
            return topItemsPage(for: album, limit: safeLimit) {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        case .nameDescending:
            return topItemsPage(for: album, limit: safeLimit) {
                $0.name.localizedStandardCompare($1.name) == .orderedDescending
            }
        case .custom:
            let rank = customRank(for: album)
            return topItemsPage(for: album, limit: safeLimit) { left, right in
                let leftRank = rank[left.id] ?? Int.max
                let rightRank = rank[right.id] ?? Int.max
                if leftRank != rightRank {
                    return leftRank < rightRank
                }
                return left.createdAt > right.createdAt
            }
        }
    }

    private func topItemsPage(
        for album: VaultAlbum,
        limit: Int,
        areInIncreasingOrder: (VaultItem, VaultItem) -> Bool
    ) -> MediaItemsPage {
        #if DEBUG
        let start = CFAbsoluteTimeGetCurrent()
        let albumHash = MediaPerformanceLog.idHash(album.id)
        MediaPerformanceLog.setStage("items-filter-sort")
        #endif
        var totalCount = 0
        var pageItems: [VaultItem] = []
        pageItems.reserveCapacity(limit)

        for item in items where itemMatches(item, album: album) {
            totalCount += 1
            pageItems.append(item)

            if pageItems.count > limit * 2 {
                pageItems.sort(by: areInIncreasingOrder)
                pageItems.removeSubrange(limit..<pageItems.count)
            }
        }

        pageItems.sort(by: areInIncreasingOrder)
        if pageItems.count > limit {
            pageItems.removeSubrange(limit..<pageItems.count)
        }
        #if DEBUG
        MediaPerformanceLog.mark(
            "viewModel.topItemsPage.complete",
            "album=\(albumHash) total=\(totalCount) page=\(pageItems.count) scanned=\(items.count) duration=\(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - start) * 1000))ms"
        )
        #endif
        return MediaItemsPage(items: pageItems, totalCount: totalCount)
    }

    private func filteredItems(for album: VaultAlbum) -> [VaultItem] {
        #if DEBUG
        return MediaPerformanceLog.measure(
            "viewModel.filteredItems",
            "album=\(MediaPerformanceLog.idHash(album.id)) totalItems=\(items.count)"
        ) {
            items.filter { itemMatches($0, album: album) }
        }
        #else
        items.filter { itemMatches($0, album: album) }
        #endif
    }

    private func filteredItemCount(for album: VaultAlbum) -> Int {
        #if DEBUG
        return MediaPerformanceLog.measure(
            "viewModel.filteredItemCount",
            "album=\(MediaPerformanceLog.idHash(album.id)) totalItems=\(items.count)"
        ) {
            items.reduce(into: 0) { count, item in
                if itemMatches(item, album: album) {
                    count += 1
                }
            }
        }
        #else
        items.reduce(into: 0) { count, item in
            if itemMatches(item, album: album) {
                count += 1
            }
        }
        #endif
    }

    private func customRank(for album: VaultAlbum) -> [UUID: Int] {
        album.customOrderedUUIDs.enumerated().reduce(into: [UUID: Int]()) { partialResult, pair in
            partialResult[pair.element] = partialResult[pair.element] ?? pair.offset
        }
    }

    private func firstFilteredItem(for album: VaultAlbum) -> VaultItem? {
        items.first { itemMatches($0, album: album) }
    }

    private func itemMatches(_ item: VaultItem, album: VaultAlbum) -> Bool {
        switch album.kind {
        case .allPhotos:
            return (item.mediaKind == .photo || item.mediaKind == .livePhoto) && !item.isInTrash && !item.isArchived && !item.isStrongProtected
        case .allVideos:
            return item.mediaKind == .video && !item.isInTrash && !item.isArchived && !item.isStrongProtected
        case .custom:
            return !item.isInTrash && !item.isArchived && !item.isStrongProtected && item.albums.contains(where: { $0.id == album.id })
        case .secureLibrary:
            return !item.isInTrash && !item.isArchived && item.isStrongProtected
        case .secureCustom:
            return !item.isInTrash && !item.isArchived && item.isStrongProtected && item.albums.contains(where: { $0.id == album.id })
        case .trash:
            return item.isInTrash
        case .archive:
            return item.isArchived && !item.isInTrash
        }
    }

    private func refreshCustomOrder(for albumID: UUID) {
        guard let targetAlbum = album(for: albumID) else { return }
        targetAlbum.customOrderedUUIDs = customOrderedIDs(for: albumID)
    }

    private func customOrderedIDs(for albumID: UUID) -> [UUID] {
        guard let targetAlbum = album(for: albumID) else { return [] }

        let filtered = filteredItems(for: targetAlbum)
        let currentIDs = Set(filtered.map(\.id))
        let existing = targetAlbum.customOrderedUUIDs.filter { currentIDs.contains($0) }
        let missing = filtered.map(\.id).filter { !existing.contains($0) }
        return existing + missing
    }

    private func resolvedCover(for album: VaultAlbum) -> (title: String?, item: VaultItem?, systemImage: String?) {
        guard !album.isSecureAlbum, album.showsCover else {
            return (nil, nil, nil)
        }

        if let coverSymbolName = album.coverSymbolName {
            return (nil, nil, coverSymbolName)
        }

        if let coverItemID = album.coverItemID,
           let coverItem = items.first(where: { $0.id == coverItemID && itemMatches($0, album: album) }) {
            return (coverItem.name, coverItem, nil)
        }

        if let firstItem = firstFilteredItem(for: album) {
            return (firstItem.name, firstItem, nil)
        }

        return (nil, nil, nil)
    }

    private func sortedLibraryAlbums(_ source: [VaultAlbum]) -> [VaultAlbum] {
        switch librarySortOption {
        case .manual:
            return source.sorted { left, right in
                left.libraryOrderIndex < right.libraryOrderIndex
            }
        case .nameAscending:
            return source.sorted { left, right in
                let comparison = left.displayName.localizedStandardCompare(right.displayName)
                if comparison == .orderedSame {
                    return left.libraryOrderIndex < right.libraryOrderIndex
                }
                return comparison == .orderedAscending
            }
        case .nameDescending:
            return source.sorted { left, right in
                let comparison = left.displayName.localizedStandardCompare(right.displayName)
                if comparison == .orderedSame {
                    return left.libraryOrderIndex < right.libraryOrderIndex
                }
                return comparison == .orderedDescending
            }
        case .custom:
            return source.sorted { left, right in
                return left.libraryOrderIndex < right.libraryOrderIndex
            }
        }
    }

    private func defaultSystemImage(for album: VaultAlbum) -> String {
        switch album.kind {
        case .allVideos:
            return "video"
        case .allPhotos:
            return "photo"
        case .secureLibrary:
            return "lock.shield"
        case .secureCustom:
            return "lock.rectangle.stack"
        case .custom:
            return "photo.on.rectangle"
        case .trash:
            return "trash"
        case .archive:
            return "archivebox"
        }
    }

    private func isUserManagedAlbum(_ album: VaultAlbum) -> Bool {
        album.kind == .custom || album.kind == .secureCustom
    }

    private var librarySortOptionKey: String {
        switch space {
        case .spaceA:
            AppSettingsKey.spaceALibrarySortOption
        case .spaceB:
            AppSettingsKey.spaceBLibrarySortOption
        }
    }

    private var visibleLibraryAlbums: [VaultAlbum] {
        albums.filter { album in
            album.kind != .trash &&
            album.kind != .archive &&
            (secureFeatureEnabled || !album.isSecureAlbum)
        }
    }

    private func availableAlbumName(for name: String, excluding excludedID: UUID? = nil) -> String {
        var candidate = name
        var index = 2

        while albums.contains(where: { $0.id != excludedID && $0.name == candidate }) {
            candidate = "\(name) \(index)"
            index += 1
        }

        return candidate
    }

    private func availableAlbumCopyName(for name: String) -> String {
        var candidate = copyName(for: name)
        var index = 2

        while albums.contains(where: { $0.name == candidate }) {
            candidate = String.localizedStringWithFormat(String(localized: "%1$@ 副本 %2$lld"), name, index)
            index += 1
        }

        return candidate
    }

    private func availableItemName(for name: String, excluding excludedID: UUID? = nil) -> String {
        var candidate = name
        var index = 2

        while items.contains(where: { $0.id != excludedID && $0.name == candidate }) {
            candidate = "\(name) \(index)"
            index += 1
        }

        return candidate
    }

    private func nextImportedMediaOrdinal() -> Int {
        let prefix = "Imported Media "
        let ordinals = items.compactMap { item -> Int? in
            guard item.name.hasPrefix(prefix) else { return nil }
            let suffix = item.name.dropFirst(prefix.count)
            return Int(suffix)
        }
        return (ordinals.max() ?? 0) + 1
    }

    private func itemCountText(_ count: Int) -> String {
        String.localizedStringWithFormat(String(localized: "%lld 项"), count)
    }

    private func copyName(for name: String) -> String {
        String.localizedStringWithFormat(String(localized: "%@ 副本"), name)
    }

    private var trashRetentionDays: Int {
        let storedDays = UserDefaults.standard.integer(forKey: AppSettingsKey.trashRetentionDays)
        return storedDays > 0 ? storedDays : AppSettingsKey.defaultTrashRetentionDays
    }

    private func syncSharedImportAppState() {
        var state = SharedImportStore.shared.appState
        switch space {
        case .spaceA:
            state.spaceACount = items.count
        case .spaceB:
            state.spaceBCount = items.count
        }
        state.currentTierRawValue = SubscriptionManager.shared.purchasedTier.rawValue
        state.spaceADisplayName = SpaceDisplaySettings.displayName(for: .spaceA)
        state.spaceBDisplayName = SpaceDisplaySettings.displayName(for: .spaceB)
        state.isSpaceBConfigured = AppLockService().isPasscodeConfigured(for: .spaceB)
        SharedImportStore.shared.appState = state
    }
}
