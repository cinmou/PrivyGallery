#if !targetEnvironment(macCatalyst)
import AVFoundation
import SwiftUI
import UIKit

struct VaultCameraSheetView: View {
    @ObservedObject var viewModel: MediaLibraryViewModel
    let targetAlbumID: UUID?
    let initialMode: VaultCameraCaptureMode
    let onDismiss: () -> Void
    let onOpenMembership: () -> Void

    @StateObject private var controller: VaultCameraController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var autoLockToken = UUID()
    @State private var savedCount = 0
    @State private var pendingSaveCount = 0
    @State private var hasReservedVideoQuota = false
    @State private var showingShutterFlash = false
    @State private var focusIndicatorPoint: CGPoint?
    @State private var focusIndicatorToken = UUID()
    @State private var showingQuotaAlert = false
    @State private var transientErrorBanner: String?

    init(
        viewModel: MediaLibraryViewModel,
        targetAlbumID: UUID?,
        initialMode: VaultCameraCaptureMode,
        onDismiss: @escaping () -> Void,
        onOpenMembership: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.targetAlbumID = targetAlbumID
        self.initialMode = initialMode
        self.onDismiss = onDismiss
        self.onOpenMembership = onOpenMembership
        _controller = StateObject(wrappedValue: VaultCameraController(initialMode: initialMode))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch controller.authorizationState {
            case .authorized, .undetermined:
                cameraWorkspace
            case .denied:
                permissionDeniedView
            case .unavailable:
                cameraUnavailableView
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .task {
            configureCaptureCallbacks()
            setAutoLockSuspended(true)
            await controller.start()
        }
        .onDisappear {
            if hasReservedVideoQuota {
                hasReservedVideoQuota = false
                viewModel.releaseReservedCaptureQuotaSlot()
            }
            controller.stop(discardActiveRecording: false)
            setAutoLockSuspended(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaultDidLock)) { _ in
            if hasReservedVideoQuota {
                hasReservedVideoQuota = false
                viewModel.releaseReservedCaptureQuotaSlot()
            }
            controller.stop(discardActiveRecording: true)
            setAutoLockSuspended(false)
            VaultCameraCaptureSupport.cleanupAllTemporaryDirectories()
            onDismiss()
        }
        .onChange(of: controller.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            showErrorBanner(message)
            controller.errorMessage = nil
        }
        .alert(String(localized: "已达导入上限"), isPresented: $showingQuotaAlert) {
            Button(String(localized: "查看会员")) {
                controller.stop(discardActiveRecording: false)
                onDismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    onOpenMembership()
                }
            }
            Button(String(localized: "知道了"), role: .cancel) {}
        } message: {
            if savedCount > 0 {
                Text(
                    String.localizedStringWithFormat(
                        String(localized: "普通用户最多保存 %lld 个照片和视频。刚才已拍摄的项目已安全保存到当前空间。"),
                        Int64(SharedImportConstants.freeMediaLimit)
                    )
                )
            } else {
                Text(
                    String.localizedStringWithFormat(
                        String(localized: "普通用户最多保存 %lld 个照片和视频，开通完整版后可无限制拍摄和导入。"),
                        Int64(SharedImportConstants.freeMediaLimit)
                    )
                )
            }
        }
    }

    private var cameraWorkspace: some View {
        ZStack {
            VaultCameraPreviewView(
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

    private var topBar: some View {
        ZStack {
            // Center status: recording timer or target album indicator.
            if controller.mode == .video, controller.isRecording {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                    Text(formattedRecordingDuration(controller.recordingDurationSeconds))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.red.opacity(0.85), in: Capsule())
            } else if let targetBadge = targetAlbumBadge {
                Label(targetBadge.title, systemImage: targetBadge.systemImage)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule())
                    .frame(maxWidth: 200)
            }

            HStack {
                if !controller.isRecording {
                    if savedCount > 0 || pendingSaveCount > 0 {
                        Button {
                            onDismiss()
                        } label: {
                            Text(String(localized: "完成"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(Color.yellow, in: Capsule())
                        }
                    } else {
                        Button {
                            onDismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        .accessibilityLabel(String(localized: "关闭"))
                    }
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }

                Spacer()

                if controller.isFlashControlAvailable && !controller.isRecording {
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
                savedCounterSlot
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
    private var savedCounterSlot: some View {
        if savedCount > 0 || pendingSaveCount > 0 {
            HStack(spacing: 6) {
                if pendingSaveCount > 0 {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: "lock.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.yellow)
                }
                Text("\(savedCount)")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(.white.opacity(0.18), in: Capsule())
            .accessibilityLabel(
                String.localizedStringWithFormat(
                    String(localized: "本次已加密保存 %lld 项"),
                    Int64(savedCount)
                )
            )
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
            Text(String(localized: "允许访问相机后，拍摄的照片和视频会直接加密保存到当前空间，不经过系统图库。"))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            HStack(spacing: 12) {
                Button(String(localized: "关闭")) {
                    onDismiss()
                }
                .buttonStyle(.bordered)

                Button(String(localized: "前往设置")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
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
            Button(String(localized: "关闭")) {
                onDismiss()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    private var targetAlbumBadge: (title: String, systemImage: String)? {
        guard let targetAlbumID, let album = viewModel.album(for: targetAlbumID) else { return nil }
        switch album.kind {
        case .secureLibrary, .secureCustom:
            return (album.displayName, "lock.shield.fill")
        case .custom:
            return (album.displayName, "rectangle.stack")
        default:
            return nil
        }
    }

    // MARK: - Actions & Callbacks

    private func handleShutterTap() {
        switch controller.mode {
        case .photo:
            guard viewModel.reserveCaptureQuotaSlot() else {
                showingQuotaAlert = true
                return
            }
            pendingSaveCount += 1
            triggerShutterFeedback()
            controller.capturePhoto()

        case .video:
            if controller.isRecording {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                controller.toggleVideoRecording()
            } else {
                guard viewModel.reserveCaptureQuotaSlot() else {
                    showingQuotaAlert = true
                    return
                }
                hasReservedVideoQuota = true
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                controller.toggleVideoRecording()
            }
        }
    }

    private func configureCaptureCallbacks() {
        controller.onPhotoCaptureResult = { result in
            switch result {
            case let .success((data, fileExtension, capturedAt)):
                Task {
                    let success = await viewModel.importCapturedPhoto(
                        data: data,
                        fileExtension: fileExtension,
                        capturedAt: capturedAt,
                        directlyInto: targetAlbumID,
                        consumingReservedQuota: true
                    )
                    pendingSaveCount = max(0, pendingSaveCount - 1)
                    if success {
                        savedCount += 1
                    } else if let error = viewModel.lastErrorMessage {
                        showErrorBanner(error)
                        viewModel.dismissError()
                    }
                }
            case .failure:
                pendingSaveCount = max(0, pendingSaveCount - 1)
                viewModel.releaseReservedCaptureQuotaSlot()
            }
        }

        controller.onVideoCaptureResult = { result in
            let consumedQuota = hasReservedVideoQuota
            hasReservedVideoQuota = false

            switch result {
            case let .success((videoURL, capturedAt)):
                pendingSaveCount += 1
                Task {
                    let success = await viewModel.importCapturedVideo(
                        at: videoURL,
                        capturedAt: capturedAt,
                        directlyInto: targetAlbumID,
                        consumingReservedQuota: consumedQuota
                    )
                    pendingSaveCount = max(0, pendingSaveCount - 1)
                    if success {
                        savedCount += 1
                    } else if let error = viewModel.lastErrorMessage {
                        showErrorBanner(error)
                        viewModel.dismissError()
                    }
                }
            case .failure:
                if consumedQuota {
                    viewModel.releaseReservedCaptureQuotaSlot()
                }
            }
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

    private func setAutoLockSuspended(_ suspended: Bool) {
        NotificationCenter.default.post(
            name: .vaultAutoLockSuspensionDidChange,
            object: nil,
            userInfo: [
                "token": autoLockToken,
                "suspended": suspended
            ]
        )
    }

    private func formattedRecordingDuration(_ seconds: TimeInterval) -> String {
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

private struct VaultCameraPreviewView: UIViewRepresentable {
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

    func makeUIView(context: Context) -> CameraPreviewContainerView {
        let view = CameraPreviewContainerView()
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

    func updateUIView(_ uiView: CameraPreviewContainerView, context: Context) {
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
            guard recognizer.state == .ended, let view = recognizer.view as? CameraPreviewContainerView else { return }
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

private final class CameraPreviewContainerView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}
#endif
