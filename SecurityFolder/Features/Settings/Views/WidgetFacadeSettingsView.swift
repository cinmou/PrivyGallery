import ImageIO
#if !targetEnvironment(macCatalyst)
import PhotosUI
#endif
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 桌面小组件设置页

struct WidgetFacadeSettingsView: View {
    @ObservedObject var session: AppSessionViewModel
    @ObservedObject var library: MediaLibraryViewModel
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared

    @AppStorage(AppSettingsKey.widgetSettingsGuideShown)
    private var widgetSettingsGuideShown = false

    @State private var albums: [WidgetFacadePublicAlbum] = []
    @State private var selectedAlbumID: UUID?
    @State private var showingMembershipSheet = false
    @State private var showingCreateAlbumAlert = false
    @State private var showingGuideAlert = false
    @State private var newAlbumTitleInput = ""
    @State private var pendingDeleteAlbum: WidgetFacadePublicAlbum?
    @State private var imageRevision = UUID()

    private var isProMember: Bool {
        subscriptionManager.currentTier == .fullMember
    }

    private var currentSpaceName: String {
        session.displayName(for: library.space)
    }

    private var sectionFooterText: String {
        String.localizedStringWithFormat(
            String(localized: "当前空间：%@"),
            currentSpaceName
        )
    }

    private var canCreateMoreAlbums: Bool {
        albums.count < QuickEntryConstants.maxFacadeAlbumsPerSpace
            && QuickEntrySettingsStore.canCreateFacadeAlbum(for: library.space)
    }

    var body: some View {
        listContent
            .navigationTitle(String(localized: "桌面小组件"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $selectedAlbumID) { albumID in
                if let album = albums.first(where: { $0.id == albumID }) {
                    WidgetFacadeAlbumEditorView(
                        initialAlbum: album,
                        space: library.space,
                        library: library,
                        onAlbumsChanged: {
                            reloadAlbums()
                        },
                        onDeleted: {
                            selectedAlbumID = nil
                            reloadAlbums()
                        }
                    )
                    #if targetEnvironment(macCatalyst)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
                    .background(SettingsAppearance.pageBackground.ignoresSafeArea())
                    #endif
                }
            }
            .sheet(isPresented: $showingMembershipSheet) {
                NavigationStack {
                    MembershipCenterView(isPresentedAsSheet: true)
                }
            }
            .alert(String(localized: "新建相册"), isPresented: $showingCreateAlbumAlert) {
                TextField(defaultNewAlbumTitle(), text: $newAlbumTitleInput)
                Button(String(localized: "取消"), role: .cancel) {
                    newAlbumTitleInput = ""
                }
                Button(String(localized: "创建")) {
                    confirmCreateNewAlbum()
                }
            }
            .alert(
                String(localized: "删除相册？"),
                isPresented: Binding(
                    get: { pendingDeleteAlbum != nil },
                    set: { isPresented in
                        if !isPresented { pendingDeleteAlbum = nil }
                    }
                ),
                presenting: pendingDeleteAlbum
            ) { album in
                Button(String(localized: "取消"), role: .cancel) {
                    pendingDeleteAlbum = nil
                }
                Button(String(localized: "删除"), role: .destructive) {
                    QuickEntrySettingsStore.deleteFacadeAlbum(id: album.id)
                    pendingDeleteAlbum = nil
                    reloadAlbums()
                }
            } message: { album in
                Text(
                    String.localizedStringWithFormat(
                        String(localized: "将删除小组件相册“%@”，不影响空间内的照片。"),
                        album.title
                    )
                )
            }
            .alert(String(localized: "小组件说明"), isPresented: $showingGuideAlert) {
                Button(String(localized: "知道了"), role: .cancel) {}
            } message: {
                #if targetEnvironment(macCatalyst)
                Text(String(localized: "每个空间可建 1 个相册。添加到桌面后右键编辑选择相册，点击即可进入对应空间。"))
                #else
                Text(String(localized: "每个空间可建 1 个相册。添加到桌面后长按选择相册，点击即可进入对应空间；未选相册时默认打开相机。"))
                #endif
            }
            .onAppear {
                reloadAlbums()
                if !widgetSettingsGuideShown {
                    widgetSettingsGuideShown = true
                    showingGuideAlert = true
                }
            }
            .onChange(of: library.space) { _, _ in
                selectedAlbumID = nil
                reloadAlbums()
            }
            .onChange(of: selectedAlbumID) { _, newValue in
                if newValue == nil {
                    reloadAlbums()
                }
            }
    }

    @ViewBuilder
    private var listContent: some View {
        #if targetEnvironment(macCatalyst)
        MacSettingsPageContainer {
            MacSettingsSection(footer: sectionFooterText) {
                ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                    if index > 0 {
                        Divider()
                    }
                    albumRow(album)
                }

                if albums.isEmpty {
                    MacSettingsActionRow(
                        String(localized: "新建相册"),
                        buttonTitle: String(localized: "新建")
                    ) {
                        createNewAlbum()
                    }
                }
            }
        }
        #else
        List {
            Section {
                ForEach(albums) { album in
                    albumRow(album)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDeleteAlbum = album
                            } label: {
                                Label(String(localized: "删除"), systemImage: "trash")
                            }
                        }
                }

                if albums.isEmpty {
                    Button(String(localized: "新建相册")) {
                        createNewAlbum()
                    }
                }
            } footer: {
                Text(sectionFooterText)
            }
        }
        .listStyle(.insetGrouped)
        #endif
    }

    private func albumRow(_ album: WidgetFacadePublicAlbum) -> some View {
        HStack(spacing: 12) {
            Button {
                if isProMember {
                    selectedAlbumID = album.id
                } else {
                    showingMembershipSheet = true
                }
            } label: {
                HStack(spacing: 12) {
                    FacadeAlbumRowThumbnail(
                        album: album,
                        revision: imageRevision
                    )

                    Text(album.title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Text(
                        String.localizedStringWithFormat(
                            String(localized: "%lld 张"),
                            album.photos.count
                        )
                    )
                    .foregroundStyle(.secondary)

                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            #if targetEnvironment(macCatalyst)
            Button(role: .destructive) {
                pendingDeleteAlbum = album
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "删除相册"))
            #endif
        }
    }

    private func reloadAlbums() {
        albums = QuickEntrySettingsStore.facadeAlbums(for: library.space)
        imageRevision = UUID()
    }

    private func defaultNewAlbumTitle() -> String {
        let existingTitles = Set(
            WidgetFacadeStore.loadPublicAlbums()
                .map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
        var index = 1
        while true {
            let candidate = String.localizedStringWithFormat(String(localized: "相册 %lld"), index)
            if !existingTitles.contains(candidate) {
                return candidate
            }
            index += 1
        }
    }

    private func createNewAlbum() {
        guard isProMember else {
            showingMembershipSheet = true
            return
        }
        guard canCreateMoreAlbums else { return }
        newAlbumTitleInput = defaultNewAlbumTitle()
        showingCreateAlbumAlert = true
    }

    private func confirmCreateNewAlbum() {
        guard isProMember, canCreateMoreAlbums else { return }
        let trimmed = newAlbumTitleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? defaultNewAlbumTitle() : trimmed
        newAlbumTitleInput = ""
        let newAlbum = WidgetFacadePublicAlbum(
            title: title,
            photos: [],
            borderStyle: .none,
            showsTitle: false,
            rotationInterval: .hourly,
            updatedAt: .now
        )
        if QuickEntrySettingsStore.saveFacadeAlbum(newAlbum, for: library.space) {
            reloadAlbums()
            selectedAlbumID = newAlbum.id
        }
    }
}

// MARK: - 列表行缩略图

private struct FacadeAlbumRowThumbnail: View {
    let album: WidgetFacadePublicAlbum
    let revision: UUID

    var body: some View {
        let image = loadCoverImage()
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                Image(systemName: "photo")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5)
        }
        .id("\(album.id.uuidString)-\(album.photos.first?.id.uuidString ?? "none")-\(revision.uuidString)")
    }

    private func loadCoverImage() -> UIImage? {
        guard let first = album.photos.first,
              let url = WidgetFacadeStore.photoDisplayFileURL(albumID: album.id, filename: first.displayFilename) else {
            return nil
        }
        return WidgetFacadeImageProcessor.loadThumbnail(from: url, maxPixelSize: 160)
    }
}

// MARK: - 小组件相册编辑器

private struct WidgetFacadeAlbumEditorView: View {
    let space: VaultSpaceKind
    @ObservedObject var library: MediaLibraryViewModel
    let onAlbumsChanged: () -> Void
    let onDeleted: () -> Void

    @State private var album: WidgetFacadePublicAlbum
    @State private var titleInput: String
    @State private var imageRevision = UUID()
    @State private var isImportingPhotos = false
    @State private var importErrorMessage: String?
    @State private var showingVaultPicker = false
    @State private var showingDeleteAlbumAlert = false
    @State private var cropTargetPhoto: WidgetFacadePhotoItem?

    #if !targetEnvironment(macCatalyst)
    @State private var selectedSystemPickerItems: [PhotosPickerItem] = []
    @State private var editMode: EditMode = .inactive
    #else
    @State private var showingSystemFileImporter = false
    #endif

    init(
        initialAlbum: WidgetFacadePublicAlbum,
        space: VaultSpaceKind,
        library: MediaLibraryViewModel,
        onAlbumsChanged: @escaping () -> Void,
        onDeleted: @escaping () -> Void
    ) {
        self.space = space
        self.library = library
        self.onAlbumsChanged = onAlbumsChanged
        self.onDeleted = onDeleted
        _album = State(initialValue: initialAlbum)
        _titleInput = State(initialValue: initialAlbum.title)
    }

    private var remainingPhotoSlots: Int {
        max(0, QuickEntryConstants.maxPhotosPerFacadeAlbum - album.photos.count)
    }

    private var resolvedDisplayTitle: String {
        let trimmed = titleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "小组件相册") : trimmed
    }

    var body: some View {
        editorBody
            .navigationTitle(resolvedDisplayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: titleInput) { _, _ in
                persistAlbumChanges()
            }
            .onChange(of: album.borderStyle) { _, _ in
                persistAlbumChanges()
            }
            .onChange(of: album.rotationInterval) { _, _ in
                persistAlbumChanges()
            }
            #if !targetEnvironment(macCatalyst)
            .onChange(of: selectedSystemPickerItems) { _, newItems in
                guard !newItems.isEmpty else { return }
                let picked = newItems
                selectedSystemPickerItems = []
                importFromSystemPhotosPicker(picked)
            }
            #else
            .fileImporter(
                isPresented: $showingSystemFileImporter,
                allowedContentTypes: [.image],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case let .success(urls):
                    importFromFileURLs(urls)
                case let .failure(error):
                    importErrorMessage = error.localizedDescription
                }
            }
            #endif
            .sheet(isPresented: $showingVaultPicker) {
                VaultFacadePhotoPickerSheet(
                    library: library,
                    maxSelectionCount: remainingPhotoSlots
                ) { selectedItems in
                    importFromVaultItems(selectedItems)
                }
            }
            .sheet(item: $cropTargetPhoto) { photoItem in
                WidgetFacadeCropView(
                    albumID: album.id,
                    photoItem: photoItem
                ) { updatedItem in
                    applyCroppedPhotoItem(updatedItem)
                }
            }
            .alert(
                String(localized: "导入失败"),
                isPresented: Binding(
                    get: { importErrorMessage != nil },
                    set: { if !$0 { importErrorMessage = nil } }
                )
            ) {
                Button(String(localized: "知道了"), role: .cancel) {
                    importErrorMessage = nil
                }
            } message: {
                Text(importErrorMessage ?? "")
            }
            .alert(String(localized: "删除相册？"), isPresented: $showingDeleteAlbumAlert) {
                Button(String(localized: "取消"), role: .cancel) {}
                Button(String(localized: "删除"), role: .destructive) {
                    QuickEntrySettingsStore.deleteFacadeAlbum(id: album.id)
                    onDeleted()
                }
            } message: {
                Text(
                    String.localizedStringWithFormat(
                        String(localized: "将删除小组件相册“%@”，不影响空间内的照片。"),
                        resolvedDisplayTitle
                    )
                )
            }
    }

    @ViewBuilder
    private var editorBody: some View {
        #if targetEnvironment(macCatalyst)
        MacSettingsPageContainer {
            MacSettingsSection {
                HStack {
                    Text(String(localized: "名称"))
                    Spacer()
                    TextField(String(localized: "名称"), text: $titleInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                }

                Divider()

                HStack {
                    Text(String(localized: "边框"))
                    Spacer()
                    Picker(String(localized: "边框"), selection: $album.borderStyle) {
                        ForEach(WidgetBorderStyle.allCases) { style in
                            Text(style.displayTitle).tag(style)
                        }
                    }
                    .labelsHidden()
                }

                Divider()

                HStack {
                    Text(String(localized: "轮换"))
                    Spacer()
                    Picker(String(localized: "轮换"), selection: $album.rotationInterval) {
                        ForEach(WidgetRotationInterval.allCases) { interval in
                            Text(interval.displayTitle).tag(interval)
                        }
                    }
                    .labelsHidden()
                }
            }
            .controlSize(.small)
            .pickerStyle(.menu)

            MacSettingsSection(String(localized: "照片")) {
                ForEach(Array(album.photos.enumerated()), id: \.element.id) { index, photo in
                    if index > 0 {
                        Divider()
                    }
                    macPhotoRow(photo: photo, index: index)
                }

                if !album.photos.isEmpty {
                    Divider()
                }

                HStack(spacing: 12) {
                    Button(String(localized: "从相册导入")) {
                        showingSystemFileImporter = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(remainingPhotoSlots == 0 || isImportingPhotos)

                    Button(String(localized: "从当前空间导入")) {
                        showingVaultPicker = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(remainingPhotoSlots == 0 || isImportingPhotos)

                    Spacer()

                    if isImportingPhotos {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }

            MacSettingsSection {
                MacSettingsActionRow(
                    String(localized: "删除相册"),
                    buttonTitle: String(localized: "删除"),
                    role: .destructive
                ) {
                    showingDeleteAlbumAlert = true
                }
            }
        }
        #else
        List {
            Section {
                TextField(String(localized: "名称"), text: $titleInput)

                Picker(String(localized: "边框"), selection: $album.borderStyle) {
                    ForEach(WidgetBorderStyle.allCases) { style in
                        Text(style.displayTitle).tag(style)
                    }
                }

                Picker(String(localized: "轮换"), selection: $album.rotationInterval) {
                    ForEach(WidgetRotationInterval.allCases) { interval in
                        Text(interval.displayTitle).tag(interval)
                    }
                }
            }

            Section {
                if !album.photos.isEmpty {
                    ForEach(Array(album.photos.enumerated()), id: \.element.id) { index, photo in
                        iosPhotoRow(photo: photo, index: index)
                    }
                    .onMove(perform: movePhotos)
                    .onDelete(perform: deletePhotos)
                }

                PhotosPicker(
                    selection: $selectedSystemPickerItems,
                    maxSelectionCount: max(1, remainingPhotoSlots),
                    matching: .images
                ) {
                    HStack {
                        Text(String(localized: "从相册导入"))
                        Spacer()
                        if isImportingPhotos {
                            ProgressView()
                        }
                    }
                }
                .disabled(remainingPhotoSlots == 0 || isImportingPhotos)

                Button(String(localized: "从当前空间导入")) {
                    showingVaultPicker = true
                }
                .disabled(remainingPhotoSlots == 0 || isImportingPhotos)
            } header: {
                HStack {
                    Text(String(localized: "照片"))
                    Spacer()
                    if album.photos.count > 1 {
                        Button(editMode == .active ? String(localized: "完成") : String(localized: "排序")) {
                            withAnimation {
                                editMode = editMode == .active ? .inactive : .active
                            }
                        }
                        .font(.footnote)
                        .textCase(nil)
                    }
                }
            }

            Section {
                Button(String(localized: "删除相册"), role: .destructive) {
                    showingDeleteAlbumAlert = true
                }
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, $editMode)
        #endif
    }

    // MARK: - 照片行（iOS & Mac）

    #if !targetEnvironment(macCatalyst)
    private func iosPhotoRow(photo: WidgetFacadePhotoItem, index: Int) -> some View {
        Button {
            cropTargetPhoto = photo
        } label: {
            HStack(spacing: 12) {
                photoRowThumbnail(photo: photo)

                Text(String.localizedStringWithFormat(String(localized: "第 %lld 张"), index + 1))
                    .foregroundStyle(.primary)

                Spacer()

                Text(String(localized: "比例"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    #endif

    #if targetEnvironment(macCatalyst)
    private func macPhotoRow(photo: WidgetFacadePhotoItem, index: Int) -> some View {
        HStack(spacing: 12) {
            Button {
                cropTargetPhoto = photo
            } label: {
                HStack(spacing: 12) {
                    photoRowThumbnail(photo: photo)
                    Text(String.localizedStringWithFormat(String(localized: "第 %lld 张"), index + 1))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                Button {
                    movePhoto(from: index, to: index - 1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .accessibilityLabel(String(localized: "上移"))

                Button {
                    movePhoto(from: index, to: index + 1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .disabled(index >= album.photos.count - 1)
                .accessibilityLabel(String(localized: "下移"))

                Button {
                    cropTargetPhoto = photo
                } label: {
                    Image(systemName: "crop")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(localized: "比例"))

                Button(role: .destructive) {
                    deletePhoto(photo)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(localized: "删除"))
            }
        }
    }
    #endif

    private func photoRowThumbnail(photo: WidgetFacadePhotoItem) -> some View {
        let image = WidgetFacadeStore.photoDisplayFileURL(albumID: album.id, filename: photo.displayFilename)
            .flatMap { WidgetFacadeImageProcessor.loadThumbnail(from: $0, maxPixelSize: 160) }
        return Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color(uiColor: .secondarySystemFill))
                    .overlay {
                        Image(systemName: "photo")
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .id("\(photo.id.uuidString)-\(imageRevision.uuidString)")
    }

    // MARK: - 导入、裁剪、排序与持久化

    private func persistAlbumChanges() {
        album.title = resolvedDisplayTitle
        album.updatedAt = .now
        QuickEntrySettingsStore.saveFacadeAlbum(album, for: space)
        onAlbumsChanged()
    }

    private func movePhotos(from source: IndexSet, to destination: Int) {
        album.photos.move(fromOffsets: source, toOffset: destination)
        imageRevision = UUID()
        persistAlbumChanges()
    }

    private func movePhoto(from index: Int, to targetIndex: Int) {
        guard album.photos.indices.contains(index),
              album.photos.indices.contains(targetIndex),
              index != targetIndex else {
            return
        }
        let item = album.photos.remove(at: index)
        album.photos.insert(item, at: targetIndex)
        imageRevision = UUID()
        persistAlbumChanges()
    }

    private func deletePhotos(at offsets: IndexSet) {
        let removed = offsets.map { album.photos[$0] }
        album.photos.remove(atOffsets: offsets)
        for photo in removed {
            removeFiles(for: photo)
        }
        #if !targetEnvironment(macCatalyst)
        if album.photos.count <= 1 {
            editMode = .inactive
        }
        #endif
        imageRevision = UUID()
        persistAlbumChanges()
    }

    private func deletePhoto(_ photo: WidgetFacadePhotoItem) {
        album.photos.removeAll(where: { $0.id == photo.id })
        removeFiles(for: photo)
        imageRevision = UUID()
        persistAlbumChanges()
    }

    private func removeFiles(for photo: WidgetFacadePhotoItem) {
        let fileManager = FileManager.default
        if let srcURL = WidgetFacadeStore.photoSourceFileURL(albumID: album.id, filename: photo.sourceFilename) {
            try? fileManager.removeItem(at: srcURL)
        }
        if let dispURL = WidgetFacadeStore.photoDisplayFileURL(albumID: album.id, filename: photo.displayFilename) {
            try? fileManager.removeItem(at: dispURL)
        }
    }

    private func applyCroppedPhotoItem(_ updatedItem: WidgetFacadePhotoItem) {
        guard let index = album.photos.firstIndex(where: { $0.id == updatedItem.id }) else { return }
        album.photos[index] = updatedItem
        imageRevision = UUID()
        persistAlbumChanges()
    }

    #if !targetEnvironment(macCatalyst)
    private func importFromSystemPhotosPicker(_ pickerItems: [PhotosPickerItem]) {
        let slots = remainingPhotoSlots
        guard slots > 0 else { return }
        let itemsToImport = Array(pickerItems.prefix(slots))
        let targetAlbumID = album.id
        isImportingPhotos = true

        Task {
            var rawDatas: [Data] = []
            for pickerItem in itemsToImport {
                if let data = try? await pickerItem.loadTransferable(type: Data.self) {
                    rawDatas.append(data)
                }
            }
            let result = await Task.detached(priority: .userInitiated) {
                WidgetFacadeImageProcessor.importImages(fromRawData: rawDatas, intoAlbumID: targetAlbumID)
            }.value
            finishPhotoImport(result)
        }
    }
    #endif

    #if targetEnvironment(macCatalyst)
    private func importFromFileURLs(_ urls: [URL]) {
        let slots = remainingPhotoSlots
        guard slots > 0 else { return }
        let targetURLs = Array(urls.prefix(slots))
        let targetAlbumID = album.id
        isImportingPhotos = true

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                var rawDatas: [Data] = []
                for url in targetURLs {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    if let data = try? Data(contentsOf: url) {
                        rawDatas.append(data)
                    }
                }
                return WidgetFacadeImageProcessor.importImages(fromRawData: rawDatas, intoAlbumID: targetAlbumID)
            }.value
            finishPhotoImport(result)
        }
    }
    #endif

    private struct VaultPhotoImportSnapshot: Sendable {
        let relativePath: String
        let space: VaultSpaceKind
    }

    private func importFromVaultItems(_ items: [VaultItem]) {
        let slots = remainingPhotoSlots
        guard slots > 0 else { return }
        let snapshots = items.prefix(slots).map {
            VaultPhotoImportSnapshot(relativePath: $0.relativePath, space: space)
        }
        let targetAlbumID = album.id
        isImportingPhotos = true

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                var rawDatas: [Data] = []
                for snapshot in snapshots {
                    if let decrypted = try? VaultFileStorageService.shared.decryptedData(
                        for: snapshot.relativePath,
                        space: snapshot.space
                    ) {
                        rawDatas.append(decrypted)
                    }
                }
                return WidgetFacadeImageProcessor.importImages(fromRawData: rawDatas, intoAlbumID: targetAlbumID)
            }.value
            finishPhotoImport(result)
        }
    }

    private func finishPhotoImport(_ result: WidgetFacadeImageImportResult) {
        isImportingPhotos = false
        if !result.addedItems.isEmpty {
            let available = max(0, QuickEntryConstants.maxPhotosPerFacadeAlbum - album.photos.count)
            let accepted = Array(result.addedItems.prefix(available))
            let rejected = result.addedItems.dropFirst(available)
            for extra in rejected {
                removeFiles(for: extra)
            }
            album.photos.append(contentsOf: accepted)
            imageRevision = UUID()
            persistAlbumChanges()
        }
        if let errorMessage = result.errorMessage {
            importErrorMessage = errorMessage
        } else if result.addedItems.isEmpty {
            importErrorMessage = String(localized: "未能读取所选图片，请重试。")
        }
    }
}

// MARK: - 从当前空间选择普通照片 Sheet

private struct VaultFacadePhotoPickerSheet: View {
    @ObservedObject var library: MediaLibraryViewModel
    let maxSelectionCount: Int
    let onConfirm: ([VaultItem]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs: [UUID] = []

    private var candidateItems: [VaultItem] {
        library.items.filter { item in
            (item.mediaKind == .photo || item.mediaKind == .livePhoto)
                && !item.isStrongProtected
                && !item.isInTrash
        }
    }

    private let columns = [
        GridItem(.adaptive(minimum: 100, maximum: 150), spacing: 4)
    ]

    var body: some View {
        NavigationStack {
            Group {
                if candidateItems.isEmpty {
                    ContentUnavailableView(
                        String(localized: "当前空间暂无可选照片"),
                        systemImage: "photo.on.rectangle.angled",
                        description: Text(String(localized: "仅支持选择当前空间中未移入回收站的普通照片与实况照片。"))
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(candidateItems, id: \.id) { item in
                                let selectedIndex = selectedIDs.firstIndex(of: item.id)
                                let isSelected = selectedIndex != nil
                                let isDisabled = !isSelected && selectedIDs.count >= maxSelectionCount

                                Button {
                                    toggleSelection(item.id)
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        MediaThumbnailView(item: item)
                                            .opacity(isDisabled ? 0.45 : 1.0)

                                        if let selectedIndex {
                                            Text("\(selectedIndex + 1)")
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(.white)
                                                .frame(width: 24, height: 24)
                                                .background(Color.accentColor, in: Circle())
                                                .overlay {
                                                    Circle().stroke(.white, lineWidth: 1.5)
                                                }
                                                .padding(6)
                                        } else {
                                            Circle()
                                                .stroke(.white.opacity(0.85), lineWidth: 1.5)
                                                .background(Circle().fill(.black.opacity(0.22)))
                                                .frame(width: 24, height: 24)
                                                .padding(6)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isDisabled)
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .navigationTitle(
                String.localizedStringWithFormat(
                    String(localized: "选择照片（%1$lld / %2$lld）"),
                    selectedIDs.count,
                    maxSelectionCount
                )
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "添加")) {
                        let byID = Dictionary(uniqueKeysWithValues: candidateItems.map { ($0.id, $0) })
                        let ordered = selectedIDs.compactMap { byID[$0] }
                        dismiss()
                        onConfirm(ordered)
                    }
                    .disabled(selectedIDs.isEmpty)
                }
            }
        }
    }

    private func toggleSelection(_ id: UUID) {
        if let idx = selectedIDs.firstIndex(of: id) {
            selectedIDs.remove(at: idx)
        } else if selectedIDs.count < maxSelectionCount {
            selectedIDs.append(id)
        }
    }
}

// MARK: - 单张照片裁剪与调整位置编辑器

private struct WidgetFacadeCropView: View {
    let albumID: UUID
    let photoItem: WidgetFacadePhotoItem
    let onConfirm: (WidgetFacadePhotoItem) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var sourceImage: UIImage?
    @State private var scale: CGFloat
    @State private var accumulatedScale: CGFloat
    @State private var normalizedOffset: CGSize
    @State private var accumulatedNormalizedOffset: CGSize
    @State private var isSaving = false

    private let minScale: CGFloat = 1.0
    private let maxScale: CGFloat = 4.0
    private let mediumAspectRatio: CGFloat = 2.1

    init(
        albumID: UUID,
        photoItem: WidgetFacadePhotoItem,
        onConfirm: @escaping (WidgetFacadePhotoItem) -> Void
    ) {
        self.albumID = albumID
        self.photoItem = photoItem
        self.onConfirm = onConfirm
        let clampedScale = max(1.0, min(4.0, CGFloat(photoItem.cropScale)))
        _scale = State(initialValue: clampedScale)
        _accumulatedScale = State(initialValue: clampedScale)
        let initialOffset = CGSize(width: photoItem.cropOffsetX, height: photoItem.cropOffsetY)
        _normalizedOffset = State(initialValue: initialOffset)
        _accumulatedNormalizedOffset = State(initialValue: initialOffset)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let cropSide = max(160, min(proxy.size.width - 40, proxy.size.height - 170))
                let mediumHeight = cropSide / mediumAspectRatio

                ZStack {
                    Color.black.ignoresSafeArea()

                    if let sourceImage {
                        let baseSize = WidgetFacadeImageProcessor.aspectFillSize(
                            for: sourceImage.size,
                            inSquareSide: cropSide
                        )
                        let clampedOffset = WidgetFacadeImageProcessor.clampedNormalizedOffset(
                            normalizedOffset,
                            imageSize: sourceImage.size,
                            scale: scale
                        )

                        Image(uiImage: sourceImage)
                            .resizable()
                            .frame(width: baseSize.width * scale, height: baseSize.height * scale)
                            .offset(
                                x: clampedOffset.width * cropSide,
                                y: clampedOffset.height * cropSide
                            )
                            .frame(width: cropSide, height: cropSide)
                            .clipped()
                            .contentShape(Rectangle())
                            .gesture(
                                dragGesture(cropSide: cropSide, imageSize: sourceImage.size)
                                    .simultaneously(with: magnificationGesture(imageSize: sourceImage.size))
                            )

                        // 裁切框外遮罩与参考线
                        ZStack {
                            // 1:1 小组件参考框
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(.white, lineWidth: 2)
                                .frame(width: cropSide, height: cropSide)

                            // 2.1:1 中组件横向构图参考框
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(
                                    Color.white.opacity(0.75),
                                    style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])
                                )
                                .frame(width: cropSide, height: mediumHeight)
                                .overlay(alignment: .topTrailing) {
                                    Text(String(localized: "横向比例"))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(.black.opacity(0.5), in: Capsule())
                                        .padding(6)
                                }
                        }
                        .allowsHitTesting(false)
                    } else {
                        ProgressView()
                            .tint(.white)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    VStack(spacing: 12) {
                        Text(String(localized: "拖动或缩放调整画面；外框为方形比例，虚线框为横向比例。"))
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        #if targetEnvironment(macCatalyst)
                        if let sourceImage {
                            HStack(spacing: 10) {
                                Image(systemName: "minus.magnifyingglass")
                                    .foregroundStyle(.white.opacity(0.8))
                                Slider(
                                    value: Binding(
                                        get: { Double(scale) },
                                        set: { newValue in
                                            let nextScale = max(minScale, min(maxScale, CGFloat(newValue)))
                                            scale = nextScale
                                            accumulatedScale = nextScale
                                            normalizedOffset = WidgetFacadeImageProcessor.clampedNormalizedOffset(
                                                normalizedOffset,
                                                imageSize: sourceImage.size,
                                                scale: nextScale
                                            )
                                            accumulatedNormalizedOffset = normalizedOffset
                                        }
                                    ),
                                    in: Double(minScale)...Double(maxScale)
                                )
                                .frame(maxWidth: 220)
                                Image(systemName: "plus.magnifyingglass")
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                            .padding(.horizontal, 24)
                        }
                        #endif

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                scale = 1.0
                                accumulatedScale = 1.0
                                normalizedOffset = .zero
                                accumulatedNormalizedOffset = .zero
                            }
                        } label: {
                            Label(String(localized: "重置"), systemImage: "arrow.counterclockwise")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .disabled(isSaving)
                    }
                    .padding(.bottom, 22)
                }
            }
            .navigationTitle(String(localized: "比例"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(Color.black.opacity(0.85), for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "取消")) {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "完成")) {
                        commitCrop()
                    }
                    .disabled(sourceImage == nil || isSaving)
                }
            }
        }
        .task {
            let targetAlbumID = albumID
            let filename = photoItem.sourceFilename
            let loaded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let url = WidgetFacadeStore.photoSourceFileURL(albumID: targetAlbumID, filename: filename),
                      let data = try? Data(contentsOf: url) else {
                    return nil
                }
                return UIImage(data: data)
            }.value
            sourceImage = loaded
        }
    }

    private func dragGesture(cropSide: CGFloat, imageSize: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                let candidate = CGSize(
                    width: accumulatedNormalizedOffset.width + value.translation.width / cropSide,
                    height: accumulatedNormalizedOffset.height + value.translation.height / cropSide
                )
                normalizedOffset = WidgetFacadeImageProcessor.clampedNormalizedOffset(
                    candidate,
                    imageSize: imageSize,
                    scale: scale
                )
            }
            .onEnded { _ in
                accumulatedNormalizedOffset = normalizedOffset
            }
    }

    private func magnificationGesture(imageSize: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                let nextScale = max(minScale, min(maxScale, accumulatedScale * value))
                scale = nextScale
                normalizedOffset = WidgetFacadeImageProcessor.clampedNormalizedOffset(
                    normalizedOffset,
                    imageSize: imageSize,
                    scale: nextScale
                )
            }
            .onEnded { _ in
                accumulatedScale = scale
                accumulatedNormalizedOffset = normalizedOffset
            }
    }

    private func commitCrop() {
        guard let sourceImage else { return }
        isSaving = true
        let clampedOffset = WidgetFacadeImageProcessor.clampedNormalizedOffset(
            normalizedOffset,
            imageSize: sourceImage.size,
            scale: scale
        )
        let finalScale = Double(scale)
        let finalOffsetX = Double(clampedOffset.width)
        let finalOffsetY = Double(clampedOffset.height)
        let targetAlbumID = albumID
        let originalItem = photoItem

        Task {
            let updatedItem = await Task.detached(priority: .userInitiated) { () -> WidgetFacadePhotoItem? in
                guard let renderedData = WidgetFacadeImageProcessor.renderDisplayJPEGData(
                    from: sourceImage,
                    cropScale: finalScale,
                    cropOffsetX: finalOffsetX,
                    cropOffsetY: finalOffsetY
                ),
                      let directoryURL = try? WidgetFacadeStore.ensureAlbumDirectoryURL(for: targetAlbumID) else {
                    return nil
                }
                let displayURL = directoryURL.appendingPathComponent(originalItem.displayFilename, isDirectory: false)
                do {
                    try WidgetFacadeImageProcessor.writeWidgetFile(data: renderedData, to: displayURL)
                } catch {
                    return nil
                }
                return WidgetFacadePhotoItem(
                    id: originalItem.id,
                    sourceFilename: originalItem.sourceFilename,
                    displayFilename: originalItem.displayFilename,
                    cropScale: finalScale,
                    cropOffsetX: finalOffsetX,
                    cropOffsetY: finalOffsetY
                )
            }.value

            isSaving = false
            if let updatedItem {
                onConfirm(updatedItem)
            }
            dismiss()
        }
    }
}

// MARK: - 后台图像处理管道（去 EXIF/GPS、缩放、裁剪渲染）

private nonisolated struct WidgetFacadeImageImportResult: Sendable {
    let addedItems: [WidgetFacadePhotoItem]
    let errorMessage: String?
}

private nonisolated enum WidgetFacadeImageProcessor {
    static let maxSourceLongEdge: CGFloat = 1440
    static let displayOutputSide: CGFloat = 960

    static func importImages(
        fromRawData rawDatas: [Data],
        intoAlbumID albumID: UUID
    ) -> WidgetFacadeImageImportResult {
        guard let directoryURL = try? WidgetFacadeStore.ensureAlbumDirectoryURL(for: albumID) else {
            return WidgetFacadeImageImportResult(
                addedItems: [],
                errorMessage: String(localized: "无法访问小组件共享存储空间，请重试。")
            )
        }

        var added: [WidgetFacadePhotoItem] = []
        for rawData in rawDatas {
            guard let normalizedImage = decodeAndNormalizeSourceImage(from: rawData),
                  let strippedSourceJPEG = normalizedImage.jpegData(compressionQuality: 0.86),
                  let displayJPEG = renderDisplayJPEGData(
                      from: normalizedImage,
                      cropScale: 1.0,
                      cropOffsetX: 0.0,
                      cropOffsetY: 0.0
                  ) else {
                continue
            }

            let photoID = UUID()
            let sourceFilename = WidgetFacadePhotoItem.makeSourceFilename(for: photoID)
            let displayFilename = WidgetFacadePhotoItem.makeDisplayFilename(for: photoID)
            let sourceURL = directoryURL.appendingPathComponent(sourceFilename, isDirectory: false)
            let displayURL = directoryURL.appendingPathComponent(displayFilename, isDirectory: false)

            do {
                try writeWidgetFile(data: strippedSourceJPEG, to: sourceURL)
                try writeWidgetFile(data: displayJPEG, to: displayURL)
                added.append(
                    WidgetFacadePhotoItem(
                        id: photoID,
                        sourceFilename: sourceFilename,
                        displayFilename: displayFilename,
                        cropScale: 1.0,
                        cropOffsetX: 0.0,
                        cropOffsetY: 0.0
                    )
                )
            } catch {
                try? FileManager.default.removeItem(at: sourceURL)
                try? FileManager.default.removeItem(at: displayURL)
            }
        }

        return WidgetFacadeImageImportResult(addedItems: added, errorMessage: nil)
    }

    /// 使用 ImageIO 下采样并按 EXIF 方向矫正后重新绘制为干净的位图，彻底剥离 EXIF / GPS 元数据。
    static func decodeAndNormalizeSourceImage(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxSourceLongEdge)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let targetSize = CGSize(width: cgImage.width, height: cgImage.height)
        guard targetSize.width > 0, targetSize.height > 0 else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            UIImage(cgImage: cgImage, scale: 1, orientation: .up)
                .draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    static func aspectFillSize(for imageSize: CGSize, inSquareSide side: CGFloat) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGSize(width: side, height: side)
        }
        let fillScale = max(side / imageSize.width, side / imageSize.height)
        return CGSize(width: imageSize.width * fillScale, height: imageSize.height * fillScale)
    }

    static func clampedNormalizedOffset(
        _ offset: CGSize,
        imageSize: CGSize,
        scale: CGFloat
    ) -> CGSize {
        let clampedScale = max(1.0, min(4.0, scale))
        let unitBase = aspectFillSize(for: imageSize, inSquareSide: 1.0)
        let maxX = max(0, (unitBase.width * clampedScale - 1.0) / 2.0)
        let maxY = max(0, (unitBase.height * clampedScale - 1.0) / 2.0)
        return CGSize(
            width: min(maxX, max(-maxX, offset.width)),
            height: min(maxY, max(-maxY, offset.height))
        )
    }

    static func renderDisplayJPEGData(
        from sourceImage: UIImage,
        cropScale: Double,
        cropOffsetX: Double,
        cropOffsetY: Double
    ) -> Data? {
        let side = displayOutputSide
        let scale = max(1.0, min(4.0, CGFloat(cropScale)))
        let clampedOffset = clampedNormalizedOffset(
            CGSize(width: cropOffsetX, height: cropOffsetY),
            imageSize: sourceImage.size,
            scale: scale
        )
        let baseSize = aspectFillSize(for: sourceImage.size, inSquareSide: side)
        let drawSize = CGSize(width: baseSize.width * scale, height: baseSize.height * scale)
        let drawOrigin = CGPoint(
            x: (side - drawSize.width) / 2.0 + clampedOffset.width * side,
            y: (side - drawSize.height) / 2.0 + clampedOffset.height * side
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let output = renderer.image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: CGSize(width: side, height: side)))
            sourceImage.draw(in: CGRect(origin: drawOrigin, size: drawSize))
        }
        return output.jpegData(compressionQuality: 0.85)
    }

    static func loadThumbnail(from url: URL, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    static func writeWidgetFile(data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(resourceValues)
    }
}
