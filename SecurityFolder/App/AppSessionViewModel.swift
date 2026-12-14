import Foundation
import Combine
import LocalAuthentication
import OSLog

enum DuoHingePosture: Equatable {
    case closed
    case open
}

@MainActor
final class AppSessionViewModel: ObservableObject {
    @Published var activeSpace: VaultSpaceKind?
    @Published var selectedTab: AppTab = .media
    @Published private(set) var isSceneActive = false
    @Published private(set) var isAuthenticating = false
    @Published private(set) var pendingUnlockMessage: String?
    @Published private(set) var pendingQuickEntryMembershipUpsell = false
    @Published private(set) var quickEntryTriggerID = UUID()
    @Published private(set) var bypassCameraDisguiseForCurrentUnlock = false
    @Published private(set) var forceCameraDisguiseForCurrentLock = false
    @Published private(set) var cameFromCameraDisguise = false
    @Published private(set) var hasDeviceHinge = false
    @Published private(set) var duoHingePosture: DuoHingePosture?

    private let lockService = AppLockService()
    private var authenticationID: UUID?
    private var authenticationContext: LAContext?
    private var authenticationCompletion: (@MainActor (Bool) -> Void)?
    private var hasEnteredBackground = false
    private let logger = Logger(subsystem: "com.cinmouice.SecurityFolder", category: "AppLock")
    private var autoLockTimer: AnyCancellable?
    nonisolated(unsafe) private var autoLockSuspensionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var quickEntryObserver: NSObjectProtocol?
    private var autoLockSuspensionTokens: Set<UUID> = []
    private var flipLockSuppressionTokens: Set<UUID> = []
    private var wasDeviceFaceDown = false
    private var pendingQuickEntry: ResolvedQuickEntry?
    private var lastInteractionUptime = ProcessInfo.processInfo.systemUptime
    private var shouldAutomaticallyAttemptBiometricUnlock = true
    private var consecutiveBiometricFailureCount = 0
    private var cachedBiometricCapability: (available: Bool, biometryType: LABiometryType)

    var isUnlocked: Bool {
        activeSpace != nil
    }

    var isDuoInnerDisplayActive: Bool {
        duoHingePosture == .open
    }

    var isFlipLockSuppressed: Bool {
        !flipLockSuppressionTokens.isEmpty
    }

    var canUseBiometrics: Bool {
        cachedBiometricCapability.available
    }

    var biometryType: LABiometryType {
        cachedBiometricCapability.biometryType
    }

    var biometricDisplayName: String {
        switch biometryType {
        case .faceID:
            return String(localized: "Face ID")
        case .touchID:
            return String(localized: "Touch ID")
        case .opticID:
            return String(localized: "Optic ID")
        default:
            return String(localized: "生物识别")
        }
    }

    var biometricIconName: String {
        switch biometryType {
        case .faceID:
            return "faceid"
        case .touchID:
            return "touchid"
        case .opticID:
            return "opticid"
        default:
            return canUseBiometrics ? "person.badge.key.fill" : "lock.slash.fill"
        }
    }

    var shouldRunPrimaryOnboarding: Bool {
        !isPasscodeConfigured(for: .spaceA)
    }

    var isBiometricUnlockEnabled: Bool {
        lockService.biometricUnlockEnabled
    }

    var canAutomaticallyAttemptBiometricUnlock: Bool {
        shouldAutomaticallyAttemptBiometricUnlock && !isAuthenticating
    }

    var requiresPasscodeAfterBiometricFailures: Bool {
        consecutiveBiometricFailureCount >= 2
    }

    var unlockLockoutRemaining: TimeInterval? {
        lockService.unlockLockoutRemaining()
    }

    init() {
        cachedBiometricCapability = lockService.biometricCapability
        syncSharedImportAppState()
        autoLockSuspensionObserver = NotificationCenter.default.addObserver(
            forName: .vaultAutoLockSuspensionDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let token = notification.userInfo?["token"] as? UUID,
                  let suspended = notification.userInfo?["suspended"] as? Bool else {
                return
            }
            MainActor.assumeIsolated {
                self?.setAutoLockSuspended(suspended, token: token)
            }
        }
        quickEntryObserver = NotificationCenter.default.addObserver(
            forName: .vaultDidReceiveQuickEntry,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let trigger = QuickEntrySharedHandoff.parseTrigger(from: notification.userInfo) else {
                return
            }
            MainActor.assumeIsolated {
                self?.handleQuickEntry(trigger: trigger)
            }
        }
    }

    deinit {
        if let autoLockSuspensionObserver {
            NotificationCenter.default.removeObserver(autoLockSuspensionObserver)
        }
        if let quickEntryObserver {
            NotificationCenter.default.removeObserver(quickEntryObserver)
        }
    }

    func refreshBiometricCapability() {
        cachedBiometricCapability = lockService.biometricCapability
    }

    func isPasscodeConfigured(for space: VaultSpaceKind) -> Bool {
        lockService.isPasscodeConfigured(for: space)
    }

    func configuredPasscodeKind(for space: VaultSpaceKind) -> AppPasscodeKind? {
        lockService.configuredPasscodeKind(for: space)
    }

    func configuredCoercionPasscodeKind(for space: VaultSpaceKind) -> AppPasscodeKind? {
        lockService.configuredCoercionPasscodeKind(for: space)
    }

    func hasCoercionPasscode(for space: VaultSpaceKind) -> Bool {
        lockService.hasCoercionPasscode(for: space)
    }

    func displayName(for space: VaultSpaceKind) -> String {
        SpaceDisplaySettings.displayName(for: space)
    }

    func updateDisplayName(_ name: String, for space: VaultSpaceKind) {
        SpaceDisplaySettings.updateDisplayName(name, for: space)
        syncSharedImportAppState()
        objectWillChange.send()
    }

    func setBiometricUnlockEnabled(_ enabled: Bool) {
        lockService.setBiometricUnlockEnabled(enabled)
        objectWillChange.send()
    }

    func unlock(space: VaultSpaceKind, using passcode: String) -> UnlockAttemptResult {
        guard !hasEnteredBackground else { return .failure(message: String(localized: "生物识别已取消。")) }
        cancelAuthentication()
        return applyUnlockResult(lockService.validate(passcode: passcode, for: space, allowCoercionTrigger: true))
    }

    func unlock(using passcode: String) -> UnlockAttemptResult {
        guard !hasEnteredBackground else { return .failure(message: String(localized: "生物识别已取消。")) }
        cancelAuthentication()
        return applyUnlockResult(lockService.validate(passcode: passcode, allowCoercionTrigger: true))
    }

    func unlockPrimaryWithBiometrics(isAutomaticAttempt: Bool) async -> UnlockAttemptResult? {
        guard !isUnlocked, isSceneActive, !hasEnteredBackground, !isAuthenticating,
              !requiresPasscodeAfterBiometricFailures,
              !isAutomaticAttempt || shouldAutomaticallyAttemptBiometricUnlock else { return nil }
        let id = UUID()
        let context = LAContext()
        authenticationID = id
        authenticationContext = context
        isAuthenticating = true
        shouldAutomaticallyAttemptBiometricUnlock = false
        logger.debug("Biometric unlock started")
        let overrideSpace = pendingQuickEntry?.targetSpace
        let useNeutralPrompt = pendingQuickEntry != nil
        let result = await lockService.biometricKey(
            context: context,
            overrideSpace: overrideSpace,
            useNeutralPrompt: useNeutralPrompt,
            isInnerDisplay: isDuoInnerDisplayActive,
            supportsDisplaySplit: hasDeviceHinge
        )
        // A background event, screenshot lock or passcode unlock invalidates this request.
        // Never install key material returned by a stale authentication.
        guard authenticationID == id, !hasEnteredBackground else {
            logger.debug("Discarded stale biometric result")
            return nil
        }
        authenticationID = nil
        authenticationContext = nil
        isAuthenticating = false
        switch result {
        case let .success(space, data):
            lockService.activateBiometricKey(data, for: space)
            logger.debug("Biometric unlock succeeded")
            return applyUnlockResult(.success(space))
        case let .failure(message):
            logger.debug("Biometric unlock ended without unlocking")
            return .failure(message: message)
        }
    }

    func authenticateOwner(
        policy: LAPolicy = .deviceOwnerAuthentication,
        reason: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard isSceneActive, !hasEnteredBackground, !isAuthenticating else {
            completion(false)
            return
        }
        let context = LAContext()
        guard context.canEvaluatePolicy(policy, error: nil) else {
            completion(false)
            return
        }
        let id = UUID()
        authenticationID = id
        authenticationContext = context
        isAuthenticating = true
        authenticationCompletion = completion
        context.evaluatePolicy(policy, localizedReason: reason) { [weak self] success, _ in
            Task { @MainActor [weak self] in
                guard let self, self.authenticationID == id else { return }
                self.authenticationID = nil
                self.authenticationContext = nil
                self.isAuthenticating = false
                self.authenticationCompletion = nil
                completion(success)
            }
        }
    }

    private func cancelAuthentication() {
        let completion = authenticationCompletion
        authenticationCompletion = nil
        authenticationID = nil
        authenticationContext?.invalidate()
        authenticationContext = nil
        isAuthenticating = false
        completion?(false)
    }

    private func applyUnlockResult(_ result: UnlockAttemptResult) -> UnlockAttemptResult {
        if case let .success(space) = result {
            pendingQuickEntry = nil
            forceCameraDisguiseForCurrentLock = false
            cameFromCameraDisguise = false
            bypassCameraDisguiseForCurrentUnlock = false
            activeSpace = space
            selectedTab = .media
            syncSharedImportAppState()
            registerInteraction()
            startAutoLockMonitoring()
            shouldAutomaticallyAttemptBiometricUnlock = false
            consecutiveBiometricFailureCount = 0
        }
        return result
    }

    func configureInitialPasscode(
        _ passcode: String,
        kind: AppPasscodeKind,
        for space: VaultSpaceKind,
        unlockAfterSetup: Bool = true
    ) -> PasscodeUpdateResult {
        let result = lockService.configureInitialPasscode(passcode, kind: kind, for: space)
        if case .success = result {
            syncSharedImportAppState()
        }
        if unlockAfterSetup, case .success = result {
            _ = unlock(space: space, using: kind.normalized(passcode))
        }
        return result
    }

    func changePasscode(
        for space: VaultSpaceKind,
        currentPasscode: String,
        newPasscode: String,
        kind: AppPasscodeKind,
        allowTemporaryTypeMismatch: Bool = false
    ) -> PasscodeUpdateResult {
        lockService.changePasscode(
            for: space,
            currentPasscode: currentPasscode,
            newPasscode: newPasscode,
            kind: kind,
            allowTemporaryTypeMismatch: allowTemporaryTypeMismatch
        )
    }

    /// 在不切换当前已解锁空间的前提下，为另一个空间初始化密码。
    /// 这样用户可以在空间 A 内先把空间 B 创建好，再回到锁定页分别进入。
    func createSpacePasscode(
        for space: VaultSpaceKind,
        passcode: String,
        kind: AppPasscodeKind
    ) -> PasscodeUpdateResult {
        let result = lockService.configureInitialPasscode(passcode, kind: kind, for: space)
        if case .success = result {
            syncSharedImportAppState()
            objectWillChange.send()
        }
        return result
    }

    func configureCoercionPasscode(
        _ passcode: String,
        kind: AppPasscodeKind,
        for space: VaultSpaceKind,
        allowTemporaryTypeMismatch: Bool = false
    ) -> PasscodeUpdateResult {
        let result = lockService.configureCoercionPasscode(
            passcode,
            kind: kind,
            for: space,
            allowTemporaryTypeMismatch: allowTemporaryTypeMismatch
        )

        if case .success = result {
            objectWillChange.send()
        }

        return result
    }

    func validatePasscode(_ passcode: String, for space: VaultSpaceKind) -> UnlockAttemptResult {
        lockService.verify(passcode: passcode, for: space)
    }

    func removeCoercionPasscode(for space: VaultSpaceKind) {
        lockService.removeCoercionPasscode(for: space)
        objectWillChange.send()
    }

    func deleteSpace(
        _ space: VaultSpaceKind,
        verifyingPasscode passcode: String
    ) async -> SpaceDeletionResult {
        let result = lockService.deleteSpace(space, verifyingPasscode: passcode)
        switch result {
        case .failure:
            return result
        case .deletedRemainingSpace:
            lock(allowAutomaticBiometricRetry: false)
            syncSharedImportAppState()
            objectWillChange.send()
            return result
        case .resetToOnboarding:
            #if !targetEnvironment(macCatalyst)
            if UserDefaults.standard.bool(forKey: AppSettingsKey.cameraDisguiseEnabled) {
                await AppIconCoordinator.setCameraDisguiseEnabled(false)
            }
            #endif
            cancelAuthentication()
            autoLockTimer?.cancel()
            autoLockTimer = nil
            autoLockSuspensionTokens.removeAll()
            flipLockSuppressionTokens.removeAll()
            wasDeviceFaceDown = false
            activeSpace = nil
            selectedTab = .media
            pendingQuickEntry = nil
            pendingQuickEntryMembershipUpsell = false
            bypassCameraDisguiseForCurrentUnlock = false
            forceCameraDisguiseForCurrentLock = false
            cameFromCameraDisguise = false
            shouldAutomaticallyAttemptBiometricUnlock = false
            consecutiveBiometricFailureCount = 0
            pendingUnlockMessage = nil
            syncSharedImportAppState()
            NotificationCenter.default.post(name: .vaultDidLock, object: self)
            objectWillChange.send()
            return result
        }
    }

    func lock(withMessage message: String? = nil) {
        lock(withMessage: message, allowAutomaticBiometricRetry: false)
    }

    func lock(withMessage message: String? = nil, allowAutomaticBiometricRetry: Bool) {
        cancelAuthentication()
        autoLockTimer?.cancel()
        autoLockTimer = nil
        autoLockSuspensionTokens.removeAll()
        flipLockSuppressionTokens.removeAll()
        wasDeviceFaceDown = false
        pendingQuickEntry = nil
        pendingQuickEntryMembershipUpsell = false
        bypassCameraDisguiseForCurrentUnlock = false
        forceCameraDisguiseForCurrentLock = false
        cameFromCameraDisguise = false
        lockService.lock()
        activeSpace = nil
        selectedTab = .media
        pendingUnlockMessage = message
        shouldAutomaticallyAttemptBiometricUnlock = allowAutomaticBiometricRetry && !requiresPasscodeAfterBiometricFailures
        NotificationCenter.default.post(name: .vaultDidLock, object: self)
    }

    /// 从伪装相机暗门切入锁定解锁界面，保留顺滑自动生物识别。
    func revealLockScreenFromDisguise() {
        guard !isUnlocked else { return }
        cameFromCameraDisguise = true
        forceCameraDisguiseForCurrentLock = false
        bypassCameraDisguiseForCurrentUnlock = true
        shouldAutomaticallyAttemptBiometricUnlock = !requiresPasscodeAfterBiometricFailures
        quickEntryTriggerID = UUID()
    }

    /// 从锁定解锁界面一键退回伪装相机。
    func returnToCameraDisguise() {
        guard !isUnlocked else { return }
        cancelAuthentication()
        pendingQuickEntry = nil
        shouldAutomaticallyAttemptBiometricUnlock = false
        bypassCameraDisguiseForCurrentUnlock = false
        if cameFromCameraDisguise {
            forceCameraDisguiseForCurrentLock = true
        }
        cameFromCameraDisguise = false
    }

    func handleDidEnterBackground() {
        guard !hasEnteredBackground else { return }
        hasEnteredBackground = true
        isSceneActive = false
        logger.debug("Scene entered background")
        // Rearm once for the next foreground visit, including when authentication was interrupted.
        lock(allowAutomaticBiometricRetry: true)
    }

    func handleScenePhaseChange(isActive: Bool) {
        isSceneActive = isActive
        if isActive {
            hasEnteredBackground = false
            refreshBiometricCapability()
            if let pendingTrigger = QuickEntrySharedHandoff.consumePendingLaunchIfFresh() {
                handleQuickEntry(trigger: pendingTrigger)
            }
        }
        logger.debug("Scene active: \(isActive)")
    }

    func handleQuickEntry(url: URL) {
        guard let trigger = QuickEntrySharedHandoff.parseTrigger(from: url) else { return }
        handleQuickEntry(trigger: trigger)
    }

    func handleQuickEntry(trigger: QuickEntryTrigger, defaults: UserDefaults = .standard) {
        guard !shouldRunPrimaryOnboarding else { return }
        // Clear any pending App Group handoff so active phase won't double-process the same launch.
        _ = QuickEntrySharedHandoff.consumePendingLaunchIfFresh()

        if trigger != .controlCenter && SubscriptionManager.shared.currentTier != .fullMember {
            // 非会员触发桌面小组件快捷入口：绝不切换或泄露第二空间。
            // 未解锁时保持常规默认空间解锁，解锁后自动弹出会员中心；已解锁时直接弹出会员中心。
            pendingQuickEntry = nil
            pendingQuickEntryMembershipUpsell = true
            forceCameraDisguiseForCurrentLock = false
            cameFromCameraDisguise = false
            bypassCameraDisguiseForCurrentUnlock = true
            if isUnlocked {
                registerInteraction()
            } else {
                shouldAutomaticallyAttemptBiometricUnlock = !requiresPasscodeAfterBiometricFailures
                quickEntryTriggerID = UUID()
            }
            return
        }

        pendingQuickEntryMembershipUpsell = false

        #if !targetEnvironment(macCatalyst)
        if trigger == .disguiseCamera {
            if isUnlocked {
                lock(allowAutomaticBiometricRetry: false)
            } else {
                cancelAuthentication()
                pendingQuickEntry = nil
            }
            shouldAutomaticallyAttemptBiometricUnlock = false
            bypassCameraDisguiseForCurrentUnlock = false
            cameFromCameraDisguise = false
            forceCameraDisguiseForCurrentLock = true
            return
        }
        #endif

        let resolved = QuickEntrySettingsStore.resolve(
            trigger: trigger,
            isSpaceBConfigured: isPasscodeConfigured(for: .spaceB),
            isInnerDisplay: isDuoInnerDisplayActive,
            supportsDisplaySplit: hasDeviceHinge,
            defaults: defaults
        )

        if let currentSpace = activeSpace {
            if currentSpace == resolved.targetSpace {
                forceCameraDisguiseForCurrentLock = false
                cameFromCameraDisguise = false
                bypassCameraDisguiseForCurrentUnlock = true
                selectedTab = .media
                registerInteraction()
                return
            }

            // Switching directly to another space via widget/control locks the current space first
            // to guarantee strict key isolation, then triggers neutral biometric unlock for the target space.
            lock(allowAutomaticBiometricRetry: true)
        }

        if isAuthenticating, pendingQuickEntry?.targetSpace != resolved.targetSpace {
            cancelAuthentication()
        }
        forceCameraDisguiseForCurrentLock = false
        cameFromCameraDisguise = false
        bypassCameraDisguiseForCurrentUnlock = true
        pendingQuickEntry = resolved
        shouldAutomaticallyAttemptBiometricUnlock = !requiresPasscodeAfterBiometricFailures
        quickEntryTriggerID = UUID()
    }

    func consumePendingQuickEntryMembershipUpsell() -> Bool {
        guard pendingQuickEntryMembershipUpsell else { return false }
        pendingQuickEntryMembershipUpsell = false
        return true
    }

    var pendingQuickEntryTargetSpaceForTesting: VaultSpaceKind? {
        pendingQuickEntry?.targetSpace
    }

    func registerInteraction() {
        guard isUnlocked else { return }
        lastInteractionUptime = ProcessInfo.processInfo.systemUptime
    }

    func setAutoLockSuspended(_ suspended: Bool, token: UUID) {
        if suspended {
            guard isUnlocked else { return }
            autoLockSuspensionTokens.insert(token)
        } else {
            autoLockSuspensionTokens.remove(token)
            registerInteraction()
        }
    }

    var isAutoLockSuspended: Bool {
        !autoLockSuspensionTokens.isEmpty
    }

    func setFlipLockSuppressed(_ suppressed: Bool, token: UUID) {
        if suppressed {
            guard isUnlocked else { return }
            flipLockSuppressionTokens.insert(token)
        } else {
            flipLockSuppressionTokens.remove(token)
        }
    }

    func syncDeviceFaceDownBaseline(isFaceDown: Bool) {
        wasDeviceFaceDown = isFaceDown
    }

    func handleDeviceFaceDownStateChanged(
        isFaceDown: Bool,
        defaults: UserDefaults = .standard
    ) {
        let wasFaceDown = wasDeviceFaceDown
        wasDeviceFaceDown = isFaceDown

        guard !wasFaceDown,
              isFaceDown,
              isSceneActive,
              isUnlocked,
              !isFlipLockSuppressed,
              defaults.bool(forKey: AppSettingsKey.lockOnFlipFaceDownEnabled) else {
            return
        }

        lock(allowAutomaticBiometricRetry: false)
    }

    func handleDeviceHingeUpdate(
        posture: DuoHingePosture?,
        defaults: UserDefaults = .standard
    ) {
        // 全屏弹窗切换视图层级时系统可能短暂回报 nil，不应清除铰链能力或误判合屏。
        guard let posture else { return }
        let previousPosture = duoHingePosture
        if !hasDeviceHinge {
            hasDeviceHinge = true
        }
        duoHingePosture = posture

        if previousPosture == .open,
           posture == .closed,
           isUnlocked,
           defaults.bool(forKey: AppSettingsKey.lockOnDuoFoldEnabled) {
            lock(allowAutomaticBiometricRetry: false)
            return
        }

        // 在锁屏页正在等待 Touch ID 时切换内外屏，且开启了内外屏区分，则取消旧请求并按新屏幕重新发起。
        if !isUnlocked,
           isAuthenticating,
           pendingQuickEntry == nil,
           let previousPosture,
           previousPosture != posture,
           BiometricUnlockSettings.load(from: defaults).splitByDisplay {
            cancelAuthentication()
            shouldAutomaticallyAttemptBiometricUnlock = !requiresPasscodeAfterBiometricFailures
            quickEntryTriggerID = UUID()
        }
    }

    func consumePendingUnlockMessage() -> String? {
        let message = pendingUnlockMessage
        pendingUnlockMessage = nil
        return message
    }

    func recordBiometricFailure(message: String) {
        guard message == String(localized: "生物识别验证失败。") else { return }
        consecutiveBiometricFailureCount += 1

        if requiresPasscodeAfterBiometricFailures {
            pendingUnlockMessage = String(localized: "生物识别已连续验证失败两次，请输入密码解锁。")
            shouldAutomaticallyAttemptBiometricUnlock = false
        }
    }

    func clearAllState() {
        cancelAuthentication()
        lockService.wipeAllSecurityStateForTesting()
        activeSpace = nil
        flipLockSuppressionTokens.removeAll()
        wasDeviceFaceDown = false
        pendingQuickEntry = nil
        pendingQuickEntryMembershipUpsell = false
        bypassCameraDisguiseForCurrentUnlock = false
        forceCameraDisguiseForCurrentLock = false
        cameFromCameraDisguise = false
        shouldAutomaticallyAttemptBiometricUnlock = false
        consecutiveBiometricFailureCount = 0
        pendingUnlockMessage = nil
        syncSharedImportAppState()
    }

    private func startAutoLockMonitoring() {
        autoLockTimer?.cancel()
        autoLockTimer = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.evaluateAutoLock()
            }
    }

    private func evaluateAutoLock() {
        guard isUnlocked, autoLockSuspensionTokens.isEmpty else { return }
        let timeoutSeconds = autoLockTimeoutSeconds
        guard timeoutSeconds > 0 else { return }

        let timeoutInterval = TimeInterval(timeoutSeconds)
        if ProcessInfo.processInfo.systemUptime - lastInteractionUptime >= timeoutInterval {
            lock()
        }
    }

    private var autoLockTimeoutSeconds: Int {
        let defaults = UserDefaults.standard
        if let storedSeconds = defaults.object(forKey: AppSettingsKey.autoLockTimeoutSeconds) as? Int {
            return storedSeconds
        }

        if defaults.object(forKey: AppSettingsKey.legacyAutoLockTimeoutMinutes) != nil {
            let legacyMinutes = defaults.integer(forKey: AppSettingsKey.legacyAutoLockTimeoutMinutes)
            let migratedSeconds = legacyMinutes > 0
                ? legacyMinutes * 60
                : AppSettingsKey.defaultAutoLockTimeoutSeconds
            defaults.set(migratedSeconds, forKey: AppSettingsKey.autoLockTimeoutSeconds)
            return migratedSeconds
        }

        return AppSettingsKey.defaultAutoLockTimeoutSeconds
    }

    private func syncSharedImportAppState() {
        var state = SharedImportStore.shared.appState
        state.currentTierRawValue = SubscriptionManager.shared.purchasedTier.rawValue
        state.isSpaceBConfigured = isPasscodeConfigured(for: .spaceB)
        state.spaceADisplayName = displayName(for: .spaceA)
        state.spaceBDisplayName = displayName(for: .spaceB)
        SharedImportStore.shared.appState = state
    }
}
