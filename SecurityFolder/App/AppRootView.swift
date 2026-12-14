import SwiftUI
import UIKit

struct AppRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var session: AppSessionViewModel
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared

    @AppStorage(AppSettingsKey.appTheme)
    private var appTheme = ThemeOption.system.rawValue
    @AppStorage(AppSettingsKey.screenPrivacyProtectionEnabled)
    private var lockAfterScreenshotEnabled = AppSettingsKey.defaultScreenPrivacyProtectionEnabled
    #if !targetEnvironment(macCatalyst)
    @AppStorage(AppSettingsKey.cameraDisguiseEnabled)
    private var cameraDisguiseEnabled = AppSettingsKey.defaultCameraDisguiseEnabled
    @AppStorage(AppSettingsKey.lockOnFlipFaceDownEnabled)
    private var lockOnFlipFaceDownEnabled = AppSettingsKey.defaultLockOnFlipFaceDownEnabled
    #endif

    var body: some View {
        rootContent
        .background {
            ScreenPrivacyCover(session: session)
                .frame(width: 0, height: 0)
        }
        .preferredColorScheme(ThemeOption(rawValue: appTheme)?.colorScheme)
        .overlay {
            InteractionCaptureView {
                session.registerInteraction()
            }
            .ignoresSafeArea()
        }
        .simultaneousGesture(
            TapGesture().onEnded {
                session.registerInteraction()
            },
            including: .subviews
        )
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                StoreKitManager.shared.activate()
            }
        }
        .onOpenURL { url in
            session.handleQuickEntry(url: url)
        }
        .task {
            StoreKitManager.shared.activate()
        }
        #if targetEnvironment(macCatalyst)
        .onAppear {
            configureMacWindow()
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            guard lockAfterScreenshotEnabled else { return }
            session.lock(withMessage: String(localized: "检测到截屏，应用已锁定。"))
        }
        #if !targetEnvironment(macCatalyst)
        .modifier(RootDeviceHingeSessionObserver(session: session))
        .modifier(FlipToLockSessionObserver(session: session, isEnabled: lockOnFlipFaceDownEnabled))
        #endif
        #if targetEnvironment(macCatalyst)
        .sheet(isPresented: macUnlockPresentationBinding) {
            UnlockView(session: session)
                // Wider sheet so the onboarding content is not squeezed into
                // a phone-like narrow card inside a desktop window.
                .frame(minWidth: 560, idealWidth: 600, maxWidth: 660, minHeight: 560, idealHeight: 660)
                .interactiveDismissDisabled(true)
        }
        #endif
    }

    @ViewBuilder
    private var rootContent: some View {
        #if targetEnvironment(macCatalyst)
        if session.isUnlocked, let activeSpace = session.activeSpace {
            LibraryTabView(space: activeSpace, session: session)
                .id(activeSpace)
        } else {
            ContentUnavailableView(
                String(localized: "保险箱已锁定"),
                systemImage: "lock.fill",
                description: Text(String(localized: "请在解锁窗口中输入密码。"))
            )
        }
        #else
        if session.isUnlocked, let activeSpace = session.activeSpace {
            LibraryTabView(space: activeSpace, session: session)
                .id(activeSpace)
        } else if !session.shouldRunPrimaryOnboarding,
                  subscriptionManager.currentTier == .fullMember,
                  ((cameraDisguiseEnabled && !session.bypassCameraDisguiseForCurrentUnlock)
                    || session.forceCameraDisguiseForCurrentLock) {
            DisguiseCameraView(session: session)
        } else {
            UnlockView(session: session)
        }
        #endif
    }

    #if targetEnvironment(macCatalyst)
    /// Configure the main macOS window: enforce a sensible minimum size and hide
    /// the title bar so the sidebar background can extend flush to the top-left
    /// traffic-light area, matching native Mac app conventions.
    private func configureMacWindow() {
        for windowScene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            // Free resize: intentionally set NEITHER minimumSize nor maximumSize so
            // the user can size the window however they like — only macOS's own
            // natural limits apply. We just pick a roomy initial size on first
            // launch (the Mac idiom ignores SwiftUI's .defaultSize).
            if !Self.didSetInitialMacWindowSize {
                Self.didSetInitialMacWindowSize = true
                let origin = windowScene.windows.first?.frame.origin ?? CGPoint(x: 80, y: 80)
                let preferred = CGRect(origin: origin, size: CGSize(width: 1280, height: 840))
                windowScene.requestGeometryUpdate(.Mac(systemFrame: preferred))
            }

            // Native macOS title bar (Finder/Photos/Settings): hidden title,
            // unified toolbar so the sidebar's items sit by the traffic lights,
            // and no separator so the sidebar material flows up continuously.
            if let titlebar = windowScene.titlebar {
                titlebar.titleVisibility = .hidden
                titlebar.toolbarStyle = .unified
                titlebar.separatorStyle = .none
            }
        }
    }

    private static var didSetInitialMacWindowSize = false
    #endif

    #if targetEnvironment(macCatalyst)
    private var macUnlockPresentationBinding: Binding<Bool> {
        Binding(
            get: { !session.isUnlocked },
            set: { _ in }
        )
    }
    #endif
}

private struct InteractionCaptureView: UIViewRepresentable {
    let onInteraction: () -> Void

    func makeUIView(context: Context) -> InteractionCaptureUIView {
        let view = InteractionCaptureUIView()
        view.onInteraction = onInteraction
        return view
    }

    func updateUIView(_ uiView: InteractionCaptureUIView, context: Context) {
        uiView.onInteraction = onInteraction
    }
}

private final class InteractionCaptureUIView: UIView, UIGestureRecognizerDelegate {
    var onInteraction: (() -> Void)?

    private lazy var tapRecognizer: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleInteractionGesture))
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        return recognizer
    }()

    private lazy var panRecognizer: UIPanGestureRecognizer = {
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handleInteractionGesture))
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        return recognizer
    }()

    private lazy var hoverRecognizer: UIHoverGestureRecognizer = {
        let recognizer = UIHoverGestureRecognizer(target: self, action: #selector(handleHoverGesture(_:)))
        recognizer.delegate = self
        return recognizer
    }()

    private weak var installedWindow: UIWindow?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()

        if installedWindow !== window {
            detachRecognizers()
            installRecognizersIfNeeded()
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        false
    }

    @objc
    private func handleInteractionGesture() {
        onInteraction?()
    }

    @objc
    private func handleHoverGesture(_ recognizer: UIHoverGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        onInteraction?()
    }

    private func installRecognizersIfNeeded() {
        guard let window else { return }
        installedWindow = window
        window.addGestureRecognizer(tapRecognizer)
        window.addGestureRecognizer(panRecognizer)
        if #available(iOS 13.4, *) {
            window.addGestureRecognizer(hoverRecognizer)
        }
    }

    private func detachRecognizers() {
        installedWindow?.removeGestureRecognizer(tapRecognizer)
        installedWindow?.removeGestureRecognizer(panRecognizer)
        if #available(iOS 13.4, *) {
            installedWindow?.removeGestureRecognizer(hoverRecognizer)
        }
        installedWindow = nil
    }

    deinit {
        detachRecognizers()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

#if !targetEnvironment(macCatalyst)
private struct RootDeviceHingeSessionObserver: ViewModifier {
    @ObservedObject var session: AppSessionViewModel

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, context in
                guard let hinge = context.hinge else {
                    session.handleDeviceHingeUpdate(posture: nil)
                    return
                }
                let posture: DuoHingePosture = hinge.status == .closed ? .closed : .open
                session.handleDeviceHingeUpdate(posture: posture)
            }
        } else {
            content
        }
    }
}

private struct FlipToLockSessionObserver: ViewModifier {
    @ObservedObject var session: AppSessionViewModel
    let isEnabled: Bool
    @State private var isGeneratingOrientation = false

    private var shouldMonitor: Bool {
        isEnabled && session.isSceneActive && session.isUnlocked
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                updateMonitoring(active: shouldMonitor)
            }
            .onChange(of: shouldMonitor) { _, active in
                updateMonitoring(active: active)
            }
            .onDisappear {
                updateMonitoring(active: false)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                guard shouldMonitor else { return }
                let orientation = UIDevice.current.orientation
                guard orientation != .unknown else { return }
                session.handleDeviceFaceDownStateChanged(isFaceDown: orientation == .faceDown)
            }
    }

    private func updateMonitoring(active: Bool) {
        if active {
            if !isGeneratingOrientation {
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                isGeneratingOrientation = true
            }
            let currentOrientation = UIDevice.current.orientation
            session.syncDeviceFaceDownBaseline(isFaceDown: currentOrientation == .faceDown)
        } else if isGeneratingOrientation {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            isGeneratingOrientation = false
        }
    }
}
#endif
