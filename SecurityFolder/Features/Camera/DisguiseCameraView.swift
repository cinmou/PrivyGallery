#if !targetEnvironment(macCatalyst)
import AVFoundation
import AVKit
import ImageIO
import Photos
import SwiftUI
import UIKit

/// 深度相机伪装主界面：复用 `VaultCameraController` 提供完整拍照录像体验，
/// 拍摄结果写入系统相册，快速连点顶部模式标题 3 次切入应用锁定解锁页。
struct DisguiseCameraView: View {
    @ObservedObject var session: AppSessionViewModel

    @AppStorage(AppSettingsKey.cameraDisguiseEnabled)
    private var cameraDisguiseEnabled = AppSettingsKey.defaultCameraDisguiseEnabled
    @StateObject private var controller = VaultCameraController(initialMode: .photo)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var capturedItems: [DisguiseCapturedItem] = []
    @State private var showingGallery = false
    @State private var showingShutterFlash = false
    @State private var focusIndicatorPoint: CGPoint?
    @State private var focusIndicatorToken = UUID()
    @State private var transientErrorBanner: String?
    @State private var isStartingCamera = false
    @State private var isRequestingPhotoPermission = false
    @State private var secretTapCount = 0
    @State private var lastSecretTapUptime: TimeInterval = 0

    private let maxSessionPreviewItems = 12

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch controller.authorizationState {
            case .authorized, .undetermined:
                cameraWorkspace
            case .denied:
                fallbackWorkspace {
                    permissionDeniedView
                }
            case .unavailable:
                fallbackWorkspace {
                    cameraUnavailableView
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .task {
            configureCaptureCallbacks()
            if scenePhase == .active {
                await startCameraIfNeeded()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task {
                    await startCameraIfNeeded()
                }
            } else if newPhase == .background || (!isRequestingPhotoPermission && controller.authorizationState == .authorized) {
                controller.stop(discardActiveRecording: true)
            }
        }
        .onDisappear {
            controller.stop(discardActiveRecording: true)
        }
        .onChange(of: controller.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            showErrorBanner(message)
            controller.errorMessage = nil
        }
        .fullScreenCover(isPresented: $showingGallery) {
            DisguiseCapturedGalleryView(items: capturedItems)
        }
    }

    // MARK: - Workspaces

    private var cameraWorkspace: some View {
        ZStack {
            DisguiseCameraPreviewView(
                session: controller.captureSession,
                onAttachLayer: { layer in
                    controller.attachPreviewLayer(layer)
                },
                onTapFocus: { layerPoint, viewPoint in
                    controller.focus(at: layerPoint)
                    showFocusIndicator(at: viewPoint)
                },
                onPinchBegan: {
                    controller.beginPinchZoom()
                },
                onPinchChanged: { scale in
                    controller.updatePinchZoom(scale: scale)
                }
            )
            .ignoresSafeArea()

            if let point = focusIndicatorPoint {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: 72, height: 72)
                    .position(point)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if showingShutterFlash {
                Color.black
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if controller.isInterrupted {
                interruptedOverlay
            }

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                statusBanners
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                Spacer()

                bottomControls
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
            }
        }
    }

    private func fallbackWorkspace<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            content()

            VStack {
                topBar
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                Spacer()
            }
        }
    }

    // MARK: - Controls

    private var topBar: some View {
        ZStack {
            if controller.mode == .video, controller.isRecording {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                    Text(Self.formattedDuration(controller.recordingDurationSeconds))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.red.opacity(0.85), in: Capsule())
            } else {
                Text(controller.mode.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.45), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleModeTitleTap()
                    }
            }

            HStack {
                if !cameraDisguiseEnabled, !controller.isRecording {
                    Button {
                        session.revealLockScreenFromDisguise()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel(String(localized: "返回"))
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }

                Spacer()

                if controller.authorizationState == .authorized,
                   controller.isFlashControlAvailable,
                   !controller.isRecording {
                    Button {
                        controller.cycleFlashMode()
                    } label: {
                        Image(systemName: controller.flashMode.systemImage)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(controller.flashMode == .on ? Color.yellow : .white)
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel(controller.flashMode.accessibilityLabel)
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }
            }
        }
    }

    @ViewBuilder
    private var statusBanners: some View {
        VStack(spacing: 8) {
            if controller.mode == .video, controller.isMicrophoneMutedByPermission {
                Label(String(localized: "未开启麦克风，将录制无声视频"), systemImage: "mic.slash")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: Capsule())
            }

            if let transientErrorBanner {
                Text(transientErrorBanner)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.red.opacity(0.85), in: Capsule())
            }
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 16) {
            if !controller.zoomPresets.isEmpty {
                zoomPresetBar
            }

            if !controller.isRecording {
                modeSwitcherBar
            }

            HStack {
                recentThumbnailSlot
                    .frame(width: 84, alignment: .leading)

                Spacer()

                shutterButton

                Spacer()

                HStack {
                    Spacer()
                    if controller.canSwitchCamera && !controller.isRecording {
                        Button {
                            controller.toggleCameraPosition()
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath.camera")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 48, height: 48)
                                .background(.white.opacity(0.18), in: Circle())
                        }
                        .accessibilityLabel(String(localized: "切换摄像头"))
                    }
                }
                .frame(width: 84, alignment: .trailing)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.black.opacity(0.45))
        )
    }

    private var zoomPresetBar: some View {
        let activeID = controller.activeZoomPresetID()
        return HStack(spacing: 10) {
            ForEach(controller.zoomPresets) { preset in
                let isSelected = preset.id == activeID
                Button {
                    controller.selectZoomPreset(preset)
                } label: {
                    Text(isSelected ? "\(preset.displayLabel)×" : preset.displayLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.yellow : .white)
                        .frame(minWidth: 36, minHeight: 36)
                        .background(
                            Circle()
                                .fill(isSelected ? .black.opacity(0.65) : .black.opacity(0.35))
                        )
                }
                .accessibilityLabel(
                    String.localizedStringWithFormat(
                        String(localized: "%@ 倍变焦"),
                        preset.displayLabel
                    )
                )
            }
        }
    }

    private var modeSwitcherBar: some View {
        HStack(spacing: 24) {
            ForEach(VaultCameraCaptureMode.allCases) { mode in
                let isSelected = controller.mode == mode
                Button {
                    controller.selectMode(mode)
                } label: {
                    Text(mode.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.yellow : .white.opacity(0.72))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
            }
        }
    }

    @ViewBuilder
    private var recentThumbnailSlot: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        if let latest = capturedItems.first, !controller.isRecording {
            Button {
                showingGallery = true
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    Image(uiImage: latest.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipShape(shape)

                    if case .video = latest.mediaKind {
                        Image(systemName: "video.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(4)
                            .background(.black.opacity(0.55), in: Circle())
                            .padding(3)
                    }
                }
                .overlay {
                    shape.strokeBorder(.white.opacity(0.75), lineWidth: 1.5)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "最近拍摄"))
        } else if !controller.isRecording {
            ZStack {
                shape
                    .fill(.white.opacity(0.14))
                    .frame(width: 48, height: 48)
                Image(systemName: "photo")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .overlay {
                shape.strokeBorder(.white.opacity(0.22), lineWidth: 1)
            }
            .accessibilityHidden(true)
        } else {
            Color.clear.frame(width: 48, height: 48)
        }
    }

    private var shutterButton: some View {
        Button {
            handleShutterTap()
        } label: {
            ZStack {
                Circle()
                    .stroke(.white, lineWidth: 4)
                    .frame(width: 74, height: 74)

                switch controller.mode {
                case .photo:
                    Circle()
                        .fill(.white)
                        .frame(width: 60, height: 60)
                case .video:
                    if controller.isRecording {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.red)
                            .frame(width: 30, height: 30)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 60, height: 60)
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: controller.isRecording)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: controller.mode)
        }
        .disabled(!controller.isSessionRunning)
        .accessibilityLabel(shutterAccessibilityLabel)
    }

    private var shutterAccessibilityLabel: String {
        switch controller.mode {
        case .photo:
            return String(localized: "拍照")
        case .video:
            return controller.isRecording ? String(localized: "停止录像") : String(localized: "开始录像")
        }
    }

    private var interruptedOverlay: some View {
        VStack(spacing: 10) {
            Image(systemName: "camera.metering.unknown")
                .font(.title2)
            Text(String(localized: "相机暂时不可用"))
                .font(.headline)
            Text(String(localized: "多任务分屏或系统占用结束后会自动恢复。"))
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.white)
        .padding(24)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(24)
    }

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.slash")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(String(localized: "需要相机权限"))
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Text(String(localized: "允许访问相机以拍照和录像。"))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            Button(String(localized: "前往设置")) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .padding()
    }

    private var cameraUnavailableView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.slash")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(String(localized: "当前设备不支持拍照"))
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding()
    }

    // MARK: - Actions & Capture Handling

    private func startCameraIfNeeded() async {
        guard !isStartingCamera, !controller.isSessionRunning else { return }
        isStartingCamera = true
        defer { isStartingCamera = false }
        await controller.start()
    }

    private func handleModeTitleTap() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastSecretTapUptime <= 0.45 {
            secretTapCount += 1
        } else {
            secretTapCount = 1
        }
        lastSecretTapUptime = now

        if secretTapCount >= 3 {
            secretTapCount = 0
            lastSecretTapUptime = 0
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            session.revealLockScreenFromDisguise()
        }
    }

    private func handleShutterTap() {
        switch controller.mode {
        case .photo:
            triggerShutterFeedback()
            controller.capturePhoto()
        case .video:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            controller.toggleVideoRecording()
        }
    }

    private func configureCaptureCallbacks() {
        controller.onPhotoCaptureResult = { result in
            switch result {
            case let .success((data, _, capturedAt)):
                Task {
                    await handleCapturedPhoto(data: data, capturedAt: capturedAt)
                }
            case .failure:
                break
            }
        }

        controller.onVideoCaptureResult = { result in
            switch result {
            case let .success((videoURL, capturedAt)):
                Task {
                    await handleCapturedVideo(at: videoURL, capturedAt: capturedAt)
                }
            case .failure:
                break
            }
        }
    }

    private func handleCapturedPhoto(data: Data, capturedAt: Date) async {
        let decoded = await Task.detached(priority: .userInitiated) {
            let thumbnail = Self.decodeImage(data: data, maxPixelSize: 200)
            let display = Self.decodeImage(data: data, maxPixelSize: 2048)
            return (thumbnail, display)
        }.value

        if let thumbnail = decoded.0, let display = decoded.1 {
            appendCapturedItem(
                DisguiseCapturedItem(
                    capturedAt: capturedAt,
                    thumbnail: thumbnail,
                    mediaKind: .photo(display)
                )
            )
        }

        guard await ensurePhotoLibraryAddAuthorization() else {
            showErrorBanner(String(localized: "未开启相册权限，无法保存到相册"))
            return
        }

        do {
            try await Self.savePhotoToSystemLibrary(data: data)
        } catch {
            showErrorBanner(String(localized: "保存失败，请重试"))
        }
    }

    private func handleCapturedVideo(at videoURL: URL, capturedAt: Date) async {
        defer {
            VaultCameraCaptureSupport.cleanupTemporaryFile(videoURL)
        }

        let preview = await Self.extractVideoPreview(at: videoURL)
        var insertedItemID: UUID?
        if let thumbnail = preview.thumbnail {
            let item = DisguiseCapturedItem(
                capturedAt: capturedAt,
                thumbnail: thumbnail,
                mediaKind: .video(
                    localIdentifier: nil,
                    thumbnail: thumbnail,
                    durationSeconds: preview.durationSeconds
                )
            )
            insertedItemID = item.id
            appendCapturedItem(item)
        }

        guard await ensurePhotoLibraryAddAuthorization() else {
            showErrorBanner(String(localized: "未开启相册权限，无法保存到相册"))
            return
        }

        do {
            let localIdentifier = try await Self.saveVideoToSystemLibrary(at: videoURL)
            if let insertedItemID,
               let localIdentifier,
               let index = capturedItems.firstIndex(where: { $0.id == insertedItemID }),
               case let .video(_, thumbnail, durationSeconds) = capturedItems[index].mediaKind {
                capturedItems[index] = DisguiseCapturedItem(
                    id: insertedItemID,
                    capturedAt: capturedAt,
                    thumbnail: thumbnail,
                    mediaKind: .video(
                        localIdentifier: localIdentifier,
                        thumbnail: thumbnail,
                        durationSeconds: durationSeconds
                    )
                )
            }
        } catch {
            showErrorBanner(String(localized: "保存失败，请重试"))
        }
    }

    private func appendCapturedItem(_ item: DisguiseCapturedItem) {
        capturedItems.insert(item, at: 0)
        if capturedItems.count > maxSessionPreviewItems {
            capturedItems.removeLast(capturedItems.count - maxSessionPreviewItems)
        }
    }

    private func ensurePhotoLibraryAddAuthorization() async -> Bool {
        let readWriteStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if readWriteStatus == .authorized || readWriteStatus == .limited {
            return true
        }

        let addOnlyStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch addOnlyStatus {
        case .authorized, .limited:
            return true
        case .notDetermined:
            isRequestingPhotoPermission = true
            defer { isRequestingPhotoPermission = false }
            let granted = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return granted == .authorized || granted == .limited
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func triggerShutterFeedback() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        guard !reduceMotion else { return }
        showingShutterFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            showingShutterFlash = false
        }
    }

    private func showFocusIndicator(at point: CGPoint) {
        let token = UUID()
        focusIndicatorToken = token
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            focusIndicatorPoint = point
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            guard focusIndicatorToken == token else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                focusIndicatorPoint = nil
            }
        }
    }

    private func showErrorBanner(_ message: String) {
        transientErrorBanner = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if transientErrorBanner == message {
                transientErrorBanner = nil
            }
        }
    }

    // MARK: - Background Media & Photo Library Helpers

    nonisolated private static func decodeImage(data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }

    nonisolated private static func extractVideoPreview(at url: URL) async -> (thumbnail: UIImage?, durationSeconds: TimeInterval) {
        let asset = AVURLAsset(url: url)
        let durationTime = try? await asset.load(.duration)
        let durationSeconds = max(0, durationTime.map(CMTimeGetSeconds).flatMap { $0.isFinite ? $0 : nil } ?? 0)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1200, height: 1200)

        let thumbnail: UIImage?
        if let cgImage = try? await generator.image(at: .zero).image {
            thumbnail = UIImage(cgImage: cgImage)
        } else {
            thumbnail = nil
        }
        return (thumbnail, durationSeconds)
    }

    nonisolated private static func savePhotoToSystemLibrary(data: Data) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
        }
    }

    nonisolated private static func saveVideoToSystemLibrary(at url: URL) async throws -> String? {
        let identifierBox = SendableIdentifierBox()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            identifierBox.value = request?.placeholderForCreatedAsset?.localIdentifier
        }
        return identifierBox.value
    }

    static func formattedDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

// MARK: - Captured Preview Models & Fullscreen Viewer

nonisolated private final class SendableIdentifierBox: @unchecked Sendable {
    var value: String?
}

private struct DisguiseCapturedItem: Identifiable {
    enum MediaKind {
        case photo(UIImage)
        case video(localIdentifier: String?, thumbnail: UIImage, durationSeconds: TimeInterval)
    }

    let id: UUID
    let capturedAt: Date
    let thumbnail: UIImage
    let mediaKind: MediaKind

    init(id: UUID = UUID(), capturedAt: Date, thumbnail: UIImage, mediaKind: MediaKind) {
        self.id = id
        self.capturedAt = capturedAt
        self.thumbnail = thumbnail
        self.mediaKind = mediaKind
    }
}

private struct DisguiseCapturedGalleryView: View {
    let items: [DisguiseCapturedItem]

    @Environment(\.dismiss) private var dismiss
    @State private var selectedIndex = 0
    @State private var dragOffsetY: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !items.isEmpty {
                TabView(selection: $selectedIndex) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        DisguiseCapturedItemPage(item: item)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .offset(y: dragOffsetY)
                .gesture(
                    DragGesture(minimumDistance: 20)
                        .onChanged { value in
                            if value.translation.height > 0,
                               abs(value.translation.height) > abs(value.translation.width) {
                                dragOffsetY = value.translation.height
                            }
                        }
                        .onEnded { value in
                            if value.translation.height > 90 {
                                dismiss()
                            } else {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    dragOffsetY = 0
                                }
                            }
                        }
                )
            }

            VStack {
                ZStack {
                    if !items.isEmpty {
                        Text("\(selectedIndex + 1) / \(items.count)")
                            .font(.subheadline.monospacedDigit().weight(.medium))
                            .foregroundStyle(.white)
                    }

                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.backward")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        .accessibilityLabel(String(localized: "返回"))

                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
    }
}

private struct DisguiseCapturedItemPage: View {
    let item: DisguiseCapturedItem

    @State private var player: AVPlayer?
    @State private var isLoadingVideo = false

    var body: some View {
        ZStack {
            switch item.mediaKind {
            case let .photo(image):
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case let .video(localIdentifier, thumbnail, durationSeconds):
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    ZStack {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if canPlayFromPhotoLibrary(localIdentifier: localIdentifier) {
                            Button {
                                loadVideoPlayer(localIdentifier: localIdentifier)
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(.black.opacity(0.55))
                                        .frame(width: 64, height: 64)
                                    if isLoadingVideo {
                                        ProgressView()
                                            .tint(.white)
                                    } else {
                                        Image(systemName: "play.fill")
                                            .font(.title2)
                                            .foregroundStyle(.white)
                                            .offset(x: 2)
                                    }
                                }
                            }
                            .disabled(isLoadingVideo)
                            .accessibilityLabel(String(localized: "播放视频"))
                        }

                        if durationSeconds > 0 {
                            VStack {
                                Spacer()
                                Text(DisguiseCameraView.formattedDuration(durationSeconds))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(.black.opacity(0.55), in: Capsule())
                                    .padding(.bottom, 28)
                            }
                        }
                    }
                }
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func canPlayFromPhotoLibrary(localIdentifier: String?) -> Bool {
        guard localIdentifier != nil else { return false }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    private func loadVideoPlayer(localIdentifier: String?) {
        guard let localIdentifier, !isLoadingVideo else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = assets.firstObject else { return }

        isLoadingVideo = true
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat

        PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
            Task { @MainActor in
                isLoadingVideo = false
                guard let playerItem else { return }
                let newPlayer = AVPlayer(playerItem: playerItem)
                player = newPlayer
                newPlayer.play()
            }
        }
    }
}

// MARK: - Camera Preview Representable

private struct DisguiseCameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let onAttachLayer: (AVCaptureVideoPreviewLayer) -> Void
    let onTapFocus: (_ layerPoint: CGPoint, _ viewPoint: CGPoint) -> Void
    let onPinchBegan: () -> Void
    let onPinchChanged: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTapFocus: onTapFocus,
            onPinchBegan: onPinchBegan,
            onPinchChanged: onPinchChanged
        )
    }

    func makeUIView(context: Context) -> DisguiseCameraPreviewContainerView {
        let view = DisguiseCameraPreviewContainerView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        onAttachLayer(view.previewLayer)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ uiView: DisguiseCameraPreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
            onAttachLayer(uiView.previewLayer)
        }
        context.coordinator.onTapFocus = onTapFocus
        context.coordinator.onPinchBegan = onPinchBegan
        context.coordinator.onPinchChanged = onPinchChanged
    }

    final class Coordinator: NSObject {
        var onTapFocus: (_ layerPoint: CGPoint, _ viewPoint: CGPoint) -> Void
        var onPinchBegan: () -> Void
        var onPinchChanged: (CGFloat) -> Void

        init(
            onTapFocus: @escaping (_ layerPoint: CGPoint, _ viewPoint: CGPoint) -> Void,
            onPinchBegan: @escaping () -> Void,
            onPinchChanged: @escaping (CGFloat) -> Void
        ) {
            self.onTapFocus = onTapFocus
            self.onPinchBegan = onPinchBegan
            self.onPinchChanged = onPinchChanged
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let view = recognizer.view as? DisguiseCameraPreviewContainerView else {
                return
            }
            let point = recognizer.location(in: view)
            onTapFocus(point, point)
        }

        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                onPinchBegan()
            case .changed:
                onPinchChanged(recognizer.scale)
            default:
                break
            }
        }
    }
}

private final class DisguiseCameraPreviewContainerView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}
#endif
