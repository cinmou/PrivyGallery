#!/usr/bin/env python3
"""Exercise the actual session coordinator with delayed authentication and no biometric hardware."""
import os
import platform
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
fixtures = r'''
import Foundation
import LocalAuthentication

@MainActor enum TestDriver {
    static var pending: [CheckedContinuation<BiometricKeyResult, Never>] = []
    static var requestedOverrides: [VaultSpaceKind?] = []
    static var requestedNeutralPrompts: [Bool] = []
    static var requestedInnerDisplays: [Bool] = []
    static var requestedDisplaySplits: [Bool] = []
    static var activatedKeys = 0
    static var locks = 0
    static var configuredSpaces: Set<VaultSpaceKind> = [.spaceA, .spaceB]
    static var nextDeleteResult: SpaceDeletionResult = .deletedRemainingSpace
    static var cameraDisguiseDisabledCalls = 0
    static func complete(_ index: Int, _ result: BiometricKeyResult) { pending[index].resume(returning: result) }
}
enum AppTab { case media }
enum UnlockAttemptResult { case success(VaultSpaceKind); case failure(message: String) }
enum BiometricKeyResult { case success(VaultSpaceKind, Data); case failure(message: String) }
enum PasscodeUpdateResult { case success; case failure(message: String) }
enum SpaceDeletionResult: Equatable { case deletedRemainingSpace; case resetToOnboarding; case failure(message: String) }
@MainActor struct AppLockService {
    var biometricCapability: (available: Bool, biometryType: LABiometryType) { (true, .faceID) }
    var biometricHardwareAvailable: Bool { true }
    var biometricUnlockEnabled: Bool { true }
    func unlockLockoutRemaining() -> TimeInterval? { nil }
    func isPasscodeConfigured(for space: VaultSpaceKind) -> Bool { TestDriver.configuredSpaces.contains(space) }
    func configuredPasscodeKind(for space: VaultSpaceKind) -> AppPasscodeKind? { .fourDigits }
    func configuredCoercionPasscodeKind(for space: VaultSpaceKind) -> AppPasscodeKind? { nil }
    func hasCoercionPasscode(for space: VaultSpaceKind) -> Bool { false }
    func setBiometricUnlockEnabled(_ enabled: Bool) {}
    func validate(passcode: String, for space: VaultSpaceKind, allowCoercionTrigger: Bool) -> UnlockAttemptResult { .success(space) }
    func validate(passcode: String, allowCoercionTrigger: Bool) -> UnlockAttemptResult { .success(.spaceA) }
    func biometricKey(
        context: LAContext,
        overrideSpace: VaultSpaceKind? = nil,
        useNeutralPrompt: Bool = false,
        isInnerDisplay: Bool = false,
        supportsDisplaySplit: Bool = false
    ) async -> BiometricKeyResult {
        TestDriver.requestedOverrides.append(overrideSpace)
        TestDriver.requestedNeutralPrompts.append(useNeutralPrompt)
        TestDriver.requestedInnerDisplays.append(isInnerDisplay)
        TestDriver.requestedDisplaySplits.append(supportsDisplaySplit)
        return await withCheckedContinuation { TestDriver.pending.append($0) }
    }
    func activateBiometricKey(_ data: Data, for space: VaultSpaceKind) { TestDriver.activatedKeys += 1 }
    func configureInitialPasscode(_ passcode: String, kind: AppPasscodeKind, for space: VaultSpaceKind) -> PasscodeUpdateResult { .success }
    func changePasscode(for space: VaultSpaceKind, currentPasscode: String, newPasscode: String, kind: AppPasscodeKind, allowTemporaryTypeMismatch: Bool) -> PasscodeUpdateResult { .success }
    func configureCoercionPasscode(_ passcode: String, kind: AppPasscodeKind, for space: VaultSpaceKind, allowTemporaryTypeMismatch: Bool) -> PasscodeUpdateResult { .success }
    func verify(passcode: String, for space: VaultSpaceKind) -> UnlockAttemptResult { .success(space) }
    func removeCoercionPasscode(for space: VaultSpaceKind) {}
    func deleteSpace(_ space: VaultSpaceKind, verifyingPasscode passcode: String) -> SpaceDeletionResult {
        let result = TestDriver.nextDeleteResult
        if case .resetToOnboarding = result {
            TestDriver.configuredSpaces.removeAll()
        } else if case .deletedRemainingSpace = result {
            TestDriver.configuredSpaces.remove(.spaceB)
        }
        return result
    }
    func lock() { TestDriver.locks += 1 }
    func wipeAllSecurityStateForTesting() {}
}
@MainActor enum AppIconCoordinator {
    @discardableResult
    static func setCameraDisguiseEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) async -> Error? {
        defaults.set(enabled, forKey: AppSettingsKey.cameraDisguiseEnabled)
        if !enabled {
            TestDriver.cameraDisguiseDisabledCalls += 1
        }
        return nil
    }
}
struct SharedState {
    var currentTierRawValue = ""
    var isSpaceBConfigured = false
    var spaceADisplayName = ""
    var spaceBDisplayName = ""
}
@MainActor final class SharedImportStore {
    static let shared = SharedImportStore()
    var appState = SharedState()
}
@MainActor final class SubscriptionManager {
    enum Tier: String {
        case free
        case fullMember
    }
    static let shared = SubscriptionManager()
    var purchasedTier: Tier = .free
    var currentTier: Tier { purchasedTier }
}
@MainActor enum SpaceDisplaySettings {
    static func displayName(for space: VaultSpaceKind) -> String { space.rawValue }
    static func updateDisplayName(_ name: String, for space: VaultSpaceKind) {}
}
'''
checks = r'''
import Foundation

@main struct Checks {
    @MainActor static func waitForRequest(_ count: Int) async {
        for _ in 0..<10_000 {
            if TestDriver.pending.count == count { return }
            await Task.yield()
        }
        fatalError("Authentication request was not started")
    }
    @MainActor static func main() async {
        let session = AppSessionViewModel()
        session.handleScenePhaseChange(isActive: true)
        let first = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(1)
        precondition(session.isAuthenticating)
        var settingsAccepted = true
        session.authenticateOwner(reason: "settings") { settingsAccepted = $0 }
        precondition(!settingsAccepted, "Settings authentication must not overlap the unlock prompt")
        let duplicate = await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: false)
        precondition(duplicate == nil && TestDriver.pending.count == 1, "Automatic/manual prompts must not overlap")
        session.handleScenePhaseChange(isActive: false)
        session.handleScenePhaseChange(isActive: true)
        precondition(session.isAuthenticating && !session.canAutomaticallyAttemptBiometricUnlock, "Face ID's inactive/active events must not restart authentication")
        TestDriver.complete(0, .success(.spaceB, Data([1])))
        _ = await first.value
        precondition(session.activeSpace == .spaceB && TestDriver.activatedKeys == 1)

        session.handleDidEnterBackground()
        let locks = TestDriver.locks
        session.handleDidEnterBackground()
        precondition(TestDriver.locks == locks, "Duplicate background notifications must be idempotent")
        _ = session.unlock(using: "1234")
        precondition(!session.isUnlocked, "A delayed passcode action must not unlock in the background")
        session.handleScenePhaseChange(isActive: true)
        let stale = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(2)
        session.handleDidEnterBackground()
        session.handleScenePhaseChange(isActive: true)
        let current = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(3)
        TestDriver.complete(1, .success(.spaceA, Data([2])))
        let ignored = await stale.value
        precondition(ignored == nil && !session.isUnlocked && session.isAuthenticating && TestDriver.activatedKeys == 1, "A stale success must not unlock or cancel the newer request")
        TestDriver.complete(2, .failure(message: String(localized: "生物识别已取消。")))
        _ = await current.value
        precondition(!session.isAuthenticating && !session.canAutomaticallyAttemptBiometricUnlock, "User cancellation must not cause a prompt loop")
        session.recordBiometricFailure(message: String(localized: "生物识别已取消。"))
        precondition(!session.requiresPasscodeAfterBiometricFailures)

        let manual = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: false) }
        await waitForRequest(4)
        session.lock(withMessage: "screenshot")
        TestDriver.complete(3, .success(.spaceA, Data([3])))
        _ = await manual.value
        precondition(!session.isUnlocked && TestDriver.activatedKeys == 1, "Screenshot/manual lock must defeat in-flight success")
        precondition(session.consumePendingUnlockMessage() == "screenshot")

        session.handleDidEnterBackground()
        session.handleScenePhaseChange(isActive: true)
        let interrupted = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(5)
        _ = session.unlock(using: "1234")
        TestDriver.complete(4, .success(.spaceB, Data([4])))
        _ = await interrupted.value
        precondition(session.activeSpace == .spaceA && TestDriver.activatedKeys == 1, "Passcode unlock must defeat in-flight biometric result")
        session.recordBiometricFailure(message: String(localized: "生物识别验证失败。"))
        session.recordBiometricFailure(message: String(localized: "生物识别验证失败。"))
        session.handleDidEnterBackground()
        session.handleScenePhaseChange(isActive: true)
        precondition(session.requiresPasscodeAfterBiometricFailures && !session.canAutomaticallyAttemptBiometricUnlock, "Real failures must retain the passcode fallback")

        precondition(session.biometryType == .faceID && session.biometricIconName == "faceid", "Session must expose cached biometric capability")

        // Verify camera/capture auto-lock suspension token lifecycle.
        _ = session.unlock(using: "1234")
        precondition(session.isUnlocked && !session.isAutoLockSuspended)
        let suspensionToken = UUID()
        NotificationCenter.default.post(
            name: .vaultAutoLockSuspensionDidChange,
            object: nil,
            userInfo: ["token": suspensionToken, "suspended": true]
        )
        precondition(session.isAutoLockSuspended, "Auto-lock suspension notification must suspend inactivity locking while unlocked")
        NotificationCenter.default.post(
            name: .vaultAutoLockSuspensionDidChange,
            object: nil,
            userInfo: ["token": suspensionToken, "suspended": false]
        )
        precondition(!session.isAutoLockSuspended, "Releasing the token must resume inactivity auto-lock")
        session.setAutoLockSuspended(true, token: suspensionToken)
        precondition(session.isAutoLockSuspended)
        session.handleDidEnterBackground()
        precondition(!session.isUnlocked && !session.isAutoLockSuspended, "Entering background must still lock and clear auto-lock suspensions")

        // Verify facade album / blank widget / control center routing, membership gating, and isolation.
        session.handleScenePhaseChange(isActive: true)
        let testDefaults = UserDefaults(suiteName: "privygallery.test.quickentry.\(UUID().uuidString)")!
        let sharedDefaults = UserDefaults(suiteName: "privygallery.test.shared.\(UUID().uuidString)")!
        let tempContainerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("privygallery-facade-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempContainerURL) }

        let albumA1 = WidgetFacadePublicAlbum(
            id: UUID(),
            title: "旅行记录",
            photos: [
                WidgetFacadePhotoItem(
                    sourceFilename: "src_1.jpg",
                    displayFilename: "disp_1.jpg"
                )
            ],
            borderStyle: .woodFrame,
            showsTitle: false,
            rotationInterval: .hourly
        )
        let albumA2 = WidgetFacadePublicAlbum(id: UUID(), title: "超出上限", borderStyle: .thinWhite)
        let albumB1 = WidgetFacadePublicAlbum(id: UUID(), title: "城市光影", borderStyle: .thinDark, rotationInterval: .fifteenMinutes)
        let albumB2 = WidgetFacadePublicAlbum(id: UUID(), title: "空间B超限", borderStyle: .none)

        precondition(QuickEntrySettingsStore.saveFacadeAlbum(albumA1, for: .spaceA, defaults: testDefaults, sharedDefaults: sharedDefaults, reloadTimelines: false))
        precondition(!QuickEntrySettingsStore.canCreateFacadeAlbum(for: .spaceA, defaults: testDefaults, sharedDefaults: sharedDefaults), "Each space must allow at most 1 facade album")
        precondition(!QuickEntrySettingsStore.saveFacadeAlbum(albumA2, for: .spaceA, defaults: testDefaults, sharedDefaults: sharedDefaults, reloadTimelines: false), "Saving a 2nd facade album in Space A must be rejected")
        precondition(QuickEntrySettingsStore.saveFacadeAlbum(albumA1, for: .spaceA, defaults: testDefaults, sharedDefaults: sharedDefaults, reloadTimelines: false), "Updating an existing facade album must remain allowed at cap")
        precondition(QuickEntrySettingsStore.saveFacadeAlbum(albumB1, for: .spaceB, defaults: testDefaults, sharedDefaults: sharedDefaults, reloadTimelines: false), "Space B must have its own independent cap of 1 facade album")
        precondition(!QuickEntrySettingsStore.saveFacadeAlbum(albumB2, for: .spaceB, defaults: testDefaults, sharedDefaults: sharedDefaults, reloadTimelines: false), "Saving a 2nd facade album in Space B must be rejected")
        precondition(QuickEntrySettingsStore.facadeAlbums(for: .spaceA, defaults: testDefaults, sharedDefaults: sharedDefaults).count == 1)
        precondition(QuickEntrySettingsStore.facadeAlbums(for: .spaceB, defaults: testDefaults, sharedDefaults: sharedDefaults).count == 1)

        // Verify Control Center target space resolution (including Space B fallback when unconfigured).
        let defaultBioSettings = BiometricUnlockSettings(
            mode: .manual,
            manualSpace: .spaceA,
            scheduledPrimarySpace: .spaceB,
            scheduleStartMinutes: 21 * 60,
            scheduleEndMinutes: 8 * 60
        )
        QuickEntrySettingsStore.setControlCenterTargetSpace(.followDefault, defaults: testDefaults)
        let ccDefault = QuickEntrySettingsStore.resolve(trigger: .controlCenter, isSpaceBConfigured: true, biometricSettings: defaultBioSettings, defaults: testDefaults)
        precondition(ccDefault.targetSpace == .spaceA && !ccDefault.usesExplicitSpace)

        QuickEntrySettingsStore.setControlCenterTargetSpace(.spaceB, defaults: testDefaults)
        let ccSpaceB = QuickEntrySettingsStore.resolve(trigger: .controlCenter, isSpaceBConfigured: true, biometricSettings: defaultBioSettings, defaults: testDefaults)
        precondition(ccSpaceB.targetSpace == .spaceB && ccSpaceB.usesExplicitSpace)
        let ccSpaceBFallback = QuickEntrySettingsStore.resolve(trigger: .controlCenter, isSpaceBConfigured: false, biometricSettings: defaultBioSettings, defaults: testDefaults)
        precondition(ccSpaceBFallback.targetSpace == .spaceA && !ccSpaceBFallback.usesExplicitSpace, "Control center Space B must fall back silently when Space B is not configured")

        // Verify blank widget and disguise camera resolution follow default space without explicit override.
        let blankResolved = QuickEntrySettingsStore.resolve(trigger: .blankWidget, isSpaceBConfigured: true, biometricSettings: defaultBioSettings, defaults: testDefaults)
        precondition(blankResolved.targetSpace == .spaceA && !blankResolved.usesExplicitSpace)
        let cameraResolved = QuickEntrySettingsStore.resolve(trigger: .disguiseCamera, isSpaceBConfigured: true, biometricSettings: defaultBioSettings, defaults: testDefaults)
        precondition(cameraResolved.targetSpace == .spaceA && !cameraResolved.usesExplicitSpace)

        // Verify facade album resolution falls back silently for unknown album IDs.
        let unknownResolved = QuickEntrySettingsStore.resolve(trigger: .facadeAlbum(UUID()), isSpaceBConfigured: true, biometricSettings: defaultBioSettings, defaults: testDefaults)
        precondition(unknownResolved.targetSpace == .spaceA && !unknownResolved.usesExplicitSpace)

        // 1) Non-member (free) quick entry must NEVER switch or leak Space B, must bypass disguise, and must flag membership upsell.
        SubscriptionManager.shared.purchasedTier = .free
        _ = session.unlock(space: .spaceA, using: "1234")
        precondition(session.activeSpace == .spaceA)
        session.handleQuickEntry(trigger: .facadeAlbum(albumB1.id), defaults: testDefaults)
        precondition(session.activeSpace == .spaceA && session.isUnlocked, "Non-member quick entry while unlocked must stay in active space and never leak Space B")
        precondition(session.pendingQuickEntryTargetSpaceForTesting == nil && !session.forceCameraDisguiseForCurrentLock && session.bypassCameraDisguiseForCurrentUnlock)
        precondition(session.consumePendingQuickEntryMembershipUpsell(), "Non-member quick entry must request membership upsell")
        precondition(!session.consumePendingQuickEntryMembershipUpsell(), "Consuming membership upsell must clear the pending flag")

        // Non-member tapping widget while locked: must NOT queue Space B, must bypass camera disguise, unlock via default space, then surface upsell.
        session.lock(allowAutomaticBiometricRetry: true)
        precondition(!session.isUnlocked && !session.pendingQuickEntryMembershipUpsell && !session.forceCameraDisguiseForCurrentLock)
        session.handleQuickEntry(trigger: .blankWidget, defaults: testDefaults)
        precondition(session.pendingQuickEntryTargetSpaceForTesting == nil, "Non-member quick entry while locked must not target Space B")
        precondition(session.pendingQuickEntryMembershipUpsell && !session.forceCameraDisguiseForCurrentLock && session.bypassCameraDisguiseForCurrentUnlock, "Non-member widget tap must mark upsell pending and enter unlock screen")
        let freeBioUnlock = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(6)
        precondition(TestDriver.requestedOverrides.last == .some(nil) && TestDriver.requestedNeutralPrompts.last == false, "Non-member unlock must proceed as normal default unlock")
        TestDriver.complete(5, .success(.spaceA, Data([8])))
        _ = await freeBioUnlock.value
        precondition(session.activeSpace == .spaceA && session.consumePendingQuickEntryMembershipUpsell(), "Membership upsell must be consumed after unlocking into LibraryTabView")

        // 2) Pro member: .disguiseCamera while unlocked must lock first, suppress automatic biometrics, and force camera disguise.
        SubscriptionManager.shared.purchasedTier = .fullMember
        precondition(session.activeSpace == .spaceA)
        session.handleQuickEntry(trigger: .disguiseCamera, defaults: testDefaults)
        precondition(!session.isUnlocked, "Pro disguiseCamera trigger while unlocked must lock first")
        precondition(session.forceCameraDisguiseForCurrentLock && !session.bypassCameraDisguiseForCurrentUnlock && !session.cameFromCameraDisguise, "Pro disguiseCamera trigger must force camera disguise")
        precondition(!session.canAutomaticallyAttemptBiometricUnlock && !session.isAuthenticating && !session.pendingQuickEntryMembershipUpsell, "Pro disguiseCamera trigger must suppress automatic biometrics")

        // Triple-tap secret door from disguise camera -> revealLockScreenFromDisguise -> returnToCameraDisguise.
        session.revealLockScreenFromDisguise()
        precondition(!session.forceCameraDisguiseForCurrentLock && session.bypassCameraDisguiseForCurrentUnlock && session.cameFromCameraDisguise, "revealLockScreenFromDisguise must clear force flag, bypass disguise, and remember camera origin")
        precondition(session.canAutomaticallyAttemptBiometricUnlock, "revealLockScreenFromDisguise must allow automatic biometric unlock")
        session.returnToCameraDisguise()
        precondition(session.forceCameraDisguiseForCurrentLock && !session.bypassCameraDisguiseForCurrentUnlock && !session.cameFromCameraDisguise && !session.canAutomaticallyAttemptBiometricUnlock, "returnToCameraDisguise must restore forced camera disguise when opened from camera")

        // Pro member: .facadeAlbum while in forced camera disguise must clear forceCameraDisguise, bypass disguise, and target mapped space.
        session.handleQuickEntry(trigger: .facadeAlbum(albumB1.id), defaults: testDefaults)
        precondition(!session.isUnlocked && !session.forceCameraDisguiseForCurrentLock && session.bypassCameraDisguiseForCurrentUnlock && session.pendingQuickEntryTargetSpaceForTesting == .spaceB && !session.pendingQuickEntryMembershipUpsell, "Pro facade album must exit camera disguise and queue Space B")

        let quickSwitch = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(7)
        precondition(TestDriver.requestedOverrides.last == .spaceB && TestDriver.requestedNeutralPrompts.last == true, "Pro quick entry biometric prompt must target mapped space with a neutral reason")
        TestDriver.complete(6, .success(.spaceB, Data([9])))
        _ = await quickSwitch.value
        precondition(session.activeSpace == .spaceB && !session.pendingQuickEntryMembershipUpsell && !session.forceCameraDisguiseForCurrentLock)

        // 3) Pro member: Control Center configured for Space A while in Space B locks Space B, bypasses disguise, and queues Space A.
        QuickEntrySettingsStore.setControlCenterTargetSpace(.spaceA, defaults: testDefaults)
        session.handleQuickEntry(trigger: .controlCenter, defaults: testDefaults)
        precondition(!session.isUnlocked && !session.forceCameraDisguiseForCurrentLock && session.bypassCameraDisguiseForCurrentUnlock && session.pendingQuickEntryTargetSpaceForTesting == .spaceA, "Control center cross-space launch must lock Space B and queue Space A")
        let ccSwitch = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(8)
        precondition(TestDriver.requestedOverrides.last == .spaceA && TestDriver.requestedNeutralPrompts.last == true)
        TestDriver.complete(7, .success(.spaceA, Data([10])))
        _ = await ccSwitch.value
        precondition(session.activeSpace == .spaceA)

        // 4) Pro member: .disguiseCamera while locked with in-flight biometrics must cancel biometrics and enter disguise camera; normal lock clears force flag.
        session.lock(allowAutomaticBiometricRetry: true)
        let inFlightBeforeCamera = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(9)
        session.handleQuickEntry(trigger: .disguiseCamera, defaults: testDefaults)
        precondition(!session.isAuthenticating && session.forceCameraDisguiseForCurrentLock && !session.canAutomaticallyAttemptBiometricUnlock)
        TestDriver.complete(8, .success(.spaceA, Data([11])))
        _ = await inFlightBeforeCamera.value
        precondition(!session.isUnlocked && session.forceCameraDisguiseForCurrentLock, "Cancelled in-flight biometric result must not unlock after disguiseCamera trigger")
        session.lock(allowAutomaticBiometricRetry: true)
        precondition(!session.forceCameraDisguiseForCurrentLock && !session.cameFromCameraDisguise, "Normal lock must clear forced camera disguise state")

        // 5) Pro member: blank widget quick launch while locked targets default space; while already in default space stays unlocked.
        _ = session.unlock(space: .spaceA, using: "1234")
        session.handleQuickEntry(trigger: .blankWidget, defaults: testDefaults)
        precondition(session.activeSpace == .spaceA, "Blank widget matching current unlocked space must keep current session active")
        session.lock(allowAutomaticBiometricRetry: true)
        session.handleQuickEntry(trigger: .blankWidget, defaults: testDefaults)
        precondition(session.pendingQuickEntryTargetSpaceForTesting == .spaceA && !session.forceCameraDisguiseForCurrentLock && session.bypassCameraDisguiseForCurrentUnlock)

        // 6) Free user: Control Center quick entry must bypass membership gating and route directly to configured target space.
        SubscriptionManager.shared.purchasedTier = .free
        _ = session.unlock(space: .spaceA, using: "1234")
        QuickEntrySettingsStore.setControlCenterTargetSpace(.spaceB, defaults: testDefaults)
        session.handleQuickEntry(trigger: .controlCenter, defaults: testDefaults)
        precondition(!session.isUnlocked && !session.pendingQuickEntryMembershipUpsell && !session.forceCameraDisguiseForCurrentLock && session.bypassCameraDisguiseForCurrentUnlock, "Free user Control Center launch must not trigger membership upsell")
        precondition(session.pendingQuickEntryTargetSpaceForTesting == .spaceB, "Free user Control Center launch must target configured Space B directly")
        let freeCCSwitch = Task { await session.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(10)
        precondition(TestDriver.requestedOverrides.last == .spaceB && TestDriver.requestedNeutralPrompts.last == true, "Free user Control Center biometric prompt must target configured space neutrally")
        TestDriver.complete(9, .success(.spaceB, Data([12])))
        _ = await freeCCSwitch.value
        precondition(session.activeSpace == .spaceB && !session.pendingQuickEntryMembershipUpsell, "Free user Control Center launch must unlock directly into Space B without upsell")

        // Verify URL round-trip parsing and rejection of non-neutral / malformed inputs.
        let blankURL = QuickEntrySharedHandoff.makeBlankWidgetURL()
        precondition(QuickEntrySharedHandoff.parseTrigger(from: blankURL) == .blankWidget)
        let cameraURL = QuickEntrySharedHandoff.makeDisguiseCameraWidgetURL()
        precondition(cameraURL.absoluteString == "privygallery://quick-entry?kind=camera")
        precondition(QuickEntrySharedHandoff.parseTrigger(from: cameraURL) == .disguiseCamera)
        let albumURL = QuickEntrySharedHandoff.makeFacadeAlbumURL(albumID: albumB1.id)
        precondition(QuickEntrySharedHandoff.parseTrigger(from: albumURL) == .facadeAlbum(albumB1.id))
        precondition(QuickEntrySharedHandoff.parseTrigger(from: URL(string: "privygallery://quick-entry?kind=album&id=spaceB")!) == nil)
        precondition(QuickEntrySharedHandoff.parseTrigger(from: URL(string: "privygallery://quick-entry?slot=spaceB")!) == nil)
        precondition(QuickEntrySharedHandoff.parseTrigger(from: URL(string: "privygallery://quick-entry?kind=unknown")!) == nil)

        // Verify WidgetFacadeStore file helpers & emergency wipe.
        let albumDir = try! WidgetFacadeStore.ensureAlbumDirectoryURL(for: albumB1.id, containerURL: tempContainerURL)
        let photoURL = WidgetFacadeStore.photoDisplayFileURL(albumID: albumB1.id, filename: "disp_test.jpg", containerURL: tempContainerURL)!
        try! Data([0xFF, 0xD8]).write(to: photoURL)
        precondition(FileManager.default.fileExists(atPath: albumDir.path()))
        precondition(WidgetFacadeStore.photoDisplayFileURL(albumID: albumB1.id, filename: "../escape.jpg", containerURL: tempContainerURL) == nil)
        WidgetFacadeStore.setProUnlocked(true, defaults: sharedDefaults, reloadTimelines: false)
        precondition(WidgetFacadeStore.isProUnlocked(defaults: sharedDefaults))
        QuickEntrySharedHandoff.recordPendingLaunch(.controlCenter, defaults: sharedDefaults)
        WidgetFacadeStore.wipeAllFacadeData(defaults: sharedDefaults, containerURL: tempContainerURL, reloadTimelines: false)
        precondition(!FileManager.default.fileExists(atPath: albumDir.path()))
        precondition(WidgetFacadeStore.loadPublicAlbums(defaults: sharedDefaults).isEmpty)
        precondition(!WidgetFacadeStore.isProUnlocked(defaults: sharedDefaults))
        precondition(QuickEntrySharedHandoff.consumePendingLaunchIfFresh(defaults: sharedDefaults) == nil)

        precondition(AppPasscodeKind.fourDigits.expectedLength == 4 && AppPasscodeKind.sixDigits.expectedLength == 6 && AppPasscodeKind.custom.expectedLength == 8)
        precondition(AppPasscodeKind.fourDigits.sanitized("12ab3456") == "1234", "Numeric sanitizer must keep ASCII digits and enforce expectedLength")
        precondition(AppPasscodeKind.fourDigits.sanitized("１２３４") == "", "Full-width digits must be rejected for numeric passcodes")
        precondition(AppPasscodeKind.sixDigits.normalized("12٣٤56") == "1256", "Non-ASCII Unicode digits must be stripped from numeric passcodes")
        precondition(!AppPasscodeKind.fourDigits.isValid("１２３４"), "Full-width digits must not validate as a 4-digit passcode")
        precondition(!AppPasscodeKind.fourDigits.isReadyForSubmission("123") && AppPasscodeKind.fourDigits.isReadyForSubmission("1234"))
        precondition(!AppPasscodeKind.sixDigits.isReadyForSubmission("12345") && AppPasscodeKind.sixDigits.isReadyForSubmission("123456"))
        precondition(!AppPasscodeKind.custom.isReadyForSubmission("") && AppPasscodeKind.custom.isReadyForSubmission("a"))

        // Verify AppSessionViewModel.deleteSpace coordinator state transitions.
        _ = session.unlock(space: .spaceA, using: "1234")
        precondition(session.activeSpace == .spaceA)
        TestDriver.nextDeleteResult = .failure(message: "wrong")
        let failedDelete = await session.deleteSpace(.spaceA, verifyingPasscode: "0000")
        precondition(failedDelete == .failure(message: "wrong") && session.activeSpace == .spaceA, "Failed space deletion must keep current session active")

        TestDriver.nextDeleteResult = .deletedRemainingSpace
        let dualDelete = await session.deleteSpace(.spaceB, verifyingPasscode: "2222")
        precondition(dualDelete == .deletedRemainingSpace && !session.isUnlocked && !session.shouldRunPrimaryOnboarding, "Dual-space deletion must lock session while keeping primary space")

        _ = session.unlock(space: .spaceA, using: "1234")
        UserDefaults.standard.set(true, forKey: AppSettingsKey.cameraDisguiseEnabled)
        TestDriver.nextDeleteResult = .resetToOnboarding
        let singleDelete = await session.deleteSpace(.spaceA, verifyingPasscode: "1234")
        precondition(singleDelete == .resetToOnboarding && !session.isUnlocked && session.shouldRunPrimaryOnboarding, "Single-space deletion must transition to primary onboarding")
        precondition(TestDriver.cameraDisguiseDisabledCalls == 1 && !UserDefaults.standard.bool(forKey: AppSettingsKey.cameraDisguiseEnabled), "Single-space deletion must disable camera disguise")
        UserDefaults.standard.removeObject(forKey: AppSettingsKey.cameraDisguiseEnabled)

        // Verify BiometricUnlockSettings multi-schedule, weekday rollover, Duo display split, and legacy migration.
        var fixedCal = Calendar(identifier: .gregorian)
        fixedCal.timeZone = TimeZone(secondsFromGMT: 0)!
        func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
            fixedCal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        }
        // 2026-12-04 is Friday, 2026-12-05 is Saturday, 2026-12-07 is Monday.
        let friWorkNoon = makeDate(year: 2026, month: 12, day: 4, hour: 12, minute: 0)
        let friNight = makeDate(year: 2026, month: 12, day: 4, hour: 22, minute: 30)
        let satEarlyMorning = makeDate(year: 2026, month: 12, day: 5, hour: 2, minute: 0)
        let satNoon = makeDate(year: 2026, month: 12, day: 5, hour: 12, minute: 0)
        let monEarlyMorning = makeDate(year: 2026, month: 12, day: 7, hour: 2, minute: 0)

        let duoRuleWork = BiometricScheduleRule(
            weekdays: BiometricWeekday.weekdaysOnly,
            startMinutes: 9 * 60,
            endMinutes: 18 * 60,
            outerSpace: .spaceA,
            innerSpace: .spaceA
        )
        let duoRuleOvernight = BiometricScheduleRule(
            weekdays: BiometricWeekday.weekdaysOnly,
            startMinutes: 21 * 60,
            endMinutes: 8 * 60,
            outerSpace: .spaceB,
            innerSpace: .spaceB
        )
        let duoComplexSettings = BiometricUnlockSettings(
            mode: .scheduled,
            manualSpace: .spaceA,
            manualInnerSpace: .spaceB,
            splitByDisplay: true,
            scheduleRules: [duoRuleWork, duoRuleOvernight]
        )

        // Workday noon: both outer and inner resolve to Space A (same space in a schedule!).
        precondition(duoComplexSettings.resolvedSpace(for: friWorkNoon, isInnerDisplay: false, supportsDisplaySplit: true, calendar: fixedCal) == .spaceA)
        precondition(duoComplexSettings.resolvedSpace(for: friWorkNoon, isInnerDisplay: true, supportsDisplaySplit: true, calendar: fixedCal) == .spaceA)
        // Workday overnight: Friday 22:30 and Saturday 02:00 (rolled over from Friday) both resolve to Space B.
        precondition(duoComplexSettings.resolvedSpace(for: friNight, isInnerDisplay: false, supportsDisplaySplit: true, calendar: fixedCal) == .spaceB)
        precondition(duoComplexSettings.resolvedSpace(for: satEarlyMorning, isInnerDisplay: true, supportsDisplaySplit: true, calendar: fixedCal) == .spaceB)
        // Monday 02:00 is early morning after Sunday (not a weekday), so overnight weekday rule must NOT match -> falls back to usual outer A / inner B.
        precondition(duoComplexSettings.resolvedSpace(for: monEarlyMorning, isInnerDisplay: false, supportsDisplaySplit: true, calendar: fixedCal) == .spaceA)
        precondition(duoComplexSettings.resolvedSpace(for: monEarlyMorning, isInnerDisplay: true, supportsDisplaySplit: true, calendar: fixedCal) == .spaceB)
        // Saturday noon: no rule matches -> falls back to usual outer A / inner B on Duo, and ignores splitByDisplay on non-Duo.
        precondition(duoComplexSettings.resolvedSpace(for: satNoon, isInnerDisplay: false, supportsDisplaySplit: true, calendar: fixedCal) == .spaceA)
        precondition(duoComplexSettings.resolvedSpace(for: satNoon, isInnerDisplay: true, supportsDisplaySplit: true, calendar: fixedCal) == .spaceB)
        precondition(duoComplexSettings.resolvedSpace(for: satNoon, isInnerDisplay: true, supportsDisplaySplit: false, calendar: fixedCal) == .spaceA, "Non-Duo devices must ignore splitByDisplay")

        // Verify persistence round-trip & legacy scheduled migration.
        let bioDefaults = UserDefaults(suiteName: "privygallery.test.bio.\(UUID().uuidString)")!
        duoComplexSettings.save(to: bioDefaults)
        let loadedComplex = BiometricUnlockSettings.load(from: bioDefaults)
        precondition(loadedComplex == duoComplexSettings, "BiometricUnlockSettings must round-trip cleanly")

        let legacyDefaults = UserDefaults(suiteName: "privygallery.test.bio.legacy.\(UUID().uuidString)")!
        legacyDefaults.set(BiometricUnlockMode.scheduled.rawValue, forKey: AppSettingsKey.biometricUnlockMode)
        legacyDefaults.set(VaultSpaceKind.spaceA.rawValue, forKey: AppSettingsKey.biometricDefaultSpace)
        legacyDefaults.set(VaultSpaceKind.spaceA.rawValue, forKey: AppSettingsKey.biometricScheduledPrimarySpace)
        legacyDefaults.set(21 * 60, forKey: AppSettingsKey.biometricScheduleStartMinutes)
        legacyDefaults.set(8 * 60, forKey: AppSettingsKey.biometricScheduleEndMinutes)
        let migratedLegacy = BiometricUnlockSettings.load(from: legacyDefaults)
        precondition(migratedLegacy.mode == .scheduled && migratedLegacy.manualSpace == .spaceB && migratedLegacy.scheduleRules.count == 1 && migratedLegacy.scheduleRules[0].outerSpace == .spaceA, "Legacy scheduled settings must keep outside-schedule opposite space behavior")

        // Verify Duo hinge fold-to-lock, nil ignoring, posture forwarding, and flip-to-lock with backup suppression.
        let motionDefaults = UserDefaults(suiteName: "privygallery.test.motion.\(UUID().uuidString)")!
        motionDefaults.set(true, forKey: AppSettingsKey.lockOnDuoFoldEnabled)
        motionDefaults.set(true, forKey: AppSettingsKey.lockOnFlipFaceDownEnabled)
        duoComplexSettings.save(to: motionDefaults)

        TestDriver.configuredSpaces = [.spaceA, .spaceB]
        let duoSession = AppSessionViewModel()
        duoSession.handleScenePhaseChange(isActive: true)
        precondition(!duoSession.hasDeviceHinge && !duoSession.isDuoInnerDisplayActive)

        // Initial open posture sets hasDeviceHinge without locking.
        _ = duoSession.unlock(space: .spaceA, using: "1234")
        duoSession.handleDeviceHingeUpdate(posture: .open, defaults: motionDefaults)
        precondition(duoSession.hasDeviceHinge && duoSession.isDuoInnerDisplayActive && duoSession.isUnlocked)
        // Transient nil hinge must not clear hasDeviceHinge or lock.
        duoSession.handleDeviceHingeUpdate(posture: nil, defaults: motionDefaults)
        precondition(duoSession.hasDeviceHinge && duoSession.isDuoInnerDisplayActive && duoSession.isUnlocked)
        // Folding open -> closed locks immediately without auto biometric retry.
        duoSession.handleDeviceHingeUpdate(posture: .closed, defaults: motionDefaults)
        precondition(!duoSession.isUnlocked && !duoSession.canAutomaticallyAttemptBiometricUnlock && !duoSession.isDuoInnerDisplayActive, "Fold-to-lock must lock on open -> closed transition without auto biometric retry")
        // Unlocking while already closed (outer display) must NOT re-lock on repeated .closed events.
        _ = duoSession.unlock(space: .spaceA, using: "1234")
        duoSession.handleDeviceHingeUpdate(posture: .closed, defaults: motionDefaults)
        precondition(duoSession.isUnlocked, "Repeated closed updates while using outer display must not lock")

        // Flip-to-lock: baseline already faceDown must not lock immediately; upright -> faceDown locks unless suppressed.
        duoSession.syncDeviceFaceDownBaseline(isFaceDown: true)
        duoSession.handleDeviceFaceDownStateChanged(isFaceDown: true, defaults: motionDefaults)
        precondition(duoSession.isUnlocked, "Already face-down baseline must not trigger flip-to-lock")
        duoSession.handleDeviceFaceDownStateChanged(isFaceDown: false, defaults: motionDefaults)
        let backupToken = UUID()
        duoSession.setFlipLockSuppressed(true, token: backupToken)
        duoSession.handleDeviceFaceDownStateChanged(isFaceDown: true, defaults: motionDefaults)
        precondition(duoSession.isUnlocked, "Backup transfer must suppress flip-to-lock")
        duoSession.setFlipLockSuppressed(false, token: backupToken)
        duoSession.handleDeviceFaceDownStateChanged(isFaceDown: false, defaults: motionDefaults)
        duoSession.handleDeviceFaceDownStateChanged(isFaceDown: true, defaults: motionDefaults)
        precondition(!duoSession.isUnlocked && !duoSession.canAutomaticallyAttemptBiometricUnlock, "Flipping face-down while unlocked and unsuppressed must lock without auto biometric retry")

        // Biometric unlock on Duo forwards isInnerDisplay and supportsDisplaySplit; unfolding while authenticating cancels stale request and rearms.
        duoSession.handleDeviceHingeUpdate(posture: .closed, defaults: motionDefaults)
        let pendingOuterIndex = TestDriver.pending.count
        let outerBioTask = Task { await duoSession.unlockPrimaryWithBiometrics(isAutomaticAttempt: false) }
        await waitForRequest(pendingOuterIndex + 1)
        precondition(TestDriver.requestedInnerDisplays.last == false && TestDriver.requestedDisplaySplits.last == true)
        duoSession.handleDeviceHingeUpdate(posture: .open, defaults: motionDefaults)
        precondition(!duoSession.isAuthenticating && duoSession.canAutomaticallyAttemptBiometricUnlock, "Changing Duo display posture during biometric prompt with splitByDisplay enabled must cancel stale prompt and rearm")
        TestDriver.complete(pendingOuterIndex, .success(.spaceA, Data([99])))
        _ = await outerBioTask.value
        precondition(!duoSession.isUnlocked, "Cancelled outer biometric completion must be discarded")

        let pendingInnerIndex = TestDriver.pending.count
        let innerBioTask = Task { await duoSession.unlockPrimaryWithBiometrics(isAutomaticAttempt: true) }
        await waitForRequest(pendingInnerIndex + 1)
        precondition(TestDriver.requestedInnerDisplays.last == true && TestDriver.requestedDisplaySplits.last == true)
        TestDriver.complete(pendingInnerIndex, .success(.spaceB, Data([100])))
        _ = await innerBioTask.value
        precondition(duoSession.activeSpace == .spaceB)

        print("App lock lifecycle and delayed authentication regressions passed")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='privygallery-app-lock-') as folder:
    folder = Path(folder)
    (folder / 'Fixtures.swift').write_text(fixtures)
    (folder / 'Session.swift').write_text((ROOT / 'SecurityFolder/App/AppSessionViewModel.swift').read_text())
    (folder / 'Checks.swift').write_text(checks)
    subprocess.run(['swiftc', '-parse-as-library', '-module-cache-path', str(folder / 'module-cache'),
                    str(folder / 'Fixtures.swift'), str(folder / 'Session.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/AppPasscodeKind.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/VaultSpaceKind.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/AppSettingsKey.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/BiometricUnlockSettings.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/QuickEntrySettings.swift'),
                    str(ROOT / 'Widgets/QuickEntryShared.swift'),
                    str(ROOT / 'SecurityFolder/Shared/Models/AppNotifications.swift'),
                    str(folder / 'Checks.swift'), '-o', str(folder / 'checks')], check=True)
    subprocess.run([str(folder / 'checks')], check=True)

# Second suite: real AppLockService + real VaultCryptoService + real QuickEntrySettingsStore + real SpaceDisplaySettings
space_deletion_fixtures = r'''
import Foundation
import Security

// In-memory Keychain shadowing Security.SecItem* so tests exercise real VaultCryptoService & AppLockService
// without touching the host macOS login keychain or requiring code-signing entitlements.
final class InMemoryKeychain {
    static let shared = InMemoryKeychain()
    private let lock = NSLock()
    private var store: [String: Data] = [:]

    private func compositeKey(service: String, account: String) -> String {
        "\(service)::\(account)"
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        store.removeAll()
    }

    func add(_ query: CFDictionary) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String,
              let value = dict[kSecValueData as String] as? Data else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        let key = compositeKey(service: service, account: account)
        if store[key] != nil { return errSecDuplicateItem }
        store[key] = value
        return errSecSuccess
    }

    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String,
              let updates = attributes as? [String: Any],
              let value = updates[kSecValueData as String] as? Data else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        let key = compositeKey(service: service, account: account)
        guard store[key] != nil else { return errSecItemNotFound }
        store[key] = value
        return errSecSuccess
    }

    func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        let key = compositeKey(service: service, account: account)
        guard let value = store[key] else { return errSecItemNotFound }
        if (dict[kSecReturnData as String] as? Bool) == true {
            result?.pointee = value as CFData
        }
        return errSecSuccess
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        if let account = dict[kSecAttrAccount as String] as? String {
            let key = compositeKey(service: service, account: account)
            return store.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
        }
        let prefix = "\(service)::"
        let matchingKeys = store.keys.filter { $0.hasPrefix(prefix) }
        matchingKeys.forEach { store.removeValue(forKey: $0) }
        return matchingKeys.isEmpty ? errSecItemNotFound : errSecSuccess
    }

    func exists(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return store[compositeKey(service: service, account: account)] != nil
    }
}

func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    InMemoryKeychain.shared.add(attributes)
}
func SecItemUpdate(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus {
    InMemoryKeychain.shared.update(query, attributesToUpdate)
}
func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    InMemoryKeychain.shared.copyMatching(query, result)
}
@discardableResult
func SecItemDelete(_ query: CFDictionary) -> OSStatus {
    InMemoryKeychain.shared.delete(query)
}

final class MediaThumbnailService {
    static let shared = MediaThumbnailService()
    var clearCount = 0
    func clearCache() { clearCount += 1 }
}

struct EmergencyWipeService {
    func performCoercionWipeAndTerminate() -> Never {
        fatalError("Unexpected coercion wipe during test")
    }
}

enum SharedImportSpace: String { case spaceA, spaceB }
struct SharedImportAppState {
    var currentTierRawValue: Int = 0
}
final class SharedImportStore {
    static let shared = SharedImportStore()
    var appState = SharedImportAppState()
    var lastDeletion: (space: SharedImportSpace, hasSurvivingSpace: Bool)?
    func handleSpaceDeletion(deletedSpace: SharedImportSpace, hasSurvivingSpace: Bool) {
        lastDeletion = (deletedSpace, hasSurvivingSpace)
    }
}

nonisolated struct CachedMembershipStore: Sendable {
    static let defaultService = "com.cinmouice.MediaVault.membership"
    static let defaultAccount = "verifiedProPurchase.v1"
    static let shared = CachedMembershipStore()

    func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.defaultService,
            kSecAttrAccount as String: Self.defaultAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}

final class VaultFileStorageService {
    static let shared = VaultFileStorageService()
    private let fm = FileManager.default
    var documentsDirectory: URL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PRIVY_TEST_HOME"]!).appendingPathComponent("Documents", isDirectory: true)
    var vaultStorageRootDirectory: URL { documentsDirectory.appendingPathComponent("VaultStorage", isDirectory: true) }
    func spaceDirectory(for space: VaultSpaceKind) -> URL {
        vaultStorageRootDirectory.appendingPathComponent(space == .spaceA ? "Space_A" : "Space_B", isDirectory: true)
    }
    func removeSpaceStorageDirectory(for space: VaultSpaceKind) {
        let dir = spaceDirectory(for: space)
        if fm.fileExists(atPath: dir.path(percentEncoded: false)) {
            try? fm.removeItem(at: dir)
        }
    }
    func promoteSecondaryStorageDirectoryToPrimary() throws {
        let primary = spaceDirectory(for: .spaceA)
        let secondary = spaceDirectory(for: .spaceB)
        if fm.fileExists(atPath: primary.path(percentEncoded: false)) {
            try fm.removeItem(at: primary)
        }
        if fm.fileExists(atPath: secondary.path(percentEncoded: false)) {
            try fm.moveItem(at: secondary, to: primary)
        }
    }
}
'''

space_deletion_checks = r'''
import Foundation

@main struct SpaceDeletionChecks {
    static func main() {
        let fm = FileManager.default
        let crypto = VaultCryptoService.shared
        let storage = VaultFileStorageService.shared
        let vaultService = "com.cinmouice.SecurityFolder.vault"
        let promotedSaltAccount = "space.spaceA.promoted.salt"

        let defaults = UserDefaults(suiteName: "privygallery.test.spacedel.\(UUID().uuidString)")!
        let sharedDefaults = UserDefaults(suiteName: "privygallery.test.spacedel.shared.\(UUID().uuidString)")!
        let widgetContainer = fm.temporaryDirectory.appendingPathComponent("privygallery-spacedel-widgets-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: widgetContainer) }

        let appSupport = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PRIVY_TEST_HOME"]!)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let lockService = AppLockService(cryptoService: crypto, defaults: defaults, applicationSupportDirectory: appSupport)
        defaults.set(true, forKey: AppSettingsKey.installMarker)
        defaults.set(true, forKey: AppSettingsKey.legacySecondary1111CleanupCompleted)

        // Helper to write an encrypted payload into a space's Active directory
        func writeEncryptedSample(_ text: String, filename: String, space: VaultSpaceKind) -> URL {
            let activeDir = storage.spaceDirectory(for: space).appendingPathComponent("Active", isDirectory: true)
            try! fm.createDirectory(at: activeDir, withIntermediateDirectories: true)
            let url = activeDir.appendingPathComponent(filename)
            try! crypto.encryptPlaintextData(Data(text.utf8), to: url, space: space)
            return url
        }

        // --- (a) & (b): Single-space deletion ---
        guard case .success = lockService.configureInitialPasscode("1357", kind: .fourDigits, for: .spaceA) else {
            fatalError("Failed to configure Space A")
        }
        _ = writeEncryptedSample("only-primary-photo", filename: "single.jpg", space: .spaceA)
        SpaceDisplaySettings.updateDisplayName("个人相册", for: .spaceA, defaults: defaults)
        defaults.set("nameAscending", forKey: AppSettingsKey.spaceALibrarySortOption)
        defaults.set(true, forKey: AppSettingsKey.biometricUnlockEnabled)
        defaults.set(true, forKey: AppSettingsKey.lockButtonHintShown)

        // Create BackupRecovery and BackupFiles (both should be removed on single-space reset)
        let backupRecoveryDir = appSupport.appendingPathComponent("BackupRecovery", isDirectory: true)
        let backupFilesDir = appSupport.appendingPathComponent("BackupFiles", isDirectory: true)
        try! fm.createDirectory(at: backupRecoveryDir, withIntermediateDirectories: true)
        try! fm.createDirectory(at: backupFilesDir, withIntermediateDirectories: true)
        let exportedVaultFile = backupFilesDir.appendingPathComponent("export.vault")
        try! Data("backup-bytes".utf8).write(to: exportedVaultFile)
        try! Data("temp-recovery".utf8).write(to: backupRecoveryDir.appendingPathComponent("part.tmp"))

        let singleAlbum = WidgetFacadePublicAlbum(id: UUID(), title: "日常")
        WidgetFacadeStore.setProUnlocked(true, defaults: sharedDefaults, reloadTimelines: false)
        precondition(QuickEntrySettingsStore.saveFacadeAlbum(singleAlbum, for: .spaceA, defaults: defaults, sharedDefaults: sharedDefaults, reloadTimelines: false))
        _ = try! WidgetFacadeStore.ensureAlbumDirectoryURL(for: singleAlbum.id, containerURL: widgetContainer)
        QuickEntrySettingsStore.setControlCenterTargetSpace(.spaceA, defaults: defaults)

        // (a) Wrong passcode must reject deletion without touching anything
        let wrongResult = lockService.deleteSpace(.spaceA, verifyingPasscode: "9999", sharedDefaults: sharedDefaults, widgetContainerURL: widgetContainer, reloadWidgetTimelines: false)
        if case .failure = wrongResult {} else { fatalError("Wrong passcode must fail") }
        precondition(lockService.isPasscodeConfigured(for: .spaceA), "Wrong passcode must not delete key")
        precondition(fm.fileExists(atPath: storage.spaceDirectory(for: .spaceA).path(percentEncoded: false)), "Wrong passcode must not delete directory")
        precondition(QuickEntrySettingsStore.facadeAlbums(for: .spaceA, defaults: defaults, sharedDefaults: sharedDefaults).count == 1, "Wrong passcode must not delete widget albums")

        // (b) Single-space deletion succeeds and resets to onboarding cleanly
        let singleDeleteResult = lockService.deleteSpace(.spaceA, verifyingPasscode: "1357", sharedDefaults: sharedDefaults, widgetContainerURL: widgetContainer, reloadWidgetTimelines: false)
        precondition(singleDeleteResult == .resetToOnboarding, "Single-space deletion must return .resetToOnboarding")
        precondition(!lockService.isPasscodeConfigured(for: .spaceA), "Space A key must be removed (shouldRunPrimaryOnboarding == true)")
        precondition(!fm.fileExists(atPath: storage.spaceDirectory(for: .spaceA).path(percentEncoded: false)), "Space_A directory must be removed")
        precondition(!fm.fileExists(atPath: backupRecoveryDir.path(percentEncoded: false)), "BackupRecovery directory must be removed")
        precondition(!fm.fileExists(atPath: backupFilesDir.path(percentEncoded: false)), "BackupFiles directory must be removed on single-space reset")
        precondition(WidgetFacadeStore.isProUnlocked(defaults: sharedDefaults), "Single-space deletion must preserve Pro unlock status")
        precondition(WidgetFacadeStore.loadPublicAlbums(defaults: sharedDefaults).isEmpty, "Single-space deletion must clear public widget albums")
        precondition(QuickEntrySettingsStore.loadAlbumSpaces(defaults: defaults).isEmpty, "Single-space deletion must clear album space mappings")
        precondition(QuickEntrySettingsStore.controlCenterTargetSpace(defaults: defaults) == .followDefault, "Control center target must reset to followDefault")
        precondition(SharedImportStore.shared.lastDeletion?.space == .spaceA && SharedImportStore.shared.lastDeletion?.hasSurvivingSpace == false)
        precondition(defaults.bool(forKey: AppSettingsKey.installMarker) && defaults.bool(forKey: AppSettingsKey.legacySecondary1111CleanupCompleted))
        precondition(defaults.object(forKey: AppSettingsKey.spaceADisplayName) == nil && defaults.object(forKey: AppSettingsKey.lockButtonHintShown) == nil)
        lockService.reconcilePersistentSecurityState()
        precondition(!lockService.isPasscodeConfigured(for: .spaceA) && defaults.bool(forKey: AppSettingsKey.installMarker), "reconcilePersistentSecurityState must remain clean after single-space reset")

        // --- (c): Dual-space delete Space B ---
        try! fm.createDirectory(at: backupFilesDir, withIntermediateDirectories: true)
        try! Data("dual-space-backup".utf8).write(to: exportedVaultFile)
        guard case .success = lockService.configureInitialPasscode("1122", kind: .fourDigits, for: .spaceA),
              case .success = lockService.configureInitialPasscode("3344", kind: .fourDigits, for: .spaceB) else {
            fatalError("Failed to configure dual spaces for case (c)")
        }
        let fileAInCaseC = writeEncryptedSample("secret-A", filename: "a.bin", space: .spaceA)
        _ = writeEncryptedSample("secret-B", filename: "b.bin", space: .spaceB)
        SpaceDisplaySettings.updateDisplayName("主库", for: .spaceA, defaults: defaults)
        SpaceDisplaySettings.updateDisplayName("副库", for: .spaceB, defaults: defaults)
        BiometricUnlockSettings(mode: .scheduled, manualSpace: .spaceB, scheduledPrimarySpace: .spaceB, scheduleStartMinutes: 60, scheduleEndMinutes: 120).save(to: defaults)
        let albumAC = WidgetFacadePublicAlbum(id: UUID(), title: "A相册")
        let albumBC = WidgetFacadePublicAlbum(id: UUID(), title: "B相册")
        precondition(QuickEntrySettingsStore.saveFacadeAlbum(albumAC, for: .spaceA, defaults: defaults, sharedDefaults: sharedDefaults, reloadTimelines: false))
        precondition(QuickEntrySettingsStore.saveFacadeAlbum(albumBC, for: .spaceB, defaults: defaults, sharedDefaults: sharedDefaults, reloadTimelines: false))
        QuickEntrySettingsStore.setControlCenterTargetSpace(.spaceB, defaults: defaults)

        let deleteBResult = lockService.deleteSpace(.spaceB, verifyingPasscode: "3344", sharedDefaults: sharedDefaults, widgetContainerURL: widgetContainer, reloadWidgetTimelines: false)
        precondition(deleteBResult == .deletedRemainingSpace)
        precondition(!lockService.isPasscodeConfigured(for: .spaceB) && lockService.isPasscodeConfigured(for: .spaceA))
        precondition(!fm.fileExists(atPath: storage.spaceDirectory(for: .spaceB).path(percentEncoded: false)))
        precondition(fm.fileExists(atPath: fileAInCaseC.path(percentEncoded: false)))
        precondition(fm.fileExists(atPath: exportedVaultFile.path(percentEncoded: false)), "Dual-space deletion must preserve BackupFiles")
        precondition(BiometricUnlockSettings.load(from: defaults).mode == .manual && BiometricUnlockSettings.load(from: defaults).manualSpace == .spaceA)
        precondition(QuickEntrySettingsStore.controlCenterTargetSpace(defaults: defaults) == .followDefault)
        precondition(QuickEntrySettingsStore.facadeAlbums(for: .spaceA, defaults: defaults, sharedDefaults: sharedDefaults).map(\.id) == [albumAC.id])
        precondition(QuickEntrySettingsStore.facadeAlbums(for: .spaceB, defaults: defaults, sharedDefaults: sharedDefaults).isEmpty)
        precondition(SharedImportStore.shared.lastDeletion?.space == .spaceB && SharedImportStore.shared.lastDeletion?.hasSurvivingSpace == true)
        lockService.reconcilePersistentSecurityState()
        guard case .success(.spaceA) = lockService.validate(passcode: "1122") else {
            fatalError("Space A must still unlock after deleting Space B")
        }
        let decryptedA = try! crypto.decryptedData(forEncryptedFileAt: fileAInCaseC, space: .spaceA)
        precondition(String(decoding: decryptedA, as: UTF8.self) == "secret-A")

        // --- (d): Dual-space delete Space A -> promote Space B to Space A ---
        guard case .success = lockService.configureInitialPasscode("5566", kind: .fourDigits, for: .spaceB) else {
            fatalError("Failed to re-configure Space B for case (d)")
        }
        _ = writeEncryptedSample("promoted-secret-from-B", filename: "promoted.bin", space: .spaceB)
        SpaceDisplaySettings.updateDisplayName("工作空间", for: .spaceB, defaults: defaults)
        defaults.set("oldestFirst", forKey: AppSettingsKey.spaceBLibrarySortOption)
        BiometricUnlockSettings(mode: .scheduled, manualSpace: .spaceB, scheduledPrimarySpace: .spaceB, scheduleStartMinutes: 100, scheduleEndMinutes: 200).save(to: defaults)
        let albumBD = WidgetFacadePublicAlbum(id: UUID(), title: "工作封面")
        precondition(QuickEntrySettingsStore.saveFacadeAlbum(albumBD, for: .spaceB, defaults: defaults, sharedDefaults: sharedDefaults, reloadTimelines: false))
        QuickEntrySettingsStore.setControlCenterTargetSpace(.spaceB, defaults: defaults)

        let deleteAResult = lockService.deleteSpace(.spaceA, verifyingPasscode: "1122", sharedDefaults: sharedDefaults, widgetContainerURL: widgetContainer, reloadWidgetTimelines: false)
        precondition(deleteAResult == .deletedRemainingSpace)
        precondition(lockService.isPasscodeConfigured(for: .spaceA) && !lockService.isPasscodeConfigured(for: .spaceB))
        precondition(InMemoryKeychain.shared.exists(service: vaultService, account: promotedSaltAccount), "Promoted primary salt marker must exist before first unlock")
        precondition(!fm.fileExists(atPath: storage.spaceDirectory(for: .spaceB).path(percentEncoded: false)), "Space_B directory must have been moved to Space_A")
        let promotedFileURL = storage.spaceDirectory(for: .spaceA).appendingPathComponent("Active/promoted.bin")
        precondition(fm.fileExists(atPath: promotedFileURL.path(percentEncoded: false)), "Space_B files must now live in Space_A")

        // Reconcile BEFORE first unlock must pass cleanly
        lockService.reconcilePersistentSecurityState()
        precondition(lockService.isPasscodeConfigured(for: .spaceA) && !lockService.isPasscodeConfigured(for: .spaceB))

        // Verify metadata & widget ownership migration
        precondition(SpaceDisplaySettings.displayName(for: .spaceA, defaults: defaults) == "工作空间", "Custom Space B name must migrate to Space A")
        precondition(defaults.string(forKey: AppSettingsKey.spaceALibrarySortOption) == "oldestFirst", "Space B sort option must migrate to Space A")
        precondition(defaults.object(forKey: AppSettingsKey.spaceBLibrarySortOption) == nil)
        precondition(BiometricUnlockSettings.load(from: defaults).mode == .manual && BiometricUnlockSettings.load(from: defaults).manualSpace == .spaceA)
        precondition(QuickEntrySettingsStore.controlCenterTargetSpace(defaults: defaults) == .spaceA, "Control center Space B target must migrate to Space A")
        precondition(QuickEntrySettingsStore.facadeAlbums(for: .spaceA, defaults: defaults, sharedDefaults: sharedDefaults).map(\.id) == [albumBD.id], "Space B widget album must keep UUID and rebind to Space A")
        precondition(QuickEntrySettingsStore.facadeAlbums(for: .spaceB, defaults: defaults, sharedDefaults: sharedDefaults).isEmpty)
        precondition(SharedImportStore.shared.lastDeletion?.space == .spaceA && SharedImportStore.shared.lastDeletion?.hasSurvivingSpace == true)

        // Old Space A passcode must fail; original Space B passcode must verify & unlock .spaceA
        if case .failure = lockService.verify(passcode: "1122", for: .spaceA) {} else { fatalError("Old Space A passcode must fail") }
        if case .success(.spaceA) = lockService.verify(passcode: "5566", for: .spaceA) {} else { fatalError("Original Space B passcode must verify promoted Space A") }
        guard case .success(.spaceA) = lockService.validate(passcode: "5566") else {
            fatalError("Original Space B passcode must unlock promoted Space A")
        }
        precondition(!InMemoryKeychain.shared.exists(service: vaultService, account: promotedSaltAccount), "First unlock must re-wrap under Space A salt and remove marker")

        // Decrypt original Space B encrypted file under promoted Space A key (zero re-encryption!)
        let decryptedPromoted = try! crypto.decryptedData(forEncryptedFileAt: promotedFileURL, space: .spaceA)
        precondition(String(decoding: decryptedPromoted, as: UTF8.self) == "promoted-secret-from-B", "Promoted DEK must decrypt original Space B files directly")

        // Reconcile AFTER first unlock and verify subsequent unlock & passcode change
        lockService.reconcilePersistentSecurityState()
        crypto.lock()
        guard case .success(.spaceA) = lockService.validate(passcode: "5566") else {
            fatalError("Promoted Space A must unlock after salt migration")
        }
        guard case .success = lockService.changePasscode(for: .spaceA, currentPasscode: "5566", newPasscode: "7788", kind: .fourDigits) else {
            fatalError("Changing passcode on promoted Space A must succeed")
        }
        crypto.lock()
        guard case .success(.spaceA) = lockService.validate(passcode: "7788") else {
            fatalError("New passcode must unlock promoted Space A")
        }

        // Also check promoting Space B with NO custom name resets Space A back to default display name
        guard case .success = lockService.configureInitialPasscode("9090", kind: .fourDigits, for: .spaceB) else {
            fatalError("Failed to configure default-named Space B")
        }
        SpaceDisplaySettings.updateDisplayName("自定义旧主空间", for: .spaceA, defaults: defaults)
        defaults.removeObject(forKey: AppSettingsKey.spaceBDisplayName)
        precondition(lockService.deleteSpace(.spaceA, verifyingPasscode: "7788", sharedDefaults: sharedDefaults, widgetContainerURL: widgetContainer, reloadWidgetTimelines: false) == .deletedRemainingSpace)
        precondition(defaults.object(forKey: AppSettingsKey.spaceADisplayName) == nil, "Default-named Space B promoted to Space A must clear old Space A custom name")
        precondition(SpaceDisplaySettings.displayName(for: .spaceA, defaults: defaults) == SpaceDisplaySettings.defaultName(for: .spaceA))

        // --- (e): Fresh install / reinstall (!hasInstallMarker) must clear leftover Keychain membership cache,
        //           App Group Pro flag, and SharedImportStore tier ---
        let membershipAddStatus = SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: CachedMembershipStore.defaultService,
            kSecAttrAccount as String: CachedMembershipStore.defaultAccount,
            kSecValueData as String: Data("cached-pro".utf8)
        ] as CFDictionary, nil)
        precondition(membershipAddStatus == errSecSuccess)
        WidgetFacadeStore.setProUnlocked(true, defaults: sharedDefaults, reloadTimelines: false)
        SharedImportStore.shared.appState.currentTierRawValue = 1

        // Single-space deletion (with installMarker == true) must preserve CachedMembershipStore.
        precondition(lockService.deleteSpace(.spaceA, verifyingPasscode: "9090", sharedDefaults: sharedDefaults, widgetContainerURL: widgetContainer, reloadWidgetTimelines: false) == .resetToOnboarding)
        precondition(
            InMemoryKeychain.shared.exists(service: CachedMembershipStore.defaultService, account: CachedMembershipStore.defaultAccount),
            "Single-space deletion must preserve CachedMembershipStore"
        )

        // Fresh install (!hasInstallMarker) must clear CachedMembershipStore, widget Pro flag, and shared import tier.
        let freshInstallDefaults = UserDefaults(suiteName: "privygallery.test.freshinstall.\(UUID().uuidString)")!
        let freshLockService = AppLockService(cryptoService: crypto, defaults: freshInstallDefaults, applicationSupportDirectory: appSupport)
        freshLockService.reconcilePersistentSecurityState(sharedDefaults: sharedDefaults)
        precondition(
            !InMemoryKeychain.shared.exists(service: CachedMembershipStore.defaultService, account: CachedMembershipStore.defaultAccount),
            "reconcilePersistentSecurityState on fresh install (!hasInstallMarker) must clear CachedMembershipStore"
        )
        precondition(!WidgetFacadeStore.isProUnlocked(defaults: sharedDefaults), "Fresh install reconcile must reset widget Pro unlock flag")
        precondition(SharedImportStore.shared.appState.currentTierRawValue == 0, "Fresh install reconcile must reset SharedImportStore tier to 0")
        precondition(freshInstallDefaults.bool(forKey: AppSettingsKey.installMarker), "Fresh install reconcile must set installMarker")

        print("Space deletion, single-space reset, and zero-reencryption promotion regressions passed")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='privygallery-space-deletion-') as folder:
    folder = Path(folder)
    temp_home = folder / 'home'
    (temp_home / 'Documents').mkdir(parents=True)
    (temp_home / 'Library' / 'Application Support').mkdir(parents=True)
    (folder / 'Fixtures.swift').write_text(space_deletion_fixtures)
    (folder / 'Checks.swift').write_text(space_deletion_checks)
    subprocess.run(['swiftc', '-parse-as-library', '-module-cache-path', str(folder / 'module-cache'),
                    str(folder / 'Fixtures.swift'),
                    str(ROOT / 'SecurityFolder/Core/Services/VaultCryptoService.swift'),
                    str(ROOT / 'SecurityFolder/Core/Services/AppLockService.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/AppPasscodeKind.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/VaultSpaceKind.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/AppSettingsKey.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/BiometricUnlockSettings.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/SpaceDisplaySettings.swift'),
                    str(ROOT / 'SecurityFolder/Core/Models/QuickEntrySettings.swift'),
                    str(ROOT / 'Widgets/QuickEntryShared.swift'),
                    str(folder / 'Checks.swift'), '-o', str(folder / 'space_deletion_checks')], check=True)
    env = dict(os.environ, PRIVY_TEST_HOME=str(temp_home))
    subprocess.run([str(folder / 'space_deletion_checks')], check=True, env=env)

widget_render_checks = r'''
import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WidgetKit

func writeTestJPEG(to url: URL, width: Int, height: Int) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    )!
    // Bottom half blue, top half red in CoreGraphics bottom-left coordinates.
    ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height - height / 2))
    let cgImage = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    precondition(CGImageDestinationFinalize(dest), "Failed to write widget test JPEG")
}

func sampleRGB(in cgImage: CGImage, x: Int, yFromTop: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
    var pixel = [UInt8](repeating: 0, count: 4)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: cs,
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    // Draw the full image shifted so (x, yFromTop) lands at pixel (0, 0).
    let drawY = -(cgImage.height - 1 - yFromTop)
    ctx.draw(cgImage, in: CGRect(x: -x, y: drawY, width: cgImage.width, height: cgImage.height))
    return (pixel[0], pixel[1], pixel[2])
}

@main
struct WidgetRenderChecks {
    static func main() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("privy-widget-render-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let jpegURL = tmpDir.appendingPathComponent("disp_960.jpg")
        writeTestJPEG(to: jpegURL, width: 960, height: 960)

        precondition(
            WidgetBorderStyle.allCases == [.none, .thinWhite, .thinDark, .woodFrame],
            "WidgetBorderStyle must expose all 4 styles in expected order"
        )
        precondition(
            WidgetFrameOption.followAlbum.resolved(fallback: .woodFrame) == .woodFrame,
            "WidgetFrameOption.followAlbum must follow album borderStyle"
        )
        precondition(
            WidgetFrameOption.thinDark.resolved(fallback: .woodFrame) == .thinDark,
            "Explicit WidgetFrameOption must override album borderStyle"
        )
        let decodedLegacyPolaroid = try! JSONDecoder().decode(WidgetBorderStyle.self, from: Data(#""polaroid""#.utf8))
        precondition(
            decodedLegacyPolaroid == .thinWhite,
            "Legacy polaroid rawValue must decode safely to .thinWhite"
        )

        let sampleDisplay = CGSize(width: 155, height: 155)
        let expectedPhotoSizes: [(WidgetBorderStyle, CGSize)] = [
            (.none, CGSize(width: 155, height: 155)),
            (.thinWhite, CGSize(width: 135, height: 135)),
            (.thinDark, CGSize(width: 135, height: 135)),
            (.woodFrame, CGSize(width: 133, height: 133)),
        ]
        for (style, expected) in expectedPhotoSizes {
            let actual = StealthAlbumTimelineProvider.photoPointSize(
                for: .systemSmall,
                displaySize: sampleDisplay,
                borderStyle: style
            )
            precondition(
                actual == expected,
                "Unexpected photoPointSize for \(style): got \(actual), expected \(expected)"
            )
        }

        let cases: [(WidgetFamily, CGSize)] = [
            (.systemSmall, CGSize(width: 155, height: 155)),
            (.systemMedium, CGSize(width: 329, height: 155)),
            (.systemLarge, CGSize(width: 329, height: 345)),
            (.systemExtraLarge, CGSize(width: 690, height: 345)),
        ]

        for (family, displaySize) in cases {
            for borderStyle in WidgetBorderStyle.allCases {
                let ptSize = StealthAlbumTimelineProvider.photoPointSize(
                    for: family,
                    displaySize: displaySize,
                    borderStyle: borderStyle
                )
                guard let image = StealthAlbumTimelineProvider.renderDisplayImage(
                    from: jpegURL,
                    photoPointSize: ptSize
                ), let cg = image.cgImage else {
                    fatalError("Failed to render \(family) / \(borderStyle)")
                }

                let expectedScale = StealthAlbumTimelineProvider.effectiveScale(for: ptSize)
                let expectedPxW = max(1, Int(round(ptSize.width * expectedScale)))
                let expectedPxH = max(1, Int(round(ptSize.height * expectedScale)))

                precondition(cg.width == expectedPxW && cg.height == expectedPxH,
                             "Pixel mismatch for \(family)/\(borderStyle): got \(cg.width)x\(cg.height), expected \(expectedPxW)x\(expectedPxH)")
                precondition(abs(image.size.width - ptSize.width) <= 1.0 && abs(image.size.height - ptSize.height) <= 1.0,
                             "Point size mismatch for \(family)/\(borderStyle): got \(image.size), expected \(ptSize)")
                precondition(max(cg.width, cg.height) <= 1100,
                             "Exceeded maxPixelEdge for \(family)/\(borderStyle): \(cg.width)x\(cg.height)")
                if family == .systemSmall {
                    precondition(cg.width <= 320 && cg.height <= 320,
                                 ".systemSmall pixel size must be <= 320, got \(cg.width)x\(cg.height)")
                }
                precondition(cg.alphaInfo == .noneSkipFirst || cg.alphaInfo == .noneSkipLast || cg.alphaInfo == .none,
                             "Rendered widget image must be opaque")

                // Verify orientation is upright (top quarter red, bottom quarter blue).
                let topRGB = sampleRGB(in: cg, x: cg.width / 2, yFromTop: max(1, cg.height / 4))
                let bottomRGB = sampleRGB(in: cg, x: cg.width / 2, yFromTop: min(cg.height - 2, (cg.height * 3) / 4))
                precondition(topRGB.r > 200 && topRGB.b < 60, "Top pixel should stay red (upright), got \(topRGB)")
                precondition(bottomRGB.b > 200 && bottomRGB.r < 60, "Bottom pixel should stay blue (upright), got \(bottomRGB)")
            }
        }

        for family in [WidgetFamily.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge] {
            let ptSize = StealthAlbumTimelineProvider.photoPointSize(
                for: family,
                displaySize: .zero,
                borderStyle: .none
            )
            let image = StealthAlbumTimelineProvider.renderDisplayImage(from: jpegURL, photoPointSize: ptSize)!
            let cg = image.cgImage!
            precondition(max(cg.width, cg.height) <= 1100)
            if family == .systemSmall {
                precondition(cg.width == 316 && cg.height == 316, "Expected 316x316 fallback for systemSmall, got \(cg.width)x\(cg.height)")
            }
        }

        print("Widget CoreGraphics pre-crop and downsampling regressions passed")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='privygallery-widget-render-') as folder:
    folder = Path(folder)
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    ios_support_fw = str(Path(sdk) / 'System/iOSSupport/System/Library/Frameworks')
    ios_support_lib = str(Path(sdk) / 'System/iOSSupport/usr/lib')
    arch = platform.machine() or 'arm64'
    (folder / 'WidgetRenderChecks.swift').write_text(widget_render_checks)
    subprocess.run([
        'xcrun', 'swiftc',
        '-parse-as-library',
        '-target', f'{arch}-apple-ios18.0-macabi',
        '-sdk', sdk,
        '-F', ios_support_fw,
        '-L', ios_support_lib,
        '-Xlinker', '-rpath', '-Xlinker', '/System/iOSSupport/System/Library/Frameworks',
        '-module-cache-path', str(folder / 'module-cache'),
        str(ROOT / 'Widgets/QuickEntryShared.swift'),
        str(ROOT / 'Widgets/StealthAlbumWidget.swift'),
        str(folder / 'WidgetRenderChecks.swift'),
        '-o', str(folder / 'widget_render_checks'),
    ], check=True)
    subprocess.run([str(folder / 'widget_render_checks')], check=True)

membership_cache_fixtures = r'''
import Foundation
import Security

final class MembershipTestKeychain {
    static let shared = MembershipTestKeychain()
    private let lock = NSLock()
    private var store: [String: (data: Data, accessible: String?)] = [:]

    private func compositeKey(service: String, account: String) -> String {
        "\(service)::\(account)"
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        store.removeAll()
    }

    func add(_ query: CFDictionary) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String,
              let value = dict[kSecValueData as String] as? Data else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        let key = compositeKey(service: service, account: account)
        if store[key] != nil { return errSecDuplicateItem }
        store[key] = (value, dict[kSecAttrAccessible as String] as? String)
        return errSecSuccess
    }

    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String,
              let updates = attributes as? [String: Any],
              let value = updates[kSecValueData as String] as? Data else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        let key = compositeKey(service: service, account: account)
        guard let existing = store[key] else { return errSecItemNotFound }
        let accessible = (updates[kSecAttrAccessible as String] as? String) ?? existing.accessible
        store[key] = (value, accessible)
        return errSecSuccess
    }

    func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        let key = compositeKey(service: service, account: account)
        guard let entry = store[key] else { return errSecItemNotFound }
        if (dict[kSecReturnData as String] as? Bool) == true {
            result?.pointee = entry.data as CFData
        }
        return errSecSuccess
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String else {
            return errSecParam
        }
        lock.lock()
        defer { lock.unlock() }
        if let account = dict[kSecAttrAccount as String] as? String {
            let key = compositeKey(service: service, account: account)
            return store.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
        }
        let prefix = "\(service)::"
        let matchingKeys = store.keys.filter { $0.hasPrefix(prefix) }
        matchingKeys.forEach { store.removeValue(forKey: $0) }
        return matchingKeys.isEmpty ? errSecItemNotFound : errSecSuccess
    }

    func accessible(service: String, account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return store[compositeKey(service: service, account: account)]?.accessible
    }

    func exists(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return store[compositeKey(service: service, account: account)] != nil
    }
}

func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    MembershipTestKeychain.shared.add(attributes)
}
func SecItemUpdate(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus {
    MembershipTestKeychain.shared.update(query, attributesToUpdate)
}
func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    MembershipTestKeychain.shared.copyMatching(query, result)
}
@discardableResult
func SecItemDelete(_ query: CFDictionary) -> OSStatus {
    MembershipTestKeychain.shared.delete(query)
}

struct SharedImportAppState {
    var currentTierRawValue: Int = 0
}

@MainActor final class SharedImportStore {
    static let shared = SharedImportStore()
    var appState = SharedImportAppState()
}

nonisolated enum WidgetFacadeStore {
    private static let lock = NSLock()
    private static var _isProUnlocked = false
    private static var _updateCount = 0

    static var isProUnlockedForTesting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isProUnlocked
    }

    static var updateCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return _updateCount
    }

    static func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        _isProUnlocked = false
        _updateCount = 0
    }

    static func setProUnlocked(_ unlocked: Bool, reloadTimelines: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        _isProUnlocked = unlocked
        _updateCount += 1
    }
}
'''

membership_cache_checks = r'''
import Foundation
import Security

@main
struct MembershipCacheChecks {
    @MainActor
    static func main() async {
        MembershipTestKeychain.shared.reset()
        WidgetFacadeStore.resetForTesting()
        SharedImportStore.shared.appState = SharedImportAppState(currentTierRawValue: 0)

        let store = CachedMembershipStore.shared
        let defaults = UserDefaults(suiteName: "privygallery.test.membership.\(UUID().uuidString)")!
        let baseDate = Date(timeIntervalSince1970: 1_770_000_000)
        let proProductID = MembershipProductKind.fullMember.rawValue

        // 1. Free user with no cache stays .free on cold start, revokes stale Pro defaults immediately, and stays .free on empty refresh.
        defaults.set(true, forKey: AppSettingsKey.advancedDataProtectionEnabled)
        let freeManager = SubscriptionManager(cacheStore: store, defaults: defaults)
        precondition(freeManager.purchasedTier == .free && freeManager.currentTier == .free, "Fresh user without cache must start as .free")
        precondition(!WidgetFacadeStore.isProUnlockedForTesting && SharedImportStore.shared.appState.currentTierRawValue == 0)
        for _ in 0..<100 where defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled) {
            await Task.yield()
        }
        precondition(!defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled), "SubscriptionManager.init starting as .free must immediately revoke stale advancedDataProtectionEnabled")

        defaults.set(true, forKey: AppSettingsKey.advancedDataProtectionEnabled)
        let freeRefresh = await freeManager.applyRefreshEvaluation(
            currentEntitlements: [],
            latestTransactionForCachedProduct: nil,
            now: baseDate
        )
        precondition(freeRefresh.resolvedTier == .free && freeRefresh.cacheAction == .keepExisting && freeRefresh.shouldRevokeProFeatures)
        precondition(freeManager.purchasedTier == .free && store.load() == nil)
        precondition(!defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled), "Free user must still have Pro-only features revoked")

        // 2. First verified purchase writes Keychain cache immediately and upgrades to .fullMember.
        let activeTx = VerifiedEntitlementSnapshot(
            productID: proProductID,
            originalTransactionID: 2000000123456789,
            revocationDate: nil,
            expirationDate: nil
        )
        let purchaseEval = await freeManager.applyVerifiedTransaction(activeTx, now: baseDate)
        precondition(purchaseEval?.resolvedTier == .fullMember && purchaseEval?.shouldRevokeProFeatures == false)
        precondition(freeManager.purchasedTier == .fullMember && freeManager.currentTier == .fullMember)
        precondition(WidgetFacadeStore.isProUnlockedForTesting && SharedImportStore.shared.appState.currentTierRawValue == MembershipTier.fullMember.rawValue)

        let cachedRecord = store.load()
        precondition(cachedRecord == CachedMembershipRecord(
            tierRawValue: MembershipTier.fullMember.rawValue,
            productID: proProductID,
            originalTransactionID: 2000000123456789,
            verifiedAt: baseDate,
            environment: .production
        ), "Verified purchase must persist exact CachedMembershipRecord with environment")
        precondition(
            MembershipTestKeychain.shared.exists(
                service: "com.cinmouice.MediaVault.membership",
                account: "verifiedProPurchase.v1"
            ),
            "Membership cache must use dedicated Keychain service and account"
        )
        precondition(
            MembershipTestKeychain.shared.accessible(
                service: "com.cinmouice.MediaVault.membership",
                account: "verifiedProPurchase.v1"
            ) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String),
            "Membership cache must use AfterFirstUnlockThisDeviceOnly accessibility"
        )

        // Verify wiping vault Keychain service does not delete membership cache.
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.cinmouice.SecurityFolder.vault"
        ] as CFDictionary)
        precondition(store.load() == cachedRecord, "Vault Keychain wipe must not remove cached membership")

        // 3. Cold start restores .fullMember immediately with zero flicker before StoreKit refresh.
        WidgetFacadeStore.resetForTesting()
        SharedImportStore.shared.appState = SharedImportAppState(currentTierRawValue: 0)
        let relaunchedManager = SubscriptionManager(cacheStore: store, defaults: defaults)
        precondition(relaunchedManager.purchasedTier == .fullMember && relaunchedManager.currentTier == .fullMember, "Cold start must restore .fullMember directly from Keychain cache")
        precondition(WidgetFacadeStore.isProUnlockedForTesting, "Cold start must sync widget Pro unlock state immediately")
        precondition(SharedImportStore.shared.appState.currentTierRawValue == MembershipTier.fullMember.rawValue, "Cold start must sync shared import tier immediately")

        // 4. Simulated App Store account switch (empty currentEntitlements + nil latest transaction) keeps .fullMember & Pro settings.
        defaults.set(true, forKey: AppSettingsKey.advancedDataProtectionEnabled)
        let accountSwitchEval = await relaunchedManager.applyRefreshEvaluation(
            currentEntitlements: [],
            latestTransactionForCachedProduct: nil,
            now: baseDate.addingTimeInterval(3600)
        )
        precondition(accountSwitchEval == EntitlementEvaluation(
            resolvedTier: .fullMember,
            cacheAction: .keepExisting,
            shouldRevokeProFeatures: false
        ), "Switching App Store account must preserve cached .fullMember")
        precondition(relaunchedManager.purchasedTier == .fullMember && store.load() == cachedRecord)
        precondition(WidgetFacadeStore.isProUnlockedForTesting && SharedImportStore.shared.appState.currentTierRawValue == MembershipTier.fullMember.rawValue)
        precondition(defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled), "Account switch must not revoke Pro-only features")

        // Also stays .fullMember if latest transaction exists and is not revoked.
        let unrevokedLatestEval = await relaunchedManager.applyRefreshEvaluation(
            currentEntitlements: [],
            latestTransactionForCachedProduct: activeTx,
            now: baseDate.addingTimeInterval(7200)
        )
        precondition(unrevokedLatestEval.resolvedTier == .fullMember && !unrevokedLatestEval.shouldRevokeProFeatures)
        precondition(relaunchedManager.purchasedTier == .fullMember && store.load() == cachedRecord)

        // 5. Real refund detected during refresh via Transaction.latest(for:) clears cache and downgrades to .free.
        let revokedTx = VerifiedEntitlementSnapshot(
            productID: proProductID,
            originalTransactionID: 2000000123456789,
            revocationDate: baseDate.addingTimeInterval(10_000),
            expirationDate: nil
        )
        let refundRefreshEval = await relaunchedManager.applyRefreshEvaluation(
            currentEntitlements: [],
            latestTransactionForCachedProduct: revokedTx,
            now: baseDate.addingTimeInterval(10_800)
        )
        precondition(refundRefreshEval == EntitlementEvaluation(
            resolvedTier: .free,
            cacheAction: .clear,
            shouldRevokeProFeatures: true
        ), "Verified revocation in latest transaction must clear cache and downgrade to .free")
        precondition(relaunchedManager.purchasedTier == .free && store.load() == nil)
        precondition(!WidgetFacadeStore.isProUnlockedForTesting && SharedImportStore.shared.appState.currentTierRawValue == MembershipTier.free.rawValue)
        precondition(!defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled), "Real refund must revoke Pro-only features")

        // Next cold start after refund starts as .free.
        let postRefundManager = SubscriptionManager(cacheStore: store, defaults: defaults)
        precondition(postRefundManager.purchasedTier == .free)

        // 6. Real refund delivered via Transaction.updates immediately clears cache and downgrades to .free.
        let regrantDate = baseDate.addingTimeInterval(20_000)
        let regrantEval = await postRefundManager.applyRefreshEvaluation(
            currentEntitlements: [activeTx],
            latestTransactionForCachedProduct: nil,
            now: regrantDate
        )
        precondition(regrantEval.resolvedTier == .fullMember && postRefundManager.purchasedTier == .fullMember && store.load() != nil)
        defaults.set(true, forKey: AppSettingsKey.advancedDataProtectionEnabled)

        let updateRevokeEval = await postRefundManager.applyVerifiedTransaction(revokedTx, now: regrantDate.addingTimeInterval(60))
        precondition(updateRevokeEval == EntitlementEvaluation(
            resolvedTier: .free,
            cacheAction: .clear,
            shouldRevokeProFeatures: true
        ), "Revoked Transaction.updates event must immediately clear cache and downgrade to .free")
        precondition(postRefundManager.purchasedTier == .free && store.load() == nil)
        precondition(!WidgetFacadeStore.isProUnlockedForTesting && SharedImportStore.shared.appState.currentTierRawValue == MembershipTier.free.rawValue)
        precondition(!defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled))

        // 7. Explicit expired latest transaction also clears cache and downgrades to .free.
        _ = await postRefundManager.applyVerifiedTransaction(activeTx, now: regrantDate.addingTimeInterval(120))
        precondition(postRefundManager.purchasedTier == .fullMember)
        let expiredTx = VerifiedEntitlementSnapshot(
            productID: proProductID,
            originalTransactionID: 2000000123456789,
            revocationDate: nil,
            expirationDate: regrantDate.addingTimeInterval(180)
        )
        let expiredEval = await postRefundManager.applyRefreshEvaluation(
            currentEntitlements: [],
            latestTransactionForCachedProduct: expiredTx,
            now: regrantDate.addingTimeInterval(200)
        )
        precondition(expiredEval == EntitlementEvaluation(
            resolvedTier: .free,
            cacheAction: .clear,
            shouldRevokeProFeatures: true
        ), "Explicitly expired latest transaction must clear cache and downgrade to .free")
        precondition(postRefundManager.purchasedTier == .free && store.load() == nil)

        // 8. Corrupt/unknown product cache record must not unlock Pro on cold start and gets cleared on refresh.
        store.save(CachedMembershipRecord(
            tierRawValue: MembershipTier.fullMember.rawValue,
            productID: "com.example.unknown.product",
            originalTransactionID: 999,
            verifiedAt: baseDate,
            environment: .production
        ))
        let corruptManager = SubscriptionManager(cacheStore: store, defaults: defaults)
        precondition(corruptManager.purchasedTier == .free, "Unknown productID in cache must not grant .fullMember")
        let corruptRefresh = await corruptManager.applyRefreshEvaluation(
            currentEntitlements: [],
            latestTransactionForCachedProduct: nil,
            now: baseDate
        )
        precondition(corruptRefresh.resolvedTier == .free && corruptRefresh.cacheAction == .clear && store.load() == nil)

        // 9. Xcode .storekit test records and snapshots must be rejected and cleared when allowXcodeEnvironment == false (Release / TestFlight).
        let xcodeCachedRecord = CachedMembershipRecord(
            tierRawValue: MembershipTier.fullMember.rawValue,
            productID: proProductID,
            originalTransactionID: 777,
            verifiedAt: baseDate,
            environment: .xcode
        )
        let xcodeSnapshot = VerifiedEntitlementSnapshot(
            productID: proProductID,
            originalTransactionID: 777,
            revocationDate: nil,
            expirationDate: nil,
            environment: .xcode
        )
        precondition(!SubscriptionManager.isValidFullMemberCache(xcodeCachedRecord, allowXcodeEnvironment: false), "Release cache check must reject .xcode environment")
        precondition(SubscriptionManager.isValidFullMemberCache(xcodeCachedRecord, allowXcodeEnvironment: true), "Debug cache check may allow .xcode environment")
        let sandboxRecord = CachedMembershipRecord(
            tierRawValue: MembershipTier.fullMember.rawValue,
            productID: proProductID,
            originalTransactionID: 778,
            verifiedAt: baseDate,
            environment: .sandbox
        )
        precondition(SubscriptionManager.isValidFullMemberCache(sandboxRecord, allowXcodeEnvironment: false), "Sandbox environment (TestFlight) must remain valid in Release")

        let releaseXcodeEval = SubscriptionManager.evaluateRefresh(
            currentEntitlements: [xcodeSnapshot],
            cachedRecord: xcodeCachedRecord,
            latestTransactionForCachedProduct: xcodeSnapshot,
            now: baseDate,
            allowXcodeEnvironment: false
        )
        precondition(releaseXcodeEval == EntitlementEvaluation(
            resolvedTier: .free,
            cacheAction: .clear,
            shouldRevokeProFeatures: true
        ), "evaluateRefresh(allowXcodeEnvironment: false) must reject .xcode snapshot and clear .xcode cache")

        // Verify live SubscriptionManager rejects & clears a stored .xcode cache record in non-DEBUG (Release) mode.
        store.save(xcodeCachedRecord)
        defaults.set(true, forKey: AppSettingsKey.advancedDataProtectionEnabled)
        let releaseManager = SubscriptionManager(cacheStore: store, defaults: defaults)
        precondition(releaseManager.purchasedTier == .free, "Release SubscriptionManager must not unlock Pro from .xcode cache")
        let appliedXcodeRefresh = await releaseManager.applyRefreshEvaluation(
            currentEntitlements: [xcodeSnapshot],
            latestTransactionForCachedProduct: nil,
            now: baseDate,
            allowXcodeEnvironment: false
        )
        precondition(appliedXcodeRefresh.resolvedTier == .free && appliedXcodeRefresh.cacheAction == .clear && store.load() == nil)
        precondition(!defaults.bool(forKey: AppSettingsKey.advancedDataProtectionEnabled))

        let ignoredXcodeTxEval = await releaseManager.applyVerifiedTransaction(
            xcodeSnapshot,
            now: baseDate,
            allowXcodeEnvironment: false
        )
        precondition(ignoredXcodeTxEval == nil && releaseManager.purchasedTier == .free && store.load() == nil, "Release mode must ignore .xcode verified transaction events")

        // Legacy Keychain payload lacking `environment` must fail decode and not grant Pro.
        let legacyJSON = Data(#"{"tierRawValue":1,"productID":"com.cinmouice.MediaVault.Pro","originalTransactionID":123,"verifiedAt":1770000000}"#.utf8)
        let legacyAdd = SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: CachedMembershipStore.defaultService,
            kSecAttrAccount as String: CachedMembershipStore.defaultAccount,
            kSecValueData as String: legacyJSON
        ] as CFDictionary, nil)
        precondition(legacyAdd == errSecSuccess)
        precondition(store.load() == nil, "Legacy untagged CachedMembershipRecord must fail decode")
        store.clear()

        print("Membership Keychain cache, account-switch retention, and refund revocation regressions passed")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='privygallery-membership-cache-') as folder:
    folder = Path(folder)
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    ios_support_fw = str(Path(sdk) / 'System/iOSSupport/System/Library/Frameworks')
    ios_support_lib = str(Path(sdk) / 'System/iOSSupport/usr/lib')
    arch = platform.machine() or 'arm64'
    (folder / 'Fixtures.swift').write_text(membership_cache_fixtures)
    (folder / 'Checks.swift').write_text(membership_cache_checks)
    subprocess.run([
        'xcrun', 'swiftc',
        '-parse-as-library',
        '-target', f'{arch}-apple-ios18.0-macabi',
        '-sdk', sdk,
        '-F', ios_support_fw,
        '-L', ios_support_lib,
        '-Xlinker', '-rpath', '-Xlinker', '/System/iOSSupport/System/Library/Frameworks',
        '-module-cache-path', str(folder / 'module-cache'),
        str(folder / 'Fixtures.swift'),
        str(ROOT / 'SecurityFolder/Core/Models/AppSettingsKey.swift'),
        str(ROOT / 'SecurityFolder/Features/Settings/Models/SubscriptionManager.swift'),
        str(folder / 'Checks.swift'),
        '-o', str(folder / 'membership_cache_checks'),
    ], check=True)
    subprocess.run([str(folder / 'membership_cache_checks')], check=True)
