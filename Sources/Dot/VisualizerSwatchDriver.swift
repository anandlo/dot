import AppKit
import DotCore
import QuartzCore
import SwiftUI

/// Drives the animated visualizer swatch in Settings.
///
/// The visualizer's own thread draws it, so it keeps moving while Settings lays
/// itself out. A monotonic `CADisplayLink` on the main thread (`HUDRenderLoop`)
/// draws it until the display has shown a frame of that thread, and wherever
/// that thread cannot show one: off the screens, scrolled out of view, or after
/// it failed.
///
/// Either way frames bypass SwiftUI and invalidate no view of `SettingsView` or
/// the Appearance page.
@MainActor
final class VisualizerSwatchDriver: ObservableObject {
    /// Where inside the dictation script the swatch demonstration opens.
    static let startOffset: Double = VisualizerTilePerformance.startOffset
    /// Maximum frame delta applied per tick so wakeups or window moves never
    /// cause the feed to jump ahead and trigger a reset.
    static let maxFrameDelta: Double = VisualizerTilePerformance.maxFrameDelta
    /// How many times in a row the thread may show nothing before the driver
    /// stops asking it, until something changes what the tile is shown on.
    private static let noPresentationLimit = 3

    /// The performance as the main thread last drew it. It stands still while
    /// the visualizer's thread shows the tile.
    private var performance = VisualizerTilePerformance()

    var history: [Double] { performance.feed.history }
    var spectrumHistory: [AudioSpectrumFrame] { performance.feed.ring }
    var phase: Double { performance.feed.phase }
    var time: Double { performance.feed.time }

    let frameSink = VisualizerFrameSink()
    private let renderLoop = HUDRenderLoop()
    private let presenterEnvironment: VisualizerPresenter.Environment
    private var presenter: VisualizerPresenter?
    /// The view the tile's frames are shown in.
    private weak var tileView: LiveVisualizerNSView?
    /// Whether the visualizer's thread has a take of the tile open.
    private var isThreadEngaged = false
    private var isThreadDisabled = false
    private var noPresentationStreak = 0
    private weak var hostView: NSView?
    private weak var observedWindow: NSWindow?
    private var activeVisualizer: HUDVisualizer?
    private var shouldRun = false
    private var isHeadless = false
    private var isWindowVisible = true
    private var isAppHidden = false
    private var areDisplaysAsleep = false
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var appObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var latencyActivity: NSObjectProtocol?

    var debugActiveClockCount: Int {
        renderLoop.activeClockCount
    }

    var debugActiveBackend: HUDRenderLoop.Backend {
        renderLoop.activeBackend
    }

    var debugPresenter: VisualizerPresenter? { presenter }
    var debugThreadShows: Bool { threadShows }

    private var isCountedAsFrameSource = false

    /// What the tile's presenter runs with in the app.
    static var tilePresenterEnvironment: VisualizerPresenter.Environment {
        var environment = VisualizerPresenter.Environment()
        environment.canvasSize = VisualizerTilePerformance.maximumSize
        environment.countsPresentedFrames = false
        return environment
    }

    convenience init() {
        self.init(presenterEnvironment: Self.tilePresenterEnvironment)
    }

    init(presenterEnvironment: VisualizerPresenter.Environment) {
        self.presenterEnvironment = presenterEnvironment
        renderLoop.wakeProvider = { [weak self] in
            guard let self, let view = self.hostView, let window = view.window else { return nil }
            return (view, Self.screenID(of: window.screen))
        }
        frameSink.onPresentationViewChange = { [weak self] view, attached in
            self?.tileViewDidChange(view, attached: attached)
        }
    }

    deinit {
        if let latencyActivity {
            ProcessInfo.processInfo.endActivity(latencyActivity)
        }
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func currentFrame(visualizer: HUDVisualizer, material: HUDMaterial) -> VisualizerFrame {
        performance.frame(visualizer: visualizer, material: material)
    }

    func configure(activeVisualizer: HUDVisualizer?, isRunning: Bool, headless: Bool) {
        let visualizerChanged = self.activeVisualizer != activeVisualizer
        self.activeVisualizer = activeVisualizer
        self.shouldRun = isRunning && activeVisualizer != nil
        self.isHeadless = headless

        if headless {
            standStill()
            if visualizerChanged {
                restartPerformance()
            }
            return
        }

        installAppObserversIfNeeded()

        if visualizerChanged {
            restartPerformance()
        }

        updateLoopState()
    }

    func attach(hostView: NSView?) {
        self.hostView = hostView
        if observedWindow !== hostView?.window {
            installWindowObservers(for: hostView?.window)
            noPresentationStreak = 0
        }
        refreshWindowState()
        updateLoopState()
    }

    func stop() {
        shouldRun = false
        standStill()
        presenter?.shutdown()
        presenter = nil
        removeWindowObservers()
        removeAppObservers()
        hostView = nil
    }

    func debugTick(at now: CFTimeInterval) {
        tick(now: now)
    }

    /// Starts the performance over, as a newly chosen visualizer does.
    private func restartPerformance() {
        disengageThread()
        noPresentationStreak = 0
        performance = VisualizerTilePerformance()
        publish()
    }

    private func tick(now: CFTimeInterval) {
        guard shouldRun, !isHeadless else { return }
        if threadShows {
            noPresentationStreak = 0
            stopLoop()
            return
        }
        performance.advance(to: now)
        publish()
        // A tile that scrolls into view, or whose first frames were not shown,
        // goes to the visualizer's thread from here.
        if !isThreadEngaged { engageThread() }
    }

    private func publish() {
        if let visualizer = activeVisualizer {
            frameSink.push(currentFrame(visualizer: visualizer, material: .black))
        }
    }

    private func updateLoopState() {
        let canAnimate = shouldRun && !isHeadless && isWindowVisible && !isAppHidden && !areDisplaysAsleep
        guard canAnimate else {
            standStill()
            return
        }
        if latencyActivity == nil {
            latencyActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Animate the visualizer swatch"
            )
        }
        engageThread()
        guard !threadShows, !renderLoop.isRunning else { return }
        if isThreadEngaged, let publication = presenter?.reading().publication {
            takeUp(from: publication)
        }
        startLoop()
    }

    private func startLoop() {
        if !isCountedAsFrameSource {
            isCountedAsFrameSource = true
            FrameDropMonitor.shared.begin("swatch")
        }
        let screenID = Self.screenID(of: hostView?.window?.screen)
        renderLoop.start(
            on: hostView,
            screenID: screenID,
            offscreen: false
        ) { [weak self] timestamp in
            self?.tick(now: timestamp)
        }
    }

    /// Stops the main thread's clock.
    private func stopLoop() {
        renderLoop.stop()
        performance.resetTimebase()
        if isCountedAsFrameSource {
            isCountedAsFrameSource = false
            FrameDropMonitor.shared.end("swatch")
        }
    }

    /// Stops both clocks and holds the tile where it is.
    private func standStill() {
        disengageThread()
        stopLoop()
        if let latencyActivity {
            ProcessInfo.processInfo.endActivity(latencyActivity)
            self.latencyActivity = nil
        }
    }

    // MARK: - The visualizer's own thread

    /// Whether the visualizer's thread has the tile, so this thread draws none.
    private var threadShows: Bool {
        isThreadEngaged && presenter?.reading().isShowing == true
    }

    private func tileViewDidChange(_ view: LiveVisualizerNSView, attached: Bool) {
        if attached {
            tileView = view
        } else if tileView === view {
            tileView = nil
        } else {
            return
        }
        updateLoopState()
    }

    /// Hands the tile to the visualizer's thread where that thread can show it.
    ///
    /// A layer that is scrolled out of view has no frame presented, so the
    /// thread is only asked while some of the tile is in view.
    private func engageThread() {
        guard !isThreadDisabled,
              noPresentationStreak < Self.noPresentationLimit,
              let visualizer = activeVisualizer,
              let view = tileView,
              view.window != nil,
              view.bounds.height == presenterEnvironment.canvasSize.height,
              view.bounds.width > 0,
              view.bounds.width <= presenterEnvironment.canvasSize.width,
              presenterEnvironment.isOnScreen(view)
        else {
            disengageThread()
            return
        }
        if !isThreadEngaged {
            // A view that does not clip reports what its ancestors show, even
            // where none of that is the view itself.
            guard view.visibleRect.intersects(view.bounds) else { return }
            let presenter = presenter ?? makePresenter()
            self.presenter = presenter
            presenter.beginTake(
                calibration: nil,
                demonstration: .tile(
                    elapsed: performance.elapsed,
                    asOf: performance.lastTick ?? CACurrentMediaTime()
                ),
                surface: .tileDemo
            )
            presenter.update { config in
                config.visualizer = visualizer
                config.material = .black
                config.visible = true
                config.isRecording = true
            }
            isThreadEngaged = true
        }
        presenter?.show(on: view)
    }

    /// Takes the tile back, at the frame the thread showed last.
    private func disengageThread() {
        guard isThreadEngaged, let presenter else { return }
        let wasShowing = threadShows
        isThreadEngaged = false
        let publication = presenter.takeBack()
        presenter.statistics.finishTake()
        if wasShowing, let publication { takeUp(from: publication) }
    }

    private func takeUp(from publication: VisualizerPresenterPublication) {
        performance = VisualizerTilePerformance(
            elapsed: max(0, publication.frame.time - Self.startOffset),
            asOf: CACurrentMediaTime()
        )
        publish()
    }

    private func makePresenter() -> VisualizerPresenter {
        let presenter = VisualizerPresenter(
            reader: VisualizerAudioReader(read: { .silence }),
            environment: presenterEnvironment
        )
        presenter.onFallback = { [weak self] reason in
            self?.fallBack(reason: reason)
        }
        return presenter
    }

    /// Draws the tile on this thread because the other showed nothing.
    ///
    /// A tile that was scrolled away before its first frame gets another try;
    /// a missing device or a clock that could not start does not.
    private func fallBack(reason: String) {
        guard isThreadEngaged else { return }
        noPresentationStreak += 1
        let mayRetry = reason == "no_presentation" || reason == "no_commit"
        isThreadDisabled = !mayRetry
        let givesUp = isThreadDisabled || noPresentationStreak >= Self.noPresentationLimit
        Log.shared.warn("visualizer.presenter.fallback", [
            "surface": .string(VisualizerPresenterSurface.tileDemo.rawValue),
            "reason": .string(reason),
            "consecutive": .int(noPresentationStreak),
            "sticky": .bool(givesUp),
        ])
        disengageThread()
        if givesUp {
            presenter?.shutdown()
            presenter = nil
        }
        updateLoopState()
    }

    private func refreshWindowState() {
        guard let window = hostView?.window else {
            isWindowVisible = false
            return
        }
        isWindowVisible = window.occlusionState.contains(.visible)
        if renderLoop.isRunning {
            let screenID = Self.screenID(of: window.screen)
            if renderLoop.activeBackend == .displayLink {
                renderLoop.refresh(on: hostView, screenID: screenID)
            } else if screenID != nil {
                stopLoop()
            }
        }
    }

    private func installWindowObservers(for window: NSWindow?) {
        removeWindowObservers()
        observedWindow = window
        guard let window else { return }
        let center = NotificationCenter.default
        windowObservers = [
            center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.noPresentationStreak = 0
                    self?.refreshWindowState()
                    self?.updateLoopState()
                }
            },
            center.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.noPresentationStreak = 0
                    self?.refreshWindowState()
                    self?.updateLoopState()
                }
            },
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isWindowVisible = false
                    self?.standStill()
                }
            },
        ]
    }

    private func installAppObserversIfNeeded() {
        guard appObservers.isEmpty else { return }
        isAppHidden = NSApp?.isHidden ?? false
        let center = NotificationCenter.default
        appObservers = [
            center.addObserver(
                forName: NSApplication.didHideNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isAppHidden = true
                    self?.updateLoopState()
                }
            },
            center.addObserver(
                forName: NSApplication.didUnhideNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isAppHidden = false
                    self?.refreshWindowState()
                    self?.updateLoopState()
                }
            },
            center.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            },
        ]
        // A sleeping display presents nothing, which is no fault of the thread.
        workspaceObservers = [
            (NSWorkspace.screensDidSleepNotification, true),
            (NSWorkspace.screensDidWakeNotification, false),
        ].map { name, asleep in
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.areDisplaysAsleep = asleep
                    self?.noPresentationStreak = 0
                    self?.updateLoopState()
                }
            }
        }
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        observedWindow = nil
    }

    private func removeAppObservers() {
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        appObservers.removeAll()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        areDisplaysAsleep = false
    }

    private static func screenID(of screen: NSScreen?) -> Int? {
        guard let screen else { return nil }
        return (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .intValue
    }
}

/// Zero-size `NSView` anchor providing a window-backed `CADisplayLink` target for
/// `VisualizerSwatchDriver` without invalidating SwiftUI layout.
struct VisualizerDisplayLinkAnchor: NSViewRepresentable {
    let driver: VisualizerSwatchDriver

    final class AnchorView: NSView {
        var onWindowChange: ((NSView?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window == nil ? nil : self)
        }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView(frame: .zero)
        view.onWindowChange = { [weak driver] attachedView in
            driver?.attach(hostView: attachedView)
        }
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.onWindowChange = { [weak driver] attachedView in
            driver?.attach(hostView: attachedView)
        }
        if nsView.window != nil {
            driver.attach(hostView: nsView)
        }
    }
}
