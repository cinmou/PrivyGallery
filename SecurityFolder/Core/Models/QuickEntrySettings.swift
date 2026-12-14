import Foundation

enum QuickEntryTargetSpace: String, CaseIterable, Codable, Identifiable, Sendable {
    case followDefault
    case spaceA
    case spaceB

    var id: String { rawValue }
}

struct ResolvedQuickEntry: Equatable, Sendable {
    let trigger: QuickEntryTrigger
    let targetSpace: VaultSpaceKind
    let usesExplicitSpace: Bool
}

/// 仅保存在主应用沙盒 `UserDefaults.standard` 的私密归属表与控制中心目标配置。
/// Widget 扩展侧完全不可见具体空间归属，防止长按编辑小组件或检查共享容器暴露双空间。
enum QuickEntrySettingsStore {
    private static let albumSpacesStorageKey = "PrivyGallery.WidgetFacadeAlbumSpaces.v1"
    private static let controlCenterTargetSpaceKey = "PrivyGallery.ControlCenterTargetSpace.v1"

    // MARK: - 控制中心目标空间

    static func controlCenterTargetSpace(defaults: UserDefaults = .standard) -> QuickEntryTargetSpace {
        guard let rawValue = defaults.string(forKey: controlCenterTargetSpaceKey),
              let target = QuickEntryTargetSpace(rawValue: rawValue) else {
            return .followDefault
        }
        return target
    }

    static func setControlCenterTargetSpace(
        _ target: QuickEntryTargetSpace,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(target.rawValue, forKey: controlCenterTargetSpaceKey)
    }

    // MARK: - 门面相册私密空间归属表

    static func loadAlbumSpaces(defaults: UserDefaults = .standard) -> [UUID: VaultSpaceKind] {
        guard let data = defaults.data(forKey: albumSpacesStorageKey),
              let raw = try? JSONDecoder().decode([String: VaultSpaceKind].self, from: data) else {
            return [:]
        }
        var result: [UUID: VaultSpaceKind] = [:]
        for (rawID, space) in raw {
            if let uuid = UUID(uuidString: rawID) {
                result[uuid] = space
            }
        }
        return result
    }

    static func saveAlbumSpaces(
        _ albumSpaces: [UUID: VaultSpaceKind],
        defaults: UserDefaults = .standard
    ) {
        let raw = Dictionary(uniqueKeysWithValues: albumSpaces.map { ($0.key.uuidString, $0.value) })
        if let data = try? JSONEncoder().encode(raw) {
            defaults.set(data, forKey: albumSpacesStorageKey)
        }
    }

    static func space(for albumID: UUID, defaults: UserDefaults = .standard) -> VaultSpaceKind? {
        loadAlbumSpaces(defaults: defaults)[albumID]
    }

    static func setSpace(
        _ space: VaultSpaceKind,
        for albumID: UUID,
        defaults: UserDefaults = .standard
    ) {
        var map = loadAlbumSpaces(defaults: defaults)
        map[albumID] = space
        saveAlbumSpaces(map, defaults: defaults)
    }

    static func removeSpaceMapping(
        for albumID: UUID,
        defaults: UserDefaults = .standard
    ) {
        var map = loadAlbumSpaces(defaults: defaults)
        if map.removeValue(forKey: albumID) != nil {
            saveAlbumSpaces(map, defaults: defaults)
        }
    }

    // MARK: - 按空间管理门面相册（每个空间最多 1 个）

    static func facadeAlbums(
        for space: VaultSpaceKind,
        defaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = nil
    ) -> [WidgetFacadePublicAlbum] {
        guard let resolvedSharedDefaults = sharedDefaults ?? WidgetFacadeStore.appGroupDefaults() else {
            return []
        }
        let publicAlbums = WidgetFacadeStore.loadPublicAlbums(defaults: resolvedSharedDefaults)
        let publicIDs = Set(publicAlbums.map(\.id))

        var albumSpaces = loadAlbumSpaces(defaults: defaults)
        let cleaned = albumSpaces.filter { publicIDs.contains($0.key) }
        if cleaned.count != albumSpaces.count {
            albumSpaces = cleaned
            saveAlbumSpaces(cleaned, defaults: defaults)
        }

        return publicAlbums.filter { albumSpaces[$0.id] == space }
    }

    static func canCreateFacadeAlbum(
        for space: VaultSpaceKind,
        defaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = nil
    ) -> Bool {
        facadeAlbums(for: space, defaults: defaults, sharedDefaults: sharedDefaults).count
            < QuickEntryConstants.maxFacadeAlbumsPerSpace
    }

    @discardableResult
    static func saveFacadeAlbum(
        _ album: WidgetFacadePublicAlbum,
        for space: VaultSpaceKind,
        defaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = nil,
        reloadTimelines: Bool = true
    ) -> Bool {
        let existingInSpace = facadeAlbums(for: space, defaults: defaults, sharedDefaults: sharedDefaults)
        let isUpdatingExisting = existingInSpace.contains(where: { $0.id == album.id })
        guard isUpdatingExisting || existingInSpace.count < QuickEntryConstants.maxFacadeAlbumsPerSpace else {
            return false
        }

        setSpace(space, for: album.id, defaults: defaults)
        WidgetFacadeStore.upsertPublicAlbum(
            album,
            defaults: sharedDefaults,
            reloadTimelines: reloadTimelines
        )
        return true
    }

    static func deleteFacadeAlbum(
        id: UUID,
        defaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = nil,
        containerURL: URL? = nil,
        reloadTimelines: Bool = true
    ) {
        removeSpaceMapping(for: id, defaults: defaults)
        WidgetFacadeStore.deletePublicAlbum(
            id: id,
            defaults: sharedDefaults,
            containerURL: containerURL,
            reloadTimelines: reloadTimelines
        )
    }

    static func handleSpaceDeletion(
        deletedSpace: VaultSpaceKind,
        hasSurvivingSpace: Bool,
        defaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = nil,
        containerURL: URL? = nil,
        reloadTimelines: Bool = true
    ) {
        let resolvedSharedDefaults = sharedDefaults ?? WidgetFacadeStore.appGroupDefaults()

        if !hasSurvivingSpace {
            if let rootURL = WidgetFacadeStore.facadeAlbumsRootURL(containerURL: containerURL),
               FileManager.default.fileExists(atPath: rootURL.path()) {
                try? FileManager.default.removeItem(at: rootURL)
            }
            if let resolvedSharedDefaults {
                WidgetFacadeStore.savePublicAlbums([], defaults: resolvedSharedDefaults, reloadTimelines: false)
                resolvedSharedDefaults.removeObject(forKey: QuickEntryConstants.handoffKindKey)
                resolvedSharedDefaults.removeObject(forKey: QuickEntryConstants.handoffAlbumIDKey)
                resolvedSharedDefaults.removeObject(forKey: QuickEntryConstants.handoffTimestampKey)
                resolvedSharedDefaults.removeObject(forKey: QuickEntryConstants.legacyHandoffSlotKey)
                resolvedSharedDefaults.removeObject(forKey: QuickEntryConstants.legacyHandoffTimestampKey)
            }
            saveAlbumSpaces([:], defaults: defaults)
            setControlCenterTargetSpace(.followDefault, defaults: defaults)
            if reloadTimelines {
                WidgetFacadeStore.reloadWidgetTimelines()
            }
            return
        }

        var albumSpaces = loadAlbumSpaces(defaults: defaults)
        let deletedAlbumIDs = albumSpaces.compactMap { id, space in
            space == deletedSpace ? id : nil
        }

        for albumID in deletedAlbumIDs {
            albumSpaces.removeValue(forKey: albumID)
            WidgetFacadeStore.deletePublicAlbum(
                id: albumID,
                defaults: resolvedSharedDefaults,
                containerURL: containerURL,
                reloadTimelines: false
            )
        }

        if deletedSpace == .spaceA {
            for (albumID, mappedSpace) in albumSpaces where mappedSpace == .spaceB {
                albumSpaces[albumID] = .spaceA
            }

            switch controlCenterTargetSpace(defaults: defaults) {
            case .spaceB:
                setControlCenterTargetSpace(.spaceA, defaults: defaults)
            case .spaceA:
                setControlCenterTargetSpace(.followDefault, defaults: defaults)
            case .followDefault:
                break
            }
        } else {
            if controlCenterTargetSpace(defaults: defaults) == .spaceB {
                setControlCenterTargetSpace(.followDefault, defaults: defaults)
            }
        }

        saveAlbumSpaces(albumSpaces, defaults: defaults)
        if reloadTimelines {
            WidgetFacadeStore.reloadWidgetTimelines()
        }
    }

    // MARK: - 快捷入口目标空间解析

    static func resolve(
        trigger: QuickEntryTrigger,
        isSpaceBConfigured: Bool,
        biometricSettings: BiometricUnlockSettings = BiometricUnlockSettings.load(),
        isInnerDisplay: Bool = false,
        supportsDisplaySplit: Bool = false,
        defaults: UserDefaults = .standard
    ) -> ResolvedQuickEntry {
        let defaultSpace = biometricSettings.resolvedSpace(
            isInnerDisplay: isInnerDisplay,
            supportsDisplaySplit: supportsDisplaySplit
        )
        let safeDefaultSpace: VaultSpaceKind = (defaultSpace == .spaceB && !isSpaceBConfigured) ? .spaceA : defaultSpace

        switch trigger {
        case .blankWidget, .disguiseCamera:
            return ResolvedQuickEntry(
                trigger: trigger,
                targetSpace: safeDefaultSpace,
                usesExplicitSpace: false
            )

        case let .facadeAlbum(albumID):
            if let mappedSpace = loadAlbumSpaces(defaults: defaults)[albumID] {
                switch mappedSpace {
                case .spaceA:
                    return ResolvedQuickEntry(
                        trigger: trigger,
                        targetSpace: .spaceA,
                        usesExplicitSpace: true
                    )
                case .spaceB:
                    if isSpaceBConfigured {
                        return ResolvedQuickEntry(
                            trigger: trigger,
                            targetSpace: .spaceB,
                            usesExplicitSpace: true
                        )
                    }
                }
            }
            return ResolvedQuickEntry(
                trigger: trigger,
                targetSpace: safeDefaultSpace,
                usesExplicitSpace: false
            )

        case .controlCenter:
            let configuredTarget = controlCenterTargetSpace(defaults: defaults)
            switch configuredTarget {
            case .followDefault:
                return ResolvedQuickEntry(
                    trigger: trigger,
                    targetSpace: safeDefaultSpace,
                    usesExplicitSpace: false
                )
            case .spaceA:
                return ResolvedQuickEntry(
                    trigger: trigger,
                    targetSpace: .spaceA,
                    usesExplicitSpace: true
                )
            case .spaceB:
                if isSpaceBConfigured {
                    return ResolvedQuickEntry(
                        trigger: trigger,
                        targetSpace: .spaceB,
                        usesExplicitSpace: true
                    )
                }
                return ResolvedQuickEntry(
                    trigger: trigger,
                    targetSpace: safeDefaultSpace,
                    usesExplicitSpace: false
                )
            }
        }
    }
}
