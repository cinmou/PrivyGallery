import Foundation
import LocalAuthentication
import CryptoKit

enum UnlockAttemptResult {
    case success(VaultSpaceKind)
    case failure(message: String)
}

enum BiometricKeyResult {
    case success(VaultSpaceKind, Data)
    case failure(message: String)
}

enum PasscodeUpdateResult {
    case success
    case failure(message: String)
}

enum SpaceDeletionResult: Equatable {
    case deletedRemainingSpace
    case resetToOnboarding
    case failure(message: String)
}

struct AppLockService {
    private let cryptoService: VaultCryptoService
    private let defaults: UserDefaults
    private let customApplicationSupportDirectory: URL?

    init(
        cryptoService: VaultCryptoService = .shared,
        defaults: UserDefaults = .standard,
        applicationSupportDirectory: URL? = nil
    ) {
        self.cryptoService = cryptoService
        self.defaults = defaults
        self.customApplicationSupportDirectory = applicationSupportDirectory
    }

    var biometricCapability: (available: Bool, biometryType: LABiometryType) {
        cryptoService.biometricCapability
    }

    var biometricHardwareAvailable: Bool {
        biometricCapability.available
    }

    var biometricUnlockAvailable: Bool {
        biometricUnlockEnabled && biometricHardwareAvailable
    }

    var biometricUnlockEnabled: Bool {
        if defaults.object(forKey: AppSettingsKey.biometricUnlockEnabled) == nil {
            return AppSettingsKey.defaultBiometricUnlockEnabled
        }
        return defaults.bool(forKey: AppSettingsKey.biometricUnlockEnabled)
    }

    func setBiometricUnlockEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: AppSettingsKey.biometricUnlockEnabled)
    }

    func isPasscodeConfigured(for space: VaultSpaceKind) -> Bool {
        cryptoService.hasWrappedKey(for: space)
    }

    func configuredPasscodeKind(for space: VaultSpaceKind) -> AppPasscodeKind? {
        guard isPasscodeConfigured(for: space) else { return nil }
        let key = passcodeKindKey(for: space)
        return defaults.string(forKey: key).flatMap(AppPasscodeKind.init(rawValue:)) ?? .fourDigits
    }

    func biometricKey(
        context: LAContext,
        overrideSpace: VaultSpaceKind? = nil,
        useNeutralPrompt: Bool = false,
        isInnerDisplay: Bool = false,
        supportsDisplaySplit: Bool = false
    ) async -> BiometricKeyResult {
        guard biometricUnlockEnabled else {
            return .failure(message: String(localized: "生物识别已在设置中关闭。"))
        }

        do {
            let biometricSettings = BiometricUnlockSettings.load(from: defaults)
            let resolvedDefault = biometricSettings.resolvedSpace(
                isInnerDisplay: isInnerDisplay,
                supportsDisplaySplit: supportsDisplaySplit
            )
            let targetSpace: VaultSpaceKind
            if let overrideSpace, isPasscodeConfigured(for: overrideSpace) {
                targetSpace = overrideSpace
            } else if isPasscodeConfigured(for: resolvedDefault) {
                targetSpace = resolvedDefault
            } else {
                targetSpace = .spaceA
            }

            let targetSpaceDisplayName = SpaceDisplaySettings.displayName(for: targetSpace)
            guard isPasscodeConfigured(for: targetSpace) else {
                return .failure(
                    message: String.localizedStringWithFormat(
                        String(localized: "%@ 还没有设置密码。"),
                        targetSpaceDisplayName
                    )
                )
            }

            let shouldUseNeutralPrompt = useNeutralPrompt
                || biometricSettings.usesDynamicRouting(supportsDisplaySplit: supportsDisplaySplit)

            let data = try await cryptoService.biometricKeyData(
                space: targetSpace,
                context: context,
                useNeutralPrompt: shouldUseNeutralPrompt
            )
            return .success(targetSpace, data)
        } catch {
            return .failure(message: unlockErrorMessage(for: error))
        }
    }

    func activateBiometricKey(_ data: Data, for space: VaultSpaceKind) {
        cryptoService.activateBiometricKey(data, for: space)
        resetUnlockThrottle()
    }

    func validate(
        passcode: String,
        for space: VaultSpaceKind,
        allowCoercionTrigger: Bool = false
    ) -> UnlockAttemptResult {
        let displayName = SpaceDisplaySettings.displayName(for: space)
        guard isPasscodeConfigured(for: space) else {
            return .failure(
                message: String.localizedStringWithFormat(
                    String(localized: "%@ 还没有设置密码。"),
                    displayName
                )
            )
        }

        let normalizedInput = normalizePotentialPasscode(passcode, for: space)
        if allowCoercionTrigger && matchesCoercionPasscode(normalizedInput, for: space) {
            EmergencyWipeService().performCoercionWipeAndTerminate()
        }

        do {
            try cryptoService.unlock(space: space, passcode: normalizedInput)
            return .success(space)
        } catch {
            return .failure(message: unlockErrorMessage(for: error))
        }
    }

    /// 兼容现有调用：会尝试依次匹配两个空间。
    func validate(passcode: String, allowCoercionTrigger: Bool = false) -> UnlockAttemptResult {
        let configuredSpaces = VaultSpaceKind.allCases.filter { isPasscodeConfigured(for: $0) }
        guard !configuredSpaces.isEmpty else {
            return .failure(message: String(localized: "当前还没有可解锁的空间。"))
        }

        if let remaining = unlockLockoutRemaining() {
            // The coercion passcode must keep working while ordinary attempts are locked out.
            if allowCoercionTrigger,
               configuredSpaces.contains(where: { matchesCoercionPasscode(normalizePotentialPasscode(passcode, for: $0), for: $0) }) {
                EmergencyWipeService().performCoercionWipeAndTerminate()
            }
            return .failure(message: lockoutMessage(remaining: remaining))
        }

        for space in configuredSpaces {
            let result = validate(passcode: passcode, for: space, allowCoercionTrigger: allowCoercionTrigger)
            if case .success = result {
                resetUnlockThrottle()
                return result
            }
        }
        return .failure(message: recordFailedUnlockAttempt())
    }

    /// Time left before the lock screen accepts another passcode, or nil when not locked out.
    func unlockLockoutRemaining(now: Date = .now) -> TimeInterval? {
        let throttle = loadUnlockThrottle()
        var wallRemaining: TimeInterval = 0
        if let lockedAt = throttle.lockedAt, let lockedUntil = throttle.lockedUntil {
            // Moving the clock backwards must not shorten the lockout.
            wallRemaining = max(0, lockedUntil.timeIntervalSince(max(now, lockedAt)))
            if wallRemaining > 0 {
                MonotonicLockoutTracker.seedIfUnset(duration: wallRemaining)
            }
        }
        // Moving the clock forwards must not shorten an active in-process lockout.
        let remaining = max(wallRemaining, MonotonicLockoutTracker.remaining())
        return remaining > 0 ? remaining : nil
    }

    /// Checks a passcode without loading the space key or touching other unlocked spaces.
    func verify(passcode: String, for space: VaultSpaceKind) -> UnlockAttemptResult {
        guard isPasscodeConfigured(for: space) else {
            return .failure(
                message: String.localizedStringWithFormat(
                    String(localized: "%@ 还没有设置密码。"),
                    SpaceDisplaySettings.displayName(for: space)
                )
            )
        }

        guard cryptoService.verifyPasscode(normalizePotentialPasscode(passcode, for: space), for: space) else {
            return .failure(message: String(localized: "密码不正确，或当前空间的密钥不可用。"))
        }
        return .success(space)
    }

    func configureInitialPasscode(
        _ passcode: String,
        kind: AppPasscodeKind,
        for space: VaultSpaceKind
    ) -> PasscodeUpdateResult {
        guard kind.isValid(passcode) else {
            return .failure(message: String(localized: "密码格式不符合要求。"))
        }

        if let conflictMessage = validateCrossSpacePasscodeRules(
            proposedPasscode: passcode,
            proposedKind: kind,
            for: space
        ) {
            return .failure(message: conflictMessage)
        }

        do {
            try cryptoService.configurePasscode(for: space, newPasscode: kind.normalized(passcode))
            defaults.set(kind.rawValue, forKey: passcodeKindKey(for: space))
            return .success
        } catch {
            return .failure(message: unlockErrorMessage(for: error))
        }
    }

    func changePasscode(
        for space: VaultSpaceKind,
        currentPasscode: String,
        newPasscode: String,
        kind: AppPasscodeKind,
        allowTemporaryTypeMismatch: Bool = false
    ) -> PasscodeUpdateResult {
        guard kind.isValid(newPasscode) else {
            return .failure(message: String(localized: "新密码格式不符合要求。"))
        }

        if let currentKind = configuredPasscodeKind(for: space),
           currentKind != kind,
           !allowTemporaryTypeMismatch,
           let dependencyMessage = validatePasscodeTypeChangeDependencies(for: space) {
            return .failure(message: dependencyMessage)
        }

        if let conflictMessage = validateCrossSpacePasscodeRules(
            proposedPasscode: newPasscode,
            proposedKind: kind,
            for: space,
            allowTemporaryTypeMismatch: allowTemporaryTypeMismatch
        ) {
            return .failure(message: conflictMessage)
        }

        do {
            try cryptoService.changePasscode(
                for: space,
                oldPasscode: currentPasscode,
                newPasscode: kind.normalized(newPasscode)
            )
            defaults.set(kind.rawValue, forKey: passcodeKindKey(for: space))
            return .success
        } catch {
            return .failure(message: unlockErrorMessage(for: error))
        }
    }

    func lock() {
        cryptoService.lock()
    }

    /// 永久删除指定空间：
    /// - 单空间时清空所有空间数据与配置，回到首次引导；
    /// - 双空间删除第二空间时仅移除第二空间；
    /// - 双空间删除主要空间时将原第二空间零重加密晋升为主要空间。
    func deleteSpace(
        _ space: VaultSpaceKind,
        verifyingPasscode passcode: String,
        sharedDefaults: UserDefaults? = nil,
        widgetContainerURL: URL? = nil,
        reloadWidgetTimelines: Bool = true
    ) -> SpaceDeletionResult {
        let verification = verify(passcode: passcode, for: space)
        if case let .failure(message) = verification {
            return .failure(message: message)
        }

        let hasSpaceB = isPasscodeConfigured(for: .spaceB)

        if !hasSpaceB {
            let wasProUnlocked = WidgetFacadeStore.isProUnlocked(defaults: sharedDefaults)

            cryptoService.wipeAllPersistentKeys()
            clearCoercionPasscodeStorageForEmergencyWipe()
            VaultFileStorageService.shared.removeSpaceStorageDirectory(for: .spaceA)
            VaultFileStorageService.shared.removeSpaceStorageDirectory(for: .spaceB)
            removeBackupDirectories()
            MediaThumbnailService.shared.clearCache()
            SharedImportStore.shared.handleSpaceDeletion(deletedSpace: .spaceA, hasSurvivingSpace: false)
            if wasProUnlocked {
                WidgetFacadeStore.setProUnlocked(true, defaults: sharedDefaults, reloadTimelines: false)
            }
            QuickEntrySettingsStore.handleSpaceDeletion(
                deletedSpace: .spaceA,
                hasSurvivingSpace: false,
                defaults: defaults,
                sharedDefaults: sharedDefaults,
                containerURL: widgetContainerURL,
                reloadTimelines: reloadWidgetTimelines
            )

            defaults.removeObject(forKey: AppSettingsKey.spaceAPasscodeKind)
            defaults.removeObject(forKey: AppSettingsKey.spaceBPasscodeKind)
            defaults.removeObject(forKey: AppSettingsKey.spaceADisplayName)
            defaults.removeObject(forKey: AppSettingsKey.spaceBDisplayName)
            defaults.removeObject(forKey: AppSettingsKey.spaceALibrarySortOption)
            defaults.removeObject(forKey: AppSettingsKey.spaceBLibrarySortOption)
            defaults.removeObject(forKey: AppSettingsKey.biometricUnlockEnabled)
            defaults.removeObject(forKey: AppSettingsKey.biometricUnlockMode)
            defaults.removeObject(forKey: AppSettingsKey.biometricDefaultSpace)
            defaults.removeObject(forKey: AppSettingsKey.biometricDefaultInnerSpace)
            defaults.removeObject(forKey: AppSettingsKey.biometricSplitByDisplayEnabled)
            defaults.removeObject(forKey: AppSettingsKey.biometricScheduledPrimarySpace)
            defaults.removeObject(forKey: AppSettingsKey.biometricScheduleStartMinutes)
            defaults.removeObject(forKey: AppSettingsKey.biometricScheduleEndMinutes)
            defaults.removeObject(forKey: AppSettingsKey.biometricScheduleRulesData)
            defaults.removeObject(forKey: AppSettingsKey.lockButtonHintShown)
            defaults.set(true, forKey: AppSettingsKey.installMarker)
            defaults.set(true, forKey: AppSettingsKey.legacySecondary1111CleanupCompleted)
            return .resetToOnboarding
        }

        if space == .spaceB {
            cryptoService.lock()
            cryptoService.deletePersistentKeys(for: .spaceB)
            VaultFileStorageService.shared.removeSpaceStorageDirectory(for: .spaceB)
            MediaThumbnailService.shared.clearCache()

            defaults.removeObject(forKey: AppSettingsKey.spaceBPasscodeKind)
            defaults.removeObject(forKey: AppSettingsKey.spaceBDisplayName)
            defaults.removeObject(forKey: AppSettingsKey.spaceBLibrarySortOption)
            defaults.removeObject(forKey: AppSettingsKey.spaceBCoercionPasscodeKind)
            resetBiometricSettingsToPrimary()

            QuickEntrySettingsStore.handleSpaceDeletion(
                deletedSpace: .spaceB,
                hasSurvivingSpace: true,
                defaults: defaults,
                sharedDefaults: sharedDefaults,
                containerURL: widgetContainerURL,
                reloadTimelines: reloadWidgetTimelines
            )
            SharedImportStore.shared.handleSpaceDeletion(deletedSpace: .spaceB, hasSurvivingSpace: true)
            resetUnlockThrottle()
            return .deletedRemainingSpace
        }

        do {
            try cryptoService.promoteSecondaryKeysToPrimary()
            try VaultFileStorageService.shared.promoteSecondaryStorageDirectoryToPrimary()
        } catch {
            return .failure(message: unlockErrorMessage(for: error))
        }

        MediaThumbnailService.shared.clearCache()

        let promotedPasscodeKind = defaults.string(forKey: AppSettingsKey.spaceBPasscodeKind)
            ?? defaults.string(forKey: AppSettingsKey.spaceAPasscodeKind)
            ?? AppPasscodeKind.fourDigits.rawValue
        defaults.set(promotedPasscodeKind, forKey: AppSettingsKey.spaceAPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.spaceBPasscodeKind)

        if let customSecondaryName = SpaceDisplaySettings.customDisplayName(for: .spaceB, defaults: defaults) {
            SpaceDisplaySettings.updateDisplayName(customSecondaryName, for: .spaceA, defaults: defaults)
        } else {
            defaults.removeObject(forKey: AppSettingsKey.spaceADisplayName)
        }
        defaults.removeObject(forKey: AppSettingsKey.spaceBDisplayName)

        if let secondarySortOption = defaults.object(forKey: AppSettingsKey.spaceBLibrarySortOption) {
            defaults.set(secondarySortOption, forKey: AppSettingsKey.spaceALibrarySortOption)
        } else {
            defaults.removeObject(forKey: AppSettingsKey.spaceALibrarySortOption)
        }
        defaults.removeObject(forKey: AppSettingsKey.spaceBLibrarySortOption)

        defaults.removeObject(forKey: AppSettingsKey.spaceACoercionPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.spaceBCoercionPasscodeKind)
        resetBiometricSettingsToPrimary()

        QuickEntrySettingsStore.handleSpaceDeletion(
            deletedSpace: .spaceA,
            hasSurvivingSpace: true,
            defaults: defaults,
            sharedDefaults: sharedDefaults,
            containerURL: widgetContainerURL,
            reloadTimelines: reloadWidgetTimelines
        )
        SharedImportStore.shared.handleSpaceDeletion(deletedSpace: .spaceA, hasSurvivingSpace: true)
        resetUnlockThrottle()
        return .deletedRemainingSpace
    }

    private func resetBiometricSettingsToPrimary() {
        let existing = BiometricUnlockSettings.load(from: defaults)
        let resetRules = existing.scheduleRules.map { rule in
            BiometricScheduleRule(
                id: rule.id,
                weekdays: rule.weekdays,
                startMinutes: rule.startMinutes,
                endMinutes: rule.endMinutes,
                outerSpace: .spaceA,
                innerSpace: .spaceA
            )
        }
        BiometricUnlockSettings(
            mode: .manual,
            manualSpace: .spaceA,
            manualInnerSpace: .spaceA,
            splitByDisplay: false,
            scheduleRules: resetRules
        ).save(to: defaults)
    }

    private func removeBackupDirectories() {
        guard let applicationSupportURL = customApplicationSupportDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return
        }

        for directoryName in ["BackupRecovery", "BackupFiles"] {
            let directoryURL = applicationSupportURL.appendingPathComponent(directoryName, isDirectory: true)
            if FileManager.default.fileExists(atPath: directoryURL.path(percentEncoded: false)) {
                try? FileManager.default.removeItem(at: directoryURL)
            }
        }
    }

    /// 启动时对本地安全状态做一次自检。
    /// 主要解决“App 已经像新安装，但 Keychain 还残留旧密钥”的情况。
    func reconcilePersistentSecurityState(sharedDefaults: UserDefaults? = nil) {
        let hasInstallMarker = defaults.bool(forKey: AppSettingsKey.installMarker)
        let hasSpaceAKey = isPasscodeConfigured(for: .spaceA)
        let hasSpaceBKey = isPasscodeConfigured(for: .spaceB)
        let hasSpaceAKind = defaults.string(forKey: AppSettingsKey.spaceAPasscodeKind) != nil
        let hasSpaceBKind = defaults.string(forKey: AppSettingsKey.spaceBPasscodeKind) != nil

        if !hasInstallMarker {
            if hasSpaceAKey || hasSpaceBKey {
                wipeAllSecurityState()
            }
            CachedMembershipStore.shared.clear()
            WidgetFacadeStore.setProUnlocked(false, defaults: sharedDefaults, reloadTimelines: false)
            var sharedState = SharedImportStore.shared.appState
            if sharedState.currentTierRawValue != 0 {
                sharedState.currentTierRawValue = 0
                SharedImportStore.shared.appState = sharedState
            }
            defaults.set(true, forKey: AppSettingsKey.installMarker)
            // Fresh installs never had the legacy "1111" secondary passcode; skip that cleanup
            // so a user who picks 1111 for space B is not wiped on the next launch.
            defaults.set(true, forKey: AppSettingsKey.legacySecondary1111CleanupCompleted)
            deleteKeychainItem(account: unlockThrottleAccount)
            MonotonicLockoutTracker.clear()
            return
        }

        performLegacySecondaryPasscodeCleanupIfNeeded()
        performLegacyCoercionPasscodeMigrationIfNeeded()

        let isCorruptedPrimaryState = hasSpaceAKey != hasSpaceAKind
        let isCorruptedSecondaryState = hasSpaceBKey != hasSpaceBKind
        let hasSecondaryWithoutPrimary = hasSpaceBKey && !hasSpaceAKey

        if isCorruptedPrimaryState || isCorruptedSecondaryState || hasSecondaryWithoutPrimary {
            wipeAllSecurityState()
            defaults.set(true, forKey: AppSettingsKey.installMarker)
        }
    }

    func hasCoercionPasscode(for space: VaultSpaceKind) -> Bool {
        keychainItemExists(account: coercionAccount())
    }

    func configuredCoercionPasscodeKind(for space: VaultSpaceKind) -> AppPasscodeKind? {
        guard hasCoercionPasscode(for: space) else { return nil }
        let key = coercionKindKey()
        return defaults.string(forKey: key).flatMap(AppPasscodeKind.init(rawValue:))
    }

    func configureCoercionPasscode(
        _ passcode: String,
        kind: AppPasscodeKind,
        for space: VaultSpaceKind,
        allowTemporaryTypeMismatch: Bool = false
    ) -> PasscodeUpdateResult {
        guard kind.isValid(passcode) else {
            return .failure(message: String(localized: "密码格式不符合要求。"))
        }

        if let conflictMessage = validateCoercionPasscodeRules(
            proposedPasscode: passcode,
            proposedKind: kind,
            for: space,
            allowTemporaryTypeMismatch: allowTemporaryTypeMismatch
        ) {
            return .failure(message: conflictMessage)
        }

        do {
            let digest = coercionDigest(for: kind.normalized(passcode))
            try saveKeychainData(digest, account: coercionAccount())
            defaults.set(kind.rawValue, forKey: coercionKindKey())
            return .success
        } catch {
            return .failure(message: String(localized: "胁迫密码保存失败，请重试。"))
        }
    }

    func removeCoercionPasscode(for space: VaultSpaceKind) {
        deleteKeychainItem(account: coercionAccount())
        defaults.removeObject(forKey: coercionKindKey())
        clearLegacyCoercionPasscodeState()
    }

    func clearCoercionPasscodeStorageForEmergencyWipe() {
        deleteKeychainItem(account: coercionAccount())
        defaults.removeObject(forKey: coercionKindKey())
        clearLegacyCoercionPasscodeState()
        deleteKeychainItem(account: unlockThrottleAccount)
        MonotonicLockoutTracker.clear()
    }

    func wipeAllSecurityStateForTesting() {
        wipeAllSecurityState()
    }

    private func passcodeKindKey(for space: VaultSpaceKind) -> String {
        switch space {
        case .spaceA:
            AppSettingsKey.spaceAPasscodeKind
        case .spaceB:
            AppSettingsKey.spaceBPasscodeKind
        }
    }

    private func coercionKindKey() -> String {
        AppSettingsKey.coercionPasscodeKind
    }

    private func coercionAccount() -> String {
        "global.coercion.hash"
    }

    private func siblingSpace(for space: VaultSpaceKind) -> VaultSpaceKind {
        switch space {
        case .spaceA:
            return .spaceB
        case .spaceB:
            return .spaceA
        }
    }

    private func validateCrossSpacePasscodeRules(
        proposedPasscode: String,
        proposedKind: AppPasscodeKind,
        for space: VaultSpaceKind,
        allowTemporaryTypeMismatch: Bool = false
    ) -> String? {
        let otherSpace = siblingSpace(for: space)

        if configuredCoercionKinds().contains(where: { $0 != proposedKind }) && !allowTemporaryTypeMismatch {
            return String(localized: "胁迫密码类型必须和主空间、第二空间保持一致。")
        }

        let normalizedPasscode = proposedKind.normalized(proposedPasscode)
        if isPasscodeConfigured(for: otherSpace) {
            if let otherKind = configuredPasscodeKind(for: otherSpace),
               otherKind != proposedKind,
               !allowTemporaryTypeMismatch {
                return String(localized: "两个空间必须使用同一种密码类型。")
            }

            if matchesPrimaryPasscode(normalizedPasscode, for: otherSpace, kind: proposedKind) {
                return String(localized: "两个空间不能使用相同的密码。")
            }
        }

        if matchesAnyConfiguredCoercionPasscode(normalizedPasscode, kind: proposedKind) {
            return String(localized: "胁迫密码、主空间密码和第二空间密码不能重复。")
        }

        return nil
    }

    private func validateCoercionPasscodeRules(
        proposedPasscode: String,
        proposedKind: AppPasscodeKind,
        for space: VaultSpaceKind,
        allowTemporaryTypeMismatch: Bool = false
    ) -> String? {
        guard let primaryKind = configuredPasscodeKind(for: .spaceA) else {
            return String(localized: "请先设置主空间密码。")
        }

        if proposedKind != primaryKind && !allowTemporaryTypeMismatch {
            return String(localized: "胁迫密码类型必须和主空间保持一致。")
        }

        let normalizedPasscode = proposedKind.normalized(proposedPasscode)
        if matchesAnyConfiguredPrimaryPasscode(normalizedPasscode, kind: proposedKind) {
            return String(localized: "胁迫密码、主空间密码和第二空间密码不能重复。")
        }

        return nil
    }

    private func validatePasscodeTypeChangeDependencies(for space: VaultSpaceKind) -> String? {
        let otherSpace = siblingSpace(for: space)
        let hasSiblingPasscode = isPasscodeConfigured(for: otherSpace)
        let hasCoercion = hasCoercionPasscode(for: space)

        guard hasSiblingPasscode || hasCoercion else {
            return nil
        }

        if hasSiblingPasscode && hasCoercion {
            return String(localized: "修改密码类型前，请先把第二空间密码和胁迫密码改成同一种类型，或先关闭它们。")
        }

        if hasSiblingPasscode {
            return String(localized: "修改密码类型前，请先处理第二空间密码，让两个空间保持同一种类型。")
        }

        return String(localized: "修改密码类型前，请先处理胁迫密码，让它和新的主空间密码保持同一种类型。")
    }

    private func normalizePotentialPasscode(_ passcode: String, for space: VaultSpaceKind) -> String {
        let kind = configuredPasscodeKind(for: space) ?? .custom
        return kind.normalized(passcode)
    }

    private func matchesCoercionPasscode(_ passcode: String, for space: VaultSpaceKind) -> Bool {
        guard hasCoercionPasscode(for: space),
              let kind = configuredCoercionPasscodeKind(for: space),
              let storedDigest = try? keychainData(account: coercionAccount()) else {
            return false
        }

        let normalized = kind.normalized(passcode)
        return constantTimeEquals(storedDigest, coercionDigest(for: normalized))
    }

    private func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }

    private func matchesPrimaryPasscode(
        _ normalizedPasscode: String,
        for space: VaultSpaceKind,
        kind: AppPasscodeKind
    ) -> Bool {
        guard isPasscodeConfigured(for: space),
              configuredPasscodeKind(for: space) == kind else {
            return false
        }

        return cryptoService.verifyPasscode(normalizedPasscode, for: space)
    }

    private func matchesAnyConfiguredPrimaryPasscode(
        _ normalizedPasscode: String,
        kind: AppPasscodeKind
    ) -> Bool {
        VaultSpaceKind.allCases.contains { space in
            matchesPrimaryPasscode(normalizedPasscode, for: space, kind: kind)
        }
    }

    private func matchesAnyConfiguredCoercionPasscode(
        _ normalizedPasscode: String,
        kind: AppPasscodeKind
    ) -> Bool {
        guard hasCoercionPasscode(for: .spaceA),
              configuredCoercionPasscodeKind(for: .spaceA) == kind else {
            return false
        }
        return matchesCoercionPasscode(normalizedPasscode, for: .spaceA)
    }

    private func configuredCoercionKinds() -> [AppPasscodeKind] {
        configuredCoercionPasscodeKind(for: .spaceA).map { [$0] } ?? []
    }

    private func coercionDigest(for passcode: String) -> Data {
        let material = Data("SecurityFolder.Coercion|\(passcode)".utf8)
        return Data(SHA256.hash(data: material))
    }

    private func saveKeychainData(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.cinmouice.SecurityFolder.coercion",
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecSuccess {
            return
        }

        if status == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(
                [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "com.cinmouice.SecurityFolder.coercion",
                    kSecAttrAccount as String: account
                ] as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )

            guard updateStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
            }
            return
        }

        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }

    private func keychainData(account: String) throws -> Data? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.cinmouice.SecurityFolder.coercion",
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ] as CFDictionary,
            &item
        )

        if status == errSecItemNotFound {
            return nil
        }

        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }

        return item as? Data
    }

    private func deleteKeychainItem(account: String) {
        SecItemDelete(
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.cinmouice.SecurityFolder.coercion",
                kSecAttrAccount as String: account
            ] as CFDictionary
        )
    }

    private func keychainItemExists(account: String) -> Bool {
        let status = SecItemCopyMatching(
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.cinmouice.SecurityFolder.coercion",
                kSecAttrAccount as String: account,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ] as CFDictionary,
            nil
        )

        return status == errSecSuccess
    }

    private func wipeAllSecurityState() {
        cryptoService.wipeAllPersistentKeys()
        defaults.removeObject(forKey: AppSettingsKey.spaceAPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.spaceBPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.coercionPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.spaceACoercionPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.spaceBCoercionPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.biometricUnlockMode)
        defaults.removeObject(forKey: AppSettingsKey.biometricDefaultSpace)
        defaults.removeObject(forKey: AppSettingsKey.biometricDefaultInnerSpace)
        defaults.removeObject(forKey: AppSettingsKey.biometricSplitByDisplayEnabled)
        defaults.removeObject(forKey: AppSettingsKey.biometricScheduledPrimarySpace)
        defaults.removeObject(forKey: AppSettingsKey.biometricScheduleStartMinutes)
        defaults.removeObject(forKey: AppSettingsKey.biometricScheduleEndMinutes)
        defaults.removeObject(forKey: AppSettingsKey.biometricScheduleRulesData)
        deleteKeychainItem(account: coercionAccount())
        deleteKeychainItem(account: unlockThrottleAccount)
        MonotonicLockoutTracker.clear()
        clearLegacyCoercionPasscodeState()
    }

    private func performLegacySecondaryPasscodeCleanupIfNeeded() {
        guard !defaults.bool(forKey: AppSettingsKey.legacySecondary1111CleanupCompleted) else {
            return
        }

        defer {
            defaults.set(true, forKey: AppSettingsKey.legacySecondary1111CleanupCompleted)
        }

        guard isPasscodeConfigured(for: .spaceB) else {
            return
        }

        if cryptoService.verifyPasscode(normalizePotentialPasscode("1111", for: .spaceB), for: .spaceB) {
            wipeAllSecurityState()
        }
    }

    private func performLegacyCoercionPasscodeMigrationIfNeeded() {
        let hasGlobalCoercion = keychainItemExists(account: coercionAccount())
        let legacyEntries = VaultSpaceKind.allCases.compactMap { space -> (VaultSpaceKind, Data, AppPasscodeKind)? in
            guard let digest = try? keychainData(account: legacyCoercionAccount(for: space)),
                  let kind = legacyConfiguredCoercionPasscodeKind(for: space) else {
                return nil
            }
            return (space, digest, kind)
        }

        guard !legacyEntries.isEmpty else { return }

        if !hasGlobalCoercion, let preferredEntry = legacyEntries.first(where: { $0.0 == .spaceA }) ?? legacyEntries.first {
            if (try? saveKeychainData(preferredEntry.1, account: coercionAccount())) != nil {
                defaults.set(preferredEntry.2.rawValue, forKey: coercionKindKey())
            }
        }

        clearLegacyCoercionPasscodeState()
    }

    private func legacyConfiguredCoercionPasscodeKind(for space: VaultSpaceKind) -> AppPasscodeKind? {
        let key: String
        switch space {
        case .spaceA:
            key = AppSettingsKey.spaceACoercionPasscodeKind
        case .spaceB:
            key = AppSettingsKey.spaceBCoercionPasscodeKind
        }
        return defaults.string(forKey: key).flatMap(AppPasscodeKind.init(rawValue:))
    }

    private func legacyCoercionAccount(for space: VaultSpaceKind) -> String {
        "space.\(space.rawValue).coercion.hash"
    }

    private func clearLegacyCoercionPasscodeState() {
        defaults.removeObject(forKey: AppSettingsKey.spaceACoercionPasscodeKind)
        defaults.removeObject(forKey: AppSettingsKey.spaceBCoercionPasscodeKind)
        VaultSpaceKind.allCases.forEach { deleteKeychainItem(account: legacyCoercionAccount(for: $0)) }
    }

    private var unlockThrottleAccount: String {
        "global.unlock.throttle"
    }

    /// Lockout after the given number of consecutive failures; later failures keep the longest delay.
    private func lockoutDuration(afterFailures failures: Int) -> TimeInterval? {
        switch failures {
        case ..<5: return nil
        case 5: return 60
        case 6: return 5 * 60
        case 7: return 15 * 60
        default: return 60 * 60
        }
    }

    private func recordFailedUnlockAttempt() -> String {
        var throttle = loadUnlockThrottle()
        throttle.failedAttempts += 1
        if let duration = lockoutDuration(afterFailures: throttle.failedAttempts) {
            let now = Date.now
            throttle.lockedAt = now
            throttle.lockedUntil = now.addingTimeInterval(duration)
            saveUnlockThrottle(throttle)
            MonotonicLockoutTracker.recordLockout(duration: duration)
            return lockoutMessage(remaining: duration)
        }

        saveUnlockThrottle(throttle)
        let attemptsBeforeLockout = 5 - throttle.failedAttempts
        guard attemptsBeforeLockout <= 2 else {
            return String(localized: "密码不正确，请重试。")
        }
        return String.localizedStringWithFormat(String(localized: "密码不正确，再输错 %lld 次将暂时无法解锁。"), attemptsBeforeLockout)
    }

    private func resetUnlockThrottle() {
        deleteKeychainItem(account: unlockThrottleAccount)
        MonotonicLockoutTracker.clear()
    }

    private func lockoutMessage(remaining: TimeInterval) -> String {
        let minutes = max(1, Int((remaining / 60).rounded(.up)))
        return String.localizedStringWithFormat(String(localized: "密码错误次数过多，请在 %lld 分钟后重试。"), minutes)
    }

    private func loadUnlockThrottle() -> UnlockThrottle {
        guard let data = try? keychainData(account: unlockThrottleAccount),
              let throttle = try? JSONDecoder().decode(UnlockThrottle.self, from: data) else {
            return UnlockThrottle()
        }
        return throttle
    }

    private func saveUnlockThrottle(_ throttle: UnlockThrottle) {
        guard let data = try? JSONEncoder().encode(throttle) else { return }
        try? saveKeychainData(data, account: unlockThrottleAccount)
    }

    private func unlockErrorMessage(for error: Error) -> String {
        if let cryptoError = error as? VaultCryptoError {
            return cryptoError.localizedDescription
        }

        let nsError = error as NSError
        let code = OSStatus(nsError.code)
        switch code {
        case errSecUserCanceled:
            return String(localized: "生物识别已取消。")
        case errSecAuthFailed:
            return String(localized: "生物识别验证失败。")
        default:
            return String(localized: "密码不正确，或当前空间的密钥不可用。")
        }
    }
}

/// Consecutive failed lock-screen passcode attempts. Stored in the keychain so relaunching the app does not reset it.
private struct UnlockThrottle: Codable {
    var failedAttempts = 0
    var lockedAt: Date?
    var lockedUntil: Date?
}

/// Process-local monotonic clock deadline so advancing wall-clock time cannot bypass an active lockout.
private enum MonotonicLockoutTracker {
    private static let lock = NSLock()
    private static var lockedUntilUptime: TimeInterval?

    static func recordLockout(duration: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        let deadline = ProcessInfo.processInfo.systemUptime + duration
        if let existing = lockedUntilUptime {
            lockedUntilUptime = max(existing, deadline)
        } else {
            lockedUntilUptime = deadline
        }
    }

    static func seedIfUnset(duration: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        if lockedUntilUptime == nil {
            lockedUntilUptime = ProcessInfo.processInfo.systemUptime + duration
        }
    }

    static func remaining() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        guard let deadline = lockedUntilUptime else { return 0 }
        let left = deadline - ProcessInfo.processInfo.systemUptime
        if left <= 0 {
            lockedUntilUptime = nil
            return 0
        }
        return left
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        lockedUntilUptime = nil
    }
}
