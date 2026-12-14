import SwiftUI
import LocalAuthentication

/// 应用未解锁时的总入口。
/// 这个文件同时承载了两套体验：
/// 1. 主空间尚未初始化时的首次引导（欢迎页 -> 隐私政策 -> 选密码类型 -> 设密码 -> Face ID -> 第二空间 -> 完成）
/// 2. 已初始化后的普通锁定页
struct UnlockView: View {
    @ObservedObject var session: AppSessionViewModel
    @StateObject private var viewModel = UnlockViewModel()
    @StateObject private var onboardingDraft = PasscodeDraftController()
    @State private var hasAcceptedPrivacyPolicy = false
    @State private var hasDeviceHinge = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// Reuses wide onboarding on iPad, Catalyst, and the Duo inner display.
    private var isWideLayout: Bool {
        AdaptiveLayoutMode.resolve(horizontalSizeClass: horizontalSizeClass, hasDeviceHinge: hasDeviceHinge).usesWideLayout
    }

    private var onboardingIconSize: CGFloat { isWideLayout ? 46 : 62 }
    private var onboardingSpacing: CGFloat { isWideLayout ? 12 : 16 }

    @AppStorage(AppSettingsKey.autoSubmitNumericPasscode)
    private var autoSubmitNumericPasscode = AppSettingsKey.defaultAutoSubmitNumericPasscode
    #if !targetEnvironment(macCatalyst)
    @AppStorage(AppSettingsKey.cameraDisguiseEnabled)
    private var cameraDisguiseEnabled = AppSettingsKey.defaultCameraDisguiseEnabled
    #endif

    @State private var navigationDirection: NavigationDirection = .forward
    @State private var unlockInput = ""
    @State private var isSubmittingUnlock = false
    @State private var isRequestingOnboardingBiometrics = false
    @State private var lockoutRemaining: TimeInterval?
    @State private var lockoutRefreshID = UUID()
    @State private var errorShakeCount = 0

    private enum NavigationDirection {
        case forward
        case backward
    }

    var body: some View {
        NavigationStack {
            ZStack {
                stageView
                    .id(viewModel.stage)
                    .transition(stageTransition)
            }
            .modifier(DeviceHingeObserver(hasDeviceHinge: $hasDeviceHinge))
            .animation(.spring(response: 0.36, dampingFraction: 0.9), value: viewModel.stage)
            .onAppear {
                prepareForCurrentSession()
            }
            .onChange(of: session.activeSpace) { _, _ in
                if !session.isUnlocked {
                    prepareForCurrentSession()
                }
            }
            .onChange(of: session.shouldRunPrimaryOnboarding) { _, _ in
                // 设置完主空间密码后 shouldRunPrimaryOnboarding 会变成 false。
                // 如果此时重跑 prepare，会把第 6/7 页直接打断成普通锁定页。
                guard !viewModel.stage.isOnboardingFlow else { return }
                prepareForCurrentSession()
            }
            // 自动 Face ID 只在锁定页、scene 已经 active、并且用户还没开始手动输入时触发。
            // 这里使用 task(id:) 是为了在前后台切换、锁定状态变化、输入状态变化后自动重新评估。
            .task(id: automaticBiometricAttemptTrigger) {
                guard viewModel.stage == .locked,
                      session.isSceneActive,
                      session.canUseBiometrics,
                      session.isBiometricUnlockEnabled,
                      session.canAutomaticallyAttemptBiometricUnlock,
                      !session.requiresPasscodeAfterBiometricFailures,
                      !viewModel.availableSpaces(using: session).isEmpty else {
                    return
                }

                // Let the lock screen finish mounting before requesting system authentication.
                await Task.yield()

                guard !Task.isCancelled,
                      viewModel.stage == .locked,
                      session.isSceneActive,
                      unlockInput.isEmpty,
                      session.canUseBiometrics,
                      session.isBiometricUnlockEnabled,
                      session.canAutomaticallyAttemptBiometricUnlock,
                      !session.requiresPasscodeAfterBiometricFailures,
                      !viewModel.availableSpaces(using: session).isEmpty else {
                    return
                }

                viewModel.unlockWithBiometrics(using: session, isAutomaticAttempt: true)
            }
            .task(id: viewModel.stage == .onboardingComplete) {
                guard viewModel.stage == .onboardingComplete else { return }
                try? await Task.sleep(nanoseconds: 1_250_000_000)
                viewModel.unlockPrimaryAfterOnboarding(using: session)
            }
            .task(id: lockoutRefreshID) {
                while let remaining = session.unlockLockoutRemaining {
                    if lockoutRemaining == nil {
                        unlockInput = ""
                    }
                    lockoutRemaining = remaining
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                }
                if lockoutRemaining != nil {
                    lockoutRemaining = nil
                    viewModel.errorMessage = nil
                }
            }
            .onChange(of: onboardingDraft.kind) { _, _ in
                onboardingDraft.sanitize()
            }
            .onChange(of: onboardingDraft.primaryValue) { _, _ in
                onboardingDraft.sanitize()
            }
            .onChange(of: onboardingDraft.confirmationValue) { _, _ in
                onboardingDraft.sanitize()
            }
            .onChange(of: unlockInput) { _, newValue in
                let sanitized = unlockKind.sanitized(newValue)
                if unlockInput != sanitized {
                    unlockInput = sanitized
                }
            }
            .onChange(of: viewModel.errorMessage) { _, newValue in
                if newValue != nil {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }
    }

    @ViewBuilder
    private var stageView: some View {
        // 首次引导的每一页和普通锁定页都从这里分发。
        switch viewModel.stage {
        case .onboardingWelcome:
            onboardingWelcomeView
        case .onboardingPrivacy:
            privacyPlaceholderView
        case .onboardingPasscodeType:
            onboardingPasscodeTypeView
        case .onboardingPasscodeEntry:
            onboardingPasscodeEntryView
        case .onboardingPasscodeConfirmation:
            onboardingPasscodeConfirmationView
        case .onboardingBiometrics:
            biometricsView
        case .onboardingSecondSpace:
            secondSpaceIntroductionView
        case .onboardingComplete:
            completionView
        case .locked:
            lockView
        }
    }

    private var stageTransition: AnyTransition {
        switch navigationDirection {
        case .forward:
            return .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
        case .backward:
            return .asymmetric(
                insertion: .move(edge: .leading).combined(with: .opacity),
                removal: .move(edge: .trailing).combined(with: .opacity)
            )
        }
    }

    private var onboardingWelcomeView: some View {
        // 首次启动第 1 页：欢迎页与核心特性亮点。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image("custom.wheel")
                        .resizable()
                        .scaledToFit()
                        .frame(width: onboardingIconSize, height: onboardingIconSize)
                        .foregroundStyle(.tint)
                        .padding(.top, isWideLayout ? 0 : 2)
                        .accessibilityHidden(true)

                    Text(String(localized: "欢迎使用私影相册"))
                        .font(.title3)
                        .fontWeight(.bold)

                    Text(String(localized: "把照片和视频加密保留在设备本地。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(String(localized: "步骤 1 / 7"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, isWideLayout ? 4 : 8)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color(red: 1, green: 1, blue: 1, opacity: 0))
            }

            Section {
                onboardingFeatureRow(
                    symbol: "lock.shield.fill",
                    title: String(localized: "本地加密保险箱"),
                    subtitle: String(localized: "照片与视频加密保存在本机，不上传云端")
                )
                onboardingFeatureRow(
                    symbol: "rectangle.split.2x1.fill",
                    title: String(localized: "独立双空间"),
                    subtitle: String(localized: "不同密码进入各自独立的空间")
                )
                #if !targetEnvironment(macCatalyst)
                onboardingFeatureRow(
                    symbol: "camera.fill",
                    title: String(localized: "应用内拍摄"),
                    subtitle: String(localized: "拍摄内容直接加密保存，不写入系统相册")
                )
                onboardingFeatureRow(
                    symbol: "camera.viewfinder",
                    title: String(localized: "伪装 App 为相机"),
                    subtitle: String(localized: "图标变为相机，打开即真相机，连点顶部进入解锁页")
                )
                #endif
                onboardingFeatureRow(
                    symbol: "photo.on.rectangle.angled",
                    title: String(localized: "桌面相册小组件"),
                    subtitle: String(localized: "在桌面展示指定照片，点击进入对应空间")
                )
            }

            Section {
                centeredActionButton(title: String(localized: "下一步")) {
                    advanceOnboarding()
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "欢迎"))
        .navigationBarTitleDisplayMode(.inline)
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private func onboardingFeatureRow(symbol: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
    }

    private var privacyPlaceholderView: some View {
        // 首次启动第 2 页：隐私政策与同意页。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image(systemName: "hand.raised.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: onboardingIconSize, height: onboardingIconSize)
                        .foregroundStyle(.tint)
                        .padding(.top, isWideLayout ? 0 : 2)
                        .accessibilityHidden(true)

                    Text(String(localized: "隐私承诺"))
                        .font(.title3)
                        .fontWeight(.bold)

                    Text(String(localized: "所有文件均加密后存储于本地。应用不提供云端服务，也不会上传任何媒体。所以请妥善保管密码，遗忘密码将导致无法解密数据，开发者也无法协助恢复。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(String(localized: "步骤 2 / 7"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, isWideLayout ? 4 : 8)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(SwiftUI.Color.clear)
            }

            Section {
                if let privacyPolicyURL = URL(string: AppMetadata.privacyPolicyURLString) {
                    Link(String(localized: "查看隐私政策"), destination: privacyPolicyURL)
                }

                Toggle(String(localized: "我已阅读并同意"), isOn: $hasAcceptedPrivacyPolicy)
            }

            Section {
                centeredActionButton(title: String(localized: "我已阅读并知晓")) {
                    advanceOnboarding()
                }
                .disabled(!hasAcceptedPrivacyPolicy)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "隐私"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            onboardingBackToolbar
        }
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private var onboardingPasscodeTypeView: some View {
        // 首次启动第 3 页：选择主空间的密码类型。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image(systemName: "ellipsis.rectangle.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: onboardingIconSize, height: onboardingIconSize)
                        .foregroundStyle(.tint)
                        .padding(.top, isWideLayout ? 0 : 2)
                        .accessibilityHidden(true)

                    Text(String(localized: "选择密码类型"))
                        .font(.title3)
                        .fontWeight(.bold)

                    Text(String(localized: "选择你想使用的密码类型。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(String(localized: "步骤 3 / 7"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, isWideLayout ? 4 : 8)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(SwiftUI.Color.clear)
            }

            Section {
                Picker(String(localized: "密码类型"), selection: $onboardingDraft.kind) {
                    ForEach(AppPasscodeKind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Section {
                centeredActionButton(title: String(localized: "下一步")) {
                    performOnboardingStageChange(direction: .forward) {
                        viewModel.continueFromPasscodeType(with: onboardingDraft)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "密码类型"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            onboardingBackToolbar
        }
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private var onboardingPasscodeEntryAction: some View {
        centeredActionButton(title: String(localized: "确认并继续")) {
            submitOnboardingPasscodeEntry()
        }
        .disabled(!onboardingDraft.kind.isReadyForSubmission(onboardingDraft.primaryValue))
    }

    private var onboardingPasscodeConfirmationAction: some View {
        centeredActionButton(title: String(localized: "完成设置")) {
            submitOnboardingPasscodeConfirmation()
        }
        .disabled(!onboardingDraft.kind.isReadyForSubmission(onboardingDraft.confirmationValue))
    }

    private var onboardingPasscodeEntryView: some View {
        // 首次启动第 4 页：第一次输入密码。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image(systemName: "key.viewfinder")
                        .resizable()
                        .scaledToFit()
                        .frame(width: onboardingIconSize, height: onboardingIconSize)
                        .foregroundStyle(.tint)
                        .padding(.top, isWideLayout ? 0 : 2)
                        .accessibilityHidden(true)

                    Text(String(localized: "输入密码"))
                        .font(.title3)
                        .fontWeight(.bold)

                    Text(onboardingDraft.kind == .custom
                         ? String(localized: "请使用大于 6 位且至少包含 1 个字母的密码。")
                         : String(localized: "请输入新密码。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    if onboardingDraft.kind == .custom {
                        AutoFocusSecureField(
                            title: onboardingDraft.kind.prompt,
                            text: $onboardingDraft.primaryValue,
                            submitLabel: .next,
                            shakeTrigger: errorShakeCount
                        ) {
                            guard onboardingDraft.kind.isReadyForSubmission(onboardingDraft.primaryValue) else { return }
                            submitOnboardingPasscodeEntry()
                        }
                        .padding(.horizontal)
                    } else {
                        NativeNumericPasscodeField(
                            title: "",
                            prompt: "",
                            value: $onboardingDraft.primaryValue,
                            expectedLength: onboardingDraft.kind.expectedLength,
                            autoFocus: true,
                            shakeTrigger: errorShakeCount,
                            onCompleted: nil
                        )
                        .padding(.vertical, 8)
                    }
                    
                    Text(String(localized: "步骤 4 / 7"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, isWideLayout ? 4 : 8)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(SwiftUI.Color.clear)
            }

            if let errorMessage = viewModel.errorMessage {
                errorSection(message: errorMessage)
            }

            if !hasDeviceHinge {
                Section { onboardingPasscodeEntryAction }
            }
        }
        .listStyle(.insetGrouped)
        .safeAreaInset(edge: .bottom) {
            if hasDeviceHinge {
                onboardingPasscodeEntryAction
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.bar)
            }
        }
        .navigationTitle(String(localized: "设置密码"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            onboardingBackToolbar
        }
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private var onboardingPasscodeConfirmationView: some View {
        // 首次启动第 5 页：确认密码。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image(systemName: "key.viewfinder")
                        .resizable()
                        .scaledToFit()
                        .frame(width: onboardingIconSize, height: onboardingIconSize)
                        .foregroundStyle(.tint)
                        .padding(.top, isWideLayout ? 0 : 2)
                        .accessibilityHidden(true)

                    Text(String(localized: "确认密码"))
                        .font(.title3)
                        .fontWeight(.bold)

                    Text(String(localized: "请再次输入密码。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    
                    if onboardingDraft.kind == .custom {
                        AutoFocusSecureField(
                            title: onboardingDraft.kind.confirmationPrompt,
                            text: $onboardingDraft.confirmationValue,
                            shakeTrigger: errorShakeCount
                        ) {
                            guard onboardingDraft.kind.isReadyForSubmission(onboardingDraft.confirmationValue) else { return }
                            submitOnboardingPasscodeConfirmation()
                        }
                        .padding(.horizontal)
                    } else {
                        NativeNumericPasscodeField(
                            title: "",
                            prompt: "",
                            value: $onboardingDraft.confirmationValue,
                            expectedLength: onboardingDraft.kind.expectedLength,
                            autoFocus: true,
                            shakeTrigger: errorShakeCount,
                            onCompleted: nil
                        )
                        .padding(.vertical, 8)
                    }
                    
                    Text(String(localized: "步骤 5 / 7"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, isWideLayout ? 4 : 8)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(SwiftUI.Color.clear)
            }

            if let errorMessage = viewModel.errorMessage {
                errorSection(message: errorMessage)
            }

            if !hasDeviceHinge {
                Section { onboardingPasscodeConfirmationAction }
            }
        }
        .listStyle(.insetGrouped)
        .safeAreaInset(edge: .bottom) {
            if hasDeviceHinge {
                onboardingPasscodeConfirmationAction
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.bar)
            }
        }
        .navigationTitle(String(localized: "确认密码"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            onboardingBackToolbar
        }
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private var biometricsView: some View {
        // 首次启动第 6 页：先解释生物识别用途；只有用户点"使用"才请求系统权限。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image(systemName: session.biometricIconName)
                        .resizable()
                        .scaledToFit()
                        .frame(width: onboardingIconSize, height: onboardingIconSize)
                        .foregroundStyle(.tint)
                        .padding(.top, isWideLayout ? 0 : 2)
                        .accessibilityHidden(true)

                    Text(String.localizedStringWithFormat(String(localized: "%@ 解锁"), session.biometricDisplayName))
                        .font(.title3)
                        .fontWeight(.bold)

                    Text(session.canUseBiometrics
                         ? String.localizedStringWithFormat(String(localized: "%@ 可用于快速解锁应用，你仍然可以随时使用密码解锁。"), session.biometricDisplayName)
                         : String(localized: "当前设备暂不支持生物识别，请跳过。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(String(localized: "步骤 6 / 7"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, isWideLayout ? 4 : 8)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }

            if let errorMessage = viewModel.errorMessage {
                errorSection(message: errorMessage)
            }

            Section {
                centeredActionButton(
                    title: isRequestingOnboardingBiometrics
                        ? String(localized: "验证中")
                        : String.localizedStringWithFormat(String(localized: "使用 %@"), session.biometricDisplayName)
                ) {
                    requestOnboardingBiometrics()
                }
                .disabled(!session.canUseBiometrics || isRequestingOnboardingBiometrics)
                .alignmentGuide(.listRowSeparatorLeading) { _ in
                    0
                }

                centeredActionButton(title: String(localized: "跳过")) {
                    performOnboardingStageChange(direction: .forward) {
                        viewModel.finishBiometricOnboarding(enabled: false, using: session)
                    }
                }
                .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(session.biometricDisplayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            onboardingBackToolbar
        }
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private var secondSpaceIntroductionView: some View {
        // 首次启动第 7 页：只说明第二空间，不在这里强制创建。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: onboardingIconSize, height: onboardingIconSize)
                        .foregroundStyle(.tint)
                        .padding(.top, isWideLayout ? 0 : 2)
                        .accessibilityHidden(true)

                    Text(String(localized: "第二空间"))
                        .font(.title3)
                        .fontWeight(.bold)

                    Text(String.localizedStringWithFormat(String(localized: "第二空间是一个独立的空间。可以在\u{201C}设置 / 隐私与安全 / 空间管理\u{201D}中创建，可以根据需要切换 %@ 默认解锁的空间。"), session.biometricDisplayName))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(String(localized: "步骤 7 / 7"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, isWideLayout ? 4 : 8)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }

            if let errorMessage = viewModel.errorMessage {
                errorSection(message: errorMessage)
            }

            Section {
                centeredActionButton(title: String(localized: "确认")) {
                    performOnboardingStageChange(direction: .forward) {
                        viewModel.finishOnboarding(using: session)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "第二空间"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            onboardingBackToolbar
        }
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private var completionView: some View {
        // 首次启动完成页。短暂停留后会自动进入已解锁态。
        List {
            Section {
                VStack(spacing: onboardingSpacing) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: isWideLayout ? 52 : 64, weight: .semibold))
                        .foregroundStyle(.green)
                        .symbolEffect(.bounce, value: viewModel.stage)
                        .frame(maxWidth: .infinity)

                    Text(String(localized: "欢迎"))
                        .font(.title2.bold())
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .padding(.vertical, isWideLayout ? 18 : 24)
            }
            .listRowBackground(SwiftUI.Color.clear)
        }
        .listStyle(.insetGrouped)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(OnboardingContainerModifier(isWide: isWideLayout))
    }

    private var lockView: some View {
        // 普通锁定页：根据当前密码类型选择数字圆点输入或复杂密码输入。
        LockScreenContent(
            isWideLayout: isWideLayout,
            canUseBiometrics: session.canUseBiometrics,
            biometricEnabled: session.isBiometricUnlockEnabled,
            biometricDisplayName: session.biometricDisplayName,
            willAutoAttemptBiometrics: willAutoAttemptBiometrics,
            requiresPasscodeAfterBiometricFailures: session.requiresPasscodeAfterBiometricFailures,
            unlockKind: unlockKind,
            unlockInput: $unlockInput,
            autoSubmitNumericPasscode: autoSubmitNumericPasscode,
            isSubmittingUnlock: isSubmittingUnlock || session.isAuthenticating,
            errorMessage: viewModel.errorMessage,
            lockoutMessage: lockoutMessage,
            expectedLength: unlockKind.expectedLength,
            errorShakeCount: errorShakeCount,
            onBiometricUnlock: { viewModel.unlockWithBiometrics(using: session) },
            onUnlock: submitUnlock
        )
        .toolbar(.hidden, for: .navigationBar)
        #if !targetEnvironment(macCatalyst)
        .overlay(alignment: .topLeading) {
            if cameraDisguiseEnabled || session.cameFromCameraDisguise {
                Button {
                    session.returnToCameraDisguise()
                } label: {
                    Image(systemName: "camera")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .padding(.top, 8)
                .padding(.leading, 12)
                .accessibilityLabel(String(localized: "返回相机"))
            }
        }
        #endif
    }

    private var lockoutMessage: String? {
        guard let lockoutRemaining else { return nil }
        let seconds = Int(lockoutRemaining.rounded(.up))
        return String.localizedStringWithFormat(
            String(localized: "密码错误次数过多，请在 %@ 后重试。"),
            String(format: "%d:%02d", seconds / 60, seconds % 60)
        )
    }

    private func centeredActionButton(title: String, action: @escaping () -> Void) -> some View {
        // On wide layouts cap the tappable area at a desktop-friendly width instead
        // of stretching a button across the entire list row.
        Button(title, action: action)
            .frame(maxWidth: isWideLayout ? 400 : .infinity, alignment: .center)
            .frame(maxWidth: .infinity)
            .keyboardShortcut(.defaultAction)
    }

    private func errorSection(message: String) -> some View {
        Section {
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .listRowBackground(SwiftUI.Color.clear)
    }

    @ToolbarContentBuilder
    private var onboardingBackToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(String(localized: "上一步")) {
                performOnboardingStageChange(direction: .backward) {
                    viewModel.retreatOnboarding()
                }
            }
        }
    }
    
    private var unlockKind: AppPasscodeKind {
        viewModel.preferredUnlockKind(using: session)
    }

    private func prepareForCurrentSession() {
        // 每次回到未解锁态时，重新根据 session 判断：
        // 是进入首次引导，还是进入普通锁定页。
        navigationDirection = .forward
        viewModel.prepare(using: session)
        unlockInput = ""
        isSubmittingUnlock = false

        if session.shouldRunPrimaryOnboarding {
            onboardingDraft.reset(kind: .fourDigits)
            viewModel.errorMessage = nil
            hasAcceptedPrivacyPolicy = false
        } else {
            viewModel.errorMessage = session.consumePendingUnlockMessage()
        }
        lockoutRefreshID = UUID()
    }

    private func submitUnlock() {
        guard !isSubmittingUnlock else { return }
        let passcode = unlockInput
        let previousError = viewModel.errorMessage
        isSubmittingUnlock = true
        viewModel.submitUnlock(passcode: passcode, using: session)
        isSubmittingUnlock = false
        unlockInput = ""

        if !session.isUnlocked {
            triggerPasscodeErrorFeedback(previousError: previousError)
            lockoutRefreshID = UUID()
        }
    }

    private func submitOnboardingPasscodeEntry() {
        let previousError = viewModel.errorMessage
        performOnboardingStageChange(direction: .forward) {
            viewModel.submitPrimaryOnboardingPasscodeEntry(draft: onboardingDraft)
        }
        if viewModel.errorMessage != nil {
            triggerPasscodeErrorFeedback(previousError: previousError)
        }
    }

    private func submitOnboardingPasscodeConfirmation() {
        let previousError = viewModel.errorMessage
        performOnboardingStageChange(direction: .forward) {
            viewModel.submitPrimaryOnboardingPasscode(draft: onboardingDraft, using: session)
        }
        if viewModel.errorMessage != nil {
            triggerPasscodeErrorFeedback(previousError: previousError)
        }
    }

    private func triggerPasscodeErrorFeedback(previousError: String?) {
        errorShakeCount += 1
        if previousError == viewModel.errorMessage, viewModel.errorMessage != nil {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func advanceOnboarding() {
        performOnboardingStageChange(direction: .forward) {
            viewModel.advanceOnboarding()
        }
    }

    private func requestOnboardingBiometrics() {
        guard !isRequestingOnboardingBiometrics else { return }

        isRequestingOnboardingBiometrics = true
        session.authenticateOwner(
            policy: .deviceOwnerAuthenticationWithBiometrics,
            reason: String.localizedStringWithFormat(String(localized: "使用 %@ 解锁你的私密空间"), session.biometricDisplayName)
        ) { success in
            isRequestingOnboardingBiometrics = false
            if success {
                performOnboardingStageChange(direction: .forward) {
                    viewModel.finishBiometricOnboarding(enabled: true, using: session)
                }
            } else {
                session.setBiometricUnlockEnabled(false)
                viewModel.onboardingBiometricsEnabled = false
                viewModel.errorMessage = String.localizedStringWithFormat(String(localized: "%@ 验证失败，请继续使用密码解锁"), session.biometricDisplayName)
            }
        }
    }

    private func performOnboardingStageChange(
        direction: NavigationDirection,
        action: () -> Void
    ) {
        navigationDirection = direction
        withAnimation(.spring(response: 0.36, dampingFraction: 0.9)) {
            action()
        }
    }

    private var willAutoAttemptBiometrics: Bool {
        session.canUseBiometrics &&
        session.isBiometricUnlockEnabled &&
        session.canAutomaticallyAttemptBiometricUnlock &&
        !session.requiresPasscodeAfterBiometricFailures &&
        !viewModel.availableSpaces(using: session).isEmpty
    }

    private var automaticBiometricAttemptTrigger: String {
        // 把会影响"是否应该自动唤起 Face ID"的条件都压进一个 task id 里，
        // 这样条件变化时 SwiftUI 会自动取消旧任务并重新评估。
        [
            String(describing: viewModel.stage),
            session.isSceneActive ? "active" : "inactive",
            session.canAutomaticallyAttemptBiometricUnlock ? "auto" : "manual",
            session.requiresPasscodeAfterBiometricFailures ? "passcodeOnly" : "biometricOK",
            unlockInput.isEmpty ? "idle" : "typing",
            session.quickEntryTriggerID.uuidString
        ].joined(separator: "|")
    }
}


// MARK: - Onboarding layout helper

/// On wide layouts (iPad regular size class, macOS), wraps the onboarding
/// page List inside a constrained, centered container so it doesn't appear as
/// a phone-like narrow card inside a large window. On compact layouts it is a
/// no-op and the List fills its parent unchanged.
private struct OnboardingContainerModifier: ViewModifier {
    let isWide: Bool

    func body(content: Content) -> some View {
        if isWide {
            ZStack {
                // Fill the full window area with the same colour the
                // insetGrouped List uses as its background.
                Color(.systemGroupedBackground)
                    .ignoresSafeArea()

                // The list itself is capped at a desktop-comfortable width
                // and centered inside the full-width ZStack.
                content
                    .frame(maxWidth: 620)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content
        }
    }
}

private struct LockScreenContent: View {
    let isWideLayout: Bool
    let canUseBiometrics: Bool
    let biometricEnabled: Bool
    let biometricDisplayName: String
    let willAutoAttemptBiometrics: Bool
    let requiresPasscodeAfterBiometricFailures: Bool
    let unlockKind: AppPasscodeKind
    @Binding var unlockInput: String
    let autoSubmitNumericPasscode: Bool
    let isSubmittingUnlock: Bool
    let errorMessage: String?
    let lockoutMessage: String?
    let expectedLength: Int
    let errorShakeCount: Int
    let onBiometricUnlock: () -> Void
    let onUnlock: () -> Void

    @State private var iconRotation: Double = 0
    @State private var isAnimatingUnlock = false

    private let unlockIconAnimationDuration: Double = 0.3

    private var shouldAutoFocusPasscode: Bool {
        lockoutMessage == nil && !willAutoAttemptBiometrics && !isSubmittingUnlock
    }

    private var showsBiometricAction: Bool {
        canUseBiometrics && biometricEnabled && !requiresPasscodeAfterBiometricFailures
    }

    private var showsManualUnlockAction: Bool {
        unlockKind == .custom || !autoSubmitNumericPasscode
    }

    private var pinsManualUnlockAction: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        showsManualUnlockAction
        #endif
    }

    var body: some View {
        List {
            headerSection

            if showsBiometricAction || (showsManualUnlockAction && !pinsManualUnlockAction) {
                actionSection
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            if pinsManualUnlockAction {
                pinnedUnlockButton
            }
        }
    }

    private var headerSection: some View {
        Section {
            VStack(spacing: 12) {
                Image("custom.wheel")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 56, height: 56)
                    .foregroundStyle(.tint)
                    .rotationEffect(.degrees(iconRotation))
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                Text(String(localized: "应用已锁定"))
                    .font(.title3)
                    .fontWeight(.bold)

                Text(showsBiometricAction
                     ? String.localizedStringWithFormat(String(localized: "输入密码，或使用 %@ 解锁"), biometricDisplayName)
                     : String(localized: "输入密码以解锁应用"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if unlockKind == .custom {
                    AutoFocusSecureField(
                        title: String(localized: "输入密码"),
                        text: $unlockInput,
                        autoFocus: shouldAutoFocusPasscode,
                        shakeTrigger: errorShakeCount
                    ) {
                        if unlockKind.isReadyForSubmission(unlockInput) && !isSubmittingUnlock && !isAnimatingUnlock && lockoutMessage == nil {
                            performUnlockWithIconAnimation()
                        }
                    }
                    .padding(.horizontal)
                    .disabled(lockoutMessage != nil || isSubmittingUnlock)
                } else {
                    NativeNumericPasscodeField(
                        title: "",
                        prompt: "",
                        value: $unlockInput,
                        expectedLength: expectedLength,
                        autoFocus: shouldAutoFocusPasscode,
                        shakeTrigger: errorShakeCount,
                        onCompleted: autoSubmitNumericPasscode ? { performUnlockWithIconAnimation() } : nil
                    )
                    .padding(.vertical, 4)
                    .disabled(lockoutMessage != nil || isSubmittingUnlock)
                }

                if let message = lockoutMessage ?? errorMessage {
                    Text(message)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(SwiftUI.Color.clear)
        }
    }

    private var actionSection: some View {
        Section {
            if showsBiometricAction {
                Button(String.localizedStringWithFormat(String(localized: "使用 %@ 解锁"), biometricDisplayName)) {
                    performUnlockWithIconAnimation(action: onBiometricUnlock)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .disabled(isAnimatingUnlock || isSubmittingUnlock)
                .alignmentGuide(.listRowSeparatorLeading) { _ in
                    return 0 // 强制分割线从 0（最左侧）开始
                }
            }

            if showsManualUnlockAction && !pinsManualUnlockAction {
                Button(String(localized: "解锁")) {
                    performUnlockWithIconAnimation()
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .disabled(isManualUnlockDisabled)
                .keyboardShortcut(.defaultAction)
                .alignmentGuide(.listRowSeparatorLeading) { _ in
                    return 0 // 强制分割线从 0（最左侧）开始
                }
            }
        }
    }

    private var pinnedUnlockButton: some View {
        Button {
            performUnlockWithIconAnimation()
        } label: {
            Text(String(localized: "解锁"))
                .frame(maxWidth: isWideLayout ? 400 : .infinity, alignment: .center)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(isManualUnlockDisabled)
        .keyboardShortcut(.defaultAction)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var isManualUnlockDisabled: Bool {
        !unlockKind.isReadyForSubmission(unlockInput) || isSubmittingUnlock || isAnimatingUnlock || lockoutMessage != nil
    }

    private func performUnlockWithIconAnimation() {
        performUnlockWithIconAnimation(action: onUnlock)
    }

    private func performUnlockWithIconAnimation(action: @escaping () -> Void) {
        guard !isAnimatingUnlock else { return }
        isAnimatingUnlock = true

        withAnimation(.linear(duration: unlockIconAnimationDuration)) {
            iconRotation += 360
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(unlockIconAnimationDuration * 1_000_000_000))
            action()
            isAnimatingUnlock = false
        }
    }
}

// MARK: - Previews

#Preview("普通锁定页") {
    UnlockView(session: PreviewSupport.session())
}


#Preview("引导 - 欢迎页") {
    struct OnboardingWrapper: View {
        @StateObject private var session = AppSessionViewModel()
        
        var body: some View {
            UnlockView(session: session)
                .onAppear {
                    session.clearAllState()
                }
        }
    }
    return OnboardingWrapper()
}
