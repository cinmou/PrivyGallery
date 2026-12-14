#if !targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

/// 应用图标选择页（仅 iOS / iPadOS）。
struct AppIconSettingsView: View {
    var onIconChanged: ((AppIconOption) -> Void)?

    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @AppStorage(AppSettingsKey.cameraDisguiseEnabled)
    private var cameraDisguiseEnabled = AppSettingsKey.defaultCameraDisguiseEnabled

    @State private var selectedOption: AppIconOption = .current
    @State private var switchingOption: AppIconOption?
    @State private var showingMembershipSheet = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            if cameraDisguiseEnabled {
                Section {
                    cameraDisguiseLockedRow
                }
            }

            ForEach(AppIconCategory.allCases) { category in
                Section {
                    ForEach(AppIconOption.options(in: category)) { option in
                        iconRow(for: option)
                    }
                } header: {
                    Text(category.title)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "应用图标"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            syncCurrentIcon()
        }
        .onChange(of: cameraDisguiseEnabled) { _, _ in
            syncCurrentIcon()
        }
        .onChange(of: subscriptionManager.currentTier) { _, _ in
            syncCurrentIcon()
        }
        .sheet(isPresented: $showingMembershipSheet) {
            NavigationStack {
                MembershipCenterView(isPresentedAsSheet: true)
            }
        }
        .alert(String(localized: "切换图标失败"), isPresented: errorAlertBinding) {
            Button(String(localized: "好"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? String(localized: "请稍后再试。"))
        }
    }

    private var cameraDisguiseLockedRow: some View {
        HStack(spacing: 14) {
            iconPreview(
                assetName: AppIconCoordinator.cameraDisguisePreviewAssetName,
                fallbackSymbolName: "camera.fill"
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(String(localized: "相机"))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)

                Text(String(localized: "已固定为相机图标，关闭后可切换"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Image(systemName: "lock.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
    }

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { newValue in
                if !newValue {
                    errorMessage = nil
                }
            }
        )
    }

    private func iconRow(for option: AppIconOption) -> some View {
        let isLockedForFree = option.category == .other && subscriptionManager.currentTier != .fullMember
        let isSelected = !cameraDisguiseEnabled && !isLockedForFree && selectedOption == option
        let isSwitching = switchingOption == option

        return Button {
            if isLockedForFree {
                showingMembershipSheet = true
            } else {
                selectIcon(option)
            }
        } label: {
            HStack(spacing: 14) {
                HStack(spacing: 14) {
                    iconPreview(
                        assetName: option.previewAssetName,
                        fallbackSymbolName: option.fallbackSymbolName
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(option.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)

                        Text(option.subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                .opacity(isLockedForFree ? 0.45 : 1)

                Spacer(minLength: 8)

                if isLockedForFree {
                    Image(systemName: "lock.fill")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                } else if isSwitching {
                    ProgressView()
                } else if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.blue)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 4)
            .opacity(cameraDisguiseEnabled ? 0.45 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(cameraDisguiseEnabled || switchingOption != nil)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func iconPreview(assetName: String, fallbackSymbolName: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)

        Group {
            if UIImage(named: assetName) != nil {
                Image(assetName)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(uiColor: .tertiarySystemFill)
                    Image(systemName: fallbackSymbolName)
                        .font(.title2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    private func syncCurrentIcon() {
        let current = AppIconOption.current
        selectedOption = current
        onIconChanged?(current)
    }

    private func selectIcon(_ option: AppIconOption) {
        guard !cameraDisguiseEnabled else { return }
        guard option.category == .classic || subscriptionManager.currentTier == .fullMember else {
            showingMembershipSheet = true
            return
        }
        guard switchingOption == nil else { return }
        guard option != selectedOption else { return }

        guard UIApplication.shared.supportsAlternateIcons else {
            errorMessage = String(localized: "当前设备不支持更换应用图标。")
            return
        }

        switchingOption = option
        Task {
            do {
                try await AppIconCoordinator.applyAlternateIconName(option.alternateIconName)
                let updated = AppIconOption.current
                selectedOption = updated
                onIconChanged?(updated)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                errorMessage = error.localizedDescription
            }
            switchingOption = nil
        }
    }
}
#endif
