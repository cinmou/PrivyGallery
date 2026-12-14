import AVFoundation
import Combine
import Foundation
import UIKit

enum VaultCameraCaptureMode: String, CaseIterable, Identifiable, Sendable {
    case photo
    case video

    var id: String { rawValue }

    var title: String {
        switch self {
        case .photo: return String(localized: "照片")
        case .video: return String(localized: "视频")
        }
    }
}

enum VaultCameraFlashMode: String, CaseIterable, Sendable {
    case auto
    case on
    case off

    var next: VaultCameraFlashMode {
        switch self {
        case .auto: return .on
        case .on: return .off
        case .off: return .auto
        }
    }

    var systemImage: String {
        switch self {
        case .auto: return "bolt.badge.automatic.fill"
        case .on: return "bolt.fill"
        case .off: return "bolt.slash.fill"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .auto: return String(localized: "闪光灯：自动")
        case .on: return String(localized: "闪光灯：开启")
        case .off: return String(localized: "闪光灯：关闭")
        }
    }

    #if !targetEnvironment(macCatalyst)
    nonisolated var avFlashMode: AVCaptureDevice.FlashMode {
        switch self {
        case .auto: return .auto
        case .on: return .on
        case .off: return .off
        }
    }

    nonisolated var avTorchMode: AVCaptureDevice.TorchMode {
        switch self {
        case .auto: return .auto
        case .on: return .on
        case .off: return .off
        }
    }
    #endif
}

struct VaultCameraZoomPreset: Identifiable, Equatable, Sendable {
    let id: String
    let displayLabel: String
    let deviceZoomFactor: CGFloat
    let displayZoomMultiplier: CGFloat
}

enum VaultCameraCaptureSupport {
    nonisolated static let stagingDirectoryName = "CameraCaptureImport"

    static var isCameraAvailable: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return UIImagePickerController.isSourceTypeAvailable(.camera)
        #endif
    }

    nonisolated static var stagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(stagingDirectoryName, isDirectory: true)
    }

    nonisolated static func makeTemporaryVideoURL() throws -> URL {
        let fileManager = FileManager.default
        let dir = stagingDirectory
        if !fileManager.fileExists(atPath: dir.path(percentEncoded: false)) {
            try fileManager.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
        }
        return dir.appendingPathComponent("\(UUID().uuidString).mov")
    }

    nonisolated static func cleanupTemporaryFile(_ url: URL) {
        let fileManager = FileManager.default
        let stagingRoot = stagingDirectory.standardizedFileURL.path(percentEncoded: false)
        let rootPrefix = stagingRoot.hasSuffix("/") ? stagingRoot : stagingRoot + "/"
        let standardized = url.standardizedFileURL
        guard standardized.path(percentEncoded: false).hasPrefix(rootPrefix) else { return }
        try? fileManager.removeItem(at: standardized)
    }

    nonisolated static func cleanupAllTemporaryDirectories() {
        let fileManager = FileManager.default
        let dir = stagingDirectory
        if fileManager.fileExists(atPath: dir.path(percentEncoded: false)) {
            try? fileManager.removeItem(at: dir)
        }
    }

    nonisolated static func captureDisplayName(prefix: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "\(prefix)_\(formatter.string(from: date))"
    }
}

#if !targetEnvironment(macCatalyst)
enum VaultCameraAuthorizationState: Equatable {
    case undetermined
    case authorized
    case denied
    case unavailable
}

private struct UncheckedDeviceBox: @unchecked Sendable {
    let device: AVCaptureDevice
}

private struct CameraDeviceCapabilities: Sendable {
    let position: AVCaptureDevice.Position
    let minZoomFactor: CGFloat
    let maxZoomFactor: CGFloat
    let wideBaselineFactor: CGFloat
    let currentZoomFactor: CGFloat
    let zoomPresets: [VaultCameraZoomPreset]
    let hasFlash: Bool
    let hasTorch: Bool
    let canSwitchCamera: Bool
}

nonisolated private final class PhotoCaptureDelegateProxy: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let onPhotoData: (Result<(Data, String, Date), Error>) -> Void
    private let onComplete: (Int64) -> Void
    private let capturedAt = Date()

    init(
        onPhotoData: @escaping (Result<(Data, String, Date), Error>) -> Void,
        onComplete: @escaping (Int64) -> Void
    ) {
        self.onPhotoData = onPhotoData
        self.onComplete = onComplete
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error {
            onPhotoData(.failure(error))
            return
        }
        guard let data = photo.fileDataRepresentation(), !data.isEmpty else {
            onPhotoData(.failure(VaultFileStorageError.unreadableData))
            return
        }
        onPhotoData(.success((data, Self.fileExtension(for: data), capturedAt)))
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        onComplete(resolvedSettings.uniqueID)
    }

    private static func fileExtension(for data: Data) -> String {
        guard data.count >= 12 else { return "jpg" }
        // ISO Base Media File Format (HEIC/HEIF) starts with 4-byte size + "ftyp".
        if data[4] == 0x66, data[5] == 0x74, data[6] == 0x79, data[7] == 0x70 {
            return "heic"
        }
        return "jpg"
    }
}

nonisolated private final class VaultCameraSessionEngine: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let sessionQueue = DispatchQueue(label: "com.cinmouice.SecurityFolder.camera.session", qos: .userInitiated)

    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()

    private var currentPosition: AVCaptureDevice.Position = .back
    private var currentMode: VaultCameraCaptureMode = .photo
    private var isConfigured = false
    private var activePhotoDelegates: [Int64: PhotoCaptureDelegateProxy] = [:]
    private var activeRecordingStartedAt: Date?
    private var discardCurrentRecording = false

    var onDeviceUpdated: ((UncheckedDeviceBox, CameraDeviceCapabilities) -> Void)?
    var onSessionStateChanged: ((Bool) -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?
    var onPhotoCaptured: ((Result<(Data, String, Date), Error>) -> Void)?
    var onVideoCaptured: ((Result<(URL, Date), Error>) -> Void)?
    var onError: ((String) -> Void)?

    func configureAndStart(mode: VaultCameraCaptureMode, includeAudio: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentMode = mode
            self.configureSessionLocked(position: self.currentPosition, mode: mode, includeAudio: includeAudio)
            if self.isConfigured, !self.session.isRunning {
                self.session.startRunning()
                self.onSessionStateChanged?(self.session.isRunning)
            }
        }
    }

    func stop(discardActiveRecording: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.movieOutput.isRecording {
                self.discardCurrentRecording = discardActiveRecording
                self.movieOutput.stopRecording()
            }
            self.setTorchLocked(.off)
            if self.session.isRunning {
                self.session.stopRunning()
            }
            self.onSessionStateChanged?(false)
        }
    }

    func resumeIfConfigured() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
            self.onSessionStateChanged?(self.session.isRunning)
        }
    }

    func switchMode(to mode: VaultCameraCaptureMode, includeAudio: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, !self.movieOutput.isRecording else { return }
            self.currentMode = mode
            self.setTorchLocked(.off)
            self.configureSessionLocked(position: self.currentPosition, mode: mode, includeAudio: includeAudio)
        }
    }

    func attachAudioIfNeeded(includeAudio: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.currentMode == .video, !self.movieOutput.isRecording else { return }
            let hasAudio = self.audioInput != nil
            guard includeAudio != hasAudio else { return }
            self.configureSessionLocked(position: self.currentPosition, mode: .video, includeAudio: includeAudio)
        }
    }

    func toggleCameraPosition(includeAudio: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, !self.movieOutput.isRecording else { return }
            let nextPosition: AVCaptureDevice.Position = self.currentPosition == .back ? .front : .back
            guard Self.discoverVideoDevice(for: nextPosition) != nil else { return }
            self.setTorchLocked(.off)
            self.currentPosition = nextPosition
            self.configureSessionLocked(position: nextPosition, mode: self.currentMode, includeAudio: includeAudio)
        }
    }

    func setZoomFactor(_ factor: CGFloat, animated: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            let clamped = max(device.minAvailableVideoZoomFactor, min(factor, self.effectiveMaxZoom(for: device)))
            do {
                try device.lockForConfiguration()
                if animated {
                    device.ramp(toVideoZoomFactor: clamped, withRate: 14)
                } else {
                    device.cancelVideoZoomRamp()
                    device.videoZoomFactor = clamped
                }
                device.unlockForConfiguration()
            } catch {
                return
            }
        }
    }

    func focusAndExpose(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .autoExpose
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                device.unlockForConfiguration()
            } catch {
                return
            }
        }
    }

    func resetContinuousAutoFocusAndExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                let center = CGPoint(x: 0.5, y: 0.5)
                if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusPointOfInterest = center
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = center
                    device.exposureMode = .continuousAutoExposure
                }
                device.isSubjectAreaChangeMonitoringEnabled = false
                device.unlockForConfiguration()
            } catch {
                return
            }
        }
    }

    func capturePhoto(flashMode: VaultCameraFlashMode, rotationAngle: CGFloat?) {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.currentMode == .photo, self.session.isRunning else { return }
            if let connection = self.photoOutput.connection(with: .video) {
                if let rotationAngle, connection.isVideoRotationAngleSupported(rotationAngle) {
                    connection.videoRotationAngle = rotationAngle
                }
                if connection.isVideoMirroringSupported {
                    connection.isVideoMirrored = (self.currentPosition == .front)
                }
            }

            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }

            if self.photoOutput.supportedFlashModes.contains(flashMode.avFlashMode) {
                settings.flashMode = flashMode.avFlashMode
            }
            if self.photoOutput.maxPhotoQualityPrioritization.rawValue >= AVCapturePhotoOutput.QualityPrioritization.balanced.rawValue {
                settings.photoQualityPrioritization = .balanced
            } else {
                settings.photoQualityPrioritization = self.photoOutput.maxPhotoQualityPrioritization
            }

            let delegate = PhotoCaptureDelegateProxy(
                onPhotoData: { [weak self] result in
                    self?.onPhotoCaptured?(result)
                },
                onComplete: { [weak self] uniqueID in
                    self?.sessionQueue.async {
                        self?.activePhotoDelegates.removeValue(forKey: uniqueID)
                    }
                }
            )
            self.activePhotoDelegates[settings.uniqueID] = delegate
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    func startVideoRecording(flashMode: VaultCameraFlashMode, rotationAngle: CGFloat?) {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.currentMode == .video, self.session.isRunning,
                  !self.movieOutput.isRecording else { return }

            guard let outputURL = try? VaultCameraCaptureSupport.makeTemporaryVideoURL() else {
                self.onError?(String(localized: "无法准备录像临时文件。"))
                return
            }

            if let connection = self.movieOutput.connection(with: .video) {
                if let rotationAngle, connection.isVideoRotationAngleSupported(rotationAngle) {
                    connection.videoRotationAngle = rotationAngle
                }
                if connection.isVideoMirroringSupported {
                    connection.isVideoMirrored = (self.currentPosition == .front)
                }
                if connection.isVideoStabilizationSupported {
                    connection.preferredVideoStabilizationMode = .auto
                }
            }

            self.setTorchLocked(flashMode.avTorchMode)
            self.discardCurrentRecording = false
            self.activeRecordingStartedAt = Date()
            self.movieOutput.startRecording(to: outputURL, recordingDelegate: self)
            self.onRecordingStateChanged?(true)
        }
    }

    func stopVideoRecording(discard: Bool = false) {
        sessionQueue.async { [weak self] in
            guard let self, self.movieOutput.isRecording else { return }
            self.discardCurrentRecording = discard
            self.setTorchLocked(.off)
            self.movieOutput.stopRecording()
        }
    }

    // MARK: - AVCaptureFileOutputRecordingDelegate

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        sessionQueue.async { [weak self] in
            guard let self else {
                VaultCameraCaptureSupport.cleanupTemporaryFile(outputFileURL)
                return
            }
            self.setTorchLocked(.off)
            self.onRecordingStateChanged?(false)

            let startedAt = self.activeRecordingStartedAt ?? Date()
            self.activeRecordingStartedAt = nil

            if self.discardCurrentRecording {
                self.discardCurrentRecording = false
                VaultCameraCaptureSupport.cleanupTemporaryFile(outputFileURL)
                return
            }

            var recordingSucceeded = (error == nil)
            if let nsError = error as NSError?,
               let finished = nsError.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool {
                recordingSucceeded = finished
            }

            if recordingSucceeded {
                self.onVideoCaptured?(.success((outputFileURL, startedAt)))
            } else {
                VaultCameraCaptureSupport.cleanupTemporaryFile(outputFileURL)
                if let error {
                    self.onVideoCaptured?(.failure(error))
                }
            }
        }
    }

    // MARK: - Private Session Configuration

    private func configureSessionLocked(
        position: AVCaptureDevice.Position,
        mode: VaultCameraCaptureMode,
        includeAudio: Bool
    ) {
        guard let device = Self.discoverVideoDevice(for: position) else {
            onError?(String(localized: "当前设备没有可用的摄像头。"))
            return
        }

        // Only allow AVFoundation to take over the audio session when actually recording audio in video mode,
        // so opening photo mode does not interrupt the user's background music or podcasts.
        let shouldAttachAudio = (mode == .video && includeAudio)
        session.automaticallyConfiguresApplicationAudioSession = shouldAttachAudio

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        let targetPreset: AVCaptureSession.Preset = (mode == .photo) ? .photo : .high
        if session.canSetSessionPreset(targetPreset) {
            session.sessionPreset = targetPreset
        }

        // Swap video input if needed.
        if videoInput?.device.uniqueID != device.uniqueID {
            if let existing = videoInput {
                session.removeInput(existing)
                videoInput = nil
            }
            do {
                let newVideoInput = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(newVideoInput) {
                    session.addInput(newVideoInput)
                    videoInput = newVideoInput
                } else {
                    onError?(String(localized: "无法初始化摄像头输入。"))
                    return
                }
            } catch {
                onError?(error.localizedDescription)
                return
            }
        }

        // Attach or detach audio input according to mode & permission.
        if shouldAttachAudio {
            if audioInput == nil,
               let audioDevice = AVCaptureDevice.default(for: .audio),
               let newAudioInput = try? AVCaptureDeviceInput(device: audioDevice),
               session.canAddInput(newAudioInput) {
                session.addInput(newAudioInput)
                audioInput = newAudioInput
            }
        } else if let existingAudio = audioInput {
            session.removeInput(existingAudio)
            audioInput = nil
        }

        // Attach only the output needed for the active mode so photo/video presets never conflict.
        switch mode {
        case .photo:
            if session.outputs.contains(movieOutput) {
                session.removeOutput(movieOutput)
            }
            if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
                session.addOutput(photoOutput)
                photoOutput.maxPhotoQualityPrioritization = .balanced
            }
        case .video:
            if session.outputs.contains(photoOutput) {
                session.removeOutput(photoOutput)
            }
            if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
                session.addOutput(movieOutput)
            }
        }

        // Reset initial zoom to 1x wide lens (not 0.5x ultra-wide) whenever switching camera or first setup.
        let wideBaseline = Self.wideBaselineFactor(for: device)
        do {
            try device.lockForConfiguration()
            if !isConfigured || abs(device.videoZoomFactor - wideBaseline) < 0.01 || device.videoZoomFactor < device.minAvailableVideoZoomFactor {
                device.videoZoomFactor = min(max(wideBaseline, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            // Non-fatal; device keeps default configuration.
        }

        isConfigured = true

        let capabilities = makeCapabilities(for: device, position: position)
        onDeviceUpdated?(UncheckedDeviceBox(device: device), capabilities)
    }

    private func setTorchLocked(_ torchMode: AVCaptureDevice.TorchMode) {
        guard let device = videoInput?.device, device.hasTorch else { return }
        let targetMode: AVCaptureDevice.TorchMode = device.isTorchModeSupported(torchMode) ? torchMode : .off
        do {
            try device.lockForConfiguration()
            device.torchMode = targetMode
            device.unlockForConfiguration()
        } catch {
            return
        }
    }

    private func effectiveMaxZoom(for device: AVCaptureDevice) -> CGFloat {
        let baseline = Self.wideBaselineFactor(for: device)
        return min(device.maxAvailableVideoZoomFactor, baseline * 10.0)
    }

    private func makeCapabilities(for device: AVCaptureDevice, position: AVCaptureDevice.Position) -> CameraDeviceCapabilities {
        let baseline = Self.wideBaselineFactor(for: device)
        let maxZoom = effectiveMaxZoom(for: device)
        var presets: [VaultCameraZoomPreset] = []

        if position == .back {
            let hasUltraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
            if hasUltraWide, baseline > 1.1 {
                presets.append(
                    VaultCameraZoomPreset(
                        id: "0.5x",
                        displayLabel: ".5",
                        deviceZoomFactor: device.minAvailableVideoZoomFactor,
                        displayZoomMultiplier: 0.5
                    )
                )
            }
            presets.append(
                VaultCameraZoomPreset(
                    id: "1x",
                    displayLabel: "1",
                    deviceZoomFactor: baseline,
                    displayZoomMultiplier: 1.0
                )
            )
            let twoXFactor = baseline * 2.0
            if twoXFactor <= maxZoom {
                presets.append(
                    VaultCameraZoomPreset(
                        id: "2x",
                        displayLabel: "2",
                        deviceZoomFactor: twoXFactor,
                        displayZoomMultiplier: 2.0
                    )
                )
            }
            // Add native telephoto lens stop if the device has a dedicated >= 3x telephoto lens.
            if let teleSwitchFactor = device.virtualDeviceSwitchOverVideoZoomFactors.last?.doubleValue {
                let teleFactor = CGFloat(teleSwitchFactor)
                let multiplier = (teleFactor / baseline).rounded()
                if multiplier >= 3, teleFactor <= maxZoom {
                    let label = String(Int(multiplier))
                    presets.append(
                        VaultCameraZoomPreset(
                            id: "\(label)x",
                            displayLabel: label,
                            deviceZoomFactor: teleFactor,
                            displayZoomMultiplier: multiplier
                        )
                    )
                }
            }
        }

        let otherPosition: AVCaptureDevice.Position = (position == .back) ? .front : .back
        let canSwitch = Self.discoverVideoDevice(for: otherPosition) != nil

        return CameraDeviceCapabilities(
            position: position,
            minZoomFactor: device.minAvailableVideoZoomFactor,
            maxZoomFactor: maxZoom,
            wideBaselineFactor: baseline,
            currentZoomFactor: device.videoZoomFactor,
            zoomPresets: presets,
            hasFlash: device.hasFlash,
            hasTorch: device.hasTorch,
            canSwitchCamera: canSwitch
        )
    }

    private static func wideBaselineFactor(for device: AVCaptureDevice) -> CGFloat {
        let hasUltraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        guard hasUltraWide, let firstSwitch = device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue else {
            return 1.0
        }
        return max(1.0, CGFloat(firstSwitch))
    }

    private static func discoverVideoDevice(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType]
        switch position {
        case .back:
            types = [
                .builtInTripleCamera,
                .builtInDualWideCamera,
                .builtInDualCamera,
                .builtInWideAngleCamera
            ]
        case .front:
            types = [
                .builtInTrueDepthCamera,
                .builtInWideAngleCamera
            ]
        default:
            types = [.builtInWideAngleCamera]
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: position
        )
        return discovery.devices.first ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }
}

@MainActor
final class VaultCameraController: ObservableObject {
    @Published var mode: VaultCameraCaptureMode
    @Published var flashMode: VaultCameraFlashMode = .auto
    @Published private(set) var authorizationState: VaultCameraAuthorizationState = .undetermined
    @Published private(set) var isSessionRunning = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordingDurationSeconds: TimeInterval = 0
    @Published private(set) var isMicrophoneMutedByPermission = false
    @Published private(set) var isInterrupted = false
    @Published private(set) var zoomPresets: [VaultCameraZoomPreset] = []
    @Published private(set) var currentZoomFactor: CGFloat = 1.0
    @Published private(set) var currentDisplayZoomMultiplier: CGFloat = 1.0
    @Published private(set) var isFlashControlAvailable = false
    @Published private(set) var canSwitchCamera = false
    @Published var errorMessage: String?

    var onPhotoCaptureResult: ((Result<(Data, String, Date), Error>) -> Void)?
    var onVideoCaptureResult: ((Result<(URL, Date), Error>) -> Void)?

    private let engine = VaultCameraSessionEngine()
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var activeDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var capabilities: CameraDeviceCapabilities?
    private var pinchStartZoomFactor: CGFloat = 1.0
    private var recordingTimer: AnyCancellable?
    private var recordingStartUptime: TimeInterval = 0
    nonisolated(unsafe) private var notificationObservers: [NSObjectProtocol] = []

    var captureSession: AVCaptureSession {
        engine.session
    }

    init(initialMode: VaultCameraCaptureMode = .photo) {
        self.mode = initialMode
        bindEngineCallbacks()
        observeSystemNotifications()
    }

    deinit {
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
    }

    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        configureRotationCoordinator()
    }

    func start() async {
        guard VaultCameraCaptureSupport.isCameraAvailable else {
            authorizationState = .unavailable
            return
        }

        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch videoStatus {
        case .authorized:
            authorizationState = .authorized
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            authorizationState = granted ? .authorized : .denied
        case .denied, .restricted:
            authorizationState = .denied
        @unknown default:
            authorizationState = .denied
        }

        guard authorizationState == .authorized else { return }

        let includeAudio = await resolveAudioAvailabilityForCurrentMode()
        engine.configureAndStart(mode: mode, includeAudio: includeAudio)
    }

    func stop(discardActiveRecording: Bool) {
        stopRecordingTimer()
        previewRotationObservation?.invalidate()
        previewRotationObservation = nil
        rotationCoordinator = nil
        engine.stop(discardActiveRecording: discardActiveRecording)
    }

    func selectMode(_ newMode: VaultCameraCaptureMode) {
        guard newMode != mode, !isRecording else { return }
        mode = newMode
        updateFlashAvailability()
        Task {
            let includeAudio = await resolveAudioAvailabilityForCurrentMode()
            guard self.mode == newMode else { return }
            self.engine.switchMode(to: newMode, includeAudio: includeAudio)
        }
    }

    func cycleFlashMode() {
        flashMode = flashMode.next
    }

    func toggleCameraPosition() {
        guard canSwitchCamera, !isRecording else { return }
        let includeAudio = (mode == .video && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        engine.toggleCameraPosition(includeAudio: includeAudio)
    }

    func selectZoomPreset(_ preset: VaultCameraZoomPreset) {
        guard let capabilities else { return }
        currentZoomFactor = preset.deviceZoomFactor
        currentDisplayZoomMultiplier = preset.displayZoomMultiplier
        engine.setZoomFactor(preset.deviceZoomFactor, animated: true)
        _ = capabilities
    }

    func beginPinchZoom() {
        pinchStartZoomFactor = currentZoomFactor
    }

    func updatePinchZoom(scale: CGFloat) {
        guard let capabilities else { return }
        let proposed = pinchStartZoomFactor * scale
        let clamped = max(capabilities.minZoomFactor, min(proposed, capabilities.maxZoomFactor))
        currentZoomFactor = clamped
        currentDisplayZoomMultiplier = clamped / capabilities.wideBaselineFactor
        engine.setZoomFactor(clamped, animated: false)
    }

    func focus(at layerPoint: CGPoint) {
        guard let previewLayer else { return }
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        engine.focusAndExpose(at: devicePoint)
    }

    func capturePhoto() {
        guard mode == .photo, isSessionRunning else { return }
        let captureAngle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
        engine.capturePhoto(flashMode: flashMode, rotationAngle: captureAngle)
    }

    func toggleVideoRecording() {
        guard mode == .video, isSessionRunning else { return }
        if isRecording {
            engine.stopVideoRecording(discard: false)
        } else {
            let captureAngle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
            engine.startVideoRecording(flashMode: flashMode, rotationAngle: captureAngle)
        }
    }

    func activeZoomPresetID() -> String? {
        guard !zoomPresets.isEmpty else { return nil }
        return zoomPresets.min(by: {
            abs($0.displayZoomMultiplier - currentDisplayZoomMultiplier) < abs($1.displayZoomMultiplier - currentDisplayZoomMultiplier)
        })?.id
    }

    // MARK: - Private

    private func resolveAudioAvailabilityForCurrentMode() async -> Bool {
        guard mode == .video else {
            isMicrophoneMutedByPermission = false
            return false
        }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            isMicrophoneMutedByPermission = false
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            isMicrophoneMutedByPermission = !granted
            return granted
        case .denied, .restricted:
            isMicrophoneMutedByPermission = true
            return false
        @unknown default:
            isMicrophoneMutedByPermission = true
            return false
        }
    }

    private func bindEngineCallbacks() {
        engine.onDeviceUpdated = { [weak self] deviceBox, capabilities in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeDevice = deviceBox.device
                self.capabilities = capabilities
                self.zoomPresets = capabilities.zoomPresets
                self.currentZoomFactor = capabilities.currentZoomFactor
                self.currentDisplayZoomMultiplier = capabilities.currentZoomFactor / capabilities.wideBaselineFactor
                self.canSwitchCamera = capabilities.canSwitchCamera
                self.updateFlashAvailability()
                self.configureRotationCoordinator()
            }
        }

        engine.onSessionStateChanged = { [weak self] running in
            Task { @MainActor [weak self] in
                self?.isSessionRunning = running
            }
        }

        engine.onRecordingStateChanged = { [weak self] recording in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRecording = recording
                if recording {
                    self.startRecordingTimer()
                } else {
                    self.stopRecordingTimer()
                }
            }
        }

        engine.onPhotoCaptured = { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case let .failure(error) = result {
                    self.errorMessage = error.localizedDescription
                }
                self.onPhotoCaptureResult?(result)
            }
        }

        engine.onVideoCaptured = { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case let .failure(error) = result {
                    self.errorMessage = error.localizedDescription
                }
                self.onVideoCaptureResult?(result)
            }
        }

        engine.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.errorMessage = message
            }
        }
    }

    private func updateFlashAvailability() {
        guard let capabilities else {
            isFlashControlAvailable = false
            return
        }
        isFlashControlAvailable = (mode == .photo) ? capabilities.hasFlash : capabilities.hasTorch
    }

    private func configureRotationCoordinator() {
        previewRotationObservation?.invalidate()
        previewRotationObservation = nil
        guard let device = activeDevice, let previewLayer else { return }

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator

        let applyPreviewAngle: @MainActor (CGFloat) -> Void = { [weak previewLayer] angle in
            guard let connection = previewLayer?.connection,
                  connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }

        applyPreviewAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
        previewRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { _, change in
            guard let angle = change.newValue else { return }
            Task { @MainActor in
                applyPreviewAngle(angle)
            }
        }
    }

    private func startRecordingTimer() {
        recordingStartUptime = ProcessInfo.processInfo.systemUptime
        recordingDurationSeconds = 0
        recordingTimer?.cancel()
        recordingTimer = Timer.publish(every: 0.25, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.isRecording else { return }
                self.recordingDurationSeconds = max(0, ProcessInfo.processInfo.systemUptime - self.recordingStartUptime)
            }
    }

    private func stopRecordingTimer() {
        recordingTimer?.cancel()
        recordingTimer = nil
        recordingDurationSeconds = 0
    }

    private func observeSystemNotifications() {
        let center = NotificationCenter.default

        notificationObservers.append(
            center.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification,
                object: engine.session,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isInterrupted = true
                }
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: AVCaptureSession.interruptionEndedNotification,
                object: engine.session,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isInterrupted = false
                    self?.engine.resumeIfConfigured()
                }
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: AVCaptureDevice.subjectAreaDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.engine.resetContinuousAutoFocusAndExposure()
                }
            }
        )
    }
}
#endif
