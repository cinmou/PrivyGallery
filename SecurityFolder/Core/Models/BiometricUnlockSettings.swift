import Foundation

enum BiometricUnlockMode: String, CaseIterable, Identifiable {
    case manual
    case scheduled

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: String(localized: "固定空间")
        case .scheduled: String(localized: "分时段")
        }
    }
}

/// 对应 `Calendar.component(.weekday, from:)` 的数值（1 = 周日 ... 7 = 周六），按周一至周日排列展示。
enum BiometricWeekday: Int, CaseIterable, Codable, Identifiable, Hashable {
    case monday = 2
    case tuesday = 3
    case wednesday = 4
    case thursday = 5
    case friday = 6
    case saturday = 7
    case sunday = 1

    var id: Int { rawValue }

    static let allDays: Set<BiometricWeekday> = Set(allCases)
    static let weekdaysOnly: Set<BiometricWeekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]
    static let weekendsOnly: Set<BiometricWeekday> = [.saturday, .sunday]

    var fullTitle: String {
        switch self {
        case .monday: String(localized: "每周一")
        case .tuesday: String(localized: "每周二")
        case .wednesday: String(localized: "每周三")
        case .thursday: String(localized: "每周四")
        case .friday: String(localized: "每周五")
        case .saturday: String(localized: "每周六")
        case .sunday: String(localized: "每周日")
        }
    }

    var shortTitle: String {
        switch self {
        case .monday: String(localized: "周一")
        case .tuesday: String(localized: "周二")
        case .wednesday: String(localized: "周三")
        case .thursday: String(localized: "周四")
        case .friday: String(localized: "周五")
        case .saturday: String(localized: "周六")
        case .sunday: String(localized: "周日")
        }
    }

    var previousDay: BiometricWeekday {
        let previousRaw = rawValue == 1 ? 7 : rawValue - 1
        return BiometricWeekday(rawValue: previousRaw) ?? .sunday
    }

    static func summary(for weekdays: Set<BiometricWeekday>) -> String {
        if weekdays.isEmpty || weekdays == allDays {
            return String(localized: "每天")
        }
        if weekdays == weekdaysOnly {
            return String(localized: "工作日")
        }
        if weekdays == weekendsOnly {
            return String(localized: "周末")
        }
        let ordered = allCases.filter { weekdays.contains($0) }.map(\.shortTitle)
        return ListFormatter.localizedString(byJoining: ordered)
    }
}

struct BiometricScheduleRule: Codable, Identifiable, Equatable {
    var id: UUID
    var weekdays: Set<BiometricWeekday>
    var startMinutes: Int
    var endMinutes: Int
    /// 普通设备或未开启“区分内外屏”时表示该时段解锁空间；开启“区分内外屏”时表示外屏空间。
    var outerSpace: VaultSpaceKind
    /// Duo 开启“区分内外屏”时表示内屏空间。
    var innerSpace: VaultSpaceKind

    init(
        id: UUID = UUID(),
        weekdays: Set<BiometricWeekday> = BiometricWeekday.allDays,
        startMinutes: Int = 21 * 60,
        endMinutes: Int = 8 * 60,
        outerSpace: VaultSpaceKind = .spaceB,
        innerSpace: VaultSpaceKind? = nil
    ) {
        self.id = id
        self.weekdays = weekdays.isEmpty ? BiometricWeekday.allDays : weekdays
        self.startMinutes = startMinutes
        self.endMinutes = endMinutes
        self.outerSpace = outerSpace
        self.innerSpace = innerSpace ?? outerSpace
    }

    func matches(date: Date, calendar: Calendar = .current) -> Bool {
        if startMinutes == endMinutes {
            return false
        }

        let effectiveWeekdays = weekdays.isEmpty ? BiometricWeekday.allDays : weekdays
        let components = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        let nowMinutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        guard let weekdayRaw = components.weekday,
              let today = BiometricWeekday(rawValue: weekdayRaw) else {
            return false
        }

        if startMinutes < endMinutes {
            return effectiveWeekdays.contains(today)
                && nowMinutes >= startMinutes
                && nowMinutes < endMinutes
        }

        // 跨午夜时段（如 21:00–08:00）：午夜前按当天星期匹配，午夜后按前一天星期匹配。
        if nowMinutes >= startMinutes {
            return effectiveWeekdays.contains(today)
        }
        if nowMinutes < endMinutes {
            return effectiveWeekdays.contains(today.previousDay)
        }
        return false
    }

    func resolvedSpace(isInnerDisplay: Bool, useDisplaySplit: Bool) -> VaultSpaceKind {
        useDisplaySplit && isInnerDisplay ? innerSpace : outerSpace
    }
}

struct BiometricUnlockSettings: Equatable {
    static let maxScheduleRulesCount = 6

    var mode: BiometricUnlockMode
    /// 平时解锁空间；开启“区分内外屏”时表示平时外屏空间。
    var manualSpace: VaultSpaceKind
    /// Duo 开启“区分内外屏”时表示平时内屏空间。
    var manualInnerSpace: VaultSpaceKind
    /// 仅在 Duo 生效，控制是否按内外屏分别指定解锁空间。
    var splitByDisplay: Bool
    var scheduleRules: [BiometricScheduleRule]

    init(
        mode: BiometricUnlockMode,
        manualSpace: VaultSpaceKind,
        manualInnerSpace: VaultSpaceKind? = nil,
        splitByDisplay: Bool = false,
        scheduleRules: [BiometricScheduleRule]
    ) {
        self.mode = mode
        self.manualSpace = manualSpace
        self.manualInnerSpace = manualInnerSpace ?? (manualSpace == .spaceA ? .spaceB : .spaceA)
        self.splitByDisplay = splitByDisplay
        self.scheduleRules = scheduleRules.isEmpty
            ? [BiometricScheduleRule(outerSpace: manualSpace == .spaceA ? .spaceB : .spaceA)]
            : scheduleRules
    }

    /// 兼容旧初始化签名，便于测试和既有调用方平滑过渡。
    init(
        mode: BiometricUnlockMode,
        manualSpace: VaultSpaceKind,
        scheduledPrimarySpace: VaultSpaceKind,
        scheduleStartMinutes: Int,
        scheduleEndMinutes: Int,
        manualInnerSpace: VaultSpaceKind? = nil,
        splitByDisplay: Bool = false
    ) {
        self.init(
            mode: mode,
            manualSpace: manualSpace,
            manualInnerSpace: manualInnerSpace,
            splitByDisplay: splitByDisplay,
            scheduleRules: [
                BiometricScheduleRule(
                    weekdays: BiometricWeekday.allDays,
                    startMinutes: scheduleStartMinutes,
                    endMinutes: scheduleEndMinutes,
                    outerSpace: scheduledPrimarySpace,
                    innerSpace: scheduledPrimarySpace
                )
            ]
        )
    }

    var scheduledPrimarySpace: VaultSpaceKind {
        get { scheduleRules.first?.outerSpace ?? .spaceB }
        set {
            if scheduleRules.isEmpty {
                scheduleRules = [BiometricScheduleRule(outerSpace: newValue)]
            } else {
                scheduleRules[0].outerSpace = newValue
            }
        }
    }

    var scheduleStartMinutes: Int {
        get { scheduleRules.first?.startMinutes ?? 21 * 60 }
        set {
            if scheduleRules.isEmpty {
                scheduleRules = [BiometricScheduleRule(startMinutes: newValue)]
            } else {
                scheduleRules[0].startMinutes = newValue
            }
        }
    }

    var scheduleEndMinutes: Int {
        get { scheduleRules.first?.endMinutes ?? 8 * 60 }
        set {
            if scheduleRules.isEmpty {
                scheduleRules = [BiometricScheduleRule(endMinutes: newValue)]
            } else {
                scheduleRules[0].endMinutes = newValue
            }
        }
    }

    func usesDynamicRouting(supportsDisplaySplit: Bool) -> Bool {
        mode == .scheduled || (supportsDisplaySplit && splitByDisplay)
    }

    func resolvedSpace(
        for date: Date = .now,
        isInnerDisplay: Bool = false,
        supportsDisplaySplit: Bool = false,
        calendar: Calendar = .current
    ) -> VaultSpaceKind {
        let useDisplaySplit = supportsDisplaySplit && splitByDisplay
        if mode == .scheduled {
            for rule in scheduleRules {
                if rule.matches(date: date, calendar: calendar) {
                    return rule.resolvedSpace(isInnerDisplay: isInnerDisplay, useDisplaySplit: useDisplaySplit)
                }
            }
        }
        return useDisplaySplit && isInnerDisplay ? manualInnerSpace : manualSpace
    }
}

extension BiometricUnlockSettings {
    static func load(from defaults: UserDefaults = .standard) -> BiometricUnlockSettings {
        let mode = BiometricUnlockMode(
            rawValue: defaults.string(forKey: AppSettingsKey.biometricUnlockMode) ?? ""
        ) ?? .manual

        let storedManualSpace = VaultSpaceKind(
            rawValue: defaults.string(forKey: AppSettingsKey.biometricDefaultSpace) ?? ""
        ) ?? .spaceA

        let legacyScheduledPrimarySpace = VaultSpaceKind(
            rawValue: defaults.string(forKey: AppSettingsKey.biometricScheduledPrimarySpace) ?? ""
        ) ?? .spaceB

        let hasStoredStart = defaults.object(forKey: AppSettingsKey.biometricScheduleStartMinutes) != nil
        let hasStoredEnd = defaults.object(forKey: AppSettingsKey.biometricScheduleEndMinutes) != nil
        let legacyStart = hasStoredStart ? defaults.integer(forKey: AppSettingsKey.biometricScheduleStartMinutes) : 21 * 60
        let legacyEnd = hasStoredEnd ? defaults.integer(forKey: AppSettingsKey.biometricScheduleEndMinutes) : 8 * 60

        let splitByDisplay = defaults.bool(forKey: AppSettingsKey.biometricSplitByDisplayEnabled)

        if let data = defaults.data(forKey: AppSettingsKey.biometricScheduleRulesData),
           let decodedRules = try? JSONDecoder().decode([BiometricScheduleRule].self, from: data),
           !decodedRules.isEmpty {
            let storedManualInnerSpace = VaultSpaceKind(
                rawValue: defaults.string(forKey: AppSettingsKey.biometricDefaultInnerSpace) ?? ""
            ) ?? (storedManualSpace == .spaceA ? .spaceB : .spaceA)

            return BiometricUnlockSettings(
                mode: mode,
                manualSpace: storedManualSpace,
                manualInnerSpace: storedManualInnerSpace,
                splitByDisplay: splitByDisplay,
                scheduleRules: decodedRules
            )
        }

        // 旧版本分时段模式未存储独立“平时空间”，时段外固定使用另一空间；首次读取时平滑保留该行为。
        let migratedManualSpace: VaultSpaceKind = (mode == .scheduled)
            ? (legacyScheduledPrimarySpace == .spaceA ? .spaceB : .spaceA)
            : storedManualSpace

        let storedManualInnerSpace = VaultSpaceKind(
            rawValue: defaults.string(forKey: AppSettingsKey.biometricDefaultInnerSpace) ?? ""
        ) ?? (migratedManualSpace == .spaceA ? .spaceB : .spaceA)

        let migratedRule = BiometricScheduleRule(
            weekdays: BiometricWeekday.allDays,
            startMinutes: legacyStart,
            endMinutes: legacyEnd,
            outerSpace: legacyScheduledPrimarySpace,
            innerSpace: legacyScheduledPrimarySpace
        )

        return BiometricUnlockSettings(
            mode: mode,
            manualSpace: migratedManualSpace,
            manualInnerSpace: storedManualInnerSpace,
            splitByDisplay: splitByDisplay,
            scheduleRules: [migratedRule]
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: AppSettingsKey.biometricUnlockMode)
        defaults.set(manualSpace.rawValue, forKey: AppSettingsKey.biometricDefaultSpace)
        defaults.set(manualInnerSpace.rawValue, forKey: AppSettingsKey.biometricDefaultInnerSpace)
        defaults.set(splitByDisplay, forKey: AppSettingsKey.biometricSplitByDisplayEnabled)

        let primaryRule = scheduleRules.first ?? BiometricScheduleRule()
        defaults.set(primaryRule.outerSpace.rawValue, forKey: AppSettingsKey.biometricScheduledPrimarySpace)
        defaults.set(primaryRule.startMinutes, forKey: AppSettingsKey.biometricScheduleStartMinutes)
        defaults.set(primaryRule.endMinutes, forKey: AppSettingsKey.biometricScheduleEndMinutes)

        if let encodedRules = try? JSONEncoder().encode(scheduleRules) {
            defaults.set(encodedRules, forKey: AppSettingsKey.biometricScheduleRulesData)
        }
    }
}
