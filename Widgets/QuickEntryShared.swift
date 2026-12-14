import AppIntents
import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

nonisolated enum QuickEntryConstants {
    static let appGroupIdentifier = "group.com.cinmouice.MediaVault"
    static let maxFacadeAlbumsPerSpace = 1
    static let maxPhotosPerFacadeAlbum = 9
    static let facadeAlbumsDirectoryName = "WidgetFacadeAlbums"

    static let urlScheme = "privygallery"
    static let urlHost = "quick-entry"
    static let kindQueryItemName = "kind"
    static let albumIDQueryItemName = "id"
    static let blankKindValue = "blank"
    static let cameraKindValue = "camera"
    static let albumKindValue = "album"
    static let controlKindValue = "control"

    static let publicAlbumsDefaultsKey = "WidgetFacade.publicAlbums.v1"
    static let isProUnlockedDefaultsKey = "WidgetFacade.isProUnlocked.v1"

    static let handoffKindKey = "QuickEntry.pendingKind.v2"
    static let handoffAlbumIDKey = "QuickEntry.pendingAlbumID.v2"
    static let handoffTimestampKey = "QuickEntry.pendingTimestamp.v2"
    static let legacyHandoffSlotKey = "QuickEntry.pendingSlotID"
    static let legacyHandoffTimestampKey = "QuickEntry.pendingTimestamp"
    static let handoffLifetimeSeconds: TimeInterval = 20
}

extension Notification.Name {
    static let vaultDidReceiveQuickEntry = Notification.Name("vaultDidReceiveQuickEntry")
}

/// 门面相册小组件的边框外观样式。
nonisolated enum WidgetBorderStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case none
    case thinWhite
    case thinDark
    case woodFrame

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        if rawValue == "polaroid" {
            self = .thinWhite
        } else if let style = Self(rawValue: rawValue) {
            self = style
        } else {
            self = .none
        }
    }

    var displayTitle: String {
        switch self {
        case .none:
            return String(localized: "无边框")
        case .thinWhite:
            return String(localized: "留白卡纸")
        case .thinDark:
            return String(localized: "金属黑框")
        case .woodFrame:
            return String(localized: "原木相框")
        }
    }
}

/// 供桌面长按「编辑小组件」直接选择相框样式的参数选项。
nonisolated enum WidgetFrameOption: String, AppEnum, CaseIterable, Sendable {
    case followAlbum
    case none
    case thinWhite
    case thinDark
    case woodFrame

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "相框")
    }

    static var caseDisplayRepresentations: [WidgetFrameOption: DisplayRepresentation] {
        [
            .followAlbum: DisplayRepresentation(title: "跟随相册"),
            .none: DisplayRepresentation(title: "无边框"),
            .thinWhite: DisplayRepresentation(title: "留白卡纸"),
            .thinDark: DisplayRepresentation(title: "金属黑框"),
            .woodFrame: DisplayRepresentation(title: "原木相框")
        ]
    }

    func resolved(fallback: WidgetBorderStyle) -> WidgetBorderStyle {
        switch self {
        case .followAlbum:
            return fallback
        case .none:
            return .none
        case .thinWhite:
            return .thinWhite
        case .thinDark:
            return .thinDark
        case .woodFrame:
            return .woodFrame
        }
    }
}

/// 门面相册小组件的照片轮播间隔。
nonisolated enum WidgetRotationInterval: String, Codable, Sendable, CaseIterable, Identifiable {
    case never
    case fifteenMinutes
    case thirtyMinutes
    case hourly
    case daily

    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .never:
            return nil
        case .fifteenMinutes:
            return 15 * 60
        case .thirtyMinutes:
            return 30 * 60
        case .hourly:
            return 60 * 60
        case .daily:
            return 24 * 60 * 60
        }
    }

    var displayTitle: String {
        switch self {
        case .never:
            return String(localized: "固定首张")
        case .fifteenMinutes:
            return String(localized: "每 15 分钟")
        case .thirtyMinutes:
            return String(localized: "每 30 分钟")
        case .hourly:
            return String(localized: "每小时")
        case .daily:
            return String(localized: "每天")
        }
    }
}

/// 暴露给桌面小组件扩展的单张门面照片元数据。
/// 仅保存源图/展示图文件名与归一化裁剪参数，不包含任何空间或保险箱媒体索引信息。
nonisolated struct WidgetFacadePhotoItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: UUID
    var sourceFilename: String
    var displayFilename: String
    var cropScale: Double
    var cropOffsetX: Double
    var cropOffsetY: Double

    init(
        id: UUID = UUID(),
        sourceFilename: String,
        displayFilename: String,
        cropScale: Double = 1.0,
        cropOffsetX: Double = 0.0,
        cropOffsetY: Double = 0.0
    ) {
        self.id = id
        self.sourceFilename = sourceFilename
        self.displayFilename = displayFilename
        self.cropScale = cropScale
        self.cropOffsetX = cropOffsetX
        self.cropOffsetY = cropOffsetY
    }

    static func makeSourceFilename(for id: UUID) -> String {
        "src_\(id.uuidString).jpg"
    }

    static func makeDisplayFilename(for id: UUID) -> String {
        "disp_\(id.uuidString).jpg"
    }
}

/// 暴露给桌面小组件扩展的公开门面相册模型。
/// 绝对不包含任何空间标识字段，防止扩展侧或系统小组件编辑列表泄露双空间。
nonisolated struct WidgetFacadePublicAlbum: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var photos: [WidgetFacadePhotoItem]
    var borderStyle: WidgetBorderStyle
    var showsTitle: Bool
    var rotationInterval: WidgetRotationInterval
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        photos: [WidgetFacadePhotoItem] = [],
        borderStyle: WidgetBorderStyle = .none,
        showsTitle: Bool = false,
        rotationInterval: WidgetRotationInterval = .hourly,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.title = title
        self.photos = Array(photos.prefix(QuickEntryConstants.maxPhotosPerFacadeAlbum))
        self.borderStyle = borderStyle
        self.showsTitle = showsTitle
        self.rotationInterval = rotationInterval
        self.updatedAt = updatedAt
    }
}

/// 跨进程共享的门面相册存储（App Group UserDefaults + App Group 容器文件）。
/// 所有方法均标注 `nonisolated`，确保在主应用（MainActor 默认隔离）与 Widget 扩展中均可安全调用。
nonisolated enum WidgetFacadeStore {
    enum StoreError: Error {
        case appGroupUnavailable
        case invalidFilename
    }

    static func appGroupDefaults() -> UserDefaults? {
        UserDefaults(suiteName: QuickEntryConstants.appGroupIdentifier)
    }

    static func loadPublicAlbums(defaults: UserDefaults? = nil) -> [WidgetFacadePublicAlbum] {
        guard let store = defaults ?? appGroupDefaults(),
              let data = store.data(forKey: QuickEntryConstants.publicAlbumsDefaultsKey),
              let albums = try? makeDecoder().decode([WidgetFacadePublicAlbum].self, from: data) else {
            return []
        }
        return albums
    }

    static func publicAlbum(id: UUID, defaults: UserDefaults? = nil) -> WidgetFacadePublicAlbum? {
        loadPublicAlbums(defaults: defaults).first(where: { $0.id == id })
    }

    static func savePublicAlbums(
        _ albums: [WidgetFacadePublicAlbum],
        defaults: UserDefaults? = nil,
        reloadTimelines: Bool = true
    ) {
        guard let store = defaults ?? appGroupDefaults() else { return }
        let normalized = albums.map { album in
            WidgetFacadePublicAlbum(
                id: album.id,
                title: album.title,
                photos: Array(album.photos.prefix(QuickEntryConstants.maxPhotosPerFacadeAlbum)),
                borderStyle: album.borderStyle,
                showsTitle: album.showsTitle,
                rotationInterval: album.rotationInterval,
                updatedAt: album.updatedAt
            )
        }
        if let data = try? makeEncoder().encode(normalized) {
            store.set(data, forKey: QuickEntryConstants.publicAlbumsDefaultsKey)
        }
        if reloadTimelines {
            reloadWidgetTimelines()
        }
    }

    static func upsertPublicAlbum(
        _ album: WidgetFacadePublicAlbum,
        defaults: UserDefaults? = nil,
        reloadTimelines: Bool = true
    ) {
        var albums = loadPublicAlbums(defaults: defaults)
        if let index = albums.firstIndex(where: { $0.id == album.id }) {
            albums[index] = album
        } else {
            albums.append(album)
        }
        savePublicAlbums(albums, defaults: defaults, reloadTimelines: reloadTimelines)
    }

    static func deletePublicAlbum(
        id: UUID,
        defaults: UserDefaults? = nil,
        containerURL: URL? = nil,
        reloadTimelines: Bool = true
    ) {
        var albums = loadPublicAlbums(defaults: defaults)
        albums.removeAll(where: { $0.id == id })
        savePublicAlbums(albums, defaults: defaults, reloadTimelines: false)
        removeAlbumFiles(albumID: id, containerURL: containerURL)
        if reloadTimelines {
            reloadWidgetTimelines()
        }
    }

    static func isProUnlocked(defaults: UserDefaults? = nil) -> Bool {
        guard let store = defaults ?? appGroupDefaults() else { return false }
        return store.bool(forKey: QuickEntryConstants.isProUnlockedDefaultsKey)
    }

    static func setProUnlocked(
        _ unlocked: Bool,
        defaults: UserDefaults? = nil,
        reloadTimelines: Bool = true
    ) {
        guard let store = defaults ?? appGroupDefaults() else { return }
        store.set(unlocked, forKey: QuickEntryConstants.isProUnlockedDefaultsKey)
        if reloadTimelines {
            reloadWidgetTimelines()
        }
    }

    static func facadeAlbumsRootURL(containerURL: URL? = nil) -> URL? {
        guard let base = containerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: QuickEntryConstants.appGroupIdentifier
        ) else {
            return nil
        }
        return base.appendingPathComponent(QuickEntryConstants.facadeAlbumsDirectoryName, isDirectory: true)
    }

    static func albumDirectoryURL(for albumID: UUID, containerURL: URL? = nil) -> URL? {
        facadeAlbumsRootURL(containerURL: containerURL)?
            .appendingPathComponent(albumID.uuidString, isDirectory: true)
    }

    static func ensureAlbumDirectoryURL(for albumID: UUID, containerURL: URL? = nil) throws -> URL {
        guard var directoryURL = albumDirectoryURL(for: albumID, containerURL: containerURL) else {
            throw StoreError.appGroupUnavailable
        }
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directoryURL.path()) {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directoryURL.path()
        )
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? directoryURL.setResourceValues(resourceValues)
        return directoryURL
    }

    static func photoDisplayFileURL(
        albumID: UUID,
        filename: String,
        containerURL: URL? = nil
    ) -> URL? {
        validatedPhotoFileURL(albumID: albumID, filename: filename, containerURL: containerURL)
    }

    static func photoSourceFileURL(
        albumID: UUID,
        filename: String,
        containerURL: URL? = nil
    ) -> URL? {
        validatedPhotoFileURL(albumID: albumID, filename: filename, containerURL: containerURL)
    }

    static func removeAlbumFiles(albumID: UUID, containerURL: URL? = nil) {
        guard let directoryURL = albumDirectoryURL(for: albumID, containerURL: containerURL) else { return }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: directoryURL.path()) {
            try? fileManager.removeItem(at: directoryURL)
        }
    }

    /// 紧急抹除：删除全部门面照片目录，清空 App Group 内的门面相册与待处理启动记录，并刷新小组件时间线。
    static func wipeAllFacadeData(
        defaults: UserDefaults? = nil,
        containerURL: URL? = nil,
        reloadTimelines: Bool = true
    ) {
        let fileManager = FileManager.default
        if let rootURL = facadeAlbumsRootURL(containerURL: containerURL),
           fileManager.fileExists(atPath: rootURL.path()) {
            try? fileManager.removeItem(at: rootURL)
        }
        if let store = defaults ?? appGroupDefaults() {
            store.removeObject(forKey: QuickEntryConstants.publicAlbumsDefaultsKey)
            store.removeObject(forKey: QuickEntryConstants.isProUnlockedDefaultsKey)
            store.removeObject(forKey: QuickEntryConstants.handoffKindKey)
            store.removeObject(forKey: QuickEntryConstants.handoffAlbumIDKey)
            store.removeObject(forKey: QuickEntryConstants.handoffTimestampKey)
            store.removeObject(forKey: QuickEntryConstants.legacyHandoffSlotKey)
            store.removeObject(forKey: QuickEntryConstants.legacyHandoffTimestampKey)
        }
        if reloadTimelines {
            reloadWidgetTimelines()
        }
    }

    static func reloadWidgetTimelines() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    private static func validatedPhotoFileURL(
        albumID: UUID,
        filename: String,
        containerURL: URL?
    ) -> URL? {
        guard isSafeFilename(filename),
              let directoryURL = albumDirectoryURL(for: albumID, containerURL: containerURL) else {
            return nil
        }
        return directoryURL.appendingPathComponent(filename, isDirectory: false)
    }

    private static func isSafeFilename(_ filename: String) -> Bool {
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains("\0"),
              URL(fileURLWithPath: filename).lastPathComponent == filename else {
            return false
        }
        return true
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// 供桌面小组件 `WidgetConfigurationIntent` 选择门面相册用的实体。
/// 只展示用户自定义相册标题或默认的空白快捷启动哨兵，绝不暴露空间信息。
nonisolated struct WidgetFacadeAlbumEntity: AppEntity, Hashable, Sendable {
    static let quickLaunchID = "blank-quick-launch"

    static var quickLaunchEntity: WidgetFacadeAlbumEntity {
        WidgetFacadeAlbumEntity(
            id: quickLaunchID,
            title: String(localized: "快速打开相机")
        )
    }

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "相册")
    }

    static var defaultQuery = WidgetFacadeAlbumEntityQuery()

    let id: String
    let title: String

    var isQuickLaunch: Bool {
        id == Self.quickLaunchID
    }

    var albumUUID: UUID? {
        isQuickLaunch ? nil : UUID(uuidString: id)
    }

    var displayRepresentation: DisplayRepresentation {
        if isQuickLaunch {
            return DisplayRepresentation(title: "快速打开相机")
        }
        return DisplayRepresentation(title: "\(title)")
    }
}

nonisolated struct WidgetFacadeAlbumEntityQuery: EntityQuery {
    init() {}

    func entities(for identifiers: [String]) async throws -> [WidgetFacadeAlbumEntity] {
        guard WidgetFacadeStore.isProUnlocked() else {
            return identifiers.compactMap { identifier in
                identifier == WidgetFacadeAlbumEntity.quickLaunchID
                    ? WidgetFacadeAlbumEntity.quickLaunchEntity
                    : nil
            }
        }
        let albumsByID = Dictionary(
            uniqueKeysWithValues: WidgetFacadeStore.loadPublicAlbums().map { ($0.id.uuidString, $0) }
        )
        return identifiers.compactMap { identifier in
            if identifier == WidgetFacadeAlbumEntity.quickLaunchID {
                return WidgetFacadeAlbumEntity.quickLaunchEntity
            }
            guard let album = albumsByID[identifier] else { return nil }
            return WidgetFacadeAlbumEntity(id: album.id.uuidString, title: album.title)
        }
    }

    func suggestedEntities() async throws -> [WidgetFacadeAlbumEntity] {
        guard WidgetFacadeStore.isProUnlocked() else {
            return [WidgetFacadeAlbumEntity.quickLaunchEntity]
        }
        let albumEntities = WidgetFacadeStore.loadPublicAlbums().map {
            WidgetFacadeAlbumEntity(id: $0.id.uuidString, title: $0.title)
        }
        return [WidgetFacadeAlbumEntity.quickLaunchEntity] + albumEntities
    }

    func defaultResult() async -> WidgetFacadeAlbumEntity? {
        WidgetFacadeAlbumEntity.quickLaunchEntity
    }
}

/// 主应用接收到的快捷入口触发来源。
nonisolated enum QuickEntryTrigger: Equatable, Hashable, Sendable {
    case blankWidget
    case disguiseCamera
    case facadeAlbum(UUID)
    case controlCenter
}

/// 桌面小组件 URL 与控制中心短效 handoff 的编码、解析和消费工具。
nonisolated enum QuickEntrySharedHandoff {
    static func makeBlankWidgetURL() -> URL {
        var components = URLComponents()
        components.scheme = QuickEntryConstants.urlScheme
        components.host = QuickEntryConstants.urlHost
        components.queryItems = [
            URLQueryItem(name: QuickEntryConstants.kindQueryItemName, value: QuickEntryConstants.blankKindValue)
        ]
        return components.url ?? URL(string: "privygallery://quick-entry?kind=blank")!
    }

    static func makeDisguiseCameraWidgetURL() -> URL {
        var components = URLComponents()
        components.scheme = QuickEntryConstants.urlScheme
        components.host = QuickEntryConstants.urlHost
        components.queryItems = [
            URLQueryItem(name: QuickEntryConstants.kindQueryItemName, value: QuickEntryConstants.cameraKindValue)
        ]
        return components.url ?? URL(string: "privygallery://quick-entry?kind=camera")!
    }

    static func makeFacadeAlbumURL(albumID: UUID) -> URL {
        var components = URLComponents()
        components.scheme = QuickEntryConstants.urlScheme
        components.host = QuickEntryConstants.urlHost
        components.queryItems = [
            URLQueryItem(name: QuickEntryConstants.kindQueryItemName, value: QuickEntryConstants.albumKindValue),
            URLQueryItem(name: QuickEntryConstants.albumIDQueryItemName, value: albumID.uuidString)
        ]
        return components.url ?? makeBlankWidgetURL()
    }

    static func makeWidgetURL(for entity: WidgetFacadeAlbumEntity?) -> URL {
        if let albumID = entity?.albumUUID {
            return makeFacadeAlbumURL(albumID: albumID)
        }
        return makeBlankWidgetURL()
    }

    static func parseTrigger(from url: URL) -> QuickEntryTrigger? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == QuickEntryConstants.urlScheme,
              components.host?.lowercased() == QuickEntryConstants.urlHost,
              let kind = components.queryItems?.first(where: { $0.name == QuickEntryConstants.kindQueryItemName })?.value else {
            return nil
        }

        switch kind {
        case QuickEntryConstants.blankKindValue:
            return .blankWidget
        case QuickEntryConstants.cameraKindValue:
            return .disguiseCamera
        case QuickEntryConstants.albumKindValue:
            guard let rawID = components.queryItems?.first(where: { $0.name == QuickEntryConstants.albumIDQueryItemName })?.value,
                  let albumID = UUID(uuidString: rawID) else {
                return nil
            }
            return .facadeAlbum(albumID)
        case QuickEntryConstants.controlKindValue:
            return .controlCenter
        default:
            return nil
        }
    }

    static func parseTrigger(from userInfo: [AnyHashable: Any]?) -> QuickEntryTrigger? {
        guard let kind = userInfo?[QuickEntryConstants.kindQueryItemName] as? String else {
            return nil
        }
        switch kind {
        case QuickEntryConstants.blankKindValue:
            return .blankWidget
        case QuickEntryConstants.cameraKindValue:
            return .disguiseCamera
        case QuickEntryConstants.albumKindValue:
            guard let rawID = userInfo?[QuickEntryConstants.albumIDQueryItemName] as? String,
                  let albumID = UUID(uuidString: rawID) else {
                return nil
            }
            return .facadeAlbum(albumID)
        case QuickEntryConstants.controlKindValue:
            return .controlCenter
        default:
            return nil
        }
    }

    static func recordPendingLaunch(
        _ trigger: QuickEntryTrigger,
        now: Date = .now,
        defaults: UserDefaults? = nil
    ) {
        guard let store = defaults ?? WidgetFacadeStore.appGroupDefaults() else { return }
        switch trigger {
        case .blankWidget:
            store.set(QuickEntryConstants.blankKindValue, forKey: QuickEntryConstants.handoffKindKey)
            store.removeObject(forKey: QuickEntryConstants.handoffAlbumIDKey)
        case .disguiseCamera:
            store.set(QuickEntryConstants.cameraKindValue, forKey: QuickEntryConstants.handoffKindKey)
            store.removeObject(forKey: QuickEntryConstants.handoffAlbumIDKey)
        case let .facadeAlbum(albumID):
            store.set(QuickEntryConstants.albumKindValue, forKey: QuickEntryConstants.handoffKindKey)
            store.set(albumID.uuidString, forKey: QuickEntryConstants.handoffAlbumIDKey)
        case .controlCenter:
            store.set(QuickEntryConstants.controlKindValue, forKey: QuickEntryConstants.handoffKindKey)
            store.removeObject(forKey: QuickEntryConstants.handoffAlbumIDKey)
        }
        store.set(now.timeIntervalSince1970, forKey: QuickEntryConstants.handoffTimestampKey)
    }

    static func consumePendingLaunchIfFresh(
        now: Date = .now,
        defaults: UserDefaults? = nil
    ) -> QuickEntryTrigger? {
        guard let store = defaults ?? WidgetFacadeStore.appGroupDefaults(),
              let rawKind = store.string(forKey: QuickEntryConstants.handoffKindKey) else {
            return nil
        }
        let rawAlbumID = store.string(forKey: QuickEntryConstants.handoffAlbumIDKey)
        let timestamp = store.double(forKey: QuickEntryConstants.handoffTimestampKey)

        store.removeObject(forKey: QuickEntryConstants.handoffKindKey)
        store.removeObject(forKey: QuickEntryConstants.handoffAlbumIDKey)
        store.removeObject(forKey: QuickEntryConstants.handoffTimestampKey)

        guard timestamp > 0,
              abs(now.timeIntervalSince1970 - timestamp) <= QuickEntryConstants.handoffLifetimeSeconds else {
            return nil
        }

        switch rawKind {
        case QuickEntryConstants.blankKindValue:
            return .blankWidget
        case QuickEntryConstants.cameraKindValue:
            return .disguiseCamera
        case QuickEntryConstants.albumKindValue:
            guard let rawAlbumID, let albumID = UUID(uuidString: rawAlbumID) else {
                return nil
            }
            return .facadeAlbum(albumID)
        case QuickEntryConstants.controlKindValue:
            return .controlCenter
        default:
            return nil
        }
    }
}

/// 控制中心（及锁屏/操作按钮）共用的纯空间快捷启动意图。
/// 不包含任何空间参数，主应用在本地沙盒配置中解析实际目标空间。
struct ControlCenterSpaceLaunchIntent: AppIntent {
    nonisolated static let title: LocalizedStringResource = "快速打开"
    nonisolated static let description = IntentDescription("快速打开私影相册。")
    nonisolated static let openAppWhenRun: Bool = true
    nonisolated static let isDiscoverable: Bool = false

    nonisolated init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        QuickEntrySharedHandoff.recordPendingLaunch(.controlCenter)
        NotificationCenter.default.post(
            name: .vaultDidReceiveQuickEntry,
            object: nil,
            userInfo: [QuickEntryConstants.kindQueryItemName: QuickEntryConstants.controlKindValue]
        )
        return .result()
    }
}
