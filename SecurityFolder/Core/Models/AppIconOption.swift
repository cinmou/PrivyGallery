import Foundation
import UIKit

/// 可替换应用图标分类。
enum AppIconCategory: String, CaseIterable, Identifiable, Sendable {
    case classic
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic:
            String(localized: "换色经典")
        case .other:
            String(localized: "会员图标")
        }
    }
}

/// 可选应用图标配置（不含相机伪装专属图标）。
enum AppIconOption: String, CaseIterable, Identifiable, Sendable {
    case gallery = "Gallery"
    case obsidianGold = "ObsidianGold"
    case emeraldVault = "EmeraldVault"
    case berryPink = "BerryPink"
    case tangerinePop = "TangerinePop"
    case sunnyYellow = "SunnyYellow"
    case mintPop = "MintPop"
    case electricBlue = "ElectricBlue"
    case grapePop = "GrapePop"
    case monoInk = "MonoInk"
    case nordicSlate = "NordicSlate"
    case prismLight = "PrismLight"
    case amethystGray = "AmethystGray"
    case titaniumSafe = "TitaniumSafe"
    case obsidianLock = "ObsidianLock"
    case cyberCipher = "CyberCipher"
    case safeGallery = "SafeGallery"

    var id: String { rawValue }

    /// 传给 `UIApplication.shared.setAlternateIconName(_:)` 的图标名；默认图标为 `nil`。
    var alternateIconName: String? {
        switch self {
        case .gallery:
            nil
        case .obsidianGold:
            "ObsidianGold"
        case .emeraldVault:
            "EmeraldVault"
        case .berryPink:
            "BerryPink"
        case .tangerinePop:
            "TangerinePop"
        case .sunnyYellow:
            "SunnyYellow"
        case .mintPop:
            "MintPop"
        case .electricBlue:
            "ElectricBlue"
        case .grapePop:
            "GrapePop"
        case .monoInk:
            "MonoInk"
        case .nordicSlate:
            "NordicSlate"
        case .prismLight:
            "PrismLight"
        case .amethystGray:
            "AmethystGray"
        case .titaniumSafe:
            "TitaniumSafe"
        case .obsidianLock:
            "ObsidianLock"
        case .cyberCipher:
            "CyberCipher"
        case .safeGallery:
            "SafeGallery"
        }
    }

    /// 预览图资源名（对应 `Assets.xcassets/AppIconPreviews/` 下的 imageset）。
    var previewAssetName: String {
        switch self {
        case .gallery:
            "AppIconPreview_Gallery"
        case .obsidianGold:
            "AppIconPreview_ObsidianGold"
        case .emeraldVault:
            "AppIconPreview_EmeraldVault"
        case .berryPink:
            "AppIconPreview_BerryPink"
        case .tangerinePop:
            "AppIconPreview_TangerinePop"
        case .sunnyYellow:
            "AppIconPreview_SunnyYellow"
        case .mintPop:
            "AppIconPreview_MintPop"
        case .electricBlue:
            "AppIconPreview_ElectricBlue"
        case .grapePop:
            "AppIconPreview_GrapePop"
        case .monoInk:
            "AppIconPreview_MonoInk"
        case .nordicSlate:
            "AppIconPreview_NordicSlate"
        case .prismLight:
            "AppIconPreview_PrismLight"
        case .amethystGray:
            "AppIconPreview_AmethystGray"
        case .titaniumSafe:
            "AppIconPreview_TitaniumSafe"
        case .obsidianLock:
            "AppIconPreview_ObsidianLock"
        case .cyberCipher:
            "AppIconPreview_CyberCipher"
        case .safeGallery:
            "AppIconPreview_SafeGallery"
        }
    }

    /// 预览图资源缺失时的 SF Symbol 兜底图标。
    var fallbackSymbolName: String {
        switch self {
        case .gallery, .obsidianGold, .emeraldVault,
             .berryPink, .tangerinePop, .sunnyYellow,
             .mintPop, .electricBlue, .grapePop:
            "photo.on.rectangle.angled"
        case .monoInk:
            "square.circle"
        case .nordicSlate:
            "square.stack"
        case .prismLight:
            "sparkles"
        case .amethystGray:
            "rectangle.split.1x2"
        case .titaniumSafe:
            "lock.square.fill"
        case .obsidianLock:
            "lock.fill"
        case .cyberCipher:
            "dial.medium.fill"
        case .safeGallery:
            "camera.aperture"
        }
    }

    var category: AppIconCategory {
        switch self {
        case .gallery, .obsidianGold, .emeraldVault,
             .berryPink, .tangerinePop, .sunnyYellow,
             .mintPop, .electricBlue, .grapePop:
            .classic
        case .monoInk, .nordicSlate, .prismLight, .amethystGray,
             .titaniumSafe, .obsidianLock, .cyberCipher, .safeGallery:
            .other
        }
    }

    var title: String {
        switch self {
        case .gallery:
            String(localized: "默认")
        case .obsidianGold:
            String(localized: "黑金")
        case .emeraldVault:
            String(localized: "翡翠")
        case .berryPink:
            String(localized: "粉色")
        case .tangerinePop:
            String(localized: "橙色")
        case .sunnyYellow:
            String(localized: "黄色")
        case .mintPop:
            String(localized: "青绿")
        case .electricBlue:
            String(localized: "蓝色")
        case .grapePop:
            String(localized: "紫色")
        case .monoInk:
            String(localized: "极简白")
        case .nordicSlate:
            String(localized: "极简蓝")
        case .prismLight:
            String(localized: "彩色条纹")
        case .amethystGray:
            String(localized: "紫灰条纹")
        case .titaniumSafe:
            String(localized: "转盘")
        case .obsidianLock:
            String(localized: "锁孔")
        case .cyberCipher:
            String(localized: "赛博朋克")
        case .safeGallery:
            String(localized: "橙色镜头")
        }
    }

    var subtitle: String {
        switch self {
        case .gallery:
            String(localized: "深灰蓝")
        case .obsidianGold:
            String(localized: "黑底金色")
        case .emeraldVault:
            String(localized: "深绿银白")
        case .berryPink:
            String(localized: "粉底白框")
        case .tangerinePop:
            String(localized: "橙底白框")
        case .sunnyYellow:
            String(localized: "黄底白框")
        case .mintPop:
            String(localized: "青绿白框")
        case .electricBlue:
            String(localized: "蓝底白框")
        case .grapePop:
            String(localized: "紫底白框")
        case .monoInk:
            String(localized: "白底黑线")
        case .nordicSlate:
            String(localized: "深蓝海浪")
        case .prismLight:
            String(localized: "六色斜纹")
        case .amethystGray:
            String(localized: "黑灰白紫")
        case .titaniumSafe:
            String(localized: "浅灰转盘")
        case .obsidianLock:
            String(localized: "深灰锁孔")
        case .cyberCipher:
            String(localized: "发光密码盘")
        case .safeGallery:
            String(localized: "圆环镜头")
        }
    }

    static func options(in category: AppIconCategory) -> [AppIconOption] {
        allCases.filter { $0.category == category }
    }

    static func from(alternateIconName: String?) -> AppIconOption {
        guard let alternateIconName else { return .gallery }
        return allCases.first { $0.alternateIconName == alternateIconName } ?? .gallery
    }

    static var current: AppIconOption {
        #if targetEnvironment(macCatalyst)
        return .gallery
        #else
        let iconName = UIApplication.shared.alternateIconName
        if iconName == AppSettingsKey.cameraDisguiseIconName {
            let saved = UserDefaults.standard.string(forKey: AppSettingsKey.savedIconBeforeCameraDisguise) ?? ""
            return from(alternateIconName: saved.isEmpty ? nil : saved)
        }
        return from(alternateIconName: iconName)
        #endif
    }
}

/// 协调相机伪装开关与应用图标锁定/恢复。
@MainActor
enum AppIconCoordinator {
    static let cameraDisguisePreviewAssetName = "AppIconPreview_CameraDisguise"

    #if !targetEnvironment(macCatalyst)
    private(set) static var isPresentingSystemIconAlert = false
    private static var isSettingAlternateIcon = false
    private static var systemIconAlertResetTask: Task<Void, Never>?

    static func clearSystemIconAlertFlag() {
        systemIconAlertResetTask?.cancel()
        systemIconAlertResetTask = nil
        isPresentingSystemIconAlert = false
    }

    static func handleSceneDidActivate() {
        guard !isSettingAlternateIcon else { return }
        clearSystemIconAlertFlag()
    }

    static func applyAlternateIconName(_ name: String?) async throws {
        systemIconAlertResetTask?.cancel()
        systemIconAlertResetTask = nil
        isSettingAlternateIcon = true
        isPresentingSystemIconAlert = true
        do {
            try await UIApplication.shared.setAlternateIconName(name)
            isSettingAlternateIcon = false
            systemIconAlertResetTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                isPresentingSystemIconAlert = false
                systemIconAlertResetTask = nil
            }
        } catch {
            isSettingAlternateIcon = false
            clearSystemIconAlertFlag()
            throw error
        }
    }
    #endif

    static var isCameraDisguiseEnabled: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return UserDefaults.standard.bool(forKey: AppSettingsKey.cameraDisguiseEnabled)
        #endif
    }

    static var currentDisplayTitle: String {
        if isCameraDisguiseEnabled {
            return String(localized: "相机")
        }
        return AppIconOption.current.title
    }

    @discardableResult
    static func setCameraDisguiseEnabled(
        _ enabled: Bool,
        defaults: UserDefaults = .standard
    ) async -> Error? {
        #if targetEnvironment(macCatalyst)
        defaults.set(false, forKey: AppSettingsKey.cameraDisguiseEnabled)
        return nil
        #else
        if enabled {
            let currentIconName = UIApplication.shared.alternateIconName
            if currentIconName != AppSettingsKey.cameraDisguiseIconName {
                defaults.set(currentIconName ?? "", forKey: AppSettingsKey.savedIconBeforeCameraDisguise)
            }
            defaults.set(true, forKey: AppSettingsKey.cameraDisguiseEnabled)
            guard UIApplication.shared.supportsAlternateIcons,
                  currentIconName != AppSettingsKey.cameraDisguiseIconName else {
                return nil
            }
            do {
                try await applyAlternateIconName(AppSettingsKey.cameraDisguiseIconName)
                return nil
            } catch {
                return error
            }
        } else {
            defaults.set(false, forKey: AppSettingsKey.cameraDisguiseEnabled)
            let saved = defaults.string(forKey: AppSettingsKey.savedIconBeforeCameraDisguise) ?? ""
            let restored: String? = saved.isEmpty ? nil : AppIconOption.from(alternateIconName: saved).alternateIconName
            guard UIApplication.shared.supportsAlternateIcons,
                  UIApplication.shared.alternateIconName != restored else {
                return nil
            }
            do {
                try await applyAlternateIconName(restored)
                return nil
            } catch {
                return error
            }
        }
        #endif
    }
}
