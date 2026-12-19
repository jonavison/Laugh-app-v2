import AppKit
import UniformTypeIdentifiers

final class MainWindowController: NSWindowController {
    private static let defaultWindowMinSize = NSSize(width: 640, height: 400)
    private static let windowFrameAutosaveName = "LaughPlayerMainWindow"

    private let playerViewController = PlayerViewController()
    private var shouldCenterOnNextPlacement = false
    private var didRestoreWindowFrame = false
    private var pendingAspectRatio: CGFloat?
    private var aspectUpdateScheduled = false

    private var playbackWindow: PlaybackWindow? {
        window as? PlaybackWindow
    }

    init() {
        LaunchLog.emit("MainWindowController.init: begin")
        let initialContentSize = NSSize(width: 960, height: 600)
        let window = PlaybackWindow(
            contentRect: NSRect(origin: .zero, size: initialContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "LaughPlayer"
        window.minSize = Self.defaultWindowMinSize
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.managed, .participatesInCycle]
        super.init(window: window)

        window.delegate = self
        LaunchLog.emit("MainWindowController.init: end")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(skipInitialLibrary: Bool = false) {
        guard let window else { return }

        if window.contentViewController == nil {
            LaunchLog.emit("MainWindowController.show: attaching player")
            playerViewController.delegate = self
            window.contentViewController = playerViewController
        }

        restoreOrPrepareWindowFrame()
        ImmersiveWindowChrome.configure(window: window)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        playerViewController.installPlayerInterfaceIfNeeded()
        playerViewController.prepareInterfaceForDisplay(skipLibrary: skipInitialLibrary)
        applyAspectPreference()
        centerWindowIfNeeded()
        logWindowState("show")
    }

    private func restoreOrPrepareWindowFrame() {
        guard let window else { return }

        if window.frame.width < 64 || window.frame.height < 64 {
            window.setContentSize(NSSize(width: 960, height: 600))
        }

        guard !didRestoreWindowFrame else { return }
        didRestoreWindowFrame = true

        window.setFrameAutosaveName(Self.windowFrameAutosaveName)
        let restored = window.setFrameUsingName(Self.windowFrameAutosaveName)
        shouldCenterOnNextPlacement = !restored || !isWindowFrameOnScreen(window)
    }

    private func centerWindowIfNeeded() {
        guard shouldCenterOnNextPlacement, let window else { return }
        window.center()
        shouldCenterOnNextPlacement = false
    }

    private func isWindowFrameOnScreen(_ window: NSWindow) -> Bool {
        let frame = window.frame
        guard frame.width > 64, frame.height > 64 else { return false }
        return NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
    }

    private func logWindowState(_ context: String) {
        guard let window else { return }
        LaunchLog.emit("\(context): frame=\(window.frame) visible=\(window.isVisible) key=\(window.isKeyWindow)")
    }

    func openMediaPanel() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowsOtherFileTypes = true
        panel.allowedContentTypes =
            VideoAssetLoader.openPanelContentTypes() + MediaKindDetector.openPanelImageContentTypes()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            guard !urls.isEmpty else { return }
            self?.playerViewController.openMediaFiles(urls)
        }
    }

    func openFolderPanel() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a folder to browse in the media library."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.playerViewController.openLibraryFolder(url)
        }
    }

    /// Empty-state Open button — same unified media picker as File → Open…
    func openVideoPanel() {
        openMediaPanel()
    }

    func openMediaURLs(_ urls: [URL]) {
        playerViewController.openMediaFiles(urls)
    }

    func toggleFullScreen() {
        playerViewController.prepareImmersiveChromeForFullscreenToggle()
        window?.toggleFullScreen(nil)
    }

    func applyAspectPreference() {
        refreshWindowAspectFromSettings()
    }

    func refreshWindowAspectFromSettings() {
        playerViewController.refreshWindowAspectFromSettings()
    }

    func advancePlaybackQueue() {
        playerViewController.advancePlaybackQueue()
    }

    func commandPlayPause() { playerViewController.commandTogglePlayPause() }
    func commandSeekBackward() { playerViewController.commandSeek(bySeconds: -10) }
    func commandSeekForward() { playerViewController.commandSeek(bySeconds: 10) }
    func commandSeekBackwardFine() { playerViewController.commandSeek(bySeconds: -1) }
    func commandSeekForwardFine() { playerViewController.commandSeek(bySeconds: 1) }
    func commandJumpToStart() { playerViewController.commandSeekToStart() }
    func commandJumpToEnd() { playerViewController.commandSeekToEnd() }
    func commandVolumeUp() { playerViewController.commandAdjustVolume(by: 0.05) }
    func commandVolumeDown() { playerViewController.commandAdjustVolume(by: -0.05) }
    func commandToggleMute() { playerViewController.commandToggleMute() }
    func commandSlower() { playerViewController.commandStepPlaybackSpeed(by: -1) }
    func commandFaster() { playerViewController.commandStepPlaybackSpeed(by: 1) }
    func commandNormalSpeed() { playerViewController.commandResetPlaybackSpeed() }
    func commandToggleLoop() { playerViewController.commandToggleLoopPlayback() }
    func commandQueuePrevious() { playerViewController.commandPlaybackQueuePrevious() }
    func commandQueueNext() { playerViewController.commandPlaybackQueueNext() }
    func commandToggleQueue() {
        playerViewController.toggleQueuePopoverFromShortcut()
    }
    func commandStopAndClose() { playerViewController.commandStopAndClose() }

    func prepareForTermination() {
        playerViewController.prepareForTermination()
    }

    func confirmQuitWithDirtyDevelopIfNeeded() -> Bool {
        playerViewController.confirmQuitWithDirtyDevelopIfNeeded()
    }
    func commandToggleLibrary() { playerViewController.commandToggleLibraryPanel() }
    func commandToggleInspector() { playerViewController.commandToggleSettingsInspector() }
    func commandSelectSettingsTab(_ index: Int) { playerViewController.commandSelectSettingsTab(index) }
    func commandToggleFitFill() { playerViewController.commandToggleVideoFitMode() }
    func commandCycleAspect() { playerViewController.commandCycleWindowAspectPreset() }
    func commandToggleLockAspect() { playerViewController.commandToggleLockAspect() }
    func commandSwitchPlaySource() { playerViewController.commandTogglePlaybackSource() }
    func commandToggleSlideshow() { playerViewController.toggleImageSlideshow() }
    var canToggleImageSlideshow: Bool { playerViewController.canToggleImageSlideshow }
    var isImageSlideshowActive: Bool { playerViewController.isImageSlideshowActive }
    var isImageSlideshowPlaying: Bool { playerViewController.isImageSlideshowPlaying }
    func commandPreviousAudioTrack() { playerViewController.commandStepAudioTrack(forward: false) }
    func commandNextAudioTrack() { playerViewController.commandStepAudioTrack(forward: true) }
    func commandCycleEQ() { playerViewController.commandCycleEQPreset() }

    func showDebugInfoPanel() {
        let info = playerViewController.debugInfo(window: window)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Playback Debug Info"
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    var isPlaybackStatsOverlayVisible: Bool { playerViewController.isPlaybackStatsOverlayVisible }

    func togglePlaybackStatsOverlay() {
        playerViewController.togglePlaybackStatsOverlay()
    }
}

extension MainWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        NSApplication.shared.terminate(nil)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        reassertWindowAspectConstraintsFromSettings()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        reassertWindowAspectConstraintsFromSettings()
    }
}

extension MainWindowController: PlayerViewControllerDelegate {
    func playerViewController(_ controller: PlayerViewController, didRequestWindowAspectRatio ratio: CGFloat?) {
        scheduleWindowAspectUpdate(ratio)
    }

    func playerViewController(_ controller: PlayerViewController, didUpdatePlayingTitle title: String?) {
        guard let window else { return }
        let formatted = ImmersiveWindowChrome.formattedTitle(playingName: title)
        guard window.title != formatted else { return }
        window.title = formatted
    }

    /// Defer window constraint changes until after the current AppKit display/layout cycle.
    private func scheduleWindowAspectUpdate(_ ratio: CGFloat?) {
        pendingAspectRatio = ratio
        guard !aspectUpdateScheduled else { return }
        aspectUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.aspectUpdateScheduled = false
                self.applyWindowAspectRatioConstraintsNow(self.pendingAspectRatio)
            }
        }
    }

    private func applyWindowAspectRatioConstraintsNow(_ ratio: CGFloat?) {
        // Only update live-resize snapping — never touch NSWindow.contentAspectRatio /
        // contentMinSize / minSize here. Those properties re-layout the window frame and
        // crash if applied while AppKit is flushing the display cycle (NSScrollView KVO).
        playbackWindow?.aspectLockRatio = ratio
    }

    private func applyWindowAspectRatioConstraints(_ ratio: CGFloat?) {
        scheduleWindowAspectUpdate(ratio)
    }

    private func reassertWindowAspectConstraintsFromSettings() {
        scheduleWindowAspectUpdate(activeLockedAspectRatio())
    }

    private func activeLockedAspectRatio() -> CGFloat? {
        playerViewController.resolvedWindowAspectRatio()
    }

    func playerViewControllerDidRequestOpenVideo(_ controller: PlayerViewController) {
        openVideoPanel()
    }

    func playerViewControllerDidRequestOpenSettings(_ controller: PlayerViewController) {
        NSApp.sendAction(#selector(AppDelegate.openPreferences), to: nil, from: nil)
    }

    func playerViewController(
        _ controller: PlayerViewController,
        setImmersiveChromeVisible visible: Bool,
        animated: Bool
    ) {
        guard let window else { return }
        let playingName = controller.playingTitleForWindow()
        ImmersiveWindowChrome.setTitleBarVisible(visible, playingName: playingName, on: window, animated: animated)
    }
}
