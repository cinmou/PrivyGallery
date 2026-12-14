import Foundation
import Combine
import Security
import SwiftUI
import StoreKit
#if !targetEnvironment(macCatalyst)
import UIKit
#endif

struct MembershipBenefit: Identifiable {
    let id: String
    let title: String
    let subtitle: String
}

enum MembershipTier: Int, Comparable, CaseIterable, Identifiable {
    case free = 0
    case fullMember = 1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .free: return String(localized: "普通用户")
        case .fullMember: return String(localized: "会员用户")
        }
    }

    var shortSubtitle: String {
        switch self {
        case .free: return String(localized: "最多储存 20 个")
        case .fullMember: return String(localized: "无限储存数量")
        }
    }

    var accentColor: Color {
        switch self {
        case .free: return .secondary
        case .fullMember: return .red
        }
    }

    static func < (lhs: MembershipTier, rhs: MembershipTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum MembershipProductKind: String, CaseIterable, Identifiable {
    case fullMember = "com.cinmouice.MediaVault.Pro"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fullMember: return String(localized: "购买私影相册完整版")
        }
    }

    var subtitle: String {
        switch self {
        case .fullMember: return String(localized: "永久解锁无限储存数量")
        }
    }

    var associatedTier: MembershipTier {
        switch self {
        case .fullMember: return .fullMember
        }
    }
}

nonisolated enum PurchaseEnvironmentKind: String, Codable, Equatable, Sendable {
    case production
    case sandbox
    case xcode
    case unknown

    init(storeKitEnvironment: AppStore.Environment) {
        if storeKitEnvironment == .production {
            self = .production
        } else if storeKitEnvironment == .sandbox {
            self = .sandbox
        } else if storeKitEnvironment == .xcode {
            self = .xcode
        } else {
            self = .unknown
        }
    }
}

nonisolated struct CachedMembershipRecord: Codable, Equatable, Sendable {
    let tierRawValue: Int
    let productID: String
    let originalTransactionID: UInt64
    let verifiedAt: Date
    let environment: PurchaseEnvironmentKind
}

/// 独立于保险箱密钥（VaultCryptoService）与胁迫密钥（AppLockService）的已购会员本地缓存。
/// 删除或重置空间时不会清除这里的永久买断权益。
nonisolated struct CachedMembershipStore: Sendable {
    static let defaultService = "com.cinmouice.MediaVault.membership"
    static let defaultAccount = "verifiedProPurchase.v1"
    static let shared = CachedMembershipStore()

    let service: String
    let account: String

    init(
        service: String = CachedMembershipStore.defaultService,
        account: String = CachedMembershipStore.defaultAccount
    ) {
        self.service = service
        self.account = account
    }

    func load() -> CachedMembershipRecord? {
        var item: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(CachedMembershipRecord.self, from: data)
    }

    @discardableResult
    func save(_ record: CachedMembershipRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else {
            return false
        }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecSuccess {
            return true
        }
        if status == errSecDuplicateItem {
            let matchQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account
            ]
            let updateAttributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            return SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary) == errSecSuccess
        }
        return false
    }

    func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

nonisolated struct VerifiedEntitlementSnapshot: Equatable, Sendable {
    let productID: String
    let originalTransactionID: UInt64
    let revocationDate: Date?
    let expirationDate: Date?
    let environment: PurchaseEnvironmentKind

    init(
        productID: String,
        originalTransactionID: UInt64,
        revocationDate: Date? = nil,
        expirationDate: Date? = nil,
        environment: PurchaseEnvironmentKind = .production
    ) {
        self.productID = productID
        self.originalTransactionID = originalTransactionID
        self.revocationDate = revocationDate
        self.expirationDate = expirationDate
        self.environment = environment
    }

    init(transaction: StoreKit.Transaction) {
        self.productID = transaction.productID
        self.originalTransactionID = transaction.originalID
        self.revocationDate = transaction.revocationDate
        self.expirationDate = transaction.expirationDate
        self.environment = PurchaseEnvironmentKind(storeKitEnvironment: transaction.environment)
    }

    func isRevokedOrExpired(now: Date) -> Bool {
        if revocationDate != nil {
            return true
        }
        if let expirationDate, expirationDate <= now {
            return true
        }
        return false
    }
}

enum MembershipCacheAction: Equatable {
    case keepExisting
    case save(CachedMembershipRecord)
    case clear
}

struct EntitlementEvaluation: Equatable {
    let resolvedTier: MembershipTier
    let cacheAction: MembershipCacheAction
    let shouldRevokeProFeatures: Bool
}

@MainActor
class SubscriptionManager: ObservableObject {
    static let shared = SubscriptionManager()

    @Published private(set) var purchasedTier: MembershipTier = .free {
        didSet {
            guard syncExternalStores else { return }
            syncWidgetProUnlockState()
        }
    }
    #if DEBUG
    @Published var isTemporaryMembershipEnabled = false {
        didSet {
            if syncExternalStores {
                syncWidgetProUnlockState()
                syncSharedImportMembershipState()
            }
            if currentTier == .free {
                Task { @MainActor in
                    await revokeProOnlyFeaturesIfNeeded()
                }
            }
        }
    }
    #endif

    var currentTier: MembershipTier {
        #if DEBUG
        if isTemporaryMembershipEnabled { return .fullMember }
        #endif
        return purchasedTier
    }

    var membershipBenefits: [MembershipBenefit] {
        #if targetEnvironment(macCatalyst)
        return [
            MembershipBenefit(
                id: "unlimitedStorage",
                title: String(localized: "无限储存容量"),
                subtitle: String(localized: "不限数量导入照片、视频")
            ),
            MembershipBenefit(
                id: "desktopWidget",
                title: String(localized: "桌面相册小组件"),
                subtitle: String(localized: "在桌面展示指定相册，点击进入对应空间")
            ),
            MembershipBenefit(
                id: "securePreview",
                title: String(localized: "安全预览模式"),
                subtitle: String(localized: "开启强加密媒体库，隐藏缩略图并仅在内存中解密预览")
            )
        ]
        #else
        return [
            MembershipBenefit(
                id: "unlimitedStorage",
                title: String(localized: "无限储存容量"),
                subtitle: String(localized: "不限数量导入和拍摄照片、视频")
            ),
            MembershipBenefit(
                id: "desktopWidget",
                title: String(localized: "桌面相册小组件"),
                subtitle: String(localized: "在桌面展示指定相册，点击进入对应空间")
            ),
            MembershipBenefit(
                id: "cameraDisguise",
                title: String(localized: "伪装 App 为相机"),
                subtitle: String(localized: "图标变为相机，打开即真相机，连点顶部进入解锁页")
            ),
            MembershipBenefit(
                id: "memberIcons",
                title: String(localized: "会员图标"),
                subtitle: String(localized: "解锁全部 8 款会员专属图标")
            ),
            MembershipBenefit(
                id: "securePreview",
                title: String(localized: "安全预览模式"),
                subtitle: String(localized: "开启强加密媒体库，隐藏缩略图并仅在内存中解密预览")
            )
        ]
        #endif
    }

    private let cacheStore: CachedMembershipStore
    private let defaults: UserDefaults
    private let syncExternalStores: Bool
    private var activeRefreshTask: Task<Void, Never>?
    private var needsAnotherRefresh = false

    nonisolated static var defaultAllowXcodeEnvironment: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    init(
        cacheStore: CachedMembershipStore = .shared,
        defaults: UserDefaults = .standard,
        syncExternalStores: Bool = true
    ) {
        self.cacheStore = cacheStore
        self.defaults = defaults
        self.syncExternalStores = syncExternalStores
        if let cached = cacheStore.load(), Self.isValidFullMemberCache(cached) {
            self.purchasedTier = .fullMember
        } else {
            self.purchasedTier = .free
        }
        if syncExternalStores {
            syncWidgetProUnlockState()
            syncSharedImportMembershipState()
            if purchasedTier == .free {
                Task { @MainActor [weak self] in
                    await self?.revokeProOnlyFeaturesIfNeeded()
                }
            }
        }
    }

    static func isValidFullMemberCache(
        _ record: CachedMembershipRecord,
        allowXcodeEnvironment: Bool = defaultAllowXcodeEnvironment
    ) -> Bool {
        guard let tier = MembershipTier(rawValue: record.tierRawValue),
              tier == .fullMember,
              let kind = MembershipProductKind(rawValue: record.productID),
              kind.associatedTier == .fullMember else {
            return false
        }
        if !allowXcodeEnvironment && record.environment == .xcode {
            return false
        }
        return true
    }

    static func evaluateRefresh(
        currentEntitlements: [VerifiedEntitlementSnapshot],
        cachedRecord: CachedMembershipRecord?,
        latestTransactionForCachedProduct: VerifiedEntitlementSnapshot?,
        now: Date = Date(),
        allowXcodeEnvironment: Bool = defaultAllowXcodeEnvironment
    ) -> EntitlementEvaluation {
        var bestTier: MembershipTier = .free
        var bestSnapshot: VerifiedEntitlementSnapshot?

        for snapshot in currentEntitlements {
            if !allowXcodeEnvironment && snapshot.environment == .xcode {
                continue
            }
            guard !snapshot.isRevokedOrExpired(now: now),
                  let kind = MembershipProductKind(rawValue: snapshot.productID) else {
                continue
            }
            if kind.associatedTier > bestTier {
                bestTier = kind.associatedTier
                bestSnapshot = snapshot
            }
        }

        if let bestSnapshot, bestTier == .fullMember {
            let record = CachedMembershipRecord(
                tierRawValue: bestTier.rawValue,
                productID: bestSnapshot.productID,
                originalTransactionID: bestSnapshot.originalTransactionID,
                verifiedAt: now,
                environment: bestSnapshot.environment
            )
            return EntitlementEvaluation(
                resolvedTier: .fullMember,
                cacheAction: .save(record),
                shouldRevokeProFeatures: false
            )
        }

        if let cached = cachedRecord,
           isValidFullMemberCache(cached, allowXcodeEnvironment: allowXcodeEnvironment) {
            let latestAllowed = latestTransactionForCachedProduct.flatMap { snapshot -> VerifiedEntitlementSnapshot? in
                (!allowXcodeEnvironment && snapshot.environment == .xcode) ? nil : snapshot
            }
            let revokedInLatest = latestAllowed?.productID == cached.productID
                && (latestAllowed?.isRevokedOrExpired(now: now) == true)
            let revokedInCurrent = currentEntitlements.contains {
                (allowXcodeEnvironment || $0.environment != .xcode)
                    && $0.productID == cached.productID
                    && $0.isRevokedOrExpired(now: now)
            }
            if revokedInLatest || revokedInCurrent {
                return EntitlementEvaluation(
                    resolvedTier: .free,
                    cacheAction: .clear,
                    shouldRevokeProFeatures: true
                )
            }
            return EntitlementEvaluation(
                resolvedTier: .fullMember,
                cacheAction: .keepExisting,
                shouldRevokeProFeatures: false
            )
        }

        return EntitlementEvaluation(
            resolvedTier: .free,
            cacheAction: cachedRecord == nil ? .keepExisting : .clear,
            shouldRevokeProFeatures: true
        )
    }

    static func evaluateTransactionEvent(
        _ snapshot: VerifiedEntitlementSnapshot,
        cachedRecord: CachedMembershipRecord?,
        now: Date = Date(),
        allowXcodeEnvironment: Bool = defaultAllowXcodeEnvironment
    ) -> EntitlementEvaluation? {
        guard let kind = MembershipProductKind(rawValue: snapshot.productID) else {
            return nil
        }

        if !allowXcodeEnvironment && snapshot.environment == .xcode {
            if let cachedRecord, !isValidFullMemberCache(cachedRecord, allowXcodeEnvironment: allowXcodeEnvironment) {
                return EntitlementEvaluation(
                    resolvedTier: .free,
                    cacheAction: .clear,
                    shouldRevokeProFeatures: true
                )
            }
            return nil
        }

        if snapshot.isRevokedOrExpired(now: now) {
            return EntitlementEvaluation(
                resolvedTier: .free,
                cacheAction: .clear,
                shouldRevokeProFeatures: true
            )
        }

        let record = CachedMembershipRecord(
            tierRawValue: kind.associatedTier.rawValue,
            productID: snapshot.productID,
            originalTransactionID: snapshot.originalTransactionID,
            verifiedAt: now,
            environment: snapshot.environment
        )
        return EntitlementEvaluation(
            resolvedTier: kind.associatedTier,
            cacheAction: .save(record),
            shouldRevokeProFeatures: false
        )
    }

    func refreshFromStore() {
        Task {
            await refreshEntitlements()
        }
    }

    func refreshEntitlements() async {
        if let activeRefreshTask {
            needsAnotherRefresh = true
            await activeRefreshTask.value
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.needsAnotherRefresh = false
                await self.performEntitlementRefreshPass()
            } while self.needsAnotherRefresh
        }
        activeRefreshTask = task
        await task.value
        activeRefreshTask = nil
    }

    func recordVerifiedTransaction(_ transaction: StoreKit.Transaction, now: Date = Date()) async {
        let snapshot = VerifiedEntitlementSnapshot(transaction: transaction)
        guard !snapshot.isRevokedOrExpired(now: now) else { return }
        await applyVerifiedTransaction(snapshot, now: now)
    }

    func handleVerifiedTransaction(_ transaction: StoreKit.Transaction, now: Date = Date()) async {
        await applyVerifiedTransaction(VerifiedEntitlementSnapshot(transaction: transaction), now: now)
    }

    @discardableResult
    func applyRefreshEvaluation(
        currentEntitlements: [VerifiedEntitlementSnapshot],
        latestTransactionForCachedProduct: VerifiedEntitlementSnapshot?,
        now: Date = Date(),
        allowXcodeEnvironment: Bool = SubscriptionManager.defaultAllowXcodeEnvironment
    ) async -> EntitlementEvaluation {
        let evaluation = Self.evaluateRefresh(
            currentEntitlements: currentEntitlements,
            cachedRecord: cacheStore.load(),
            latestTransactionForCachedProduct: latestTransactionForCachedProduct,
            now: now,
            allowXcodeEnvironment: allowXcodeEnvironment
        )
        await apply(evaluation)
        return evaluation
    }

    @discardableResult
    func applyVerifiedTransaction(
        _ snapshot: VerifiedEntitlementSnapshot,
        now: Date = Date(),
        allowXcodeEnvironment: Bool = SubscriptionManager.defaultAllowXcodeEnvironment
    ) async -> EntitlementEvaluation? {
        guard let evaluation = Self.evaluateTransactionEvent(
            snapshot,
            cachedRecord: cacheStore.load(),
            now: now,
            allowXcodeEnvironment: allowXcodeEnvironment
        ) else {
            return nil
        }
        await apply(evaluation)
        return evaluation
    }

    private func performEntitlementRefreshPass() async {
        let now = Date()
        var verifiedSnapshots: [VerifiedEntitlementSnapshot] = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            verifiedSnapshots.append(VerifiedEntitlementSnapshot(transaction: transaction))
        }

        let hasActiveMembership = verifiedSnapshots.contains { snapshot in
            (Self.defaultAllowXcodeEnvironment || snapshot.environment != .xcode)
                && !snapshot.isRevokedOrExpired(now: now)
                && MembershipProductKind(rawValue: snapshot.productID)?.associatedTier == .fullMember
        }

        var latestSnapshot: VerifiedEntitlementSnapshot?
        if !hasActiveMembership,
           let cached = cacheStore.load(),
           Self.isValidFullMemberCache(cached) {
            if let latestResult = await Transaction.latest(for: cached.productID),
               case .verified(let latestTransaction) = latestResult {
                latestSnapshot = VerifiedEntitlementSnapshot(transaction: latestTransaction)
            }
        }

        await applyRefreshEvaluation(
            currentEntitlements: verifiedSnapshots,
            latestTransactionForCachedProduct: latestSnapshot,
            now: now
        )
    }

    private func apply(_ evaluation: EntitlementEvaluation) async {
        switch evaluation.cacheAction {
        case .keepExisting:
            break
        case .save(let record):
            cacheStore.save(record)
        case .clear:
            cacheStore.clear()
        }

        if purchasedTier != evaluation.resolvedTier {
            purchasedTier = evaluation.resolvedTier
        }

        if evaluation.shouldRevokeProFeatures {
            await revokeProOnlyFeaturesIfNeeded()
        }
        if syncExternalStores {
            syncSharedImportMembershipState()
        }
    }

    private func revokeProOnlyFeaturesIfNeeded() async {
        guard currentTier == .free else { return }
        if defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled) {
            defaults.set(false, forKey: AppSettingsKey.advancedDataProtectionEnabled)
        }
        #if !targetEnvironment(macCatalyst)
        if defaults.bool(forKey: AppSettingsKey.cameraDisguiseEnabled) {
            let saved = defaults.string(forKey: AppSettingsKey.savedIconBeforeCameraDisguise) ?? ""
            if !saved.isEmpty && AppIconOption.from(alternateIconName: saved).category == .other {
                defaults.set("", forKey: AppSettingsKey.savedIconBeforeCameraDisguise)
            }
            await AppIconCoordinator.setCameraDisguiseEnabled(false, defaults: defaults)
        }
        if AppIconOption.current.category == .other,
           UIApplication.shared.supportsAlternateIcons,
           UIApplication.shared.alternateIconName != nil {
            try? await AppIconCoordinator.applyAlternateIconName(nil)
        }
        #endif
    }

    private func syncSharedImportMembershipState() {
        var state = SharedImportStore.shared.appState
        state.currentTierRawValue = currentTier.rawValue
        SharedImportStore.shared.appState = state
    }

    private func syncWidgetProUnlockState() {
        WidgetFacadeStore.setProUnlocked(currentTier == .fullMember, reloadTimelines: true)
    }
}

struct PurchaseNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
class StoreKitManager: ObservableObject {
    static let shared = StoreKitManager()

    @Published private(set) var products: [Product] = []
    @Published private(set) var purchasingProductID: String?
    @Published private(set) var isRestoringPurchases = false
    @Published private(set) var isLoadingProducts = false
    @Published var currentNotice: PurchaseNotice?

    private var updatesTask: Task<Void, Never>?

    private init() {
        updatesTask = Task {
            for await result in Transaction.updates {
                if case .verified(let transaction) = result {
                    await SubscriptionManager.shared.handleVerifiedTransaction(transaction)
                    await transaction.finish()
                }
                await SubscriptionManager.shared.refreshEntitlements()
            }
        }
        loadProducts()
        SubscriptionManager.shared.refreshFromStore()
    }

    func activate() {
        loadProducts()
        SubscriptionManager.shared.refreshFromStore()
    }

    deinit {
        updatesTask?.cancel()
    }

    func loadProducts() {
        isLoadingProducts = true
        Task {
            do {
                let identifiers = MembershipProductKind.allCases.map { $0.rawValue }
                let loadedProducts = try await Product.products(for: identifiers)
                products = loadedProducts.sorted { lhs, rhs in
                    let lhsIndex = identifiers.firstIndex(of: lhs.id) ?? Int.max
                    let rhsIndex = identifiers.firstIndex(of: rhs.id) ?? Int.max
                    return lhsIndex < rhsIndex
                }
            } catch {
                print("Failed to load products: \(error)")
            }
            isLoadingProducts = false
        }
    }

    func product(for kind: MembershipProductKind) -> Product? {
        products.first(where: { $0.id == kind.rawValue })
    }

    func purchase(_ kind: MembershipProductKind) async {
        guard let product = product(for: kind) else {
            currentNotice = PurchaseNotice(
                title: String(localized: "提示"),
                message: String(localized: "商品正在加载中，请稍后再试。")
            )
            return
        }
        purchasingProductID = kind.rawValue
        do {
            let result = try await product.purchase()
            switch result {
            case .success(.verified(let transaction)):
                if transaction.revocationDate == nil {
                    await SubscriptionManager.shared.recordVerifiedTransaction(transaction)
                }
                await transaction.finish()
                await SubscriptionManager.shared.refreshEntitlements()
                currentNotice = PurchaseNotice(
                    title: String(localized: "购买成功"),
                    message: String(localized: "感谢你的支持，所有权益已解锁。")
                )
            case .success(.unverified):
                currentNotice = PurchaseNotice(
                    title: String(localized: "购买待确认"),
                    message: String(localized: "购买已受理，但未通过验证。")
                )
            case .pending:
                currentNotice = PurchaseNotice(
                    title: String(localized: "购买处理中"),
                    message: String(localized: "这笔交易正在等待授权或许可。")
                )
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            currentNotice = PurchaseNotice(title: String(localized: "购买失败"), message: error.localizedDescription)
        }
        purchasingProductID = nil
    }

    func restorePurchases() async {
        isRestoringPurchases = true
        do {
            try await AppStore.sync()
            await SubscriptionManager.shared.refreshEntitlements()
            if SubscriptionManager.shared.currentTier == .fullMember {
                currentNotice = PurchaseNotice(
                    title: String(localized: "恢复成功"),
                    message: String(localized: "感谢您，尊敬的会员用户")
                )
            } else {
                currentNotice = PurchaseNotice(
                    title: String(localized: "恢复购买"),
                    message: String(localized: "未找到可恢复的会员购买记录。")
                )
            }
        } catch {
            currentNotice = PurchaseNotice(title: String(localized: "恢复失败"), message: error.localizedDescription)
        }
        isRestoringPurchases = false
    }
}
