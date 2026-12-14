import SwiftUI

@main
struct SecurityFolderApp: App {
    @StateObject private var session: AppSessionViewModel

    #if targetEnvironment(macCatalyst)
    @FocusedValue(\.showVersionInfo) private var showVersionInfo
    #endif

    init() {
        EmergencyWipeService().completePendingWipeIfNeeded()
        Self.cleanupStaleTemporaryMediaDirectories()
        AppLockService().reconcilePersistentSecurityState()
        let recoveryNotice = BackupOperationRecoveryService.shared.recoverIfNeeded()
        if let recoveryNotice {
            UserDefaults.standard.set(recoveryNotice, forKey: AppSettingsKey.lastBackupRecoveryNotice)
        } else {
            UserDefaults.standard.removeObject(forKey: AppSettingsKey.lastBackupRecoveryNotice)
        }
        _session = StateObject(wrappedValue: AppSessionViewModel())
    }

    var body: some Scene {
        WindowGroup {
            #if targetEnvironment(macCatalyst)
            MacVersionInfoHost {
                AppRootView(session: session)
            }
            #else
            AppRootView(session: session)
            #endif
        }
        #if targetEnvironment(macCatalyst)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(String.localizedStringWithFormat(String(localized: "关于 %@"), AppMetadata.appName)) {
                    showVersionInfo?.perform()
                }
                .disabled(showVersionInfo == nil)
            }
        }
        #endif
        // On Mac Catalyst the initial window size and minimum are set at runtime
        // via UIWindowScene (requestGeometryUpdate / sizeRestrictions) in
        // AppRootView; SwiftUI's .defaultSize is ignored in the Mac idiom.

    }

    /// 旧版本使用 SwiftData 将明文元数据写入 Application Support/default.store。
    /// 新版本已经迁移到每个空间单独的加密 manifest，这里只保留一个遗留清理入口，
    /// 方便紧急抹除或未来做一次性迁移收尾。
    static func legacyPersistentStoreURL() throws -> URL {
        let applicationSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]

        try FileManager.default.createDirectory(
            at: applicationSupportURL,
            withIntermediateDirectories: true
        )

        return applicationSupportURL.appendingPathComponent("default.store")
    }

    static func wipeLegacyPersistentStoreFiles() {
        guard let storeURL = try? legacyPersistentStoreURL() else { return }

        let fileManager = FileManager.default
        let parentURL = storeURL.deletingLastPathComponent()
        let siblingURLs = [
            storeURL,
            storeURL.appendingPathExtension("shm"),
            storeURL.appendingPathExtension("wal"),
            parentURL.appendingPathComponent("default.store-shm"),
            parentURL.appendingPathComponent("default.store-wal")
        ]

        siblingURLs.forEach { url in
            if fileManager.fileExists(atPath: url.path()) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    /// 清理上次进程崩溃或被系统强杀后可能遗留在 tmp 中的明文解码/导入临时目录。
    private static func cleanupStaleTemporaryMediaDirectories() {
        let fileManager = FileManager.default
        let temporaryURL = fileManager.temporaryDirectory
        let fixedDirectories = [
            temporaryURL.appendingPathComponent("VaultDecryptedCache", isDirectory: true),
            temporaryURL.appendingPathComponent("SystemPhotoImporter", isDirectory: true),
            temporaryURL.appendingPathComponent(VaultCameraCaptureSupport.stagingDirectoryName, isDirectory: true)
        ]

        for directory in fixedDirectories where fileManager.fileExists(atPath: directory.path()) {
            try? fileManager.removeItem(at: directory)
        }

        if let contents = try? fileManager.contentsOfDirectory(
            at: temporaryURL,
            includingPropertiesForKeys: nil
        ) {
            for url in contents where url.lastPathComponent.hasPrefix("LivePhotoImport-") {
                try? fileManager.removeItem(at: url)
            }
        }
    }
}


#if targetEnvironment(macCatalyst)
private struct VersionInfoAction: Equatable {
    let id: UUID
    let perform: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
    }
}

private extension FocusedValues {
    @Entry var showVersionInfo: VersionInfoAction?
}

private struct MacVersionInfoHost<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var isShowingVersionInfo = false
    @State private var actionID = UUID()

    var body: some View {
        content
            .focusedSceneValue(\.showVersionInfo, VersionInfoAction(id: actionID) { isShowingVersionInfo = true })
            .sheet(isPresented: $isShowingVersionInfo) {
                VStack(spacing: 0) {
                    AboutAppView()
                    Button(String(localized: "关闭")) { isShowingVersionInfo = false }
                        .keyboardShortcut(.cancelAction)
                        .padding(.bottom, 20)
                }
                .frame(minWidth: 400, idealWidth: 480, minHeight: 400, idealHeight: 480)
                .background(SettingsAppearance.pageBackground)
            }
    }
}
#endif
