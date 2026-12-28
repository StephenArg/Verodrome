import SwiftUI
import UIKit
import VerodromeKit

// MARK: - When

extension View {
    /// Brings up a listening screen on an iPhone that plays music and is left alone, or is
    /// turned on its side.
    /// - Parameters:
    ///   - isCovered: Something is open over the player, such as the queue.
    ///   - isReading: Lyrics are on screen. Reading them takes no touches either, so only
    ///     turning the phone counts then.
    func listeningScreens(isCovered: Bool, isReading: Bool) -> some View {
        modifier(ListeningScreenTrigger(isCovered: isCovered, isReading: isReading))
    }
}

private struct ListeningScreenTrigger: ViewModifier {
    let isCovered: Bool
    let isReading: Bool

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var progress: PlayerProgressModel
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var touches = 0
    @State private var isTouching = false
    @State private var isShowing = false
    /// The player is presented by UIKit, where SwiftUI's `scenePhase` is not kept up to date.
    @State private var isActive = true

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content
                .background(TouchWatcher { touching in
                    isTouching = touching
                    touches += 1
                })
                .task(id: Wait(isOn: isWaiting, touches: touches, choices: choices)) { await wait() }
                .onAppear { UIDevice.current.beginGeneratingDeviceOrientationNotifications() }
                .onDisappear { UIDevice.current.endGeneratingDeviceOrientationNotifications() }
                .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                    phoneTurned()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                    isActive = false
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    isActive = true
                }
        } else {
            content
        }
    }

    private struct Wait: Equatable {
        let isOn: Bool
        let touches: Int
        let choices: ListeningScreenSettings
    }

    private var choices: ListeningScreenSettings { settings.listeningScreens }

    private var canShow: Bool {
        choices.isEnabled && player.isPlaying && player.currentItem != nil && isActive && !isCovered && !isShowing
    }

    /// VoiceOver and Switch Control move around the screen without touching the player.
    private var isWaiting: Bool {
        canShow && !isReading && !isTouching
            && !UIAccessibility.isVoiceOverRunning && !UIAccessibility.isSwitchControlRunning
    }

    private func wait() async {
        guard isWaiting else { return }
        // The phone could lock itself before the wait is over.
        let hold = choices.wake.limit(isCharging: PhonePower.isCharging, isLowPower: PhonePower.isLow) > 0
            ? ScreenWake.hold() : nil
        defer { hold.map(ScreenWake.release) }
        try? await Task.sleep(for: .seconds(choices.delay.rawValue))
        guard !Task.isCancelled else { return }
        show(openedByTurning: false)
    }

    private func phoneTurned() {
        // An unfolded iPhone Duo turns the whole app, and is used sideways like an iPad.
        guard canShow, choices.opensWhenTurned,
              !(horizontalSizeClass == .regular && verticalSizeClass == .regular),
              UIDevice.current.orientation.isLandscape else { return }
        show(openedByTurning: true)
    }

    private func show(openedByTurning: Bool) {
        isShowing = ListeningScreenPresenter.present(
            ListeningScreenContainer(openedByTurning: openedByTurning)
                .environmentObject(settings)
                .environmentObject(player)
                .environmentObject(progress)
                .environmentObject(themeManager)
        ) { isShowing = false }
    }
}

/// Reports every touch in the window without taking part in any of them.
private struct TouchWatcher: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> WatcherView { WatcherView() }
    func updateUIView(_ view: WatcherView, context: Context) { view.recognizer.onChange = onChange }

    final class WatcherView: UIView {
        let recognizer = Recognizer(target: nil, action: nil)

        override func didMoveToWindow() {
            super.didMoveToWindow()
            recognizer.view?.removeGestureRecognizer(recognizer)
            window?.addGestureRecognizer(recognizer)
        }
    }

    final class Recognizer: UIGestureRecognizer {
        var onChange: ((Bool) -> Void)?
        private var isTouching = false

        override init(target: Any?, action: Selector?) {
            super.init(target: target, action: action)
            cancelsTouchesInView = false
            delaysTouchesEnded = false
        }

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { report(true) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }
        override func reset() {
            super.reset()
            report(false)
        }

        private func finish(_ event: UIEvent) {
            let isLast = (event.allTouches ?? []).allSatisfy { $0.phase == .ended || $0.phase == .cancelled }
            if isLast { state = .failed }
        }

        private func report(_ touching: Bool) {
            guard touching != isTouching else { return }
            isTouching = touching
            onChange?(touching)
        }
    }
}

// MARK: - Presenting

@MainActor
enum ListeningScreenPresenter {
    /// Over the full-screen player only. Returns false when that isn't in front.
    static func present(_ view: some View, onClosed: @escaping () -> Void) -> Bool {
        guard let player = PopupPlayerPresenter.existingHost(),
              player.presentedViewController == nil,
              player.transitionCoordinator == nil,
              !player.isBeingPresented
        else { return false }
        let controller = ListeningScreenController(rootView: AnyView(view))
        controller.onClosed = onClosed
        controller.modalPresentationStyle = .fullScreen
        controller.modalTransitionStyle = .crossDissolve
        player.present(controller, animated: true)
        return true
    }

    static func dismiss() {
        guard let player = PopupPlayerPresenter.existingHost(),
              let controller = player.presentedViewController as? ListeningScreenController,
              !controller.isBeingDismissed
        else { return }
        player.dismiss(animated: true)
    }
}

private final class ListeningScreenController: UIHostingController<AnyView> {
    var onClosed: (() -> Void)?

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onClosed?()
        onClosed = nil
    }
}

// MARK: - The screen

/// Shows the selected screens in turn, the right way up, until it is touched.
///
/// The app stays upright on an iPhone, so a phone on its side gets the sideways layout drawn
/// turned. Rotating the window instead would turn the player underneath as well.
struct ListeningScreenContainer: View {
    /// Turning the phone back upright closes it again.
    let openedByTurning: Bool

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Kept between openings, so the next one carries on with the next screen.
    @State private var step = Self.lastStep
    @State private var turn = Self.currentTurn ?? 0
    @State private var highlight: (token: String?, color: ArtworkHighlight)?
    @State private var nudge = CGSize.zero
    @State private var isActive = true
    @State private var isCharging = PhonePower.isCharging
    @State private var isLowPower = PhonePower.isLow

    private static var lastStep = 0

    var body: some View {
        GeometryReader { outer in
            let safe = outer.safeAreaInsets
            GeometryReader { geometry in
                let turned = turnsItself && turn != 0
                let size = turned ? CGSize(width: geometry.size.height, height: geometry.size.width) : geometry.size
                ZStack {
                    Color.black
                    screenView(size: size, insets: turned ? Self.sideways(safe) : safe)
                        .rotationEffect(.degrees(turnsItself ? turn : 0))
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
            }
            .ignoresSafeArea()
        }
        .background(Color.black.ignoresSafeArea())
        .contentShape(Rectangle())
        .onTapGesture(perform: ListeningScreenPresenter.dismiss)
        .gesture(DragGesture(minimumDistance: 30).onEnded { _ in ListeningScreenPresenter.dismiss() })
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Closes the listening screen")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { ListeningScreenPresenter.dismiss() }
        .accessibilityAction(.escape) { ListeningScreenPresenter.dismiss() }
        .onAppear { UIDevice.current.beginGeneratingDeviceOrientationNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            phoneTurned()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
            isCharging = PhonePower.isCharging
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
            isLowPower = PhonePower.isLow
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            isActive = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            isActive = true
        }
        .onChange(of: player.currentItem?.entryId) { _, entryId in
            guard entryId != nil else { return ListeningScreenPresenter.dismiss() }
            if choices.change == .everySong { showNext() }
        }
        .onChange(of: isActive && screen == .sound, initial: true) { _, needsSound in
            player.setVisualizerActive(needsSound, for: .listeningScreen)
        }
        .onDisappear {
            player.setVisualizerActive(false, for: .listeningScreen)
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
        .task(id: choices.change) { await changeOnTime() }
        .task(id: player.currentItem?.artworkId) { await loadHighlight() }
        .task { await keepMoving() }
        .task(id: Awake(isPlaying: player.isPlaying, limit: choices.wake.limit(isCharging: isCharging, isLowPower: isLowPower))) {
            await stayAwake()
        }
    }

    private func screenView(size: CGSize, insets: EdgeInsets) -> some View {
        ListeningScreenView(
            screen: screen,
            track: player.currentItem.map(ListeningTrack.init) ?? ListeningTrack(title: ""),
            isPlaying: player.isPlaying,
            ink: ink,
            animation: VisualizerStyle.pick(
                from: settings.visualizer.styles,
                trackID: player.currentItem?.id,
                salt: VisualizerPanel.sessionSalt
            ),
            palette: VisualizerPalette(settings: settings.visualizer, accent: themeManager.accentColor)
                .matching(highlight?.color ?? .white),
            size: size,
            insets: insets
        )
        .offset(nudge)
        .id(screen)
        .transition(.opacity)
    }

    // MARK: Which screen

    private var choices: ListeningScreenSettings { settings.listeningScreens }

    private var isSideways: Bool { turnsItself && turn != 0 }

    private var screen: ListeningScreen { choices.screen(atStep: step, sideways: isSideways) }

    private func showNext() {
        withAnimation(.easeInOut(duration: 0.8)) { step += 1 }
        Self.lastStep = step
    }

    private func changeOnTime() async {
        guard let interval = choices.change.interval else { return }
        while true {
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled else { return }
            showNext()
        }
    }

    // MARK: Which way up

    /// False on an unfolded iPhone Duo, where the window itself turns.
    private var turnsItself: Bool { !(horizontalSizeClass == .regular && verticalSizeClass == .regular) }

    /// Degrees that put the drawing upright. Nil for a phone lying flat, which stays as it was.
    private static var currentTurn: Double? {
        switch UIDevice.current.orientation {
        case .portrait: 0
        case .landscapeLeft: 90
        case .landscapeRight: -90
        default: nil
        }
    }

    private func phoneTurned() {
        guard turnsItself, let next = Self.currentTurn, next != turn else { return }
        if next == 0, openedByTurning { return ListeningScreenPresenter.dismiss() }
        withAnimation(.easeInOut(duration: 0.35)) { turn = next }
    }

    /// Both ends get the room the camera needs, so the drawing stays centered.
    private static func sideways(_ insets: EdgeInsets) -> EdgeInsets {
        let ends = max(insets.top, insets.bottom)
        return EdgeInsets(top: 0, leading: ends, bottom: 0, trailing: ends)
    }

    // MARK: Colors, wear and power

    private var ink: Color {
        let color = highlight?.color ?? .white
        return Color(red: color.red, green: color.green, blue: color.blue)
    }

    private func loadHighlight() async {
        let token = player.currentItem?.artworkId
        let resolver = ArtworkTintResolver.shared
        if let known = resolver.cachedHighlight(for: token) {
            highlight = (token, known)
            return
        }
        var color = ArtworkHighlight.white
        if let token, !token.isEmpty, let found = await resolver.highlight(for: token) { color = found }
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.4)) { highlight = (token, color) }
    }

    /// Shifts everything a little each minute. Still pictures left for hours wear into an
    /// OLED display.
    private func keepMoving() async {
        let spots = [CGSize(width: 4, height: 3), CGSize(width: -3, height: 5), CGSize(width: -5, height: -3), CGSize(width: 3, height: -5)]
        var next = 0
        while true {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 3)) { nudge = spots[next % spots.count] }
            next += 1
        }
    }

    private struct Awake: Equatable {
        let isPlaying: Bool
        let limit: TimeInterval
    }

    private func stayAwake() async {
        let limit = choices.wake.limit(isCharging: isCharging, isLowPower: isLowPower)
        guard player.isPlaying, limit > 0 else { return }
        let hold = ScreenWake.hold()
        defer { ScreenWake.release(hold) }
        // A day at a time stands in for no limit.
        repeat {
            try? await Task.sleep(for: .seconds(min(limit, 86_400)))
        } while limit == .infinity && !Task.isCancelled
    }

    private var accessibilityLabel: String {
        guard let item = player.currentItem else { return "Listening screen" }
        return [item.title, item.artistName].compactMap { $0 }.joined(separator: ", ")
    }
}

// MARK: - Power

@MainActor
enum PhonePower {
    static var isCharging: Bool {
        UIDevice.current.isBatteryMonitoringEnabled = true
        return [.charging, .full].contains(UIDevice.current.batteryState)
    }

    static var isLow: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
}

/// Keeps the phone from locking itself while anyone holds it awake.
@MainActor
enum ScreenWake {
    private static var holds: Set<UUID> = []

    static func hold() -> UUID {
        let id = UUID()
        holds.insert(id)
        UIApplication.shared.isIdleTimerDisabled = true
        return id
    }

    static func release(_ id: UUID) {
        holds.remove(id)
        UIApplication.shared.isIdleTimerDisabled = !holds.isEmpty
    }
}
