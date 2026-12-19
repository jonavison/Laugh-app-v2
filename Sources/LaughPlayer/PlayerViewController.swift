import AppKit
import AVKit
import AVFoundation
import CoreMedia
import CoreImage
import Metal
import QuartzCore
import UniformTypeIdentifiers

protocol PlayerViewControllerDelegate: AnyObject {
    func playerViewController(_ controller: PlayerViewController, didRequestWindowAspectRatio ratio: CGFloat?)
    func playerViewController(_ controller: PlayerViewController, didUpdatePlayingTitle title: String?)
    func playerViewControllerDidRequestOpenVideo(_ controller: PlayerViewController)
    func playerViewControllerDidRequestOpenSettings(_ controller: PlayerViewController)
    func playerViewController(_ controller: PlayerViewController, setImmersiveChromeVisible visible: Bool, animated: Bool)
}

final class PlayerViewController: NSViewController, MediaLibraryDelegate {
    private static let optimisticFallbackCodecs: Set<String> = ["1veh", "hev1"]
    /// Codecs macOS plays natively — do not run black-frame probes or ffmpeg on these.
    private static let nativeVideoCodecs: Set<String> = [
        "avc1", "h264", "x264", "1cva", "mp4v", "hvc1", "1cvh", "hev1", "1dvh"
    ]

    weak var delegate: PlayerViewControllerDelegate?

    private let player = AVPlayer()
    private let idleSleepGuard = PlaybackIdleSleepGuard()
    private let mpvEngine = MpvPlaybackController()
    /// NativeDemuxEngine (ADR 0007) on macOS 14.4+. Whether the bundled FFmpeg loaded is
    /// checked off the main thread (`nativeDemuxEngineIfPlayable`); main never waits on dlopen.
    private lazy var nativeDemuxEngine: AlternatePlaybackBackend? = {
        if #available(macOS 14.4, *) { return NativeDemuxPlayer() }
        return nil
    }()
    /// Backend behind the alternate-backend paths (`mpvBackendActive`): DirectMpv or NativeDemuxEngine.
    private lazy var alternateBackend: AlternatePlaybackBackend = mpvEngine
    /// Subtitle-only libmpv (vid=no) over remux AVPlayer for embedded PGS.
    private let bitmapOverlayController = MpvPlaybackController()
    private let bitmapOverlayBlitView = MpvSoftwareBlitView()
    private var bitmapOverlayActive = false
    private var bitmapOverlaySourcePath: String?
    private var bitmapOverlaySyncTimer: Timer?
    /// ffmpeg-seeded PGS/VobSub rows so the Subs picker fills before overlay mpv is ready.
    private var cachedBitmapProbeTracks: [SubtitleTrackInfo] = []
    private var bitmapOverlayWantPlaying = false
    private var bitmapOverlayLastRate: Float = 1
    private var mpvBackendActive = false
    private var mpvPlaybackStarted = false
    private var activeSession: ActivePlaybackSession?
    private var mpvTimelineTimer: Timer?
    private let playerSurfaceView = PlayerSurfaceView()
    private let devStatsOverlay = DevPlaybackStatsOverlay()
    private var devStatsTimer: Timer?
    private var lastAVPlayerDropped = 0
    private let queueDropZone = QueueDropZoneView()
    private let dragHostView = DragHostView()
    private let openButton = NSButton(title: "Open Media", target: nil, action: nil)
    private let hintLabel = NSTextField(labelWithString: "Drop video or image to open. Drop video in bottom-right to queue.")
    private let imageSurfaceView = ImageSurfaceView()
    private let controlsContainer = RoundedPlaybackBarView()
    private let imageControlsContainer = RoundedPlaybackBarView()
    private let imageTopRowView = NSView()
    private let imageCropBar = ImageCropBarView()
    private var isImageCropMode = false
    private let imageLeadingAccessoryCluster = NSStackView()
    private let imageTransportCluster = NSStackView()
    private let imageLibraryButton = ChromeHoverButton()
    private let imageInfoButton = ChromeHoverButton()
    private let imageQueuePreviousButton = ChromeHoverButton()
    private let imageZoomOutButton = ChromeHoverButton()
    private let imageActualSizeButton = ChromeHoverButton()
    private let imageZoomInButton = ChromeHoverButton()
    private let imageFitButton = ChromeHoverButton()
    private let imageCropButton = ChromeHoverButton()
    private let imageRotateLeftButton = ChromeHoverButton()
    private let imageRotateRightButton = ChromeHoverButton()
    private let imageQueueNextButton = ChromeHoverButton()
    private let imageSettingsButton = ChromeHoverButton()
    private var imageTopRowLayoutConfigured = false
    private let controlsStack = NSStackView()
    private let transportClusterStack = NSStackView()
    private let playbackLeadingAccessoryCluster = NSStackView()
    private let playbackTopRowView = NSView()
    private let topControlsStack = NSStackView()
    private let bottomControlsStack = NSStackView()
    private let bottomLeftControlsStack = NSStackView()
    private let bottomRightControlsStack = NSStackView()
    private var playbackBarWidthConstraint: NSLayoutConstraint?
    private var playbackBarBottomConstraint: NSLayoutConstraint?
    private var imageBarWidthConstraint: NSLayoutConstraint?
    private var imageBarHeightConstraint: NSLayoutConstraint?
    private var imageBarBottomConstraint: NSLayoutConstraint?
    private var miniPreviewWidthConstraint: NSLayoutConstraint?
    private var miniPreviewHeightConstraint: NSLayoutConstraint?
    private let transportSpeedLeftCluster = NSStackView()
    private let playbackSpeedSlowLabel = NSTextField(labelWithString: "")
    private let queuePreviousButton = ChromeHoverButton()
    private let speedStepDownButton = ChromeHoverButton()
    private let playPauseButton = ChromeHoverButton()
    private let transportSpeedRightCluster = NSStackView()
    private let speedStepUpButton = ChromeHoverButton()
    private let queueNextButton = ChromeHoverButton()
    private let playbackSpeedFastLabel = NSTextField(labelWithString: "")
    private let queueButton = ChromeHoverButton()
    private let settingsButton = ChromeHoverButton()
    private let playbackAccessoryCluster = NSStackView()
    private let imageAccessoryCluster = NSStackView()
    private let libraryButton = ChromeHoverButton()
    private let mediaLibraryController = MediaLibraryController()
    private lazy var librarySidebar = LibrarySidebarView(controller: mediaLibraryController)
    private lazy var libraryBrowse = LibraryBrowseView(controller: mediaLibraryController)
    private let playbackMiniPreview = PlaybackMiniPreviewView()
    private let titleBarChromeStrip = TitleBarChromeStripView()
    private var titleBarChromeHeightConstraint: NSLayoutConstraint?
    private let rightSettingsSheet = ImmersivePanelVisualEffectView()
    /// Left docked ImageInfo column — toggled from the image bar Info control (and opened with Edits).
    private let leftImageInfoSheet = ImageInfoSidebarView()
    /// Opaque floor for image studio — covers the visual-effect sheet so the edit column matches content chrome.
    private let settingsColumnFillView = ImmersivePanelFillView()
    /// Leading hairline on the edit column — same token as Info’s trailing edge.
    private let settingsLeadingDivider = ImmersivePanelFillView()
    /// Opaque wash-over-floor fill so the floating tools bar isn’t lightened by the photo underneath.
    private let imageToolsBarFillView = NSView()
    private let videoSettingsTabsRow = ImmersivePanelStackView()
    private let imageSettingsTabsRow = ImmersivePanelStackView()
    private var videoSettingsTabButtons: [HoverTextButton] = []
    private var imageSettingsTabButtons: [HoverTextButton] = []
    private var videoSettingsTabHeaders: [SettingsTabHeaderItemView] = []
    private var imageSettingsTabHeaders: [SettingsTabHeaderItemView] = []
    private var selectedVideoSettingsTabIndex = 0
    private var selectedImageSettingsTabIndex = 0
    private let settingsContentContainer = SettingsScrollDocumentView()
    private let settingsScrollClipHost = SettingsScrollClipHostView()
    private let settingsScrollView = NSScrollView()
    private let settingsTopOverflowFade = ScrollOverflowFadeView()
    private let settingsBottomOverflowFade = ScrollOverflowFadeView()
    /// Bumped to cancel an in-flight Batch enter fade on the right rail.
    private var batchSidebarFadeGeneration = 0
    private let videoTabView = ImmersivePanelStackView()
    private let audioTabView = ImmersivePanelStackView()
    private let audioSettings = AudioSettingsControls()
    private var cachedAudioTracks: [AudioTrackInfo] = []
    private var suppressAudioTrackPopUpAction = false
    private var pendingAudioTrackBackendID: AudioTrackInfo.BackendID?
    private var pendingResumePlayingAfterLoad: Bool?
    private let subtitlesSettings = SubtitlesSettingsControls()
    /// Retained while the OpenSubtitles sheet is on screen.
    private var openSubtitlesSearchSheet: OpenSubtitlesSearchSheetController?
    private var imageExportOptionsSheet: ImageExportOptionsSheetController?
    private var cachedSubtitleTracks: [SubtitleTrackInfo] = []
    private var suppressSubtitlePopUpAction = false
    private var suppressSubtitleAppearanceCallback = false
    private var primarySubtitlesEnabled = false
    private var secondarySubtitlesEnabled = false
    private var lastExternalSubtitlePath: String?
    private var pendingCompanionSubtitlePath: String?
    private var userDisabledSubtitlesForSourcePath: String?
    private var cachedDiscoveredCompanions: [DiscoveredCompanionSubtitle] = []
    private let subtitlesTabView = ImmersivePanelStackView()
    private let nativeSubtitleOverlay = NativeSubtitleOverlay()
    private let nativeSecondarySubtitleOverlay = NativeSubtitleOverlay(anchorsToTop: true)
    /// Source subtitle streams behind the playing remux package (titles + extract indices).
    private var nativeSubtitleManifest: (packagePath: String, manifest: RemuxSubtitleManifest?)?
    private var nativeSecondaryTrack: SubtitleTrackInfo?
    private var nativeSecondaryLoadGeneration = 0
    private var nativePrimaryLoadGeneration = 0
    private let playbackSubtitleToggle = PlaybackSubtitleToggleButton()
    private let imageTabView = ImmersivePanelStackView()
    private let imageFitTabView = ImmersivePanelStackView()
    private let imageAdjustSession = ImageAdjustSession()
    private let imageSelectionSession = ImageSelectionSession()
    private let imageAdjustControls = ImageAdjustControls()
    private var imageSectionHeaders: [ImageAdjustSection: CollapsibleSettingsSectionView] = [:]
    private var imageSubjectSelectHeader: CollapsibleSettingsSectionView?
    private enum DevelopSampleMode {
        case none
        case whiteBalance
        case vignetteCenter
    }
    private var developSampleMode: DevelopSampleMode = .none {
        didSet {
            imageSurfaceView.developSampleEnabled = developSampleMode != .none
            if developSampleMode != .whiteBalance {
                imageAdjustControls.setWhiteBalanceEyedropperActive(false)
            }
        }
    }
    private let subjectSelectAutoButton = NSButton(title: "Auto Select", target: nil, action: nil)
    private let subjectSelectClearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let subjectSelectCancelDownloadButton = NSButton(title: "Cancel Download", target: nil, action: nil)
    private let subjectSelectExportButton = NSButton(title: "Export Cutout…", target: nil, action: nil)
    private let subjectSelectSmoothSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let subjectSelectFeatherSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let subjectSelectContrastSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let subjectSelectShiftSlider = NSSlider(value: 0, minValue: -1, maxValue: 1, target: nil, action: nil)
    private let subjectSelectDecontamSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let subjectSelectBrushRadiusSlider = NSSlider(value: 24, minValue: 4, maxValue: 80, target: nil, action: nil)
    private let subjectSelectBrushModeControl = NSSegmentedControl(
        labels: SelectionBrushMode.allCases.map(\.menuTitle),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let subjectSelectSmoothValue = NSTextField(labelWithString: "0")
    private let subjectSelectFeatherValue = NSTextField(labelWithString: "0")
    private let subjectSelectContrastValue = NSTextField(labelWithString: "0")
    private let subjectSelectShiftValue = NSTextField(labelWithString: "0")
    private let subjectSelectDecontamValue = NSTextField(labelWithString: "0")
    private let subjectSelectBrushRadiusValue = NSTextField(labelWithString: "24")
    private let subjectSelectStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let subjectSelectProgressView = SelectionProgressView()
    private var subjectSelectProgressRow: SettingsCardRow?
    /// What the progress row currently costs in height — re-measure the section when it changes.
    private var subjectSelectProgressShape: (hidden: Bool, hasBar: Bool) = (true, false)
    private var subjectSelectRefineSettleWork: DispatchWorkItem?
    private var subjectSelectBrushEnabled = false
    private var subjectSelectClickEnabled = false
    private let subjectSelectBrushToggle = CompactTealToggle()
    private let subjectSelectClickToggle = CompactTealToggle()
    private let imageStudioCommitFooter = ImageStudioCommitFooter()
    private var imageStudioCommitFooterHeightConstraint: NSLayoutConstraint?
    private var imageSavedPresetsHost = NSStackView()
    private let imageFolderCarousel = ImageFolderCarouselView()
    private let imageStudioMetaBar = ImageStudioMetaBarView()
    private let imageSlideshowControls = ImageSlideshowControlsView()
    private var imageFolderSiblings: [LibraryMediaFile] = []
    /// Immersive full-screen image presentation (studio chrome hidden). Slideshow auto-advance is optional on top.
    private(set) var isImageSlideshowActive = false
    private var imageSlideshowPlaying = false
    private var imageSlideshowInterval: TimeInterval = 4
    private var imageSlideshowTimer: Timer?
    private var imageSlideshowEnteredFullscreen = false
    private var imageSlideshowRestoreLeftInfo = false
    private var imageSlideshowRestoreRightSettings = false
    private var imageSlideshowControlsHideWork: DispatchWorkItem?
    private var imageSlideshowPointerMonitor: Any?
    private static let imageSlideshowIntervalDefaultsKey = "ImageSlideshowIntervalSeconds"

    /// True while auto-advance is running (menu “Stop Slideshow”).
    var isImageSlideshowPlaying: Bool { imageSlideshowPlaying }
    /// Last **saved** develop document for the open image (store). Unsaved = live ≠ this.
    private var developSavedBaseline: ImageDevelopEdit = .identity
    /// Live document currently applied to the session (working copy or saved).
    private var developLiveDocument: ImageDevelopEdit = .identity
    /// Per-path unsaved working copies while browsing — no modal on leave (ADR 0006).
    private var developWorkingByPath: [String: ImageDevelopEdit] = [:]
    private var imageBatchSelection = ImageBatchSelection()
    /// Pre-batch look per path (dry end of the Batch catalog slider).
    private var batchDryParamsByPath: [String: ImageAdjustParameters] = [:]
    /// Per-path blend of dry → current batch look. Default 1 (fully wet).
    private var batchMixByPath: [String: Double] = [:]
    /// Blocks batch stamp while loading a document into the session (avoid wiping the set).
    private var suppressBatchLookPropagate = false
    private var persistBatchSessionWork: DispatchWorkItem?
    private var stampBatchLookWork: DispatchWorkItem?
    private var imageSurfaceBottomConstraint: NSLayoutConstraint?
    private var imageSurfaceLeadingConstraint: NSLayoutConstraint?
    private var imageSurfaceLeadingToInfoConstraint: NSLayoutConstraint?
    private var imageSurfaceTrailingConstraint: NSLayoutConstraint?
    private var imageSurfaceTopConstraint: NSLayoutConstraint?
    private var imageCarouselHeightConstraint: NSLayoutConstraint?
    private var imageCarouselLeadingConstraint: NSLayoutConstraint?
    private var imageCarouselLeadingToInfoConstraint: NSLayoutConstraint?
    private var imageCarouselTrailingConstraint: NSLayoutConstraint?
    private var imageCarouselTrailingToSidebarConstraint: NSLayoutConstraint?
    private var imageMetaBarLeadingConstraint: NSLayoutConstraint?
    private var imageMetaBarLeadingToInfoConstraint: NSLayoutConstraint?
    private var imageMetaBarTrailingConstraint: NSLayoutConstraint?
    private var imageMetaBarTrailingToSidebarConstraint: NSLayoutConstraint?
    private var imageMetaBarBottomConstraint: NSLayoutConstraint?
    private var imageSurfaceTrailingToSidebarConstraint: NSLayoutConstraint?
    private var leftImageInfoWidthConstraint: NSLayoutConstraint?
    private var leftImageInfoTopConstraint: NSLayoutConstraint?
    private var libraryBrowseTrailingToEdgeConstraint: NSLayoutConstraint?
    private var libraryBrowseWidthConstraint: NSLayoutConstraint?
    private let imageCarouselHeight: CGFloat = 100
    private let imageMetaBarHeight: CGFloat = 38
    private let imageLibraryBrowseWidth: CGFloat = 272
    /// Luminar-like padding around the photo in the main container.
    private let imageStudioMargin: CGFloat = 56
    private let imageStudioTopMargin: CGFloat = 52
    private let imageZoomPercentLabel = NSTextField(labelWithString: "100%")
    /// User hid the filmstrip via the meta bar toggle.
    private var imageCarouselUserHidden = false
    private var activeMediaKind: ActiveMediaKind = .empty
    private let seekSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    /// Mouse is down on the seek bar. Dragging sends no `mouseMoved`, so chrome must stay pinned.
    private var seekSliderTracking = false
    /// `LAUGH_SCENE` chrome=show: keep the bars up for a screenshot.
    private var marketingChromePinned = false
    private var lastSeekSliderInteractionAt: CFAbsoluteTime = 0
    private let volumeCluster = NSStackView()
    private let volumeMuteButton = ChromeHoverButton()
    private let volumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let currentTimeLabel = NSTextField(labelWithString: "00:00")
    private let totalTimeLabel = NSTextField(labelWithString: "00:00")
    private let playbackSourcePopUp = NSPopUpButton()
    private let videoFitModeControl = NSSegmentedControl(labels: ["Fit", "Fill"], trackingMode: .selectOne, target: nil, action: nil)
    private let windowAspectControl = NSSegmentedControl(
        labels: WindowAspectPreset.selectablePresets.map(\.displayTitle),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let playbackSpeedSlider = NSSlider(value: 2, minValue: 0, maxValue: 6, target: nil, action: nil)
    private let playbackSpeedStepDownButton = NSButton(title: "", target: nil, action: nil)
    private let playbackSpeedStepUpButton = NSButton(title: "", target: nil, action: nil)
    private let playbackSpeedValueLabel = NSTextField(labelWithString: "1×")
    private let lockAspectCheckbox = NSButton(checkboxWithTitle: "Lock window to video aspect", target: nil, action: nil)
    private let loopPlaybackCheckbox = NSButton(checkboxWithTitle: "Loop playback", target: nil, action: nil)
    private var playToEndObserver: NSObjectProtocol?
    private var preferredPlaybackRate: Float = 1.0
    private var suppressPlaybackSourceAction = false
    private var queue: [PlaybackQueueItem] = []
    private var playbackHistory: [URL] = []
    private var suppressPlaybackHistoryAppend = false
    private var queuePopover: NSPopover?
    private var queueListViewController: PlaybackQueueListViewController?
    private var failedToPlayObserver: NSObjectProtocol?
    private var playbackStalledObserver: NSObjectProtocol?
    private var newAccessLogEntryObserver: NSObjectProtocol?
    private var newErrorLogEntryObserver: NSObjectProtocol?
    private weak var observedItem: AVPlayerItem?
    private var timeObserverToken: Any?
    private let renderMonitor = PlaybackRenderMonitor()
    private let freezeWatchdog = PlaybackFreezeWatchdog()
    private let compatibilityBanner = CompatibilityBannerView()
    private var currentMediaURL: URL?
    /// Set when media is opened, cleared once folder management has been scoped to its
    /// folder — so the reveal happens on the first visit and never fights later browsing.
    private var pendingLibraryFolderReveal = false
    /// User-selected file (used for cache/fallback lookup while a remuxed temp file plays).
    private var playbackSourceURL: URL?
    /// File path actually loaded in AVPlayer (may be a LaughPlayerFallback temp copy).
    private var activePlaybackFileURL: URL?
    private var lastPlaybackStartedItemID: ObjectIdentifier?
    private var lastVideoCodecFourCC: String?
    private var lastVideoSize: CGSize?
    private var lastImageSize: CGSize?
    /// Cancels stale async image decodes when stepping through siblings quickly.
    private var imageLoadGeneration = 0
    /// Folder whose siblings are currently cached in `imageFolderSiblings`.
    private var imageFolderSiblingsDirectory: URL?
    /// Coalesces decode / Info refresh while ←/→ is held (key-repeat scrubbing).
    private var imageSiblingScrubSettleWork: DispatchWorkItem?
    private var imageSiblingScrubUpgradeWork: DispatchWorkItem?
    /// Aspect-correct previews for smooth scrub (path → image + natural pixels).
    private var imageSiblingPreviewCache: [String: (image: NSImage, pixelSize: CGSize)] = [:]
    /// Cheap ImageIO size cache so hold-to-scrub never re-opens files for aspect on main.
    private var imageSiblingPixelSizeCache: [String: CGSize] = [:]
    /// Paths currently decoding on the scrub preload queue (dedupe).
    private var imageSiblingPreloadInFlight: Set<String> = []
    private let imageSiblingPreloadQueue = DispatchQueue(
        label: "com.laugh.imageSiblingPreload",
        qos: .utility
    )
    private var imageSiblingScrubLastStepAt: CFAbsoluteTime = 0
    private var imageSiblingScrubStepCount = 0
    /// Latched while ←/→ keep cancelling settle — forces soft quality until the burst parks.
    private var imageSiblingScrubBurstActive = false
    private var lastAudioSummary: String = "Unknown"
    private var lastVideoTrackSummary: String = "Unknown"
    private var lastPlaybackTraceSecond: Int = -1
    private var isSeekingFromUI = false
    /// After A→B, AVPlayer may still hold A's item; block timeline paint/persist until B's item matches.
    private var blockTimelineUntilItemMatches = false
    private var seekGeneration = 0
    /// Sticky across rapid seek bursts: first seek pauses, later seeks see rate==0.
    private var resumePlaybackAfterSeek = false
    private var currentControlTier: ControlDensityTier = .regular
    private var outsideClickMonitor: Any?
    private var edgeHotZoneClickMonitor: Any?
    /// Armed on mouseDown in an edge zone; fired on mouseUp only if the pointer barely moved.
    private var pendingEdgeHotZoneAction: (() -> Void)?
    private var edgeHotZoneMouseDownPoint: NSPoint?
    /// Tracks whether we pushed `.pointingHand` for an edge hot zone.
    private var edgeHotZoneCursorPushed = false
    private var suppressSettingsDismissForColorPicker = false
    private var immersivePointerMonitor: Any?
    private var keyboardShortcutMonitor: Any?
    private var scrollShortcutMonitor: Any?
    private var videoDoubleClickMonitor: Any?
    private var scrollVolumeAccumulator: CGFloat = 0
    private var scrollSeekAccumulator: CGFloat = 0
    private var immersiveChromeHideWorkItem: DispatchWorkItem?
    private var immersiveChromeVisible = false
    private var immersiveCursorHiddenUntilMove = false
    private var immersiveCursorWindowObservers: [NSObjectProtocol] = []
    private var screenParameterObserver: NSObjectProtocol?
    private var dragSessionActive = false
    /// Width of the clickable edge strips that open/close side panels.
    private static let edgeHotZoneWidth = EdgeHotZoneGeometry.width
    private let leftEdgeHotZoneAffordance = EdgeHotZoneAffordanceView(edge: .leading)
    private let rightEdgeHotZoneAffordance = EdgeHotZoneAffordanceView(edge: .trailing)
    private var rightEdgeHotZoneToWindowTrailingConstraint: NSLayoutConstraint?
    private var rightEdgeHotZoneToSidebarLeadingConstraint: NSLayoutConstraint?
    private var settingsContentBottomConstraint: NSLayoutConstraint?
    /// Pins the active tab’s bottom to the scroll document so height tracks content (enables scrolling).
    private var settingsActiveTabBottomConstraint: NSLayoutConstraint?
    private var securityScopedMediaURL: URL?
    private var videoLoadGeneration = 0
    private var activePlaybackGeneration = 0
    private var observedItemLoadGeneration = 0
    private var observedItemPlayableURL: URL?
    private var fallbackConvertedOutputPaths: Set<String> = []
    private var fallbackInProgress = false {
        didSet {
            if oldValue, !fallbackInProgress {
                flushPendingWindowAspectIfReady()
            }
        }
    }
    private var pendingStartTimeAfterLoad: CMTime?
    private var fallbackStartedAt: CFAbsoluteTime?
    private var fallbackResumeTargetSec: Double?
    private var fallbackLastMethod: String?
    private var activePreviewFullTargetURL: URL?
    private var activePreviewSourceDurationSec: Double?
    private var activePlayableDurationSec: Double = 0
    /// Absolute movie time at local t=0 of the current tip / seek-window package.
    private var activeSeekWindowStartSec: Double = 0
    /// Capped incomplete preview is a finished package. Re-opening it at an fMP4 chunk
    /// boundary restarts playback and crashes Tahoe inside nested layout.
    private var activePreviewRefusesExtend = false
    private var progressiveExtendInProgress = false
    private var lastProgressiveExtendWallTime: CFAbsoluteTime = 0
    private var progressiveExtentMonitorToken: Int = 0
    /// Cancels incomplete→complete full-remux upgrade polling when preview state clears.
    private var incompleteDownloadWatchToken: Int = 0
    /// Cancels in-flight “wait for remux then seek” work when the user scrubs again.
    private var progressiveSeekToken: Int = 0
    /// Tip-transport / smoothness harnesses run once per open generation (not on seek-window attach).
    private var tipTransportHarnessRunGeneration: Int = -1
    private var smoothnessHarnessRunGeneration: Int = -1
    /// Absolute target of the in-flight incomplete seek-window remux (debounce storms).
    private var incompleteSeekWindowInFlightTargetSec: Double?
    /// Latest absolute scrub while a seek-window remux is already flying (apply when free).
    private var incompleteSeekWindowPendingTargetSec: Double?
    /// Prevents re-entry while clock-freewheel tip boundary is chaining / soft-landing.
    private var tipPackageBoundaryHandlingActive = false
    /// Absolute start already kicked for next-window remux prefetch (avoid repeat launches).
    private var tipPackagePrefetchTargetSec: Double?
    /// Tip package skipped by a deep-resume seek window. If that window fails, attach this
    /// instead of soft-landing on whatever item AVPlayer still holds (e.g. the previous film).
    private var deepResumeFallbackTip: (playableURL: URL, sourceURL: URL, generation: Int)?
    /// Bumped to cancel a "waiting for download" poll (new seek / new load).
    private var downloadEdgeWaitToken = 0
    /// Continuous HLS stream of a still-downloading MKV (replaces 45s tip/seek-window packages).
    private var hlsStreamSession: ProgressiveHLSSession?
    /// Embedded text subs the stream session extracts to SRT (absolute times), offered as companions.
    private var hlsStreamSubtitleCompanions: [DiscoveredCompanionSubtitle] = []
    private var hlsStreamProgressTimer: Timer?
    /// Seconds of the stream already segmented (seekable).
    private var hlsStreamSegmentedSec: Double = 0
    private var compatibilityBannerShowsStillDownloading = false
    /// Playback parked at the download edge (paused by us, not the user).
    private var hlsEdgeHoldSec: Double?
    private var hlsStallTicks = 0
    private var hlsConverterRestartAt: CFAbsoluteTime = 0
    private var hlsLastSampleSec: Double?
    private var hlsLastSampleWall: CFAbsoluteTime = 0
    /// User/app seeks legitimately move the clock; the jump guard ignores this window.
    private var hlsSeekGraceUntil: CFAbsoluteTime = 0
    /// Held arrow keys fire every ~80ms: run one seek at a time, keep only the latest target.
    private var hlsSeekInFlightSec: Double?
    private var hlsQueuedSeekSec: Double?
    /// Wall-clock poll: AVPlayer's 1s time observer goes silent when the clock stalls.
    private var tipPackageStallTimer: Timer?
    private var tipPackageStallLastLocalSec: Double = -1
    private var tipPackageStallLastMotionAt: CFAbsoluteTime = 0
    private var tipPackageStallRecoveryCount = 0
    /// Invalidates deferred banner mutations so hide/show never race into a layout pass.
    private var compatibilityFailureShowGeneration: Int = 0
    /// One ffmpeg probe per playable remux path — detects sparse incomplete remux freezes.
    private var sparseRemuxFreezeCheckedPath: String?
    /// Avoid re-tipping bitmap-only subs on every subtitle refresh for the same source.
    private var bitmapSubtitlesTipShownForPath: String?
    private var seekBarPrepareTimer: Timer?
    private var playbackPrepareActive = false
    private var fallbackSessionToken: Int = 0
    private var lastLoadRequestURL: String?
    private var lastLoadRequestAt: CFAbsoluteTime = 0
    /// Throttle resume-position writes while scrubbing / playing.
    private var lastResumePersistAt: CFAbsoluteTime = 0
    private var lastLikelyToKeepUp: Bool?
    private var lastBufferEmpty: Bool?
    private var lastBufferFull: Bool?
    private var desiredPlaybackVolume: Float = SettingsStore.shared.playbackVolume {
        didSet { SettingsStore.shared.playbackVolume = desiredPlaybackVolume }
    }
    private var isUserVolumeMuted = false
    private var volumeLevelBeforeUserMute: Float = 1.0
    private var volumeRampToken: Int = 0
    private var isMutedForSwitch: Bool = false
    private var pendingVideoLoadWorkItem: DispatchWorkItem?
    private var committedPlayerItemID: ObjectIdentifier?
    private let baseSettingsPanelWidth: CGFloat = 320
    /// Narrower docked edit column for image studio.
    private let imageStudioSettingsPanelWidth: CGFloat = 268
    private let baseLibrarySidebarWidth: CGFloat = LibrarySidebarView.width
    private var librarySidebarWidthConstraint: NSLayoutConstraint?
    private var settingsPanelWidthConstraint: NSLayoutConstraint?
    private var settingsPanelTopConstraint: NSLayoutConstraint?
    private var imageSettingsTabsTopConstraint: NSLayoutConstraint?
    private var volumeSliderWidthConstraint: NSLayoutConstraint?
    private var volumeClusterCollapsedWidthConstraint: NSLayoutConstraint?
    private var playbackAccessoryToVolumeConstraint: NSLayoutConstraint?
    private var playbackAccessoryToSettingsConstraint: NSLayoutConstraint?
    private var volumeToSettingsConstraint: NSLayoutConstraint?
    private var transportCenterXConstraint: NSLayoutConstraint?
    private var playbackTopRowLayoutConfigured = false
    private var audioOutputEnabled = true
    private var playerInterfaceInstalled = false
    private var libraryChromeInstalled = false
    private let playbackControlClusterSpacing: CGFloat = 20
    private var lastAppliedUIScale: CGFloat = 1
    private var responsiveControlsLayoutScheduled = false
    private var titleBarLayoutUpdateScheduled = false
    /// Coalesce system title-bar / strip mutations onto the next runloop so we never
    /// rebuild Tahoe DesignLibrary chrome inside a display-cycle layout flush.
    private var titleBarChromeApplyScheduled = false
    private var pendingTitleBarChromeVisible: Bool?
    /// Bumps on each fullscreen toggle so deferred chrome/resync work drops stale callbacks.
    private var fullscreenTransitionGeneration = 0
    private var uiScaleUpdateScheduled = false
    private var playbackBarLayoutUpdateScheduled = false
    private var pendingWindowAspectRefresh = false
    private var settingsBottomInsetScheduled = false
    private enum PlaybackLibraryOverlay {
        case closed
        case sidebarOnly
        case sidebarAndBrowse
    }

    private var playbackLibraryOverlay: PlaybackLibraryOverlay = .closed
    private let settingsPanelInnerInset: CGFloat = 12
    /// Scroll column hugs the panel’s trailing edge so the overlay knob isn’t on the cards.
    private let settingsScrollTrailingInset: CGFloat = 4
    /// Gap between section cards and the vertical scroller.
    private let settingsScrollerGutter: CGFloat = 12
    private let settingsTabsTopInset: CGFloat = 40
    private let settingsContentBottomClearance: CGFloat = 142
    private let settingsStackSpacing: CGFloat = 4
    private let settingsSectionExtraGap: CGFloat = 14

    private enum ControlDensityTier {
        case compact
        case regular
        case spacious
    }

    override func loadView() {
        view = dragHostView
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        installImmersiveCursorWindowObserversIfNeeded()
        installScreenParameterObserverIfNeeded()
        prepareInterfaceForDisplay()
    }

    /// Ensures the library empty state is laid out once the window has a real size.
    func prepareInterfaceForDisplay(skipLibrary: Bool = false) {
        guard view.window != nil else { return }
        installImmersiveCursorWindowObserversIfNeeded()
        installPlayerInterfaceIfNeeded()
        installLibraryChromeIfNeeded()
        if !skipLibrary, activeMediaKind == .empty {
            showFullMediaLibrary()
            setImmersiveChromeVisible(true, animated: false)
        }
        LaunchLog.emit("prepareInterfaceForDisplay: bounds=\(view.bounds) skipLibrary=\(skipLibrary)")
    }

    override func viewDidLoad() {
        LaunchLog.emit("PlayerViewController.viewDidLoad: begin")
        super.viewDidLoad()
        activeMediaKind = .empty
        LaunchLog.emit("PlayerViewController.viewDidLoad: end")
    }

    func installPlayerInterfaceIfNeeded() {
        guard !playerInterfaceInstalled else { return }
        playerInterfaceInstalled = true
        LaunchLog.emit("installPlayerInterfaceIfNeeded: begin")

        playerSurfaceView.player = player
        player.preventsDisplaySleepDuringVideoPlayback = true
        player.automaticallyWaitsToMinimizeStalling = true
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.actionAtItemEnd = .pause
        PlaybackPipelinePolicy.configure(player)
        if #available(macOS 12.0, *) {
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        playerSurfaceView.videoGravity = .resizeAspect
        playerSurfaceView.translatesAutoresizingMaskIntoConstraints = false
        nativeSubtitleOverlay.install(in: playerSurfaceView)
        nativeSecondarySubtitleOverlay.install(in: playerSurfaceView)
        installBitmapOverlayBlitViewIfNeeded()
        if LaughDevRuntime.isDevApp {
            installDevPlaybackStatsOverlayIfNeeded()
            setPlaybackStatsOverlayVisible(DevPlaybackStatsOverlay.storedVisible)
        }
        // Load the bundled FFmpeg off the main thread so the first native-engine open never waits on it.
        DispatchQueue.global(qos: .utility).async { _ = NativeDemuxRuntime.isAvailable }
        maybeStartNativeValidationHarness()
        playerSurfaceView.onMpvLayoutChanged = { [weak self] in
            guard let self, self.mpvBackendActive else { return }
            self.alternateBackend.requestRenderRefresh()
        }
        playerSurfaceView.onScrollWheel = { [weak self] event in
            self?.handlePlaybackScrollEvent(event) ?? false
        }
        view.addSubview(playerSurfaceView)

        imageSurfaceView.translatesAutoresizingMaskIntoConstraints = false
        imageSurfaceView.isHidden = true
        view.addSubview(imageSurfaceView)

        imageFolderCarousel.translatesAutoresizingMaskIntoConstraints = false
        imageFolderCarousel.isHidden = true
        imageFolderCarousel.onSelect = { [weak self] url in
            self?.handleFilmstripOpen(url)
        }
        imageFolderCarousel.onBatchToggle = { [weak self] url in
            self?.handleFilmstripBatchToggle(url)
        }
        imageFolderCarousel.onBatchRange = { [weak self] url in
            self?.handleFilmstripBatchRange(url)
        }
        view.addSubview(imageFolderCarousel)

        leftImageInfoSheet.batchView.onClearSelection = { [weak self] in
            self?.clearImageBatchSelection()
        }
        leftImageInfoSheet.onTabChange = { [weak self] tab in
            guard let self else { return }
            if tab == .batch {
                self.runBatchSidebarEnterWork {
                    self.propagateDevelopParamsToBatchIfNeeded(immediate: true)
                }
            } else {
                self.endBatchSidebarContentFade()
                self.reloadOpenImageDevelopForSingleEdit()
            }
        }
        leftImageInfoSheet.batchView.onRevealItem = { [weak self] url in
            self?.handleFilmstripOpen(url)
        }
        leftImageInfoSheet.batchView.onMixChange = { [weak self] url, amount in
            self?.handleBatchMixChange(url: url, amount: amount, commit: false)
        }
        leftImageInfoSheet.batchView.onMixCommit = { [weak self] url, amount in
            self?.handleBatchMixChange(url: url, amount: amount, commit: true)
        }
        leftImageInfoSheet.batchView.onRemoveItem = { [weak self] url in
            self?.handleBatchRemove(url)
        }
        leftImageInfoSheet.editsView.onRevealItem = { [weak self] url in
            self?.handleFilmstripOpen(url)
        }
        leftImageInfoSheet.editsView.onSaveAllUnsaved = { [weak self] in
            self?.saveAllUnsavedDevelopEdits()
        }
        leftImageInfoSheet.editsView.onClearEdit = { [weak self] url in
            self?.clearDevelopEdit(for: url)
        }
        leftImageInfoSheet.editsView.onClearAllEdits = { [weak self] in
            self?.clearAllDevelopEditsInFolder()
        }

        imageStudioMetaBar.translatesAutoresizingMaskIntoConstraints = false
        imageStudioMetaBar.isHidden = true
        imageStudioMetaBar.onFavoriteToggle = { [weak self] in self?.toggleImageFavorite() }
        imageStudioMetaBar.onRatingChange = { [weak self] rating in self?.setImageRating(rating) }
        imageStudioMetaBar.onZoomMenuChoice = { [weak self] choice in self?.applyImageStudioZoomMenuChoice(choice) }
        imageStudioMetaBar.onCarouselVisibilityToggle = { [weak self] in self?.toggleImageCarouselVisibility() }
        imageStudioMetaBar.onBeforeAfterSelect = { [weak self] showingBefore in
            self?.setImageBeforeAfter(showingBefore: showingBefore)
        }
        view.addSubview(imageStudioMetaBar)

        imageSlideshowControls.isHidden = true
        imageSlideshowControls.alphaValue = 0
        imageSlideshowControls.onPrevious = { [weak self] in self?.stepImageSlideshow(forward: false) }
        imageSlideshowControls.onNext = { [weak self] in self?.stepImageSlideshow(forward: true) }
        imageSlideshowControls.onTogglePlayPause = { [weak self] in self?.toggleImageSlideshowPlayback() }
        imageSlideshowControls.onIntervalChange = { [weak self] interval in
            self?.setImageSlideshowInterval(interval)
        }
        imageSlideshowControls.onExit = { [weak self] in self?.exitImageSlideshow() }
        imageSlideshowControls.onUserActivity = { [weak self] in
            self?.revealImageSlideshowControls()
        }
        view.addSubview(imageSlideshowControls)

        leftEdgeHotZoneAffordance.translatesAutoresizingMaskIntoConstraints = false
        leftEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: false)
        leftEdgeHotZoneAffordance.onActivate = { [weak self] in
            guard let self, self.activeMediaKind != .empty, self.playbackLibraryOverlay == .closed else { return }
            self.showPlaybackLibrarySidebarOnly()
        }
        view.addSubview(leftEdgeHotZoneAffordance)

        rightEdgeHotZoneAffordance.translatesAutoresizingMaskIntoConstraints = false
        rightEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: false)
        rightEdgeHotZoneAffordance.onActivate = { [weak self] in
            guard let self, self.activeMediaKind != .empty, self.playbackLibraryOverlay == .closed else { return }
            if self.isSettingsPanelFullyOpen() {
                self.hideSettingsSheet()
            } else {
                self.showSettingsSheet()
            }
        }
        view.addSubview(rightEdgeHotZoneAffordance)

        queueDropZone.translatesAutoresizingMaskIntoConstraints = false
        queueDropZone.isHidden = true
        view.addSubview(queueDropZone)
        
        openButton.bezelStyle = .rounded
        openButton.font = .systemFont(ofSize: 14, weight: .semibold)
        openButton.translatesAutoresizingMaskIntoConstraints = false
        openButton.target = self
        openButton.action = #selector(openVideoPressed)
        view.addSubview(openButton)

        hintLabel.textColor = .secondaryLabelColor
        hintLabel.alignment = .center
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hintLabel)

        compatibilityBanner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(compatibilityBanner)

        MusicStylePlaybackBar.applyChrome(to: controlsContainer)
        controlsContainer.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.isHidden = true
        view.addSubview(controlsContainer)

        MusicStylePlaybackBar.applyChrome(to: imageControlsContainer)
        imageControlsContainer.isHidden = true
        imageControlsContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(imageControlsContainer)

        imageToolsBarFillView.translatesAutoresizingMaskIntoConstraints = false
        imageToolsBarFillView.wantsLayer = true
        imageToolsBarFillView.isHidden = true
        imageControlsContainer.addSubview(imageToolsBarFillView, positioned: .below, relativeTo: nil)

        imageTopRowView.translatesAutoresizingMaskIntoConstraints = false
        imageControlsContainer.addSubview(imageTopRowView)
        configureImageControls()
        setupImageTopRowLayout()
        imageSurfaceView.onDoubleClick = { [weak self] in
            self?.toggleImageFitActualSize()
        }
        imageSurfaceView.onZoomScaleChanged = { [weak self] in
            self?.updateImageZoomPercentLabel()
        }
        imageSurfaceView.onCropChanged = { [weak self] in
            guard let self else { return }
            if !self.imageSurfaceView.isCropMode {
                self.isImageCropMode = false
                self.updateImageCropChrome()
                self.updateImageZoomPercentLabel()
            }
            self.updateImageStudioCommitFooter()
            self.refreshFilmstripDevelopMarks(syncEditsCatalog: false)
        }
        imageAdjustControls.bind(to: imageAdjustSession)
        let controlsPullOnCommit = imageAdjustSession.onParametersCommitted
        imageAdjustSession.onParametersCommitted = { [weak self] in
            controlsPullOnCommit?()
            self?.propagateDevelopParamsToBatchIfNeeded(immediate: true)
        }
        imageAdjustControls.onWhiteBalanceEyedropperToggle = { [weak self] active in
            guard let self else { return }
            if active {
                self.developSampleMode = .whiteBalance
            } else {
                self.restoreDevelopSampleModeAfterEyedropper()
            }
        }
        imageSurfaceView.onDevelopSample = { [weak self] pixel in
            self?.handleDevelopSample(at: pixel)
        }
        imageAdjustSession.onChange = { [weak self] quality in
            guard let self else { return }
            self.applyOpenImageAdjustPresentation(quality: quality)
            // Preview the open still; coalesce the N-image stamp after settle.
            if quality == .full {
                self.propagateDevelopParamsToBatchIfNeeded(immediate: false)
            }
        }
        imageAdjustSession.onChromeChange = { [weak self] in
            self?.refreshImageSectionEditChrome()
            self?.updateImageStudioCommitFooter()
            self?.refreshEditsCatalogUI()
        }
        imageSelectionSession.onChange = { [weak self] quality in
            guard let self else { return }
            let mask = self.imageSelectionSession.currentMask
            let mode = self.imageSelectionSession.currentDisplayMode
            let renderQuality: ImageAdjustRenderQuality = quality == .accurate ? .full : .preview
            self.imageSurfaceView.setSelectionPreview(
                mask: mask,
                displayMode: mode,
                refine: self.imageSelectionSession.currentRefine,
                quality: renderQuality
            )
            self.refreshSubjectSelectChrome()
            self.updateImageStudioCommitFooter()
        }
        imageSelectionSession.onChromeChange = { [weak self] in
            self?.refreshSubjectSelectChrome()
            self?.updateImageStudioCommitFooter()
        }
        imageSurfaceView.onSelectionBrushStroke = { [weak self] point in
            guard let self else { return }
            _ = self.imageSelectionSession.applyBrush(at: point, preview: true)
        }
        imageSurfaceView.onSelectionBrushStrokeEnded = { [weak self] in
            guard let self else { return }
            self.imageSurfaceView.setSelectionPreview(
                mask: self.imageSelectionSession.currentMask,
                displayMode: self.imageSelectionSession.currentDisplayMode,
                refine: self.imageSelectionSession.currentRefine,
                quality: .full
            )
        }
        imageSurfaceView.onSelectionClick = { [weak self] point, negative, additive in
            guard let self, let image = self.imageSurfaceView.selectionSourceCIImage else { return }
            self.imageSelectionSession.clickSelect(
                in: image,
                at: point,
                negative: negative,
                additive: additive
            )
        }
        imageSurfaceView.onSelectionBox = { [weak self] box, additive in
            guard let self, let image = self.imageSurfaceView.selectionSourceCIImage else { return }
            self.imageSelectionSession.boxSelect(in: image, box: box, additive: additive)
        }

        mediaLibraryController.delegate = self

        styleTitleBarChromeStrip()
        titleBarChromeStrip.isHidden = true
        titleBarChromeStrip.alphaValue = 0
        titleBarChromeStrip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleBarChromeStrip)
        titleBarChromeHeightConstraint = titleBarChromeStrip.heightAnchor.constraint(equalToConstant: 28)
        NSLayoutConstraint.activate([
            titleBarChromeStrip.topAnchor.constraint(equalTo: view.topAnchor),
            titleBarChromeStrip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            titleBarChromeStrip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            titleBarChromeHeightConstraint!
        ])

        styleRightSettingsPanel()
        rightSettingsSheet.isHidden = true
        rightSettingsSheet.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rightSettingsSheet)

        leftImageInfoSheet.isHidden = true
        leftImageInfoSheet.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(leftImageInfoSheet)

        settingsColumnFillView.translatesAutoresizingMaskIntoConstraints = false
        settingsColumnFillView.wantsLayer = true
        settingsColumnFillView.isHidden = true
        rightSettingsSheet.addSubview(settingsColumnFillView, positioned: .below, relativeTo: nil)

        settingsLeadingDivider.translatesAutoresizingMaskIntoConstraints = false
        settingsLeadingDivider.wantsLayer = true
        rightSettingsSheet.addSubview(settingsLeadingDivider)

        videoSettingsTabsRow.translatesAutoresizingMaskIntoConstraints = false
        rightSettingsSheet.addSubview(videoSettingsTabsRow)

        imageSettingsTabsRow.isHidden = true
        imageSettingsTabsRow.translatesAutoresizingMaskIntoConstraints = false
        rightSettingsSheet.addSubview(imageSettingsTabsRow)
        configureSettingsTabsAppearance()

        settingsScrollView.translatesAutoresizingMaskIntoConstraints = false
        settingsScrollView.hasVerticalScroller = true
        settingsScrollView.hasHorizontalScroller = false
        settingsScrollView.autohidesScrollers = true
        settingsScrollView.scrollerStyle = .overlay
        settingsScrollView.drawsBackground = false
        settingsScrollView.borderType = .noBorder
        settingsScrollView.verticalScrollElasticity = .allowed
        settingsScrollView.horizontalScrollElasticity = .none
        settingsScrollView.automaticallyAdjustsContentInsets = false
        settingsScrollView.contentView.drawsBackground = false
        settingsScrollView.verticalScroller = SoftThinScroller()
        settingsScrollView.verticalScroller?.controlSize = .mini
        settingsScrollView.verticalScroller?.scrollerStyle = .overlay
        settingsScrollClipHost.translatesAutoresizingMaskIntoConstraints = false
        rightSettingsSheet.addSubview(settingsScrollClipHost)
        settingsScrollClipHost.addSubview(settingsScrollView)

        settingsTopOverflowFade.translatesAutoresizingMaskIntoConstraints = false
        settingsTopOverflowFade.edge = .top
        settingsScrollClipHost.addSubview(settingsTopOverflowFade, positioned: .above, relativeTo: settingsScrollView)

        settingsBottomOverflowFade.translatesAutoresizingMaskIntoConstraints = false
        settingsBottomOverflowFade.edge = .bottom
        settingsScrollClipHost.addSubview(settingsBottomOverflowFade, positioned: .above, relativeTo: settingsScrollView)

        imageStudioCommitFooter.isHidden = true
        imageStudioCommitFooter.saveDevelopButton.target = self
        imageStudioCommitFooter.saveDevelopButton.action = #selector(imageStudioSaveDevelopPressed)
        imageStudioCommitFooter.discardDevelopButton.target = self
        imageStudioCommitFooter.discardDevelopButton.action = #selector(imageStudioDiscardDevelopPressed)
        imageStudioCommitFooter.resetAllButton.target = self
        imageStudioCommitFooter.resetAllButton.action = #selector(imageStudioResetAllPressed)
        imageStudioCommitFooter.exportButton.target = self
        imageStudioCommitFooter.exportButton.action = #selector(imageStudioExportPressed)
        imageStudioCommitFooter.batchExportButton.target = self
        imageStudioCommitFooter.batchExportButton.action = #selector(imageStudioBatchExportPressed)
        imageStudioCommitFooter.savePresetButton.target = self
        imageStudioCommitFooter.savePresetButton.action = #selector(imageStudioSavePresetPressed)
        rightSettingsSheet.addSubview(imageStudioCommitFooter)

        settingsContentContainer.translatesAutoresizingMaskIntoConstraints = false
        settingsScrollView.documentView = settingsContentContainer
        settingsTopOverflowFade.attach(to: settingsScrollView)
        settingsBottomOverflowFade.attach(to: settingsScrollView)
        ensureSettingsTabRowsAboveContent()

        configureSettingsTabViews()
        LaunchLog.emit("installPlayerInterfaceIfNeeded: settings tabs")

        controlsStack.orientation = .vertical
        controlsStack.alignment = .centerX
        controlsStack.distribution = .fill
        controlsStack.spacing = 10
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(controlsStack)

        transportClusterStack.orientation = .horizontal
        transportClusterStack.alignment = .centerY
        transportClusterStack.distribution = .fill
        transportClusterStack.spacing = 2

        transportSpeedLeftCluster.orientation = .horizontal
        transportSpeedLeftCluster.alignment = .centerY
        transportSpeedLeftCluster.spacing = 0
        transportSpeedLeftCluster.addArrangedSubview(speedStepDownButton)

        transportSpeedRightCluster.orientation = .horizontal
        transportSpeedRightCluster.alignment = .centerY
        transportSpeedRightCluster.spacing = 0
        transportSpeedRightCluster.addArrangedSubview(speedStepUpButton)
        transportSpeedLeftCluster.translatesAutoresizingMaskIntoConstraints = false
        transportSpeedRightCluster.translatesAutoresizingMaskIntoConstraints = false

        topControlsStack.orientation = .horizontal
        topControlsStack.alignment = .centerY
        topControlsStack.distribution = .fill
        topControlsStack.spacing = 12

        bottomControlsStack.orientation = .horizontal
        bottomControlsStack.alignment = .centerY
        bottomControlsStack.distribution = .fill
        bottomControlsStack.spacing = 6

        playbackLeadingAccessoryCluster.orientation = .horizontal
        playbackLeadingAccessoryCluster.alignment = .centerY
        playbackLeadingAccessoryCluster.spacing = 0
        playbackLeadingAccessoryCluster.setContentHuggingPriority(.required, for: .horizontal)
        playbackLeadingAccessoryCluster.setContentCompressionResistancePriority(.required, for: .horizontal)

        transportClusterStack.translatesAutoresizingMaskIntoConstraints = false
        transportClusterStack.setContentHuggingPriority(.required, for: .horizontal)
        transportClusterStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        transportSpeedLeftCluster.setContentCompressionResistancePriority(.required, for: .horizontal)
        transportSpeedRightCluster.setContentCompressionResistancePriority(.required, for: .horizontal)

        bottomLeftControlsStack.orientation = .horizontal
        bottomLeftControlsStack.alignment = .centerY
        bottomLeftControlsStack.distribution = .fill
        bottomLeftControlsStack.spacing = 0

        bottomRightControlsStack.orientation = .horizontal
        bottomRightControlsStack.alignment = .centerY
        bottomRightControlsStack.distribution = .fill
        bottomRightControlsStack.spacing = 0
        LaunchLog.emit("installPlayerInterfaceIfNeeded: transport clusters")

        configureControls()
        LaunchLog.emit("installPlayerInterfaceIfNeeded: controls")

        let initialLayoutWidth: CGFloat = 960
        let initialBarWidth = MusicStylePlaybackBar.preferredBarWidth(forContentWidthPoints: initialLayoutWidth)
        let initialBarBottomInset = MusicStylePlaybackBar.preferredBarBottomInset(forContentWidthPoints: initialLayoutWidth)
        playbackBarWidthConstraint = controlsContainer.widthAnchor.constraint(equalToConstant: initialBarWidth)
        playbackBarBottomConstraint = controlsContainer.bottomAnchor.constraint(
            equalTo: view.bottomAnchor,
            constant: -initialBarBottomInset
        )
        imageBarWidthConstraint = imageControlsContainer.widthAnchor.constraint(equalToConstant: min(420, initialBarWidth))
        imageBarHeightConstraint = imageControlsContainer.heightAnchor.constraint(equalToConstant: 52)
        // Sit just under the photo, above the studio meta bar / filmstrip.
        imageBarBottomConstraint = imageControlsContainer.bottomAnchor.constraint(
            equalTo: imageStudioMetaBar.topAnchor,
            constant: -10
        )
        settingsPanelWidthConstraint = rightSettingsSheet.widthAnchor.constraint(equalToConstant: baseSettingsPanelWidth)
        settingsPanelTopConstraint = rightSettingsSheet.topAnchor.constraint(equalTo: view.topAnchor)
        imageSettingsTabsTopConstraint = imageSettingsTabsRow.topAnchor.constraint(
            equalTo: rightSettingsSheet.topAnchor,
            constant: settingsTabsTopInset
        )

        imageSurfaceLeadingConstraint = imageSurfaceView.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        imageSurfaceLeadingToInfoConstraint = imageSurfaceView.leadingAnchor.constraint(
            equalTo: leftImageInfoSheet.trailingAnchor,
            constant: 12
        )
        imageSurfaceTrailingConstraint = imageSurfaceView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        imageSurfaceTopConstraint = imageSurfaceView.topAnchor.constraint(equalTo: view.topAnchor)
        imageSurfaceBottomConstraint = imageSurfaceView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        imageCarouselHeightConstraint = imageFolderCarousel.heightAnchor.constraint(equalToConstant: imageCarouselHeight)
        imageCarouselLeadingConstraint = imageFolderCarousel.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        imageCarouselLeadingToInfoConstraint = imageFolderCarousel.leadingAnchor.constraint(
            equalTo: leftImageInfoSheet.trailingAnchor
        )
        imageCarouselTrailingConstraint = imageFolderCarousel.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        imageCarouselTrailingToSidebarConstraint = imageFolderCarousel.trailingAnchor.constraint(
            equalTo: rightSettingsSheet.leadingAnchor
        )
        imageMetaBarLeadingConstraint = imageStudioMetaBar.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        imageMetaBarLeadingToInfoConstraint = imageStudioMetaBar.leadingAnchor.constraint(
            equalTo: leftImageInfoSheet.trailingAnchor
        )
        imageMetaBarTrailingConstraint = imageStudioMetaBar.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        imageMetaBarTrailingToSidebarConstraint = imageStudioMetaBar.trailingAnchor.constraint(
            equalTo: rightSettingsSheet.leadingAnchor
        )
        imageSurfaceTrailingToSidebarConstraint = imageSurfaceView.trailingAnchor.constraint(
            equalTo: rightSettingsSheet.leadingAnchor,
            constant: -12
        )
        leftImageInfoWidthConstraint = leftImageInfoSheet.widthAnchor.constraint(equalToConstant: 0)
        leftImageInfoTopConstraint = leftImageInfoSheet.topAnchor.constraint(equalTo: view.topAnchor)
        imageCarouselTrailingToSidebarConstraint?.isActive = false
        imageMetaBarTrailingToSidebarConstraint?.isActive = false
        imageSurfaceTrailingToSidebarConstraint?.isActive = false
        imageSurfaceLeadingToInfoConstraint?.isActive = false
        imageCarouselLeadingToInfoConstraint?.isActive = false
        imageMetaBarLeadingToInfoConstraint?.isActive = false
        rightEdgeHotZoneToWindowTrailingConstraint = rightEdgeHotZoneAffordance.trailingAnchor.constraint(
            equalTo: view.trailingAnchor
        )
        rightEdgeHotZoneToSidebarLeadingConstraint = rightEdgeHotZoneAffordance.trailingAnchor.constraint(
            equalTo: rightSettingsSheet.leadingAnchor
        )
        rightEdgeHotZoneToWindowTrailingConstraint?.isActive = true
        rightEdgeHotZoneToSidebarLeadingConstraint?.isActive = false
        imageMetaBarBottomConstraint = imageStudioMetaBar.bottomAnchor.constraint(
            equalTo: imageFolderCarousel.topAnchor
        )

        NSLayoutConstraint.activate([
            playerSurfaceView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerSurfaceView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerSurfaceView.topAnchor.constraint(equalTo: view.topAnchor),
            playerSurfaceView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            imageSurfaceLeadingConstraint!,
            imageSurfaceTrailingConstraint!,
            imageSurfaceTopConstraint!,
            imageSurfaceBottomConstraint!,

            imageFolderCarousel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            imageCarouselHeightConstraint!,
            imageCarouselLeadingConstraint!,
            imageCarouselTrailingConstraint!,

            imageMetaBarLeadingConstraint!,
            imageMetaBarTrailingConstraint!,
            imageMetaBarBottomConstraint!,
            imageStudioMetaBar.heightAnchor.constraint(equalToConstant: imageMetaBarHeight),

            leftEdgeHotZoneAffordance.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            leftEdgeHotZoneAffordance.topAnchor.constraint(equalTo: view.topAnchor),
            leftEdgeHotZoneAffordance.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            leftEdgeHotZoneAffordance.widthAnchor.constraint(equalToConstant: Self.edgeHotZoneWidth),

            rightEdgeHotZoneAffordance.topAnchor.constraint(equalTo: view.topAnchor),
            rightEdgeHotZoneAffordance.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            rightEdgeHotZoneAffordance.widthAnchor.constraint(equalToConstant: Self.edgeHotZoneWidth),

            queueDropZone.widthAnchor.constraint(equalToConstant: 180),
            queueDropZone.heightAnchor.constraint(equalToConstant: 96),
            queueDropZone.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            queueDropZone.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),

            openButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            openButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            hintLabel.topAnchor.constraint(equalTo: openButton.bottomAnchor, constant: 8),
            hintLabel.centerXAnchor.constraint(equalTo: openButton.centerXAnchor),

            compatibilityBanner.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            compatibilityBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            compatibilityBanner.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            compatibilityBanner.widthAnchor.constraint(lessThanOrEqualToConstant: 360),

            controlsContainer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            playbackBarBottomConstraint!,
            controlsContainer.heightAnchor.constraint(equalToConstant: 76),
            playbackBarWidthConstraint!,

            imageControlsContainer.centerXAnchor.constraint(equalTo: imageSurfaceView.centerXAnchor),
            imageBarBottomConstraint!,
            imageBarHeightConstraint!,
            imageBarWidthConstraint!,

            imageSlideshowControls.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            imageSlideshowControls.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -28
            ),
            imageSlideshowControls.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            imageSlideshowControls.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
            imageSlideshowControls.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.leadingAnchor,
                constant: 24
            ),
            imageSlideshowControls.trailingAnchor.constraint(
                lessThanOrEqualTo: view.trailingAnchor,
                constant: -24
            ),

            imageToolsBarFillView.leadingAnchor.constraint(equalTo: imageControlsContainer.leadingAnchor),
            imageToolsBarFillView.trailingAnchor.constraint(equalTo: imageControlsContainer.trailingAnchor),
            imageToolsBarFillView.topAnchor.constraint(equalTo: imageControlsContainer.topAnchor),
            imageToolsBarFillView.bottomAnchor.constraint(equalTo: imageControlsContainer.bottomAnchor),

            imageTopRowView.leadingAnchor.constraint(equalTo: imageControlsContainer.leadingAnchor, constant: 10),
            imageTopRowView.trailingAnchor.constraint(equalTo: imageControlsContainer.trailingAnchor, constant: -10),
            imageTopRowView.topAnchor.constraint(equalTo: imageControlsContainer.topAnchor, constant: 8),
            imageTopRowView.bottomAnchor.constraint(equalTo: imageControlsContainer.bottomAnchor, constant: -8),

            controlsStack.leadingAnchor.constraint(equalTo: controlsContainer.leadingAnchor, constant: 10),
            controlsStack.trailingAnchor.constraint(equalTo: controlsContainer.trailingAnchor, constant: -10),
            controlsStack.topAnchor.constraint(equalTo: controlsContainer.topAnchor, constant: 10),
            controlsStack.bottomAnchor.constraint(equalTo: controlsContainer.bottomAnchor, constant: -10),

            settingsPanelTopConstraint!,
            rightSettingsSheet.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rightSettingsSheet.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            settingsPanelWidthConstraint!,

            leftImageInfoSheet.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            leftImageInfoSheet.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            leftImageInfoTopConstraint!,
            leftImageInfoWidthConstraint!,

            settingsColumnFillView.leadingAnchor.constraint(equalTo: rightSettingsSheet.leadingAnchor),
            settingsColumnFillView.trailingAnchor.constraint(equalTo: rightSettingsSheet.trailingAnchor),
            settingsColumnFillView.topAnchor.constraint(equalTo: rightSettingsSheet.topAnchor),
            settingsColumnFillView.bottomAnchor.constraint(equalTo: rightSettingsSheet.bottomAnchor),

            settingsLeadingDivider.leadingAnchor.constraint(equalTo: rightSettingsSheet.leadingAnchor),
            settingsLeadingDivider.topAnchor.constraint(equalTo: rightSettingsSheet.topAnchor),
            settingsLeadingDivider.bottomAnchor.constraint(equalTo: rightSettingsSheet.bottomAnchor),
            settingsLeadingDivider.widthAnchor.constraint(equalToConstant: 1),

            videoSettingsTabsRow.topAnchor.constraint(equalTo: rightSettingsSheet.topAnchor, constant: settingsTabsTopInset),
            videoSettingsTabsRow.heightAnchor.constraint(equalToConstant: 34),
            // Match the scroll content column (leading inset + trailing scroller gutter) so tabs sit centered over the cards.
            videoSettingsTabsRow.leadingAnchor.constraint(equalTo: rightSettingsSheet.leadingAnchor, constant: settingsPanelInnerInset),
            videoSettingsTabsRow.trailingAnchor.constraint(
                equalTo: rightSettingsSheet.trailingAnchor,
                constant: -(settingsScrollTrailingInset + settingsScrollerGutter)
            ),

            imageSettingsTabsTopConstraint!,
            imageSettingsTabsRow.heightAnchor.constraint(equalToConstant: 34),
            imageSettingsTabsRow.leadingAnchor.constraint(equalTo: rightSettingsSheet.leadingAnchor, constant: settingsPanelInnerInset),
            imageSettingsTabsRow.trailingAnchor.constraint(
                equalTo: rightSettingsSheet.trailingAnchor,
                constant: -(settingsScrollTrailingInset + settingsScrollerGutter)
            ),

            settingsScrollClipHost.topAnchor.constraint(equalTo: videoSettingsTabsRow.bottomAnchor, constant: 8),
            settingsScrollClipHost.leadingAnchor.constraint(equalTo: rightSettingsSheet.leadingAnchor, constant: settingsPanelInnerInset),
            settingsScrollClipHost.trailingAnchor.constraint(
                equalTo: rightSettingsSheet.trailingAnchor,
                constant: -settingsScrollTrailingInset
            ),

            settingsScrollView.topAnchor.constraint(equalTo: settingsScrollClipHost.topAnchor),
            settingsScrollView.leadingAnchor.constraint(equalTo: settingsScrollClipHost.leadingAnchor),
            settingsScrollView.trailingAnchor.constraint(equalTo: settingsScrollClipHost.trailingAnchor),
            settingsScrollView.bottomAnchor.constraint(equalTo: settingsScrollClipHost.bottomAnchor),

            imageStudioCommitFooter.leadingAnchor.constraint(equalTo: rightSettingsSheet.leadingAnchor),
            imageStudioCommitFooter.trailingAnchor.constraint(equalTo: rightSettingsSheet.trailingAnchor),
            imageStudioCommitFooter.bottomAnchor.constraint(equalTo: rightSettingsSheet.bottomAnchor),

            settingsTopOverflowFade.leadingAnchor.constraint(equalTo: settingsScrollView.leadingAnchor),
            settingsTopOverflowFade.trailingAnchor.constraint(
                equalTo: settingsScrollView.trailingAnchor,
                constant: -settingsScrollerGutter
            ),
            settingsTopOverflowFade.topAnchor.constraint(equalTo: settingsScrollView.topAnchor),
            settingsTopOverflowFade.heightAnchor.constraint(equalToConstant: 40),

            settingsBottomOverflowFade.leadingAnchor.constraint(equalTo: settingsScrollView.leadingAnchor),
            settingsBottomOverflowFade.trailingAnchor.constraint(
                equalTo: settingsScrollView.trailingAnchor,
                constant: -settingsScrollerGutter
            ),
            settingsBottomOverflowFade.bottomAnchor.constraint(equalTo: settingsScrollView.bottomAnchor),
            settingsBottomOverflowFade.heightAnchor.constraint(equalToConstant: 40),

            // Pin document top/width only — height comes from the active tab so content can exceed the clip view.
            // Leave a trailing gutter so the overlay scroller doesn’t sit on the section cards.
            settingsContentContainer.leadingAnchor.constraint(equalTo: settingsScrollView.contentView.leadingAnchor),
            settingsContentContainer.topAnchor.constraint(equalTo: settingsScrollView.contentView.topAnchor),
            settingsContentContainer.widthAnchor.constraint(
                equalTo: settingsScrollView.contentView.widthAnchor,
                constant: -settingsScrollerGutter
            )
        ])

        settingsContentBottomConstraint = settingsScrollClipHost.bottomAnchor.constraint(
            equalTo: imageStudioCommitFooter.topAnchor,
            constant: -settingsPanelInnerInset
        )
        settingsContentBottomConstraint?.isActive = true
        imageStudioCommitFooterHeightConstraint = imageStudioCommitFooter.heightAnchor.constraint(equalToConstant: 0)
        imageStudioCommitFooterHeightConstraint?.isActive = true
        LaunchLog.emit("installPlayerInterfaceIfNeeded: constraints")

        raisePlaybackChromeToFront()

        dragHostView.readURLs = { drag in
            guard let items = drag.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] else {
                return []
            }
            return items.filter { $0.isFileURL }
        }
        dragHostView.onPerformDrop = { [weak self] urls, locationInView in
            guard let self else { return false }
            let inDropZone = self.queueDropZone.frame.contains(locationInView)
            let shouldQueue = inDropZone && self.canAcceptQueueDrop
            return self.handleDroppedURLs(urls, queueOnly: shouldQueue)
        }
        dragHostView.onDragSessionActive = { [weak self] active in
            guard let self else { return }
            self.dragSessionActive = active
            self.setQueueDropZoneVisibleForDrag(active)
            if active {
                self.hideSettingsSheet()
                self.refreshImmersiveChromePinnedState()
            } else {
                self.scheduleImmersiveChromeHide()
            }
        }
        dragHostView.onMouseMoved = { [weak self] point in
            self?.handleMouseMoved(point)
        }
        dragHostView.onMouseEnteredView = { [weak self] in
            self?.noteImmersiveChromePointerActivity()
        }
        dragHostView.onMouseExitedView = { [weak self] in
            self?.handlePointerLeftContentView()
        }

        failedToPlayObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let message = err?.localizedDescription ?? "Playback failed."
            self?.showCompatibilityFailure("Playback failed.\n\n\(message)")
        }

        playbackStalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let stalledItem = notification.object as? AVPlayerItem else { return }
            guard stalledItem == self.player.currentItem else { return }
            PlaybackTrace.emit("[DEBUG-qos] playback stalled (possible audio/video pipeline starvation)")
            self.logPlaybackHealthSnapshot(reason: "stalled", item: stalledItem)
        }

        newAccessLogEntryObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewAccessLogEntry,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let item = notification.object as? AVPlayerItem else { return }
            guard item == self.player.currentItem else { return }
            self.logPlaybackHealthSnapshot(reason: "access_log", item: item)
        }

        newErrorLogEntryObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewErrorLogEntry,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let item = notification.object as? AVPlayerItem else { return }
            guard item == self.player.currentItem else { return }
            self.logErrorLogSnapshot(reason: "error_log", item: item)
        }

        timeObserverToken = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { [weak self] time in
            guard let self else { return }
            let seconds = CMTimeGetSeconds(time)
            if seconds >= 0 {
                self.tracePlaybackTick(seconds: seconds)
                self.ensureLaughVolumeIfPlaying()
                _ = self.extendProgressivePlaybackIfNeeded()
                self.updateTimelineUI()
            }
        }

        updateSettingsContentBottomInset()
        installKeyboardShortcutMonitor()
        installScrollShortcutMonitor()
        installVideoDoubleClickFullscreenMonitor()

        LaunchLog.emit("installPlayerInterfaceIfNeeded: end")
    }

    private func installLibraryChromeIfNeeded() {
        guard !libraryChromeInstalled else { return }
        libraryChromeInstalled = true
        LaunchLog.emit("installLibraryChromeIfNeeded")

        librarySidebar.isHidden = true
        librarySidebar.translatesAutoresizingMaskIntoConstraints = false
        libraryBrowse.isHidden = true
        libraryBrowse.translatesAutoresizingMaskIntoConstraints = false
        libraryBrowse.onOpenMediaPanel = { [weak self] in
            guard let self else { return }
            self.delegate?.playerViewControllerDidRequestOpenVideo(self)
        }
        libraryBrowse.onPlayAll = { [weak self] in
            self?.playAllFromCurrentLibraryFolder()
        }
        libraryBrowse.onContextAction = { [weak self] action, entry in
            self?.handleLibraryBrowseContextAction(action, entry: entry)
        }
        libraryBrowse.onBatchAction = { [weak self] action, entries in
            self?.handleLibraryBrowseBatchAction(action, entries: entries)
        }
        playbackMiniPreview.isHidden = true
        playbackMiniPreview.translatesAutoresizingMaskIntoConstraints = false
        playbackMiniPreview.onExpand = { [weak self] in
            self?.collapsePlaybackLibraryOverlay()
        }
        playbackMiniPreview.onClose = { [weak self] in
            self?.closePlaybackFromMiniPreview()
        }
        playbackMiniPreview.onTogglePlayPause = { [weak self] in
            self?.togglePlayPause()
        }
        // Library plate sits under the floating mini-preview; yield hits so tiles
        // scrolled under the preview cannot steal clicks meant for the preview.
        libraryBrowse.shouldYieldHitTestToOverlay = { [weak self] pointInWindow in
            guard let self, !self.playbackMiniPreview.isHidden else { return false }
            let local = self.playbackMiniPreview.convert(pointInWindow, from: nil)
            return self.playbackMiniPreview.bounds.contains(local)
        }

        view.addSubview(librarySidebar)
        view.addSubview(libraryBrowse)
        view.addSubview(playbackMiniPreview)

        mediaLibraryController.onChange = { [weak self] in
            guard let self, self.libraryChromeInstalled else { return }
            self.librarySidebar.refresh()
            self.libraryBrowse.refresh()
            self.syncPlaybackLibraryBrowseExpansion()
        }
        mediaLibraryController.onSelectionChange = { [weak self] in
            guard let self, self.libraryChromeInstalled else { return }
            self.libraryBrowse.refreshSelection()
        }

        librarySidebarWidthConstraint = librarySidebar.widthAnchor.constraint(equalToConstant: baseLibrarySidebarWidth)
        libraryBrowseTrailingToEdgeConstraint = libraryBrowse.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        libraryBrowseWidthConstraint = libraryBrowse.widthAnchor.constraint(equalToConstant: imageLibraryBrowseWidth)
        libraryBrowseWidthConstraint?.isActive = false
        NSLayoutConstraint.activate([
            librarySidebar.topAnchor.constraint(equalTo: view.topAnchor),
            librarySidebar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            librarySidebar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            librarySidebarWidthConstraint!,

            libraryBrowse.topAnchor.constraint(equalTo: view.topAnchor),
            libraryBrowse.leadingAnchor.constraint(equalTo: librarySidebar.trailingAnchor),
            libraryBrowse.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            libraryBrowseTrailingToEdgeConstraint!,

            playbackMiniPreview.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            playbackMiniPreview.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16)
        ])
        let previewSize = PlaybackMiniPreviewMetrics.preferredSize(forContentWidth: max(view.bounds.width, 1))
        miniPreviewWidthConstraint = playbackMiniPreview.widthAnchor.constraint(equalToConstant: previewSize.width)
        miniPreviewHeightConstraint = playbackMiniPreview.heightAnchor.constraint(equalToConstant: previewSize.height)
        miniPreviewWidthConstraint?.isActive = true
        miniPreviewHeightConstraint?.isActive = true
        playbackMiniPreview.applyLayoutScale(forWidth: previewSize.width)

        raisePlaybackChromeToFront()
    }

    func openMediaFiles(_ urls: [URL]) {
        _ = handleDroppedURLs(urls, queueOnly: false)
    }

    /// Browse `folder` in the library panel (does not add a permanent library root).
    func openLibraryFolder(_ folder: URL) {
        mediaLibraryController.revealFolder(folder)
        if activeMediaKind == .empty {
            showFullMediaLibrary()
        } else {
            showPlaybackLibrarySidebarOnly()
        }
    }

    func loadVideo(url: URL, replaceCurrent: Bool = true, startAt: CMTime? = nil, forceDirectMpv: Bool = false) {
        pendingVideoLoadWorkItem?.cancel()
        pendingVideoLoadWorkItem = nil
        let run = { [weak self] in
            guard let self else { return }
            self.stashDevelopWorkingForCurrentIfNeeded()
            self.performLoadVideo(
                url: url,
                replaceCurrent: replaceCurrent,
                startAt: startAt,
                forceDirectMpv: forceDirectMpv
            )
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async {
                run()
            }
        }
    }

    private func performLoadVideo(
        url: URL,
        replaceCurrent: Bool,
        startAt: CMTime?,
        forceReload: Bool = false,
        forceDirectMpv: Bool = false
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let samePath = lastLoadRequestURL == url.path
        if !forceReload, samePath, (now - lastLoadRequestAt) < 0.35 {
            print("[DEBUG-playback] skipped duplicate load request path=\(url.path)")
            return
        }
        if fallbackInProgress, currentMediaURL?.standardizedFileURL == url.standardizedFileURL {
            print("[DEBUG-fallback] ignored load; conversion already running for \(url.lastPathComponent)")
            return
        }
        if !forceReload, !isGeneratedFallbackURL(url), isActivelyPlayingSource(url) {
            if let cached = FFmpegVideoFallback.cachedPlayableURL(for: url),
               activePlaybackFileURL == cached {
                print("[DEBUG-playback] already playing cached copy of \(url.lastPathComponent)")
            } else {
                print("[DEBUG-playback] already playing \(url.lastPathComponent)")
            }
            // Explicit re-open (e.g. tile click while mini-preview is up) still wants full chrome.
            dismissSidePanelsForFocusedPlayback()
            ensureLaughVolumeIfPlaying()
            return
        }
        if fallbackInProgress {
            fallbackSessionToken += 1
            fallbackInProgress = false
            fallbackStartedAt = nil
            fallbackResumeTargetSec = nil
            fallbackLastMethod = nil
            FFmpegVideoFallback.terminateRunningProcesses()
            updateSeekBarPreparingState()
            print("[DEBUG-fallback] invalidated due to switch to \(url.lastPathComponent)")
        }
        setPrimarySubtitlesEnabled(false)
        secondarySubtitlesEnabled = false
        cachedSubtitleTracks = []
        bitmapSubtitlesTipShownForPath = nil
        resetNativeSubtitlePresentationForSourceChange()
        stopBitmapSubtitleOverlay()
        cachedBitmapProbeTracks = []

        let previousMediaURL = currentMediaURL
        let switchingSource = previousMediaURL.map {
            $0.standardizedFileURL.path != url.standardizedFileURL.path
        } ?? false

        // Capture resume for the outgoing file BEFORE tearing down mpv/AV clocks.
        if switchingSource {
            persistPlaybackResumePosition(force: true)
            // Until the new item is attached, refuse to paint/persist — the previous
            // AVPlayer item is intentionally left in place (Core Audio), so its clock
            // must not be attributed to the new source.
            blockTimelineUntilItemMatches = true
        }

        if mpvBackendActive {
            stopMpvBackend()
        }
        lastLoadRequestURL = url.path
        lastLoadRequestAt = now
        PlaybackTrace.emit("[DEBUG-playback] Loading video: \(url.path)")
        stopHLSStreamSession()
        videoLoadGeneration += 1
        seekGeneration += 1
        resumePlaybackAfterSeek = false
        isSeekingFromUI = false
        lastPlaybackTraceSecond = -1
        let generation = videoLoadGeneration

        // Drop previous file's preview/duration ownership before retargeting URLs.
        clearPreviewPlaybackState()
        if switchingSource {
            activePlaybackFileURL = nil
            observedItemPlayableURL = nil
            currentTimeLabel.stringValue = "···"
            totalTimeLabel.stringValue = "--:--"
            seekSlider.maxValue = 1
            seekSlider.doubleValue = 0
        }

        if let startAt {
            let sec = CMTimeGetSeconds(startAt)
            pendingStartTimeAfterLoad = sec.isFinite && sec >= 0 ? startAt : nil
        } else if isVideoFileURL(url), !isGeneratedFallbackURL(url),
                  let resumeSec = PlaybackResumeStore.resumeSeconds(for: url) {
            pendingStartTimeAfterLoad = CMTime(seconds: resumeSec, preferredTimescale: 600)
            PlaybackTrace.emit(String(format: "[DEBUG-resume] restore %.2fs path=%@", resumeSec, url.lastPathComponent))
        } else {
            pendingStartTimeAfterLoad = nil
        }

        hideCompatibilityFailure()
        renderMonitor.reset()
        freezeWatchdog.reset()
        audioOutputEnabled = true
        isUserVolumeMuted = false
        lastPlaybackStartedItemID = nil
        committedPlayerItemID = nil
        if previousMediaURL?.standardizedFileURL.path != url.standardizedFileURL.path {
            userDisabledSubtitlesForSourcePath = nil
        }
        currentMediaURL = url
        pendingLibraryFolderReveal = true
        if isVideoFileURL(url) {
            activeMediaKind = .video
        }
        if !isGeneratedFallbackURL(url) {
            beginSecurityScopedAccess(for: url)
            playbackSourceURL = url
            cachedDiscoveredCompanions = CompanionSubtitleDiscovery.discover(for: url)
                + hlsStreamSubtitleCompanions
            syncSubtitleTrackPopUpsToCache()
        }
        lastVideoCodecFourCC = nil
        lastVideoSize = nil
        lastImageSize = nil
        lastAudioSummary = "Loading..."
        lastVideoTrackSummary = "Loading..."
        renderMonitor.videoCodecFourCC = nil
        updateVideoInfoLabels()

        if replaceCurrent,
           !suppressPlaybackHistoryAppend,
           let previousMediaURL,
           !isGeneratedFallbackURL(previousMediaURL) {
            playbackHistory.append(previousMediaURL)
        }

        preparePlayerForVideoSwitch()

        if !isGeneratedFallbackURL(url) {
            if PlaybackErrorFormatter.matchesAccessProbe(url: url) {
                showCompatibilityFailure(PlaybackErrorFormatter.accessDeniedNotice(for: url))
                return
            }
            if PlaybackErrorFormatter.looksLikeMissingFile(url) {
                showCompatibilityFailure(PlaybackErrorFormatter.missingFileNotice(for: url))
                return
            }
        }

        if forceDirectMpv, MpvPlaybackController.isAvailable() {
            if isVideoFileURL(url) {
                enterInstantPlaybackPrepareUI(for: url, probeDuration: false)
            }
            PlaybackTrace.emit("[DEBUG-route] forced mpv path=\(url.path)")
            startDirectMpvPlayback(sourceURL: url, generation: generation)
            return
        }

        if !isGeneratedFallbackURL(url), PlaybackRoutePlanner.prefersFastRemux(for: url) {
            // Open-time route (includes bitmap-only → DirectMpv). Must not use empty Inputs.
            Task {
                if let native = await self.nativeDemuxEngineIfPlayable(url) {
                    await MainActor.run {
                        guard generation == self.videoLoadGeneration else { return }
                        if isVideoFileURL(url) {
                            enterInstantPlaybackPrepareUI(for: url, probeDuration: false)
                        }
                        PlaybackTrace.emit("[DEBUG-route] planned native engine path=\(url.path)")
                        self.startDirectMpvPlayback(sourceURL: url, generation: generation, backend: native)
                    }
                    return
                }
                let route = await PlaybackRoutePlanner.route(for: url)
                await MainActor.run {
                    guard generation == self.videoLoadGeneration else { return }
                    if isVideoFileURL(url) {
                        enterInstantPlaybackPrepareUI(
                            for: url,
                            probeDuration: PlaybackRoutePlanner.shouldProbeSourceDuration(for: route)
                        )
                    }
                    switch route {
                    case .directMpv(let reason):
                        PlaybackTrace.emit("[DEBUG-route] planned mpv (\(reason)) path=\(url.path)")
                        startDirectMpvPlayback(sourceURL: url, generation: generation)
                    case .compatibilityRemux(let reason):
                        PlaybackTrace.emit("[DEBUG-route] planned remux (\(reason)) path=\(url.path)")
                        startPlannedCompatibilityPlayback(sourceURL: url, generation: generation)
                    case .nativeAVFoundation:
                        PlaybackTrace.emit("[DEBUG-route] planned native path=\(url.path)")
                        startNativePlayback(url: url, generation: generation)
                    }
                }
            }
            return
        }

        if isVideoFileURL(url) {
            enterInstantPlaybackPrepareUI(for: url)
        }

        Task {
            await MainActor.run {
                guard generation == self.videoLoadGeneration else { return }
                if forceDirectMpv, MpvPlaybackController.isAvailable() {
                    PlaybackTrace.emit("[DEBUG-route] forced mpv path=\(url.path)")
                    self.startDirectMpvPlayback(sourceURL: url, generation: generation)
                    return
                }
                Task {
                    let route = await PlaybackRoutePlanner.route(for: url)
                    await MainActor.run {
                        guard generation == self.videoLoadGeneration else { return }
                        switch route {
                        case .directMpv(let reason):
                            PlaybackTrace.emit("[DEBUG-route] planned mpv (\(reason)) path=\(url.path)")
                            self.startDirectMpvPlayback(sourceURL: url, generation: generation)
                        case .compatibilityRemux(let reason):
                            PlaybackTrace.emit("[DEBUG-route] planned remux (\(reason)) path=\(url.path)")
                            self.startPlannedCompatibilityPlayback(sourceURL: url, generation: generation)
                        case .nativeAVFoundation:
                            PlaybackTrace.emit("[DEBUG-route] planned native path=\(url.path)")
                            self.startNativePlayback(url: url, generation: generation)
                        }
                    }
                }
            }
        }
    }

    private func isVideoFileURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty { return true }
        let videoExtensions: Set<String> = [
            "mkv", "mp4", "m4v", "mov", "webm", "avi", "flv", "wmv", "ogv",
            "rm", "rmvb", "mpg", "mpeg", "ts", "m2ts", "3gp"
        ]
        return videoExtensions.contains(ext)
    }

    /// Show playback chrome and animated seek bar immediately while remux/decode prepares.
    private func enterInstantPlaybackPrepareUI(for url: URL, probeDuration: Bool = true) {
        playbackPrepareActive = true
        // Prevent prepare UI from re-painting the previous file's duration.
        activePreviewSourceDurationSec = nil
        hideSettingsSheet()
        hideCompatibilityFailure()
        showVideoChrome()
        currentTimeLabel.stringValue = "···"
        totalTimeLabel.stringValue = "--:--"
        seekSlider.maxValue = 1
        seekSlider.doubleValue = 0
        updatePlayPauseButtonIcon()
        updateSeekBarPreparingState()
        if !isGeneratedFallbackURL(url) {
            RecentlyViewedStore.shared.record(url: url, kind: .video)
        }

        guard probeDuration else { return }

        let sourceURL = url.standardizedFileURL
        Task.detached(priority: .utility) { [weak self] in
            let sourceDuration = FFmpegVideoFallback.probeSourceDurationSec(for: url)
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard sourceURL == self.currentMediaURL?.standardizedFileURL else { return }
                self.activePreviewSourceDurationSec = sourceDuration
                if let sourceDuration, sourceDuration > 0 {
                    self.seekSlider.maxValue = sourceDuration
                    self.totalTimeLabel.stringValue = self.formatTime(sourceDuration)
                }
                self.updateSeekBarPreparingState()
            }
        }
    }

    private func flushPendingWindowAspectIfReady() {
        guard pendingWindowAspectRefresh, !playbackPrepareActive, !fallbackInProgress else { return }
        pendingWindowAspectRefresh = false
        delegate?.playerViewController(self, didRequestWindowAspectRatio: resolvedWindowAspectRatio())
    }

    private func leavePlaybackPrepareUI() {
        guard playbackPrepareActive else { return }
        playbackPrepareActive = false
        updateSeekBarPreparingState()
        syncPlaybackBarVisibilityForCurrentState()
        flushPendingWindowAspectIfReady()
        guard usesImmersiveChrome, !immersiveChromePinnedVisible else { return }
        // Keep the transport bar up after a seek-window prepare — but never call
        // noteImmersiveChromePointerActivity / setImmersiveChromeVisible here.
        // Ready-to-play runs during a display-cycle flush; reordering the title strip
        // soft-locks MainActor on Tahoe (and previously SIGSEGVed DesignLibrary).
        if CFAbsoluteTimeGetCurrent() - lastSeekSliderInteractionAt < 4 {
            immersiveChromeVisible = true
            applyPlaybackBarVisible(true, animated: false)
            immersiveChromeHideWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.immersiveChromeHideWorkItem = nil
                guard !self.immersiveChromePinnedVisible else { return }
                self.immersiveChromeVisible = false
                self.applyPlaybackBarVisible(false, animated: false)
            }
            immersiveChromeHideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + ImmersiveWindowChrome.hideDelay, execute: work)
        } else {
            immersiveChromeVisible = false
            applyPlaybackBarVisible(false, animated: false)
        }
    }

    private func startPlannedCompatibilityPlayback(sourceURL: URL, generation: Int) {
        // Do not prefetch full remux here — progressive preview must own the disk first.
        attemptFFmpegFallbackIfNeeded(plannedRoute: true, generation: generation)
    }

    private func startDirectMpvPlayback(
        sourceURL: URL,
        generation: Int,
        backend: AlternatePlaybackBackend? = nil
    ) {
        let backend = backend ?? mpvEngine
        if alternateBackend !== backend {
            alternateBackend.terminate()
            alternateBackend = backend
        }
        beginSecurityScopedAccess(for: sourceURL)
        detachCurrentPlayerItemObserver()
        // Release the AVPlayer item we're leaving. Kept paused, a progressive-HLS item went on
        // retrying its stopped local server (~every 5 s, then failed) and held its buffers and
        // audio queue until the next AVPlayer file. Verified 2026-12-12: no Core Audio or
        // Bluetooth disruption at the switch.
        if player.currentItem != nil {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        committedPlayerItemID = nil
        lastPlaybackStartedItemID = nil
        activePlaybackFileURL = sourceURL
        mpvBackendActive = true
        if LaughDevRuntime.isDevApp, isPlaybackStatsOverlayVisible {
            setPlaybackStatsOverlayVisible(true)
        }
        mpvPlaybackStarted = false
        activeSession = nil
        nativeSubtitleOverlay.setSuppressedForAlternateBackend(true)
        nativeSecondarySubtitleOverlay.setSuppressedForAlternateBackend(true)

        activeMediaKind = .video
        showVideoChrome()
        RecentlyViewedStore.shared.record(url: sourceURL, kind: .video)
        disconnectPlayerFromVideoSurfaces()
        playerSurfaceView.setMpvEmbeddingActive(true)
        scheduleMpvEmbed(sourceURL: sourceURL, generation: generation, attempt: 0)
    }

    private func scheduleMpvEmbed(sourceURL: URL, generation: Int, attempt: Int) {
        let attemptEmbed = { [weak self] in
            guard let self, generation == self.videoLoadGeneration else { return }
            // Do not force nested layoutSubtreeIfNeeded — on Tahoe that recurses into
            // DesignLibrary-backed vibrancy and can SIGSEGV. Bounds from the last pass are enough.
            let surfaceReady = self.playerSurfaceView.window != nil
                && self.playerSurfaceView.bounds.width > 1
                && self.playerSurfaceView.bounds.height > 1
            let hostView = self.playerSurfaceView.mpvHostViewIfEmbedded
            if !surfaceReady || hostView == nil {
                if attempt < 12 {
                    PlaybackTrace.emit("[DEBUG-mpv] embedding not ready attempt=\(attempt); retrying")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        self?.scheduleMpvEmbed(sourceURL: sourceURL, generation: generation, attempt: attempt + 1)
                    }
                    return
                }
                PlaybackTrace.emit("[DEBUG-mpv] embedding view not ready; falling back to remux")
                self.mpvBackendActive = false
                self.playerSurfaceView.setMpvEmbeddingActive(false)
                self.startPlannedCompatibilityPlayback(sourceURL: sourceURL, generation: generation)
                return
            }

            self.wireMpvCallbacks(generation: generation, sourceURL: sourceURL)

            self.alternateBackend.load(url: sourceURL, hostView: hostView!) { [weak self] result in
                guard let self, generation == self.videoLoadGeneration else { return }
                switch result {
                case .success:
                    self.leavePlaybackPrepareUI()
                    self.finishMpvPlaybackStart(sourceURL: sourceURL, generation: generation)
                case .failed(let message):
                    PlaybackTrace.emit("[DEBUG-mpv] load failed: \(message); falling back to remux")
                    self.stopMpvBackend()
                    self.startPlannedCompatibilityPlayback(sourceURL: sourceURL, generation: generation)
                }
            }
        }
        if Thread.isMainThread {
            attemptEmbed()
        } else {
            DispatchQueue.main.async {
                attemptEmbed()
            }
        }
    }

    private func wireMpvCallbacks(generation: Int, sourceURL: URL) {
        alternateBackend.onTimeUpdate = { [weak self] _, _ in
            guard let self, generation == self.videoLoadGeneration, self.mpvBackendActive else { return }
            self.updateTimelineUI()
        }
        alternateBackend.onPauseChanged = { [weak self] _ in
            guard let self, generation == self.videoLoadGeneration else { return }
            self.updatePlayPauseButtonIcon()
        }
        alternateBackend.onPlaybackEnded = { [weak self] in
            guard let self, generation == self.videoLoadGeneration, self.mpvBackendActive else { return }
            self.handleMpvPlaybackEnded()
        }
        alternateBackend.onReady = nil
    }

    private func finishMpvPlaybackStart(sourceURL: URL, generation: Int) {
        guard generation == videoLoadGeneration, mpvBackendActive else { return }
        activeSession = MpvPlaybackSession(controller: alternateBackend)
        mpvPlaybackStarted = true
        activePlaybackFileURL = sourceURL
        isMutedForSwitch = false
        if audioOutputEnabled {
            applyEffectivePlaybackVolume()
            updateVolumeMuteButtonIcon()
        }
        activeSession?.setRate(preferredPlaybackRate)
        updatePlayPauseButtonIcon()

        let pending = pendingStartTimeAfterLoad
        pendingStartTimeAfterLoad = nil
        let pendingSec = pending.map { CMTimeGetSeconds($0) } ?? 0
        var targetSec = (pendingSec.isFinite && pendingSec >= 0) ? pendingSec : 0
        let knownDuration = activeSession?.durationSec ?? 0
        if knownDuration.isFinite, knownDuration > 1, targetSec > knownDuration {
            PlaybackTrace.emit(String(
                format: "[DEBUG-resume] clamp/discard %.2fs > duration %.2fs — start at 0",
                targetSec,
                knownDuration
            ))
            PlaybackResumeStore.clear(for: sourceURL)
            targetSec = 0
        }

        let shouldPlay = pendingResumePlayingAfterLoad ?? true
        pendingResumePlayingAfterLoad = nil

        let start = { [weak self] in
            guard let self, generation == self.videoLoadGeneration, self.mpvBackendActive else { return }
            let resumePlayback = {
                if shouldPlay {
                    self.activeSession?.play()
                } else {
                    self.activeSession?.pause()
                }
                self.updatePlayPauseButtonIcon()
                self.updateTimelineUI()
            }
            if targetSec > 0.05 {
                self.activeSession?.seek(to: targetSec, exact: true) { _ in
                    resumePlayback()
                }
            } else {
                resumePlayback()
            }
            self.startMpvTimelinePolling()
            self.refreshMpvDebugMetadata()
            self.applyPlaybackEQToActiveMpv()
            Task { @MainActor in
                let companions = CompanionSubtitleDiscovery.discover(for: sourceURL)
                let controller = self.alternateBackend
                await Task.detached {
                    controller.prepareSubtitleTracks(companionURLs: companions.map(\.url))
                }.value
                await self.refreshAudioTrackPicker()
                await self.refreshSubtitleSettings()
                await self.applyPendingCompanionSubtitleSelectionIfNeeded()
                await self.applySubtitleAppearanceToPlayback()
            }
            PlaybackTrace.emit("[DEBUG-mpv] playback started path=\(sourceURL.path)")
            self.maybeStartSwitchStressHarness(generation: generation)
            Task { @MainActor in
                await PlaybackSmoothnessHarness.run(
                    generation: generation,
                    currentGeneration: { self.videoLoadGeneration },
                    player: { self.player },
                    playbackRate: {
                        if self.mpvBackendActive {
                            return self.activeSession?.isPlaying == true ? self.preferredPlaybackRate : 0
                        }
                        return self.player.rate
                    },
                    currentTimeSec: {
                        if self.mpvBackendActive, let session = self.activeSession {
                            return session.currentTimeSec
                        }
                        return CMTimeGetSeconds(self.player.currentTime())
                    },
                    sourcePath: { self.playbackSourceURL?.path ?? self.currentMediaURL?.path },
                    playablePath: { self.observedItemPlayableURL?.path ?? self.activePlaybackFileURL?.path },
                    isPreview: { self.isPreviewPlaybackActive },
                    refusesExtend: { self.activePreviewRefusesExtend },
                    isMpv: { self.mpvBackendActive }
                )
            }
            if #available(macOS 14.4, *) {
                Task { @MainActor in
                    await NativeAVSoakHarness.run(
                        generation: generation,
                        currentGeneration: { self.videoLoadGeneration },
                        native: { self.alternateBackend as? NativeDemuxPlayer },
                        backendName: { self.alternateBackend.backendName },
                        isPlaying: { self.activeSession?.isPlaying == true },
                        currentTimeSec: { self.activeSession?.currentTimeSec ?? 0 }
                    )
                }
            }
        }
        start()
    }

    private func maybeStartMarketingScene() {
        guard MarketingSceneHarness.isEnabled else { return }
        MarketingSceneHarness.startIfNeeded(hooks: MarketingSceneHarness.Hooks(
            isReady: { [weak self] in self?.player.currentItem?.status == .readyToPlay },
            rate: { [weak self] in self?.player.rate ?? 0 },
            time: { [weak self] in
                guard let self else { return 0 }
                return CMTimeGetSeconds(self.player.currentTime())
            },
            seekBy: { [weak self] delta in self?.commandSeek(bySeconds: delta) },
            togglePlayPause: { [weak self] in self?.commandTogglePlayPause() },
            subtitleTracks: { [weak self] in self?.cachedSubtitleTracks ?? [] },
            selectPrimary: { [weak self] index in
                guard let self else { return }
                guard let index, index < self.cachedSubtitleTracks.count else {
                    if self.primarySubtitlesEnabled { self.playbackSubtitleTogglePressed() }
                    return
                }
                self.userDisabledSubtitlesForSourcePath = nil
                self.subtitlesSettings.primaryEnabledSwitch.applySwitchState(true)
                self.setPrimarySubtitlesEnabled(true)
                self.suppressSubtitlePopUpAction = true
                self.subtitlesSettings.primaryTrackPopUp.selectItem(at: index + 1)
                self.suppressSubtitlePopUpAction = false
                await self.applyPrimarySubtitleFromUI(enabled: true)
                self.updatePlaybackSubtitleToggle()
            },
            selectSecondary: { [weak self] index in
                guard let self else { return }
                guard let index, index < self.cachedSubtitleTracks.count else {
                    self.secondarySubtitlesEnabled = false
                    self.subtitlesSettings.secondaryEnabledSwitch.applySwitchState(false)
                    await self.applySecondarySubtitleFromUI(enabled: false)
                    return
                }
                self.secondarySubtitlesEnabled = true
                self.subtitlesSettings.secondaryEnabledSwitch.applySwitchState(true)
                self.suppressSubtitlePopUpAction = true
                self.subtitlesSettings.secondaryTrackPopUp.selectItem(at: index + 1)
                self.suppressSubtitlePopUpAction = false
                await self.applySecondarySubtitleFromUI(enabled: true)
                self.updateSubtitleControlsAvailability()
            },
            primaryText: { [weak self] in self?.nativeSubtitleOverlay.displayedText ?? "" },
            secondaryText: { [weak self] in self?.nativeSecondarySubtitleOverlay.displayedText ?? "" },
            setChromeVisible: { [weak self] visible in
                guard let self else { return }
                self.marketingChromePinned = visible
                if visible {
                    self.noteImmersiveChromePointerActivity()
                } else {
                    self.immersiveChromeHideWorkItem?.cancel()
                    self.immersiveChromeHideWorkItem = nil
                    self.setImmersiveChromeVisible(false, animated: false)
                }
            },
            openSettings: { [weak self] tab in
                guard let self else { return }
                self.showSettingsSheet()
                self.selectVideoSettingsTab(index: tab)
            },
            openLibrary: { [weak self] folder in
                guard let self else { return }
                self.showPlaybackLibraryPanel()
                self.mediaLibraryController.revealFolder(folder)
            },
            setContentSize: { [weak self] size in
                guard let window = self?.view.window else { return }
                window.setContentSize(size)
                window.center()
            }
        ))
    }

    private func maybeStartSoakHarness() {
        maybeStartMarketingScene()
        guard PlaybackSoakHarness.isEnabled else { return }
        PlaybackSoakHarness.startIfNeeded(hooks: PlaybackSoakHarness.Hooks(
            currentMediaPath: { [weak self] in self?.currentMediaURL?.path },
            isReady: { [weak self] in
                guard let self else { return false }
                if self.mpvBackendActive { return self.mpvPlaybackStarted }
                return self.player.currentItem?.status == .readyToPlay
            },
            rate: { [weak self] in
                guard let self else { return 0 }
                if self.mpvBackendActive {
                    return self.activeSession?.isPlaying == true ? self.preferredPlaybackRate : 0
                }
                return self.player.rate
            },
            time: { [weak self] in
                guard let self else { return 0 }
                if self.mpvBackendActive, let session = self.activeSession {
                    return session.currentTimeSec
                }
                return CMTimeGetSeconds(self.player.currentTime())
            },
            duration: { [weak self] in self?.seekSlider.maxValue ?? 0 },
            loadVideo: { [weak self] url in self?.loadVideo(url: url, replaceCurrent: true) },
            seekBy: { [weak self] delta in self?.commandSeek(bySeconds: delta) },
            togglePlayPause: { [weak self] in self?.commandTogglePlayPause() },
            stepSpeed: { [weak self] step in self?.commandStepPlaybackSpeed(by: step) },
            resetSpeed: { [weak self] in self?.commandResetPlaybackSpeed() },
            subtitleTracks: { [weak self] in self?.cachedSubtitleTracks ?? [] },
            selectSubtitle: { [weak self] index in
                guard let self, index < self.cachedSubtitleTracks.count else { return }
                self.userDisabledSubtitlesForSourcePath = nil
                self.subtitlesSettings.primaryEnabledSwitch.applySwitchState(true)
                self.setPrimarySubtitlesEnabled(true)
                self.suppressSubtitlePopUpAction = true
                self.subtitlesSettings.primaryTrackPopUp.selectItem(at: index + 1)
                self.suppressSubtitlePopUpAction = false
                await self.applyPrimarySubtitleFromUI(enabled: true)
                self.updatePlaybackSubtitleToggle()
            },
            setSubtitlesEnabled: { [weak self] enabled in
                guard let self else { return }
                if enabled != self.primarySubtitlesEnabled {
                    self.playbackSubtitleTogglePressed()
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            },
            subtitlesEnabled: { [weak self] in self?.primarySubtitlesEnabled ?? false },
            displayedSubtitle: { [weak self] in self?.nativeSubtitleOverlay.displayedText ?? "" }
        ))
    }

    private static var switchStressHarnessStarted = false

    private func maybeStartSwitchStressHarness(generation: Int) {
        maybeStartSoakHarness()
        guard PlaybackSwitchStressHarness.isEnabled else { return }
        guard !Self.switchStressHarnessStarted else { return }
        Self.switchStressHarnessStarted = true
        Task { @MainActor in
            await PlaybackSwitchStressHarness.run(
                generation: generation,
                currentGeneration: { [weak self] in self?.videoLoadGeneration ?? -1 },
                currentSourceURL: { [weak self] in
                    self?.playbackSourceURL ?? self?.currentMediaURL
                },
                loadVideo: { [weak self] url in
                    self?.loadVideo(url: url, replaceCurrent: true)
                },
                seekBySeconds: { [weak self] delta in
                    self?.commandSeek(bySeconds: delta)
                },
                playbackRate: { [weak self] in
                    guard let self else { return 0 }
                    if self.mpvBackendActive {
                        return self.activeSession?.isPlaying == true ? self.preferredPlaybackRate : 0
                    }
                    return self.player.rate
                },
                currentTimeSec: { [weak self] in
                    guard let self else { return 0 }
                    if let source = self.playbackSourceURL ?? self.currentMediaURL {
                        if self.mpvBackendActive {
                            guard self.mpvPlaybackStarted else { return 0 }
                        } else if self.player.currentItem != nil,
                                  !self.currentPlayerItemMatchesSource(source) {
                            return 0
                        }
                    }
                    if self.mpvBackendActive, let session = self.activeSession {
                        return session.currentTimeSec
                    }
                    return CMTimeGetSeconds(self.player.currentTime())
                },
                durationSec: { [weak self] in
                    guard let self else { return 0 }
                    if let source = self.playbackSourceURL ?? self.currentMediaURL {
                        if self.mpvBackendActive {
                            guard self.mpvPlaybackStarted else {
                                return self.activePreviewSourceDurationSec ?? 0
                            }
                        } else if self.player.currentItem != nil,
                                  !self.currentPlayerItemMatchesSource(source) {
                            // Stale AV item from previous file — never report its duration.
                            return self.activePreviewSourceDurationSec ?? 0
                        }
                    }
                    if self.mpvBackendActive, let session = self.activeSession {
                        let d = session.durationSec
                        return d.isFinite && d > 0 ? d : (self.activePreviewSourceDurationSec ?? 0)
                    }
                    // Capped AAC progressive reports ~120s on the AV item — use source duration.
                    if self.isPreviewPlaybackActive,
                       let preview = self.activePreviewSourceDurationSec,
                       preview > 0 {
                        return preview
                    }
                    if let item = self.player.currentItem {
                        let d = CMTimeGetSeconds(item.duration)
                        if d.isFinite, d > 0 { return d }
                    }
                    if let preview = self.activePreviewSourceDurationSec, preview > 0 {
                        return preview
                    }
                    return 0
                }
            )
        }
    }

    private func refreshMpvDebugMetadata() {
        lastVideoTrackSummary = alternateBackend.backendName
        lastAudioSummary = alternateBackend.backendName
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.mpvBackendActive else { return }
            let codec = self.alternateBackend.videoCodecTag()
            DispatchQueue.main.async {
                guard self.mpvBackendActive else { return }
                if let codec {
                    self.lastVideoCodecFourCC = codec
                    self.renderMonitor.videoCodecFourCC = codec
                }
                self.updateVideoInfoLabels()
            }
        }
    }

    private func handleMpvPlaybackEnded() {
        playbackEndedCount += 1
        if let source = playbackSourceURL ?? currentMediaURL, !isGeneratedFallbackURL(source) {
            PlaybackResumeStore.clear(for: source)
        }
        if !queue.isEmpty {
            playNextInQueue()
            return
        }
        guard SettingsStore.shared.loopPlaybackEnabled else { return }
        activeSession?.seek(to: 0, exact: true) { [weak self] _ in
            self?.activeSession?.play()
            self?.updatePlayPauseButtonIcon()
        }
    }

    /// Ends seen by either backend (validation harness).
    private var playbackEndedCount = 0
    private static var nativeValidationStarted = false

    /// `LAUGH_NATIVE_VALIDATE` end-to-end harness (NativeEngineValidationHarness); off otherwise.
    private func maybeStartNativeValidationHarness() {
        guard #available(macOS 14.4, *), NativeEngineValidationHarness.isEnabled, !Self.nativeValidationStarted else { return }
        Self.nativeValidationStarted = true
        let hooks = NativeEngineValidationHooks(
            load: { [weak self] url in self?.loadVideo(url: url, replaceCurrent: true) },
            sourcePath: { [weak self] in (self?.playbackSourceURL ?? self?.currentMediaURL)?.standardizedFileURL.path },
            backend: { [weak self] in
                guard let self else { return "none" }
                return self.mpvBackendActive ? self.alternateBackend.backendName : "avplayer"
            },
            started: { [weak self] in
                guard let self else { return false }
                return self.mpvBackendActive ? self.mpvPlaybackStarted : self.player.currentItem?.status == .readyToPlay
            },
            time: { [weak self] in
                guard let self else { return 0 }
                if self.mpvBackendActive { return self.activeSession?.currentTimeSec ?? 0 }
                return CMTimeGetSeconds(self.player.currentTime())
            },
            duration: { [weak self] in
                guard let self else { return 0 }
                if self.mpvBackendActive { return self.activeSession?.durationSec ?? 0 }
                return self.player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? 0
            },
            isPlaying: { [weak self] in
                guard let self else { return false }
                if self.mpvBackendActive { return self.activeSession?.isPlaying == true }
                return self.player.rate > 0
            },
            seekBy: { [weak self] delta in self?.commandSeek(bySeconds: delta) },
            seekTo: { [weak self] sec in
                self?.performCooperativeSeek(to: CMTime(seconds: sec, preferredTimescale: 600), precise: true)
            },
            togglePlayPause: { [weak self] in self?.togglePlayPause() },
            setSpeed: { [weak self] rate in self?.applyPlaybackSpeed(rate, persist: false) },
            audioTracks: { [weak self] in self?.cachedAudioTracks ?? [] },
            selectAudio: { [weak self] index in
                guard let self else { return false }
                let popUp = self.audioSettings.trackPopUp
                guard index + 1 < popUp.numberOfItems else { return false }
                popUp.selectItem(at: index + 1)
                self.audioTrackPopUpChanged(popUp)
                return true
            },
            subtitleTracks: { [weak self] in self?.cachedSubtitleTracks ?? [] },
            selectSubtitle: { [weak self] index in
                guard let self else { return false }
                let popUp = self.subtitlesSettings.primaryTrackPopUp
                let item = (index ?? -1) + 1
                guard item < popUp.numberOfItems else { return false }
                popUp.selectItem(at: item)
                self.primarySubtitleTrackChanged()
                return true
            },
            endedCount: { [weak self] in self?.playbackEndedCount ?? 0 },
            native: { [weak self] in
                guard let self, self.mpvBackendActive else { return nil }
                return self.alternateBackend as? NativeDemuxPlayer
            }
        )
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await NativeEngineValidationHarness.run(hooks: hooks)
        }
    }

    /// NativeDemuxEngine for complete files it can play with original audio; nil keeps the
    /// existing routes (downloading files, unsupported codecs, older macOS, App Store builds).
    private func nativeDemuxEngineIfPlayable(_ url: URL) async -> AlternatePlaybackBackend? {
        guard let engine = nativeDemuxEngine,
              ProcessInfo.processInfo.environment["LAUGH_DISABLE_NATIVE_ENGINE"] != "1" else { return nil }
        let started = CFAbsoluteTimeGetCurrent()
        let verdict: String? = await Task.detached(priority: .userInitiated) {
            if IncompleteMediaProbe.looksLikeIncompleteDownload(at: url) { return "still downloading" }
            guard #available(macOS 14.4, *) else { return "macOS < 14.4" }
            switch NativeDemuxPlayer.verdict(for: url) {
            case .playable: return nil
            case .unsupported(let reason): return reason
            }
        }.value
        PlaybackTrace.emit(String(
            format: "[DEBUG-route] native engine %@ in %.0f ms path=%@",
            verdict.map { "skipped (\($0))" } ?? "accepted",
            (CFAbsoluteTimeGetCurrent() - started) * 1000,
            url.lastPathComponent
        ))
        return verdict == nil ? engine : nil
    }

    private func stopMpvBackend() {
        stopMpvTimelinePolling()
        alternateBackend.onTimeUpdate = nil
        alternateBackend.onPauseChanged = nil
        alternateBackend.onPlaybackEnded = nil
        alternateBackend.onReady = nil
        alternateBackend.terminate()
        mpvBackendActive = false
        mpvPlaybackStarted = false
        if activeSession is MpvPlaybackSession {
            activeSession = nil
        }
        nativeSubtitleOverlay.setSuppressedForAlternateBackend(false)
        nativeSecondarySubtitleOverlay.setSuppressedForAlternateBackend(false)
        playerSurfaceView.setMpvEmbeddingActive(false)
    }

    private func startMpvTimelinePolling() {
        stopMpvTimelinePolling()
        mpvTimelineTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updateTimelineUI()
            let seconds = self.alternateBackend.currentTimeSec()
            let tick = Int(seconds)
            if tick != self.lastPlaybackTraceSecond {
                self.lastPlaybackTraceSecond = tick
                self.tracePlaybackTick(seconds: seconds)
            }
        }
    }

    private func stopMpvTimelinePolling() {
        mpvTimelineTimer?.invalidate()
        mpvTimelineTimer = nil
    }

    private func startNativePlayback(url: URL, generation: Int) {
        stopMpvBackend()
        Task {
            let result = await VideoAssetLoader.resolvePlayableAsset(for: url)
            await MainActor.run {
                guard generation == self.videoLoadGeneration else { return }
                switch result {
                case .success(let asset):
                    self.attachResolvedVideo(asset: asset, url: url, generation: generation)
                case .failure(let failure):
                    print("[DEBUG-playback] native open failed: \(failure.debugDetails)")
                    if failure.offersFileAccessSettings {
                        self.showCompatibilityFailure(failure)
                    } else {
                        self.handleNativePlaybackUnavailable(failure.userMessage)
                    }
                }
            }
        }
    }

    private func resolveAndAttach(playableURL: URL, sourceURL: URL, generation: Int) {
        Task {
            let result = await VideoAssetLoader.resolvePlayableAsset(for: playableURL)
            await MainActor.run {
                guard generation == self.videoLoadGeneration else { return }
                switch result {
                case .success(let asset):
                    self.attachResolvedVideo(
                        asset: asset,
                        url: playableURL,
                        generation: generation,
                        recentsURL: sourceURL
                    )
                    self.currentMediaURL = sourceURL
                    self.playbackSourceURL = sourceURL
                case .failure(let failure):
                    print("[DEBUG-playback] cached open failed: \(failure.debugDetails)")
                    // Remux/preview URLs that AVFoundation rejects must not re-enter the remux
                    // loop (terminate + wipe + remux forever while the tip stays up).
                    if self.isGeneratedFallbackURL(playableURL) {
                        self.leavePlaybackPrepareUI()
                        if IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL) {
                            self.showCompatibilityFailure(
                                PlaybackErrorFormatter.stillDownloadingNotice(for: sourceURL)
                            )
                        } else {
                            self.showCompatibilityFailure(
                                PlaybackErrorFormatter.remuxFailedNotice(for: sourceURL)
                            )
                        }
                        return
                    }
                    self.attemptFFmpegFallbackIfNeeded()
                }
            }
        }
    }

    private func attachResolvedVideo(
        asset: AVURLAsset,
        url: URL,
        generation: Int,
        recentsURL: URL? = nil
    ) {
        stopMpvBackend()
        beginSecurityScopedAccess(for: url)
        let item = AVPlayerItem(asset: asset)
        // Incomplete tip / seek-window packages share the disk with the torrent writer;
        // remux packages share it with background ffmpeg. Deeper cushion avoids
        // frame-by-frame picture when I/O spikes.
        // HLS stream: AVPlayer's default buffering. A small cap (12s) starves playback once the
        // playlist stops growing at a download stall (AVPlayer ends the stream after ~45s).
        item.preferredForwardBufferDuration = hlsStreamActive
            ? 0
            : IncompletePlaybackUpgrade.preferredForwardBufferDurationSec(
                isGeneratedFallback: isGeneratedFallbackURL(url),
                incompleteTipSession: activePreviewRefusesExtend
            )
        item.audioTimePitchAlgorithm = .spectral
        PlaybackPipelinePolicy.configure(item)
        activePlaybackGeneration = generation
        observedItemLoadGeneration = generation
        if let previousItem = observedItem, previousItem !== item {
            previousItem.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.status))
        }
        observedItem = item
        observedItemPlayableURL = url
        item.addObserver(self, forKeyPath: #keyPath(AVPlayerItem.status), options: [.new, .initial], context: nil)

        // Tip / seek-window reattach must NOT rebuild immersive title chrome mid-layout —
        // raisePlaybackChromeToFront + title sync nests into Tahoe DesignLibrary and SIGSEGVs.
        let chromeAlreadyVideo = activeMediaKind == .video
            && !playerSurfaceView.isHidden
            && controlsContainer.superview != nil
        activeMediaKind = .video
        if chromeAlreadyVideo {
            if !mpvBackendActive {
                connectPlayerToVideoSurfaces()
            }
            playerSurfaceView.isHidden = false
            updatePlayPauseButtonIcon()
        } else {
            showVideoChrome()
        }
        let historyURL = recentsURL ?? (isGeneratedFallbackURL(url) ? nil : url)
        if let historyURL {
            RecentlyViewedStore.shared.record(url: historyURL, kind: .video)
        }
        updateAspectRatio(asset: asset)
        updatePlayPauseButtonIcon()
        // Do not updateTimelineUI() before replaceCurrentItem — the previous item is still
        // on the player and would paint the wrong duration onto this source.

        // Item must be the player's current item before status can leave `.unknown`.
        if !chromeAlreadyVideo {
            connectPlayerToVideoSurfaces()
        }
        let attachItem = { [weak self] in
            guard let self, generation == self.videoLoadGeneration else { return }
            self.player.replaceCurrentItem(with: item)
            print("[DEBUG-playback] attached item status=\(item.status.rawValue) for \(url.lastPathComponent)")
            self.scheduleCommitWhenReady(item: item, playableURL: url, generation: generation)
        }
        // Brief delay after pause lets Core Audio release the old decoder before we swap items.
        // Also clears the CA display-cycle so replaceCurrentItem doesn't layout into DesignLibrary.
        if player.currentItem != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: attachItem)
        } else {
            attachItem()
        }
    }

    private func scheduleCommitWhenReady(item: AVPlayerItem, playableURL: URL, generation: Int) {
        if item.status == .readyToPlay {
            commitPlayerItem(item, playableURL: playableURL, generation: generation)
            return
        }
        if item.status == .failed {
            let details = PlaybackErrorFormatter.describe(item.error)
            print("[DEBUG-playback] item failed before commit: \(details)")
            return
        }

        Task { @MainActor in
            let deadline = CFAbsoluteTimeGetCurrent() + 20
            while CFAbsoluteTimeGetCurrent() < deadline {
                guard generation == self.observedItemLoadGeneration, item === self.observedItem else {
                    print("[DEBUG-playback] wait-for-ready cancelled (newer load)")
                    return
                }
                if item.status == .readyToPlay {
                    self.commitPlayerItem(item, playableURL: playableURL, generation: generation)
                    return
                }
                if item.status == .failed {
                    print("[DEBUG-playback] item failed while waiting to commit")
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            print("[DEBUG-playback] timed out waiting for readyToPlay on \(playableURL.lastPathComponent)")
        }
    }

    /// Swap to the new item only once it is ready — avoids half-open audio decoder churn.
    private func commitPlayerItem(_ item: AVPlayerItem, playableURL: URL, generation: Int) {
        let itemID = ObjectIdentifier(item)
        guard committedPlayerItemID != itemID else {
            print("[DEBUG-playback] commit skipped: already committed this item")
            return
        }
        guard generation == videoLoadGeneration else {
            print("[DEBUG-playback] stale commit ignored gen=\(generation) current=\(videoLoadGeneration)")
            return
        }
        guard item === observedItem else {
            print("[DEBUG-playback] commit skipped: item is no longer current")
            return
        }
        committedPlayerItemID = itemID
        activePlaybackFileURL = playableURL

        connectPlayerToVideoSurfaces()
        if player.currentItem !== item {
            player.replaceCurrentItem(with: item)
            print("[DEBUG-playback] committed player item (replaced on player)")
        } else {
            print("[DEBUG-playback] committed player item (already current, starting playback)")
        }
        beginPlaybackWhenReady(item: item, generation: generation)
    }

    private func isCurrentPlaybackItem(_ item: AVPlayerItem) -> Bool {
        item === observedItem && item === player.currentItem
    }

    /// True when the player's current item is the same logical source (native path or remux of it).
    private func currentPlayerItemMatchesSource(_ sourceURL: URL) -> Bool {
        guard let asset = player.currentItem?.asset as? AVURLAsset else { return false }
        return PlaybackSourceIdentity.playerURL(
            asset.url,
            matchesSource: sourceURL,
            remuxURLs: knownRemuxURLs(for: sourceURL)
        )
    }

    /// Remux / progressive preview URLs tracked for `sourceURL` right now.
    /// Hot path — must not call `cachedPlayableURL` (disk/ffprobe); that stalled every timeline tick.
    private func knownRemuxURLs(for sourceURL: URL) -> [URL] {
        let source = sourceURL.standardizedFileURL
        guard playbackSourceURL?.standardizedFileURL == source else { return [] }
        var urls: [URL] = []
        if let active = activePlaybackFileURL, isGeneratedFallbackURL(active) {
            urls.append(active)
        }
        if let observed = observedItemPlayableURL, isGeneratedFallbackURL(observed) {
            urls.append(observed)
        }
        return urls
    }

    private func clearTimelineBlockIfItemMatches() {
        guard blockTimelineUntilItemMatches else { return }
        guard let source = playbackSourceURL ?? currentMediaURL else { return }
        if mpvBackendActive {
            guard mpvPlaybackStarted else { return }
            if let active = activePlaybackFileURL?.standardizedFileURL {
                let sourcePath = source.standardizedFileURL
                let ok = active == sourcePath
                    || (isGeneratedFallbackURL(active) && playbackSourceURL?.standardizedFileURL == sourcePath)
                guard ok else { return }
            }
            blockTimelineUntilItemMatches = false
            return
        }
        guard currentPlayerItemMatchesSource(source) else { return }
        blockTimelineUntilItemMatches = false
    }

    private func isActivelyPlayingSource(_ url: URL) -> Bool {
        guard activeMediaKind == .video else { return false }
        guard playbackSourceURL?.standardizedFileURL == url.standardizedFileURL else { return false }
        if mpvBackendActive {
            return mpvPlaybackStarted
        }
        guard committedPlayerItemID != nil, player.currentItem != nil else { return false }
        return lastPlaybackStartedItemID != nil || player.rate > 0
    }

    private func beginPlaybackWhenReady(item: AVPlayerItem, generation: Int) {
        let itemID = ObjectIdentifier(item)
        if lastPlaybackStartedItemID == itemID {
            return
        }
        guard generation == videoLoadGeneration else {
            print("[DEBUG-playback] ignored stale ready_to_play generation=\(generation) current=\(videoLoadGeneration)")
            return
        }
        guard isCurrentPlaybackItem(item) else {
            print("[DEBUG-playback] ignored ready_to_play for detached item")
            return
        }
        lastPlaybackStartedItemID = itemID

        PlaybackTrace.emit("[DEBUG-playback] Ready to play")
        // Seek-window / tip reattach: chrome is already video — skip full showVideoChrome()
        // (raisePlaybackChromeToFront + title sync) which nested layout into DesignLibrary.
        if activeMediaKind != .video || playerSurfaceView.isHidden || controlsContainer.superview == nil {
            showVideoChrome()
        } else {
            syncPlaybackBarVisibilityForCurrentState()
            updatePlayPauseButtonIcon()
        }

        let pending = pendingStartTimeAfterLoad ?? .zero
        let pendingSec = CMTimeGetSeconds(pending)
        let target = (pendingSec.isFinite && pendingSec >= 0) ? pending : .zero
        pendingStartTimeAfterLoad = nil

        let startPlayback = { [weak self] in
            guard let self else { return }
            guard generation == self.videoLoadGeneration, self.isCurrentPlaybackItem(item) else { return }
            let health = PlaybackBufferHealth.classify(
                keepUp: item.isPlaybackLikelyToKeepUp,
                empty: item.isPlaybackBufferEmpty,
                full: item.isPlaybackBufferFull
            )
            PlaybackTrace.emit(String(
                format: "[DEBUG-playback] start_play buffer=%@ keepUp=%@ empty=%@ full=%@",
                health.logLabel,
                item.isPlaybackLikelyToKeepUp.description,
                item.isPlaybackBufferEmpty.description,
                item.isPlaybackBufferFull.description
            ))
            let finishStart = {
                self.restoreAudioAfterSwitchSmoothly()
                let shouldPlay = self.pendingResumePlayingAfterLoad ?? true
                self.pendingResumePlayingAfterLoad = nil
                if shouldPlay {
                    self.startPlaybackAtPreferredRate()
                } else {
                    self.player.pause()
                }
                if let startedAt = self.fallbackStartedAt {
                    let totalMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000
                    let currentSec = CMTimeGetSeconds(target)
                    let resumeDelta = self.fallbackResumeTargetSec.map { abs(currentSec - $0) } ?? 0
                    let method = self.fallbackLastMethod ?? "unknown"
                    print(String(format: "[DEBUG-fallback] handoff ready method=%@ total=%.2fms resumeTarget=%.3fs resumeDelta=%.3fs", method, totalMs, currentSec, resumeDelta))
                    self.fallbackStartedAt = nil
                    // Progressive preview defers deep resume until full remux upgrade — do not
                    // clear that target on the early preview handoff (was seeking to ~4s).
                    let deferredDeepResume = method == "remux-preview"
                        && (self.fallbackResumeTargetSec ?? 0) > 2
                    if !deferredDeepResume {
                        self.fallbackResumeTargetSec = nil
                    }
                    self.fallbackLastMethod = nil
                }
                self.logPlaybackHealthSnapshot(reason: "ready_to_play", item: item)
                self.updatePlayPauseButtonIcon()
                self.progressiveExtendInProgress = false
                self.leavePlaybackPrepareUI()
                self.updateTimelineUI()
                if self.shouldMonitorVideoRendering(codec: self.lastVideoCodecFourCC) {
                    self.renderMonitor.videoCodecFourCC = self.lastVideoCodecFourCC
                    self.renderMonitor.beginMonitoring(player: self.player, item: item) { [weak self] message in
                        self?.handleRenderFailure(message)
                    }
                }
                self.startFreezeWatchdog(for: item)
                self.startTipPackageStallMonitorIfNeeded()
                // Defer track refresh off the Ready-to-play display cycle — probing dozens of
                // remux subtitle tracks right here wedged MainActor after seek-window attach.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard generation == self.videoLoadGeneration else { return }
                    await self.refreshAudioTrackPicker()
                    await self.refreshSubtitleSettings()
                }
                self.maybeStartSwitchStressHarness(generation: generation)
                Task { @MainActor in
                    await PlaybackChromeStressHarness.run(
                        generation: generation,
                        currentGeneration: { self.videoLoadGeneration },
                        setChromeVisible: { visible in
                            self.setImmersiveChromeVisible(visible, animated: false)
                        },
                        prepareFullscreen: {
                            self.prepareImmersiveChromeForFullscreenToggle()
                        },
                        toggleFullscreen: {
                            self.view.window?.toggleFullScreen(nil)
                        }
                    )
                }
                // Seek-stress fights incomplete seek-window remux (storms + SIGTERM races).
                if !PlaybackTipTransportHarness.isEnabled {
                    Task { @MainActor in
                        await PlaybackSeekStressHarness.run(
                            generation: generation,
                            currentGeneration: { self.videoLoadGeneration },
                            seekBySeconds: { self.commandSeek(bySeconds: $0) },
                            playbackRate: {
                                if self.mpvBackendActive {
                                    return self.activeSession?.isPlaying == true ? self.preferredPlaybackRate : 0
                                }
                                return self.player.rate
                            },
                            currentTimeSec: {
                                if self.mpvBackendActive, let session = self.activeSession {
                                    return session.currentTimeSec
                                }
                                return CMTimeGetSeconds(self.player.currentTime())
                            }
                        )
                    }
                }
                // Smoothness: once per open generation — seek-window attach must not restart it.
                if self.smoothnessHarnessRunGeneration != generation {
                    self.smoothnessHarnessRunGeneration = generation
                    Task { @MainActor in
                        await PlaybackSmoothnessHarness.run(
                            generation: generation,
                            currentGeneration: { self.videoLoadGeneration },
                            player: { self.player },
                            playbackRate: {
                                if self.mpvBackendActive {
                                    return self.activeSession?.isPlaying == true ? self.preferredPlaybackRate : 0
                                }
                                return self.player.rate
                            },
                            currentTimeSec: {
                                if self.mpvBackendActive, let session = self.activeSession {
                                    return session.currentTimeSec
                                }
                                return CMTimeGetSeconds(self.player.currentTime())
                            },
                            sourcePath: { self.playbackSourceURL?.path ?? self.currentMediaURL?.path },
                            playablePath: { self.observedItemPlayableURL?.path ?? self.activePlaybackFileURL?.path },
                            isPreview: { self.isPreviewPlaybackActive },
                            refusesExtend: { self.activePreviewRefusesExtend },
                            isMpv: { self.mpvBackendActive }
                        )
                    }
                }
                if self.tipTransportHarnessRunGeneration != generation {
                    self.tipTransportHarnessRunGeneration = generation
                    Task { @MainActor in
                        await PlaybackTipTransportHarness.run(
                            generation: generation,
                            currentGeneration: { self.videoLoadGeneration },
                            playbackRate: {
                                if self.mpvBackendActive {
                                    return self.activeSession?.isPlaying == true ? self.preferredPlaybackRate : 0
                                }
                                return self.player.rate
                            },
                            currentTimeSec: {
                                let local: Double
                                if self.mpvBackendActive, let session = self.activeSession {
                                    local = session.currentTimeSec
                                } else {
                                    local = CMTimeGetSeconds(self.player.currentTime())
                                }
                                guard local.isFinite else { return 0 }
                                return self.activeSeekWindowStartSec + local
                            },
                            playableDurationSec: { self.activePlayableDurationSec },
                            refusesExtend: { self.activePreviewRefusesExtend },
                            seekBySeconds: { self.commandSeek(bySeconds: $0) },
                            seekAbsolute: { target in
                                self.seekSlider.doubleValue = target
                                self.seekSliderChanged()
                            },
                            togglePlayPause: { self.commandTogglePlayPause() }
                        )
                    }
                }
            }
            self.schedulePlaybackStartWhenBuffered(item: item, generation: generation, start: finishStart)
        }

        if CMTimeCompare(target, .zero) == 0 {
            startPlayback()
            return
        }

        let targetSec = CMTimeGetSeconds(target)
        PlaybackTrace.emit(String(
            format: "[DEBUG-resume] seek-before-play → %.2fs",
            targetSec
        ))
        // Loose tolerance for open-resume — precise seeks into HEVC remuxes have hung/crashed.
        performCooperativeSeek(to: target, precise: false) { finished in
            guard finished else {
                print("[DEBUG-playback] seek-before-play failed — starting anyway")
                startPlayback()
                return
            }
            startPlayback()
        }
    }

    /// Pause Laugh, seek with loose tolerance, then resume — avoids hammering the shared audio HAL on macOS.
    func performCooperativeSeek(
        to target: CMTime,
        precise: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) {
        seekGeneration += 1
        let generation = seekGeneration
        isSeekingFromUI = true

        let seconds = CMTimeGetSeconds(target)
        guard seconds.isFinite, seconds >= 0 else {
            isSeekingFromUI = false
            completion?(false)
            return
        }

        if mpvBackendActive, let session = activeSession {
            let currentlyPlaying = session.isPlaying && !isMutedForSwitch
            resumePlaybackAfterSeek = CooperativeSeekResumePolicy.markPlaying(
                currentRatePlaying: currentlyPlaying,
                existingIntent: resumePlaybackAfterSeek
            )
            if currentlyPlaying { session.pause() }
            session.seek(to: seconds, exact: precise) { [weak self] finished in
                guard let self, generation == self.seekGeneration else {
                    completion?(false)
                    return
                }
                self.isSeekingFromUI = false
                self.updateTimelineUI()
                let shouldResume = CooperativeSeekResumePolicy.shouldResume(
                    intent: self.resumePlaybackAfterSeek,
                    finished: finished,
                    mutedForSwitch: self.isMutedForSwitch
                )
                self.resumePlaybackAfterSeek = false
                if shouldResume {
                    self.startPlaybackAtPreferredRate()
                }
                completion?(finished)
            }
            return
        }

        let currentlyPlaying = player.rate > 0 && !isMutedForSwitch
        resumePlaybackAfterSeek = CooperativeSeekResumePolicy.markPlaying(
            currentRatePlaying: currentlyPlaying,
            existingIntent: resumePlaybackAfterSeek
        )
        // Scrub while playing. Pausing here made every seek-bar click feel frozen
        // (rate=0 for 1s+) and raced resume when seeks overlapped.

        let tolerance = precise
            ? .zero
            : CMTime(seconds: 0.35, preferredTimescale: 600)

        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, generation == self.seekGeneration else {
                    // Superseded by a newer seek — keep sticky resume intent for that seek.
                    completion?(false)
                    return
                }
                self.isSeekingFromUI = false
                self.updateTimelineUI()
                let shouldResume = CooperativeSeekResumePolicy.shouldResume(
                    intent: self.resumePlaybackAfterSeek,
                    finished: finished,
                    mutedForSwitch: self.isMutedForSwitch
                )
                self.resumePlaybackAfterSeek = false
                if shouldResume {
                    // Always re-assert play after scrub. Seek-while-playing can leave
                    // HEVC/AVPlayerLayer showing a stuck frame while the clock advances.
                    self.startPlaybackAtPreferredRate()
                    self.kickVideoDisplayAfterSeek()
                }
                completion?(finished)
            }
        }
    }

    /// Nudge the display path after a scrub — remuxed HEVC often freezes the picture otherwise.
    private func kickVideoDisplayAfterSeek() {
        guard !mpvBackendActive else { return }
        // The HLS stream keeps frame delivery alive across seeks; a layer rebind only flickers.
        guard !hlsStreamActive else { return }
        guard player.currentItem != nil else { return }
        // Re-bind the layer player briefly; cheaper than replaceCurrentItem, enough to
        // restart frame delivery when AVPlayerLayer goes stale after a long seek.
        let surface = playerSurfaceView
        if surface.player === player {
            surface.player = nil
            surface.player = player
        }
        PlaybackTrace.emit(String(
            format: "[DEBUG-ui] seek_display_kick rate=%.2f t=%.2f",
            player.rate,
            CMTimeGetSeconds(player.currentTime())
        ))
    }

    private func schedulePlaybackStartWhenBuffered(
        item: AVPlayerItem,
        generation: Int,
        start: @escaping () -> Void
    ) {
        if item.isPlaybackLikelyToKeepUp {
            start()
            return
        }
        Task { @MainActor in
            let deadline = CFAbsoluteTimeGetCurrent() + 2
            while CFAbsoluteTimeGetCurrent() < deadline {
                guard generation == self.videoLoadGeneration, self.isCurrentPlaybackItem(item) else { return }
                if item.isPlaybackLikelyToKeepUp {
                    start()
                    return
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            guard generation == self.videoLoadGeneration, self.isCurrentPlaybackItem(item) else { return }
            start()
        }
    }

    func loadImage(url: URL) {
        pendingVideoLoadWorkItem?.cancel()
        pendingVideoLoadWorkItem = nil
        imageSiblingScrubSettleWork?.cancel()
        imageSiblingScrubSettleWork = nil
        imageSiblingScrubUpgradeWork?.cancel()
        imageSiblingScrubUpgradeWork = nil
        imageSiblingScrubStepCount = 0
        imageSiblingScrubBurstActive = false

        let now = CFAbsoluteTimeGetCurrent()
        if lastLoadRequestURL == url.path, (now - lastLoadRequestAt) < 0.35 {
            print("[DEBUG-playback] skipped duplicate image load path=\(url.path)")
            return
        }

        let standardized = url.standardizedFileURL
        let leavingOtherImage = activeMediaKind == .image
            && currentMediaURL != nil
            && currentMediaURL?.standardizedFileURL != standardized
        if leavingOtherImage {
            stashDevelopWorkingForCurrentIfNeeded()
        }

        lastLoadRequestURL = url.path
        lastLoadRequestAt = now
        print("[DEBUG-playback] Loading image: \(url.path)")

        persistPlaybackResumePosition(force: true)
        if !suppressPlaybackHistoryAppend, let currentMediaURL {
            playbackHistory.append(currentMediaURL)
        }
        currentMediaURL = url
        pendingLibraryFolderReveal = true
        playbackSourceURL = nil
        activePlaybackFileURL = nil
        stopMpvBackend()
        suspendPlayerOutputForStillOrEmpty()

        lastVideoSize = nil
        lastVideoCodecFourCC = nil
        lastAudioSummary = "Unknown"
        lastVideoTrackSummary = "Unknown"
        updateVideoInfoLabels()
        cancelImageCropMode()
        imageSelectionSession.setSourceToken(url.path)
        applyDevelopDocument(for: url)

        // Already browsing photos in studio: swap the image without forcing the edit column open.
        let stayingInImageStudio = activeMediaKind == .image
            && playbackLibraryOverlay == .closed
        activeMediaKind = .image
        RecentlyViewedStore.shared.record(url: url, kind: .image)
        refreshImageFolderCarousel(for: url)

        restorePersistedBatchSessionIfNeeded()

        // Instant placeholder from the filmstrip thumb (already decoded) while ImageIO runs.
        let placeholderSize = ImageDisplayLoader.pixelSize(at: url) ?? lastImageSize
        if let thumb = imageFolderCarousel.thumbnailImage(for: url),
           let natural = placeholderSize, natural.width > 0, natural.height > 0 {
            lastImageSize = natural
            imageSurfaceView.setImage(thumb, naturalSize: natural)
            restoreDevelopGeometryFromBaseline()
            applyOpenImageAdjustPresentation()
        }

        if stayingInImageStudio {
            // Keep chrome lean on sibling steps — heavy layout/info work stays deferred.
            if imageAdjustSession.isShowingBefore {
                imageAdjustSession.setShowingBefore(false)
                applyImageBeforeAfterPresentation()
            }
            refreshImageStudioMetaBar()
            refreshImageInfoSidebar()
            syncPlayingWindowTitle()
        } else {
            showImageChrome()
        }
        applyWindowAspectFromSettings()

        // Progressive decode: tiny preview first, then fit-quality upgrade.
        imageLoadGeneration += 1
        let generation = imageLoadGeneration
        let decodeURL = url
        let hadPlaceholder = imageFolderCarousel.thumbnailImage(for: url) != nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let preview = ImageDisplayLoader.loadQuickPreview(at: decodeURL)
            DispatchQueue.main.async {
                guard let self else { return }
                guard generation == self.imageLoadGeneration else { return }
                guard self.currentMediaURL?.standardizedFileURL == decodeURL.standardizedFileURL else { return }
                if let preview {
                    self.applyDecodedImage(
                        preview,
                        for: decodeURL,
                        replacingPixelsOnly: hadPlaceholder
                    )
                }
            }

            let full = ImageDisplayLoader.loadDisplayImage(at: decodeURL)
            DispatchQueue.main.async {
                guard let self else { return }
                guard generation == self.imageLoadGeneration else { return }
                guard self.currentMediaURL?.standardizedFileURL == decodeURL.standardizedFileURL else { return }
                guard let full else {
                    if preview == nil, !hadPlaceholder {
                        self.showUnsupportedFileMessage("Could not open this image file.")
                    }
                    return
                }
                self.applyDecodedImage(
                    full,
                    for: decodeURL,
                    replacingPixelsOnly: hadPlaceholder || preview != nil
                )
            }
        }
    }

    private func applyDecodedImage(
        _ loaded: (image: NSImage, pixelSize: CGSize),
        for url: URL,
        replacingPixelsOnly: Bool
    ) {
        lastImageSize = loaded.pixelSize
        cacheSiblingScrubPreview(loaded, for: url)
        if replacingPixelsOnly {
            imageSurfaceView.replaceBaseImage(loaded.image, naturalSize: loaded.pixelSize)
        } else {
            imageSurfaceView.setImage(loaded.image, naturalSize: loaded.pixelSize)
            restoreDevelopGeometryFromBaseline()
        }
        applyOpenImageAdjustPresentation()
        refreshSubjectSelectChrome()
        updateImageZoomPercentLabel()
        refreshImageStudioMetaBar()
        updateImageStudioCommitFooter()
        refreshFilmstripDevelopMarks(syncEditsCatalog: false)
    }

    private func refreshImageFolderCarousel(for url: URL) {
        let folder = url.deletingLastPathComponent().standardizedFileURL
        let sort = mediaLibraryController.browseSort
        // Same-folder sibling steps: keep the cached strip — only restyle selection.
        if imageFolderSiblingsDirectory != folder || imageFolderSiblings.isEmpty {
            imageFolderSiblingsDirectory = folder
            imageFolderSiblings = MediaLibraryScanner.imageFiles(in: folder, sort: sort)
        }
        imageFolderCarousel.setImages(imageFolderSiblings, selected: url)
        refreshFilmstripDevelopMarks(syncEditsCatalog: false)
    }

    private func clearImageFolderCarousel() {
        imageFolderSiblings = []
        imageFolderSiblingsDirectory = nil
        imageBatchSelection.clear()
        imageFolderCarousel.clear()
        updateImageStudioLayoutInsets()
        refreshBatchCatalogUI()
    }

    private func handleFilmstripOpen(_ url: URL) {
        // Plain click opens/views a still without ending the batch — Clear (or empty selection) dismisses it.
        loadImage(url: url)
        syncFilmstripBatchChrome()
        if imageBatchSelection.isActive {
            return
        }
        refreshBatchCatalogUI()
    }

    private func handleFilmstripBatchToggle(_ url: URL) {
        let siblings = imageFolderSiblings.map(\.url)
        let wasEmpty = imageBatchSelection.isEmpty
        imageBatchSelection.toggle(url, siblings: siblings)
        // First ⌘-click on another still: include the open image so batch becomes active (2+).
        if wasEmpty, imageBatchSelection.count == 1, let current = currentMediaURL,
           current.standardizedFileURL != url.standardizedFileURL {
            imageBatchSelection.toggle(current, siblings: siblings)
        }
        syncFilmstripBatchChrome()
        refreshBatchCatalogUI(preferBatchTab: true)
    }

    private func handleFilmstripBatchRange(_ url: URL) {
        let siblings = imageFolderSiblings.map(\.url)
        if imageBatchSelection.rangeAnchor == nil, let current = currentMediaURL {
            // Start range from the open still.
            imageBatchSelection.clear()
            imageBatchSelection.toggle(current, siblings: siblings)
        }
        imageBatchSelection.selectRange(to: url, siblings: siblings)
        syncFilmstripBatchChrome()
        refreshBatchCatalogUI(preferBatchTab: true)
    }

    private func clearImageBatchSelection() {
        imageBatchSelection.clear()
        batchDryParamsByPath.removeAll()
        batchMixByPath.removeAll()
        syncFilmstripBatchChrome()
        refreshBatchCatalogUI()
        leftImageInfoSheet.selectTab(.info)
        reloadOpenImageDevelopForSingleEdit()
        persistActiveBatchSession(immediate: true)
    }

    private func handleBatchRemove(_ url: URL) {
        let path = normalizedDevelopPath(url)
        imageBatchSelection.remove(url)
        batchDryParamsByPath.removeValue(forKey: path)
        batchMixByPath.removeValue(forKey: path)
        if !imageBatchSelection.isActive {
            clearImageBatchSelection()
            return
        }
        syncFilmstripBatchChrome()
        refreshBatchCatalogUI(preferBatchTab: true)
        persistActiveBatchSession(immediate: true)
    }

    private func syncFilmstripBatchChrome() {
        imageFolderCarousel.setBatchSelection(imageBatchSelection.orderedURLs)
    }

    private func refreshBatchCatalogUI(preferBatchTab: Bool = false) {
        var thumbs: [URL: NSImage] = [:]
        for url in imageBatchSelection.orderedURLs {
            if let image = imageFolderCarousel.thumbnailImage(for: url) {
                thumbs[url.standardizedFileURL] = image
            }
        }
        captureBatchDryBasesIfNeeded()
        leftImageInfoSheet.batchView.configure(
            urls: imageBatchSelection.orderedURLs,
            thumbnails: thumbs,
            mixByPath: batchMixByPath
        )
        refreshEditsCatalogUI()
        // ⌘ / ⇧ filmstrip gestures always land on Batch (even at 1 selected — empty state guides 2+).
        if preferBatchTab {
            showLeftImageInfoSheet()
            leftImageInfoSheet.selectTab(.batch)
            runBatchSidebarEnterWork {
                self.propagateDevelopParamsToBatchIfNeeded(immediate: true)
            }
        } else if !imageBatchSelection.isActive, leftImageInfoSheet.selectedTab == .batch {
            endBatchSidebarContentFade()
            leftImageInfoSheet.selectTab(.info)
            reloadOpenImageDevelopForSingleEdit()
        }
    }

    private func refreshEditsCatalogUI() {
        var items: [ImageEditsCatalogView.Item] = []
        let batchPaths = imageBatchSelection.isActive ? imageBatchSelection.pathSet : []
        for file in imageFolderSiblings {
            let path = file.url.standardizedFileURL.path
            if batchPaths.contains(path) { continue }
            let isUnsaved: Bool
            if file.url.standardizedFileURL == currentMediaURL?.standardizedFileURL {
                isUnsaved = hasUnsavedDevelopChanges || developWorkingByPath[path] != nil
            } else {
                isUnsaved = developWorkingByPath[path] != nil
            }
            let isSaved = ImageDevelopEditStore.hasEdit(forPath: path)
            guard isUnsaved || isSaved else { continue }
            items.append(.init(url: file.url, isUnsaved: isUnsaved, isSaved: isSaved))
        }
        var thumbs: [URL: NSImage] = [:]
        for item in items {
            if let image = imageFolderCarousel.thumbnailImage(for: item.url) {
                thumbs[item.url.standardizedFileURL] = image
            }
        }
        leftImageInfoSheet.editsView.configure(items: items, thumbnails: thumbs)
        updateImageStudioCommitFooter()
    }

    func debugInfo(window: NSWindow?) -> String {
        let windowFrame = window?.frame ?? .zero
        let contentRect: NSRect
        if let contentView = window?.contentView {
            contentRect = contentView.bounds
        } else {
            contentRect = .zero
        }

        let windowSize = "\(Int(windowFrame.width))x\(Int(windowFrame.height))"
        let contentSize = "\(Int(contentRect.width))x\(Int(contentRect.height))"
        let videoSize = lastVideoSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "Unknown"
        let imageSize = lastImageSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "Unknown"
        let mediaSize: String
        let aspect: String
        switch activeMediaKind {
        case .video:
            mediaSize = videoSize
            aspect = lastVideoSize.map { String(format: "%.3f", $0.width / max($0.height, 1)) } ?? "Unknown"
        case .image:
            mediaSize = imageSize
            aspect = lastImageSize.map { String(format: "%.3f", $0.width / max($0.height, 1)) } ?? "Unknown"
        case .empty:
            mediaSize = "Unknown"
            aspect = "Unknown"
        }
        let codec = lastVideoCodecFourCC ?? "Unknown"
        let backendLabel = mpvBackendActive ? "mpv" : "avfoundation"
        let currentTime = activeSession?.currentTimeSec ?? CMTimeGetSeconds(player.currentTime())
        let timeString = currentTime.isFinite ? String(format: "%.2fs", currentTime) : "Unknown"
        let rateValue = mpvBackendActive ? (activeSession?.isPlaying == true ? preferredPlaybackRate : 0) : player.rate
        let rateString = String(format: "%.2f", rateValue)
        let mediaPath = currentMediaURL?.path ?? "None"
        let queueCount = "\(queue.count)"
        let mediaKindLabel: String
        switch activeMediaKind {
        case .empty: mediaKindLabel = "Empty"
        case .video: mediaKindLabel = "Video"
        case .image: mediaKindLabel = "Image"
        }
        let tierDescription: String
        switch currentControlTier {
        case .compact: tierDescription = "Compact"
        case .regular: tierDescription = "Regular"
        case .spacious: tierDescription = "Spacious"
        }

        return """
        File: \(mediaPath)
        Playback backend: \(backendLabel)
        Window size: \(windowSize)
        Content size: \(contentSize)
        Video size: \(videoSize)
        Image size: \(imageSize)
        Active media size: \(mediaSize)
        Media aspect ratio: \(aspect)
        Video codec: \(codec)
        Audio: \(lastAudioSummary)
        Playback time: \(timeString)
        Playback rate: \(rateString)
        Active media: \(mediaKindLabel)
        Controls tier: \(tierDescription)
        Queue items: \(queueCount)
        """
    }

    var isPlaybackStatsOverlayVisible: Bool {
        LaughDevRuntime.isDevApp && !devStatsOverlay.isHidden
    }

    func togglePlaybackStatsOverlay() {
        guard LaughDevRuntime.isDevApp else { return }
        installDevPlaybackStatsOverlayIfNeeded()
        setPlaybackStatsOverlayVisible(devStatsOverlay.isHidden)
    }

    func setPlaybackStatsOverlayVisible(_ visible: Bool) {
        guard LaughDevRuntime.isDevApp else { return }
        installDevPlaybackStatsOverlayIfNeeded()
        DevPlaybackStatsOverlay.storedVisible = visible
        devStatsOverlay.isHidden = !visible
        if #available(macOS 14.4, *), let native = nativeDemuxEngine as? NativeDemuxPlayer {
            native.liveStatsEnabled = visible && mpvBackendActive && alternateBackend === native
        }
        if visible {
            startDevStatsTimer()
            refreshDevPlaybackStats()
        } else {
            stopDevStatsTimer()
        }
    }

    private func installDevPlaybackStatsOverlayIfNeeded() {
        guard LaughDevRuntime.isDevApp else { return }
        if devStatsOverlay.superview !== playerSurfaceView {
            playerSurfaceView.addSubview(devStatsOverlay, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                devStatsOverlay.leadingAnchor.constraint(equalTo: playerSurfaceView.leadingAnchor, constant: 12),
                devStatsOverlay.topAnchor.constraint(equalTo: playerSurfaceView.topAnchor, constant: 12),
                devStatsOverlay.widthAnchor.constraint(lessThanOrEqualTo: playerSurfaceView.widthAnchor, constant: -24)
            ])
        }
    }

    private func startDevStatsTimer() {
        guard devStatsTimer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDevPlaybackStats() }
        }
        RunLoop.main.add(timer, forMode: .common)
        devStatsTimer = timer
    }

    private func stopDevStatsTimer() {
        devStatsTimer?.invalidate()
        devStatsTimer = nil
    }

    private func refreshDevPlaybackStats() {
        guard LaughDevRuntime.isDevApp, !devStatsOverlay.isHidden else { return }
        DevCoreMediaSampler.refreshIfNeeded()
        let cm = DevCoreMediaSampler.latest
        if #available(macOS 14.4, *),
           mpvBackendActive,
           let native = nativeDemuxEngine as? NativeDemuxPlayer,
           alternateBackend === native {
            native.liveStatsEnabled = true
            if var snap = native.latestLiveSnapshot {
                if snap.file.isEmpty {
                    snap.file = (playbackSourceURL ?? currentMediaURL)?.lastPathComponent ?? ""
                }
                snap.applyCoreMedia(cm)
                // Native already journals Apple metrics; re-record when CM is the only signal.
                if cm.isBad { DevPlaybackStatsJournal.record(snap) }
                devStatsOverlay.apply(snap)
                return
            }
        }
        var snap = avPlayerDevSnapshot()
        snap.applyCoreMedia(cm)
        DevPlaybackStatsJournal.record(snap)
        devStatsOverlay.apply(snap)
    }

    private func avPlayerDevSnapshot() -> DevPlaybackSnapshot {
        let item = player.currentItem
        let event = item?.accessLog()?.events.last
        let droppedRaw = event?.numberOfDroppedVideoFrames ?? -1
        let dropped = droppedRaw >= 0 ? droppedRaw : 0
        let stallsRaw = event?.numberOfStalls ?? -1
        let stalls = stallsRaw >= 0 ? stallsRaw : 0
        let nominal = item?.tracks
            .compactMap { $0.assetTrack }
            .first { $0.mediaType == .video }?
            .nominalFrameRate ?? 0
        let backend: String
        if mpvBackendActive {
            backend = alternateBackend.backendName
        } else {
            backend = "avplayer"
        }
        let time = mpvBackendActive
            ? (activeSession?.currentTimeSec ?? 0)
            : CMTimeGetSeconds(player.currentTime())
        let delta = max(0, dropped - lastAVPlayerDropped)
        lastAVPlayerDropped = dropped
        return DevPlaybackSnapshot(
            wallISO: ISO8601DateFormatter().string(from: Date()),
            backend: backend,
            file: (playbackSourceURL ?? currentMediaURL)?.lastPathComponent ?? "",
            timeSec: time.isFinite ? time : 0,
            fps: Double(nominal),
            frames: 0,
            dropped: dropped,
            droppedDelta: delta,
            corrupted: 0,
            audio: lastAudioSummary.isEmpty ? "—" : lastAudioSummary,
            audioDriftMs: 0,
            videoQueue: -1,
            audioQueue: -1,
            decodeFailures: 0,
            flushRequests: 0,
            stalls: max(0, stalls),
            note: nil
        )
    }

    deinit {
        devStatsTimer?.invalidate()
        alternateBackend.terminate()
        mpvEngine.terminate()
        FFmpegVideoFallback.terminateRunningProcesses()
        if let observer = failedToPlayObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = playbackStalledObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = newAccessLogEntryObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = newErrorLogEntryObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = playToEndObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        if let observedItem {
            observedItem.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.status))
        }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        if let edgeHotZoneClickMonitor {
            NSEvent.removeMonitor(edgeHotZoneClickMonitor)
        }
        if let keyboardShortcutMonitor {
            NSEvent.removeMonitor(keyboardShortcutMonitor)
        }
        if let scrollShortcutMonitor {
            NSEvent.removeMonitor(scrollShortcutMonitor)
        }
        if let videoDoubleClickMonitor {
            NSEvent.removeMonitor(videoDoubleClickMonitor)
        }
        removeImmersivePointerMonitor()
        renderMonitor.reset()
        freezeWatchdog.reset()
        endSecurityScopedAccess()
        removeImmersiveCursorWindowObservers()
        restoreImmersivePlaybackCursor()
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        guard keyPath == #keyPath(AVPlayerItem.status), let item = object as? AVPlayerItem else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }

        switch item.status {
        case .readyToPlay:
            DispatchQueue.main.async {
                guard let playableURL = self.observedItemPlayableURL else {
                    print("[DEBUG-playback] readyToPlay but missing observedItemPlayableURL")
                    return
                }
                self.commitPlayerItem(item, playableURL: playableURL, generation: self.observedItemLoadGeneration)
            }
        case .failed:
            guard isCurrentPlaybackItem(item) else { return }
            let details = PlaybackErrorFormatter.describe(item.error)
            print("[DEBUG-playback] AVPlayerItem.failed: \(details)")
            DispatchQueue.main.async {
                let notice = PlaybackErrorFormatter.playbackItemFailedNotice(
                    url: self.currentMediaURL ?? self.playbackSourceURL,
                    error: item.error
                )
                if notice.offersFileAccessSettings {
                    self.showCompatibilityFailure(notice)
                } else {
                    self.handleNativePlaybackUnavailable(notice.message)
                }
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func appendToQueue(_ urls: [URL]) {
        var items: [PlaybackQueueItem] = []
        var skipped = 0
        for url in urls {
            let kind = MediaKindDetector.kind(for: url)
            if kind == .video {
                items.append(PlaybackQueueItem(url: url, kind: kind))
            } else {
                skipped += 1
            }
        }
        if items.isEmpty {
            showUnsupportedFileMessage("Queue accepts videos only. Drop images in the main area.")
            return
        }
        if skipped > 0 {
            showCodecWarning("Skipped \(skipped) non-video file(s). Queue is for videos only.")
        }
        appendPlaybackQueueItems(items)
    }

    private func appendPlaybackQueueItems(_ items: [PlaybackQueueItem]) {
        guard !items.isEmpty else { return }
        queue.append(contentsOf: items)
        syncQueueChrome()
    }

    private func insertPlaybackQueueItemsAtFront(_ items: [PlaybackQueueItem]) {
        guard !items.isEmpty else { return }
        queue.insert(contentsOf: items, at: 0)
        syncQueueChrome()
    }

    private func playbackQueueItems(for files: [LibraryMediaFile]) -> [PlaybackQueueItem] {
        files.map { PlaybackQueueItem(url: $0.url, kind: $0.kind) }
    }

    private func removeURLsFromQueue(_ urls: Set<URL>) {
        let standardized = Set(urls.map(\.standardizedFileURL))
        queue.removeAll { standardized.contains($0.url.standardizedFileURL) }
        syncQueueChrome()
    }

    private func remapQueueURL(from oldURL: URL, to newURL: URL) {
        let old = oldURL.standardizedFileURL
        let new = newURL.standardizedFileURL
        queue = queue.map { item in
            guard item.url.standardizedFileURL == old else { return item }
            return PlaybackQueueItem(url: new, kind: item.kind)
        }
        syncQueueChrome()
    }

    func handleLibraryBrowseContextAction(_ action: LibraryBrowseContextAction, entry: LibraryBrowseEntry) {
        switch action {
        case .play:
            handleLibraryBrowsePlay(entry)
        case .playNext:
            handleLibraryBrowsePlayNext(entry)
        case .addToQueue:
            handleLibraryBrowseAddToQueue(entry)
        case .rename:
            handleLibraryBrowseRename(entry)
        case .showInFinder:
            handleLibraryBrowseShowInFinder(entry)
        case .remove:
            handleLibraryBrowseRemove(entry)
        }
    }

    private func handleLibraryBrowseBatchAction(_ action: LibraryBrowseBatchAction, entries: [LibraryBrowseEntry]) {
        switch action {
        case .play:
            let files = flattenBrowseEntriesToMedia(entries)
            guard !files.isEmpty else { return }
            playAllMedia(files)
        case .addToQueue:
            let files = flattenBrowseEntriesToMedia(entries)
            guard !files.isEmpty else { return }
            appendPlaybackQueueItems(playbackQueueItems(for: files))
        case .remove:
            handleLibraryBrowseBatchRemove(entries)
        case .editAsBatch:
            beginLibraryImageBatchEdit(entries)
        }
    }

    private func beginLibraryImageBatchEdit(_ entries: [LibraryBrowseEntry]) {
        let images = flattenBrowseEntriesToMedia(entries).filter { $0.kind == .image }
        guard images.count >= 2, let first = images.first else { return }
        loadImage(url: first.url)
        imageBatchSelection.replace(
            with: images.map(\.url),
            preferredOrder: imageFolderSiblings.map(\.url)
        )
        syncFilmstripBatchChrome()
        refreshBatchCatalogUI(preferBatchTab: true)
        if rightSettingsSheet.isHidden {
            showSettingsSheet()
        }
    }

    private func flattenBrowseEntriesToMedia(_ entries: [LibraryBrowseEntry]) -> [LibraryMediaFile] {
        var files: [LibraryMediaFile] = []
        for entry in entries {
            switch entry.kind {
            case .media(let file):
                files.append(file)
            case .folder(let url):
                files.append(contentsOf: mediaLibraryController.mediaFiles(in: url))
            }
        }
        return files
    }

    private func handleLibraryBrowseBatchRemove(_ entries: [LibraryBrowseEntry]) {
        let count = entries.count
        guard count > 0 else { return }
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Move to Trash?" : "Move \(count) Items to Trash?"
        alert.informativeText = count == 1
            ? "“\(entries[0].name)” will be moved to the Trash."
            : "The selected items will be moved to the Trash."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var removedCurrent = false
        for entry in entries {
            guard let url = LibraryBrowseFileActions.itemURL(for: entry) else { continue }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            do {
                try LibraryBrowseFileActions.moveToTrash(url: url)
                if isDirectory.boolValue {
                    let files = mediaLibraryController.mediaFiles(in: url)
                    removeURLsFromQueue(Set(files.map(\.url)))
                } else {
                    removeURLsFromQueue([url])
                }
                if currentMediaURL?.standardizedFileURL == url.standardizedFileURL {
                    removedCurrent = true
                }
            } catch {
                LibraryBrowseFileActions.presentError(error, title: "Could Not Remove")
            }
        }
        if removedCurrent {
            suspendPlayerOutputForStillOrEmpty()
            showEmptySurface()
        }
        mediaLibraryController.reloadAfterFilesystemChange()
    }

    private func handleLibraryBrowsePlay(_ entry: LibraryBrowseEntry) {
        switch entry.kind {
        case .media(let file):
            queue.removeAll()
            playbackHistory.removeAll()
            dismissSidePanelsForFocusedPlayback()
            openQueuedMedia(file, replaceVideo: true)
            syncQueueChrome()
        case .folder(let url):
            let files = mediaLibraryController.mediaFiles(in: url)
            guard !files.isEmpty else { return }
            playAllMedia(files)
        }
    }

    private func handleLibraryBrowsePlayNext(_ entry: LibraryBrowseEntry) {
        let files: [LibraryMediaFile]
        switch entry.kind {
        case .media(let file):
            files = [file]
        case .folder(let url):
            files = mediaLibraryController.mediaFiles(in: url)
        }
        guard !files.isEmpty else { return }
        let items = playbackQueueItems(for: files)
        if activeMediaKind == .empty {
            playAllMedia(files)
        } else {
            insertPlaybackQueueItemsAtFront(items)
        }
    }

    private func handleLibraryBrowseAddToQueue(_ entry: LibraryBrowseEntry) {
        let files: [LibraryMediaFile]
        switch entry.kind {
        case .media(let file):
            files = [file]
        case .folder(let url):
            files = mediaLibraryController.mediaFiles(in: url)
        }
        guard !files.isEmpty else { return }
        appendPlaybackQueueItems(playbackQueueItems(for: files))
    }

    private func handleLibraryBrowseShowInFinder(_ entry: LibraryBrowseEntry) {
        guard let url = LibraryBrowseFileActions.itemURL(for: entry) else { return }
        LibraryBrowseFileActions.showInFinder(url: url)
    }

    private func handleLibraryBrowseRename(_ entry: LibraryBrowseEntry) {
        guard let url = LibraryBrowseFileActions.itemURL(for: entry) else { return }
        guard let newName = LibraryBrowseFileActions.promptRename(currentName: entry.name) else { return }
        guard newName != entry.name else { return }

        do {
            let newURL = try LibraryBrowseFileActions.renameItem(at: url, to: newName)
            remapQueueURL(from: url, to: newURL)
            if currentMediaURL?.standardizedFileURL == url.standardizedFileURL {
                currentMediaURL = newURL
            }
            mediaLibraryController.reloadAfterFilesystemChange()
        } catch {
            LibraryBrowseFileActions.presentError(error, title: "Could Not Rename")
        }
    }

    private func handleLibraryBrowseRemove(_ entry: LibraryBrowseEntry) {
        guard let url = LibraryBrowseFileActions.itemURL(for: entry) else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            mediaLibraryController.reloadAfterFilesystemChange()
            return
        }

        guard LibraryBrowseFileActions.confirmRemove(itemName: entry.name, isDirectory: isDirectory.boolValue) else {
            return
        }

        do {
            try LibraryBrowseFileActions.moveToTrash(url: url)
            if isDirectory.boolValue {
                let files = mediaLibraryController.mediaFiles(in: url)
                removeURLsFromQueue(Set(files.map(\.url)))
            } else {
                removeURLsFromQueue([url])
            }
            if currentMediaURL?.standardizedFileURL == url.standardizedFileURL {
                suspendPlayerOutputForStillOrEmpty()
                showEmptySurface()
            }
            mediaLibraryController.reloadAfterFilesystemChange()
        } catch {
            LibraryBrowseFileActions.presentError(error, title: "Could Not Remove")
        }
    }

    func playAllFromCurrentLibraryFolder() {
        let files = mediaLibraryController.mediaFilesInBrowseOrder()
        guard !files.isEmpty else { return }
        playAllMedia(files)
    }

    func advancePlaybackQueue() {
        playNextInQueue()
    }

    private func playAllMedia(_ files: [LibraryMediaFile]) {
        guard let first = files.first else { return }
        playbackHistory.removeAll()
        queue = files.dropFirst().map { PlaybackQueueItem(url: $0.url, kind: $0.kind) }
        dismissSidePanelsForFocusedPlayback()
        openQueuedMedia(first, replaceVideo: true)
        syncQueueChrome()
    }

    func playNextInQueue() {
        if let next = queue.first {
            queue.removeFirst()
            openQueuedMedia(LibraryMediaFile(url: next.url, kind: next.kind), replaceVideo: true)
            syncQueueChrome()
            return
        }
        if let nextURL = folderPlaybackNeighbors().next {
            let kind = MediaKindDetector.kind(for: nextURL)
            openQueuedMedia(LibraryMediaFile(url: nextURL, kind: kind), replaceVideo: true)
            syncQueueChrome()
        }
    }

    func playPreviousInQueue() {
        if !playbackHistory.isEmpty {
            guard let previousURL = playbackHistory.popLast() else { return }

            if let current = currentMediaURL {
                let kind = MediaKindDetector.kind(for: current)
                if kind == .video || kind == .image {
                    queue.insert(PlaybackQueueItem(url: current, kind: kind), at: 0)
                }
            }

            suppressPlaybackHistoryAppend = true
            defer { suppressPlaybackHistoryAppend = false }

            switch MediaKindDetector.kind(for: previousURL) {
            case .video:
                loadVideo(url: previousURL, replaceCurrent: true)
            case .image:
                loadImage(url: previousURL)
            case .unsupported:
                break
            }
            syncQueueChrome()
            return
        }

        if let previousURL = folderPlaybackNeighbors().previous {
            let kind = MediaKindDetector.kind(for: previousURL)
            openQueuedMedia(LibraryMediaFile(url: previousURL, kind: kind), replaceVideo: true)
            syncQueueChrome()
        }
    }

    private func folderPlaybackNeighbors() -> FolderPlaybackNeighbors.Result {
        guard let url = playbackSourceURL ?? currentMediaURL, !isGeneratedFallbackURL(url) else {
            return FolderPlaybackNeighbors.Result(previous: nil, next: nil)
        }
        let kind = MediaKindDetector.kind(for: url)
        let directory = url.deletingLastPathComponent()
        let sort = LibraryFolderSortStore.resolvedSort(for: directory)
        return FolderPlaybackNeighbors.neighbors(around: url, matchingKind: kind, sort: sort)
    }

    private func updateQueueTransportButtons() {
        let neighbors = folderPlaybackNeighbors()
        let canGoPrevious = !playbackHistory.isEmpty || neighbors.previous != nil
        let canGoNext = !queue.isEmpty || neighbors.next != nil
        let show = canGoPrevious || canGoNext

        queuePreviousButton.isHidden = !show
        queueNextButton.isHidden = !show
        queuePreviousButton.isEnabled = canGoPrevious
        queueNextButton.isEnabled = canGoNext
        queuePreviousButton.toolTip = !playbackHistory.isEmpty
            ? "Previous in queue"
            : "Previous in folder"
        queueNextButton.toolTip = !queue.isEmpty
            ? "Next in queue"
            : "Next in folder"

        imageQueuePreviousButton.isHidden = !show
        imageQueueNextButton.isHidden = !show
        imageQueuePreviousButton.isEnabled = canGoPrevious
        imageQueueNextButton.isEnabled = canGoNext
        imageQueuePreviousButton.toolTip = queuePreviousButton.toolTip
        imageQueueNextButton.toolTip = queueNextButton.toolTip

        attachTransportSpeedIndicatorOverlays()
        updatePlaybackSpeedTransportLabels()
    }

    private func openQueuedMedia(_ file: LibraryMediaFile, replaceVideo: Bool) {
        switch file.kind {
        case .video:
            loadVideo(url: file.url, replaceCurrent: replaceVideo)
        case .image:
            loadImage(url: file.url)
        case .unsupported:
            break
        }
    }

    private func syncQueueChrome() {
        updateQueueTransportButtons()
        updateQueueButtonState()
        if dragSessionActive {
            setQueueDropZoneVisibleForDrag(true)
        }
        refreshQueuePopoverIfNeeded()
        if activeMediaKind == .video {
            detachImageAccessoryClusterFromImageControls()
            rebuildControlsForTier(currentControlTier)
            return
        }
        if activeMediaKind == .image {
            attachImageAccessoryClusterToImageControls()
        }
    }

    private func attachImageAccessoryClusterToImageControls() {
        moveQueueButtonToImageAccessoryCluster()
    }

    private func detachImageAccessoryClusterFromImageControls() {
        moveQueueButtonToPlaybackAccessoryCluster()
    }

    private func updateQueueButtonState() {
        let hasListContent = currentMediaURL != nil || !queue.isEmpty
        queueButton.isEnabled = hasListContent
        queueButton.alphaValue = hasListContent ? 1 : 0.45
    }

    private func buildQueueListRows() -> [PlaybackQueueListRow] {
        var rows: [PlaybackQueueListRow] = []
        if let url = currentMediaURL {
            let kind = MediaKindDetector.kind(for: url)
            let kindLabel = kind == .image ? "Image" : "Video"
            rows.append(
                PlaybackQueueListRow(
                    sectionTitle: "Now Playing · \(kindLabel)",
                    fileName: url.lastPathComponent,
                    queueItem: nil
                )
            )
        }
        if queue.isEmpty, rows.isEmpty {
            rows.append(
                PlaybackQueueListRow(
                    sectionTitle: "Queue",
                    fileName: "No items queued",
                    queueItem: nil
                )
            )
        } else {
            for (index, item) in queue.enumerated() {
                let kindLabel = item.kind == .image ? "Image" : "Video"
                rows.append(
                    PlaybackQueueListRow(
                        sectionTitle: "Up Next \(index + 1) · \(kindLabel)",
                        fileName: item.url.lastPathComponent,
                        queueItem: item
                    )
                )
            }
        }
        return rows
    }

    private func playQueuedItem(_ item: PlaybackQueueItem) {
        let file = LibraryMediaFile(url: item.url, kind: item.kind)
        guard let index = queue.firstIndex(where: { $0 == item }) else {
            openQueuedMedia(file, replaceVideo: true)
            return
        }
        queue.removeSubrange(0...index)
        openQueuedMedia(file, replaceVideo: true)
        syncQueueChrome()
    }

    func toggleQueuePopover() {
        if queuePopover?.isShown == true {
            closeQueuePopover()
            return
        }
        showQueuePopover()
    }

    private func showQueuePopover() {
        closeQueuePopover()

        let listController = PlaybackQueueListViewController()
        listController.setRows(buildQueueListRows())
        listController.onSelectQueueItem = { [weak self] item in
            self?.playQueuedItem(item)
            self?.closeQueuePopover()
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = listController
        popover.show(relativeTo: queueButton.bounds, of: queueButton, preferredEdge: .maxY)

        queuePopover = popover
        queueListViewController = listController
        refreshImmersiveChromePinnedState()
    }

    private func closeQueuePopover() {
        queuePopover?.close()
        queuePopover = nil
        if usesImmersiveChrome {
            noteImmersiveChromePointerActivity()
        }
        queueListViewController = nil
    }

    private func refreshQueuePopoverIfNeeded() {
        guard queuePopover?.isShown == true, let listController = queueListViewController else { return }
        listController.setRows(buildQueueListRows())
    }

    @discardableResult
    private func handleDroppedURLs(_ urls: [URL], queueOnly: Bool) -> Bool {
        guard let first = urls.first else { return false }

        if queueOnly {
            appendToQueue(urls)
            queueDropZone.flashAccepted()
            return true
        }

        switch MediaKindDetector.kind(for: first) {
        case .video:
            dismissSidePanelsForFocusedPlayback()
            dismissLibraryChromeForPlayback()
            loadVideo(url: first, replaceCurrent: true)
            let rest = Array(urls.dropFirst())
            if !rest.isEmpty {
                appendToQueue(rest)
            }
            return true
        case .image:
            if urls.count > 1 {
                showCodecWarning("Only the first image was opened. Queue is for videos only.")
            }
            dismissSidePanelsForFocusedPlayback()
            loadImage(url: first)
            return true
        case .unsupported:
            showUnsupportedFileMessage("Unsupported file type. Drop a video or image.")
            return false
        }
    }

    @discardableResult
    func showEmptySurface(force: Bool = false) -> Bool {
        if isImageSlideshowActive {
            exitImageSlideshow(restoreStudio: false)
        }
        if !force {
            stashDevelopWorkingForCurrentIfNeeded()
        }
        persistPlaybackResumePosition(force: true)
        activeMediaKind = .empty
        playbackLibraryOverlay = .closed
        hidePlaybackMiniPreview()
        hideCompatibilityFailure()
        renderMonitor.reset()
        freezeWatchdog.reset()
        endSecurityScopedAccess()
        suspendPlayerOutputForStillOrEmpty()
        clearPreviewPlaybackState()
        leavePlaybackPrepareUI()
        blockTimelineUntilItemMatches = false
        currentTimeLabel.stringValue = "00:00"
        totalTimeLabel.stringValue = "00:00"
        seekSlider.maxValue = 1
        seekSlider.doubleValue = 0
        currentMediaURL = nil
        playbackSourceURL = nil
        activePlaybackFileURL = nil
        observedItemPlayableURL = nil
        imageLoadGeneration += 1
        imageSiblingScrubSettleWork?.cancel()
        imageSiblingScrubSettleWork = nil
        imageSiblingScrubUpgradeWork?.cancel()
        imageSiblingScrubUpgradeWork = nil
        imageSiblingPreviewCache.removeAll(keepingCapacity: true)
        imageSiblingPixelSizeCache.removeAll(keepingCapacity: true)
        imageSiblingPreloadInFlight.removeAll(keepingCapacity: true)
        imageSiblingScrubStepCount = 0
        imageSiblingScrubLastStepAt = 0
        imageSiblingScrubBurstActive = false
        imageSurfaceView.clearImage()
        clearImageFolderCarousel()
        cancelImageCropMode()
        imageAdjustSession.resetAll()
        developSavedBaseline = .identity
        developLiveDocument = .identity
        lastImageSize = nil
        lastVideoCodecFourCC = nil
        lastVideoSize = nil
        lastAudioSummary = "Unknown"
        lastVideoTrackSummary = "Unknown"
        updateVideoInfoLabels()
        imageSurfaceView.isHidden = true
        playerSurfaceView.isHidden = false
        controlsContainer.isHidden = true
        imageControlsContainer.isHidden = true
        imageFolderCarousel.isHidden = true
        imageStudioMetaBar.isHidden = true
        applyLibraryBrowseLayoutMode(dockedForImageStudio: false)
        openButton.isHidden = true
        hintLabel.isHidden = true
        playerSurfaceView.isHidden = true
        dragHostView.setImageStudioGradientActive(false)
        dragHostView.setPlaybackBackdropActive(false)
        hideSettingsSheet()
        hideLeftImageInfoSheet()
        removeEdgeHotZoneClickMonitor()
        showFullMediaLibrary()
        applyContextualSettingsTabs()
        updateSettingsContentBottomInset()
        updateImageStudioCommitFooter()
        raisePlaybackChromeToFront()
        syncPlayingWindowTitle()
        removeImmersivePointerMonitor()
        setImmersiveChromeVisible(true, animated: false)
        applyWindowAspectFromSettings()
        installEdgeHotZoneClickMonitorIfNeeded()
        syncEdgeHotZoneAffordances()
        return true
    }

    private func showVideoChrome() {
        activeMediaKind = .video
        dismissLibraryChromeForPlayback()
        hideMediaLibrary()
        dragHostView.setImageStudioGradientActive(false)
        dragHostView.setPlaybackBackdropActive(true)
        imageSurfaceView.isHidden = true
        imageFolderCarousel.isHidden = true
        imageStudioMetaBar.isHidden = true
        hideLeftImageInfoSheet()
        cancelImageCropMode()
        clearImageFolderCarousel()
        applyLibraryBrowseLayoutMode(dockedForImageStudio: false)
        if !mpvBackendActive {
            connectPlayerToVideoSurfaces()
        }
        playerSurfaceView.isHidden = false
        imageControlsContainer.isHidden = true
        openButton.isHidden = true
        hintLabel.isHidden = true
        syncSettingsPanelGeometry()
        styleRightSettingsPanel()
        updateImageStudioLayoutInsets()
        applyContextualSettingsTabs()
        scheduleSettingsContentBottomInsetUpdate()
        updateImageStudioCommitFooter()
        raisePlaybackChromeToFront()
        schedulePlaybackBarLayoutUpdate()
        scheduleResponsiveControlsLayout()
        updatePlaybackVolumeChromeVisibility()
        syncQueueChrome()
        syncPlayingWindowTitle()
        syncPlaybackBarVisibilityForCurrentState()
        if !playbackPrepareActive && !fallbackInProgress {
            resetImmersiveChromeAfterMediaChange()
        }
        installEdgeHotZoneClickMonitorIfNeeded()
        syncEdgeHotZoneAffordances()
        DispatchQueue.main.async { [weak self] in
            self?.focusPlaybackSurfaceForTransportShortcuts()
        }
    }

    private func dismissLibraryChromeForPlayback() {
        guard libraryChromeInstalled else { return }
        playbackLibraryOverlay = .closed
        librarySidebar.isHidden = true
        libraryBrowse.isHidden = true
        hidePlaybackMiniPreview()
    }

    private func showImageChrome() {
        activeMediaKind = .image
        // Studio mode: folders / left library closed; photo padded in the main container.
        dismissLibraryChromeForPlayback()
        applyLibraryBrowseLayoutMode(dockedForImageStudio: false)
        dragHostView.setPlaybackBackdropActive(false)
        dragHostView.setImageStudioGradientActive(true)
        imageSurfaceView.isHidden = false
        playerSurfaceView.isHidden = true
        controlsContainer.isHidden = true
        openButton.isHidden = true
        hintLabel.isHidden = true
        imageAdjustSession.setShowingBefore(false)
        applyImageBeforeAfterPresentation()
        syncImageStudioFilmstripVisibility()
        updateImageZoomPercentLabel()
        refreshImageStudioMetaBar()
        applyContextualSettingsTabs()
        updateSettingsContentBottomInset()
        updateImageStudioCommitFooter()
        raisePlaybackChromeToFront()
        updatePlaybackBarWidth()
        syncQueueChrome()
        syncPlayingWindowTitle()
        // Always show the right adjust/settings panel for image studio.
        if rightSettingsSheet.isHidden {
            showSettingsSheet()
        } else {
            syncSettingsPanelGeometry()
            updateImageStudioLayoutInsets()
        }
        view.layoutSubtreeIfNeeded()
        updateImageStudioLayoutInsets()
        syncPlaybackBarVisibilityForCurrentState()
        // Keep title chrome available; do not treat this as immersive fullscreen video.
        immersiveChromeHideWorkItem?.cancel()
        immersiveChromeHideWorkItem = nil
        setImmersiveChromeVisible(true, animated: false)
        installEdgeHotZoneClickMonitorIfNeeded()
        syncEdgeHotZoneAffordances()
    }

    private func updateImageStudioLayoutInsets() {
        let isImage = activeMediaKind == .image
        let showMetaBar = isImage && !isImageSlideshowActive && !imageStudioMetaBar.isHidden
        let showCarousel = isImage
            && !isImageSlideshowActive
            && !imageFolderCarousel.isHidden
            && imageFolderSiblings.count >= 2
            && !imageCarouselUserHidden

        var leading: CGFloat = 0
        var trailing: CGFloat = 0
        var top: CGFloat = 0
        var bottom: CGFloat = 0

        if isImage {
            if isImageSlideshowActive {
                // Edge-to-edge still over a black floor — no studio chrome insets.
                leading = 0
                top = 0
                bottom = 0
                trailing = 0
                imageCarouselTrailingToSidebarConstraint?.isActive = false
                imageMetaBarTrailingToSidebarConstraint?.isActive = false
                imageSurfaceTrailingToSidebarConstraint?.isActive = false
                imageSurfaceLeadingToInfoConstraint?.isActive = false
                imageCarouselLeadingToInfoConstraint?.isActive = false
                imageMetaBarLeadingToInfoConstraint?.isActive = false
                imageSurfaceLeadingConstraint?.isActive = true
                imageCarouselLeadingConstraint?.isActive = true
                imageMetaBarLeadingConstraint?.isActive = true
                imageCarouselTrailingConstraint?.isActive = true
                imageMetaBarTrailingConstraint?.isActive = true
                imageSurfaceTrailingConstraint?.isActive = true
                imageSurfaceLeadingConstraint?.constant = 0
                imageSurfaceTrailingConstraint?.constant = 0
                imageCarouselHeightConstraint?.constant = 0
            } else {
            // Integrated split: photo / meta / carousel pin between left Info + right Edits
            // so opening the sidebars truly pushes the content column (not overlay sheets).
            leading = imageStudioMargin
            top = imageStudioTopMargin

            var bottomChrome: CGFloat = 0
            if showMetaBar { bottomChrome += imageMetaBarHeight }
            if showCarousel { bottomChrome += imageCarouselHeight }
            let toolsBarHeight = imageBarHeightConstraint?.constant ?? 52
            let toolsBarReserve: CGFloat = imageControlsContainer.isHidden ? 0 : (toolsBarHeight + 10 + 8)
            bottom = -(bottomChrome + toolsBarReserve)

            if playbackLibraryOverlay != .closed, !librarySidebar.isHidden {
                let sidebarWidth = librarySidebar.bounds.width > 0
                    ? librarySidebar.bounds.width
                    : baseLibrarySidebarWidth
                leading = sidebarWidth + imageStudioMargin
                if playbackLibraryOverlay == .sidebarAndBrowse, !libraryBrowse.isHidden {
                    leading += imageLibraryBrowseWidth
                }
            }

            let infoOpen = isLeftImageInfoFullyOpen()

            imageCarouselTrailingConstraint?.isActive = false
            imageMetaBarTrailingConstraint?.isActive = false
            imageSurfaceTrailingConstraint?.isActive = false
            imageCarouselTrailingToSidebarConstraint?.isActive = true
            imageMetaBarTrailingToSidebarConstraint?.isActive = true
            imageSurfaceTrailingToSidebarConstraint?.isActive = true
            imageSurfaceTrailingToSidebarConstraint?.constant = -12

            imageSurfaceLeadingToInfoConstraint?.isActive = infoOpen
            imageCarouselLeadingToInfoConstraint?.isActive = infoOpen
            imageMetaBarLeadingToInfoConstraint?.isActive = infoOpen
            imageSurfaceLeadingConstraint?.isActive = !infoOpen
            imageCarouselLeadingConstraint?.isActive = !infoOpen
            imageMetaBarLeadingConstraint?.isActive = !infoOpen

            // Full-bleed meta + filmstrip when Info is closed; pin to Info trailing when open.
            imageCarouselLeadingConstraint?.constant = 0
            imageMetaBarLeadingConstraint?.constant = 0
            imageCarouselTrailingToSidebarConstraint?.constant = 0
            imageMetaBarTrailingToSidebarConstraint?.constant = 0
            imageCarouselHeightConstraint?.constant = showCarousel ? imageCarouselHeight : 0

            syncImageStudioSettingsPanelGeometry()
            syncImageStudioIntegratedChromeAppearance()
            view.layoutSubtreeIfNeeded()
            layoutImageStudioSidebarDivider()
            leftImageInfoSheet.applyStudioChromeBackground()
            imageFolderCarousel.refreshEdgeFades()
            // Sidebar width changes the clip; keep the selected thumb visible (esp. first/last).
            imageFolderCarousel.recenterSelected(animated: false)
            DispatchQueue.main.async { [weak self] in
                self?.imageFolderCarousel.recenterSelected(animated: false)
            }
            trailing = 0
            }
        } else {
            imageCarouselTrailingToSidebarConstraint?.isActive = false
            imageMetaBarTrailingToSidebarConstraint?.isActive = false
            imageSurfaceTrailingToSidebarConstraint?.isActive = false
            imageSurfaceLeadingToInfoConstraint?.isActive = false
            imageCarouselLeadingToInfoConstraint?.isActive = false
            imageMetaBarLeadingToInfoConstraint?.isActive = false
            imageSurfaceLeadingConstraint?.isActive = true
            imageCarouselLeadingConstraint?.isActive = true
            imageMetaBarLeadingConstraint?.isActive = true
            imageCarouselTrailingConstraint?.isActive = true
            imageMetaBarTrailingConstraint?.isActive = true
            imageSurfaceTrailingConstraint?.isActive = true

            imageCarouselLeadingConstraint?.constant = 0
            imageCarouselTrailingConstraint?.constant = 0
            imageMetaBarLeadingConstraint?.constant = 0
            imageMetaBarTrailingConstraint?.constant = 0
            imageCarouselHeightConstraint?.constant = imageCarouselHeight
            syncImageStudioSettingsPanelGeometry()
            styleRightSettingsPanel()
        }

        if !isImage || !isLeftImageInfoFullyOpen() {
            imageSurfaceLeadingConstraint?.constant = leading
        }
        if !isImage {
            imageSurfaceTrailingConstraint?.constant = trailing
        }
        imageSurfaceTopConstraint?.constant = top
        imageSurfaceBottomConstraint?.constant = bottom
        syncEdgeHotZoneStripInsets()
    }

    private func imageStudioSettingsTargetWidth(scale: CGFloat) -> CGFloat {
        imageStudioSettingsPanelWidth * max(scale, 1)
    }

    private func videoSettingsTargetWidth(scale: CGFloat) -> CGFloat {
        baseSettingsPanelWidth * max(scale, 1)
    }

    private func syncSettingsPanelGeometry() {
        let scale = max(lastAppliedUIScale, 1)
        let sheetVisible = !rightSettingsSheet.isHidden
        let titleInset = max(30, ImmersiveWindowChrome.titleBarChromeStripHeight(for: view.window))

        switch activeMediaKind {
        case .image:
            settingsPanelTopConstraint?.constant = titleInset
            imageSettingsTabsTopConstraint?.constant = 12
            settingsPanelWidthConstraint?.constant = sheetVisible
                ? imageStudioSettingsTargetWidth(scale: scale)
                : 0
            leftImageInfoTopConstraint?.constant = titleInset
            leftImageInfoWidthConstraint?.constant = leftImageInfoSheet.isHidden
                ? 0
                : imageStudioSettingsTargetWidth(scale: scale)
            if !leftImageInfoSheet.isHidden || sheetVisible {
                layoutImageStudioSidebarDivider()
                leftImageInfoSheet.applyStudioChromeBackground()
            }
        case .video:
            settingsPanelTopConstraint?.constant = 0
            imageSettingsTabsTopConstraint?.constant = settingsTabsTopInset
            settingsPanelWidthConstraint?.constant = sheetVisible
                ? videoSettingsTargetWidth(scale: scale)
                : 0
            leftImageInfoTopConstraint?.constant = 0
            leftImageInfoWidthConstraint?.constant = 0
        case .empty:
            settingsPanelTopConstraint?.constant = 0
            settingsPanelWidthConstraint?.constant = 0
            leftImageInfoTopConstraint?.constant = 0
            leftImageInfoWidthConstraint?.constant = 0
        }
    }

    private func isLeftImageInfoFullyOpen() -> Bool {
        !leftImageInfoSheet.isHidden && (leftImageInfoWidthConstraint?.constant ?? 0) > 1
    }

    private func showLeftImageInfoSheet() {
        guard activeMediaKind == .image else { return }
        leftImageInfoSheet.isHidden = false
        refreshImageInfoSidebar()
        syncSettingsPanelGeometry()
        leftImageInfoSheet.applyStudioChromeBackground()
        updateImageStudioLayoutInsets()
        raisePlaybackChromeToFront()
        syncEdgeHotZoneAffordances()
        updateImageInfoButtonAppearance()
    }

    private func hideLeftImageInfoSheet() {
        guard !leftImageInfoSheet.isHidden else {
            leftImageInfoWidthConstraint?.constant = 0
            updateImageInfoButtonAppearance()
            return
        }
        leftImageInfoSheet.isHidden = true
        leftImageInfoWidthConstraint?.constant = 0
        if activeMediaKind == .image {
            updateImageStudioLayoutInsets()
            raisePlaybackChromeToFront()
            syncEdgeHotZoneAffordances()
        }
        updateImageInfoButtonAppearance()
    }

    private func refreshImageInfoSidebar() {
        guard activeMediaKind == .image, let url = currentMediaURL else {
            leftImageInfoSheet.clear()
            return
        }
        let requested = url.standardizedFileURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let metadata = ImageFileMetadata.load(from: requested)
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeMediaKind == .image,
                      self.currentMediaURL?.standardizedFileURL == requested else { return }
                self.leftImageInfoSheet.configure(metadata)
            }
        }
    }

    /// Image studio: sit the edit column under the translucent title chrome and use a narrower width.
    private func syncImageStudioSettingsPanelGeometry() {
        syncSettingsPanelGeometry()
    }

    /// Opaque shared chrome so the edit column reads as part of the studio floor, not a floating sheet.
    private func syncImageStudioIntegratedChromeAppearance() {
        styleRightSettingsPanel()
        styleImageToolsBar()
        imageStudioMetaBar.applyStudioChromeBackground()
        imageFolderCarousel.applyStudioChromeBackground()
        leftImageInfoSheet.applyStudioChromeBackground()
    }

    /// Opaque fill + separator border matching how the edit column reads over studio floor
    /// (video bar uses an opaque plate; translucent wash would brighten over the photo).
    private func styleImageToolsBar() {
        guard activeMediaKind == .image else {
            imageToolsBarFillView.isHidden = true
            MusicStylePlaybackBar.applyChrome(to: imageControlsContainer)
            return
        }
        let appearance = view.effectiveAppearance
        imageControlsContainer.wantsLayer = true
        imageControlsContainer.layer?.cornerRadius = MusicStylePlaybackBar.barCornerRadius
        imageControlsContainer.layer?.masksToBounds = true
        imageControlsContainer.layer?.shadowOpacity = 0
        imageControlsContainer.layer?.shadowPath = nil
        // Fill view owns the studio wash so the photo can’t lighten it.
        imageControlsContainer.layer?.backgroundColor = nil
        imageControlsContainer.layer?.borderWidth = 1
        imageControlsContainer.layer?.borderColor = LaughTheme.imageStudioChromeBorder(appearance: appearance).cgColor
        imageToolsBarFillView.isHidden = false
        imageToolsBarFillView.layer?.backgroundColor =
            LaughTheme.imageStudioPanelWashResolved(appearance: appearance).cgColor
        MusicStylePlaybackBar.syncRoundedShape(for: imageControlsContainer)
        imageControlsContainer.layer?.shadowOpacity = 0
    }

    private func syncImageStudioFilmstripVisibility() {
        if isImageSlideshowActive {
            imageFolderCarousel.isHidden = true
            imageStudioMetaBar.isHidden = true
            imageCarouselHeightConstraint?.constant = 0
            syncEdgeHotZoneStripInsets()
            return
        }
        let hasSiblings = imageFolderSiblings.count >= 2
        let showCarousel = activeMediaKind == .image && hasSiblings && !imageCarouselUserHidden
        imageFolderCarousel.isHidden = !showCarousel
        imageStudioMetaBar.isHidden = activeMediaKind != .image
        imageCarouselHeightConstraint?.constant = showCarousel ? imageCarouselHeight : 0
        syncEdgeHotZoneStripInsets()
    }

    private func refreshImageStudioMetaBar() {
        guard activeMediaKind == .image, let url = currentMediaURL else { return }
        let path = url.path
        let percent = Int((imageSurfaceView.zoomScale * 100).rounded())
        imageStudioMetaBar.configure(
            fileName: url.lastPathComponent,
            isFavorite: ImageLibraryMetaStore.isFavorite(path: path),
            rating: ImageLibraryMetaStore.rating(path: path),
            zoomPercent: percent,
            isFitZoom: imageSurfaceView.isApproximatelyFitZoom,
            carouselVisible: !imageCarouselUserHidden && imageFolderSiblings.count >= 2,
            showingBefore: imageAdjustSession.isShowingBefore
        )
    }

    private func applyImageStudioZoomMenuChoice(_ choice: ImageStudioZoomMenuChoice) {
        guard activeMediaKind == .image else { return }
        switch choice {
        case .fitScreen:
            imageSurfaceView.resetZoom()
        case .percent(let percent):
            let scale = max(0.2, min(24.0, CGFloat(percent) / 100.0))
            imageSurfaceView.setZoomScale(scale)
        }
        updateImageZoomPercentLabel()
    }

    private func toggleImageFavorite() {
        guard let url = currentMediaURL else { return }
        let path = url.path
        ImageLibraryMetaStore.setFavorite(!ImageLibraryMetaStore.isFavorite(path: path), path: path)
        refreshImageStudioMetaBar()
    }

    private func setImageRating(_ rating: Int) {
        guard let url = currentMediaURL else { return }
        ImageLibraryMetaStore.setRating(rating, path: url.path)
        refreshImageStudioMetaBar()
    }

    private func toggleImageCarouselVisibility() {
        guard imageFolderSiblings.count >= 2 else { return }
        imageCarouselUserHidden.toggle()
        syncImageStudioFilmstripVisibility()
        updateImageStudioLayoutInsets()
        refreshImageStudioMetaBar()
    }

    // MARK: - Image immersive / slideshow

    var canToggleImageSlideshow: Bool {
        activeMediaKind == .image && currentMediaURL != nil && playbackLibraryOverlay == .closed
    }

    /// F — immersive full-screen image (no auto-advance). Esc / F again exits.
    func toggleImageImmersivePresentation() {
        guard canToggleImageSlideshow else { return }
        if isImageSlideshowActive {
            exitImageSlideshow()
        } else {
            enterImageImmersive(startPlaying: false)
        }
    }

    /// ⌥⌘S — start/stop auto-advance. Enters immersive if needed; does not exit on stop.
    func toggleImageSlideshow() {
        guard canToggleImageSlideshow else { return }
        if !isImageSlideshowActive {
            enterImageImmersive(startPlaying: true)
            return
        }
        setImageSlideshowPlaying(!imageSlideshowPlaying)
        revealImageSlideshowControls()
    }

    private func enterImageImmersive(startPlaying: Bool) {
        guard canToggleImageSlideshow, !isImageSlideshowActive else { return }
        let stored = UserDefaults.standard.double(forKey: Self.imageSlideshowIntervalDefaultsKey)
        if stored == 2 || stored == 4 || stored == 8 {
            imageSlideshowInterval = stored
        } else {
            imageSlideshowInterval = 4
        }

        imageSlideshowRestoreLeftInfo = !leftImageInfoSheet.isHidden
        imageSlideshowRestoreRightSettings = !rightSettingsSheet.isHidden
        imageSlideshowEnteredFullscreen = false

        hideLeftImageInfoSheet()
        hideSettingsSheet()
        // Only the immersive controls bar — never the image tools / playback bar.
        imageControlsContainer.isHidden = true
        imageControlsContainer.alphaValue = 0
        imageStudioCommitFooter.isHidden = true
        isImageSlideshowActive = true
        syncImageStudioFilmstripVisibility()
        updateImageStudioLayoutInsets()

        dragHostView.setImageStudioGradientActive(false)
        dragHostView.layer?.backgroundColor = NSColor.black.cgColor
        imageFit()

        immersiveChromeHideWorkItem?.cancel()
        immersiveChromeHideWorkItem = nil
        setImmersiveChromeVisible(false, animated: false)
        updateTitleBarChromeStrip(visible: false, animated: false)
        removeEdgeHotZoneClickMonitor()
        leftEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: false)
        rightEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: false)

        if let window = view.window, !window.styleMask.contains(.fullScreen) {
            imageSlideshowEnteredFullscreen = true
            // Don’t prepareImmersiveChromeForFullscreenToggle — that flashes the grey title plate.
            window.toggleFullScreen(nil)
        }

        installImageSlideshowPointerMonitorIfNeeded()
        imageSlideshowControls.isHidden = false
        view.addSubview(imageSlideshowControls, positioned: .above, relativeTo: nil)
        setImageSlideshowPlaying(startPlaying)
        revealImageSlideshowControls()
        // FS transition can re-assert title chrome; pin edge-to-edge black again.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isImageSlideshowActive else { return }
            self.setImmersiveChromeVisible(false, animated: false)
            self.updateTitleBarChromeStrip(visible: false, animated: false)
        }
    }

    private func exitImageSlideshow(restoreStudio: Bool = true) {
        guard isImageSlideshowActive else { return }
        stopImageSlideshowTimer()
        imageSlideshowPlaying = false
        removeImageSlideshowPointerMonitor()
        imageSlideshowControlsHideWork?.cancel()
        imageSlideshowControlsHideWork = nil
        imageSlideshowControls.isHidden = true
        imageSlideshowControls.alphaValue = 0

        let restoreLeft = imageSlideshowRestoreLeftInfo
        let restoreRight = imageSlideshowRestoreRightSettings
        let leaveFullscreen = imageSlideshowEnteredFullscreen
        imageSlideshowEnteredFullscreen = false
        isImageSlideshowActive = false

        if leaveFullscreen, let window = view.window, window.styleMask.contains(.fullScreen) {
            prepareImmersiveChromeForFullscreenToggle()
            window.toggleFullScreen(nil)
        }

        guard restoreStudio, activeMediaKind == .image else { return }

        dragHostView.setImageStudioGradientActive(true)
        showImageChrome()
        if restoreRight {
            if rightSettingsSheet.isHidden {
                showSettingsSheet()
            }
            if restoreLeft {
                showLeftImageInfoSheet()
            } else {
                hideLeftImageInfoSheet()
            }
        } else {
            hideSettingsSheet()
            if restoreLeft {
                showLeftImageInfoSheet()
            } else {
                hideLeftImageInfoSheet()
            }
        }
        syncImageStudioFilmstripVisibility()
        updateImageStudioLayoutInsets()
        installEdgeHotZoneClickMonitorIfNeeded()
        syncEdgeHotZoneAffordances()
    }

    private func setImageSlideshowPlaying(_ playing: Bool) {
        imageSlideshowPlaying = playing
        if playing {
            restartImageSlideshowTimer()
        } else {
            stopImageSlideshowTimer()
        }
        refreshImageSlideshowControls()
    }

    private func toggleImageSlideshowPlayback() {
        guard isImageSlideshowActive else { return }
        setImageSlideshowPlaying(!imageSlideshowPlaying)
        revealImageSlideshowControls()
    }

    private func setImageSlideshowInterval(_ interval: TimeInterval) {
        guard interval == 2 || interval == 4 || interval == 8 else { return }
        imageSlideshowInterval = interval
        UserDefaults.standard.set(interval, forKey: Self.imageSlideshowIntervalDefaultsKey)
        if imageSlideshowPlaying {
            restartImageSlideshowTimer()
        }
        refreshImageSlideshowControls()
    }

    private func stepImageSlideshow(forward: Bool) {
        guard isImageSlideshowActive, activeMediaKind == .image else { return }
        guard let current = currentMediaURL else { return }
        let urls = imageFolderSiblings.map(\.url)
        guard let next = FolderPlaybackNeighbors.adjacentURLWrapping(
            in: urls,
            around: current,
            forward: forward
        ) else {
            return
        }
        stashDevelopWorkingForCurrentIfNeeded()
        loadImage(url: next)
        // Caption updates quietly — ←/→ must not flash the bar; mouse move reveals it.
        refreshImageSlideshowControls()
        if imageSlideshowPlaying {
            restartImageSlideshowTimer()
        }
    }

    private func restartImageSlideshowTimer() {
        stopImageSlideshowTimer()
        guard isImageSlideshowActive, imageSlideshowPlaying else { return }
        guard imageFolderSiblings.count >= 2 else { return }
        let timer = Timer(timeInterval: imageSlideshowInterval, repeats: true) { [weak self] _ in
            self?.stepImageSlideshow(forward: true)
        }
        RunLoop.main.add(timer, forMode: .common)
        imageSlideshowTimer = timer
    }

    private func stopImageSlideshowTimer() {
        imageSlideshowTimer?.invalidate()
        imageSlideshowTimer = nil
    }

    private func refreshImageSlideshowControls() {
        guard let url = currentMediaURL else {
            imageSlideshowControls.configure(playing: false, interval: imageSlideshowInterval, caption: "")
            return
        }
        let urls = imageFolderSiblings.map(\.url.standardizedFileURL)
        let current = url.standardizedFileURL
        let index = urls.firstIndex(of: current).map { $0 + 1 } ?? 1
        let count = max(urls.count, 1)
        let caption = "\(url.lastPathComponent)  ·  \(index) / \(count)"
        imageSlideshowControls.configure(
            playing: imageSlideshowPlaying,
            interval: imageSlideshowInterval,
            caption: caption
        )
    }

    private func revealImageSlideshowControls() {
        guard isImageSlideshowActive else { return }
        imageSlideshowControls.isHidden = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            self.imageSlideshowControls.animator().alphaValue = 1
        }
        scheduleImageSlideshowControlsHide()
    }

    private func scheduleImageSlideshowControlsHide() {
        imageSlideshowControlsHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isImageSlideshowActive else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.28
                self.imageSlideshowControls.animator().alphaValue = 0
            }
        }
        imageSlideshowControlsHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func installImageSlideshowPointerMonitorIfNeeded() {
        guard imageSlideshowPointerMonitor == nil else { return }
        imageSlideshowPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            guard let self, self.isImageSlideshowActive else { return event }
            self.revealImageSlideshowControls()
            return event
        }
    }

    private func removeImageSlideshowPointerMonitor() {
        if let imageSlideshowPointerMonitor {
            NSEvent.removeMonitor(imageSlideshowPointerMonitor)
            self.imageSlideshowPointerMonitor = nil
        }
    }

    private func setImageBeforeAfter(showingBefore: Bool) {
        imageAdjustSession.setShowingBefore(showingBefore)
        refreshImageStudioMetaBar()
    }

    private func applyImageBeforeAfterPresentation() {
        applyOpenImageAdjustPresentation()
    }

    private func applyLibraryBrowseLayoutMode(dockedForImageStudio: Bool) {
        guard libraryChromeInstalled else { return }
        if dockedForImageStudio {
            libraryBrowseTrailingToEdgeConstraint?.isActive = false
            libraryBrowseWidthConstraint?.isActive = true
        } else {
            libraryBrowseWidthConstraint?.isActive = false
            libraryBrowseTrailingToEdgeConstraint?.isActive = true
        }
    }

    private func updateImageZoomPercentLabel() {
        let percent = Int((imageSurfaceView.zoomScale * 100).rounded())
        imageZoomPercentLabel.stringValue = "\(percent)%"
        if activeMediaKind == .image {
            refreshImageStudioMetaBar()
        }
    }

    /// Queue drop target is shown only when something is already playing or queued.
    private var canAcceptQueueDrop: Bool {
        currentMediaURL != nil || !queue.isEmpty
    }

    private func setQueueDropZoneVisibleForDrag(_ visible: Bool) {
        let shouldShow = visible && canAcceptQueueDrop
        let shouldHide = !shouldShow
        guard queueDropZone.isHidden != shouldHide else { return }
        queueDropZone.isHidden = shouldHide
        if shouldShow {
            raisePlaybackChromeToFront()
        }
    }

    private func styleTitleBarChromeStrip() {
        titleBarChromeStrip.refreshPlate()
    }

    private func styleRightSettingsPanel() {
        let appearance = view.effectiveAppearance
        // Same opaque plate as the title-bar strip — never translucent over video,
        // and never NSVisualEffectView (Tahoe DesignLibrary).
        let plate = LaughTheme.librarySidebarBackground(appearance: appearance)
        rightSettingsSheet.wantsLayer = true
        rightSettingsSheet.layer?.isOpaque = true
        rightSettingsSheet.layer?.cornerRadius = 0
        rightSettingsSheet.layer?.masksToBounds = true
        rightSettingsSheet.layer?.shadowOpacity = 0
        rightSettingsSheet.layer?.backgroundColor = plate.cgColor
        settingsColumnFillView.isHidden = false
        settingsColumnFillView.layer?.isOpaque = true
        settingsColumnFillView.layer?.backgroundColor = plate.cgColor
        settingsTopOverflowFade.floorColor = plate
        settingsBottomOverflowFade.floorColor = plate
        layoutImageStudioSidebarDivider()

        if activeMediaKind == .image {
            styleImageToolsBar()
        } else {
            imageToolsBarFillView.isHidden = true
            MusicStylePlaybackBar.applyChrome(to: imageControlsContainer)
        }
        settingsTopOverflowFade.refreshOverflow(animated: false)
        settingsBottomOverflowFade.refreshOverflow(animated: false)
    }

    private func layoutImageStudioSidebarDivider() {
        let appearance = view.effectiveAppearance
        let edge = LaughTheme.imageStudioSidebarEdgeBorder(appearance: appearance)
        settingsLeadingDivider.layer?.backgroundColor = edge.cgColor
        // Keep above the wash fill — if this slips under, the edge reads darker than Info’s.
        rightSettingsSheet.addSubview(
            settingsLeadingDivider,
            positioned: .above,
            relativeTo: settingsColumnFillView
        )
        if activeMediaKind == .image {
            imageControlsContainer.layer?.borderColor =
                LaughTheme.imageStudioChromeBorder(appearance: appearance).cgColor
            imageToolsBarFillView.layer?.backgroundColor =
                LaughTheme.imageStudioPanelWashResolved(appearance: appearance).cgColor
        }
    }

    private func configureSettingsTabsAppearance() {
        videoSettingsTabsRow.orientation = .horizontal
        videoSettingsTabsRow.alignment = .centerY
        videoSettingsTabsRow.distribution = .fillEqually
        videoSettingsTabsRow.spacing = 0
        imageSettingsTabsRow.orientation = .horizontal
        imageSettingsTabsRow.alignment = .centerY
        imageSettingsTabsRow.distribution = .fillEqually
        imageSettingsTabsRow.spacing = 0

        buildSettingsTabButtons(
            titlesAndSymbols: [("Video", "film"), ("Audio", "speaker.wave.2"), ("Subtitles", "captions.bubble")],
            in: videoSettingsTabsRow,
            storage: &videoSettingsTabButtons,
            headerStorage: &videoSettingsTabHeaders,
            action: #selector(videoSettingsTabPressed(_:))
        )
        buildSettingsTabButtons(
            titlesAndSymbols: [("Edits", "slider.horizontal.3"), ("Presets", "square.grid.2x2")],
            in: imageSettingsTabsRow,
            storage: &imageSettingsTabButtons,
            headerStorage: &imageSettingsTabHeaders,
            action: #selector(imageSettingsTabPressed(_:))
        )
        applySettingsTabButtonState()
    }

    private func buildSettingsTabButtons(
        titlesAndSymbols: [(String, String)],
        in row: NSStackView,
        storage: inout [HoverTextButton],
        headerStorage: inout [SettingsTabHeaderItemView],
        action: Selector
    ) {
        row.arrangedSubviews.forEach { view in
            row.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        storage.removeAll()
        headerStorage.removeAll()

        for (index, payload) in titlesAndSymbols.enumerated() {
            let button = HoverTextButton()
            button.tabLabel = payload.0
            button.symbolName = payload.1
            button.tag = index
            button.target = self
            button.action = action
            button.onHoverChanged = { [weak self] _ in
                self?.applySettingsTabButtonState()
            }
            storage.append(button)
            let item = SettingsTabHeaderItemView(button: button, showsSeparator: index < titlesAndSymbols.count - 1)
            headerStorage.append(item)
            row.addArrangedSubview(item)
        }
    }

    private func applySettingsTabButtonState() {
        applySettingsTabButtonState(
            buttons: videoSettingsTabButtons,
            headers: videoSettingsTabHeaders,
            selectedIndex: selectedVideoSettingsTabIndex
        )
        applySettingsTabButtonState(
            buttons: imageSettingsTabButtons,
            headers: imageSettingsTabHeaders,
            selectedIndex: selectedImageSettingsTabIndex
        )
    }

    private func applySettingsTabButtonState(
        buttons: [HoverTextButton],
        headers: [SettingsTabHeaderItemView],
        selectedIndex: Int
    ) {
        for (index, button) in buttons.enumerated() {
            let isActive = index == selectedIndex
            let color: NSColor
            if isActive {
                color = LaughTheme.settingsTabActive
            } else if button.isHovered {
                color = LaughTheme.settingsTabHover
            } else {
                color = LaughTheme.settingsTabIdle
            }
            button.textColor = color
            button.usesRainbowIcon = false
            // Match Edits/Presets: icon follows label idle/hover/active, not playback teal.
            button.iconTintColor = color
            button.needsDisplay = true
            if index < headers.count {
                headers[index].isActive = isActive
            }
        }
    }

    private func raisePlaybackChromeToFront() {
        if isImageSlideshowActive {
            view.addSubview(imageSlideshowControls, positioned: .above, relativeTo: nil)
            return
        }
        // Filmstrip / meta above edge strips so thumbs & favorites receive clicks first.
        view.addSubview(imageFolderCarousel, positioned: .above, relativeTo: imageSurfaceView)
        view.addSubview(imageStudioMetaBar, positioned: .above, relativeTo: imageFolderCarousel)
        // Image studio: Info (left) + Edits (right) are full-height columns around the content strip.
        if activeMediaKind == .image, !leftImageInfoSheet.isHidden {
            view.addSubview(leftImageInfoSheet, positioned: .above, relativeTo: imageStudioMetaBar)
        }
        if activeMediaKind == .image, !rightSettingsSheet.isHidden {
            view.addSubview(rightSettingsSheet, positioned: .above, relativeTo: imageStudioMetaBar)
            ensureSettingsTabRowsAboveContent()
        }
        view.addSubview(controlsContainer, positioned: .above, relativeTo: rightSettingsSheet)
        view.addSubview(imageControlsContainer, positioned: .above, relativeTo: rightSettingsSheet)
        view.addSubview(queueDropZone, positioned: .above, relativeTo: rightSettingsSheet)
        // Edge cues above content, but below filmstrip/meta so bottom chrome wins hits.
        view.addSubview(leftEdgeHotZoneAffordance, positioned: .above, relativeTo: imageControlsContainer)
        view.addSubview(rightEdgeHotZoneAffordance, positioned: .above, relativeTo: leftEdgeHotZoneAffordance)
        view.addSubview(imageFolderCarousel, positioned: .above, relativeTo: rightEdgeHotZoneAffordance)
        view.addSubview(imageStudioMetaBar, positioned: .above, relativeTo: imageFolderCarousel)
        if activeMediaKind != .image, !rightSettingsSheet.isHidden {
            ensureSettingsTabRowsAboveContent()
        }
        if libraryChromeInstalled {
            if !openButton.isHidden {
                view.addSubview(openButton, positioned: .above, relativeTo: libraryBrowse)
                view.addSubview(hintLabel, positioned: .above, relativeTo: libraryBrowse)
            }
            view.addSubview(librarySidebar, positioned: .above, relativeTo: playerSurfaceView)
            view.addSubview(libraryBrowse, positioned: .above, relativeTo: playerSurfaceView)
            view.addSubview(librarySidebar, positioned: .above, relativeTo: imageSurfaceView)
            view.addSubview(libraryBrowse, positioned: .above, relativeTo: imageFolderCarousel)
            // Folder management must sit above the floating playback/image bars.
            if playbackLibraryOverlay != .closed {
                view.addSubview(librarySidebar, positioned: .above, relativeTo: controlsContainer)
                view.addSubview(libraryBrowse, positioned: .above, relativeTo: controlsContainer)
                view.addSubview(librarySidebar, positioned: .above, relativeTo: imageControlsContainer)
                view.addSubview(libraryBrowse, positioned: .above, relativeTo: imageControlsContainer)
            }
            view.addSubview(playbackMiniPreview, positioned: .above, relativeTo: libraryBrowse)
        }
        raiseTitleBarChromeToFront()
        raiseEdgeHotZoneAffordancesToFront()
        raisePlaybackMiniPreviewAboveLibrary()
    }

    private func raiseEdgeHotZoneAffordancesToFront() {
        // Above the video surface and title chrome so the hover wash stays visible.
        view.addSubview(leftEdgeHotZoneAffordance, positioned: .above, relativeTo: playerSurfaceView)
        view.addSubview(rightEdgeHotZoneAffordance, positioned: .above, relativeTo: leftEdgeHotZoneAffordance)
        if !titleBarChromeStrip.isHidden {
            view.addSubview(leftEdgeHotZoneAffordance, positioned: .above, relativeTo: titleBarChromeStrip)
            view.addSubview(rightEdgeHotZoneAffordance, positioned: .above, relativeTo: leftEdgeHotZoneAffordance)
        }
        if !leftImageInfoSheet.isHidden {
            view.addSubview(leftImageInfoSheet, positioned: .above, relativeTo: titleBarChromeStrip)
            // Keep the library open-zone strip visible over the Info column’s leading edge.
            view.addSubview(leftEdgeHotZoneAffordance, positioned: .above, relativeTo: leftImageInfoSheet)
        }
        if !rightSettingsSheet.isHidden {
            // Keep the close-zone strip visible beside the settings column.
            view.addSubview(rightEdgeHotZoneAffordance, positioned: .above, relativeTo: rightSettingsSheet)
        }
        if activeMediaKind == .image {
            if !imageFolderCarousel.isHidden {
                view.addSubview(imageFolderCarousel, positioned: .above, relativeTo: rightEdgeHotZoneAffordance)
            }
            if !imageStudioMetaBar.isHidden {
                view.addSubview(imageStudioMetaBar, positioned: .above, relativeTo: imageFolderCarousel)
            }
            if !imageControlsContainer.isHidden {
                view.addSubview(imageControlsContainer, positioned: .above, relativeTo: imageStudioMetaBar)
            }
        }
    }

    /// Keep the floating mini-preview above the library plate after other chrome reorders.
    private func raisePlaybackMiniPreviewAboveLibrary() {
        guard libraryChromeInstalled, !playbackMiniPreview.isHidden else { return }
        view.addSubview(playbackMiniPreview, positioned: .above, relativeTo: libraryBrowse)
        if !titleBarChromeStrip.isHidden {
            view.addSubview(titleBarChromeStrip, positioned: .above, relativeTo: playbackMiniPreview)
        }
    }

    private func setEdgeHotZonePointerCursor(_ active: Bool) {
        if active {
            guard !edgeHotZoneCursorPushed else { return }
            edgeHotZoneCursorPushed = true
            NSCursor.pointingHand.push()
        } else if edgeHotZoneCursorPushed {
            edgeHotZoneCursorPushed = false
            NSCursor.pop()
        }
    }

    private func raiseTitleBarChromeToFront() {
        guard !titleBarChromeStrip.isHidden else { return }
        view.addSubview(titleBarChromeStrip, positioned: .above, relativeTo: libraryBrowse)
        view.addSubview(titleBarChromeStrip, positioned: .above, relativeTo: librarySidebar)
        view.addSubview(titleBarChromeStrip, positioned: .above, relativeTo: playbackMiniPreview)
        if !rightSettingsSheet.isHidden {
            view.addSubview(rightSettingsSheet, positioned: .above, relativeTo: titleBarChromeStrip)
        }
    }

    private func updateSettingsContentBottomInset() {
        scheduleSettingsContentBottomInsetUpdate()
    }

    private func scheduleSettingsContentBottomInsetUpdate() {
        guard !settingsBottomInsetScheduled else { return }
        settingsBottomInsetScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.settingsBottomInsetScheduled = false
            let clearance: CGFloat
            switch self.activeMediaKind {
            case .image:
                // Docked edit column — keep a small inset so the last section isn’t flush.
                // Commit footer (when visible) already lifts the scroll bottom.
                clearance = max(self.settingsPanelInnerInset, 16)
            case .empty:
                clearance = self.settingsPanelInnerInset
            case .video:
                // Side column — only a small inset; playback bar sits over the video, not this panel.
                clearance = max(self.settingsPanelInnerInset, 16)
            }
            self.settingsContentBottomConstraint?.constant = -clearance
            self.settingsTopOverflowFade.refreshOverflow(animated: false)
            self.settingsBottomOverflowFade.refreshOverflow(animated: false)
        }
    }

    private func applyContextualSettingsTabs() {
        let isVideo = activeMediaKind == .video
        let isImage = activeMediaKind == .image
        videoSettingsTabsRow.isHidden = !isVideo
        imageSettingsTabsRow.isHidden = !isImage
        applySettingsTabButtonState()
        if isImage {
            updateSettingsTabVisibility()
        } else if isVideo {
            updateSettingsTabVisibility()
        }
    }

    /// Size + codec for an HLS item once AVPlayer has parsed its first segments.
    private func updateAspectRatioFromStreamItem(asset: AVURLAsset) {
        Task { @MainActor in
            let deadline = CFAbsoluteTimeGetCurrent() + 20
            while CFAbsoluteTimeGetCurrent() < deadline {
                guard let item = player.currentItem, item.asset === asset else {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    continue
                }
                let size = item.presentationSize
                let videoTrack = item.tracks.first { $0.assetTrack?.mediaType == .video }?.assetTrack
                if size.width > 0, size.height > 0 {
                    if let videoTrack,
                       let formats = try? await videoTrack.load(.formatDescriptions),
                       let format = formats.first {
                        let fourCC = fourCCString(CMFormatDescriptionGetMediaSubType(format))
                        PlaybackTrace.emit("[DEBUG-playback] video codec fourcc=\(fourCC) (stream)")
                        lastVideoCodecFourCC = fourCC
                        renderMonitor.videoCodecFourCC = fourCC
                    }
                    lastVideoSize = size
                    lastVideoTrackSummary = "HLS stream"
                    if let audioTrack = item.tracks.first(where: { $0.assetTrack?.mediaType == .audio })?.assetTrack,
                       let audioFormats = try? await audioTrack.load(.formatDescriptions),
                       let audioFormat = audioFormats.first {
                        lastAudioSummary = "codec=\(fourCCString(CMFormatDescriptionGetMediaSubType(audioFormat))) (stream)"
                    } else {
                        lastAudioSummary = "stream audio"
                    }
                    updateVideoInfoLabels()
                    applyWindowAspectFromSettings()
                    return
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func beginSecurityScopedAccess(for url: URL) {
        if let previous = securityScopedMediaURL {
            previous.stopAccessingSecurityScopedResource()
            securityScopedMediaURL = nil
        }
        if url.startAccessingSecurityScopedResource() {
            securityScopedMediaURL = url
        }
    }

    private func endSecurityScopedAccess() {
        securityScopedMediaURL?.stopAccessingSecurityScopedResource()
        securityScopedMediaURL = nil
    }

    private func updateAspectRatio(asset: AVURLAsset) {
        // HLS (progressive stream) assets expose no tracks up front — read them off the item.
        if !asset.url.isFileURL {
            updateAspectRatioFromStreamItem(asset: asset)
            return
        }
        Task {
            do {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard let track = tracks.first else {
                    await MainActor.run {
                        self.showCompatibilityFailure(PlaybackErrorFormatter.noVideoTrackMessage())
                    }
                    return
                }
                let formatDescriptions = try await track.load(.formatDescriptions)
                if let formatDesc = formatDescriptions.first {
                    let codec = CMFormatDescriptionGetMediaSubType(formatDesc)
                    let fourCC = fourCCString(codec)
                    await MainActor.run {
                        PlaybackTrace.emit("[DEBUG-playback] video codec fourcc=\(fourCC)")
                        self.lastVideoCodecFourCC = fourCC
                        self.renderMonitor.videoCodecFourCC = fourCC
                        self.updateVideoInfoLabels()
                    }
                }
                let natural = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let transformed = natural.applying(transform)
                let width = abs(transformed.width)
                let height = abs(transformed.height)
                guard width > 0, height > 0 else { return }
                await MainActor.run {
                    self.lastVideoSize = CGSize(width: width, height: height)
                    self.lastVideoTrackSummary = "\(tracks.count) track\(tracks.count == 1 ? "" : "s")"
                    self.updateVideoInfoLabels()
                    self.applyWindowAspectFromSettings()
                }

                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                var audioSummary = "No audio track"
                if let audioTrack = audioTracks.first {
                    let audioFormats = try await audioTrack.load(.formatDescriptions)
                    if let first = audioFormats.first {
                        let audioCodec = self.fourCCString(CMFormatDescriptionGetMediaSubType(first))
                        audioSummary = "codec=\(audioCodec), tracks=\(audioTracks.count)"
                    } else {
                        audioSummary = "tracks=\(audioTracks.count)"
                    }
                }
                await MainActor.run {
                    self.lastAudioSummary = audioSummary
                    self.updateVideoInfoLabels()
                    self.applyWindowAspectFromSettings()
                }
            } catch {
                // Ignore bad metadata and keep current layout behavior.
            }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard playerInterfaceInstalled else { return }
        scheduleTitleBarChromeLayoutUpdate()
        scheduleUIScaleUpdateIfNeeded()
        schedulePlaybackBarLayoutUpdate()
        scheduleMiniPreviewLayoutUpdate()
        scheduleResponsiveControlsLayout()
        if activeMediaKind == .image {
            layoutImageStudioSidebarDivider()
        }
    }

    private func schedulePlaybackBarLayoutUpdate() {
        guard !playbackBarLayoutUpdateScheduled else { return }
        playbackBarLayoutUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.playbackBarLayoutUpdateScheduled = false
            self.updatePlaybackBarWidth()
        }
    }

    private func scheduleMiniPreviewLayoutUpdate() {
        schedulePlaybackBarLayoutUpdate()
        DispatchQueue.main.async { [weak self] in
            self?.updateMiniPreviewLayout()
        }
    }

    private func scheduleTitleBarChromeLayoutUpdate() {
        guard !titleBarLayoutUpdateScheduled else { return }
        titleBarLayoutUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.titleBarLayoutUpdateScheduled = false
            self.updateTitleBarChromeLayout()
        }
    }

    private func scheduleUIScaleUpdateIfNeeded() {
        guard !uiScaleUpdateScheduled else { return }
        uiScaleUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.uiScaleUpdateScheduled = false
            self.applyUIScaleIfNeeded()
        }
    }

    private func scheduleResponsiveControlsLayout() {
        guard !responsiveControlsLayoutScheduled else { return }
        responsiveControlsLayoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.responsiveControlsLayoutScheduled = false
            self.applyResponsiveControlsLayout()
        }
    }

    private func uiScaleForCurrentViewport() -> CGFloat {
        let width = max(view.bounds.width, 1)
        switch width {
        case 0..<1400:
            return 1.0
        case 1400..<2200:
            return 1.12
        case 2200..<3200:
            return 1.25
        default:
            return 1.38
        }
    }

    private func applyUIScaleIfNeeded() {
        let scale = uiScaleForCurrentViewport()
        guard abs(scale - lastAppliedUIScale) > 0.01 else { return }
        lastAppliedUIScale = scale

        librarySidebarWidthConstraint?.constant = baseLibrarySidebarWidth * scale
        syncSettingsPanelGeometry()

        let tabButtons = videoSettingsTabButtons + imageSettingsTabButtons
        tabButtons.forEach { $0.uiScale = scale }
        leftImageInfoSheet.applyTabUIScale(scale)
    }

    private func fourCCString(_ code: FourCharCode) -> String {
        let n = code.bigEndian
        let chars: [CChar] = [
            CChar((n >> 24) & 0xff),
            CChar((n >> 16) & 0xff),
            CChar((n >> 8) & 0xff),
            CChar(n & 0xff),
            0
        ]
        return String(cString: chars)
    }

    private func shouldMonitorVideoRendering(codec: String?) -> Bool {
        guard let codec = codec?.lowercased() else { return false }
        if Self.optimisticFallbackCodecs.contains(codec) { return false }
        if Self.nativeVideoCodecs.contains(codec) { return false }
        return true
    }

    private func isNativeVideoCodec(_ codec: String?) -> Bool {
        guard let codec = codec?.lowercased() else { return false }
        return Self.nativeVideoCodecs.contains(codec)
    }

    private func detachCurrentPlayerItemObserver() {
        if let observedItem {
            observedItem.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.status))
            self.observedItem = nil
        }
    }

    private func isGeneratedFallbackURL(_ url: URL) -> Bool {
        url.path.contains("/LaughPlayerFallback/")
    }

    @objc private func openVideoPressed() {
        delegate?.playerViewControllerDidRequestOpenVideo(self)
    }

    private func showPlaybackError(_ message: String) {
        print("[DEBUG-playback] Error: \(message)")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Cannot play this video"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func showCodecWarning(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Codec Compatibility Warning"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func showCompatibilityFailure(_ message: String) {
        showCompatibilityFailure(PlaybackUserNotice(kind: .genericPlayback, message: message))
    }

    private func showCompatibilityFailure(_ failure: PlaybackOpenFailure) {
        showCompatibilityFailure(
            PlaybackUserNotice(kind: failure.kind, message: failure.userMessage)
        )
    }

    private func showCompatibilityFailure(_ notice: PlaybackUserNotice) {
        print("[DEBUG-playback] CompatibilityFailure: \(notice.message)")
        // Defer ALL banner mutations off the current display-cycle layout. Synchronous
        // addSubview / constraint flips during nested layoutSubtreeIfNeeded recurse into
        // macOS DesignLibrary (SwiftUI HStack) and SIGSEGV on Tahoe
        // (`swift_getObjectType` / `swift_task_isMainExecutor`).
        compatibilityFailureShowGeneration += 1
        let generation = compatibilityFailureShowGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.compatibilityFailureShowGeneration else { return }
            switch notice.action {
            case .openFileAccessSettings:
                self.compatibilityBanner.onAction = { MacPrivacySettings.openFilesAndFoldersPrivacy() }
            case .searchOnlineSubtitles:
                self.compatibilityBanner.onAction = { [weak self] in
                    self?.hideCompatibilityFailure()
                    self?.searchOnlineSubtitlesPressed()
                }
            case .useEmbeddedBitmapSubs:
                self.compatibilityBanner.onAction = { [weak self] in
                    self?.hideCompatibilityFailure()
                    self?.restartWithEmbeddedBitmapSubs()
                }
            case nil:
                self.compatibilityBanner.onAction = nil
            }
            self.compatibilityBanner.show(
                message: notice.message,
                actionTitle: notice.actionTitle
            )
            if self.compatibilityBanner.superview == nil {
                self.view.addSubview(self.compatibilityBanner, positioned: .above, relativeTo: nil)
            }
        }
    }

    /// When bundled ffmpeg is available, remux and retry; otherwise show the user-facing explanation.
    private func handleNativePlaybackUnavailable(_ message: String) {
        guard PlaybackRuntime.canUseBundledCodecStack else {
            showCompatibilityFailure(message)
            return
        }
        guard let inputURL = currentMediaURL, !isGeneratedFallbackURL(inputURL) else {
            showCompatibilityFailure(message)
            return
        }
        if FFmpegVideoFallback.isAvailable() {
            attemptFFmpegFallbackIfNeeded()
        } else {
            showCompatibilityFailure(message)
        }
    }

    private func hideCompatibilityFailure() {
        compatibilityFailureShowGeneration += 1
        compatibilityBanner.hideBanner()
    }

    private func handleRenderFailure(_ message: String) {
        if let url = currentMediaURL, isGeneratedFallbackURL(url) {
            print("[DEBUG-playback] render issue on compatibility file (no re-fallback): \(message)")
            return
        }
        if isNativeVideoCodec(lastVideoCodecFourCC) {
            print("[DEBUG-playback] render probe ignored for native codec=\(lastVideoCodecFourCC ?? "?") (no ffmpeg)")
            return
        }
        showCompatibilityFailure(message)
        attemptFFmpegFallbackIfNeeded()
    }

    private func attemptFFmpegFallbackIfNeeded(plannedRoute: Bool = false, generation: Int? = nil) {
        guard !fallbackInProgress else { return }
        guard let inputURL = currentMediaURL else { return }
        guard !isGeneratedFallbackURL(inputURL) else { return }

        let activeGeneration = generation ?? videoLoadGeneration

        if IncompleteMediaProbe.looksLikeUnreadableContainer(at: inputURL) {
            leavePlaybackPrepareUI()
            showCompatibilityFailure(PlaybackErrorFormatter.incompleteOrDamagedNotice(for: inputURL))
            PlaybackTrace.emit("[DEBUG-fallback] unreadable container header path=\(inputURL.path)")
            return
        }
        if IncompleteMediaProbe.looksLikeIncompleteDownload(at: inputURL) {
            // Header is fine — allow progressive start. Full remux stays blocked until complete.
            showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: inputURL))
            PlaybackTrace.emit("[DEBUG-fallback] source still downloading — progressive only path=\(inputURL.lastPathComponent)")
        }

        if !isMutedForSwitch {
            preparePlayerForVideoSwitch()
        }
        let mpvResumeSec = mpvBackendActive ? (activeSession?.currentTimeSec ?? 0) : nil
        stopMpvBackend()
        FFmpegVideoFallback.terminateRunningProcesses()
        clearPreviewPlaybackState(preserveSourceDuration: playbackPrepareActive)

        // Prefer an already-planned resume (PlaybackResumeStore / explicit startAt). Never replace
        // that with .zero just because the still-attached AVPlayer item is the *previous* file.
        let resumeTime: CMTime
        if let pending = pendingStartTimeAfterLoad {
            let sec = CMTimeGetSeconds(pending)
            resumeTime = (sec.isFinite && sec >= 0) ? pending : .zero
        } else if let mpvResumeSec, mpvResumeSec.isFinite, mpvResumeSec > 0 {
            resumeTime = CMTime(seconds: mpvResumeSec, preferredTimescale: 600)
        } else {
            resumeTime = currentPlayerItemMatchesSource(inputURL) ? player.currentTime() : .zero
        }
        let rawResumeTargetSec = CMTimeGetSeconds(resumeTime)
        stopHLSStreamSession()
        let streamEligible = ProgressiveHLSPolicy.shouldStream(
            sourceIncomplete: IncompleteMediaProbe.looksLikeIncompleteDownload(at: inputURL),
            pathExtension: inputURL.pathExtension
        )

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            guard FFmpegVideoFallback.isAvailable() else {
                let lookup = BundledCodecTools.diagnosticSummary(for: "ffmpeg")
                await MainActor.run {
                    self.showCompatibilityFailure(
                        PlaybackErrorFormatter.decoderUnavailableMessage(lookup: lookup)
                    )
                }
                return
            }
            if streamEligible {
                await MainActor.run {
                    guard activeGeneration == self.videoLoadGeneration else { return }
                    self.startHLSStreamPlayback(
                        inputURL: inputURL,
                        activeGeneration: activeGeneration,
                        resumeTime: resumeTime,
                        rawResumeTargetSec: rawResumeTargetSec,
                        plannedRoute: plannedRoute
                    )
                }
                return
            }
            if !plannedRoute, FFmpegVideoFallback.shouldPreferBlockingRemux(for: inputURL) {
                await MainActor.run {
                    guard activeGeneration == self.videoLoadGeneration else { return }
                    PlaybackTrace.emit("[DEBUG-fallback] blocking remux preferred (audio transcode)")
                    self.runBlockingRemuxFallback(
                        inputURL: inputURL,
                        activeGeneration: activeGeneration,
                        resumeTime: resumeTime,
                        rawResumeTargetSec: rawResumeTargetSec,
                        plannedRoute: plannedRoute
                    )
                }
                return
            }
            let remuxStart = FFmpegVideoFallback.beginRemux(
                inputURL: inputURL,
                preferStartSec: rawResumeTargetSec.isFinite ? max(0, rawResumeTargetSec) : 0
            )
            await MainActor.run {
                guard activeGeneration == self.videoLoadGeneration else { return }
                self.applyRemuxStart(
                    remuxStart,
                    inputURL: inputURL,
                    activeGeneration: activeGeneration,
                    resumeTime: resumeTime,
                    rawResumeTargetSec: rawResumeTargetSec,
                    plannedRoute: plannedRoute
                )
            }
        }
    }

    // MARK: - Progressive HLS stream (still-downloading MKV)

    private func stopHLSStreamSession() {
        hlsStreamProgressTimer?.invalidate()
        hlsStreamProgressTimer = nil
        hlsStreamSession?.stop()
        hlsStreamSession = nil
        hlsStreamSubtitleCompanions = []
        hlsStreamSegmentedSec = 0
        hlsEdgeHoldSec = nil
        hlsStallTicks = 0
        hlsLastSampleSec = nil
        hlsSeekInFlightSec = nil
        hlsQueuedSeekSec = nil
    }

    private var hlsStreamActive: Bool { hlsStreamSession != nil }

    /// Old tip/seek-window pipeline — used when the stream can't start.
    private func startClipPipelineFallback(
        inputURL: URL,
        activeGeneration: Int,
        resumeTime: CMTime,
        rawResumeTargetSec: Double,
        plannedRoute: Bool
    ) {
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let remuxStart = FFmpegVideoFallback.beginRemux(
                inputURL: inputURL,
                preferStartSec: rawResumeTargetSec.isFinite ? max(0, rawResumeTargetSec) : 0
            )
            await MainActor.run {
                guard activeGeneration == self.videoLoadGeneration else { return }
                self.applyRemuxStart(
                    remuxStart,
                    inputURL: inputURL,
                    activeGeneration: activeGeneration,
                    resumeTime: resumeTime,
                    rawResumeTargetSec: rawResumeTargetSec,
                    plannedRoute: plannedRoute
                )
            }
        }
    }

    private func startHLSStreamPlayback(
        inputURL: URL,
        activeGeneration: Int,
        resumeTime: CMTime,
        rawResumeTargetSec: Double,
        plannedRoute: Bool
    ) {
        fallbackInProgress = true
        fallbackSessionToken += 1
        let sessionToken = fallbackSessionToken
        fallbackStartedAt = CFAbsoluteTimeGetCurrent()
        fallbackLastMethod = "hls-stream"
        updatePlayPauseButtonIcon()
        updateSeekBarPreparingState()
        let requestedResume = rawResumeTargetSec.isFinite ? max(0, rawResumeTargetSec) : 0

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let probe = FFmpegVideoFallback.probeStreamSource(for: inputURL)
            let sourceDuration = probe.durationSec
            let session = ProgressiveHLSSession(sourceURL: inputURL, subtitleStreams: probe.subtitles)
            var startError: String?
            if let ffmpeg = BundledCodecTools.ffmpegExecutablePath() {
                do {
                    try session.start(
                        ffmpegPath: ffmpeg,
                        videoArgs: FFmpegVideoFallback.streamVideoCopyArguments(for: inputURL),
                        sourceAudioCodec: probe.audioCodec
                    )
                } catch {
                    startError = "\(error)"
                }
            } else {
                startError = "ffmpeg missing"
            }
            let startFailed = startError != nil
            let registered: Bool = await MainActor.run {
                guard sessionToken == self.fallbackSessionToken,
                      activeGeneration == self.videoLoadGeneration,
                      !startFailed else { return false }
                self.hlsStreamSession = session
                self.activePreviewSourceDurationSec = sourceDuration
                return true
            }
            guard registered else {
                session.stop()
                if let startError {
                    PlaybackTrace.emit("[DEBUG-hls] start failed (\(startError)) — clip pipeline")
                    await MainActor.run {
                        guard activeGeneration == self.videoLoadGeneration else { return }
                        self.startClipPipelineFallback(
                            inputURL: inputURL,
                            activeGeneration: activeGeneration,
                            resumeTime: resumeTime,
                            rawResumeTargetSec: rawResumeTargetSec,
                            plannedRoute: plannedRoute
                        )
                    }
                }
                return
            }

            // Segmenting runs ~100x realtime: wait until the resume point is covered, or the
            // feeder parks at the download edge.
            let waitStart = CFAbsoluteTimeGetCurrent()
            var progress = HLSPlaylistProgress.empty
            var lastGrowthAt = waitStart
            var lastSegmented = 0.0
            while CFAbsoluteTimeGetCurrent() - waitStart < 45 {
                progress = session.progress
                if progress.segmentedDurationSec > lastSegmented {
                    lastSegmented = progress.segmentedDurationSec
                    lastGrowthAt = CFAbsoluteTimeGetCurrent()
                }
                if ProgressiveHLSPolicy.readyToAttach(
                    progress: progress,
                    resumeSec: requestedResume,
                    feederWaiting: session.waitingForDownload,
                    stalledSec: CFAbsoluteTimeGetCurrent() - lastGrowthAt
                ) { break }
                if session.ffmpegExited, progress.segmentCount == 0 { break }
                let stillCurrent = await MainActor.run { sessionToken == self.fallbackSessionToken }
                guard stillCurrent else { return }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let finalProgress = progress
            await MainActor.run {
                guard sessionToken == self.fallbackSessionToken,
                      activeGeneration == self.videoLoadGeneration,
                      self.hlsStreamSession === session else { return }
                guard finalProgress.segmentCount > 0, let playlistURL = session.playlistURL else {
                    PlaybackTrace.emit("[DEBUG-hls] no segments produced — clip pipeline")
                    self.stopHLSStreamSession()
                    self.startClipPipelineFallback(
                        inputURL: inputURL,
                        activeGeneration: activeGeneration,
                        resumeTime: resumeTime,
                        rawResumeTargetSec: rawResumeTargetSec,
                        plannedRoute: plannedRoute
                    )
                    return
                }
                let startSec = ProgressiveHLSPolicy.startSec(
                    resumeSec: requestedResume,
                    segmentedSec: finalProgress.segmentedDurationSec,
                    ended: finalProgress.ended
                )
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] attach segmented=%.1fs resume=%.1fs start=%.1fs waitedMs=%.0f",
                    finalProgress.segmentedDurationSec,
                    requestedResume,
                    startSec,
                    (CFAbsoluteTimeGetCurrent() - waitStart) * 1000
                ))
                self.attachHLSStream(
                    session: session,
                    playlistURL: playlistURL,
                    inputURL: inputURL,
                    startSec: startSec,
                    generation: activeGeneration
                )
            }
        }
    }

    private func attachHLSStream(
        session: ProgressiveHLSSession,
        playlistURL: URL,
        inputURL: URL,
        startSec: Double,
        generation: Int,
        autoplay: Bool = true
    ) {
        fallbackInProgress = false
        fallbackStartedAt = nil
        fallbackResumeTargetSec = nil
        fallbackLastMethod = "hls-stream"
        // Plain absolute timeline — none of the tip/seek-window machinery applies.
        activePreviewFullTargetURL = nil
        activePreviewRefusesExtend = false
        activeSeekWindowStartSec = 0
        tipPackageBoundaryHandlingActive = false
        hlsStreamSegmentedSec = session.progress.segmentedDurationSec
        activePlayableDurationSec = hlsStreamSegmentedSec
        hlsStreamSubtitleCompanions = session.subtitleOutputs.map { output in
            DiscoveredCompanionSubtitle(
                url: output.fileURL,
                language: output.stream.language,
                isForced: (output.stream.title ?? "").localizedCaseInsensitiveContains("forced")
            )
        }
        pendingStartTimeAfterLoad = CMTime(seconds: startSec, preferredTimescale: 600)
        pendingResumePlayingAfterLoad = autoplay
        hlsEdgeHoldSec = nil
        hlsStallTicks = 0
        hlsLastSampleSec = nil
        hlsSeekInFlightSec = nil
        hlsQueuedSeekSec = nil
        hlsSeekGraceUntil = CFAbsoluteTimeGetCurrent() + 5
        hideCompatibilityFailure()
        let asset = AVURLAsset(url: playlistURL)
        attachResolvedVideo(asset: asset, url: playlistURL, generation: generation, recentsURL: inputURL)
        currentMediaURL = inputURL
        playbackSourceURL = inputURL

        hlsStreamProgressTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshHLSStreamProgress()
            }
        }
        // .common: keep ticking while menus/popups track (default mode pauses for seconds).
        RunLoop.main.add(timer, forMode: .common)
        hlsStreamProgressTimer = timer
    }

    private func refreshHLSStreamProgress() {
        guard let session = hlsStreamSession else { return }
        let progress = session.progress
        hlsStreamSegmentedSec = progress.segmentedDurationSec
        activePlayableDurationSec = progress.segmentedDurationSec
        let rawLocal = CMTimeGetSeconds(player.currentTime())
        let localSec = rawLocal.isFinite ? max(0, rawLocal) : 0
        let now = CFAbsoluteTimeGetCurrent()
        let itemReady = player.currentItem?.status == .readyToPlay

        // 1) Parked at the download edge: continue once enough new media is segmented.
        if let hold = hlsEdgeHoldSec {
            if ProgressiveHLSPolicy.canResumeFromEdgeHold(
                holdSec: hold,
                segmentedSec: progress.segmentedDurationSec,
                ended: progress.ended
            ) {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] download edge cleared — resume at %.1fs (segmented %.1fs)",
                    hold,
                    progress.segmentedDurationSec
                ))
                reattachHLSStream(at: hold)
            }
            return
        }

        if itemReady, !isSeekingFromUI {
            // 2) Jump guard: after a stall AVPlayer treats the EVENT playlist as live and can
            //    leap to the live edge on its own. Snap back to where we were.
            if let last = hlsLastSampleSec,
               now > hlsSeekGraceUntil,
               ProgressiveHLSPolicy.isSpontaneousJump(
                   fromSec: last,
                   toSec: localSec,
                   wallElapsedSec: now - hlsLastSampleWall
               ) {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] spontaneous jump %.1fs → %.1fs — snapping back",
                    last,
                    localSec
                ))
                hlsSeekGraceUntil = now + 3
                performCooperativeSeek(to: CMTime(seconds: last, preferredTimescale: 600), precise: true)
                return
            }
            hlsLastSampleSec = localSec
            hlsLastSampleWall = now

            // 2b) ffmpeg died (disk full, crash): its playlist is final. Before playback runs
            //     out, reopen from here so a new session converts the rest of the file.
            if ProgressiveHLSPolicy.shouldRestartConverter(
                converterStopped: session.ffmpegExited,
                ended: progress.ended,
                playbackSec: localSec,
                segmentedSec: progress.segmentedDurationSec
            ), now - hlsConverterRestartAt > 60 {
                hlsConverterRestartAt = now
                if let free = ProgressiveHLSSession.freeCacheBytes(),
                   free < ProgressiveHLSPolicy.minimumFreeBytesForRestart {
                    PlaybackTrace.emit(String(format: "[DEBUG-hls] converter stopped, disk nearly full (%.1f GB free) — holding", Double(free) / 1e9))
                    player.pause()
                    updatePlayPauseButtonIcon()
                    showCompatibilityFailure(PlaybackUserNotice(
                        kind: .stillDownloading,
                        message: "Your disk is almost full, so playback can't continue. Free some space and press play."
                    ))
                    return
                }
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] converter stopped at %.1fs — restarting stream at %.1fs",
                    progress.segmentedDurationSec, localSec
                ))
                loadVideo(url: session.sourceURL, replaceCurrent: true, startAt: CMTime(seconds: localSec, preferredTimescale: 600))
                return
            }

            // 3) About to run out of what the item can see: reload onto newer media if it
            //    exists, otherwise hold cleanly at the download edge (pause on a frame).
            let wantsPlayback = player.rate > 0.01
                || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            let edge = ProgressiveHLSPolicy.edgeAction(
                playbackSec: localSec,
                segmentedSec: progress.segmentedDurationSec,
                servedEndSec: session.servedEndlistAtSec,
                ended: progress.ended,
                feederWaiting: session.waitingForDownload
            )
            if wantsPlayback, edge == .reload {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] more downloaded (segmented %.1fs) — continuing at %.1fs",
                    progress.segmentedDurationSec,
                    localSec
                ))
                reattachHLSStream(at: localSec)
                return
            }
            if wantsPlayback, edge == .hold {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] hold at download edge t=%.1fs segmented=%.1fs",
                    localSec,
                    progress.segmentedDurationSec
                ))
                hlsEdgeHoldSec = localSec
                player.pause()
                updatePlayPauseButtonIcon()
                showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: session.sourceURL))
                compatibilityBannerShowsStillDownloading = true
                return
            }

            // 4) Self-heal: stalled with media available ahead (AVPlayer ended a stale live
            //    stream early) → reload the item at the current time.
            let stalled = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                && (player.currentItem?.isPlaybackBufferEmpty ?? false)
            hlsStallTicks = stalled ? hlsStallTicks + 1 : 0
            if hlsStallTicks >= 2,
               progress.segmentedDurationSec - localSec >= ProgressiveHLSPolicy.resumeCushionSec {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] stalled with %.1fs ahead — reloading stream at %.1fs",
                    progress.segmentedDurationSec - localSec,
                    localSec
                ))
                reattachHLSStream(at: localSec)
                return
            }
        }

        let atEdge = ProgressiveHLSPolicy.isWaitingAtDownloadEdge(
            playbackSec: localSec,
            segmentedSec: progress.segmentedDurationSec,
            ended: progress.ended,
            feederWaiting: session.waitingForDownload
        )
        if atEdge {
            showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: session.sourceURL))
        } else if compatibilityBannerShowsStillDownloading {
            hideCompatibilityFailure()
        }
        compatibilityBannerShowsStillDownloading = atEdge
    }

    /// Fresh item on the same growing playlist (AVPlayer won't resume a live stream it ended).
    private func reattachHLSStream(at sec: Double, autoplay: Bool = true) {
        guard let session = hlsStreamSession,
              let playlistURL = session.playlistURL,
              let source = playbackSourceURL ?? currentMediaURL else { return }
        // Drop any seek still pending on the old item so the seek bar is never left locked.
        seekGeneration += 1
        isSeekingFromUI = false
        attachHLSStream(
            session: session,
            playlistURL: playlistURL,
            inputURL: source,
            startSec: sec,
            generation: videoLoadGeneration,
            autoplay: autoplay
        )
    }

    /// Seek inside the stream; past the segmented edge lands just before it.
    private func performHLSStreamSeek(to targetSec: Double, precise: Bool) {
        PlaybackTrace.emit(String(
            format: "[DEBUG-hls] seek → %.1fs (segmented %.1fs)",
            targetSec,
            hlsStreamSegmentedSec
        ))
        hlsSeekGraceUntil = CFAbsoluteTimeGetCurrent() + 3
        hlsLastSampleSec = nil
        if let servedEnd = hlsStreamSession?.servedEndlistAtSec,
           targetSec > servedEnd - 1,
           hlsStreamSegmentedSec > servedEnd + 1,
           hlsEdgeHoldSec == nil {
            // The item thinks the media ends at `servedEnd`; newer media needs a fresh item.
            let target = ProgressiveHLSPolicy.clampedSeekSec(
                targetSec: targetSec,
                segmentedSec: hlsStreamSegmentedSec,
                ended: hlsStreamSession?.progress.ended ?? false
            )
            let wasPlaying = player.rate > 0.01 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            reattachHLSStream(at: target, autoplay: wasPlaying)
            return
        }
        if hlsEdgeHoldSec != nil {
            // Seeking back from the edge hold: leave the hold, play from the new spot.
            hlsEdgeHoldSec = nil
            let target = ProgressiveHLSPolicy.clampedSeekSec(
                targetSec: targetSec,
                segmentedSec: hlsStreamSegmentedSec,
                ended: hlsStreamSession?.progress.ended ?? false
            )
            reattachHLSStream(at: target)
            return
        }
        let target = ProgressiveHLSPolicy.clampedSeekSec(
            targetSec: targetSec,
            segmentedSec: hlsStreamSegmentedSec,
            ended: hlsStreamSession?.progress.ended ?? false
        )
        if target + 0.5 < targetSec {
            PlaybackTrace.emit(String(
                format: "[DEBUG-hls] seek %.1fs past download edge → %.1fs",
                targetSec,
                target
            ))
            if let source = hlsStreamSession?.sourceURL {
                showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: source))
            }
        }
        if hlsSeekInFlightSec != nil {
            hlsQueuedSeekSec = target
            return
        }
        hlsSeekInFlightSec = target
        // AVPlayer gives up a live stream that stopped growing (download stall, long pause);
        // seeks on that item never complete. Reload the stream at the target instead.
        let wasPlaying = player.rate > 0.01 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let watchdogGeneration = seekGeneration + 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.hlsStreamActive,
                  self.seekGeneration == watchdogGeneration,
                  self.hlsSeekInFlightSec == target else { return }
            let destination = self.hlsQueuedSeekSec ?? target
            PlaybackTrace.emit(String(
                format: "[DEBUG-hls] seek to %.1fs stuck — reloading stream at %.1fs",
                target,
                destination
            ))
            self.reattachHLSStream(at: destination, autoplay: wasPlaying)
        }
        performCooperativeSeek(to: CMTime(seconds: target, preferredTimescale: 600), precise: precise) { [weak self] _ in
            guard let self else { return }
            self.hlsSeekInFlightSec = nil
            self.hlsSeekGraceUntil = CFAbsoluteTimeGetCurrent() + 2
            self.hlsLastSampleSec = nil
            if let queued = self.hlsQueuedSeekSec, self.hlsStreamActive {
                self.hlsQueuedSeekSec = nil
                self.performHLSStreamSeek(to: queued, precise: precise)
            }
        }
    }

    @MainActor
    private func applyRemuxStart(
        _ remuxStart: FFmpegVideoFallback.RemuxStart,
        inputURL: URL,
        activeGeneration: Int,
        resumeTime: CMTime,
        rawResumeTargetSec: Double,
        plannedRoute: Bool
    ) {
        switch remuxStart {
        case .cacheHit(let cachedURL):
            PlaybackTrace.emit("[DEBUG-fallback] cache hit path=\(cachedURL.path)")
            fallbackInProgress = true
            updateSeekBarPreparingState()
            if rawResumeTargetSec.isFinite && rawResumeTargetSec >= 0 {
                pendingStartTimeAfterLoad = resumeTime
            }
            resolveAndAttach(playableURL: cachedURL, sourceURL: inputURL, generation: activeGeneration)
        case .failed:
            showCompatibilityFailure(PlaybackErrorFormatter.remuxFailedNotice(for: inputURL))
        case .progressivePreview(let previewOutput, let fullTarget):
            startProgressivePreviewPlayback(
                previewURL: previewOutput,
                fullTargetURL: fullTarget,
                inputURL: inputURL,
                activeGeneration: activeGeneration,
                resumeTime: resumeTime,
                rawResumeTargetSec: rawResumeTargetSec,
                plannedRoute: plannedRoute
            )
        }
    }

    private func startProgressivePreviewPlayback(
        previewURL: URL,
        fullTargetURL: URL,
        inputURL: URL,
        activeGeneration: Int,
        resumeTime: CMTime,
        rawResumeTargetSec: Double,
        plannedRoute: Bool
    ) {
        fallbackInProgress = true
        fallbackSessionToken += 1
        let sessionToken = fallbackSessionToken
        fallbackStartedAt = CFAbsoluteTimeGetCurrent()
        fallbackResumeTargetSec = rawResumeTargetSec.isFinite ? max(0, rawResumeTargetSec) : nil
        fallbackLastMethod = "remux-preview"
        updatePlayPauseButtonIcon()
        updateSeekBarPreparingState()

        PlaybackTrace.emit("[DEBUG-fallback] preview poll preview=\(previewURL.path) full=\(fullTargetURL.path)")

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            // Don't block preview attach on a slow incomplete-MKV duration probe.
            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let sourceDuration = FFmpegVideoFallback.probeSourceDurationSec(for: inputURL)
                await MainActor.run {
                    guard sessionToken == self.fallbackSessionToken else { return }
                    self.activePreviewSourceDurationSec = sourceDuration
                    self.updateSeekBarPreparingState()
                    self.updateTimelineUI()
                }
            }

            let pollIntervalNs: UInt64 = 100_000_000
            let maxWaitNs: UInt64 = 120 * 1_000_000_000
            var waited: UInt64 = 0

            func attachChunkedPreviewIfPossible(waitedMs: Double) async -> Bool {
                let incompleteSource = IncompleteMediaProbe.looksLikeIncompleteDownload(at: inputURL)
                // Incomplete + still-writing fMP4 fights AVPlayer for disk (choppy picture).
                // Short AAC caps finish in ~1s — wait for a finished dense package.
                if incompleteSource, FFmpegVideoFallback.isRemuxing(outputURL: previewURL) {
                    return false
                }

                // Incomplete tip packages must pass markOutputReady (A/V when source has audio).
                // Byte-only preview readiness is for growing fMP4 on complete sources.
                let readable: Bool
                if incompleteSource {
                    readable = FFmpegVideoFallback.isOutputReadyForPlayback(at: previewURL)
                } else {
                    readable = await FFmpegVideoFallback.isPreviewReadableEnoughForPlayback(url: previewURL)
                        || FFmpegVideoFallback.isOutputReadyForPlayback(at: previewURL)
                }
                guard readable else { return false }

                // Finished sparse remuxes of incomplete torrents advance the clock with a frozen
                // frame — refuse attach and wipe so a capped remux can replace them.
                if incompleteSource,
                   FFmpegVideoFallback.remuxLooksTooSparseForPlayback(at: previewURL) {
                    PlaybackTrace.emit(
                        "[DEBUG-fallback] discard sparse progressive preview (would freeze) path=\(previewURL.lastPathComponent)"
                    )
                    try? FileManager.default.removeItem(at: previewURL)
                    return false
                }

                // Probe once off the main thread; skip the 3s extent monitor for incomplete
                // capped packages so ffmpeg -i doesn't fight AVPlayer for the same file.
                let previewPlayableSec = FFmpegVideoFallback.remuxOutputDurationSec(at: previewURL) ?? 0
                let oversizedNoFullTwin = FFmpegVideoFallback.sourceTooLargeForRetainedRemux(inputURL)

                // Probe the saved position's bytes off-main: a deep resume into undownloaded
                // pieces must start the tip instead of a seek window that will be refused.
                var probedResumeMaterialized = true
                if incompleteSource, rawResumeTargetSec.isFinite, rawResumeTargetSec > 2 {
                    let sourceDuration = await MainActor.run { self.activePreviewSourceDurationSec }
                    if let sourceDuration, sourceDuration > 1 {
                        probedResumeMaterialized = IncompleteMediaProbe.timelineFractionLooksMaterialized(
                            at: inputURL,
                            timeFraction: rawResumeTargetSec / sourceDuration
                        )
                        if !probedResumeMaterialized {
                            PlaybackTrace.emit(String(
                                format: "[DEBUG-fallback] resume %.1fs not downloaded yet — starting from tip",
                                rawResumeTargetSec
                            ))
                        }
                    }
                }

                let resumeLooksMaterialized = probedResumeMaterialized

                await MainActor.run {
                    guard sessionToken == self.fallbackSessionToken else { return }
                    self.fallbackInProgress = false
                    self.updateSeekBarPreparingState()
                    self.fallbackLastMethod = "remux-preview"
                    self.fallbackConvertedOutputPaths.insert(previewURL.path)
                    // Keep the still-downloading tip visible; don't clear it on preview start.
                    if !incompleteSource {
                        self.hideCompatibilityFailure()
                    }
                    let tipOnlySession = incompleteSource || oversizedNoFullTwin
                    let resumePlan = IncompletePlaybackUpgrade.tipOnlyResumePlan(
                        tipOnlySession: tipOnlySession,
                        sourceIncomplete: incompleteSource,
                        resumeSec: rawResumeTargetSec,
                        tipPlayableSec: previewPlayableSec,
                        resumeLooksMaterialized: resumeLooksMaterialized
                    )
                    let sourceDuration = self.activePreviewSourceDurationSec
                    PlaybackTrace.emit(String(
                        format: "[DEBUG-fallback] chunked preview start waitedMs=%.0f sourceDur=%.1fs playable=%.1fs",
                        waitedMs,
                        sourceDuration ?? 0,
                        previewPlayableSec
                    ))
                    self.activePreviewFullTargetURL = fullTargetURL
                    self.activePlayableDurationSec = previewPlayableSec
                    self.activeSeekWindowStartSec = 0
                    self.tipPackageBoundaryHandlingActive = false
                    // Tip-only packages (incomplete torrent OR oversized — no retained full twin)
                    // refuse progressive extend; mid-bar scrub uses seek windows instead.
                    self.activePreviewRefusesExtend = tipOnlySession
                    if !incompleteSource, !oversizedNoFullTwin {
                        _ = FFmpegVideoFallback.ensureBackgroundFullRemux(
                            inputURL: inputURL,
                            outputURL: fullTargetURL
                        )
                    } else if oversizedNoFullTwin {
                        PlaybackTrace.emit(
                            "[DEBUG-fallback] tip-only session (oversized) — seek windows for deep scrub path=\(inputURL.lastPathComponent)"
                        )
                    }

                    let openSeekWindowAbsolute: Double?
                    switch resumePlan {
                    case .attachTip(let startSec):
                        self.fallbackResumeTargetSec = nil
                        if startSec > 0.05 {
                            self.pendingStartTimeAfterLoad = CMTime(seconds: startSec, preferredTimescale: 600)
                            if rawResumeTargetSec.isFinite, rawResumeTargetSec > startSec + 1 {
                                PlaybackTrace.emit(String(
                                    format: "[DEBUG-fallback] clamp tip-only resume %.1fs → %.1fs (inside tip)",
                                    rawResumeTargetSec,
                                    startSec
                                ))
                            }
                        } else if rawResumeTargetSec.isFinite, rawResumeTargetSec >= 0, rawResumeTargetSec <= 2 {
                            self.pendingStartTimeAfterLoad = resumeTime
                        } else {
                            self.pendingStartTimeAfterLoad = .zero
                        }
                        openSeekWindowAbsolute = nil
                    case .deferUntilFullRemux(let resumeSec):
                        PlaybackTrace.emit(String(
                            format: "[DEBUG-fallback] deferring resume %.1fs until full remux",
                            resumeSec
                        ))
                        self.fallbackResumeTargetSec = resumeSec
                        self.pendingStartTimeAfterLoad = .zero
                        openSeekWindowAbsolute = nil
                    case .openSeekWindow(let absoluteSec):
                        PlaybackTrace.emit(String(
                            format: "[DEBUG-fallback] tip-only deep resume → seek window t=%.1fs",
                            absoluteSec
                        ))
                        self.fallbackResumeTargetSec = nil
                        self.pendingStartTimeAfterLoad = .zero
                        self.pendingResumePlayingAfterLoad = true
                        openSeekWindowAbsolute = absoluteSec
                    }

                    if let absoluteSec = openSeekWindowAbsolute {
                        // Skip tip attach — seek window remux lands at the saved position.
                        self.deepResumeFallbackTip = (previewURL, inputURL, activeGeneration)
                        // Resume just past the download edge waits for bytes like playback does.
                        self.performIncompleteSeekWindow(to: absoluteSec, continuingPlayback: true)
                    } else {
                        self.resolveAndAttach(
                            playableURL: previewURL,
                            sourceURL: inputURL,
                            generation: activeGeneration
                        )
                    }
                    if incompleteSource {
                        self.startIncompleteDownloadCompletionWatch(
                            previewURL: previewURL,
                            fullTargetURL: fullTargetURL,
                            sourceURL: inputURL,
                            generation: activeGeneration,
                            sessionToken: sessionToken
                        )
                    } else if !oversizedNoFullTwin {
                        self.startProgressiveExtentMonitor(
                            previewURL: previewURL,
                            sessionToken: sessionToken
                        )
                        self.scheduleUpgradeToFullRemux(
                            previewURL: previewURL,
                            fullTargetURL: fullTargetURL,
                            sourceURL: inputURL,
                            generation: activeGeneration,
                            sessionToken: sessionToken
                        )
                    } else {
                        // Oversized tip package: no full-twin upgrade / extent grow.
                        self.startProgressiveExtentMonitor(
                            previewURL: previewURL,
                            sessionToken: sessionToken
                        )
                    }
                }
                return true
            }

            while waited < maxWaitNs {
                if Task.isCancelled { return }

                let stillValid = await MainActor.run {
                    sessionToken == self.fallbackSessionToken
                        && activeGeneration == self.videoLoadGeneration
                }
                guard stillValid else { return }

                if FFmpegVideoFallback.isFullRemuxReady(at: fullTargetURL),
                   !FFmpegVideoFallback.sourceTooLargeForRetainedRemux(inputURL) {
                    await MainActor.run {
                        guard sessionToken == self.fallbackSessionToken else { return }
                        self.fallbackInProgress = false
                        self.updateSeekBarPreparingState()
                        self.fallbackLastMethod = "remux"
                        self.hideCompatibilityFailure()
                        self.clearPreviewPlaybackState()
                        if rawResumeTargetSec.isFinite && rawResumeTargetSec >= 0 {
                            self.pendingStartTimeAfterLoad = resumeTime
                        }
                        PlaybackTrace.emit("[DEBUG-fallback] full remux ready — attaching")
                        self.fallbackConvertedOutputPaths.insert(fullTargetURL.path)
                        self.resolveAndAttach(
                            playableURL: fullTargetURL,
                            sourceURL: inputURL,
                            generation: activeGeneration
                        )
                    }
                    return
                }

                let waitedMs = Double(waited) / 1_000_000
                if await attachChunkedPreviewIfPossible(waitedMs: waitedMs) {
                    return
                }

                let previewRunning = FFmpegVideoFallback.isRemuxing(outputURL: previewURL)
                let fullRunning = FFmpegVideoFallback.isBackgroundFullRemuxing(outputURL: fullTargetURL)
                if !previewRunning && !fullRunning && waited > 2_000_000_000 {
                    // Remux ended — one last attach attempt before falling back.
                    if await attachChunkedPreviewIfPossible(waitedMs: waitedMs) {
                        return
                    }
                    break
                }

                try? await Task.sleep(nanoseconds: pollIntervalNs)
                waited += pollIntervalNs
            }

            // Still-downloading sources must not enter blocking full-remux retries (always sparse).
            if IncompleteMediaProbe.looksLikeIncompleteDownload(at: inputURL) {
                let waitedMs = Double(waited) / 1_000_000
                if await attachChunkedPreviewIfPossible(waitedMs: waitedMs) {
                    return
                }
                await MainActor.run {
                    guard sessionToken == self.fallbackSessionToken else { return }
                    self.fallbackInProgress = false
                    self.fallbackStartedAt = nil
                    self.fallbackResumeTargetSec = nil
                    self.fallbackLastMethod = nil
                    // Progressive remux can refuse a hollow middle; mpv often still plays the
                    // contiguous head directly until it hits undownloaded pieces.
                    if MpvPlaybackController.isAvailable(), MpvPresentCapability.canPresentPicture {
                        PlaybackTrace.emit(
                            "[DEBUG-fallback] progressive unavailable while downloading — DirectMpv head play path=\(inputURL.lastPathComponent)"
                        )
                        self.showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: inputURL))
                        self.startDirectMpvPlayback(sourceURL: inputURL, generation: activeGeneration)
                        return
                    }
                    self.leavePlaybackPrepareUI()
                    self.showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: inputURL))
                    PlaybackTrace.emit("[DEBUG-fallback] progressive preview unavailable while downloading")
                }
                return
            }

            let result = FFmpegVideoFallback.convertToPlayable(inputURL: inputURL)
            await MainActor.run {
                guard sessionToken == self.fallbackSessionToken else { return }
                self.fallbackInProgress = false
                guard let result else {
                    self.leavePlaybackPrepareUI()
                    // Planned remux (MKV etc.) used to swallow this, so a bad open looked
                    // like "buffering then nothing" with no banner.
                    self.showCompatibilityFailure(PlaybackErrorFormatter.remuxFailedNotice(for: inputURL))
                    self.fallbackStartedAt = nil
                    self.fallbackResumeTargetSec = nil
                    self.fallbackLastMethod = nil
                    return
                }
                self.fallbackLastMethod = result.method
                self.fallbackConvertedOutputPaths.insert(result.outputURL.path)
                self.hideCompatibilityFailure()
                self.clearPreviewPlaybackState()
                if rawResumeTargetSec.isFinite && rawResumeTargetSec >= 0 {
                    self.pendingStartTimeAfterLoad = resumeTime
                }
                self.resolveAndAttach(
                    playableURL: result.outputURL,
                    sourceURL: inputURL,
                    generation: activeGeneration
                )
            }
        }
    }

    private func clearPreviewPlaybackState(preserveSourceDuration: Bool = false) {
        stopTipPackageStallMonitor()
        activePreviewFullTargetURL = nil
        if !preserveSourceDuration {
            activePreviewSourceDurationSec = nil
        }
        activePlayableDurationSec = 0
        activeSeekWindowStartSec = 0
        activePreviewRefusesExtend = false
        tipPackageBoundaryHandlingActive = false
        tipPackagePrefetchTargetSec = nil
        progressiveExtendInProgress = false
        progressiveExtentMonitorToken += 1
        incompleteDownloadWatchToken += 1
        progressiveSeekToken += 1
        downloadEdgeWaitToken += 1
        incompleteSeekWindowInFlightTargetSec = nil
        incompleteSeekWindowPendingTargetSec = nil
        updateSeekBarPreparingState()
    }

    private var isPreviewPlaybackActive: Bool {
        activePreviewFullTargetURL != nil
    }

    /// Re-open the growing fragmented MP4 when AVPlayer hits a ~36s fMP4 chunk boundary.
    private func extendProgressivePlaybackIfNeeded(force: Bool = false) -> Bool {
        // Incomplete downloads play a finished short package. AVPlayer still reports a
        // short fMP4 duration (~30s), and re-attaching here tears the window down mid-playback.
        guard !activePreviewRefusesExtend else { return false }
        guard isPreviewPlaybackActive,
              !progressiveExtendInProgress,
              let previewURL = observedItemPlayableURL,
              let sourceURL = playbackSourceURL ?? currentMediaURL,
              let sourceDuration = activePreviewSourceDurationSec,
              sourceDuration > 60 else { return false }

        let itemDuration = CMTimeGetSeconds(player.currentItem?.duration ?? .invalid)
        guard itemDuration.isFinite, itemDuration > 0 else { return false }

        let currentSec = CMTimeGetSeconds(player.currentTime())
        guard currentSec.isFinite, currentSec >= 0 else { return false }

        guard sourceDuration > itemDuration + 10 else { return false }

        let nearChunkEnd = force || currentSec >= itemDuration - 1.0
        guard nearChunkEnd else { return false }
        guard currentSec < sourceDuration - 5 else { return false }

        if !force, CFAbsoluteTimeGetCurrent() - lastProgressiveExtendWallTime < 1.0 { return false }

        let previewStillRemuxing = FFmpegVideoFallback.isRemuxing(outputURL: previewURL)
        let fullStillRemuxing = activePreviewFullTargetURL.map {
            FFmpegVideoFallback.isBackgroundFullRemuxing(outputURL: $0)
        } ?? false
        let playableGrew = activePlayableDurationSec > itemDuration + 2
        guard previewStillRemuxing || fullStillRemuxing || playableGrew || force else { return false }

        progressiveExtendInProgress = true
        lastProgressiveExtendWallTime = CFAbsoluteTimeGetCurrent()
        pendingStartTimeAfterLoad = player.currentTime()
        pendingResumePlayingAfterLoad = player.rate > 0
        print(String(
            format: "[DEBUG-fallback] extend chunk at %.1fs itemDur=%.1fs playable=%.1fs source=%.1fs",
            currentSec, itemDuration, activePlayableDurationSec, sourceDuration
        ))
        resolveAndAttach(
            playableURL: previewURL,
            sourceURL: sourceURL,
            generation: videoLoadGeneration
        )
        return true
    }

    private func startProgressiveExtentMonitor(previewURL: URL, sessionToken: Int) {
        progressiveExtentMonitorToken += 1
        let token = progressiveExtentMonitorToken
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let stillActive = await MainActor.run {
                    token == self.progressiveExtentMonitorToken
                        && sessionToken == self.fallbackSessionToken
                        && self.isPreviewPlaybackActive
                }
                guard stillActive else { return }

                let probed = FFmpegVideoFallback.remuxOutputDurationSec(at: previewURL) ?? 0
                if probed > 0 {
                    await MainActor.run {
                        guard token == self.progressiveExtentMonitorToken else { return }
                        if probed > self.activePlayableDurationSec {
                            self.activePlayableDurationSec = probed
                            self.updateSeekBarPreparingState()
                        }
                    }
                }

                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// Poll until a still-downloading source materializes, then kick the same preview→full
    /// remux upgrade path complete files use from attach time.
    private func startIncompleteDownloadCompletionWatch(
        previewURL: URL,
        fullTargetURL: URL,
        sourceURL: URL,
        generation: Int,
        sessionToken: Int
    ) {
        incompleteDownloadWatchToken += 1
        let token = incompleteDownloadWatchToken
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            // Sparse/hollow probes seek the torrent file — keep them off MainActor so tip
            // picture isn't starved every tick while the download writer is busy.
            let pollIntervalNs: UInt64 = 2_500_000_000
            while !Task.isCancelled {
                let stillWatching = await MainActor.run { () -> Bool in
                    guard token == self.incompleteDownloadWatchToken,
                          sessionToken == self.fallbackSessionToken,
                          generation == self.videoLoadGeneration else {
                        return false
                    }
                    return self.activePreviewRefusesExtend && self.isPreviewPlaybackActive
                }
                guard stillWatching else { return }

                let incomplete = IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL)
                let shouldUpgrade = IncompletePlaybackUpgrade.shouldStartFullRemux(
                    refusesExtend: true,
                    previewPlaybackActive: true,
                    sourceIncomplete: incomplete
                )
                if shouldUpgrade {
                    await MainActor.run {
                        guard token == self.incompleteDownloadWatchToken else { return }
                        guard sessionToken == self.fallbackSessionToken else { return }
                        guard generation == self.videoLoadGeneration else { return }
                        guard self.activePreviewRefusesExtend, self.isPreviewPlaybackActive else { return }
                        self.beginFullRemuxUpgradeAfterDownloadComplete(
                            previewURL: previewURL,
                            fullTargetURL: fullTargetURL,
                            sourceURL: sourceURL,
                            generation: generation,
                            sessionToken: sessionToken
                        )
                    }
                    return
                }

                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }
        }
    }

    /// Source finished downloading while the tip package is playing — start full remux and swap.
    private func beginFullRemuxUpgradeAfterDownloadComplete(
        previewURL: URL,
        fullTargetURL: URL,
        sourceURL: URL,
        generation: Int,
        sessionToken: Int
    ) {
        guard activePreviewRefusesExtend, isPreviewPlaybackActive else { return }
        if FFmpegVideoFallback.sourceTooLargeForRetainedRemux(sourceURL) {
            PlaybackTrace.emit(
                "[DEBUG-fallback] download complete but oversized — keep tip + seek windows path=\(sourceURL.lastPathComponent)"
            )
            hideCompatibilityFailure()
            return
        }
        // Keep refusesExtend until the full package attaches so tip EOS soft-lands instead of
        // treating the short tip as the end of the movie while remux is still running.
        hideCompatibilityFailure()
        if isMutedForSwitch {
            restoreAudioAfterSwitchSmoothly()
        }
        PlaybackTrace.emit(
            "[DEBUG-fallback] download complete — scheduling full remux upgrade path=\(sourceURL.lastPathComponent)"
        )
        // Do not probe the playing tip with ffmpeg -i (extent monitor) — that fights AVPlayer
        // for the same file and makes picture lag while audio stays fine.
        scheduleGentleBackgroundFullRemux(
            fullTargetURL: fullTargetURL,
            sourceURL: sourceURL,
            generation: generation,
            sessionToken: sessionToken
        )
        scheduleUpgradeToFullRemux(
            previewURL: previewURL,
            fullTargetURL: fullTargetURL,
            sourceURL: sourceURL,
            generation: generation,
            sessionToken: sessionToken
        )
    }

    /// Start the heavy remux only when tip buffer is healthy (or tip is nearly over).
    private func scheduleGentleBackgroundFullRemux(
        fullTargetURL: URL,
        sourceURL: URL,
        generation: Int,
        sessionToken: Int
    ) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let pollIntervalNs: UInt64 = 500_000_000
            while !Task.isCancelled {
                let decision = await MainActor.run { () -> (launch: Bool, stop: Bool) in
                    guard sessionToken == self.fallbackSessionToken,
                          generation == self.videoLoadGeneration else {
                        return (false, true)
                    }
                    guard self.isPreviewPlaybackActive else { return (false, true) }
                    if FFmpegVideoFallback.isBackgroundFullRemuxing(outputURL: fullTargetURL)
                        || FFmpegVideoFallback.isFullRemuxReady(at: fullTargetURL) {
                        return (false, true)
                    }

                    let item = self.player.currentItem
                    let current = CMTimeGetSeconds(self.player.currentTime())
                    let itemDuration = CMTimeGetSeconds(item?.duration ?? .invalid)
                    let remaining: Double? = {
                        guard current.isFinite, itemDuration.isFinite, itemDuration > 0 else { return nil }
                        return max(0, itemDuration - current)
                    }()
                    let bufferUnhealthy = item.map {
                        let health = PlaybackBufferHealth.classify(
                            keepUp: $0.isPlaybackLikelyToKeepUp,
                            empty: $0.isPlaybackBufferEmpty,
                            full: $0.isPlaybackBufferFull
                        )
                        return health == .starving || health == .buffering
                    } ?? false

                    let launch = IncompletePlaybackUpgrade.shouldLaunchBackgroundRemuxNow(
                        tipRemainingSec: remaining,
                        bufferUnhealthy: bufferUnhealthy
                    )
                    return (launch, false)
                }
                if decision.stop { return }
                if decision.launch {
                    await MainActor.run {
                        guard sessionToken == self.fallbackSessionToken else { return }
                        guard generation == self.videoLoadGeneration else { return }
                        PlaybackTrace.emit(
                            "[DEBUG-fallback] gentle full remux launch path=\(sourceURL.lastPathComponent)"
                        )
                        _ = FFmpegVideoFallback.ensureBackgroundFullRemux(
                            inputURL: sourceURL,
                            outputURL: fullTargetURL
                        )
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }
        }
    }

    private func scheduleUpgradeToFullRemux(
        previewURL: URL,
        fullTargetURL: URL,
        sourceURL: URL,
        generation: Int,
        sessionToken: Int
    ) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let pollIntervalNs: UInt64 = 1_000_000_000
            while !Task.isCancelled {
                let stillValid = await MainActor.run {
                    sessionToken == self.fallbackSessionToken && generation == self.videoLoadGeneration
                }
                guard stillValid else { return }

                guard FFmpegVideoFallback.isFullRemuxReady(at: fullTargetURL) else {
                    try? await Task.sleep(nanoseconds: pollIntervalNs)
                    continue
                }

                await MainActor.run {
                    guard sessionToken == self.fallbackSessionToken else { return }
                    guard generation == self.videoLoadGeneration else { return }
                    guard self.observedItemPlayableURL?.standardizedFileURL == previewURL.standardizedFileURL else {
                        return
                    }

                    let resume: CMTime
                    if let deferred = self.fallbackResumeTargetSec, deferred > 2 {
                        resume = CMTime(seconds: deferred, preferredTimescale: 600)
                        self.fallbackResumeTargetSec = nil
                    } else {
                        resume = self.player.currentTime()
                    }
                    self.pendingStartTimeAfterLoad = resume
                    self.pendingResumePlayingAfterLoad =
                        self.player.rate > 0 || (self.pendingResumePlayingAfterLoad == true)
                    self.fallbackLastMethod = "remux"
                    self.fallbackConvertedOutputPaths.insert(fullTargetURL.path)
                    self.clearPreviewPlaybackState()
                    print("[DEBUG-fallback] upgrading preview → full remux at \(CMTimeGetSeconds(resume))s")
                    self.resolveAndAttach(
                        playableURL: fullTargetURL,
                        sourceURL: sourceURL,
                        generation: generation
                    )
                    try? FileManager.default.removeItem(at: previewURL)
                    // Remuxed HEVC often needs a display nudge after item swap.
                    self.kickVideoDisplayAfterSeek()
                    if self.isMutedForSwitch {
                        self.restoreAudioAfterSwitchSmoothly()
                    }
                    Task { @MainActor in await self.refreshSubtitleSettings() }
                }
                return
            }
        }
    }

    private func runBlockingRemuxFallback(
        inputURL: URL,
        activeGeneration: Int,
        resumeTime: CMTime,
        rawResumeTargetSec: Double,
        plannedRoute: Bool
    ) {
        fallbackInProgress = true
        fallbackSessionToken += 1
        let sessionToken = fallbackSessionToken
        fallbackStartedAt = CFAbsoluteTimeGetCurrent()
        fallbackResumeTargetSec = rawResumeTargetSec.isFinite ? max(0, rawResumeTargetSec) : nil
        fallbackLastMethod = "remux-blocking"
        updatePlayPauseButtonIcon()
        updateSeekBarPreparingState()

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let result = FFmpegVideoFallback.convertToPlayable(inputURL: inputURL)
            await MainActor.run {
                guard sessionToken == self.fallbackSessionToken else { return }
                guard activeGeneration == self.videoLoadGeneration else { return }
                self.fallbackInProgress = false
                guard let result else {
                    self.leavePlaybackPrepareUI()
                    // Planned remux (MKV etc.) used to swallow this, so a still-downloading
                    // torrent looked like "buffering then nothing" with no banner.
                    self.showCompatibilityFailure(PlaybackErrorFormatter.remuxFailedNotice(for: inputURL))
                    self.fallbackStartedAt = nil
                    self.fallbackResumeTargetSec = nil
                    self.fallbackLastMethod = nil
                    return
                }
                self.fallbackLastMethod = result.method
                self.fallbackConvertedOutputPaths.insert(result.outputURL.path)
                self.hideCompatibilityFailure()
                if rawResumeTargetSec.isFinite && rawResumeTargetSec >= 0 {
                    self.pendingStartTimeAfterLoad = resumeTime
                }
                print("[DEBUG-fallback] blocking remux finished method=\(result.method) elapsedMs=\(result.elapsedMs)")
                self.resolveAndAttach(
                    playableURL: result.outputURL,
                    sourceURL: inputURL,
                    generation: activeGeneration
                )
            }
        }
    }

    private func showUnsupportedFileMessage(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unsupported File"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func configureImageControls() {
        let icon = MusicStylePlaybackBar.controlIconPointSize
        styleIconButton(imageQueuePreviousButton, symbol: "backward.end.fill", label: "Previous in queue", pointSize: icon)
        styleIconButton(imageZoomOutButton, symbol: "minus.magnifyingglass", label: "Zoom out", pointSize: icon)
        styleIconButton(imageActualSizeButton, symbol: "1.magnifyingglass", label: "Actual size", pointSize: icon)
        styleIconButton(imageZoomInButton, symbol: "plus.magnifyingglass", label: "Zoom in", pointSize: icon)
        styleIconButton(imageFitButton, symbol: "arrow.up.left.and.arrow.down.right", label: "Fit", pointSize: icon)
        styleIconButton(imageCropButton, symbol: "crop", label: "Crop", pointSize: icon)
        styleIconButton(imageRotateLeftButton, symbol: "rotate.left", label: "Rotate left", pointSize: icon)
        styleIconButton(imageRotateRightButton, symbol: "rotate.right", label: "Rotate right", pointSize: icon)
        styleIconButton(imageQueueNextButton, symbol: "forward.end.fill", label: "Next in queue", pointSize: icon)
        [
            imageQueuePreviousButton,
            imageZoomOutButton,
            imageActualSizeButton,
            imageZoomInButton,
            imageFitButton,
            imageCropButton,
            imageRotateLeftButton,
            imageRotateRightButton,
            imageQueueNextButton
        ].forEach { pinTransportIconButtonSize($0) }

        imageQueuePreviousButton.target = self
        imageZoomOutButton.target = self
        imageActualSizeButton.target = self
        imageZoomInButton.target = self
        imageFitButton.target = self
        imageCropButton.target = self
        imageRotateLeftButton.target = self
        imageRotateRightButton.target = self
        imageQueueNextButton.target = self
        imageSettingsButton.target = self
        imageLibraryButton.target = self
        imageInfoButton.target = self

        imageQueuePreviousButton.action = #selector(queuePreviousPressed)
        imageZoomOutButton.action = #selector(imageZoomOut)
        imageActualSizeButton.action = #selector(imageActualSize)
        imageZoomInButton.action = #selector(imageZoomIn)
        imageFitButton.action = #selector(imageFit)
        imageCropButton.action = #selector(imageCropPressed)
        imageRotateLeftButton.action = #selector(imageRotateLeft)
        imageRotateRightButton.action = #selector(imageRotateRight)
        imageQueueNextButton.action = #selector(queueNextPressed)
        imageSettingsButton.action = #selector(settingsPressed)
        imageLibraryButton.action = #selector(libraryPressed)
        imageInfoButton.action = #selector(imageInfoPressed)

        imageCropBar.onAspectChange = { [weak self] in
            self?.imageCropAspectChanged()
        }
        imageCropBar.cancelButton.target = self
        imageCropBar.cancelButton.action = #selector(imageCropCancelPressed)
        imageCropBar.applyButton.target = self
        imageCropBar.applyButton.action = #selector(imageCropApplyPressed)
        imageCropBar.rotateLeftButton.target = self
        imageCropBar.rotateLeftButton.action = #selector(imageRotateLeft)
        imageCropBar.rotateRightButton.target = self
        imageCropBar.rotateRightButton.action = #selector(imageRotateRight)
        imageCropBar.flipHorizontalButton.target = self
        imageCropBar.flipHorizontalButton.action = #selector(imageCropFlipHorizontal)
        imageCropBar.flipVerticalButton.target = self
        imageCropBar.flipVerticalButton.action = #selector(imageCropFlipVertical)
        imageCropBar.isHidden = true
        imageCropBar.translatesAutoresizingMaskIntoConstraints = false

        imageQueuePreviousButton.isHidden = true
        imageQueueNextButton.isHidden = true

        imageLeadingAccessoryCluster.orientation = .horizontal
        imageLeadingAccessoryCluster.alignment = .centerY
        imageLeadingAccessoryCluster.spacing = 4
        imageLeadingAccessoryCluster.translatesAutoresizingMaskIntoConstraints = false
        imageLeadingAccessoryCluster.setContentHuggingPriority(.required, for: .horizontal)
        imageLeadingAccessoryCluster.setContentCompressionResistancePriority(.required, for: .horizontal)
        if !imageLeadingAccessoryCluster.arrangedSubviews.contains(imageLibraryButton) {
            imageLeadingAccessoryCluster.addArrangedSubview(imageLibraryButton)
        }
        if !imageLeadingAccessoryCluster.arrangedSubviews.contains(imageInfoButton) {
            imageLeadingAccessoryCluster.addArrangedSubview(imageInfoButton)
        }

        imageTransportCluster.orientation = .horizontal
        imageTransportCluster.alignment = .centerY
        imageTransportCluster.distribution = .fill
        imageTransportCluster.spacing = 2
        imageTransportCluster.translatesAutoresizingMaskIntoConstraints = false
        imageTransportCluster.setContentHuggingPriority(.required, for: .horizontal)
        imageTransportCluster.setContentCompressionResistancePriority(.required, for: .horizontal)
        imageTransportCluster.arrangedSubviews.forEach {
            imageTransportCluster.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        [
            imageQueuePreviousButton,
            imageZoomOutButton,
            imageActualSizeButton,
            imageZoomInButton,
            imageFitButton,
            imageCropButton,
            imageRotateLeftButton,
            imageRotateRightButton,
            imageQueueNextButton
        ].forEach { imageTransportCluster.addArrangedSubview($0) }

        imageAccessoryCluster.orientation = .horizontal
        imageAccessoryCluster.alignment = .centerY
        imageAccessoryCluster.spacing = 0
        imageAccessoryCluster.translatesAutoresizingMaskIntoConstraints = false
        imageAccessoryCluster.setContentHuggingPriority(.required, for: .horizontal)
        imageAccessoryCluster.setContentCompressionResistancePriority(.required, for: .horizontal)
        if !imageAccessoryCluster.arrangedSubviews.contains(imageSettingsButton) {
            imageAccessoryCluster.addArrangedSubview(imageSettingsButton)
        }
    }

    private func setupImageTopRowLayout() {
        guard !imageTopRowLayoutConfigured else { return }
        imageTopRowLayoutConfigured = true

        imageTopRowView.addSubview(imageLeadingAccessoryCluster)
        imageTopRowView.addSubview(imageTransportCluster)
        imageTopRowView.addSubview(imageAccessoryCluster)
        imageTopRowView.addSubview(imageCropBar)

        NSLayoutConstraint.activate([
            imageLeadingAccessoryCluster.leadingAnchor.constraint(
                equalTo: imageTopRowView.leadingAnchor
            ),
            imageLeadingAccessoryCluster.trailingAnchor.constraint(
                equalTo: imageTransportCluster.leadingAnchor,
                constant: -playbackControlClusterSpacing
            ),
            imageLeadingAccessoryCluster.centerYAnchor.constraint(equalTo: imageTopRowView.centerYAnchor),

            imageTransportCluster.centerXAnchor.constraint(equalTo: imageTopRowView.centerXAnchor),
            imageTransportCluster.centerYAnchor.constraint(equalTo: imageTopRowView.centerYAnchor),
            imageTransportCluster.trailingAnchor.constraint(
                lessThanOrEqualTo: imageAccessoryCluster.leadingAnchor,
                constant: -8
            ),

            imageAccessoryCluster.trailingAnchor.constraint(equalTo: imageTopRowView.trailingAnchor),
            imageAccessoryCluster.centerYAnchor.constraint(equalTo: imageTopRowView.centerYAnchor),

            imageCropBar.leadingAnchor.constraint(equalTo: imageTopRowView.leadingAnchor),
            imageCropBar.trailingAnchor.constraint(equalTo: imageTopRowView.trailingAnchor),
            imageCropBar.topAnchor.constraint(equalTo: imageTopRowView.topAnchor),
            imageCropBar.bottomAnchor.constraint(equalTo: imageTopRowView.bottomAnchor)
        ])
    }

    private func configurePlaybackAccessoryClusters() {
        playbackLeadingAccessoryCluster.translatesAutoresizingMaskIntoConstraints = false

        playbackAccessoryCluster.orientation = .horizontal
        playbackAccessoryCluster.alignment = .centerY
        playbackAccessoryCluster.spacing = 0
        playbackAccessoryCluster.translatesAutoresizingMaskIntoConstraints = false
        playbackAccessoryCluster.setContentHuggingPriority(.required, for: .horizontal)
        playbackAccessoryCluster.setContentCompressionResistancePriority(.required, for: .horizontal)

        imageAccessoryCluster.setContentHuggingPriority(.required, for: .horizontal)
        imageAccessoryCluster.setContentCompressionResistancePriority(.required, for: .horizontal)

        moveQueueButtonToPlaybackAccessoryCluster()
    }

    private func moveQueueButtonToPlaybackAccessoryCluster() {
        if queueButton.superview === playbackAccessoryCluster { return }
        queueButton.removeFromSuperview()
        playbackAccessoryCluster.insertArrangedSubview(queueButton, at: 0)
        // Settings stays pinned to the far trailing edge of the top row — not in this cluster.
        settingsButton.removeFromSuperview()
    }

    private func moveQueueButtonToImageAccessoryCluster() {
        if queueButton.superview === imageAccessoryCluster { return }
        queueButton.removeFromSuperview()
        imageAccessoryCluster.insertArrangedSubview(queueButton, at: 0)
        if !imageAccessoryCluster.arrangedSubviews.contains(imageSettingsButton) {
            imageAccessoryCluster.addArrangedSubview(imageSettingsButton)
        }
    }

    private func configureControls() {
        configurePlaybackAccessoryClusters()
        let icon = MusicStylePlaybackBar.controlIconPointSize
        styleIconButton(queuePreviousButton, symbol: "backward.end.fill", label: "Previous in queue", pointSize: icon)
        styleIconButton(speedStepDownButton, symbol: "backward.fill", label: "Slower", pointSize: icon)
        styleIconButton(speedStepUpButton, symbol: "forward.fill", label: "Faster", pointSize: icon)
        styleIconButton(queueNextButton, symbol: "forward.end.fill", label: "Next in queue", pointSize: icon)
        configureTransportSpeedLabel(playbackSpeedSlowLabel, alignment: .left)
        configureTransportSpeedLabel(playbackSpeedFastLabel, alignment: .right)
        configurePlaybackBarAccessoryButton(libraryButton, symbol: "folder", label: "Library")
        configurePlaybackBarAccessoryButton(imageLibraryButton, symbol: "folder", label: "Library")
        configurePlaybackBarAccessoryButton(imageInfoButton, symbol: "info.circle", label: "Info")
        configurePlaybackBarAccessoryButton(queueButton, symbol: "list.bullet", label: "Queue")
        configurePlaybackBarAccessoryButton(settingsButton, symbol: "gearshape", label: "Settings")
        configurePlaybackBarAccessoryButton(imageSettingsButton, symbol: "gearshape", label: "Settings")
        updateImageInfoButtonAppearance()

        playPauseButton.bezelStyle = .accessoryBarAction
        playPauseButton.isBordered = false
        playPauseButton.target = self
        playPauseButton.action = #selector(togglePlayPause)
        playPauseButton.setButtonType(.momentaryPushIn)
        let side = MusicStylePlaybackBar.controlSize
        pinTransportIconButtonSize(playPauseButton, width: side, height: side)
        pinTransportIconButtonSize(queuePreviousButton)
        pinTransportIconButtonSize(speedStepDownButton)
        pinTransportIconButtonSize(speedStepUpButton)
        pinTransportIconButtonSize(queueNextButton)
        updatePlayPauseButtonIcon()

        queuePreviousButton.target = self
        speedStepDownButton.target = self
        speedStepUpButton.target = self
        queueNextButton.target = self
        queueButton.target = self
        settingsButton.target = self
        libraryButton.target = self
        queuePreviousButton.action = #selector(queuePreviousPressed)
        speedStepDownButton.action = #selector(speedStepDownPressed)
        speedStepUpButton.action = #selector(speedStepUpPressed)
        queueNextButton.action = #selector(queueNextPressed)
        queuePreviousButton.isHidden = true
        queueNextButton.isHidden = true
        queueButton.action = #selector(queuePressed)
        settingsButton.action = #selector(settingsPressed)
        libraryButton.action = #selector(libraryPressed)

        seekSlider.target = self
        seekSlider.action = #selector(seekSliderChanged)
        seekSlider.isContinuous = false
        seekSlider.controlSize = .mini
        seekSlider.useFlatBarAppearance(trackHeight: 3)
        seekSlider.flatBarCell?.onTrackingChanged = { [weak self] tracking in
            self?.seekSliderTracking = tracking
            self?.lastSeekSliderInteractionAt = CFAbsoluteTimeGetCurrent()
            self?.noteImmersiveChromePointerActivity()
        }
        // Seek commits on mouse-up (`isContinuous = false`); preview the left time while dragging.
        seekSlider.flatBarCell?.onScrubValueChanged = { [weak self] value in
            guard let self else { return }
            self.currentTimeLabel.stringValue = self.formatTime(value)
        }

        volumeCluster.orientation = .horizontal
        volumeCluster.alignment = .centerY
        volumeCluster.spacing = 6
        volumeCluster.addArrangedSubview(volumeMuteButton)
        volumeCluster.addArrangedSubview(volumeSlider)

        volumeMuteButton.target = self
        volumeMuteButton.action = #selector(volumeMuteButtonPressed)
        styleIconButton(volumeMuteButton, symbol: "speaker.wave.2.fill", label: "Mute", pointSize: icon)
        pinTransportIconButtonSize(volumeMuteButton)

        volumeSlider.target = self
        volumeSlider.action = #selector(volumeSliderChanged)
        volumeSlider.controlSize = .mini
        volumeSlider.useFlatBarAppearance(trackHeight: 3)
        volumeSliderWidthConstraint = volumeSlider.widthAnchor.constraint(equalToConstant: 58)
        volumeSliderWidthConstraint?.isActive = true
        volumeSlider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        volumeSlider.setContentHuggingPriority(.required, for: .horizontal)
        setupPlaybackTopRowLayout()
        player.volume = desiredPlaybackVolume
        player.isMuted = desiredPlaybackVolume < 0.01
        volumeSlider.doubleValue = Double(desiredPlaybackVolume)
        if desiredPlaybackVolume >= 0.05 {
            volumeLevelBeforeUserMute = desiredPlaybackVolume
        }
        updateVolumeMuteButtonIcon()

        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        currentTimeLabel.textColor = .secondaryLabelColor
        // Flush with library icon edge (was .right inside a wide slot → looked over-padded).
        currentTimeLabel.alignment = .left
        totalTimeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        totalTimeLabel.textColor = .secondaryLabelColor
        totalTimeLabel.alignment = .right
        currentTimeLabel.setContentHuggingPriority(.required, for: .horizontal)
        totalTimeLabel.setContentHuggingPriority(.required, for: .horizontal)
        seekSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        configureVideoSettingsControls()
        preferredPlaybackRate = SettingsStore.shared.playbackSpeed
        player.defaultRate = preferredPlaybackRate
        updatePlaybackSpeedTransportLabels()
        applyVideoFitMode(SettingsStore.shared.videoFitMode)
        installPlayToEndObserver()
        updateVideoInfoLabels()
    }

    private func configureSettingsTabViews() {
        [videoTabView, audioTabView, subtitlesTabView].forEach { stack in
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.distribution = .fill
            stack.spacing = settingsStackSpacing
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }

        addPlaybackSettingsSection(to: videoTabView, title: "Decode", symbolName: "cpu", isFirst: true) { card in
            card.addFinalRow(SettingsRowFactory.valueRow(title: "Path", control: playbackSourcePopUp))
        }
        addPlaybackSettingsSection(to: videoTabView, title: "Playback", symbolName: "play.circle") { card in
            card.addRow(makePlaybackSpeedSectionRow())
            card.addFinalRow(SettingsRowFactory.toggleRow(title: "Loop playback", control: loopPlaybackCheckbox))
        }
        addPlaybackSettingsSection(to: videoTabView, title: "Display", symbolName: "rectangle.inset.filled") { card in
            card.addRow(SettingsRowFactory.stackedRow(title: "Scale", control: videoFitModeControl))
            card.addRow(SettingsRowFactory.stackedRow(title: "Aspect", control: windowAspectControl))
            card.addFinalRow(
                SettingsRowFactory.toggleRow(title: "Lock window to video aspect", control: lockAspectCheckbox)
            )
        }

        configureAudioSettingsTab()
        configureSubtitlesSettingsTab()

        imageTabView.arrangedSubviews.forEach {
            imageTabView.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        imageFitTabView.arrangedSubviews.forEach {
            imageFitTabView.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        imageSectionHeaders.removeAll()

        // Outline owns its own vertical rhythm (title → tools → next group → bottom pad).
        imageTabView.spacing = 0

        for (groupIndex, (group, tools)) in ImageDevelopOutline.visibleGroups.enumerated() {
            if groupIndex > 0 {
                let groupGap = ImmersivePanelFillView()
                groupGap.translatesAutoresizingMaskIntoConstraints = false
                groupGap.heightAnchor.constraint(equalToConstant: ImageDevelopOutlineStyle.groupSpacing).isActive = true
                imageTabView.addArrangedSubview(groupGap)
            }

            let groupColumn = ImmersivePanelStackView()
            groupColumn.orientation = .vertical
            groupColumn.alignment = .leading
            groupColumn.spacing = ImageDevelopOutlineStyle.titleToTools
            groupColumn.translatesAutoresizingMaskIntoConstraints = false

            let groupHeader = ImageDevelopGroupHeaderView(title: group.title)
            groupColumn.addArrangedSubview(groupHeader)
            groupHeader.widthAnchor.constraint(equalTo: groupColumn.widthAnchor).isActive = true

            let toolsColumn = ImmersivePanelStackView()
            toolsColumn.orientation = .vertical
            toolsColumn.alignment = .leading
            toolsColumn.spacing = ImageDevelopOutlineStyle.toolRowSpacing
            toolsColumn.translatesAutoresizingMaskIntoConstraints = false
            groupColumn.addArrangedSubview(toolsColumn)
            toolsColumn.widthAnchor.constraint(equalTo: groupColumn.widthAnchor).isActive = true

            for tool in tools {
                if tool.isSubjectSelect {
                    addSubjectSelectSection(
                        to: toolsColumn,
                        symbolName: tool.symbolName,
                        leadingGap: 0
                    )
                } else if let section = tool.adjustSection {
                    addImageAdjustSection(
                        section,
                        to: toolsColumn,
                        symbolName: tool.symbolName,
                        isFirst: true,
                        leadingGap: 0
                    ) { card in
                        self.configureImageAdjustCard(card, for: section)
                    }
                }
                // Coming soon tools stay in the catalog but are not shown until ready.
            }

            imageTabView.addArrangedSubview(groupColumn)
            groupColumn.widthAnchor.constraint(equalTo: imageTabView.widthAnchor).isActive = true
        }

        let outlineBottomPad = NSView()
        outlineBottomPad.translatesAutoresizingMaskIntoConstraints = false
        outlineBottomPad.heightAnchor.constraint(equalToConstant: ImageDevelopOutlineStyle.bottomPadding).isActive = true
        imageTabView.addArrangedSubview(outlineBottomPad)
        outlineBottomPad.widthAnchor.constraint(equalTo: imageTabView.widthAnchor).isActive = true

        addSettingsSection(
            to: imageFitTabView,
            title: "Looks",
            symbolName: "sparkles",
            isFirst: true
        ) { card in
            card.addFinalRow(SettingsRowFactory.fullWidthRow(makeImagePresetGrid(
                presets: [.original, .vivid, .soft, .warm, .cool]
            )))
        }

        addSettingsSection(
            to: imageFitTabView,
            title: "Mood",
            symbolName: "paintbrush.pointed"
        ) { card in
            card.addFinalRow(SettingsRowFactory.fullWidthRow(makeImagePresetGrid(
                presets: [.contrast, .dramatic, .fade, .mono, .highKey, .superContrast]
            )))
        }

        addSettingsSection(
            to: imageFitTabView,
            title: "Film",
            symbolName: "film"
        ) { card in
            card.addFinalRow(SettingsRowFactory.fullWidthRow(makeImagePresetGrid(
                presets: [.portra, .fuji, .noir]
            )))
        }

        imageSavedPresetsHost.orientation = .vertical
        imageSavedPresetsHost.alignment = .leading
        imageSavedPresetsHost.spacing = settingsStackSpacing
        imageSavedPresetsHost.translatesAutoresizingMaskIntoConstraints = false
        imageFitTabView.addArrangedSubview(imageSavedPresetsHost)
        imageSavedPresetsHost.widthAnchor.constraint(equalTo: imageFitTabView.widthAnchor).isActive = true
        refreshImageSavedPresetsSection()

        [imageTabView, imageFitTabView].forEach { stack in
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = settingsStackSpacing
            stack.translatesAutoresizingMaskIntoConstraints = false
        }
        // Edits outline uses explicit spacers; keep stack spacing at 0 so gaps don’t double.
        imageTabView.spacing = 0

        settingsContentContainer.addSubview(videoTabView)
        settingsContentContainer.addSubview(audioTabView)
        settingsContentContainer.addSubview(subtitlesTabView)
        settingsContentContainer.addSubview(imageTabView)
        settingsContentContainer.addSubview(imageFitTabView)

        [videoTabView, audioTabView, subtitlesTabView, imageTabView, imageFitTabView].forEach { tab in
            NSLayoutConstraint.activate([
                tab.leadingAnchor.constraint(equalTo: settingsContentContainer.leadingAnchor),
                tab.trailingAnchor.constraint(equalTo: settingsContentContainer.trailingAnchor),
                tab.topAnchor.constraint(equalTo: settingsContentContainer.topAnchor)
            ])
        }

        applySettingsPanelAccentChrome()
        updateSettingsTabVisibility()
    }

    private func applySettingsPanelAccentChrome() {
        LaughTheme.applySettingsAccentChrome(in: settingsContentContainer)
        applySettingsTabButtonState()
    }

    private func updateSettingsTabVisibility() {
        let videoTabs = [videoTabView, audioTabView, subtitlesTabView]
        let imageTabs = [imageTabView, imageFitTabView]
        (videoTabs + imageTabs).forEach { tab in
            tab.isHidden = true
            tab.alphaValue = 0
        }

        let activeTab: NSView?
        switch activeMediaKind {
        case .video:
            let index = max(0, min(selectedVideoSettingsTabIndex, videoTabs.count - 1))
            selectedVideoSettingsTabIndex = index
            activeTab = videoTabs[index]
        case .image:
            let index = max(0, min(selectedImageSettingsTabIndex, imageTabs.count - 1))
            selectedImageSettingsTabIndex = index
            activeTab = imageTabs[index]
        case .empty:
            activeTab = nil
        }

        if let activeTab {
            activeTab.isHidden = false
            activeTab.alphaValue = 1
            settingsContentContainer.addSubview(activeTab)
            pinSettingsScrollDocument(to: activeTab)
        } else {
            settingsActiveTabBottomConstraint?.isActive = false
            settingsActiveTabBottomConstraint = nil
        }
        settingsContentContainer.layoutSubtreeIfNeeded()
        resetSettingsScrollPosition()
    }

    private func pinSettingsScrollDocument(to tab: NSView) {
        settingsActiveTabBottomConstraint?.isActive = false
        let bottom = tab.bottomAnchor.constraint(
            equalTo: settingsContentContainer.bottomAnchor,
            constant: -8
        )
        bottom.priority = NSLayoutConstraint.Priority.required
        settingsActiveTabBottomConstraint = bottom
        bottom.isActive = true
    }

    private func resetSettingsScrollPosition() {
        settingsContentContainer.layoutSubtreeIfNeeded()
        let clip = settingsScrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: 0))
        settingsScrollView.reflectScrolledClipView(clip)
        settingsTopOverflowFade.refreshOverflow(animated: false)
        settingsBottomOverflowFade.refreshOverflow(animated: false)
    }

    private func updateVideoInfoLabels() {
        refreshPlaybackSourceOptions()
    }

    private func configureVideoSettingsControls() {
        playbackSourcePopUp.target = self
        playbackSourcePopUp.action = #selector(playbackSourceChanged)
        playbackSourcePopUp.controlSize = .small
        playbackSourcePopUp.setContentHuggingPriority(.defaultLow, for: .horizontal)

        configureSettingsSegmentedControl(videoFitModeControl, action: #selector(videoFitChanged))
        configureSettingsSegmentedControl(windowAspectControl, action: #selector(windowAspectChanged))

        styleIconButton(playbackSpeedStepDownButton, symbol: "backward.fill", label: "Slower", pointSize: 11)
        styleIconButton(playbackSpeedStepUpButton, symbol: "forward.fill", label: "Faster", pointSize: 11)
        playbackSpeedStepDownButton.target = self
        playbackSpeedStepUpButton.target = self
        playbackSpeedStepDownButton.action = #selector(playbackSpeedStepDown)
        playbackSpeedStepUpButton.action = #selector(playbackSpeedStepUp)

        playbackSpeedSlider.minValue = 0
        playbackSpeedSlider.maxValue = Double(PlaybackSpeedSteps.rates.count - 1)
        playbackSpeedSlider.numberOfTickMarks = PlaybackSpeedSteps.rates.count
        playbackSpeedSlider.tickMarkPosition = .below
        playbackSpeedSlider.allowsTickMarkValuesOnly = true
        playbackSpeedSlider.isContinuous = false
        playbackSpeedSlider.controlSize = .small
        playbackSpeedSlider.target = self
        playbackSpeedSlider.action = #selector(playbackSpeedChanged)
        playbackSpeedValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        playbackSpeedValueLabel.textColor = .secondaryLabelColor
        playbackSpeedValueLabel.alignment = .right
        playbackSpeedValueLabel.setContentHuggingPriority(.required, for: .horizontal)

        lockAspectCheckbox.target = self
        lockAspectCheckbox.action = #selector(lockAspectChanged)
        loopPlaybackCheckbox.target = self
        loopPlaybackCheckbox.action = #selector(loopPlaybackChanged)
        LaughTheme.applySettingsNeutralChrome(to: lockAspectCheckbox)
        LaughTheme.applySettingsNeutralChrome(to: loopPlaybackCheckbox)
        LaughTheme.applySettingsNeutralChrome(to: playbackSourcePopUp)

        syncVideoSettingsControlsFromStore()
    }

    private func syncVideoSettingsControlsFromStore() {
        let store = SettingsStore.shared
        videoFitModeControl.selectedSegment = store.videoFitMode == .fill ? 1 : 0
        if let aspectIndex = WindowAspectPreset.selectablePresets.firstIndex(of: store.windowAspectPreset) {
            windowAspectControl.selectedSegment = aspectIndex
        }
        applyPlaybackSpeed(store.playbackSpeed, persist: false)
        lockAspectCheckbox.state = store.lockAspectRatioEnabled ? .on : .off
        lockAspectCheckbox.toolTip = "When Aspect is Auto, lock the window to the video's detected ratio."
        loopPlaybackCheckbox.state = store.loopPlaybackEnabled ? .on : .off
        updateLockAspectControlAvailability()
        refreshPlaybackSourceOptions()
    }

    private func refreshPlaybackSourceOptions() {
        playbackSourcePopUp.removeAllItems()
        guard playbackSourceURL != nil || currentMediaURL != nil else {
            playbackSourcePopUp.addItem(withTitle: "—")
            playbackSourcePopUp.isEnabled = false
            return
        }

        let details = playbackSourceFormatDetails()
        let hasCompatibilityRemux = compatibilityRemuxURL(for: playbackSourceURL ?? currentMediaURL) != nil

        if hasCompatibilityRemux {
            playbackSourcePopUp.addItem(withTitle: "Native · \(details)")
            playbackSourcePopUp.addItem(withTitle: "Compatibility remux · \(details)")
        } else {
            playbackSourcePopUp.addItem(withTitle: "\(activeDecodePathLabel()) · \(details)")
        }

        playbackSourcePopUp.isEnabled = playbackSourcePopUp.numberOfItems > 1
        suppressPlaybackSourceAction = true
        let source = playbackSourceURL ?? currentMediaURL
        if isPlayingFromCompatibilityCopy(for: source) {
            playbackSourcePopUp.selectItem(at: min(1, playbackSourcePopUp.numberOfItems - 1))
        } else {
            playbackSourcePopUp.selectItem(at: 0)
        }
        suppressPlaybackSourceAction = false
    }

    /// Temp MP4 from **CompatibilityRemux** when FFmpeg already built one for this file.
    private func compatibilityRemuxURL(for source: URL?) -> URL? {
        guard let source else { return nil }
        let sourceNorm = source.standardizedFileURL
        if let active = activePlaybackFileURL,
           isGeneratedFallbackURL(active),
           active.standardizedFileURL != sourceNorm,
           FileManager.default.fileExists(atPath: active.path) {
            return active
        }
        guard let cached = FFmpegVideoFallback.knownCachedPlayableURL(for: source),
              cached.standardizedFileURL != sourceNorm else {
            return nil
        }
        return cached
    }

    private func activeDecodePathLabel() -> String {
        if isPlayingFromCompatibilityCopy(for: playbackSourceURL ?? currentMediaURL) {
            return "Compatibility remux"
        }
        if mpvBackendActive {
            return alternateBackend.backendName == "native" ? "Native engine (direct)" : "Extended (mpv)"
        }
        return "Native (macOS)"
    }

    /// Codec / stream summary for the decode-path popup (no file path).
    private func playbackSourceFormatDetails() -> String {
        var parts: [String] = []
        if let codec = lastVideoCodecFourCC, !codec.isEmpty, codec != "—" {
            parts.append(codec)
        }
        if let size = lastVideoSize {
            parts.append("\(Int(size.width))×\(Int(size.height))")
            let ratio = size.width / max(size.height, 1)
            parts.append(formattedAspectRatioName(ratio))
        }
        if lastVideoTrackSummary != "Unknown" {
            parts.append(lastVideoTrackSummary)
        }
        if lastAudioSummary != "Unknown" {
            parts.append(lastAudioSummary)
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func isPlayingFromCompatibilityCopy(for source: URL?) -> Bool {
        guard let source, let active = activePlaybackFileURL else { return false }
        if isGeneratedFallbackURL(active) { return true }
        if let cached = compatibilityRemuxURL(for: source) {
            return active.standardizedFileURL == cached.standardizedFileURL
        }
        return false
    }

    private func makePlaybackSpeedRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8

        let label = NSTextField(labelWithString: "Speed")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.required, for: .horizontal)

        playbackSpeedSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        row.addArrangedSubview(playbackSpeedStepDownButton)
        row.addArrangedSubview(playbackSpeedSlider)
        row.addArrangedSubview(playbackSpeedStepUpButton)
        row.addArrangedSubview(playbackSpeedValueLabel)
        return row
    }

    private func formattedPlaybackSpeed(_ speed: Float) -> String {
        let rounded = (speed * 100).rounded() / 100
        if rounded == rounded.rounded() {
            return String(format: "%.0f×", rounded)
        }
        return String(format: "%.2f×", rounded)
    }

    func applyPlaybackSpeed(_ speed: Float, persist: Bool = true) {
        let rate = PlaybackSpeedSteps.nearestRate(to: speed)
        let index = PlaybackSpeedSteps.index(for: rate)
        playbackSpeedSlider.integerValue = index
        playbackSpeedValueLabel.stringValue = formattedPlaybackSpeed(rate)
        preferredPlaybackRate = rate
        if persist {
            SettingsStore.shared.playbackSpeed = rate
        }
        if mpvBackendActive {
            activeSession?.setRate(rate)
        } else {
            player.defaultRate = rate
            if player.rate > 0 {
                player.rate = rate
            }
        }
        updatePlaybackSpeedTransportLabels()
    }

    func stepPlaybackSpeed(by delta: Int) {
        let index = PlaybackSpeedSteps.index(for: preferredPlaybackRate)
        let newIndex = max(0, min(index + delta, PlaybackSpeedSteps.rates.count - 1))
        guard newIndex != index else { return }
        applyPlaybackSpeed(PlaybackSpeedSteps.rates[newIndex])
    }

    private func updatePlaybackSpeedTransportLabels() {
        let index = PlaybackSpeedSteps.index(for: preferredPlaybackRate)
        let isNormalSpeed = abs(preferredPlaybackRate - 1.0) < 0.01
        let isSlowSpeed = preferredPlaybackRate < 0.99
        let isFastSpeed = preferredPlaybackRate > 1.01

        if isSlowSpeed {
            setTransportSpeedLabelText(
                formattedPlaybackSpeed(preferredPlaybackRate),
                on: playbackSpeedSlowLabel,
                alignment: .left
            )
            playbackSpeedSlowLabel.isHidden = false
        } else {
            clearTransportSpeedLabel(playbackSpeedSlowLabel)
            playbackSpeedSlowLabel.isHidden = true
        }

        if isFastSpeed {
            setTransportSpeedLabelText(
                formattedPlaybackSpeed(preferredPlaybackRate),
                on: playbackSpeedFastLabel,
                alignment: .right
            )
            playbackSpeedFastLabel.isHidden = false
        } else {
            clearTransportSpeedLabel(playbackSpeedFastLabel)
            playbackSpeedFastLabel.isHidden = true
        }

        speedStepDownButton.isEnabled = index > 0
        speedStepUpButton.isEnabled = index < PlaybackSpeedSteps.rates.count - 1

        if isNormalSpeed {
            speedStepDownButton.alphaValue = 1
            speedStepUpButton.alphaValue = 1
        }
    }

    private func configureAudioSettingsTab() {
        audioSettings.trackPopUp.target = self
        audioSettings.trackPopUp.action = #selector(audioTrackPopUpChanged)
        addPlaybackSettingsSection(to: audioTabView, title: "Track", symbolName: "waveform", isFirst: true) { card in
            card.addFinalRow(SettingsRowFactory.valueRow(title: "Audio", control: audioSettings.trackPopUp))
        }

        audioSettings.eqPresetPopUp.target = self
        audioSettings.eqPresetPopUp.action = #selector(audioEQPresetChanged)
        for slider in audioSettings.eqBandSliders {
            slider.target = self
            slider.action = #selector(audioEQBandChanged)
        }
        addPlaybackSettingsSection(to: audioTabView, title: "Equalizer", symbolName: "slider.vertical.3") { card in
            card.addRow(SettingsRowFactory.valueRow(title: "Preset", control: audioSettings.eqPresetPopUp))
            card.addRow(SettingsRowFactory.fullWidthRow(audioSettings.eqUnavailableLabel))
            card.addFinalRow(SettingsRowFactory.fullWidthRow(audioSettings.eqBandsRow))
        }
        audioSettings.loadBandsFromStore()
        updateAudioEQAvailability()
    }

    private func configureSubtitlesSettingsTab() {
        let s = subtitlesSettings

        s.loadExternalButton.target = self
        s.loadExternalButton.action = #selector(loadExternalSubtitlePressed)
        s.searchOnlineButton.target = self
        s.searchOnlineButton.action = #selector(searchOnlineSubtitlesPressed)

        let externalRow = NSStackView()
        externalRow.orientation = .horizontal
        externalRow.alignment = .centerY
        externalRow.spacing = 8
        externalRow.addArrangedSubview(s.loadExternalButton)
        externalRow.addArrangedSubview(s.searchOnlineButton)
        externalRow.addArrangedSubview(s.externalFileLabel)

        addPlaybackSettingsSection(to: subtitlesTabView, title: "Tracks", symbolName: "captions.bubble", isFirst: true) { card in
            card.addRow(self.makeSettingsSubtitleTrackBlock(
                title: "Primary",
                toggle: s.primaryEnabledSwitch,
                popUp: s.primaryTrackPopUp
            ))
            card.addRow(self.makeSettingsSubtitleTrackBlock(
                title: "Secondary",
                toggle: s.secondaryEnabledSwitch,
                popUp: s.secondaryTrackPopUp
            ))
            card.addFinalRow(SettingsRowFactory.fullWidthRow(externalRow))
        }

        addPlaybackSettingsSection(to: subtitlesTabView, title: "Timing", symbolName: "clock") { card in
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Delay",
                slider: s.delaySlider,
                valueLabel: s.delayValueLabel
            ))
        }

        addPlaybackSettingsSection(to: subtitlesTabView, title: "Placement", symbolName: "arrow.up.and.down.text.horizontal") { card in
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Position",
                slider: s.positionSlider,
                valueLabel: s.positionValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Scale",
                slider: s.scaleSlider,
                valueLabel: s.scaleValueLabel
            ))
        }

        addPlaybackSettingsSection(to: subtitlesTabView, title: "Text style", symbolName: "textformat") { card in
            card.addRow(SettingsRowFactory.valueRow(title: "Font", control: s.fontFamilyLabel))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Size",
                slider: s.fontSizeSlider,
                valueLabel: s.fontSizeValueLabel
            ))
            card.addRow(SettingsRowFactory.valueRow(title: "Color", control: s.fontColorWell))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Border",
                slider: s.borderWidthSlider,
                valueLabel: s.borderWidthValueLabel
            ))
            card.addRow(SettingsRowFactory.valueRow(title: "Border color", control: s.borderColorWell))
            card.addRow(SettingsRowFactory.toggleRow(title: "Background", control: s.backgroundEnabledCheckbox))
            card.addFinalRow(SettingsRowFactory.valueRow(title: "Background color", control: s.backgroundColorWell))
        }

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.distribution = .equalCentering
        s.resetAppearanceButton.target = self
        s.resetAppearanceButton.action = #selector(resetSubtitleAppearancePressed)
        footer.addArrangedSubview(s.resetAppearanceButton)
        subtitlesTabView.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: subtitlesTabView.widthAnchor).isActive = true

        s.primaryEnabledSwitch.target = self
        s.primaryEnabledSwitch.action = #selector(primarySubtitlesEnabledChanged)
        s.secondaryEnabledSwitch.target = self
        s.secondaryEnabledSwitch.action = #selector(secondarySubtitlesEnabledChanged)
        s.primaryTrackPopUp.target = self
        s.primaryTrackPopUp.action = #selector(primarySubtitleTrackChanged)
        s.secondaryTrackPopUp.target = self
        s.secondaryTrackPopUp.action = #selector(secondarySubtitleTrackChanged)
        s.delaySlider.target = self
        s.delaySlider.action = #selector(subtitleAppearanceChanged)
        s.positionSlider.target = self
        s.positionSlider.action = #selector(subtitleAppearanceChanged)
        s.scaleSlider.target = self
        s.scaleSlider.action = #selector(subtitleAppearanceChanged)
        s.fontSizeSlider.target = self
        s.fontSizeSlider.action = #selector(subtitleAppearanceChanged)
        s.borderWidthSlider.target = self
        s.borderWidthSlider.action = #selector(subtitleAppearanceChanged)
        s.backgroundEnabledCheckbox.target = self
        s.backgroundEnabledCheckbox.action = #selector(subtitleAppearanceChanged)

        let appearanceHandler: () -> Void = { [weak self] in
            self?.subtitleAppearanceChanged()
        }
        for well in [s.fontColorWell, s.borderColorWell, s.backgroundColorWell] {
            well.interactionDelegate = self
            well.onColorChanged = appearanceHandler
        }

        s.loadAppearanceFromStore()
        updateSubtitleControlsAvailability()
    }

    private func makePlaybackSpeedSectionRow() -> NSView {
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.spacing = 8
        let title = NSTextField(labelWithString: "Speed")
        title.font = .systemFont(ofSize: 13)
        title.textColor = .labelColor
        playbackSpeedValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        playbackSpeedValueLabel.textColor = .secondaryLabelColor
        playbackSpeedValueLabel.alignment = .right
        header.addArrangedSubview(title)
        header.addArrangedSubview(playbackSpeedValueLabel)

        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.distribution = .fill
        controls.spacing = 8
        playbackSpeedSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        controls.addArrangedSubview(playbackSpeedStepDownButton)
        controls.addArrangedSubview(playbackSpeedSlider)
        controls.addArrangedSubview(playbackSpeedStepUpButton)

        column.addArrangedSubview(header)
        column.addArrangedSubview(controls)
        controls.leadingAnchor.constraint(equalTo: column.leadingAnchor).isActive = true
        controls.trailingAnchor.constraint(equalTo: column.trailingAnchor).isActive = true
        return SettingsRowFactory.fullWidthRow(column)
    }

    /// Video / Audio / Subtitles inspector sections — expanded by default (image studio stays collapsed).
    private func addPlaybackSettingsSection(
        to stack: NSStackView,
        title: String,
        symbolName: String,
        isFirst: Bool = false,
        configure: (SettingsSectionCard) -> Void
    ) {
        addSettingsSection(
            to: stack,
            title: title,
            symbolName: symbolName,
            isFirst: isFirst,
            initiallyExpanded: true,
            configure: configure
        )
    }

    private func addSettingsSection(
        to stack: NSStackView,
        title: String,
        symbolName: String,
        isFirst: Bool = false,
        initiallyExpanded: Bool = false,
        configure: (SettingsSectionCard) -> Void
    ) {
        let accentIndex = stack.arrangedSubviews.count
        let (block, _) = SettingsSectionBuilder.sectionBlock(
            title: title,
            symbolName: symbolName,
            accentIndex: accentIndex,
            isFirst: isFirst,
            initiallyExpanded: initiallyExpanded,
            configure: configure
        )
        stack.addArrangedSubview(block)
        block.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func addImageAdjustSection(
        _ section: ImageAdjustSection,
        to stack: NSStackView,
        symbolName: String,
        isFirst: Bool = false,
        leadingGap: CGFloat? = nil,
        configure: (SettingsSectionCard) -> Void
    ) {
        let accentIndex = max(0, imageSectionHeaders.count)
        let (block, header) = SettingsSectionBuilder.sectionBlock(
            title: section.title,
            symbolName: symbolName,
            accentIndex: accentIndex,
            isFirst: isFirst,
            showsSectionEditActions: true,
            leadingGap: leadingGap,
            configure: configure
        )
        header.onToggleBypass = { [weak self] in
            self?.imageAdjustSession.toggleSectionBypass(section)
        }
        header.onRestoreSection = { [weak self] in
            self?.imageAdjustSession.resetSection(section)
        }
        header.onExpandedChange = { [weak self] expanded in
            guard let self else { return }
            if expanded {
                self.collapseOtherImageAdjustSections(except: section)
            }
            self.updateDevelopSampleMode(for: section, expanded: expanded)
        }
        imageSectionHeaders[section] = header
        stack.addArrangedSubview(block)
        block.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func addSubjectSelectSection(
        to stack: NSStackView,
        symbolName: String,
        leadingGap: CGFloat = 0
    ) {
        let accentIndex = max(0, imageSectionHeaders.count)
        let (block, header) = SettingsSectionBuilder.sectionBlock(
            title: "Subject Select",
            symbolName: symbolName,
            accentIndex: accentIndex,
            isFirst: true,
            showsSectionEditActions: false,
            leadingGap: leadingGap
        ) { card in
            self.configureSubjectSelectCard(card)
        }
        header.onExpandedChange = { [weak self] expanded in
            guard let self else { return }
            if expanded {
                self.collapseOtherImageAdjustSectionsForSubjectSelect()
                if self.developSampleMode == .vignetteCenter {
                    self.developSampleMode = .none
                }
            }
        }
        imageSubjectSelectHeader = header
        stack.addArrangedSubview(block)
        block.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func collapseOtherImageAdjustSectionsForSubjectSelect() {
        for (_, header) in imageSectionHeaders {
            header.setExpanded(false, animated: true)
        }
    }

    private func configureSubjectSelectCard(_ card: SettingsSectionCard) {
        styleSubjectSelectButton(subjectSelectAutoButton)
        styleSubjectSelectButton(subjectSelectClearButton)
        styleSubjectSelectButton(subjectSelectCancelDownloadButton)
        styleSubjectSelectButton(subjectSelectExportButton)
        subjectSelectAutoButton.setAccessibilityLabel("Auto Select Person")
        subjectSelectAutoButton.toolTip = "Auto Select Person"
        subjectSelectAutoButton.target = self
        subjectSelectAutoButton.action = #selector(subjectSelectAutoPressed)
        subjectSelectClearButton.target = self
        subjectSelectClearButton.action = #selector(subjectSelectClearPressed)
        subjectSelectCancelDownloadButton.target = self
        subjectSelectCancelDownloadButton.action = #selector(subjectSelectCancelDownloadPressed)
        subjectSelectCancelDownloadButton.isHidden = true
        subjectSelectExportButton.target = self
        subjectSelectExportButton.action = #selector(subjectSelectExportPressed)

        configureSubjectSelectRefineSlider(subjectSelectSmoothSlider, action: #selector(subjectSelectRefineChanged))
        configureSubjectSelectRefineSlider(subjectSelectFeatherSlider, action: #selector(subjectSelectRefineChanged))
        configureSubjectSelectRefineSlider(subjectSelectContrastSlider, action: #selector(subjectSelectRefineChanged))
        configureSubjectSelectRefineSlider(subjectSelectShiftSlider, action: #selector(subjectSelectRefineChanged))
        configureSubjectSelectRefineSlider(subjectSelectDecontamSlider, action: #selector(subjectSelectRefineChanged))
        configureSubjectSelectRefineSlider(subjectSelectBrushRadiusSlider, action: #selector(subjectSelectBrushRadiusChanged))
        configureSettingsSegmentedControl(subjectSelectBrushModeControl, action: #selector(subjectSelectBrushModeChanged))
        subjectSelectBrushModeControl.selectedSegment = SelectionBrushMode.allCases.firstIndex(of: .refineEdge) ?? 0

        subjectSelectClickToggle.target = self
        subjectSelectClickToggle.action = #selector(subjectSelectClickToggleChanged)
        subjectSelectBrushToggle.target = self
        subjectSelectBrushToggle.action = #selector(subjectSelectBrushToggleChanged)

        subjectSelectStatusLabel.font = .systemFont(ofSize: 11, weight: .regular)
        subjectSelectStatusLabel.textColor = .secondaryLabelColor
        subjectSelectStatusLabel.maximumNumberOfLines = 3
        subjectSelectStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subjectSelectStatusLabel.stringValue = "Auto-select a person, or turn on Click Select to pick any object."

        // Primary actions — Cancel Download swaps in for Clear while downloading.
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        actions.distribution = .fillEqually
        actions.translatesAutoresizingMaskIntoConstraints = false
        actions.addArrangedSubview(subjectSelectAutoButton)
        actions.addArrangedSubview(subjectSelectClearButton)
        actions.addArrangedSubview(subjectSelectCancelDownloadButton)
        subjectSelectAutoButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true

        card.addRow(SettingsRowFactory.fullWidthRow(actions))
        subjectSelectProgressRow = card.addRow(
            SettingsRowFactory.fullWidthRow(subjectSelectProgressView)
        )
        subjectSelectProgressRow?.isHidden = true
        subjectSelectProgressShape = (hidden: true, hasBar: false)
        card.addRow(SettingsRowFactory.sliderRow(
            title: "Smooth",
            slider: subjectSelectSmoothSlider,
            valueLabel: subjectSelectSmoothValue
        ))
        card.addRow(SettingsRowFactory.sliderRow(
            title: "Feather",
            slider: subjectSelectFeatherSlider,
            valueLabel: subjectSelectFeatherValue
        ))
        card.addRow(SettingsRowFactory.sliderRow(
            title: "Contrast",
            slider: subjectSelectContrastSlider,
            valueLabel: subjectSelectContrastValue
        ))
        card.addRow(SettingsRowFactory.sliderRow(
            title: "Shift Edge",
            slider: subjectSelectShiftSlider,
            valueLabel: subjectSelectShiftValue
        ))
        card.addRow(SettingsRowFactory.sliderRow(
            title: "Decontaminate",
            slider: subjectSelectDecontamSlider,
            valueLabel: subjectSelectDecontamValue
        ))
        card.addRow(SettingsRowFactory.toggleRow(title: "Click Select", control: subjectSelectClickToggle))
        card.addRow(SettingsRowFactory.toggleRow(title: "Brush", control: subjectSelectBrushToggle))
        card.addRow(SettingsRowFactory.stackedRow(title: "Brush Mode", control: subjectSelectBrushModeControl))
        card.addRow(SettingsRowFactory.sliderRow(
            title: "Brush Radius",
            slider: subjectSelectBrushRadiusSlider,
            valueLabel: subjectSelectBrushRadiusValue
        ))
        card.addRow(SettingsRowFactory.fullWidthRow(subjectSelectStatusLabel))
        card.addFinalRow(SettingsRowFactory.fullWidthRow(subjectSelectExportButton))
        refreshSubjectSelectChrome()
    }

    private func configureSubjectSelectRefineSlider(_ slider: NSSlider, action: Selector) {
        slider.target = self
        slider.action = action
        slider.isContinuous = true
        slider.controlSize = .small
        slider.focusRingType = .none
        slider.useFlatBarAppearance(trackHeight: 3, filledColor: LaughTheme.interactiveAccent, showsKnob: true)
    }

    private func styleSubjectSelectButton(_ button: NSButton) {
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.focusRingType = .none
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    @objc private func subjectSelectAutoPressed() {
        guard let image = imageSurfaceView.selectionSourceCIImage else {
            subjectSelectStatusLabel.stringValue = "Open an image first, then run Auto Select."
            subjectSelectStatusLabel.textColor = .systemOrange
            return
        }
        imageSelectionSession.selectPerson(in: image)
        refreshSubjectSelectChrome()
    }

    @objc private func subjectSelectClearPressed() {
        imageSelectionSession.clearSelection()
        imageSurfaceView.setSelectionPreview(mask: nil, displayMode: .none, refine: .identity, quality: .full)
    }

    @objc private func subjectSelectCancelDownloadPressed() {
        imageSelectionSession.cancelModelDownload()
    }

    @objc private func subjectSelectRefineChanged() {
        let next = SelectionRefineParameters(
            smooth: subjectSelectSmoothSlider.doubleValue,
            feather: subjectSelectFeatherSlider.doubleValue,
            contrast: subjectSelectContrastSlider.doubleValue,
            shiftEdge: subjectSelectShiftSlider.doubleValue,
            decontaminate: subjectSelectDecontamSlider.doubleValue
        )
        syncSubjectSelectRefineValueLabels(next)
        imageSelectionSession.setRefine(next, preview: true)
        subjectSelectRefineSettleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.imageSurfaceView.setSelectionPreview(
                mask: self.imageSelectionSession.currentMask,
                displayMode: self.imageSelectionSession.currentDisplayMode,
                refine: self.imageSelectionSession.currentRefine,
                quality: .full
            )
        }
        subjectSelectRefineSettleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    @objc private func subjectSelectBrushToggleChanged() {
        subjectSelectBrushEnabled = subjectSelectBrushToggle.isOn
        if subjectSelectBrushEnabled {
            subjectSelectClickEnabled = false
            subjectSelectClickToggle.applySwitchState(false)
            imageSurfaceView.setSelectionClickEnabled(false)
        }
        imageSurfaceView.setSelectionBrushEnabled(subjectSelectBrushEnabled)
        refreshSubjectSelectChrome()
    }

    @objc private func subjectSelectClickToggleChanged() {
        subjectSelectClickEnabled = subjectSelectClickToggle.isOn
        if subjectSelectClickEnabled {
            subjectSelectBrushEnabled = false
            subjectSelectBrushToggle.applySwitchState(false)
            imageSurfaceView.setSelectionBrushEnabled(false)
        }
        imageSurfaceView.setSelectionClickEnabled(subjectSelectClickEnabled)
        refreshSubjectSelectChrome()
    }

    @objc private func subjectSelectBrushModeChanged() {
        let idx = subjectSelectBrushModeControl.selectedSegment
        guard idx >= 0, idx < SelectionBrushMode.allCases.count else { return }
        imageSelectionSession.setBrushMode(SelectionBrushMode.allCases[idx])
        refreshSubjectSelectChrome()
    }

    @objc private func subjectSelectBrushRadiusChanged() {
        let radius = CGFloat(subjectSelectBrushRadiusSlider.doubleValue)
        imageSelectionSession.setBrushRadius(radius)
        subjectSelectBrushRadiusValue.stringValue = String(format: "%.0f", radius)
        imageSurfaceView.setSelectionBrushRadius(radius)
    }

    @objc private func subjectSelectExportPressed() {
        exportSubjectCutout()
    }

    private func syncSubjectSelectRefineValueLabels(_ refine: SelectionRefineParameters) {
        subjectSelectSmoothValue.stringValue = String(format: "%.2f", refine.smooth)
        subjectSelectFeatherValue.stringValue = String(format: "%.2f", refine.feather)
        subjectSelectContrastValue.stringValue = String(format: "%.2f", refine.contrast)
        subjectSelectShiftValue.stringValue = String(format: "%+.2f", refine.shiftEdge)
        subjectSelectDecontamValue.stringValue = String(format: "%.2f", refine.decontaminate)
        subjectSelectBrushRadiusValue.stringValue = String(
            format: "%.0f",
            imageSelectionSession.currentBrushRadius
        )
    }

    private func refreshSubjectSelectChrome() {
        let hasMask = imageSelectionSession.hasSelection
        let loading = imageSelectionSession.isSelecting
        let downloading = imageSelectionSession.isDownloadingModel
        subjectSelectClearButton.isEnabled = hasMask || imageSelectionSession.error != nil
        subjectSelectClearButton.isHidden = downloading
        subjectSelectCancelDownloadButton.isHidden = !downloading
        subjectSelectCancelDownloadButton.isEnabled = downloading
        subjectSelectExportButton.isEnabled = hasMask && !loading
        subjectSelectAutoButton.isEnabled = !loading
        let refineEnabled = hasMask && !loading
        subjectSelectSmoothSlider.isEnabled = refineEnabled
        subjectSelectFeatherSlider.isEnabled = refineEnabled
        subjectSelectContrastSlider.isEnabled = refineEnabled
        subjectSelectShiftSlider.isEnabled = refineEnabled
        subjectSelectDecontamSlider.isEnabled = refineEnabled
        subjectSelectBrushToggle.isEnabled = !loading
        subjectSelectClickToggle.isEnabled = !loading
        subjectSelectBrushModeControl.isEnabled = !loading && subjectSelectBrushEnabled
        subjectSelectBrushRadiusSlider.isEnabled = !loading && subjectSelectBrushEnabled
        if !hasMask, subjectSelectBrushEnabled {
            subjectSelectBrushEnabled = false
            subjectSelectBrushToggle.applySwitchState(false)
            imageSurfaceView.setSelectionBrushEnabled(false)
        }
        subjectSelectClickToggle.applySwitchState(subjectSelectClickEnabled)
        subjectSelectBrushToggle.applySwitchState(subjectSelectBrushEnabled)

        if let brushIdx = SelectionBrushMode.allCases.firstIndex(of: imageSelectionSession.currentBrushMode) {
            subjectSelectBrushModeControl.selectedSegment = brushIdx
        }
        subjectSelectBrushRadiusSlider.doubleValue = Double(imageSelectionSession.currentBrushRadius)

        let refine = imageSelectionSession.currentRefine
        subjectSelectSmoothSlider.doubleValue = refine.smooth
        subjectSelectFeatherSlider.doubleValue = refine.feather
        subjectSelectContrastSlider.doubleValue = refine.contrast
        subjectSelectShiftSlider.doubleValue = refine.shiftEdge
        subjectSelectDecontamSlider.doubleValue = refine.decontaminate
        syncSubjectSelectRefineValueLabels(refine)

        updateSubjectSelectProgressRow()

        if downloading {
            subjectSelectStatusLabel.stringValue = "Cancel to select with the Vision fallback instead."
            subjectSelectStatusLabel.textColor = .secondaryLabelColor
        } else if loading {
            subjectSelectStatusLabel.stringValue = "Precision select (MobileSAM)…"
            subjectSelectStatusLabel.textColor = .secondaryLabelColor
        } else if let error = imageSelectionSession.error {
            subjectSelectStatusLabel.stringValue = subjectSelectErrorMessage(error)
            subjectSelectStatusLabel.textColor = .systemOrange
        } else if hasMask {
            let engineNote: String
            if imageSelectionSession.didUseVisionFallback {
                engineNote = "Vision fallback. "
            } else if case .coreML = imageSelectionSession.currentMask?.source {
                engineNote = "MobileSAM. "
            } else {
                engineNote = ""
            }
            let people = imageSelectionSession.personInstanceCount
            let peopleNote = people > 1 ? " \(people) people." : ""
            let brushNote: String
            if subjectSelectClickEnabled {
                let draft = imageSelectionSession.currentPromptDraft
                brushNote = " Click Select: click +, ⌥ −, ⇧ add; drag box. (\(draft.positivePoints.count)+ / \(draft.negativePoints.count)−)."
            } else if subjectSelectBrushEnabled {
                brushNote = " Brush: \(imageSelectionSession.currentBrushMode.menuTitle)."
            } else {
                brushNote = ""
            }
            subjectSelectStatusLabel.stringValue = "\(engineNote)Marching ants.\(peopleNote)\(brushNote)"
            subjectSelectStatusLabel.textColor = .secondaryLabelColor
        } else if subjectSelectClickEnabled {
            subjectSelectStatusLabel.stringValue = "Click Select: click object (+), ⌥-click (−), ⇧ to add; drag for box. Downloads MobileSAM if needed."
            subjectSelectStatusLabel.textColor = .secondaryLabelColor
        } else {
            subjectSelectStatusLabel.stringValue = "Auto-select a person, or turn on Click Select to pick any object."
            subjectSelectStatusLabel.textColor = .secondaryLabelColor
        }
    }

    /// Shows / hides the spinner row, re-measuring the open section when it flips (the
    /// expanded body height is a constant, so appearing rows would otherwise be clipped).
    private func updateSubjectSelectProgressRow() {
        let status = SelectionBusyStatus.make(phase: imageSelectionSession.currentPhase)
        subjectSelectProgressView.status = status
        guard let row = subjectSelectProgressRow else { return }
        // Height depends on whether the row is there and whether the bar is laid in;
        // caption text alone never changes it, so those updates skip the re-measure.
        let shape = (hidden: status == nil, hasBar: status?.fraction != nil)
        guard shape != subjectSelectProgressShape else { return }
        subjectSelectProgressShape = shape
        row.isHidden = shape.hidden
        imageSubjectSelectHeader?.refreshExpandedHeight()
    }

    private func subjectSelectErrorMessage(_ error: SelectionError) -> String {
        switch error {
        case .emptyResult:
            return "No person found in this image."
        case .pointMiss:
            return "That point is not on a person."
        case .invalidImage:
            return "Could not read this image for selection."
        case .unsupportedClass(let cls):
            return "“\(cls.rawValue)” is not available yet."
        case .modelNotReady:
            return "Selection model isn’t ready — run Auto Select or Click Select to download MobileSAM."
        }
    }

    private func exportSubjectCutout() {
        guard activeMediaKind == .image,
              let source = currentMediaURL,
              let mask = imageSelectionSession.currentMask
        else { return }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = ImageExportWriter.suggestedCutoutFileName(for: source)
        panel.title = "Export Cutout"
        panel.message = "Writes a transparent PNG. The original stays unchanged."
        panel.prompt = "Export"
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let dest = panel.url else { return }
            self?.performCutoutExport(source: source, destination: dest, mask: mask)
        }
    }

    private func performCutoutExport(source: URL, destination: URL, mask: SelectionMask) {
        if destination.standardizedFileURL == source.standardizedFileURL {
            presentImageExportAlert(title: "Choose a new file", message: "Export never overwrites the original.")
            return
        }
        let parameters = imageAdjustSession.effectiveParameters
        let turns = imageSurfaceView.rotationQuarterTurns
        let crop = imageSurfaceView.appliedCropNormalized
        let straighten = imageSurfaceView.appliedStraightenRadians
        let flipH = imageSurfaceView.flipHorizontal
        let flipV = imageSurfaceView.flipVertical
        let refine = imageSelectionSession.currentRefine
        subjectSelectExportButton.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = ImageExportWriter.renderCutoutCGImage(
                sourceURL: source,
                parameters: parameters,
                selectionMask: mask,
                quarterTurns: turns,
                cropNormalized: crop,
                straightenRadians: straighten,
                flipHorizontal: flipH,
                flipVertical: flipV,
                refine: refine
            )
            var writeError: Error?
            if let image {
                do {
                    try ImageExportWriter.write(image, to: destination, format: .png)
                } catch {
                    writeError = error
                }
            }
            DispatchQueue.main.async {
                self?.subjectSelectExportButton.isEnabled = self?.imageSelectionSession.hasSelection == true
                if image == nil {
                    self?.presentImageExportAlert(title: "Export failed", message: "Could not render the cutout.")
                } else if let writeError {
                    self?.presentImageExportAlert(title: "Export failed", message: writeError.localizedDescription)
                }
            }
        }
    }

    private func addImageDevelopComingSoonRow(
        title: String,
        symbolName: String,
        to stack: NSStackView,
        leadingGap: CGFloat = 0
    ) {
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 0
        container.translatesAutoresizingMaskIntoConstraints = false

        if leadingGap > 0 {
            let gap = NSView()
            gap.translatesAutoresizingMaskIntoConstraints = false
            gap.heightAnchor.constraint(equalToConstant: leadingGap).isActive = true
            container.addArrangedSubview(gap)
        }

        let row = ImageDevelopComingSoonRowView(title: title, symbolName: symbolName)
        container.addArrangedSubview(row)
        row.leadingAnchor.constraint(equalTo: container.leadingAnchor).isActive = true
        row.trailingAnchor.constraint(equalTo: container.trailingAnchor).isActive = true

        stack.addArrangedSubview(container)
        container.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func collapseOtherImageAdjustSections(except open: ImageAdjustSection) {
        for (section, header) in imageSectionHeaders where section != open {
            header.setExpanded(false, animated: true)
        }
        imageSubjectSelectHeader?.setExpanded(false, animated: true)
    }

    private func updateDevelopSampleMode(for section: ImageAdjustSection, expanded: Bool) {
        if developSampleMode == .whiteBalance { return }
        if section == .vignette, expanded {
            developSampleMode = .vignetteCenter
        } else if developSampleMode == .vignetteCenter {
            developSampleMode = .none
        }
    }

    private func restoreDevelopSampleModeAfterEyedropper() {
        if imageSectionHeaders[.vignette]?.isCurrentlyExpanded == true {
            developSampleMode = .vignetteCenter
        } else {
            developSampleMode = .none
        }
    }

    private func handleDevelopSample(at pixel: CGPoint) {
        switch developSampleMode {
        case .whiteBalance:
            guard let rgb = imageSurfaceView.sampleLinearRGB(at: pixel) else { return }
            let wb = ImageAdjustParameters.whiteBalanceOffsets(
                fromNeutralRGB: rgb.r,
                g: rgb.g,
                b: rgb.b
            )
            imageAdjustControls.applyWhiteBalanceSample(temperature: wb.temperature, tint: wb.tint)
            // applyWhiteBalanceSample turns the eyedropper off; restore vignette pick if that tool is open.
        case .vignetteCenter:
            let size = imageSurfaceView.naturalPixelSize
            guard size.width > 1, size.height > 1 else { return }
            let nx = max(0, min(1, Double(pixel.x / size.width)))
            let ny = max(0, min(1, Double(pixel.y / size.height)))
            imageAdjustControls.setVignetteCenter(x: nx, y: ny)
        case .none:
            break
        }
    }

    private func configureImageAdjustCard(_ card: SettingsSectionCard, for section: ImageAdjustSection) {
        switch section {
        case .develop:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Exposure",
                slider: imageAdjustControls.exposureSlider,
                valueLabel: imageAdjustControls.exposureValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Brightness",
                slider: imageAdjustControls.brightnessSlider,
                valueLabel: imageAdjustControls.brightnessValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Contrast",
                slider: imageAdjustControls.contrastSlider,
                valueLabel: imageAdjustControls.contrastValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Smart Contrast",
                slider: imageAdjustControls.smartContrastSlider,
                valueLabel: imageAdjustControls.smartContrastValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Highlights",
                slider: imageAdjustControls.highlightsSlider,
                valueLabel: imageAdjustControls.highlightsValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Shadows",
                slider: imageAdjustControls.shadowsSlider,
                valueLabel: imageAdjustControls.shadowsValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Whites",
                slider: imageAdjustControls.whitesSlider,
                valueLabel: imageAdjustControls.whitesValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Blacks",
                slider: imageAdjustControls.blacksSlider,
                valueLabel: imageAdjustControls.blacksValueLabel
            ))
        case .color:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Saturation",
                slider: imageAdjustControls.saturationSlider,
                valueLabel: imageAdjustControls.saturationValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Vibrance",
                slider: imageAdjustControls.vibranceSlider,
                valueLabel: imageAdjustControls.vibranceValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Hue",
                slider: imageAdjustControls.hueSlider,
                valueLabel: imageAdjustControls.hueValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Temperature",
                slider: imageAdjustControls.temperatureSlider,
                valueLabel: imageAdjustControls.temperatureValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Tint",
                slider: imageAdjustControls.tintSlider,
                valueLabel: imageAdjustControls.tintValueLabel
            ))
            card.addRow(SettingsRowFactory.fullWidthRow(imageAdjustControls.whiteBalanceEyedropperButton))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Color balance",
                slider: imageAdjustControls.colorBalanceSlider,
                valueLabel: imageAdjustControls.colorBalanceValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Split highlights",
                slider: imageAdjustControls.splitHighlightSlider,
                valueLabel: imageAdjustControls.splitHighlightValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Split shadows",
                slider: imageAdjustControls.splitShadowSlider,
                valueLabel: imageAdjustControls.splitShadowValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Split amount",
                slider: imageAdjustControls.splitAmountSlider,
                valueLabel: imageAdjustControls.splitAmountValueLabel
            ))
        case .curves:
            imageAdjustControls.curveChannelPopUp.controlSize = .small
            card.addRow(SettingsRowFactory.fullWidthRow(imageAdjustControls.curveChannelPopUp))
            card.addFinalRow(SettingsRowFactory.fullWidthRow(imageAdjustControls.curveEditor))
        case .hsl:
            imageAdjustControls.hslChannelPopUp.controlSize = .small
            card.addRow(SettingsRowFactory.fullWidthRow(imageAdjustControls.hslChannelPopUp))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Hue",
                slider: imageAdjustControls.hslHueSlider,
                valueLabel: imageAdjustControls.hslHueValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Saturation",
                slider: imageAdjustControls.hslSatSlider,
                valueLabel: imageAdjustControls.hslSatValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Luminance",
                slider: imageAdjustControls.hslLumaSlider,
                valueLabel: imageAdjustControls.hslLumaValueLabel
            ))
        case .dramatic:
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.dramaticSlider,
                valueLabel: imageAdjustControls.dramaticValueLabel
            ))
        case .mood:
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.moodSlider,
                valueLabel: imageAdjustControls.moodValueLabel
            ))
        case .toning:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.toningAmountSlider,
                valueLabel: imageAdjustControls.toningAmountValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Highlights",
                slider: imageAdjustControls.toningHighlightsSlider,
                valueLabel: imageAdjustControls.toningHighlightsValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Shadows",
                slider: imageAdjustControls.toningShadowsSlider,
                valueLabel: imageAdjustControls.toningShadowsValueLabel
            ))
        case .matte:
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.matteSlider,
                valueLabel: imageAdjustControls.matteValueLabel
            ))
        case .glow:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.glowSlider,
                valueLabel: imageAdjustControls.glowValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Radius",
                slider: imageAdjustControls.glowRadiusSlider,
                valueLabel: imageAdjustControls.glowRadiusValueLabel
            ))
        case .blur:
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Soft focus",
                slider: imageAdjustControls.blurSlider,
                valueLabel: imageAdjustControls.blurValueLabel
            ))
        case .filmGrain:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.filmGrainSlider,
                valueLabel: imageAdjustControls.filmGrainValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Size",
                slider: imageAdjustControls.filmGrainSizeSlider,
                valueLabel: imageAdjustControls.filmGrainSizeValueLabel
            ))
        case .mystical:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.mysticalSlider,
                valueLabel: imageAdjustControls.mysticalValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Haze",
                slider: imageAdjustControls.mysticalHazeSlider,
                valueLabel: imageAdjustControls.mysticalHazeValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Hue",
                slider: imageAdjustControls.mysticalHueSlider,
                valueLabel: imageAdjustControls.mysticalHueValueLabel
            ))
        case .highKey:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.highKeySlider,
                valueLabel: imageAdjustControls.highKeyValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Softness",
                slider: imageAdjustControls.highKeySoftnessSlider,
                valueLabel: imageAdjustControls.highKeySoftnessValueLabel
            ))
        case .supercontrast:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.supercontrastSlider,
                valueLabel: imageAdjustControls.supercontrastValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Midtones",
                slider: imageAdjustControls.supercontrastMidtonesSlider,
                valueLabel: imageAdjustControls.supercontrastMidtonesValueLabel
            ))
        case .colorHarmony:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.colorHarmonySlider,
                valueLabel: imageAdjustControls.colorHarmonyValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Balance",
                slider: imageAdjustControls.colorHarmonyBalanceSlider,
                valueLabel: imageAdjustControls.colorHarmonyBalanceValueLabel
            ))
        case .sunrays:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.sunraysSlider,
                valueLabel: imageAdjustControls.sunraysValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Length",
                slider: imageAdjustControls.sunraysLengthSlider,
                valueLabel: imageAdjustControls.sunraysLengthValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Warmth",
                slider: imageAdjustControls.sunraysWarmthSlider,
                valueLabel: imageAdjustControls.sunraysWarmthValueLabel
            ))
        case .landscape:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.landscapeSlider,
                valueLabel: imageAdjustControls.landscapeValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Foliage",
                slider: imageAdjustControls.landscapeFoliageSlider,
                valueLabel: imageAdjustControls.landscapeFoliageValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Sky",
                slider: imageAdjustControls.landscapeSkySlider,
                valueLabel: imageAdjustControls.landscapeSkyValueLabel
            ))
        case .blackAndWhite:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.blackAndWhiteSlider,
                valueLabel: imageAdjustControls.blackAndWhiteValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Contrast",
                slider: imageAdjustControls.bwContrastSlider,
                valueLabel: imageAdjustControls.bwContrastValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Warmth",
                slider: imageAdjustControls.bwWarmthSlider,
                valueLabel: imageAdjustControls.bwWarmthValueLabel
            ))
        case .details:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.sharpnessSlider,
                valueLabel: imageAdjustControls.sharpnessValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Radius",
                slider: imageAdjustControls.sharpenRadiusSlider,
                valueLabel: imageAdjustControls.sharpenRadiusValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Detail",
                slider: imageAdjustControls.sharpenDetailSlider,
                valueLabel: imageAdjustControls.sharpenDetailValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Definition",
                slider: imageAdjustControls.definitionSlider,
                valueLabel: imageAdjustControls.definitionValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Structure",
                slider: imageAdjustControls.structureSlider,
                valueLabel: imageAdjustControls.structureValueLabel
            ))
        case .denoise:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Luminance",
                slider: imageAdjustControls.denoiseSlider,
                valueLabel: imageAdjustControls.denoiseValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Color",
                slider: imageAdjustControls.denoiseColorSlider,
                valueLabel: imageAdjustControls.denoiseColorValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Detail",
                slider: imageAdjustControls.denoiseDetailSlider,
                valueLabel: imageAdjustControls.denoiseDetailValueLabel
            ))
        case .vignette:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.vignetteSlider,
                valueLabel: imageAdjustControls.vignetteValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Midpoint",
                slider: imageAdjustControls.vignetteMidpointSlider,
                valueLabel: imageAdjustControls.vignetteMidpointValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Center X",
                slider: imageAdjustControls.vignetteCenterXSlider,
                valueLabel: imageAdjustControls.vignetteCenterXValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Center Y",
                slider: imageAdjustControls.vignetteCenterYSlider,
                valueLabel: imageAdjustControls.vignetteCenterYValueLabel
            ))
        case .dodgeBurn:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Amount",
                slider: imageAdjustControls.dodgeBurnSlider,
                valueLabel: imageAdjustControls.dodgeBurnValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Range",
                slider: imageAdjustControls.dodgeBurnRangeSlider,
                valueLabel: imageAdjustControls.dodgeBurnRangeValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Softness",
                slider: imageAdjustControls.dodgeBurnSoftnessSlider,
                valueLabel: imageAdjustControls.dodgeBurnSoftnessValueLabel
            ))
        case .optics:
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Distortion",
                slider: imageAdjustControls.distortionSlider,
                valueLabel: imageAdjustControls.distortionValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Chromatic Aberration",
                slider: imageAdjustControls.chromaticAberrationSlider,
                valueLabel: imageAdjustControls.chromaticAberrationValueLabel
            ))
            card.addRow(SettingsRowFactory.sliderRow(
                title: "Defringe Purple",
                slider: imageAdjustControls.defringePurpleSlider,
                valueLabel: imageAdjustControls.defringePurpleValueLabel
            ))
            card.addFinalRow(SettingsRowFactory.sliderRow(
                title: "Defringe Green",
                slider: imageAdjustControls.defringeGreenSlider,
                valueLabel: imageAdjustControls.defringeGreenValueLabel
            ))
        }
    }

    private func refreshImageSectionEditChrome() {
        for section in ImageAdjustSection.allCases {
            imageSectionHeaders[section]?.setSectionEditState(
                edited: imageAdjustSession.isSectionEdited(section),
                bypassed: imageAdjustSession.isSectionBypassed(section),
                animated: true
            )
        }
        updateImageStudioCommitFooter()
    }

    private func updateImageStudioCommitFooter() {
        let geometryActive = imageSurfaceView.hasNonIdentityCrop
            || imageSurfaceView.rotationQuarterTurns != 0
            || imageSurfaceView.flipHorizontal
            || imageSurfaceView.flipVertical
        let developActive = imageAdjustSession.isDirty || geometryActive
        let unsaved = hasUnsavedDevelopChanges
        let selectionDirty = imageSelectionSession.hasSelection
        let batchExport = imageBatchSelection.isActive
        let show = activeMediaKind == .image
            && currentMediaURL != nil
            && playbackLibraryOverlay == .closed
            && !isImageCropMode
        imageStudioCommitFooter.isHidden = !show
        imageStudioCommitFooter.setShowsUnsavedCommit(unsaved)
        imageStudioCommitFooter.setShowsReset(developActive || selectionDirty)
        imageStudioCommitFooter.setShowsBatchExport(batchExport)
        imageStudioCommitFooter.savePresetButton.isEnabled = !imageAdjustSession.effectiveParameters.isIdentity
        let height: CGFloat
        if !show {
            height = 0
        } else if unsaved && (developActive || selectionDirty) {
            height = ImageStudioCommitFooter.preferredHeightFull
        } else if unsaved || developActive || selectionDirty {
            height = ImageStudioCommitFooter.preferredHeightUnsaved
        } else {
            height = ImageStudioCommitFooter.preferredHeightActionsOnly
        }
        let resolvedHeight = batchExport && show
            ? height + ImageStudioCommitFooter.batchExportRowHeight
            : height
        imageStudioCommitFooterHeightConstraint?.constant = resolvedHeight
        if show {
            LaughTheme.applySettingsAccentChrome(in: imageStudioCommitFooter)
        }
        updateSettingsContentBottomInset()
    }

    private var hasUnsavedDevelopChanges: Bool {
        guard activeMediaKind == .image else { return false }
        // Batch auto-stamps mixed looks; sliders stay on the shared wet recipe.
        if isBatchEditingMode { return !imageAdjustSession.isSectionBypassEmpty }
        if !imageAdjustSession.isSectionBypassEmpty { return true }
        return currentDevelopSnapshot() != developSavedBaseline
    }

    private var hasAnyUnsavedDevelopWorking: Bool {
        if hasUnsavedDevelopChanges { return true }
        return !developWorkingByPath.isEmpty
    }

    private func currentDevelopSnapshot() -> ImageDevelopEdit {
        ImageDevelopEdit(
            parameters: imageAdjustSession.rawParameters,
            rotationQuarterTurns: imageSurfaceView.rotationQuarterTurns,
            flipHorizontal: imageSurfaceView.flipHorizontal,
            flipVertical: imageSurfaceView.flipVertical,
            cropNormalized: imageSurfaceView.appliedCropNormalized,
            straightenRadians: imageSurfaceView.appliedStraightenRadians
        )
    }

    private func normalizedDevelopPath(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    /// Park live edits for the open still so carousel browsing never needs a modal.
    private func stashDevelopWorkingForCurrentIfNeeded() {
        guard activeMediaKind == .image, let url = currentMediaURL else { return }
        if isBatchEditingMode { return }
        let path = normalizedDevelopPath(url)
        let snap = currentDevelopSnapshot()
        if snap != developSavedBaseline || !imageAdjustSession.isSectionBypassEmpty {
            developWorkingByPath[path] = snap
        } else {
            developWorkingByPath.removeValue(forKey: path)
        }
        developLiveDocument = snap
    }

    /// Load working copy or saved document into the live session. Geometry applied after pixels land.
    /// On the Batch tab, keep the shared look on the sliders and only swap this still’s crop/rotation.
    private func applyDevelopDocument(for url: URL) {
        let path = normalizedDevelopPath(url)
        let saved = ImageDevelopEditStore.edit(forPath: path) ?? .identity
        let owned = developWorkingByPath[path] ?? saved
        let keepBatchLook = isBatchEditingMode
        let parameters = keepBatchLook ? imageAdjustSession.rawParameters : owned.parameters
        developSavedBaseline = saved
        developLiveDocument = ImageDevelopEdit(
            parameters: parameters,
            rotationQuarterTurns: owned.rotationQuarterTurns,
            flipHorizontal: owned.flipHorizontal,
            flipVertical: owned.flipVertical,
            cropNormalized: owned.cropNormalized?.cgRect,
            straightenRadians: CGFloat(owned.straightenRadians)
        )
        suppressBatchLookPropagate = true
        imageAdjustSession.apply(parameters, quality: .full, clearBypasses: true)
        suppressBatchLookPropagate = false
    }

    /// Leaving Batch → Info/Edits: sliders become this still’s own document again.
    private func reloadOpenImageDevelopForSingleEdit() {
        guard activeMediaKind == .image, let url = currentMediaURL else { return }
        applyDevelopDocument(for: url)
        restoreDevelopGeometryFromBaseline()
        applyOpenImageAdjustPresentation()
        updateImageStudioCommitFooter()
        refreshFilmstripDevelopMarks()
    }

    /// While the Batch tab is selected, right-rail develop params stamp onto every selected still.
    private var isBatchEditingMode: Bool {
        imageBatchSelection.isActive && leftImageInfoSheet.selectedTab == .batch
    }

    /// Fade the right-rail content out, stamp Batch looks, then fade back in.
    private func runBatchSidebarEnterWork(_ work: @escaping () -> Void) {
        batchSidebarFadeGeneration += 1
        let generation = batchSidebarFadeGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.settingsScrollClipHost.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.batchSidebarFadeGeneration == generation else { return }
            work()
            guard self.batchSidebarFadeGeneration == generation else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.settingsScrollClipHost.animator().alphaValue = 1
            }
        })
    }

    private func endBatchSidebarContentFade() {
        batchSidebarFadeGeneration += 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.settingsScrollClipHost.animator().alphaValue = 1
        }
    }

    /// Snapshot each still’s look when it joins the batch (dry = that look, wet = current right-rail recipe).
    private func captureBatchDryBasesIfNeeded() {
        let urls = imageBatchSelection.orderedURLs
        let keep = Set(urls.map(normalizedDevelopPath))
        for url in urls {
            let path = normalizedDevelopPath(url)
            if batchDryParamsByPath[path] == nil {
                batchDryParamsByPath[path] = developWorkingByPath[path]?.parameters
                    ?? ImageDevelopEditStore.edit(forPath: path)?.parameters
                    ?? .identity
            }
            if batchMixByPath[path] == nil {
                batchMixByPath[path] = 1
            }
        }
        batchDryParamsByPath = batchDryParamsByPath.filter { keep.contains($0.key) }
        batchMixByPath = batchMixByPath.filter { keep.contains($0.key) }
    }

    /// Keep the live batch (membership + wet look + Dry/Wet) across quit, not only flattened singles.
    private func persistActiveBatchSession(immediate: Bool = false) {
        persistBatchSessionWork?.cancel()
        persistBatchSessionWork = nil
        let write = { [weak self] in
            guard let self else { return }
            guard self.imageBatchSelection.isActive else {
                ImageBatchSessionStore.clear()
                return
            }
            ImageBatchSessionStore.save(
                ImageBatchSessionRecord(
                    orderedPaths: self.imageBatchSelection.orderedURLs.map(self.normalizedDevelopPath),
                    wetParameters: self.imageAdjustSession.rawParameters,
                    mixByPath: self.batchMixByPath,
                    dryByPath: self.batchDryParamsByPath
                )
            )
        }
        if immediate {
            write()
            return
        }
        let work = DispatchWorkItem(block: write)
        persistBatchSessionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Reopen: if this folder still holds the last batch, restore set + mix + shared look.
    private func restorePersistedBatchSessionIfNeeded() {
        guard !imageBatchSelection.isActive else { return }
        guard let record = ImageBatchSessionStore.load() else { return }
        let siblingPaths = Set(imageFolderSiblings.map { normalizedDevelopPath($0.url) })
        let surviving = record.orderedPaths.filter { path in
            siblingPaths.contains(path) && FileManager.default.fileExists(atPath: path)
        }
        guard surviving.count >= 2 else { return }

        let urls = surviving.map { URL(fileURLWithPath: $0) }
        imageBatchSelection.replace(
            with: urls,
            preferredOrder: imageFolderSiblings.map(\.url)
        )
        batchDryParamsByPath = record.dryByPath.filter { surviving.contains($0.key) }
        batchMixByPath = record.mixByPath.filter { surviving.contains($0.key) }
        captureBatchDryBasesIfNeeded()

        suppressBatchLookPropagate = true
        imageAdjustSession.apply(record.wetParameters, quality: .full, clearBypasses: true)
        suppressBatchLookPropagate = false

        syncFilmstripBatchChrome()
        refreshBatchCatalogUI(preferBatchTab: true)
        persistActiveBatchSession(immediate: true)
    }

    private func openImageAdjustPresentationParameters() -> ImageAdjustParameters {
        if imageAdjustSession.isShowingBefore { return .identity }
        let wet = imageAdjustSession.effectiveParameters
        guard isBatchEditingMode, let url = currentMediaURL else { return wet }
        let path = normalizedDevelopPath(url)
        guard imageBatchSelection.pathSet.contains(path) else { return wet }
        return ImageAdjustParameters.mixed(
            from: batchDryParamsByPath[path] ?? .identity,
            to: wet,
            amount: batchMixByPath[path] ?? 1
        )
    }

    private func applyOpenImageAdjustPresentation(quality: ImageAdjustRenderQuality = .full) {
        imageSurfaceView.setAdjustParameters(openImageAdjustPresentationParameters(), quality: quality)
    }

    private func handleBatchMixChange(url: URL, amount: Double, commit: Bool) {
        let path = normalizedDevelopPath(url)
        guard imageBatchSelection.pathSet.contains(path) else { return }
        batchMixByPath[path] = min(1, max(0, amount))
        let isOpenStill = currentMediaURL?.standardizedFileURL == url.standardizedFileURL
        if isOpenStill {
            applyOpenImageAdjustPresentation(quality: commit ? .full : .preview)
        }
        guard commit else { return }
        persistActiveBatchSession(immediate: true)
        stampBatchLook(toPaths: [path], refreshCatalogs: false)
        if isOpenStill {
            applyOpenImageAdjustPresentation(quality: .full)
        }
    }

    private func propagateDevelopParamsToBatchIfNeeded(immediate: Bool = false) {
        guard !suppressBatchLookPropagate, isBatchEditingMode else { return }
        captureBatchDryBasesIfNeeded()
        let paths = imageBatchSelection.orderedURLs.map(normalizedDevelopPath)
        guard !paths.isEmpty else { return }
        stampBatchLookWork?.cancel()
        stampBatchLookWork = nil
        let run = { [weak self] in
            guard let self else { return }
            self.stampBatchLook(toPaths: paths, refreshCatalogs: immediate)
            self.applyOpenImageAdjustPresentation()
        }
        if immediate {
            run()
            return
        }
        let work = DispatchWorkItem(block: run)
        stampBatchLookWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    /// Writes mixed batch looks into saved documents for `paths` only.
    private func stampBatchLook(toPaths paths: [String], refreshCatalogs: Bool = true) {
        guard !paths.isEmpty else { return }
        let parameters = imageAdjustSession.rawParameters
        _ = ImageBatchLookApply.apply(
            parameters: parameters,
            toPaths: paths,
            dryByPath: batchDryParamsByPath,
            mixByPath: batchMixByPath
        )
        for path in paths {
            developWorkingByPath.removeValue(forKey: path)
        }
        if let current = currentMediaURL,
           imageBatchSelection.pathSet.contains(normalizedDevelopPath(current)) {
            let saved = ImageDevelopEditStore.edit(forPath: normalizedDevelopPath(current)) ?? .identity
            developSavedBaseline = saved
            developLiveDocument = ImageDevelopEdit(
                parameters: parameters,
                rotationQuarterTurns: imageSurfaceView.rotationQuarterTurns,
                flipHorizontal: imageSurfaceView.flipHorizontal,
                flipVertical: imageSurfaceView.flipVertical,
                cropNormalized: imageSurfaceView.appliedCropNormalized,
                straightenRadians: imageSurfaceView.appliedStraightenRadians
            )
        }
        if refreshCatalogs {
            refreshFilmstripDevelopMarks()
        }
        persistActiveBatchSession(immediate: refreshCatalogs)
    }

    private func restoreDevelopGeometryFromBaseline() {
        let edit = developLiveDocument
        imageSurfaceView.applyDevelopGeometry(
            rotationQuarterTurns: edit.rotationQuarterTurns,
            flipHorizontal: edit.flipHorizontal,
            flipVertical: edit.flipVertical,
            cropNormalized: edit.cropNormalized?.cgRect,
            straightenRadians: CGFloat(edit.straightenRadians)
        )
    }

    @discardableResult
    private func saveDevelopEdit(for url: URL? = nil) -> Bool {
        guard let url = url ?? currentMediaURL else { return false }
        let path = normalizedDevelopPath(url)
        let edit: ImageDevelopEdit
        if url.standardizedFileURL == currentMediaURL?.standardizedFileURL {
            edit = currentDevelopSnapshot()
            imageAdjustSession.apply(edit.parameters, quality: .full, clearBypasses: true)
            developSavedBaseline = edit
            developLiveDocument = edit
        } else if let working = developWorkingByPath[path] {
            edit = working
        } else {
            return false
        }
        ImageDevelopEditStore.save(edit, forPath: path)
        developWorkingByPath.removeValue(forKey: path)
        updateImageStudioCommitFooter()
        refreshFilmstripDevelopMarks()
        refreshEditsCatalogUI()
        return true
    }

    private func saveAllUnsavedDevelopEdits() {
        stashDevelopWorkingForCurrentIfNeeded()
        let paths = Array(developWorkingByPath.keys)
        for path in paths {
            guard let edit = developWorkingByPath[path] else { continue }
            ImageDevelopEditStore.save(edit, forPath: path)
            developWorkingByPath.removeValue(forKey: path)
            if currentMediaURL.map(normalizedDevelopPath) == path {
                developSavedBaseline = edit
                developLiveDocument = edit
            }
        }
        updateImageStudioCommitFooter()
        refreshFilmstripDevelopMarks()
        refreshEditsCatalogUI()
    }

    private func discardDevelopToBaseline() {
        if let url = currentMediaURL {
            developWorkingByPath.removeValue(forKey: normalizedDevelopPath(url))
        }
        developLiveDocument = developSavedBaseline
        imageAdjustSession.apply(developSavedBaseline.parameters, quality: .full, clearBypasses: true)
        restoreDevelopGeometryFromBaseline()
        updateImageStudioCommitFooter()
        refreshFilmstripDevelopMarks()
        refreshEditsCatalogUI()
    }

    private enum DevelopQuitChoice {
        case saveAll
        case discardAll
        case cancel
    }

    /// Quit only — browsing never prompts. Returns false if cancelled.
    func confirmQuitWithDirtyDevelopIfNeeded() -> Bool {
        stashDevelopWorkingForCurrentIfNeeded()
        persistActiveBatchSession(immediate: true)
        guard hasAnyUnsavedDevelopWorking else { return true }
        switch presentDevelopQuitAlert() {
        case .cancel:
            return false
        case .saveAll:
            saveAllUnsavedDevelopEdits()
            return true
        case .discardAll:
            developWorkingByPath.removeAll()
            if activeMediaKind == .image {
                discardDevelopToBaseline()
            }
            return true
        }
    }

    private func presentDevelopQuitAlert() -> DevelopQuitChoice {
        let count = developWorkingByPath.count
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save develop edits before quitting?"
        alert.informativeText = count <= 1
            ? "You have unsaved photo edits in Laugh. Save them, discard them, or cancel."
            : "You have unsaved edits on \(count) photos. Save all, discard all, or cancel."
        alert.addButton(withTitle: "Save All")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .saveAll
        case .alertSecondButtonReturn:
            return .discardAll
        default:
            return .cancel
        }
    }

    private func refreshFilmstripDevelopMarks(syncEditsCatalog: Bool = true) {
        guard activeMediaKind == .image else {
            imageFolderCarousel.setDevelopMarks([:])
            return
        }
        let edited = ImageDevelopEditStore.editedPaths()
        var marks: [URL: FilmstripDevelopMark] = [:]
        for file in imageFolderSiblings {
            let path = file.url.standardizedFileURL.path
            let unsaved = developWorkingByPath[path] != nil
                || (file.url.standardizedFileURL == currentMediaURL?.standardizedFileURL && hasUnsavedDevelopChanges)
            if unsaved {
                marks[file.url] = .dirty
            } else if edited.contains(path) {
                marks[file.url] = .saved
            }
        }
        imageFolderCarousel.setDevelopMarks(marks)
        if syncEditsCatalog {
            refreshEditsCatalogUI()
        }
    }

    @objc private func imageStudioSaveDevelopPressed() {
        _ = saveDevelopEdit()
    }

    @objc private func imageStudioDiscardDevelopPressed() {
        discardDevelopToBaseline()
    }

    private func folderDevelopCatalogURLs() -> [URL] {
        imageFolderSiblings.compactMap { file in
            let path = file.url.standardizedFileURL.path
            if imageBatchSelection.isActive, imageBatchSelection.pathSet.contains(path) {
                return nil
            }
            let isUnsaved: Bool
            if file.url.standardizedFileURL == currentMediaURL?.standardizedFileURL {
                isUnsaved = hasUnsavedDevelopChanges || developWorkingByPath[path] != nil
            } else {
                isUnsaved = developWorkingByPath[path] != nil
            }
            let isSaved = ImageDevelopEditStore.hasEdit(forPath: path)
            return (isUnsaved || isSaved) ? file.url : nil
        }
    }

    private func clearDevelopEdit(for url: URL) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear saved look?"
        alert.informativeText = "Remove the develop look for “\(url.lastPathComponent)”. The original file is unchanged."
        alert.addButton(withTitle: "Clear Look")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        applyClearedDevelopEdits(urls: [url])
    }

    private func clearAllDevelopEditsInFolder() {
        let urls = folderDevelopCatalogURLs()
        guard !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear all looks?"
        alert.informativeText = urls.count == 1
            ? "Remove the develop look for “\(urls[0].lastPathComponent)”. Original files are unchanged."
            : "Remove saved and unsaved develop looks for \(urls.count) photos in this folder. Original files are unchanged."
        alert.addButton(withTitle: "Clear All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        applyClearedDevelopEdits(urls: urls)
    }

    private func applyClearedDevelopEdits(urls: [URL]) {
        let paths = urls.map(normalizedDevelopPath)
        ImageDevelopEditStore.removeMany(forPaths: paths)
        for path in paths {
            developWorkingByPath.removeValue(forKey: path)
        }
        if let current = currentMediaURL,
           paths.contains(normalizedDevelopPath(current)) {
            developSavedBaseline = .identity
            developLiveDocument = .identity
            imageAdjustSession.resetAll()
            imageSurfaceView.applyDevelopGeometry(
                rotationQuarterTurns: 0,
                flipHorizontal: false,
                flipVertical: false,
                cropNormalized: nil,
                straightenRadians: 0
            )
            applyOpenImageAdjustPresentation()
        }
        updateImageStudioCommitFooter()
        refreshFilmstripDevelopMarks()
        updateImageZoomPercentLabel()
    }

    @objc private func imageStudioResetAllPressed() {
        // Reset live develop toward identity (becomes unsaved if a saved look remains).
        // Crop / straighten / rotate / flip stay with their own Cancel — not cleared here.
        imageAdjustSession.resetAll()
        imageSelectionSession.resetAll()
        imageSurfaceView.setSelectionPreview(mask: nil, displayMode: .none, refine: .identity, quality: .full)
        refreshSubjectSelectChrome()
        updateImageStudioCommitFooter()
        refreshFilmstripDevelopMarks()
        updateImageZoomPercentLabel()
    }

    /// Look written for one still. The open photo uses the live session (dirty OK).
    /// A batch member uses that still’s Dry/Wet mix and its own crop / rotation.
    private func developEditForExport(of url: URL) -> ImageDevelopEdit {
        let path = normalizedDevelopPath(url)
        let saved = ImageDevelopEditStore.edit(forPath: path) ?? .identity
        let owned = developWorkingByPath[path] ?? saved
        let isOpen = currentMediaURL.map { normalizedDevelopPath($0) == path } ?? false
        let geometry = isOpen ? currentDevelopSnapshot() : owned

        let parameters: ImageAdjustParameters
        if imageBatchSelection.isActive, imageBatchSelection.pathSet.contains(path) {
            parameters = ImageAdjustParameters.mixed(
                from: batchDryParamsByPath[path] ?? owned.parameters,
                to: imageAdjustSession.effectiveParameters,
                amount: batchMixByPath[path] ?? 1
            )
        } else if isOpen {
            parameters = imageAdjustSession.effectiveParameters
        } else {
            parameters = owned.parameters
        }

        return ImageDevelopEdit(
            parameters: parameters,
            rotationQuarterTurns: geometry.rotationQuarterTurns,
            flipHorizontal: geometry.flipHorizontal,
            flipVertical: geometry.flipVertical,
            cropNormalized: geometry.cropNormalized?.cgRect,
            straightenRadians: CGFloat(geometry.straightenRadians)
        )
    }

    @objc private func imageStudioExportPressed() {
        guard activeMediaKind == .image, let source = currentMediaURL else { return }
        guard let window = view.window else { return }
        let edit = developEditForExport(of: source)
        let pixelSize = ImageExportWriter.geometryPixelSize(
            sourceURL: source,
            quarterTurns: edit.rotationQuarterTurns,
            cropNormalized: edit.cropNormalized?.cgRect,
            straightenRadians: CGFloat(edit.straightenRadians),
            flipHorizontal: edit.flipHorizontal,
            flipVertical: edit.flipVertical
        ) ?? CGSize(width: 1920, height: 1080)

        let sheet = ImageExportOptionsSheetController(sourcePixelSize: pixelSize)
        imageExportOptionsSheet = sheet
        sheet.onCancel = { [weak self] in
            self?.imageExportOptionsSheet = nil
        }
        sheet.onContinue = { [weak self] options in
            self?.imageExportOptionsSheet = nil
            self?.presentImageExportSavePanel(source: source, options: options, edit: edit)
        }
        sheet.present(asSheetOn: window)
    }

    @objc private func imageStudioBatchExportPressed() {
        guard activeMediaKind == .image, imageBatchSelection.isActive else { return }
        guard let window = view.window else { return }
        let reference = currentMediaURL ?? imageBatchSelection.orderedURLs[0]
        let edit = developEditForExport(of: reference)
        let pixelSize = ImageExportWriter.geometryPixelSize(
            sourceURL: reference,
            quarterTurns: edit.rotationQuarterTurns,
            cropNormalized: edit.cropNormalized?.cgRect,
            straightenRadians: CGFloat(edit.straightenRadians),
            flipHorizontal: edit.flipHorizontal,
            flipVertical: edit.flipVertical
        ) ?? CGSize(width: 1920, height: 1080)
        let count = imageBatchSelection.count
        let sheet = ImageExportOptionsSheetController(
            sourcePixelSize: pixelSize,
            title: "Export Batch",
            continueTitle: "Choose Folder…",
            note: "Writes a new file for each of the \(count) photos. Originals stay unchanged."
        )
        imageExportOptionsSheet = sheet
        sheet.onCancel = { [weak self] in
            self?.imageExportOptionsSheet = nil
        }
        sheet.onContinue = { [weak self] options in
            self?.imageExportOptionsSheet = nil
            self?.presentBatchExportFolderPanel(options: options)
        }
        sheet.present(asSheetOn: window)
    }

    private func presentImageExportSavePanel(
        source: URL,
        options: ImageExportOptions,
        edit: ImageDevelopEdit
    ) {
        guard let window = view.window else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [options.format.utType]
        panel.nameFieldStringValue = ImageExportWriter.suggestedFileName(for: source, format: options.format)
        panel.title = "Export Image"
        panel.message = "Writes a new file. The original stays unchanged."
        panel.prompt = "Export"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let dest = panel.url else { return }
            var finalURL = dest
            let expectedExt = options.format.pathExtension
            if finalURL.pathExtension.lowercased() != expectedExt {
                finalURL = finalURL.deletingPathExtension().appendingPathExtension(expectedExt)
            }
            self?.performImageExport(source: source, destination: finalURL, edit: edit, exportOptions: options)
        }
    }

    private func presentBatchExportFolderPanel(options: ImageExportOptions) {
        guard let window = view.window else { return }
        let urls = imageBatchSelection.orderedURLs
        guard urls.count >= 2 else { return }
        let jobs: [(source: URL, edit: ImageDevelopEdit)] = urls.map { url in
            (url, developEditForExport(of: url))
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export"
        panel.title = "Export Batch"
        panel.message = "Choose a folder. Each photo is written as a new file."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            self?.performBatchImageExport(jobs: jobs, folder: folder, exportOptions: options)
        }
    }

    private func performImageExport(
        source: URL,
        destination: URL,
        edit: ImageDevelopEdit,
        exportOptions: ImageExportOptions
    ) {
        if destination.standardizedFileURL == source.standardizedFileURL {
            presentImageExportAlert(title: "Choose a new file", message: "Export never overwrites the original.")
            return
        }
        setImageExportButtonsEnabled(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = Self.renderExportImage(source: source, edit: edit, exportOptions: exportOptions)
            var writeError: Error?
            if let image {
                do {
                    try ImageExportWriter.write(image, to: destination, options: exportOptions)
                } catch {
                    writeError = error
                }
            }
            DispatchQueue.main.async {
                self?.setImageExportButtonsEnabled(true)
                if image == nil {
                    self?.presentImageExportAlert(title: "Export failed", message: "Could not render the edited image.")
                } else if let writeError {
                    self?.presentImageExportAlert(title: "Export failed", message: writeError.localizedDescription)
                }
            }
        }
    }

    private func performBatchImageExport(
        jobs: [(source: URL, edit: ImageDevelopEdit)],
        folder: URL,
        exportOptions: ImageExportOptions
    ) {
        var reserved = Set<String>()
        var planned: [(source: URL, destination: URL, edit: ImageDevelopEdit)] = []
        for job in jobs {
            guard let destination = ImageExportWriter.uniqueExportURL(
                for: job.source,
                in: folder,
                format: exportOptions.format,
                reserved: reserved
            ) else { continue }
            reserved.insert(destination.standardizedFileURL.path)
            planned.append((job.source, destination, job.edit))
        }
        guard !planned.isEmpty else {
            presentImageExportAlert(title: "Export failed", message: "Could not choose file names that leave the originals untouched.")
            return
        }
        setImageExportButtonsEnabled(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var written = 0
            var failed = 0
            for job in planned {
                guard let image = Self.renderExportImage(
                    source: job.source,
                    edit: job.edit,
                    exportOptions: exportOptions
                ) else {
                    failed += 1
                    continue
                }
                do {
                    try ImageExportWriter.write(image, to: job.destination, options: exportOptions)
                    written += 1
                } catch {
                    failed += 1
                }
            }
            DispatchQueue.main.async {
                self?.setImageExportButtonsEnabled(true)
                if written == 0 {
                    self?.presentImageExportAlert(
                        title: "Export failed",
                        message: "Could not write the batch."
                    )
                } else if failed > 0 {
                    self?.presentImageExportAlert(
                        title: "Export finished",
                        message: "Wrote \(written) of \(written + failed) photos. \(failed) could not be written."
                    )
                }
            }
        }
    }

    private func setImageExportButtonsEnabled(_ enabled: Bool) {
        imageStudioCommitFooter.exportButton.isEnabled = enabled
        imageStudioCommitFooter.batchExportButton.isEnabled = enabled
    }

    private static func renderExportImage(
        source: URL,
        edit: ImageDevelopEdit,
        exportOptions: ImageExportOptions
    ) -> CGImage? {
        ImageExportWriter.renderCGImage(
            sourceURL: source,
            parameters: edit.parameters,
            quarterTurns: edit.rotationQuarterTurns,
            cropNormalized: edit.cropNormalized?.cgRect,
            straightenRadians: CGFloat(edit.straightenRadians),
            flipHorizontal: edit.flipHorizontal,
            flipVertical: edit.flipVertical,
            exportOptions: exportOptions
        )
    }

    private func presentImageExportAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if let window = view.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    @objc private func imageStudioSavePresetPressed() {
        let parameters = imageAdjustSession.effectiveParameters
        guard !parameters.isIdentity else { return }

        let alert = NSAlert()
        alert.messageText = "Save Preset"
        alert.informativeText = "Name this look. It will appear on the Presets tab."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(string: "My Look")
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        field.placeholderString = "Preset name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let present: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            ImageUserPresetStore.save(name: field.stringValue, parameters: parameters)
            self?.refreshImageSavedPresetsSection()
        }
        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: present)
        } else {
            present(alert.runModal())
        }
    }

    private func refreshImageSavedPresetsSection() {
        imageSavedPresetsHost.arrangedSubviews.forEach {
            imageSavedPresetsHost.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let saved = ImageUserPresetStore.all()
        imageSavedPresetsHost.isHidden = saved.isEmpty
        guard !saved.isEmpty else { return }

        let (block, _) = SettingsSectionBuilder.sectionBlock(
            title: "Saved",
            symbolName: "bookmark.fill",
            accentIndex: imageFitTabView.arrangedSubviews.count,
            isFirst: false,
            configure: { card in
                card.addFinalRow(SettingsRowFactory.fullWidthRow(self.makeImageUserPresetGrid(presets: saved)))
            }
        )
        imageSavedPresetsHost.addArrangedSubview(block)
        block.widthAnchor.constraint(equalTo: imageSavedPresetsHost.widthAnchor).isActive = true
        LaughTheme.applySettingsAccentChrome(in: imageSavedPresetsHost)
    }

    private func makeImageUserPresetGrid(presets: [ImageUserPreset]) -> NSView {
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 6
        grid.translatesAutoresizingMaskIntoConstraints = false

        let columns = 2
        var row: NSStackView?
        for (index, preset) in presets.enumerated() {
            if index % columns == 0 {
                row = NSStackView()
                row?.orientation = .horizontal
                row?.alignment = .centerY
                row?.spacing = 6
                row?.distribution = .fillEqually
                row?.translatesAutoresizingMaskIntoConstraints = false
                if let row {
                    grid.addArrangedSubview(row)
                    row.leadingAnchor.constraint(equalTo: grid.leadingAnchor).isActive = true
                    row.trailingAnchor.constraint(equalTo: grid.trailingAnchor).isActive = true
                }
            }
            let button = NSButton(title: preset.name, target: self, action: #selector(imageUserPresetPressed(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.identifier = NSUserInterfaceItemIdentifier(preset.id.uuidString)
            button.toolTip = "Apply \(preset.name)"
            row?.addArrangedSubview(button)
        }
        if let row, presets.count % columns == 1 {
            let spacer = NSView()
            spacer.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(spacer)
        }
        return grid
    }

    @objc private func imageUserPresetPressed(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let id = UUID(uuidString: raw),
              let preset = ImageUserPresetStore.all().first(where: { $0.id == id }) else { return }
        imageAdjustSession.apply(preset.parameters)
    }

    private func makeImagePresetGrid(presets: [ImageAdjustPreset]) -> NSView {
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 6
        grid.translatesAutoresizingMaskIntoConstraints = false

        let columns = 2
        var row: NSStackView?
        for (index, preset) in presets.enumerated() {
            if index % columns == 0 {
                row = NSStackView()
                row?.orientation = .horizontal
                row?.alignment = .centerY
                row?.spacing = 6
                row?.distribution = .fillEqually
                row?.translatesAutoresizingMaskIntoConstraints = false
                if let row {
                    grid.addArrangedSubview(row)
                    row.leadingAnchor.constraint(equalTo: grid.leadingAnchor).isActive = true
                    row.trailingAnchor.constraint(equalTo: grid.trailingAnchor).isActive = true
                }
            }
            let button = makeImagePresetButton(preset)
            row?.addArrangedSubview(button)
        }
        // Pad last row so a single button doesn't stretch full width oddly.
        if let row, presets.count % columns == 1 {
            let spacer = NSView()
            spacer.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(spacer)
        }
        return grid
    }

    private func makeImagePresetButton(_ preset: ImageAdjustPreset) -> NSButton {
        let button = NSButton(title: preset.title, target: self, action: #selector(imagePresetPressed(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.imagePosition = .imageLeading
        button.identifier = NSUserInterfaceItemIdentifier(preset.title)
        if #available(macOS 11.0, *) {
            button.image = NSImage(systemSymbolName: preset.symbolName, accessibilityDescription: preset.title)
            button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        }
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.toolTip = "Apply \(preset.title) look"
        return button
    }

    @objc private func imagePresetPressed(_ sender: NSButton) {
        let title = sender.identifier?.rawValue ?? sender.title
        guard let preset = ImageAdjustPreset.allCases.first(where: { $0.title == title }) else { return }
        imageAdjustSession.apply(preset.parameters)
    }

    private func makeSettingsSubtitleTrackBlock(
        title: String,
        toggle: CompactTealToggle,
        popUp: NSPopUpButton
    ) -> NSView {
        toggle.setAccessibilityLabel("\(title) subtitles")
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(SettingsRowFactory.toggleRow(title: title, control: toggle))
        popUp.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(popUp)
        popUp.leadingAnchor.constraint(equalTo: column.leadingAnchor).isActive = true
        popUp.trailingAnchor.constraint(equalTo: column.trailingAnchor).isActive = true
        return SettingsRowFactory.fullWidthRow(column)
    }

    private func makeSettingsSubtitleTrackRow(
        enableSwitch: CompactTealToggle,
        title: String,
        popUp: NSPopUpButton
    ) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        enableSwitch.setAccessibilityLabel("\(title) subtitles")

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        popUp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        popUp.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        enableSwitch.setContentHuggingPriority(.required, for: .horizontal)
        enableSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addArrangedSubview(label)
        row.addArrangedSubview(popUp)
        row.addArrangedSubview(enableSwitch)

        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor)
        ])
        return wrapper
    }

    private func makeSettingsSliderRow(title: String, slider: NSSlider, valueLabel: NSTextField) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.required, for: .horizontal)
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        row.addArrangedSubview(slider)
        row.addArrangedSubview(valueLabel)
        return row
    }

    private func makeSettingsColorRow(title: String, well: NSColorWell) -> NSView {
        makeSettingsLabeledRow(title: title, control: well)
    }

    private func fetchMpvSubtitleTracks() async -> [SubtitleTrackInfo] {
        let controller = alternateBackend
        let delaysSec: [Double] = [0, 0.15, 0.4]
        for delay in delaysSec {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            let tracks = await Task.detached {
                controller.subtitleTracks()
            }.value
            if !tracks.isEmpty { return tracks }
        }
        return await Task.detached { controller.subtitleTracks() }.value
    }

    private func mergeCompanionSubtitleTracks(with tracks: [SubtitleTrackInfo]) -> [SubtitleTrackInfo] {
        let existingPaths = Set(tracks.compactMap { track -> String? in
            switch track.backendID {
            case .externalMpv(_, let path), .companionSidecar(let path):
                return CompanionSubtitleDiscovery.normalizePath(path)
            case .avFoundation, .mpv, .embeddedBitmapOverlay:
                return nil
            }
        })
        let companionsToAdd = cachedDiscoveredCompanions.filter {
            !existingPaths.contains(CompanionSubtitleDiscovery.normalizePath($0.url.path))
        }
        var merged = tracks
        if !companionsToAdd.isEmpty {
            merged += CompanionSubtitleDiscovery.subtitleTracks(
                from: companionsToAdd,
                startingDisplayIndex: merged.count
            )
        }
        let withoutDupCompanions = merged.filter { track in
            guard case .companionSidecar(let path) = track.backendID else { return true }
            let normalized = CompanionSubtitleDiscovery.normalizePath(path)
            return !merged.contains { other in
                guard case .externalMpv(_, let otherPath) = other.backendID else { return false }
                return CompanionSubtitleDiscovery.normalizePath(otherPath) == normalized
            }
        }
        return finalizeSubtitleTracksForUI(withoutDupCompanions)
    }

    private func currentSubtitlePlaybackSession() -> SubtitlePlaybackSession {
        if mpvBackendActive {
            return .directMpv
        }
        if bitmapOverlayActive || !cachedBitmapProbeTracks.isEmpty {
            return .remuxWithBitmapOverlay
        }
        return .remuxText
    }

    /// Only tracks the open engine can actually paint — remux hides ASS/PGS until overlay is up, etc.
    private func finalizeSubtitleTracksForUI(_ tracks: [SubtitleTrackInfo]) -> [SubtitleTrackInfo] {
        SubtitleTrackPlayability.playableTracks(tracks, session: currentSubtitlePlaybackSession())
    }

    private func resolvedPlayableSubtitleTrack(_ track: SubtitleTrackInfo) -> SubtitleTrackInfo {
        guard case .companionSidecar(let path) = track.backendID else { return track }
        let normalized = CompanionSubtitleDiscovery.normalizePath(path)
        if let external = cachedSubtitleTracks.first(where: { candidate in
            guard case .externalMpv(_, let candidatePath) = candidate.backendID else { return false }
            return CompanionSubtitleDiscovery.normalizePath(candidatePath) == normalized
        }) {
            return external
        }
        return track
    }

    private func resolvedSubtitleTracksForUI() -> [SubtitleTrackInfo] {
        if let sourceURL = playbackSourceURL ?? currentMediaURL {
            cachedDiscoveredCompanions = CompanionSubtitleDiscovery.discover(for: sourceURL)
                + hlsStreamSubtitleCompanions
        }
        return mergeCompanionSubtitleTracks(with: cachedSubtitleTracks)
    }

    private func isSubtitlePlaybackReady() -> Bool {
        (mpvBackendActive && mpvPlaybackStarted)
            || bitmapOverlayActive
            || !cachedBitmapProbeTracks.isEmpty
            || nativeSubtitlePlayerItem() != nil
    }

    @MainActor
    private func setPrimarySubtitlesEnabled(_ enabled: Bool) {
        primarySubtitlesEnabled = enabled
        subtitlesSettings.primaryEnabledSwitch.applySwitchState(enabled)
        updatePlaybackSubtitleToggle()
    }

    /// Turn on the first discovered track in settings UI unless the user turned subs off for this file.
    @MainActor
    private func applySubtitleUIDefaultIfNeeded(tracks: [SubtitleTrackInfo]) {
        guard !tracks.isEmpty else { return }
        guard !primarySubtitlesEnabled else { return }
        let sourcePath = (playbackSourceURL ?? currentMediaURL)?.standardizedFileURL.path
        guard let sourcePath else { return }
        guard userDisabledSubtitlesForSourcePath != sourcePath else { return }
        setPrimarySubtitlesEnabled(true)
    }

    @MainActor
    private func syncSubtitleTrackPopUpsToCache(allowHeavyProbe: Bool = true) {
        guard activeMediaKind == .video else {
            cachedSubtitleTracks = []
            populateSubtitleTrackPopUps(tracks: [], primarySelected: nil, secondarySelected: nil)
            updateSubtitleControlsAvailability(allowHeavyProbe: false)
            return
        }
        let displayTracks = resolvedSubtitleTracksForUI()
        cachedSubtitleTracks = displayTracks
        applySubtitleUIDefaultIfNeeded(tracks: displayTracks)
        let primarySelected = primarySubtitlesEnabled
            ? SubtitleTrackPlayability.preferredDefault(in: displayTracks)
            : nil
        populateSubtitleTrackPopUps(
            tracks: displayTracks,
            primarySelected: primarySelected,
            secondarySelected: nil
        )
        updateSubtitleControlsAvailability(allowHeavyProbe: allowHeavyProbe && displayTracks.isEmpty)
    }

    @MainActor
    private func applyCachedSubtitleSettingsUI() {
        syncSubtitleTrackPopUpsToCache()
    }

    @MainActor
    private func refreshSubtitleSettings(
        syncPlayback: Bool = true,
        applyAppearance: Bool = true
    ) async {
        guard activeMediaKind == .video else {
            populateSubtitleTrackPopUps(tracks: [], primarySelected: nil, secondarySelected: nil)
            updateSubtitleControlsAvailability()
            return
        }

        var tracks: [SubtitleTrackInfo] = []
        let sourceURL = playbackSourceURL ?? currentMediaURL
        if let sourceURL {
            cachedDiscoveredCompanions = CompanionSubtitleDiscovery.discover(for: sourceURL)
                + hlsStreamSubtitleCompanions
        } else {
            cachedDiscoveredCompanions = []
        }

        if mpvBackendActive, mpvPlaybackStarted {
            tracks = await fetchMpvSubtitleTracks()
            if tracks.isEmpty, !cachedDiscoveredCompanions.isEmpty {
                let controller = alternateBackend
                let companionURLs = cachedDiscoveredCompanions.map(\.url)
                await Task.detached {
                    controller.prepareSubtitleTracks(companionURLs: companionURLs)
                }.value
                tracks = await fetchMpvSubtitleTracks()
            }
            if let sourceURL {
                tracks = tracks.map { CompanionSubtitleDiscovery.enrich($0, mediaURL: sourceURL) }
            }
        } else if bitmapOverlayActive || !cachedBitmapProbeTracks.isEmpty {
            let overlayTracks = await fetchBitmapOverlaySubtitleTracks()
            tracks = overlayTracks.isEmpty ? cachedBitmapProbeTracks : overlayTracks
        } else if let item = nativeSubtitlePlayerItem() {
            do {
                tracks = try await SubtitleTrackCatalog.tracks(from: item.asset)
            } catch {
                tracks = []
            }
            tracks = await nativeTracksWithSourceTitles(tracks, asset: item.asset)
        } else if let url = playbackSourceURL ?? currentMediaURL {
            let asset = AVURLAsset(url: url)
            do {
                tracks = try await SubtitleTrackCatalog.tracks(from: asset)
            } catch {
                tracks = []
            }
        }

        let availableTracks = mergeCompanionSubtitleTracks(with: tracks)
        cachedSubtitleTracks = availableTracks
        let uiSecondaryOn = subtitlesSettings.secondaryEnabledSwitch.isOn
        if availableTracks.isEmpty {
            setPrimarySubtitlesEnabled(false)
            secondarySubtitlesEnabled = false
        } else {
            applySubtitleUIDefaultIfNeeded(tracks: availableTracks)
            let sourcePath = (playbackSourceURL ?? currentMediaURL)?.standardizedFileURL.path
            if let sourcePath, userDisabledSubtitlesForSourcePath == sourcePath {
                setPrimarySubtitlesEnabled(false)
            }
            if mpvBackendActive, mpvPlaybackStarted {
                secondarySubtitlesEnabled = await isSecondarySubtitlesEnabled() || uiSecondaryOn
            } else {
                secondarySubtitlesEnabled = !mpvBackendActive && nativeSubtitlePlayerItem() != nil && uiSecondaryOn
            }
        }

        let primarySelected = primarySubtitlesEnabled
            ? await currentPrimarySubtitleTrack(in: availableTracks)
                ?? SubtitleTrackPlayability.preferredDefault(in: availableTracks)
            : nil
        let secondarySelected = secondarySubtitlesEnabled
            ? await currentSecondarySubtitleTrack(in: availableTracks)
            : nil
        populateSubtitleTrackPopUps(
            tracks: availableTracks,
            primarySelected: primarySelected,
            secondarySelected: secondarySelected
        )
        updateCompanionSubtitlesUI()
        updateSubtitleControlsAvailability()
        maybeTipBitmapSubtitlesOnly(sourceURL: sourceURL, playableTracks: availableTracks)
        if applyAppearance {
            await applySubtitleAppearanceToPlayback()
        }
        if syncPlayback, primarySubtitlesEnabled, isSubtitlePlaybackReady() {
            await syncSubtitleSelectionFromUI(tracks: availableTracks)
        }
        updatePlaybackSubtitleToggle()
    }

    /// Active native item for subtitle track catalog / selection (matches what's playing, not the source MKV).
    private func nativeSubtitlePlayerItem() -> AVPlayerItem? {
        if let item = player.currentItem, isCurrentPlaybackItem(item) {
            return item
        }
        if let item = observedItem, item === player.currentItem {
            return item
        }
        if let item = player.currentItem, committedPlayerItemID == ObjectIdentifier(item) {
            return item
        }
        return nil
    }

    @MainActor
    private func syncSubtitleSelectionFromUI(tracks: [SubtitleTrackInfo]) async {
        guard !tracks.isEmpty else {
            if !mpvBackendActive {
                await applyPrimarySubtitleTrack(nil)
            }
            return
        }
        if primarySubtitlesEnabled {
            let popUpIndex = subtitlesSettings.primaryTrackPopUp.indexOfSelectedItem
            let track: SubtitleTrackInfo?
            if popUpIndex > 0, popUpIndex - 1 < tracks.count {
                track = tracks[popUpIndex - 1]
            } else if let preferredIndex = SubtitleTrackPlayability.preferredDefaultIndex(in: tracks) {
                track = tracks[preferredIndex]
            } else {
                track = tracks.first
            }
            if let track {
                await applyPrimarySubtitleTrack(resolvedPlayableSubtitleTrack(track))
            }
        } else if !mpvBackendActive {
            await applyPrimarySubtitleTrack(nil)
        }
        if (mpvBackendActive && mpvPlaybackStarted) || !mpvBackendActive {
            if secondarySubtitlesEnabled {
                let popUpIndex = subtitlesSettings.secondaryTrackPopUp.indexOfSelectedItem
                let track: SubtitleTrackInfo?
                if popUpIndex > 0, popUpIndex - 1 < tracks.count {
                    track = tracks[popUpIndex - 1]
                } else if tracks.count > 1 {
                    track = tracks[1]
                } else {
                    track = nil
                }
                await applySecondarySubtitleTrack(track)
            } else {
                await applySecondarySubtitleTrack(nil)
            }
        }
    }

    private func updateCompanionSubtitlesUI(allowHeavyProbe: Bool = true) {
        _ = allowHeavyProbe
    }

    @MainActor
    private func isPrimarySubtitlesEnabled() async -> Bool {
        if mpvBackendActive, mpvPlaybackStarted {
            return await Task.detached { [alternateBackend] in
                !alternateBackend.isSubtitleTrackDisabled(secondary: false)
            }.value
        }
        if let item = nativeSubtitlePlayerItem() {
            return !(await NativeSubtitleSelection.isSubtitlesDisabled(for: item))
        }
        return primarySubtitlesEnabled
    }

    @MainActor
    private func isSecondarySubtitlesEnabled() async -> Bool {
        guard mpvBackendActive, mpvPlaybackStarted else { return false }
        return await Task.detached { [alternateBackend] in
            !alternateBackend.isSubtitleTrackDisabled(secondary: true)
        }.value
    }

    @MainActor
    private func currentPrimarySubtitleTrack(in tracks: [SubtitleTrackInfo]) async -> SubtitleTrackInfo? {
        guard primarySubtitlesEnabled, !tracks.isEmpty else { return nil }
        if mpvBackendActive, mpvPlaybackStarted {
            let selectedID = await Task.detached { [alternateBackend] in
                alternateBackend.selectedSubtitleTrackID(secondary: false)
            }.value
            if let selectedID, let match = tracks.first(where: {
                if case .mpv(let id) = $0.backendID { return id == selectedID }
                if case .externalMpv(let id, _) = $0.backendID { return id == selectedID }
                return false
            }) {
                return match
            }
            return NativeDemuxTrackChoice.preferredSubtitle(in: tracks) ?? tracks.first
        }
        if bitmapOverlayActive {
            let selectedID = await Task.detached { [bitmapOverlayController] in
                bitmapOverlayController.selectedSubtitleTrackID(secondary: false)
            }.value
            if let selectedID, let match = tracks.first(where: {
                if case .mpv(let id) = $0.backendID { return id == selectedID }
                return false
            }) {
                return match
            }
            return preferredBitmapTrack(in: tracks) ?? tracks.first
        }
        if let item = nativeSubtitlePlayerItem(),
           let index = await NativeSubtitleSelection.selectedOptionIndex(for: item) {
            if let match = tracks.first(where: {
                if case .avFoundation(let optionIndex) = $0.backendID { return optionIndex == index }
                return false
            }) {
                return match
            }
        }
        return tracks.first
    }

    @MainActor
    private func currentSecondarySubtitleTrack(in tracks: [SubtitleTrackInfo]) async -> SubtitleTrackInfo? {
        guard secondarySubtitlesEnabled, !tracks.isEmpty else { return nil }
        if !mpvBackendActive {
            if let nativeSecondaryTrack, let match = tracks.first(where: { $0.backendID == nativeSecondaryTrack.backendID }) {
                return match
            }
            return tracks.count > 1 ? tracks[1] : nil
        }
        guard mpvPlaybackStarted else { return nil }
        let selectedID = await Task.detached { [alternateBackend] in
            alternateBackend.selectedSubtitleTrackID(secondary: true)
        }.value
        if let selectedID {
            return tracks.first(where: {
                if case .mpv(let id) = $0.backendID { return id == selectedID }
                if case .externalMpv(let id, _) = $0.backendID { return id == selectedID }
                return false
            })
        }
        if tracks.count > 1 { return tracks[1] }
        return nil
    }

    private func populateSubtitleTrackPopUps(
        tracks: [SubtitleTrackInfo],
        primarySelected: SubtitleTrackInfo?,
        secondarySelected: SubtitleTrackInfo?
    ) {
        suppressSubtitlePopUpAction = true
        PlaybackTrace.emit(
            "[DEBUG-subs] menu tracks=\(tracks.count) selected=\(primarySelected?.menuTitle ?? "none") enabled=\(primarySubtitlesEnabled)"
        )
        let s = subtitlesSettings
        for popUp in [s.primaryTrackPopUp, s.secondaryTrackPopUp] {
            popUp.removeAllItems()
            popUp.addItem(withTitle: SubtitleTrackPickerOption.noneMenuTitle)
            for track in tracks {
                popUp.addItem(withTitle: track.menuTitle)
            }
        }

        if tracks.isEmpty || !primarySubtitlesEnabled {
            s.primaryTrackPopUp.selectItem(at: 0)
        } else if let primarySelected, let index = tracks.firstIndex(of: primarySelected) {
            s.primaryTrackPopUp.selectItem(at: index + 1)
        } else if let preferredIndex = SubtitleTrackPlayability.preferredDefaultIndex(in: tracks) {
            s.primaryTrackPopUp.selectItem(at: preferredIndex + 1)
        } else {
            s.primaryTrackPopUp.selectItem(at: min(1, tracks.count))
        }

        if tracks.isEmpty || !secondarySubtitlesEnabled {
            s.secondaryTrackPopUp.selectItem(at: 0)
        } else if let secondarySelected, let index = tracks.firstIndex(of: secondarySelected) {
            s.secondaryTrackPopUp.selectItem(at: index + 1)
        } else {
            s.secondaryTrackPopUp.selectItem(at: tracks.count > 1 ? 2 : 0)
        }

        s.primaryEnabledSwitch.applySwitchState(primarySubtitlesEnabled)
        s.secondaryEnabledSwitch.applySwitchState(secondarySubtitlesEnabled)
        s.primaryTrackPopUp.isEnabled = !tracks.isEmpty
        s.secondaryTrackPopUp.isEnabled = secondarySubtitlesEnabled && !tracks.isEmpty

        if let path = lastExternalSubtitlePath, !path.isEmpty {
            s.externalFileLabel.stringValue = (path as NSString).lastPathComponent
        } else {
            s.externalFileLabel.stringValue = "No external file"
        }
        suppressSubtitlePopUpAction = false
    }

    private func updateSubtitleControlsAvailability(allowHeavyProbe: Bool = true) {
        let extended = mpvBackendActive && mpvPlaybackStarted
        let nativeActive = activeMediaKind == .video && !mpvBackendActive
            && (committedPlayerItemID != nil || nativeSubtitlePlayerItem() != nil)
        let canEditAppearance = activeMediaKind == .video && (extended || nativeActive)

        // Delay applies on DirectMpv / bitmap overlay (mpv sub-delay) and native sidecar lookup.
        subtitlesSettings.setAppearanceControlsEnabled(
            canEditAppearance,
            delayEnabled: SubtitleAppearanceControlPolicy.delayEnabled(canEditAppearance: canEditAppearance)
        )
        subtitlesSettings.setMpvExclusiveControlsEnabled(extended)
        let dualSubtitles = extended || nativeActive

        let hasVideo = activeMediaKind == .video && (currentMediaURL != nil || playbackSourceURL != nil)
        subtitlesSettings.searchOnlineButton.isEnabled = hasVideo

        subtitlesSettings.primaryEnabledSwitch.isEnabled = !cachedSubtitleTracks.isEmpty
            || !cachedDiscoveredCompanions.isEmpty
            || lastExternalSubtitlePath != nil
        subtitlesSettings.primaryTrackPopUp.isEnabled = !cachedSubtitleTracks.isEmpty
            || !cachedDiscoveredCompanions.isEmpty
            || lastExternalSubtitlePath != nil
        subtitlesSettings.secondaryEnabledSwitch.isEnabled = dualSubtitles && !cachedSubtitleTracks.isEmpty
        subtitlesSettings.secondaryTrackPopUp.isEnabled = dualSubtitles && secondarySubtitlesEnabled && !cachedSubtitleTracks.isEmpty
        updateCompanionSubtitlesUI(allowHeavyProbe: allowHeavyProbe)
        updatePlaybackSubtitleToggle()
    }

    @MainActor
    func applySubtitleAppearanceToPlayback() async {
        subtitlesSettings.saveAppearanceToStore()
        let store = SettingsStore.shared

        if mpvBackendActive, mpvPlaybackStarted {
            await alternateBackend.applySubtitleAppearance(
                from: store,
                refreshTrack: primarySubtitlesEnabled
            )
            return
        }
        if bitmapOverlayActive {
            await bitmapOverlayController.applySubtitleAppearance(
                from: store,
                refreshTrack: primarySubtitlesEnabled
            )
            bitmapOverlayBlitView.requestFrame()
            return
        }
        if mpvBackendActive {
            await alternateBackend.applySubtitleAppearance(from: store, refreshTrack: false)
            return
        }

        applyNativeSubtitleLiveStyle(from: store)
    }

    /// Immediate native subtitle styling — overlay text + AVFoundation rules, no seek / track toggle.
    @MainActor
    private func applyNativeSubtitleLiveStyle(from store: SettingsStore) {
        guard !mpvBackendActive else { return }

        if secondarySubtitlesEnabled, nativeSecondarySubtitleOverlay.usesSidecarPlayback,
           let currentSec = nativeSidecarTimeSec(for: nativeSecondarySubtitleOverlay) {
            nativeSecondarySubtitleOverlay.updateSidecar(at: currentSec, enabled: true, store: store)
        }

        if primarySubtitlesEnabled {
            syncNativeSubtitleOverlay()
            nativeSubtitleOverlay.refreshAppearance(from: store, userInitiated: true)
            if nativeSubtitleOverlay.usesSidecarPlayback,
               let currentSec = nativeSidecarTimeSec(for: nativeSubtitleOverlay) {
                nativeSubtitleOverlay.updateSidecar(at: currentSec, enabled: true, store: store)
            }
        } else {
            syncNativeSubtitleOverlay()
            return
        }

        guard !nativeSubtitleOverlay.usesSidecarPlayback else { return }
        guard let item = nativeSubtitlePlayerItem(), item.status == .readyToPlay else { return }
        if let committed = committedPlayerItemID, ObjectIdentifier(item) != committed { return }

        let rules = NativeSubtitleAppearance.makeRules(from: store)
        item.textStyleRules = rules.isEmpty ? nil : rules
    }

    @MainActor
    private func syncNativeSubtitleOverlay() {
        guard !mpvBackendActive else { return }
        let store = SettingsStore.shared
        nativeSubtitleOverlay.sync(
            item: nativeSubtitlePlayerItem(),
            enabled: primarySubtitlesEnabled,
            store: store
        )
    }

    @MainActor
    private func resetNativeSubtitlePresentationForSourceChange() {
        pendingCompanionSubtitlePath = nil
        nativePrimaryLoadGeneration += 1
        nativeSubtitleOverlay.clearSidecar()
        nativeSubtitleOverlay.detach()
        clearNativeSecondarySubtitles()
        nativeSubtitleManifest = nil
    }

    private func updatePlaybackSubtitleToggle() {
        let show = activeMediaKind == .video
        playbackSubtitleToggle.isHidden = !show
        playbackSubtitleToggle.isEnabled = show && !cachedSubtitleTracks.isEmpty
        playbackSubtitleToggle.subtitlesActive = primarySubtitlesEnabled
        playbackSubtitleToggle.idleTintColor = MusicStylePlaybackBar.accessoryIconTintColor
        playbackSubtitleToggle.alphaValue = 1
        let state = primarySubtitlesEnabled ? "on" : "off"
        playbackSubtitleToggle.setAccessibilityLabel("Subtitles \(state)")
        playbackSubtitleToggle.toolTip = primarySubtitlesEnabled ? "Turn subtitles off" : "Turn subtitles on"
    }

    @objc private func playbackSubtitleTogglePressed() {
        guard activeMediaKind == .video, !cachedSubtitleTracks.isEmpty else { return }
        let enable = !primarySubtitlesEnabled
        subtitlesSettings.primaryEnabledSwitch.applySwitchState(enable)
        if !enable, let sourcePath = (playbackSourceURL ?? currentMediaURL)?.standardizedFileURL.path {
            userDisabledSubtitlesForSourcePath = sourcePath
        } else {
            userDisabledSubtitlesForSourcePath = nil
        }
        primarySubtitlesEnabledChanged()
    }

    private func hasNativePlayableSubtitleTracks() -> Bool {
        cachedSubtitleTracks.contains { track in
            if case .avFoundation = track.backendID { return true }
            return false
        }
    }

    @MainActor
    private func applyPendingCompanionSubtitleSelectionIfNeeded() async {
        guard let pendingPath = pendingCompanionSubtitlePath else { return }
        pendingCompanionSubtitlePath = nil
        let pendingNormalized = CompanionSubtitleDiscovery.normalizePath(pendingPath)
        guard let index = cachedSubtitleTracks.firstIndex(where: { track in
            switch track.backendID {
            case .externalMpv(_, let path), .companionSidecar(let path):
                return CompanionSubtitleDiscovery.normalizePath(path) == pendingNormalized
            case .avFoundation, .mpv, .embeddedBitmapOverlay:
                return false
            }
        }) else { return }

        setPrimarySubtitlesEnabled(true)
        suppressSubtitlePopUpAction = true
        subtitlesSettings.primaryTrackPopUp.selectItem(at: index + 1)
        suppressSubtitlePopUpAction = false
        updateSubtitleControlsAvailability()
        await applyPrimarySubtitleTrack(resolvedPlayableSubtitleTrack(cachedSubtitleTracks[index]))
    }

    @MainActor
    private func applyPrimarySubtitleTrack(_ track: SubtitleTrackInfo?) async {
        if let track, case .companionSidecar(let path) = track.backendID {
            if mpvBackendActive, mpvPlaybackStarted {
                let url = URL(fileURLWithPath: path)
                _ = await Task.detached { [alternateBackend] in
                    alternateBackend.addExternalSubtitle(url: url, select: true)
                }.value
                await refreshSubtitleSettings(syncPlayback: false, applyAppearance: true)
                if let refreshed = cachedSubtitleTracks.first(where: { candidate in
                    guard case .externalMpv(_, let candidatePath) = candidate.backendID else { return false }
                    return CompanionSubtitleDiscovery.normalizePath(candidatePath)
                        == CompanionSubtitleDiscovery.normalizePath(path)
                }) {
                    await applyPrimarySubtitleTrack(refreshed)
                }
                return
            }
            if SidecarSubtitleLoader.isNativeRenderableSidecar(path) {
                nativePrimaryLoadGeneration += 1
                nativeSubtitleOverlay.loadSidecar(url: URL(fileURLWithPath: path))
                syncNativeSubtitleOverlay()
                if let currentSec = nativeSidecarTimeSec(for: nativeSubtitleOverlay) {
                    nativeSubtitleOverlay.updateSidecar(
                        at: currentSec,
                        enabled: true,
                        store: SettingsStore.shared
                    )
                }
                return
            }
            // ASS/SSA and other non-native sidecars are not switched to DirectMpv
            // (picture blacks out on current macOS). Leave primary off.
            updatePlaybackSubtitleToggle()
            return
        }
        if mpvBackendActive, mpvPlaybackStarted {
            if let track, case .mpv(let id) = track.backendID {
                _ = await Task.detached { [alternateBackend] in
                    alternateBackend.setSubtitleTrackID(id, secondary: false)
                }.value
            } else if let track, case .externalMpv(let id, _) = track.backendID {
                _ = await Task.detached { [alternateBackend] in
                    alternateBackend.setSubtitleTrackID(id, secondary: false)
                }.value
            } else {
                _ = await Task.detached { [alternateBackend] in
                    alternateBackend.disableSubtitleTrack(secondary: false)
                }.value
            }
            await applySubtitleAppearanceToPlayback()
            updatePlaybackSubtitleToggle()
            return
        }
        if bitmapOverlayActive || !cachedBitmapProbeTracks.isEmpty {
            if !bitmapOverlayActive,
               let url = playbackSourceURL ?? currentMediaURL,
               !isGeneratedFallbackURL(url) {
                startBitmapSubtitleOverlay(sourceURL: url)
            }
            if primarySubtitlesEnabled, let track {
                if case .mpv(let id) = track.backendID {
                    _ = await Task.detached { [bitmapOverlayController] in
                        bitmapOverlayController.setSubtitleTrackID(id, secondary: false)
                    }.value
                } else if case .embeddedBitmapOverlay(let subtitleIndex) = track.backendID {
                    _ = await Task.detached { [bitmapOverlayController] in
                        let tracks = bitmapOverlayController.subtitleTracks()
                        // ffmpeg subtitleIndex is 0-based among subtitle streams; mpv displayIndex is 1-based.
                        if let match = tracks.first(where: { $0.displayIndex == subtitleIndex + 1 }),
                           case .mpv(let id) = match.backendID {
                            _ = bitmapOverlayController.setSubtitleTrackID(id, secondary: false)
                        } else if subtitleIndex >= 0, subtitleIndex < tracks.count,
                                  case .mpv(let id) = tracks[subtitleIndex].backendID {
                            _ = bitmapOverlayController.setSubtitleTrackID(id, secondary: false)
                        } else {
                            bitmapOverlayController.selectPreferredSubtitleLanguage("en")
                        }
                    }.value
                }
                playerSurfaceView.addSubview(bitmapOverlayBlitView, positioned: .above, relativeTo: nil)
                bitmapOverlayBlitView.isHidden = false
                syncBitmapSubtitleOverlayClock()
                bitmapOverlayBlitView.requestFrame()
            } else {
                bitmapOverlayBlitView.isHidden = true
            }
            updatePlaybackSubtitleToggle()
            return
        }
        guard let item = nativeSubtitlePlayerItem() else { return }
        if item.status != .readyToPlay {
            for _ in 0..<40 where item.status != .readyToPlay {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard item.status == .readyToPlay else { return }

        let resumeRate = nativeSubtitleResumeRate()

        guard let track, primarySubtitlesEnabled else {
            nativePrimaryLoadGeneration += 1
            nativeSubtitleOverlay.clearSidecar()
            syncNativeSubtitleOverlay()
            if let item = nativeSubtitlePlayerItem() {
                _ = await NativeSubtitleSelection.disableSubtitles(on: item)
            }
            if let resumeRate {
                player.playImmediately(atRate: resumeRate)
            }
            return
        }

        if case .companionSidecar(let path) = track.backendID,
           SidecarSubtitleLoader.isNativeRenderableSidecar(path) {
            nativePrimaryLoadGeneration += 1
            nativeSubtitleOverlay.loadSidecar(url: URL(fileURLWithPath: path))
            syncNativeSubtitleOverlay()
            if let currentSec = nativeSidecarTimeSec(for: nativeSubtitleOverlay) {
                nativeSubtitleOverlay.updateSidecar(
                    at: currentSec,
                    enabled: true,
                    store: SettingsStore.shared
                )
            }
            if let resumeRate {
                player.playImmediately(atRate: resumeRate)
            }
            return
        }

        if case .avFoundation = track.backendID {
            await applyNativePrimaryExtractedSubtitle(track: track, item: item, resumeRate: resumeRate)
            return
        }

        syncNativeSubtitleOverlay()

        let alreadySelected = await isNativeTrackSelected(track, on: item)
        if !alreadySelected {
            let applied = await NativeSubtitleSelection.select(track: track, on: item)
            if applied {
                applyNativeSubtitleLiveStyle(from: SettingsStore.shared)
            }
        } else {
            applyNativeSubtitleLiveStyle(from: SettingsStore.shared)
        }

        if let resumeRate {
            player.playImmediately(atRate: resumeRate)
        }
    }

    /// Extract embedded text to SRT and drive the overlay (accurate timing + delay). Falls back to mov_text/legible.
    @MainActor
    private func applyNativePrimaryExtractedSubtitle(
        track: SubtitleTrackInfo,
        item: AVPlayerItem,
        resumeRate: Float?
    ) async {
        nativePrimaryLoadGeneration += 1
        let generation = nativePrimaryLoadGeneration
        guard let resolution = nativeTextSubtitleExtractSource(for: track) else {
            await applyNativePrimaryLegibleFallback(track: track, item: item, resumeRate: resumeRate)
            return
        }
        let sidecarURL = await Task.detached(priority: .userInitiated) {
            FFmpegVideoFallback.extractTextSubtitleSRT(
                inputURL: resolution.url,
                subtitleIndex: resolution.subtitleIndex
            )
        }.value
        guard generation == nativePrimaryLoadGeneration, !mpvBackendActive, primarySubtitlesEnabled else {
            return
        }
        guard let sidecarURL else {
            PlaybackTrace.emit("[subs] primary extract failed; falling back to legible: \(track.menuTitle)")
            await applyNativePrimaryLegibleFallback(track: track, item: item, resumeRate: resumeRate)
            return
        }

        _ = await NativeSubtitleSelection.disableSubtitles(on: item)
        nativeSubtitleOverlay.loadSidecar(
            url: sidecarURL,
            usesPackageLocalTime: resolution.usesPackageLocalTime
        )
        syncNativeSubtitleOverlay()
        if let currentSec = nativeSidecarTimeSec(for: nativeSubtitleOverlay) {
            nativeSubtitleOverlay.updateSidecar(
                at: currentSec,
                enabled: true,
                store: SettingsStore.shared
            )
        }
        if let resumeRate {
            player.playImmediately(atRate: resumeRate)
        }
    }

    @MainActor
    private func applyNativePrimaryLegibleFallback(
        track: SubtitleTrackInfo,
        item: AVPlayerItem,
        resumeRate: Float?
    ) async {
        nativeSubtitleOverlay.clearSidecar()
        syncNativeSubtitleOverlay()
        let alreadySelected = await isNativeTrackSelected(track, on: item)
        if !alreadySelected {
            let applied = await NativeSubtitleSelection.select(track: track, on: item)
            if applied {
                applyNativeSubtitleLiveStyle(from: SettingsStore.shared)
            }
        } else {
            applyNativeSubtitleLiveStyle(from: SettingsStore.shared)
        }
        if let resumeRate {
            player.playImmediately(atRate: resumeRate)
        }
    }

    private func nativePlaybackTimeSec() -> Double? {
        let currentSec = CMTimeGetSeconds(player.currentTime())
        guard currentSec.isFinite else { return nil }
        return max(0, currentSec)
    }

    /// Absolute media time for sidecar cues extracted from the source; package-local for tip-package extracts.
    private func nativeSidecarTimeSec(for overlay: NativeSubtitleOverlay) -> Double? {
        guard let localSec = nativePlaybackTimeSec() else { return nil }
        if overlay.sidecarUsesPackageLocalTime {
            return localSec
        }
        return max(0, activeSeekWindowStartSec) + localSec
    }

    @MainActor
    private func nativeSubtitleResumeRate() -> Float? {
        guard !mpvBackendActive else { return nil }
        guard player.rate > 0.01 else { return nil }
        let rate = player.rate
        return rate > 0.01 ? rate : preferredPlaybackRate
    }

    @MainActor
    private func isNativeTrackSelected(_ track: SubtitleTrackInfo, on item: AVPlayerItem) async -> Bool {
        guard case .avFoundation(let optionIndex) = track.backendID else { return false }
        guard let selectedIndex = await NativeSubtitleSelection.selectedOptionIndex(for: item) else { return false }
        return selectedIndex == optionIndex
    }

    /// Restores source track titles lost in the `mov_text` remux (Forced / SDH / regional).
    @MainActor
    private func nativeTracksWithSourceTitles(
        _ tracks: [SubtitleTrackInfo],
        asset: AVAsset
    ) async -> [SubtitleTrackInfo] {
        guard let packageURL = (asset as? AVURLAsset)?.url, packageURL.isFileURL, !tracks.isEmpty else {
            return tracks
        }
        let packagePath = packageURL.standardizedFileURL.path
        let manifest: RemuxSubtitleManifest?
        if let cached = nativeSubtitleManifest, cached.packagePath == packagePath {
            manifest = cached.manifest
        } else {
            let sourceURL = playbackSourceURL ?? currentMediaURL
            manifest = await Task.detached(priority: .utility) {
                FFmpegVideoFallback.subtitleManifest(forPackage: packageURL, sourceURL: sourceURL)
            }.value
            nativeSubtitleManifest = (packagePath, manifest)
            PlaybackTrace.emit(
                "[subs] remux manifest entries=\(manifest?.entries.count ?? -1) native=\(tracks.count) titles=\(manifest?.entries.compactMap(\.title).prefix(4).joined(separator: "|") ?? "")"
            )
        }
        guard let manifest else { return tracks }
        return SubtitleTrackCatalog.applyingRemuxManifest(tracks, manifest: manifest)
    }

    @MainActor
    private func clearNativeSecondarySubtitles() {
        nativeSecondaryLoadGeneration += 1
        nativeSecondaryTrack = nil
        nativeSecondarySubtitleOverlay.clearSidecar()
    }

    /// Native dual subtitles: the secondary track is extracted to SRT and drawn by a top overlay
    /// (AVPlayer renders only one legible option at a time).
    @MainActor
    private func applyNativeSecondarySubtitleTrack(_ track: SubtitleTrackInfo?) async {
        guard let track, secondarySubtitlesEnabled else {
            clearNativeSecondarySubtitles()
            return
        }
        if nativeSecondaryTrack?.backendID == track.backendID,
           nativeSecondarySubtitleOverlay.usesSidecarPlayback {
            return
        }
        clearNativeSecondarySubtitles()
        nativeSecondaryTrack = track
        let generation = nativeSecondaryLoadGeneration

        var sidecarURL: URL?
        var usesPackageLocalTime = false
        switch track.backendID {
        case .companionSidecar(let path), .externalMpv(_, let path):
            sidecarURL = SidecarSubtitleLoader.isNativeRenderableSidecar(path) ? URL(fileURLWithPath: path) : nil
        case .avFoundation:
            guard let resolution = nativeTextSubtitleExtractSource(for: track) else {
                sidecarURL = nil
                break
            }
            usesPackageLocalTime = resolution.usesPackageLocalTime
            sidecarURL = await Task.detached(priority: .userInitiated) {
                FFmpegVideoFallback.extractTextSubtitleSRT(
                    inputURL: resolution.url,
                    subtitleIndex: resolution.subtitleIndex
                )
            }.value
        case .mpv, .embeddedBitmapOverlay:
            sidecarURL = nil
        }
        guard generation == nativeSecondaryLoadGeneration, !mpvBackendActive, secondarySubtitlesEnabled else { return }
        guard let sidecarURL else {
            PlaybackTrace.emit("[subs] secondary unavailable on native path: \(track.menuTitle)")
            return
        }
        nativeSecondarySubtitleOverlay.loadSidecar(
            url: sidecarURL,
            usesPackageLocalTime: usesPackageLocalTime
        )
        if let currentSec = nativeSidecarTimeSec(for: nativeSecondarySubtitleOverlay) {
            nativeSecondarySubtitleOverlay.updateSidecar(at: currentSec, enabled: true, store: SettingsStore.shared)
        }
    }

    /// Container + subtitle-stream index to extract for a native (AVFoundation) track.
    private func nativeTextSubtitleExtractSource(
        for track: SubtitleTrackInfo
    ) -> NativeTextSubtitleExtractSource.Resolution? {
        let nativeTracks = cachedSubtitleTracks.filter {
            if case .avFoundation = $0.backendID { return true }
            return false
        }
        let packageURL = (nativeSubtitlePlayerItem()?.asset as? AVURLAsset)?.url
        return NativeTextSubtitleExtractSource.resolve(
            track: track,
            nativeTracks: nativeTracks,
            manifest: nativeSubtitleManifest?.manifest,
            sourceURL: playbackSourceURL ?? currentMediaURL,
            packageURL: packageURL
        )
    }

    @MainActor
    private func applySecondarySubtitleTrack(_ track: SubtitleTrackInfo?) async {
        if !mpvBackendActive {
            await applyNativeSecondarySubtitleTrack(track)
            return
        }
        guard mpvPlaybackStarted else { return }
        if let track, case .mpv(let id) = track.backendID {
            _ = await Task.detached { [alternateBackend] in
                alternateBackend.setSubtitleTrackID(id, secondary: true)
            }.value
        } else if let track, case .externalMpv(let id, _) = track.backendID {
            _ = await Task.detached { [alternateBackend] in
                alternateBackend.setSubtitleTrackID(id, secondary: true)
            }.value
        } else {
            _ = await Task.detached { [alternateBackend] in
                alternateBackend.disableSubtitleTrack(secondary: true)
            }.value
        }
    }

    @objc private func primarySubtitlesEnabledChanged() {
        let enable = subtitlesSettings.primaryEnabledSwitch.isOn
        setPrimarySubtitlesEnabled(enable)
        let sourcePath = (playbackSourceURL ?? currentMediaURL)?.standardizedFileURL.path
        if enable {
            userDisabledSubtitlesForSourcePath = nil
        } else if let sourcePath {
            userDisabledSubtitlesForSourcePath = sourcePath
        }
        // Prefer a native .srt/.vtt sidecar when remux can’t use embedded PGS — but never
        // force Subs off just because an .ass (or other non-native) companion exists.
        if enable,
           !(mpvBackendActive && mpvPlaybackStarted),
           !hasNativePlayableSubtitleTracks(),
           preferredNativeCompanionSubtitlePath() != nil {
            updateSubtitleControlsAvailability()
            Task { await applyPrimarySubtitleFromUI(autoSelectDefault: true, enabled: true) }
            return
        }
        updateSubtitleControlsAvailability()
        Task { @MainActor in
            await applyPrimarySubtitleFromUI(autoSelectDefault: enable, enabled: enable)
        }
    }

    /// Native-renderable sidecar next to the file (SRT/VTT), if any.
    private func preferredNativeCompanionSubtitlePath() -> String? {
        let popUpIndex = subtitlesSettings.primaryTrackPopUp.indexOfSelectedItem
        if popUpIndex > 0, popUpIndex - 1 < cachedSubtitleTracks.count {
            switch cachedSubtitleTracks[popUpIndex - 1].backendID {
            case .companionSidecar(let sidecarPath), .externalMpv(_, let sidecarPath):
                if SidecarSubtitleLoader.isNativeRenderableSidecar(sidecarPath) {
                    return sidecarPath
                }
            case .avFoundation, .mpv, .embeddedBitmapOverlay:
                break
            }
        }
        return cachedDiscoveredCompanions
            .map(\.url.path)
            .first { SidecarSubtitleLoader.isNativeRenderableSidecar($0) }
    }

    @objc private func secondarySubtitlesEnabledChanged() {
        let enable = subtitlesSettings.secondaryEnabledSwitch.isOn
        secondarySubtitlesEnabled = enable
        updateSubtitleControlsAvailability()
        Task { @MainActor in
            await applySecondarySubtitleFromUI(autoSelectDefault: enable, enabled: enable)
        }
    }

    @objc private func primarySubtitleTrackChanged() {
        guard !suppressSubtitlePopUpAction else { return }
        if subtitlesSettings.primaryTrackPopUp.indexOfSelectedItem > 0, !primarySubtitlesEnabled {
            setPrimarySubtitlesEnabled(true)
        }
        Task { await applyPrimarySubtitleFromUI() }
    }

    @objc private func secondarySubtitleTrackChanged() {
        guard !suppressSubtitlePopUpAction else { return }
        Task { await applySecondarySubtitleFromUI() }
    }

    @MainActor
    private func applyPrimarySubtitleFromUI(autoSelectDefault: Bool = false, enabled: Bool? = nil) async {
        let isEnabled = enabled ?? primarySubtitlesEnabled
        guard isEnabled else {
            await applyPrimarySubtitleTrack(nil)
            updateSubtitleControlsAvailability()
            return
        }

        var index = subtitlesSettings.primaryTrackPopUp.indexOfSelectedItem
        if index <= 0 {
            if autoSelectDefault,
               let preferredIndex = SubtitleTrackPlayability.preferredDefaultIndex(in: cachedSubtitleTracks) {
                // Skip Forced-only #1 — prefer full/SDH dialogue (often #2).
                index = preferredIndex + 1
                suppressSubtitlePopUpAction = true
                subtitlesSettings.primaryTrackPopUp.selectItem(at: index)
                suppressSubtitlePopUpAction = false
            } else {
                await applyPrimarySubtitleTrack(nil)
                updateSubtitleControlsAvailability()
                return
            }
        }

        guard index - 1 < cachedSubtitleTracks.count else { return }
        setPrimarySubtitlesEnabled(true)
        await applyPrimarySubtitleTrack(resolvedPlayableSubtitleTrack(cachedSubtitleTracks[index - 1]))
        updateSubtitleControlsAvailability()
    }

    @MainActor
    private func applySecondarySubtitleFromUI(autoSelectDefault: Bool = false, enabled: Bool? = nil) async {
        let isEnabled = enabled ?? secondarySubtitlesEnabled
        guard isEnabled else {
            await applySecondarySubtitleTrack(nil)
            updateSubtitleControlsAvailability()
            return
        }

        var index = subtitlesSettings.secondaryTrackPopUp.indexOfSelectedItem
        if index <= 0 {
            if autoSelectDefault, cachedSubtitleTracks.count > 1 {
                index = subtitlesSettings.primaryTrackPopUp.indexOfSelectedItem == 1 ? 2 : 1
                suppressSubtitlePopUpAction = true
                subtitlesSettings.secondaryTrackPopUp.selectItem(at: index)
                suppressSubtitlePopUpAction = false
            } else {
                await applySecondarySubtitleTrack(nil)
                updateSubtitleControlsAvailability()
                return
            }
        }

        guard index - 1 < cachedSubtitleTracks.count else { return }
        subtitlesSettings.secondaryEnabledSwitch.applySwitchState(true)
        await applySecondarySubtitleTrack(cachedSubtitleTracks[index - 1])
        updateSubtitleControlsAvailability()
    }

    @objc private func loadExternalSubtitlePressed() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .mpeg4Movie, .quickTimeMovie]
        panel.allowsOtherFileTypes = true
        panel.title = "Open subtitle file"
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyExternalSubtitleURL(url)
    }

    @objc private func searchOnlineSubtitlesPressed() {
        guard let videoURL = playbackSourceURL ?? currentMediaURL, activeMediaKind == .video else {
            let alert = NSAlert()
            alert.messageText = "No video open"
            alert.informativeText = OpenSubtitlesClientError.noVideoOpen.userMessage
            alert.runModal()
            return
        }
        guard let hostWindow = view.window else { return }

        let sheet = OpenSubtitlesSearchSheetController()
        openSubtitlesSearchSheet = sheet
        sheet.videoURL = videoURL
        sheet.initialQuery = OpenSubtitlesQueryCleaner.query(fromFileName: videoURL.lastPathComponent)
        sheet.onAttach = { [weak self] url in
            self?.applyExternalSubtitleURL(url)
        }
        sheet.onDismiss = { [weak self] in
            self?.openSubtitlesSearchSheet = nil
        }
        sheet.prepareAndPresent(asSheetOn: hostWindow)
    }

    /// Remux keeps sharp A/V. Prefer local PGS overlay (no API key); OpenSubtitles is optional.
    private func maybeTipBitmapSubtitlesOnly(sourceURL: URL?, playableTracks: [SubtitleTrackInfo]) {
        guard !mpvBackendActive else { return }
        guard !bitmapOverlayActive else { return }
        guard cachedBitmapProbeTracks.isEmpty else { return }
        guard !nativeSubtitleOverlay.usesSidecarPlayback else { return }
        guard let sourceURL, !isGeneratedFallbackURL(sourceURL) else { return }
        let path = sourceURL.standardizedFileURL.path
        guard bitmapSubtitlesTipShownForPath != path else { return }
        if IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL) { return }

        let hasPlayableText = playableTracks.contains { track in
            switch track.backendID {
            case .avFoundation:
                return true
            case .companionSidecar(let path):
                return SidecarSubtitleLoader.isNativeRenderableSidecar(path)
            case .externalMpv:
                return true
            case .mpv, .embeddedBitmapOverlay:
                return false
            }
        }
        guard !hasPlayableText else { return }

        let url = sourceURL
        let hasNativeCompanions = cachedDiscoveredCompanions.contains {
            SidecarSubtitleLoader.isNativeRenderableSidecar($0.url.path)
        }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let streams = FFmpegVideoFallback.probeSubtitleStreams(for: url)
            let codecs = streams.map(\.codec)
            let bitmapOnly = FFmpegProbeParser.hasBitmapSubtitlesOnly(codecs: codecs)
            guard bitmapOnly else { return }

            let probeTracks = SubtitleTrackCatalog.tracks(fromBitmapStreams: streams)
            let shouldOverlay = EmbeddedBitmapOverlayPolicy.shouldAutoAttach(
                mpvBackendActive: false,
                playableTextTracksEmpty: true,
                sourceHasBitmapOnly: true,
                hasTextSidecarActive: hasNativeCompanions,
                libmpvAvailable: MpvPlaybackController.isAvailable()
            )

            if shouldOverlay, !probeTracks.isEmpty {
                let started = await MainActor.run { () -> Bool in
                    guard (self.playbackSourceURL ?? self.currentMediaURL)?.standardizedFileURL.path == path else {
                        return false
                    }
                    guard !self.mpvBackendActive else { return false }
                    guard !self.nativeSubtitleOverlay.usesSidecarPlayback else { return false }
                    guard !self.bitmapOverlayActive else { return true }
                    self.publishBitmapProbeTracks(probeTracks)
                    self.startBitmapSubtitleOverlay(sourceURL: url)
                    return true
                }
                if started { return }
            }

            let decision = OpenSubtitlesAutoAttach.decision(
                hasApiKey: OpenSubtitlesConfig.hasApiKey,
                playableTracksEmpty: true,
                sourceHasBitmapOnly: true,
                hasCompanionSidecar: hasNativeCompanions
            )

            switch decision {
            case .attempt:
                await MainActor.run {
                    guard self.bitmapSubtitlesTipShownForPath != path else { return }
                    guard (self.playbackSourceURL ?? self.currentMediaURL)?.standardizedFileURL.path == path else {
                        return
                    }
                    self.bitmapSubtitlesTipShownForPath = path
                    self.showCompatibilityFailure(
                        PlaybackUserNotice(
                            kind: .bitmapSubtitlesOnly,
                            message: "Downloading text subtitles for sharp playback…"
                        )
                    )
                }
                await self.autoAttachOpenSubtitles(for: url, path: path)
            case .skip(let reason):
                await MainActor.run {
                    guard self.bitmapSubtitlesTipShownForPath != path else { return }
                    guard (self.playbackSourceURL ?? self.currentMediaURL)?.standardizedFileURL.path == path else {
                        return
                    }
                    if self.bitmapOverlayActive || !self.cachedBitmapProbeTracks.isEmpty { return }
                    self.bitmapSubtitlesTipShownForPath = path
                    let canEmbedded = MpvPresentCapability.canPresentPicture
                    self.showCompatibilityFailure(
                        PlaybackErrorFormatter.bitmapSubtitlesOnlyNotice(canUseEmbedded: canEmbedded)
                    )
                    PlaybackTrace.emit(
                        "[DEBUG-subs] bitmap-only tip reason=\(reason) path=\(url.lastPathComponent)"
                    )
                }
            }
        }
    }

    @MainActor
    private func publishBitmapProbeTracks(_ tracks: [SubtitleTrackInfo]) {
        cachedBitmapProbeTracks = tracks
        cachedSubtitleTracks = mergeCompanionSubtitleTracks(with: tracks)
        applySubtitleUIDefaultIfNeeded(tracks: cachedSubtitleTracks)
        let primarySelected = primarySubtitlesEnabled
            ? preferredBitmapTrack(in: cachedSubtitleTracks)
            : nil
        populateSubtitleTrackPopUps(
            tracks: cachedSubtitleTracks,
            primarySelected: primarySelected,
            secondarySelected: nil
        )
        updateSubtitleControlsAvailability()
        updatePlaybackSubtitleToggle()
        PlaybackTrace.emit("[DEBUG-subs] seeded \(tracks.count) PGS tracks into Subs picker")
    }

    private func preferredBitmapTrack(in tracks: [SubtitleTrackInfo]) -> SubtitleTrackInfo? {
        SubtitleTrackPlayability.preferredDefault(in: tracks)
    }

    private func installBitmapOverlayBlitViewIfNeeded() {
        guard bitmapOverlayBlitView.superview !== playerSurfaceView else { return }
        bitmapOverlayBlitView.configureAsTransparentOverlay()
        bitmapOverlayBlitView.translatesAutoresizingMaskIntoConstraints = false
        bitmapOverlayBlitView.isHidden = true
        playerSurfaceView.addSubview(bitmapOverlayBlitView, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            bitmapOverlayBlitView.leadingAnchor.constraint(equalTo: playerSurfaceView.leadingAnchor),
            bitmapOverlayBlitView.trailingAnchor.constraint(equalTo: playerSurfaceView.trailingAnchor),
            bitmapOverlayBlitView.topAnchor.constraint(equalTo: playerSurfaceView.topAnchor),
            bitmapOverlayBlitView.bottomAnchor.constraint(equalTo: playerSurfaceView.bottomAnchor)
        ])
    }

    private func startBitmapSubtitleOverlay(sourceURL: URL) {
        guard MpvPlaybackController.isAvailable() else { return }
        installBitmapOverlayBlitViewIfNeeded()
        let path = sourceURL.standardizedFileURL.path
        bitmapOverlaySourcePath = path
        bitmapOverlayBlitView.isHidden = false
        bitmapOverlayActive = true
        bitmapSubtitlesTipShownForPath = path

        PlaybackTrace.emit("[DEBUG-subs] starting PGS overlay on remux path=\(sourceURL.lastPathComponent)")
        bitmapOverlayController.loadSubtitleOverlayOnly(
            url: sourceURL,
            blitView: bitmapOverlayBlitView
        ) { [weak self] result in
            guard let self else { return }
            guard (self.playbackSourceURL ?? self.currentMediaURL)?.standardizedFileURL.path == path else {
                self.stopBitmapSubtitleOverlay()
                return
            }
            switch result {
            case .success:
                self.setPrimarySubtitlesEnabled(true)
                self.startBitmapOverlaySyncTimer()
                // Keep overlay above AVPlayer + native text host; load may race layout.
                self.playerSurfaceView.addSubview(
                    self.bitmapOverlayBlitView,
                    positioned: .above,
                    relativeTo: nil
                )
                self.bitmapOverlayBlitView.isHidden = false
                if let sec = self.nativePlaybackTimeSec() {
                    self.bitmapOverlayController.seek(to: sec, exact: true)
                }
                // Overlay starts paused — sync clock immediately so PGS advances with remux.
                self.syncBitmapSubtitleOverlayClock()
                self.bitmapOverlayBlitView.requestFrame()
                Task { await self.refreshSubtitleSettings(syncPlayback: true, applyAppearance: false) }
                self.hideCompatibilityFailure()
                PlaybackTrace.emit("[DEBUG-subs] PGS overlay ready path=\(sourceURL.lastPathComponent)")
                PlaybackTrace.emit(
                    "[DEBUG-subs] overlay uses second decode (scaled black plate) — blits off-main @~12fps"
                )
            case .failed(let message):
                PlaybackTrace.emit("[DEBUG-subs] PGS overlay failed: \(message)")
                self.stopBitmapSubtitleOverlay()
                let canEmbedded = MpvPresentCapability.canPresentPicture
                self.showCompatibilityFailure(
                    PlaybackErrorFormatter.bitmapSubtitlesOnlyNotice(canUseEmbedded: canEmbedded)
                )
            }
        }
    }

    private func stopBitmapSubtitleOverlay() {
        bitmapOverlaySyncTimer?.invalidate()
        bitmapOverlaySyncTimer = nil
        if bitmapOverlayActive || bitmapOverlayController.isRunning {
            bitmapOverlayController.terminate()
        }
        bitmapOverlayActive = false
        bitmapOverlaySourcePath = nil
        bitmapOverlayBlitView.isHidden = true
        bitmapOverlayBlitView.onRenderFrame = nil
        // Keep probe tracks so Subs picker stays populated if overlay restarts; clear only on source change.
    }

    private func startBitmapOverlaySyncTimer() {
        bitmapOverlaySyncTimer?.invalidate()
        // Drift correction only — blits come from mpv's SW update callback (off-main).
        bitmapOverlaySyncTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.syncBitmapSubtitleOverlayClock()
        }
    }

    private func syncBitmapSubtitleOverlayClock() {
        guard bitmapOverlayActive, !mpvBackendActive else { return }
        let show = primarySubtitlesEnabled
        if bitmapOverlayBlitView.isHidden == show {
            bitmapOverlayBlitView.isHidden = !show
        }
        guard show else {
            if bitmapOverlayWantPlaying {
                bitmapOverlayWantPlaying = false
                bitmapOverlayController.pause()
            }
            return
        }
        guard let sec = nativePlaybackTimeSec() else { return }
        let playing = player.rate > 0.01
        if playing != bitmapOverlayWantPlaying {
            bitmapOverlayWantPlaying = playing
            if playing {
                bitmapOverlayController.play()
            } else {
                bitmapOverlayController.pause()
            }
        }
        if playing {
            let rate = player.rate
            if abs(rate - bitmapOverlayLastRate) > 0.01 {
                bitmapOverlayLastRate = rate
                bitmapOverlayController.setSpeed(rate)
            }
        }
        // Prefer cached time-pos — never ipcQueue.sync on the UI timer.
        let mpvSec = bitmapOverlayController.currentTimeSec()
        if abs(mpvSec - sec) > 0.45 {
            bitmapOverlayController.seek(to: sec, exact: true)
        }
    }

    private func fetchBitmapOverlaySubtitleTracks() async -> [SubtitleTrackInfo] {
        guard bitmapOverlayActive else { return [] }
        return await Task.detached { [bitmapOverlayController] in
            bitmapOverlayController.subtitleTracks()
        }.value
    }

    private func autoAttachOpenSubtitles(for videoURL: URL, path: String) async {
        let client = OpenSubtitlesClient()
        let query = OpenSubtitlesQueryCleaner.query(fromFileName: videoURL.lastPathComponent)
        let language = "en"
        do {
            let results = try await client.search(query: query, language: language)
            guard let best = OpenSubtitlesAutoAttach.pickBest(from: results, preferredLanguage: language) else {
                throw OpenSubtitlesClientError.emptyResults
            }
            let (link, fileName) = try await client.requestDownload(fileID: best.fileID)
            let data = try await client.downloadFile(from: link)
            let dest = OpenSubtitlesSidecarStore.destinationURL(
                forVideo: videoURL,
                language: language,
                suggestedFileName: fileName ?? best.fileName
            )
            let written = try OpenSubtitlesSidecarStore.write(data, to: dest)
            await MainActor.run {
                guard (self.playbackSourceURL ?? self.currentMediaURL)?.standardizedFileURL.path == path else {
                    return
                }
                self.hideCompatibilityFailure()
                self.applyExternalSubtitleURL(written)
                PlaybackTrace.emit(
                    "[DEBUG-subs] auto-attached OpenSubtitles file=\(written.lastPathComponent) query=\(query)"
                )
            }
        } catch let error as OpenSubtitlesClientError {
            await MainActor.run {
                guard (self.playbackSourceURL ?? self.currentMediaURL)?.standardizedFileURL.path == path else {
                    return
                }
                let canEmbedded = MpvPresentCapability.canPresentPicture
                self.showCompatibilityFailure(
                    PlaybackUserNotice(
                        kind: .bitmapSubtitlesOnly,
                        message: error.userMessage + (canEmbedded
                            ? " Or use Embedded subs for PGS (softer picture)."
                            : " Search online from Subs, or drop an .srt next to the file."),
                        action: canEmbedded ? .useEmbeddedBitmapSubs : .searchOnlineSubtitles
                    )
                )
                PlaybackTrace.emit("[DEBUG-subs] auto-attach failed: \(error.userMessage)")
            }
        } catch {
            await MainActor.run {
                self.showCompatibilityFailure(
                    PlaybackErrorFormatter.bitmapSubtitlesOnlyNotice(
                        canUseEmbedded: MpvPresentCapability.canPresentPicture
                    )
                )
            }
        }
    }

    /// Opt-in DirectMpv software-blit so PGS can show (softer picture until Metal present).
    private func restartWithEmbeddedBitmapSubs() {
        guard let url = playbackSourceURL ?? currentMediaURL, !isGeneratedFallbackURL(url) else { return }
        guard MpvPresentCapability.canPresentPicture else {
            searchOnlineSubtitlesPressed()
            return
        }
        let resume = player.currentTime()
        stopBitmapSubtitleOverlay()
        PlaybackTrace.emit("[DEBUG-route] user opted into embedded bitmap DirectMpv path=\(url.lastPathComponent)")
        loadVideo(url: url, replaceCurrent: true, startAt: resume, forceDirectMpv: true)
    }

    /// Shared attach path for Load file… and OpenSubtitles downloads.
    private func applyExternalSubtitleURL(_ url: URL) {
        lastExternalSubtitlePath = url.path
        subtitlesSettings.externalFileLabel.stringValue = url.lastPathComponent

        if mpvBackendActive, mpvPlaybackStarted {
            attachExternalSubtitleFile(url)
            return
        }

        guard SidecarSubtitleLoader.isNativeRenderableSidecar(url.path) else {
            let alert = NSAlert()
            alert.messageText = "Unsupported subtitle file"
            alert.informativeText = "LaughPlayer can load .srt and .vtt subtitle files while playing."
            alert.runModal()
            return
        }

        nativePrimaryLoadGeneration += 1
        nativeSubtitleOverlay.loadSidecar(url: url)
        stopBitmapSubtitleOverlay()
        setPrimarySubtitlesEnabled(true)
        syncNativeSubtitleOverlay()
        if let currentSec = nativeSidecarTimeSec(for: nativeSubtitleOverlay) {
            nativeSubtitleOverlay.updateSidecar(
                at: currentSec,
                enabled: true,
                store: SettingsStore.shared
            )
        }
        Task { await refreshSubtitleSettings() }
    }

    private func attachExternalSubtitleFile(_ url: URL) {
        _ = alternateBackend.addExternalSubtitle(url: url, select: true)
        setPrimarySubtitlesEnabled(true)
        Task { await refreshSubtitleSettings() }
    }

    @objc private func resetSubtitleAppearancePressed() {
        suppressSubtitleAppearanceCallback = true
        SettingsStore.shared.resetSubtitleAppearanceToDefaults()
        subtitlesSettings.applyDefaultsToControls()
        subtitlesSettings.saveAppearanceToStore()
        subtitlesSettings.updateValueLabels()
        suppressSubtitleAppearanceCallback = false

        Task { @MainActor in
            await self.applySubtitleAppearanceToPlayback()
            await self.refreshPrimarySubtitleAfterAppearanceReset()
        }
    }

    /// Re-select the active track so native subs recover after appearance reset.
    @MainActor
    private func refreshPrimarySubtitleAfterAppearanceReset() async {
        applyNativeSubtitleLiveStyle(from: SettingsStore.shared)
        guard !mpvBackendActive, primarySubtitlesEnabled, !cachedSubtitleTracks.isEmpty else { return }
        let popUpIndex = subtitlesSettings.primaryTrackPopUp.indexOfSelectedItem
        let trackIndex = popUpIndex > 0 ? popUpIndex - 1 : 0
        guard trackIndex < cachedSubtitleTracks.count else { return }
        await applyPrimarySubtitleTrack(cachedSubtitleTracks[trackIndex])
    }

    @objc private func subtitleAppearanceChanged() {
        guard !suppressSubtitleAppearanceCallback else { return }
        subtitlesSettings.updateValueLabels()
        subtitlesSettings.saveAppearanceToStore()

        if mpvBackendActive {
            Task { @MainActor in
                await self.applySubtitleAppearanceToPlayback()
            }
        } else if activeMediaKind == .video {
            applyNativeSubtitleLiveStyle(from: SettingsStore.shared)
        }
    }

    @MainActor
    private func refreshAudioTrackPicker() async {
        guard activeMediaKind == .video else {
            populateAudioTrackPopUp(tracks: [], selected: nil)
            updateAudioEQAvailability()
            return
        }

        var tracks: [AudioTrackInfo] = []
        if mpvBackendActive, mpvPlaybackStarted {
            tracks = await Task.detached { [alternateBackend] in
                alternateBackend.audioTracks()
            }.value
        } else if let item = player.currentItem, committedPlayerItemID != nil {
            do {
                tracks = try await AudioTrackCatalog.tracks(from: item.asset)
            } catch {
                tracks = []
            }
        } else if let url = playbackSourceURL ?? currentMediaURL {
            let asset = AVURLAsset(url: url)
            do {
                tracks = try await AudioTrackCatalog.tracks(from: asset)
            } catch {
                tracks = []
            }
        }

        cachedAudioTracks = tracks
        if tracks.isEmpty, hlsStreamActive {
            // HLS assets list no tracks; the stream always carries one AAC stereo track.
            audioOutputEnabled = true
        } else if tracks.isEmpty {
            audioOutputEnabled = false
        } else {
            audioOutputEnabled = await isEngineAudioOutputEnabled()
        }
        let selected = audioOutputEnabled ? await currentSelectedAudioTrack(in: tracks) : nil
        populateAudioTrackPopUp(tracks: tracks, selected: selected)
        updatePlaybackVolumeChromeVisibility()
        updateAudioEQAvailability()
        await applyPendingAudioTrackSelectionIfNeeded()
    }

    @MainActor
    private func isEngineAudioOutputEnabled() async -> Bool {
        if mpvBackendActive, mpvPlaybackStarted {
            return await Task.detached { [alternateBackend] in
                !alternateBackend.isAudioTrackDisabled()
            }.value
        }
        if let item = player.currentItem, committedPlayerItemID != nil {
            return !(await NativeAudioTrackSelection.isAudioDisabled(for: item))
        }
        return audioOutputEnabled
    }

    @MainActor
    private func currentSelectedAudioTrack(in tracks: [AudioTrackInfo]) async -> AudioTrackInfo? {
        guard !tracks.isEmpty, audioOutputEnabled else { return nil }
        if mpvBackendActive, mpvPlaybackStarted {
            let selectedID = await Task.detached { [alternateBackend] in
                alternateBackend.selectedAudioTrackID()
            }.value
            if let selectedID, let match = tracks.first(where: {
                if case .mpv(let id) = $0.backendID { return id == selectedID }
                return false
            }) {
                return match
            }
            return tracks.first
        }
        if let item = player.currentItem, let index = await NativeAudioTrackSelection.selectedOptionIndex(for: item),
           index >= 0, index < tracks.count {
            return tracks[index]
        }
        return tracks.first
    }

    private func populateAudioTrackPopUp(tracks: [AudioTrackInfo], selected: AudioTrackInfo?) {
        suppressAudioTrackPopUpAction = true
        PlaybackTrace.emit(
            "[DEBUG-audio] menu tracks=\(tracks.count) selected=\(selected?.menuTitle ?? "none") output=\(audioOutputEnabled)"
        )
        audioSettings.trackPopUp.removeAllItems()
        audioSettings.trackPopUp.addItem(withTitle: AudioTrackPickerOption.noneMenuTitle)
        for track in tracks {
            audioSettings.trackPopUp.addItem(withTitle: track.menuTitle)
        }

        if tracks.isEmpty || !audioOutputEnabled {
            audioSettings.trackPopUp.selectItem(at: 0)
        } else if let selected, let index = tracks.firstIndex(of: selected) {
            audioSettings.trackPopUp.selectItem(at: index + 1)
        } else {
            audioSettings.trackPopUp.selectItem(at: 1)
        }
        suppressAudioTrackPopUpAction = false
    }

    @MainActor
    private func applyPendingAudioTrackSelectionIfNeeded() async {
        guard let pending = pendingAudioTrackBackendID else { return }
        pendingAudioTrackBackendID = nil
        guard let track = cachedAudioTracks.first(where: { $0.backendID == pending }) else { return }
        audioOutputEnabled = true
        _ = await performAudioTrackHotSwap(track)
        restorePlaybackVolumeAfterAudioEnabled()
        updatePlaybackVolumeChromeVisibility()
        await refreshAudioTrackPicker()
    }

    @objc func audioTrackPopUpChanged(_ sender: NSPopUpButton) {
        guard !suppressAudioTrackPopUpAction else { return }
        let index = sender.indexOfSelectedItem
        guard index >= 0 else { return }
        if index == 0 {
            Task { await setAudioOutputEnabled(false) }
            return
        }
        let trackIndex = index - 1
        guard trackIndex < cachedAudioTracks.count else { return }
        let track = cachedAudioTracks[trackIndex]
        Task { await setAudioOutputEnabled(true, track: track) }
    }

    @MainActor
    private func setAudioOutputEnabled(_ enabled: Bool, track: AudioTrackInfo? = nil) async {
        audioOutputEnabled = enabled
        if enabled {
            if let track {
                if await performAudioTrackHotSwap(track) {
                    restorePlaybackVolumeAfterAudioEnabled()
                } else if let url = playbackSourceURL ?? currentMediaURL {
                    await reloadForAudioTrackChange(track: track, url: url)
                    return
                } else {
                    restorePlaybackVolumeAfterAudioEnabled()
                }
            } else {
                restorePlaybackVolumeAfterAudioEnabled()
            }
        } else {
            _ = await applyAudioOutputDisabled()
        }
        updatePlaybackVolumeChromeVisibility()
        let selectedTrack: AudioTrackInfo?
        if enabled {
            if let track {
                selectedTrack = track
            } else {
                selectedTrack = await currentSelectedAudioTrack(in: cachedAudioTracks)
            }
        } else {
            selectedTrack = nil
        }
        populateAudioTrackPopUp(tracks: cachedAudioTracks, selected: selectedTrack)
    }

    @MainActor
    private func reloadForAudioTrackChange(track: AudioTrackInfo, url: URL) async {
        let resumeSec = activeSession?.currentTimeSec ?? CMTimeGetSeconds(player.currentTime())
        let wasPlaying = mpvBackendActive
            ? (activeSession?.isPlaying == true)
            : (player.rate > 0)
        pendingAudioTrackBackendID = track.backendID
        pendingResumePlayingAfterLoad = wasPlaying
        pendingStartTimeAfterLoad = CMTime(
            seconds: resumeSec.isFinite && resumeSec >= 0 ? resumeSec : 0,
            preferredTimescale: 600
        )
        performLoadVideo(url: url, replaceCurrent: false, startAt: pendingStartTimeAfterLoad, forceReload: true)
    }

    @MainActor
    private func applyAudioOutputDisabled() async -> Bool {
        if mpvBackendActive, mpvPlaybackStarted {
            return await Task.detached { [alternateBackend] in
                alternateBackend.disableAudioTrack()
            }.value
        }
        if let item = player.currentItem, item.status == .readyToPlay {
            _ = await NativeAudioTrackSelection.disableAudio(on: item)
            player.isMuted = true
            player.volume = 0
            return true
        }
        player.isMuted = true
        player.volume = 0
        return false
    }

    private func restorePlaybackVolumeAfterAudioEnabled() {
        volumeSlider.doubleValue = Double(desiredPlaybackVolume)
        applyEffectivePlaybackVolume()
        updateVolumeMuteButtonIcon()
    }

    private func updatePlaybackVolumeChromeVisibility() {
        let showVolume = activeMediaKind == .video && audioOutputEnabled
        volumeCluster.isHidden = !showVolume
        playbackAccessoryToVolumeConstraint?.isActive = showVolume
        volumeToSettingsConstraint?.isActive = showVolume
        playbackAccessoryToSettingsConstraint?.isActive = !showVolume
        // Hidden sibling views still keep intrinsic width in the top row unless collapsed —
        // that shoved the trailing settings gear inward vs the leading folder.
        volumeClusterCollapsedWidthConstraint?.isActive = !showVolume
        if showVolume, playbackTopRowLayoutConfigured {
            let tier = currentControlTier
            volumeSliderWidthConstraint?.constant = volumeSliderWidth(for: tier)
        }
        if showVolume {
            updateVolumeMuteButtonIcon()
        }
    }

    private func effectivePlaybackVolume() -> Float {
        isUserVolumeMuted ? 0 : desiredPlaybackVolume
    }

    func applyEffectivePlaybackVolume() {
        guard audioOutputEnabled else { return }
        let volume = effectivePlaybackVolume()
        if mpvBackendActive {
            activeSession?.setVolume(volume)
        } else {
            player.isMuted = volume < 0.01
            player.volume = volume
        }
    }

    /// Clear an in-flight switch mute when the user (or a safety net) explicitly wants sound.
    private func clearSwitchMuteIfNeeded() {
        guard isMutedForSwitch else { return }
        isMutedForSwitch = false
        PlaybackTrace.emit("[DEBUG-playback] cleared stuck switch-mute")
    }

    private func volumeSpeakerSymbolName() -> String {
        if isUserVolumeMuted {
            return "speaker.slash.fill"
        }
        if desiredPlaybackVolume < 0.05 {
            return "speaker.fill"
        }
        if desiredPlaybackVolume < 0.34 {
            return "speaker.wave.1.fill"
        }
        if desiredPlaybackVolume < 0.67 {
            return "speaker.wave.2.fill"
        }
        return "speaker.wave.3.fill"
    }

    func updateVolumeMuteButtonIcon() {
        let symbol = volumeSpeakerSymbolName()
        let label = isUserVolumeMuted ? "Unmute" : "Mute"
        styleIconButton(volumeMuteButton, symbol: symbol, label: label, pointSize: 13)
    }

    @objc func volumeMuteButtonPressed() {
        guard audioOutputEnabled else { return }
        clearSwitchMuteIfNeeded()
        if isUserVolumeMuted {
            isUserVolumeMuted = false
            desiredPlaybackVolume = max(0.05, volumeLevelBeforeUserMute)
            volumeSlider.doubleValue = Double(desiredPlaybackVolume)
        } else {
            volumeLevelBeforeUserMute = max(desiredPlaybackVolume, 0.05)
            isUserVolumeMuted = true
        }
        applyEffectivePlaybackVolume()
        updateVolumeMuteButtonIcon()
    }

    @MainActor
    private func performAudioTrackHotSwap(_ track: AudioTrackInfo) async -> Bool {
        if mpvBackendActive, mpvPlaybackStarted, case .mpv(let trackID) = track.backendID {
            return await Task.detached { [alternateBackend] in
                alternateBackend.setAudioTrackID(trackID)
            }.value
        }
        if let item = player.currentItem, item.status == .readyToPlay {
            return await NativeAudioTrackSelection.select(track: track, on: item)
        }
        return false
    }

    private func updateAudioEQAvailability() {
        let available = mpvBackendActive && mpvPlaybackStarted && alternateBackend.supportsPlaybackEQ
        audioSettings.setEQControlsEnabled(available)
    }

    func applyPlaybackEQToActiveMpv() {
        guard mpvBackendActive, mpvPlaybackStarted, alternateBackend.supportsPlaybackEQ else { return }
        let bands = SettingsStore.shared.playbackEQBands
        // Flat EQ still ran lavfi and could color/glitch audio under SW present load.
        if bands.allSatisfy({ abs($0) < 0.05 }) {
            alternateBackend.clearPlaybackEQ()
        } else {
            alternateBackend.applyPlaybackEQ(gains: bands)
        }
    }

    @objc private func audioEQPresetChanged() {
        guard let raw = audioSettings.eqPresetPopUp.selectedItem?.representedObject as? String,
              let preset = PlaybackEQPreset(rawValue: raw) else { return }
        SettingsStore.shared.playbackEQPreset = preset
        if preset != .manual {
            SettingsStore.shared.playbackEQBands = preset.bandGains
            audioSettings.loadBandsFromStore()
        }
        applyPlaybackEQToActiveMpv()
    }

    @objc private func audioEQBandChanged() {
        SettingsStore.shared.playbackEQPreset = .manual
        if let item = audioSettings.eqPresetPopUp.itemArray.first(where: {
            ($0.representedObject as? String) == PlaybackEQPreset.manual.rawValue
        }) {
            audioSettings.eqPresetPopUp.select(item)
        }
        SettingsStore.shared.playbackEQBands = audioSettings.bandsFromSliders()
        applyPlaybackEQToActiveMpv()
    }

    private func makeSettingsSectionHeader(_ title: String, isFirst: Bool = false) -> NSView {
        let field = NSTextField(labelWithString: title.uppercased())
        field.font = .systemFont(ofSize: 11, weight: .semibold)
        field.textColor = .tertiaryLabelColor

        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 0
        container.translatesAutoresizingMaskIntoConstraints = false

        if !isFirst {
            let gap = NSView()
            gap.translatesAutoresizingMaskIntoConstraints = false
            gap.heightAnchor.constraint(equalToConstant: settingsSectionExtraGap).isActive = true
            container.addArrangedSubview(gap)
        }
        container.addArrangedSubview(field)
        return container
    }

    private func configureSettingsSegmentedControl(_ control: NSSegmentedControl, action: Selector) {
        control.segmentStyle = .rounded
        control.controlSize = .small
        control.target = self
        control.action = action
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        LaughTheme.installTealSegmentedCell(on: control)
    }

    private func makeSettingsCheckboxRow(title: String, checkbox: NSButton) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6

        checkbox.title = ""
        checkbox.attributedTitle = NSAttributedString(string: "")
        checkbox.setAccessibilityLabel(title)

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(checkbox)
        row.addArrangedSubview(label)
        return row
    }

    private func makeSettingsSegmentedRow(title: String, control: NSSegmentedControl) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.required, for: .horizontal)

        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        row.addArrangedSubview(control)
        return row
    }

    private func makeSettingsPopUpRow(title: String, popUp: NSPopUpButton) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.required, for: .horizontal)

        popUp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        popUp.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        row.addArrangedSubview(label)
        row.addArrangedSubview(popUp)
        return row
    }

    private func formattedAspectRatioName(_ ratio: CGFloat) -> String {
        let presets: [(String, CGFloat)] = [
            ("16:9", 16.0 / 9.0),
            ("4:3", 4.0 / 3.0),
            ("21:9", 21.0 / 9.0),
            ("1:1", 1.0)
        ]
        for preset in presets where abs(ratio - preset.1) < 0.04 {
            return preset.0
        }
        return String(format: "%.2f:1", ratio)
    }

    func refreshWindowAspectFromSettings() {
        applyWindowAspectFromSettings()
        syncVideoSettingsControlsFromStore()
    }

    func applyWindowAspectFromSettings() {
        guard !playbackPrepareActive, !fallbackInProgress else {
            pendingWindowAspectRefresh = true
            return
        }
        delegate?.playerViewController(self, didRequestWindowAspectRatio: resolvedWindowAspectRatio())
    }

    /// Aspect ratio to enforce on the main window, or nil when the library/empty/image studio should resize freely.
    func resolvedWindowAspectRatio() -> CGFloat? {
        // Image studio is a padded layout — never lock the window to the photo aspect
        // (that snaps the frame back after live resize).
        guard activeMediaKind == .video else { return nil }

        let store = SettingsStore.shared
        switch store.windowAspectPreset {
        case .auto:
            guard store.lockAspectRatioEnabled else { return nil }
            guard let mediaRatio = currentMediaAspectRatio(), mediaRatio > 0 else { return nil }
            return mediaRatio
        case .widescreen, .standard, .ultrawide, .square:
            return store.windowAspectPreset.aspectRatio
        }
    }

    func updateLockAspectControlAvailability() {
        let isAuto = SettingsStore.shared.windowAspectPreset == .auto
        lockAspectCheckbox.isEnabled = isAuto
        lockAspectCheckbox.alphaValue = isAuto ? 1 : 0.5
        if !isAuto {
            lockAspectCheckbox.toolTip = "Available when Aspect is set to Auto."
        } else {
            lockAspectCheckbox.toolTip = "Lock the window to the video's detected aspect ratio."
        }
    }

    private func makeSettingsLabeledRow(title: String, control: NSControl) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.setContentHuggingPriority(.required, for: .horizontal)

        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        row.addArrangedSubview(control)
        return row
    }

    func applyVideoFitMode(_ mode: VideoFitMode) {
        playerSurfaceView.videoGravity = mode == .fill ? .resizeAspectFill : .resizeAspect
    }

    private func startPlaybackAtPreferredRate() {
        // Play must never leave a stuck switch-mute or zeroed AVPlayer volume behind —
        // common after freeze recovery / item rebind / long HEVC sessions.
        if isMutedForSwitch {
            restoreAudioAfterSwitchSmoothly()
        } else {
            ensureLaughVolumeIfPlaying()
        }
        if mpvBackendActive {
            activeSession?.setRate(preferredPlaybackRate)
            activeSession?.play()
        } else {
            player.play()
            if preferredPlaybackRate != 1.0 {
                player.rate = preferredPlaybackRate
            }
            // Re-assert volume after play(); some AVPlayer stalls clear mute flags only briefly.
            ensureLaughVolumeIfPlaying()
        }
        updatePlayPauseButtonIcon()
    }

    private func installPlayToEndObserver() {
        guard playToEndObserver == nil else { return }
        playToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.handlePlaybackEnded(notification)
        }
    }

    private func handlePlaybackEnded(_ notification: Notification) {
        playbackEndedCount += 1
        if hlsStreamActive, let session = hlsStreamSession, !session.progress.ended,
           let item = notification.object as? AVPlayerItem, item === player.currentItem {
            // End of a stalled-download playlist, not of the movie.
            let rawLocal = CMTimeGetSeconds(player.currentTime())
            let localSec = rawLocal.isFinite ? max(0, rawLocal) : 0
            if session.progress.segmentedDurationSec >= localSec + ProgressiveHLSPolicy.resumeCushionSec {
                reattachHLSStream(at: localSec)
            } else {
                hlsEdgeHoldSec = localSec
                player.pause()
                updatePlayPauseButtonIcon()
                showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: session.sourceURL))
                compatibilityBannerShowsStillDownloading = true
            }
            return
        }
        guard let item = notification.object as? AVPlayerItem, item === player.currentItem else { return }

        if extendProgressivePlaybackIfNeeded(force: true) {
            return
        }

        if handleIncompleteTipEndOfStreamIfNeeded() {
            return
        }

        if let source = playbackSourceURL ?? currentMediaURL, !isGeneratedFallbackURL(source) {
            PlaybackResumeStore.clear(for: source)
        }

        if !queue.isEmpty {
            playNextInQueue()
            return
        }

        guard SettingsStore.shared.loopPlaybackEnabled else { return }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            self?.startPlaybackAtPreferredRate()
            self?.updatePlayPauseButtonIcon()
        }
    }

    /// Tip package reached EOS: soft-land while still downloading, or kick full remux if the
    /// source just finished (watcher may not have fired yet).
    @discardableResult
    private func handleIncompleteTipEndOfStreamIfNeeded() -> Bool {
        guard activePreviewRefusesExtend, isPreviewPlaybackActive else { return false }
        guard let sourceURL = playbackSourceURL ?? currentMediaURL,
              let fullTargetURL = activePreviewFullTargetURL,
              let previewURL = observedItemPlayableURL else { return false }

        let incomplete = IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL)

        let oversizedNoFullTwin = FFmpegVideoFallback.sourceTooLargeForRetainedRemux(sourceURL)
        if IncompletePlaybackUpgrade.shouldUpgradeAtTipEndOfStream(
            refusesExtend: true,
            sourceIncomplete: incomplete
        ), !oversizedNoFullTwin {
            beginFullRemuxUpgradeAfterDownloadComplete(
                previewURL: previewURL,
                fullTargetURL: fullTargetURL,
                sourceURL: sourceURL,
                generation: videoLoadGeneration,
                sessionToken: fallbackSessionToken
            )
            // Tip already ended — hold the session until full remux attaches (don't EOS-clean).
            player.pause()
            if isMutedForSwitch {
                restoreAudioAfterSwitchSmoothly()
            }
            updatePlayPauseButtonIcon()
            PlaybackTrace.emit(
                "[DEBUG-fallback] tip EOS after download complete — waiting for full remux path=\(sourceURL.lastPathComponent)"
            )
            return true
        }

        if IncompletePlaybackUpgrade.shouldSoftLandTipEndOfStream(
            refusesExtend: true,
            sourceIncomplete: incomplete
        ) || (activePreviewRefusesExtend && oversizedNoFullTwin) {
            let nextStart = IncompletePlaybackUpgrade.nextSeekWindowStartSec(
                windowStartSec: activeSeekWindowStartSec,
                playableSec: activePlayableDurationSec
            )
            let absoluteEnd = max(0, activeSeekWindowStartSec) + max(0, activePlayableDurationSec)
            let sourceDuration = activePreviewSourceDurationSec
            // Oversized tip-only sessions never get a full remux twin — they must chain
            // seek windows the same way incomplete downloads do.
            let tipOnlySession = incomplete || oversizedNoFullTwin
            if tipOnlySession,
               IncompletePlaybackUpgrade.shouldChainSeekWindowAtPackageEndOfStream(
                   refusesExtend: true,
                   tipOnlySession: tipOnlySession,
                   absolutePackageEndSec: absoluteEnd,
                   sourceDurationSec: sourceDuration,
                   tipPackageCapSec: FFmpegVideoFallback.incompleteTipPackageCapSec
               ) {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-fallback] tip/window EOS → chain seek window t=%.1fs (end=%.1fs) oversized=%@ path=%@",
                    nextStart,
                    absoluteEnd,
                    oversizedNoFullTwin ? "true" : "false",
                    sourceURL.lastPathComponent
                ))
                // EOS already zeroed rate — force resume so the next window keeps playing.
                pendingResumePlayingAfterLoad = true
                hideCompatibilityFailure()
                if incomplete {
                    startIncompleteDownloadCompletionWatch(
                        previewURL: previewURL,
                        fullTargetURL: fullTargetURL,
                        sourceURL: sourceURL,
                        generation: videoLoadGeneration,
                        sessionToken: fallbackSessionToken
                    )
                }
                updatePlayPauseButtonIcon()
                // Defer off DidPlayToEndTime / display-cycle — chaining attach mid-layout
                // SIGSEGVs DesignLibrary on Tahoe (same class as seek-window scrub attach).
                let generation = videoLoadGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, generation == self.videoLoadGeneration else { return }
                    self.performIncompleteSeekWindow(to: nextStart, continuingPlayback: true)
                }
                return true
            }

            // Pull back from the last frame so the next Play does not instantly re-fire EOS.
            let safeTip = IncompletePlaybackUpgrade.clampSeekIntoTipPackage(
                targetSec: activePlayableDurationSec,
                playableSec: activePlayableDurationSec,
                refusesExtend: true
            ) ?? IncompletePlaybackUpgrade.tipSeekBarMaxSec(playableSec: activePlayableDurationSec)
            player.pause()
            if isMutedForSwitch {
                restoreAudioAfterSwitchSmoothly()
            }
            if safeTip > 0.5 {
                player.seek(
                    to: CMTime(seconds: safeTip, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
            }
            if incomplete {
                showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: sourceURL))
                // Tip EOS must not orphan the upgrade watcher — download often finishes while
                // the tip is soft-landed/paused, and Play alone should not be required.
                startIncompleteDownloadCompletionWatch(
                    previewURL: previewURL,
                    fullTargetURL: fullTargetURL,
                    sourceURL: sourceURL,
                    generation: videoLoadGeneration,
                    sessionToken: fallbackSessionToken
                )
            }
            tipPackageBoundaryHandlingActive = false
            updatePlayPauseButtonIcon()
            PlaybackTrace.emit(
                "[DEBUG-fallback] tip package EOS soft-land incomplete=\(incomplete) oversized=\(oversizedNoFullTwin) path=\(sourceURL.lastPathComponent)"
            )
            return true
        }

        tipPackageBoundaryHandlingActive = false
        return false
    }

    @objc private func videoFitChanged() {
        let mode: VideoFitMode = videoFitModeControl.selectedSegment == 1 ? .fill : .fit
        SettingsStore.shared.videoFitMode = mode
        applyVideoFitMode(mode)
        videoFitModeControl.needsDisplay = true
    }

    @objc private func windowAspectChanged() {
        let index = windowAspectControl.selectedSegment
        let presets = WindowAspectPreset.selectablePresets
        guard index >= 0, index < presets.count else { return }
        SettingsStore.shared.windowAspectPreset = presets[index]
        updateLockAspectControlAvailability()
        applyWindowAspectFromSettings()
        windowAspectControl.needsDisplay = true
    }

    @objc private func playbackSpeedChanged() {
        let index = max(0, min(Int(playbackSpeedSlider.integerValue), PlaybackSpeedSteps.rates.count - 1))
        applyPlaybackSpeed(PlaybackSpeedSteps.rates[index])
    }

    @objc private func playbackSpeedStepDown() {
        let index = PlaybackSpeedSteps.index(for: preferredPlaybackRate)
        guard index > 0 else { return }
        applyPlaybackSpeed(PlaybackSpeedSteps.rates[index - 1])
    }

    @objc private func playbackSpeedStepUp() {
        let index = PlaybackSpeedSteps.index(for: preferredPlaybackRate)
        guard index < PlaybackSpeedSteps.rates.count - 1 else { return }
        applyPlaybackSpeed(PlaybackSpeedSteps.rates[index + 1])
    }

    @objc func playbackSourceChanged() {
        guard !suppressPlaybackSourceAction else { return }
        guard playbackSourcePopUp.isEnabled else { return }
        guard let source = playbackSourceURL ?? currentMediaURL else { return }

        let resumeTime: CMTime
        if mpvBackendActive, let session = activeSession {
            resumeTime = CMTime(seconds: session.currentTimeSec, preferredTimescale: 600)
        } else {
            resumeTime = player.currentTime()
        }
        let wantsCompatibility = playbackSourcePopUp.indexOfSelectedItem == 1

        if wantsCompatibility {
            guard let cached = FFmpegVideoFallback.cachedPlayableURL(for: source) else { return }
            if activePlaybackFileURL?.standardizedFileURL == cached.standardizedFileURL { return }
            pendingStartTimeAfterLoad = resumeTime
            videoLoadGeneration += 1
            resolveAndAttach(playableURL: cached, sourceURL: source, generation: videoLoadGeneration)
            return
        }

        if activePlaybackFileURL?.standardizedFileURL == source.standardizedFileURL { return }
        loadVideo(url: source, replaceCurrent: false, startAt: resumeTime)
    }

    @objc private func lockAspectChanged() {
        let enabled = lockAspectCheckbox.state == .on
        SettingsStore.shared.lockAspectRatioEnabled = enabled
        applyWindowAspectFromSettings()
    }

    @objc private func loopPlaybackChanged() {
        SettingsStore.shared.loopPlaybackEnabled = loopPlaybackCheckbox.state == .on
    }

    private func ensureSettingsTabRowsAboveContent() {
        rightSettingsSheet.addSubview(settingsColumnFillView, positioned: .below, relativeTo: settingsScrollClipHost)
        // Hairline must stay above the wash fill (same stacking as Info’s trailing edge).
        rightSettingsSheet.addSubview(
            settingsLeadingDivider,
            positioned: .above,
            relativeTo: settingsColumnFillView
        )
        rightSettingsSheet.addSubview(videoSettingsTabsRow, positioned: .above, relativeTo: settingsScrollClipHost)
        rightSettingsSheet.addSubview(imageSettingsTabsRow, positioned: .above, relativeTo: settingsScrollClipHost)
        settingsScrollClipHost.addSubview(settingsTopOverflowFade, positioned: .above, relativeTo: settingsScrollView)
        settingsScrollClipHost.addSubview(settingsBottomOverflowFade, positioned: .above, relativeTo: settingsScrollView)
        rightSettingsSheet.addSubview(imageStudioCommitFooter, positioned: .above, relativeTo: settingsScrollClipHost)
    }

    func showSettingsSheet() {
        guard activeMediaKind != .empty else { return }
        guard playbackLibraryOverlay == .closed else { return }
        rightSettingsSheet.isHidden = false
        syncSettingsPanelGeometry()
        styleRightSettingsPanel()
        refreshImmersiveChromePinnedState()
        ensureSettingsTabRowsAboveContent()
        updateSettingsTabVisibility()
        applySettingsPanelAccentChrome()
        syncVideoSettingsControlsFromStore()
        if activeMediaKind == .video {
            if isSubtitlePlaybackReady() {
                Task { await refreshSubtitleSettings(syncPlayback: true, applyAppearance: false) }
            } else {
                syncSubtitleTrackPopUpsToCache()
            }
        }
        if activeMediaKind == .image {
            showLeftImageInfoSheet()
            updateImageZoomPercentLabel()
            updateImageStudioLayoutInsets()
            updateImageStudioCommitFooter()
        } else {
            hideLeftImageInfoSheet()
        }
        view.layoutSubtreeIfNeeded()
        raisePlaybackChromeToFront()
        installOutsideClickMonitor()
        syncEdgeHotZoneAffordances()
        scheduleSettingsContentBottomInsetUpdate()
        if activeMediaKind == .video, selectedVideoSettingsTabIndex == 2, !isSubtitlePlaybackReady() {
            Task { await refreshSubtitleSettings(syncPlayback: false, applyAppearance: false) }
        }
    }

    func currentMediaAspectRatio() -> CGFloat? {
        if let size = lastVideoSize, size.height > 0 {
            return size.width / size.height
        }
        if let size = lastImageSize, size.height > 0 {
            return size.width / size.height
        }
        return nil
    }

    func hideSettingsSheet() {
        guard !rightSettingsSheet.isHidden else { return }
        // Mark hidden first so geometry sync keeps width collapsed (does not re-expand).
        rightSettingsSheet.isHidden = true
        syncSettingsPanelGeometry()
        if activeMediaKind == .image {
            updateImageStudioLayoutInsets()
        }
        if usesImmersiveChrome, playbackLibraryOverlay == .closed {
            noteImmersiveChromePointerActivity()
        }
        view.layoutSubtreeIfNeeded()
        raisePlaybackChromeToFront()
        removeOutsideClickMonitorIfNoSheetsVisible()
        syncEdgeHotZoneAffordances()
    }

    func showFullMediaLibrary() {
        installLibraryChromeIfNeeded()
        playbackLibraryOverlay = .closed
        librarySidebar.isHidden = false
        libraryBrowse.isHidden = false
        hidePlaybackMiniPreview()
        librarySidebar.reloadRoots()
        // Grid scan can be slow for large folders — keep UI responsive at launch.
        switch mediaLibraryController.sidebarMode {
        case .folder where mediaLibraryController.currentDirectoryURL != nil,
             .recentHeader,
             .favoritesHeader:
            libraryBrowse.reloadContent()
        case .none, .folder:
            libraryBrowse.refresh()
        }
        playerSurfaceView.isHidden = true
        openButton.isHidden = true
        hintLabel.isHidden = true
        raisePlaybackChromeToFront()
        relayoutLibraryChromeForTitleBar()
    }

    func showPlaybackLibrarySidebarOnly() {
        guard activeMediaKind != .empty else {
            showFullMediaLibrary()
            return
        }
        // Image + video both use full folder management with media in the mini preview.
        showPlaybackLibraryPanel()
    }

    /// Full folder-management library during playback: sidebar + browse, current media in bottom-right mini preview.
    private func showPlaybackLibraryPanel() {
        if activeMediaKind == .image {
            showImageStudioLibraryPanel()
            return
        }
        guard activeMediaKind == .video else {
            showFullMediaLibrary()
            return
        }

        presentPlaybackLibraryOverlay()
    }

    /// Full folder-management library (like video), with the open photo in the bottom-right mini preview.
    private func showImageStudioLibraryPanel() {
        presentPlaybackLibraryOverlay()
    }

    /// Shared open path for video/image folder management during playback.
    private func presentPlaybackLibraryOverlay() {
        installLibraryChromeIfNeeded()
        // Mark overlay open before dismissing settings so immersive chrome does not
        // animate the playback bar back in (hideSettingsSheet notes pointer activity).
        playbackLibraryOverlay = .sidebarAndBrowse
        immersiveChromeHideWorkItem?.cancel()
        immersiveChromeHideWorkItem = nil
        immersiveChromeVisible = false

        hideSettingsSheet()
        hideLeftImageInfoSheet()
        applyLibraryBrowseLayoutMode(dockedForImageStudio: false)
        librarySidebar.isHidden = false
        libraryBrowse.isHidden = false
        librarySidebar.reloadRoots()
        revealCurrentMediaFolderInLibrary()
        if mediaLibraryController.sidebarMode == .none {
            selectFallbackLibrarySidebarDestination()
        }
        librarySidebar.refresh()
        libraryBrowse.reloadContent()

        playerSurfaceView.isHidden = true
        imageSurfaceView.isHidden = true
        imageFolderCarousel.isHidden = true
        imageStudioMetaBar.isHidden = true
        imageControlsContainer.isHidden = true
        controlsContainer.isHidden = true
        applyPlaybackBarVisible(false, animated: false)
        showPlaybackMiniPreview()
        if activeMediaKind == .image {
            updateImageStudioLayoutInsets()
        }
        installOutsideClickMonitor()
        raisePlaybackChromeToFront()
        relayoutLibraryChromeForTitleBar()
        syncPlaybackBarVisibilityForCurrentState()
        setImmersiveChromeVisible(false, animated: false)
        syncEdgeHotZoneAffordances()
        view.layoutSubtreeIfNeeded()
    }

    /// Point folder management at the open file's folder, whether or not it lives under a
    /// library root. Runs once per opened file: after that, wherever the user browsed to is
    /// where reopening the panel leaves them.
    private func revealCurrentMediaFolderInLibrary() {
        libraryBrowse.isHidden = false
        guard pendingLibraryFolderReveal else { return }
        guard let mediaURL = currentMediaURL ?? activePlaybackFileURL else {
            selectFallbackLibrarySidebarDestination()
            return
        }
        pendingLibraryFolderReveal = false
        let folder = mediaURL.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent()
        mediaLibraryController.revealFolder(folder)
    }

    private func selectFallbackLibrarySidebarDestination() {
        if !mediaLibraryController.roots.isEmpty {
            mediaLibraryController.selectSidebarRow(mediaLibraryController.firstRootRowIndex())
            return
        }
        // Recents header is always row 0.
        mediaLibraryController.selectSidebarRow(0)
    }

    private func syncPlaybackLibraryBrowseExpansion() {
        guard activeMediaKind != .empty else { return }

        switch mediaLibraryController.sidebarMode {
        case .folder, .recentHeader, .favoritesHeader:
            if playbackLibraryOverlay == .sidebarOnly {
                expandPlaybackLibraryBrowse()
            }
        case .none:
            // Keep browse visible during folder management. Hiding on `.none` raced with
            // `reloadRoots()` clearing selection and left an empty black content area.
            break
        }
    }

    private func expandPlaybackLibraryBrowse() {
        guard activeMediaKind != .empty else { return }
        presentPlaybackLibraryOverlay()
    }

    private func collapsePlaybackLibraryBrowseOnly() {
        // Playback library always keeps sidebar + browse together.
        guard playbackLibraryOverlay == .sidebarAndBrowse else { return }
    }

    func collapsePlaybackLibraryOverlay() {
        guard activeMediaKind != .empty else { return }
        playbackLibraryOverlay = .closed
        librarySidebar.isHidden = true
        libraryBrowse.isHidden = true
        hidePlaybackMiniPreview()
        restoreMainPlaybackSurface()
        if activeMediaKind == .image {
            syncImageStudioFilmstripVisibility()
            refreshImageStudioMetaBar()
            // Return to image-studio default: right adjust panel visible, padded photo.
            if rightSettingsSheet.isHidden {
                showSettingsSheet()
            }
            updateImageStudioLayoutInsets()
        }
        removeOutsideClickMonitorIfNoSheetsVisible()
        raisePlaybackChromeToFront()
        if usesImmersiveChrome {
            noteImmersiveChromePointerActivity()
        } else {
            refreshImmersiveChromePinnedState()
        }
        syncEdgeHotZoneAffordances()
        resyncPlaybackSurfaceGeometry()
    }

    func hideMediaLibrary() {
        if activeMediaKind == .empty { return }
        collapsePlaybackLibraryOverlay()
    }

    private func restoreMainPlaybackSurface() {
        switch activeMediaKind {
        case .empty:
            break
        case .video:
            playerSurfaceView.isHidden = false
            applyPlaybackBarVisible(immersiveChromeVisible, animated: false)
        case .image:
            imageSurfaceView.isHidden = false
            applyPlaybackBarVisible(immersiveChromeVisible, animated: false)
        }
    }

    private func showPlaybackMiniPreview() {
        updateMiniPreviewLayout()
        switch activeMediaKind {
        case .video:
            playbackMiniPreview.showVideo(player: player)
            updatePlayPauseButtonIcon()
        case .image:
            playbackMiniPreview.showImage(imageSurfaceView.image)
        case .empty:
            playbackMiniPreview.isHidden = true
            return
        }
        playbackMiniPreview.isHidden = false
        raisePlaybackMiniPreviewAboveLibrary()
    }

    private func updateMiniPreviewLayout() {
        guard libraryChromeInstalled else { return }
        let size = PlaybackMiniPreviewMetrics.preferredSize(forContentWidth: max(view.bounds.width, 1))
        miniPreviewWidthConstraint?.constant = size.width
        miniPreviewHeightConstraint?.constant = size.height
        playbackMiniPreview.applyLayoutScale(forWidth: size.width)
    }

    private func hidePlaybackMiniPreview() {
        playbackMiniPreview.isHidden = true
        playbackMiniPreview.clearContent()
    }

    private func closePlaybackFromMiniPreview() {
        commandStopAndClose()
    }

    private func dismissSidePanelsForFocusedPlayback() {
        hideSettingsSheet()
        hideMediaLibrary()
    }

    func mediaLibraryDidSelectMedia(url: URL, kind: DroppedMediaKind) {
        queue.removeAll()
        playbackHistory.removeAll()
        // Match context-menu Play: leave folder-management / mini-preview and open full.
        dismissSidePanelsForFocusedPlayback()
        switch kind {
        case .video:
            loadVideo(url: url, replaceCurrent: true)
        case .image:
            loadImage(url: url)
        case .unsupported:
            showUnsupportedFileMessage("Unsupported file type.")
        }
    }

    private func isTransientMenuWindow(_ window: NSWindow?) -> Bool {
        guard let window, window !== view.window else { return false }
        if window.level == .popUpMenu { return true }
        let name = String(describing: type(of: window))
        return name.contains("Menu") || name.contains("Popup")
    }

    private func activePlaybackBarInView() -> NSView {
        activeMediaKind == .image ? imageControlsContainer : controlsContainer
    }

    private func isClickOnPlaybackBar(for event: NSEvent) -> Bool {
        let bar = activePlaybackBarInView()
        guard !bar.isHidden else { return false }
        let pointInView = view.convert(event.locationInWindow, from: nil)
        return bar.frame.contains(pointInView)
    }

    private func isSettingsToggleButtonClick(for event: NSEvent) -> Bool {
        let pointInView = view.convert(event.locationInWindow, from: nil)
        guard let hitView = view.hitTest(pointInView) else { return false }
        let button = activeMediaKind == .image ? imageSettingsButton : settingsButton
        return hitView === button || hitView.isDescendant(of: button)
    }

    private func isImageInfoToggleButtonClick(for event: NSEvent) -> Bool {
        guard activeMediaKind == .image else { return false }
        let pointInView = view.convert(event.locationInWindow, from: nil)
        guard let hitView = view.hitTest(pointInView) else { return false }
        return hitView === imageInfoButton || hitView.isDescendant(of: imageInfoButton)
    }

    private func shouldKeepSettingsSheetOpen(for event: NSEvent) -> Bool {
        if suppressSettingsDismissForColorPicker { return true }
        let pointInView = view.convert(event.locationInWindow, from: nil)
        // Filmstrip / meta / tools always keep the column — even when they overlap the close strip.
        if isPointOverImageStudioBottomChrome(pointInView) { return true }
        if isPointInRightSettingsCloseZone(pointInView) { return false }
        if rightSettingsSheet.frame.contains(pointInView) { return true }
        if !leftImageInfoSheet.isHidden, leftImageInfoSheet.frame.contains(pointInView) { return true }
        // Image studio: keep the edit column open when clicking photo / chrome,
        // but allow the toolbar Settings gear to toggle it (handled separately).
        if activeMediaKind == .image {
            if !imageSurfaceView.isHidden, imageSurfaceView.frame.contains(pointInView) {
                return true
            }
            if !imageControlsContainer.isHidden, imageControlsContainer.frame.contains(pointInView) {
                // Let the Settings gear through so it can close the column.
                if isSettingsToggleButtonClick(for: event) { return false }
                return true
            }
            return true
        }
        if isClickOnPlaybackBar(for: event) { return false }
        if isTransientMenuWindow(event.window) { return true }
        if isColorPickerAuxiliaryWindow(event.window) { return true }
        return false
    }

    private func isSettingsPanelFullyOpen() -> Bool {
        !rightSettingsSheet.isHidden && (settingsPanelWidthConstraint?.constant ?? 0) > 1
    }

    private func isPointInLeftLibraryOpenZone(_ point: NSPoint) -> Bool {
        guard !isPointOverImageStudioBottomChrome(point) else { return false }
        return EdgeHotZoneGeometry.isInLeftOpenZone(point: point, bounds: view.bounds)
    }

    private func isPointInRightSettingsOpenZone(_ point: NSPoint) -> Bool {
        guard !isPointOverImageStudioBottomChrome(point) else { return false }
        guard !isSettingsPanelFullyOpen() else { return false }
        return EdgeHotZoneGeometry.isInRightOpenZone(point: point, bounds: view.bounds)
    }

    private func isPointInRightSettingsCloseZone(_ point: NSPoint) -> Bool {
        guard isSettingsPanelFullyOpen() else { return false }
        guard !isPointOverImageStudioBottomChrome(point) else { return false }
        return EdgeHotZoneGeometry.isInRightCloseZone(
            point: point,
            bounds: view.bounds,
            sheetLeadingX: rightSettingsSheet.frame.minX
        )
    }

    /// Resolve which panel action a point would trigger (does not perform it).
    private func edgeHotZoneAction(at point: NSPoint) -> (() -> Void)? {
        guard activeMediaKind != .empty, playbackLibraryOverlay == .closed else { return nil }
        // Outer rim is for window resize — never arm a panel toggle there.
        if EdgeHotZoneGeometry.isInWindowResizeRim(point: point, bounds: view.bounds) {
            return nil
        }
        if isPointInLeftLibraryOpenZone(point) {
            return { [weak self] in self?.showPlaybackLibrarySidebarOnly() }
        }
        if isPointInRightSettingsCloseZone(point) {
            return { [weak self] in self?.hideSettingsSheet() }
        }
        if isPointInRightSettingsOpenZone(point) {
            return { [weak self] in self?.showSettingsSheet() }
        }
        return nil
    }

    /// Track edge intent without consuming events — resize / window-drag always get the mouseDown.
    private func noteEdgeHotZoneMouseEvent(_ event: NSEvent) {
        let point = view.convert(event.locationInWindow, from: nil)
        switch event.type {
        case .leftMouseDown:
            pendingEdgeHotZoneAction = edgeHotZoneAction(at: point)
            edgeHotZoneMouseDownPoint = pendingEdgeHotZoneAction == nil ? nil : point
        case .leftMouseDragged:
            guard let start = edgeHotZoneMouseDownPoint else { return }
            if !EdgeHotZoneGeometry.isClickNotDrag(from: start, to: point) {
                pendingEdgeHotZoneAction = nil
                edgeHotZoneMouseDownPoint = nil
            }
        case .leftMouseUp:
            let action = pendingEdgeHotZoneAction
            let start = edgeHotZoneMouseDownPoint
            pendingEdgeHotZoneAction = nil
            edgeHotZoneMouseDownPoint = nil
            guard let action, let start else { return }
            guard EdgeHotZoneGeometry.isClickNotDrag(from: start, to: point) else { return }
            action()
        default:
            break
        }
    }

    private func isPointOverImageStudioBottomChrome(_ point: NSPoint) -> Bool {
        guard activeMediaKind == .image else { return false }
        if !imageFolderCarousel.isHidden {
            let rect = imageFolderCarousel.convert(imageFolderCarousel.bounds, to: view)
            if rect.contains(point) { return true }
        }
        if !imageStudioMetaBar.isHidden {
            let rect = imageStudioMetaBar.convert(imageStudioMetaBar.bounds, to: view)
            if rect.contains(point) { return true }
        }
        if !imageControlsContainer.isHidden {
            let rect = imageControlsContainer.convert(imageControlsContainer.bounds, to: view)
            if rect.contains(point) { return true }
        }
        return false
    }

    private func installEdgeHotZoneClickMonitorIfNeeded() {
        guard edgeHotZoneClickMonitor == nil else { return }
        edgeHotZoneClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]
        ) { [weak self] event in
            guard let self else { return event }
            guard event.window === self.view.window else { return event }
            // Always pass the event through so window resize / drag can start.
            self.noteEdgeHotZoneMouseEvent(event)
            return event
        }
    }

    private func removeEdgeHotZoneClickMonitor() {
        if let edgeHotZoneClickMonitor {
            NSEvent.removeMonitor(edgeHotZoneClickMonitor)
            self.edgeHotZoneClickMonitor = nil
        }
        pendingEdgeHotZoneAction = nil
        edgeHotZoneMouseDownPoint = nil
    }

    private func isColorPickerAuxiliaryWindow(_ window: NSWindow?) -> Bool {
        guard let window, window !== view.window else { return false }
        let name = String(describing: type(of: window)).lowercased()
        return name.contains("popover") || name.contains("colorpanel") || name.contains("colorpicker")
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            guard self.view.window != nil else { return event }
            let pointInView = self.view.convert(event.locationInWindow, from: nil)

            // Edge open/close is handled by the non-consuming edge monitor (click vs drag).
            // Do not steal mouseDown here — that breaks window resize.

            if !self.rightSettingsSheet.isHidden {
                if self.isSettingsToggleButtonClick(for: event) {
                    self.hideSettingsSheet()
                    return nil
                }
                if self.isImageInfoToggleButtonClick(for: event) {
                    return event
                }
                if self.shouldKeepSettingsSheetOpen(for: event) {
                    return event
                }
                self.hideSettingsSheet()
            }

            if self.playbackLibraryOverlay != .closed, self.activeMediaKind != .empty {
                if self.librarySidebar.frame.contains(pointInView)
                    || self.libraryBrowse.frame.contains(pointInView)
                    || self.playbackMiniPreview.frame.contains(pointInView) {
                    return event
                }
                if self.libraryButton.frame.contains(pointInView)
                    || self.imageLibraryButton.frame.contains(pointInView) {
                    return event
                }
                self.collapsePlaybackLibraryOverlay()
            }

            return event
        }
    }

    private func removeOutsideClickMonitorIfNoSheetsVisible() {
        if rightSettingsSheet.isHidden, playbackLibraryOverlay == .closed {
            removeOutsideClickMonitor()
        }
    }

    private func removeOutsideClickMonitor() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    private func handleMouseMoved(_ point: NSPoint) {
        guard view.bounds.contains(point) else {
            handlePointerLeftContentView()
            return
        }
        noteImmersiveChromePointerActivity()
        guard !dragSessionActive else {
            return
        }

        let isInLeftHotZone = isPointInLeftLibraryOpenZone(point)
        let isInRightOpenZone = isPointInRightSettingsOpenZone(point)
        let isInRightCloseZone = isPointInRightSettingsCloseZone(point)
        let inAnyEdgeZone = isInLeftHotZone || isInRightOpenZone || isInRightCloseZone

        // Soft hover strip + pointer cursor (click still handled by click-vs-drag monitor).
        syncLeftEdgeHotZoneAffordance(pointerInZone: isInLeftHotZone)
        syncRightEdgeHotZoneAffordance(pointerInZone: isInRightOpenZone || isInRightCloseZone)
        setEdgeHotZonePointerCursor(inAnyEdgeZone)
    }

    private func syncEdgeHotZoneAffordances() {
        syncEdgeHotZoneStripInsets()
        syncLeftEdgeHotZoneAffordance()
        syncRightEdgeHotZoneAffordance()
    }

    /// Lift the soft strip ends above the filmstrip / meta bar so rounding isn’t buried under chrome.
    private func syncEdgeHotZoneStripInsets() {
        let bottom = edgeHotZoneBottomChromeHeight()
        leftEdgeHotZoneAffordance.bottomContentInset = bottom
        rightEdgeHotZoneAffordance.bottomContentInset = bottom
    }

    private func edgeHotZoneBottomChromeHeight() -> CGFloat {
        guard activeMediaKind == .image else { return 0 }
        var height: CGFloat = 0
        if !imageFolderCarousel.isHidden, (imageCarouselHeightConstraint?.constant ?? 0) > 1 {
            height += imageCarouselHeight
        }
        if !imageStudioMetaBar.isHidden {
            height += imageMetaBarHeight
        }
        return height
    }

    private func syncLeftEdgeHotZoneAffordance(pointerInZone: Bool? = nil) {
        let canReveal = activeMediaKind != .empty && playbackLibraryOverlay == .closed
        guard canReveal else {
            leftEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: true)
            if playbackLibraryOverlay != .closed || activeMediaKind == .empty {
                setEdgeHotZonePointerCursor(false)
            }
            return
        }
        let inZone: Bool
        if let pointerInZone {
            inZone = pointerInZone
        } else if let window = view.window {
            let mouse = window.mouseLocationOutsideOfEventStream
            let point = view.convert(mouse, from: nil)
            inZone = isPointInLeftLibraryOpenZone(point)
        } else {
            inZone = false
        }
        leftEdgeHotZoneAffordance.setVisible(inZone, emphasized: true, animated: true)
    }

    private func syncRightEdgeHotZoneAffordance(pointerInZone: Bool? = nil) {
        let canReveal = activeMediaKind != .empty && playbackLibraryOverlay == .closed
        guard canReveal else {
            rightEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: true)
            return
        }

        let settingsOpen = isSettingsPanelFullyOpen()
        // Closed: strip on the window trailing edge (open). Open: strip just left of the column (close).
        rightEdgeHotZoneToWindowTrailingConstraint?.isActive = !settingsOpen
        rightEdgeHotZoneToSidebarLeadingConstraint?.isActive = settingsOpen

        let inZone: Bool
        if let pointerInZone {
            inZone = pointerInZone
        } else if let window = view.window {
            let mouse = window.mouseLocationOutsideOfEventStream
            let point = view.convert(mouse, from: nil)
            inZone = isPointInRightSettingsOpenZone(point) || isPointInRightSettingsCloseZone(point)
        } else {
            inZone = false
        }
        rightEdgeHotZoneAffordance.setVisible(inZone, emphasized: true, animated: true)
    }

    private func handlePointerLeftContentView() {
        scheduleImmersiveChromeHide()
        restoreImmersivePlaybackCursor()
        setEdgeHotZonePointerCursor(false)
        syncLeftEdgeHotZoneAffordance(pointerInZone: false)
        syncRightEdgeHotZoneAffordance(pointerInZone: false)
        // Settings stays open for in-panel interaction; outside-click monitor dismisses it.
        guard rightSettingsSheet.isHidden else { return }
        hideSettingsSheet()
    }

    // MARK: - Immersive window chrome (auto-hide title bar + playback bar)

    private var usesImmersiveChrome: Bool {
        activeMediaKind == .video || activeMediaKind == .image
    }

    /// Library-only main view: title bar + traffic lights stay visible (no auto-hide).
    private var titleBarChromeAlwaysVisible: Bool {
        activeMediaKind == .empty
    }

    private var isTitleBarChromeShowing: Bool {
        // Immersive image presentation is edge-to-edge black — no grey title plate.
        if isImageSlideshowActive { return false }
        return titleBarChromeAlwaysVisible
            || immersiveChromeVisible
            || immersiveChromePinnedVisible
            || playbackLibraryOverlay != .closed
    }

    private var immersiveChromePinnedVisible: Bool {
        dragSessionActive
            || seekSliderTracking
            || marketingChromePinned
            || queuePopover?.isShown == true
            || (!rightSettingsSheet.isHidden && playbackLibraryOverlay == .closed)
    }

    private func currentPlayingDisplayTitle() -> String? {
        currentMediaURL?.deletingPathExtension().lastPathComponent
    }

    func playingTitleForWindow() -> String? {
        currentPlayingDisplayTitle()
    }

    var usesImmersiveChromeForWindow: Bool {
        usesImmersiveChrome
    }

    private func syncPlayingWindowTitle() {
        let playing = currentPlayingDisplayTitle()
        titleBarChromeStrip.setTitleText(
            ImmersiveWindowChrome.formattedTitle(playingName: playing)
        )
        delegate?.playerViewController(self, didUpdatePlayingTitle: playing)
    }

    private func syncPlaybackBarVisibilityForCurrentState() {
        guard activeMediaKind == .video || activeMediaKind == .image else { return }
        if playbackLibraryOverlay != .closed {
            applyPlaybackBarVisible(false, animated: false)
            return
        }
        let keepBarVisible = playbackPrepareActive || (fallbackInProgress && committedPlayerItemID == nil)
        if keepBarVisible {
            applyPlaybackBarVisible(true, animated: false)
            if usesImmersiveChrome {
                immersiveChromeVisible = true
            }
            return
        }
        if usesImmersiveChrome {
            applyPlaybackBarVisible(immersiveChromeVisible, animated: false)
        } else {
            applyPlaybackBarVisible(true, animated: false)
        }
    }

    private func resetImmersiveChromeAfterMediaChange() {
        immersiveChromeHideWorkItem?.cancel()
        immersiveChromeHideWorkItem = nil
        installImmersivePointerMonitorIfNeeded()
        setImmersiveChromeVisible(false, animated: false)
    }

    private func installImmersivePointerMonitorIfNeeded() {
        removeImmersivePointerMonitor()
        guard usesImmersiveChrome else { return }
        immersivePointerMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self, let window = self.view.window, event.window === window else { return event }
            let point = self.view.convert(event.locationInWindow, from: nil)
            self.restoreImmersivePlaybackCursor()
            if self.view.bounds.contains(point) {
                self.noteImmersiveChromePointerActivity()
                self.handleMouseMoved(point)
            } else {
                self.handlePointerLeftContentView()
            }
            return event
        }
    }

    private func removeImmersivePointerMonitor() {
        if let immersivePointerMonitor {
            NSEvent.removeMonitor(immersivePointerMonitor)
            self.immersivePointerMonitor = nil
        }
    }

    private func noteImmersiveChromePointerActivity() {
        guard usesImmersiveChrome else { return }
        // Image immersive has its own controls bar; never revive the grey title plate.
        if isImageSlideshowActive {
            restoreImmersivePlaybackCursor()
            return
        }
        restoreImmersivePlaybackCursor()
        immersiveChromeHideWorkItem?.cancel()
        immersiveChromeHideWorkItem = nil
        setImmersiveChromeVisible(true, animated: true)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.immersiveChromeHideWorkItem = nil
            guard !self.immersiveChromePinnedVisible else {
                self.scheduleImmersiveChromeHide()
                return
            }
            self.setImmersiveChromeVisible(false, animated: true)
        }
        immersiveChromeHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + ImmersiveWindowChrome.hideDelay, execute: work)
    }

    private func scheduleImmersiveChromeHide() {
        guard usesImmersiveChrome, !immersiveChromePinnedVisible else { return }
        immersiveChromeHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.setImmersiveChromeVisible(false, animated: true)
        }
        immersiveChromeHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func setImmersiveChromeVisible(_ visible: Bool, animated: Bool) {
        // Never animate immersive chrome. Tahoe flushes NSAnimationContext from the
        // display-cycle layout into DesignLibrary and SIGSEGVs.
        _ = animated
        let libraryOpen = playbackLibraryOverlay != .closed
        let shouldShowTitleBar: Bool = {
            if isImageSlideshowActive { return false }
            return titleBarChromeAlwaysVisible || visible || immersiveChromePinnedVisible || libraryOpen
        }()
        let shouldShowPlaybackBar = usesImmersiveChrome
            && !libraryOpen
            && !isImageSlideshowActive
            && (visible || immersiveChromePinnedVisible)
        guard shouldShowTitleBar != isTitleBarChromeShowing else {
            // Already showing. Do not reorder the title strip or rewrite its constraints —
            // mouse-move does this every event, and Tahoe SIGSEGVs in DesignLibrary while
            // that nested layout is flushing an animation.
            if usesImmersiveChrome, shouldShowPlaybackBar != immersiveChromeVisible {
                immersiveChromeVisible = shouldShowPlaybackBar
                applyPlaybackBarVisible(shouldShowPlaybackBar, animated: false)
            } else if libraryOpen {
                immersiveChromeVisible = false
                applyPlaybackBarVisible(false, animated: false)
            }
            syncImmersivePlaybackCursor()
            return
        }
        immersiveChromeVisible = shouldShowPlaybackBar
        if usesImmersiveChrome {
            applyPlaybackBarVisible(shouldShowPlaybackBar, animated: false)
        }
        // Traffic lights + strip raise touch AppKit title chrome — apply next runloop.
        scheduleTitleBarChromeApply(shouldShowTitleBar)
        syncImmersivePlaybackCursor()
    }

    private func scheduleTitleBarChromeApply(_ visible: Bool) {
        pendingTitleBarChromeVisible = visible
        guard !titleBarChromeApplyScheduled else { return }
        titleBarChromeApplyScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.titleBarChromeApplyScheduled = false
            let visible = self.pendingTitleBarChromeVisible ?? self.isTitleBarChromeShowing
            self.pendingTitleBarChromeVisible = nil
            self.delegate?.playerViewController(
                self,
                setImmersiveChromeVisible: visible,
                animated: false
            )
            self.updateTitleBarChromeStrip(visible: visible, animated: false)
            self.relayoutLibraryChromeForTitleBar()
        }
    }

    /// Hides the pointer when playback chrome auto-hides; restores on movement (same idle timing as bars).
    private func syncImmersivePlaybackCursor() {
        guard usesImmersiveChrome else {
            restoreImmersivePlaybackCursor()
            return
        }
        let chromeVisible = isTitleBarChromeShowing || immersiveChromeVisible
        if chromeVisible || immersiveChromePinnedVisible {
            restoreImmersivePlaybackCursor()
        } else {
            hideImmersivePlaybackCursorUntilMouseMoves()
            // Cursor is gone — edge hover strip must go with it.
            hideEdgeHotZoneAffordancesForIdle()
        }
    }

    private func hideEdgeHotZoneAffordancesForIdle() {
        setEdgeHotZonePointerCursor(false)
        leftEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: true)
        rightEdgeHotZoneAffordance.setVisible(false, emphasized: false, animated: true)
    }

    private func hideImmersivePlaybackCursorUntilMouseMoves() {
        guard !immersiveCursorHiddenUntilMove else { return }
        immersiveCursorHiddenUntilMove = true
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    private func restoreImmersivePlaybackCursor() {
        guard immersiveCursorHiddenUntilMove else { return }
        immersiveCursorHiddenUntilMove = false
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    private func installImmersiveCursorWindowObserversIfNeeded() {
        guard immersiveCursorWindowObservers.isEmpty, let window = view.window else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.willExitFullScreenNotification,
            NSWindow.didResignKeyNotification
        ]
        immersiveCursorWindowObservers = names.map { name in
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] notification in
                guard let self else { return }
                self.restoreImmersivePlaybackCursor()
                switch notification.name {
                case NSWindow.didEnterFullScreenNotification,
                     NSWindow.didExitFullScreenNotification,
                     NSWindow.willExitFullScreenNotification:
                    self.revealImmersiveChromeAfterDisplayChange()
                default:
                    break
                }
            }
        }
    }

    /// Called immediately before `toggleFullScreen`. Must not force layout or mutate
    /// system title chrome — that nests into Tahoe DesignLibrary during the FS animation.
    func prepareImmersiveChromeForFullscreenToggle() {
        fullscreenTransitionGeneration += 1
        // Soft invalidate only; AppKit will lay out during the transition itself.
        updatePlaybackBarWidth()
        controlsContainer.needsLayout = true
        playerSurfaceView.needsLayout = true
    }

    private func revealImmersiveChromeAfterDisplayChange() {
        let generation = fullscreenTransitionGeneration
        // Wait for the fullscreen layout storm to finish before touching chrome / mpv.
        DispatchQueue.main.async { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.fullscreenTransitionGeneration else { return }
                self.revealImmersiveChromeAfterDisplayChangeNow()
            }
        }
    }

    private func revealImmersiveChromeAfterDisplayChangeNow() {
        guard usesImmersiveChrome else {
            resyncPlaybackSurfaceGeometry()
            return
        }
        updatePlaybackBarWidth()
        updateMiniPreviewLayout()
        resyncPlaybackSurfaceGeometry()
        if isImageSlideshowActive {
            // Stay edge-to-edge after FS enter/exit — no title-bar grey band.
            setImmersiveChromeVisible(false, animated: false)
            return
        }
        noteImmersiveChromePointerActivity()
    }

    /// Re-center chrome and re-bind mpv after fullscreen / display geometry changes.
    private func resyncPlaybackSurfaceGeometry() {
        guard playerInterfaceInstalled, activeMediaKind == .video else { return }
        // Never `layoutSubtreeIfNeeded` here. Fullscreen already flushes layout; forcing
        // another pass nests into DesignLibrary (SwiftUI HStack) and SIGSEGVs on Tahoe.
        updatePlaybackBarWidth()
        // Left library overlay should not leave video chrome offset when closed.
        if playbackLibraryOverlay == .closed {
            librarySidebar.isHidden = true
            libraryBrowse.isHidden = true
        }
        controlsContainer.needsLayout = true
        playerSurfaceView.needsLayout = true
        if mpvBackendActive {
            playerSurfaceView.forceMpvLayoutResync()
        }
        nativeSubtitleOverlay.install(in: playerSurfaceView)
        nativeSecondarySubtitleOverlay.install(in: playerSurfaceView)
    }

    private func installScreenParameterObserverIfNeeded() {
        guard screenParameterObserver == nil else { return }
        screenParameterObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.revealImmersiveChromeAfterDisplayChange()
        }
    }

    private func removeImmersiveCursorWindowObservers() {
        let center = NotificationCenter.default
        for token in immersiveCursorWindowObservers {
            center.removeObserver(token)
        }
        immersiveCursorWindowObservers.removeAll()
        if let screenParameterObserver {
            center.removeObserver(screenParameterObserver)
            self.screenParameterObserver = nil
        }
    }

    private func updateTitleBarChromeLayout() {
        titleBarChromeHeightConstraint?.constant = ImmersiveWindowChrome.titleBarChromeStripHeight(for: view.window)
        if activeMediaKind == .image {
            syncImageStudioSettingsPanelGeometry()
        }
        if isTitleBarChromeShowing {
            relayoutLibraryChromeForTitleBar()
        }
    }

    private func updateTitleBarChromeStrip(visible: Bool, animated: Bool = false) {
        guard playerInterfaceInstalled else { return }
        updateTitleBarChromeLayout()
        titleBarChromeStrip.setTitleText(
            ImmersiveWindowChrome.formattedTitle(playingName: currentPlayingDisplayTitle())
        )
        let apply = {
            self.titleBarChromeStrip.alphaValue = visible ? 1 : 0
            self.titleBarChromeStrip.isHidden = !visible
            if visible {
                self.raiseTitleBarChromeToFront()
            }
        }
        _ = animated
        apply()
    }

    private func relayoutLibraryChromeForTitleBar() {
        guard libraryChromeInstalled else { return }
        librarySidebar.syncTitleBarContentInset(chromeVisible: isTitleBarChromeShowing)
        libraryBrowse.syncTitleBarContentInset(chromeVisible: isTitleBarChromeShowing)
    }

    private func applyPlaybackBarVisible(_ visible: Bool, animated: Bool = false) {
        // Folder management never shows the floating transport / image tools bar.
        var allowVisible = visible && playbackLibraryOverlay == .closed
        // Immersive image: only ImageSlideshowControlsView — never the tools bar.
        if activeMediaKind == .image, isImageSlideshowActive {
            allowVisible = false
        }
        let bar = activeMediaKind == .image ? imageControlsContainer : controlsContainer
        guard activeMediaKind == .video || activeMediaKind == .image else { return }
        let show = allowVisible
        if bar.isHidden == !show, abs(bar.alphaValue - (show ? 1 : 0)) < 0.01 {
            return
        }
        bar.layer?.removeAllAnimations()
        _ = animated
        bar.alphaValue = show ? 1 : 0
        bar.isHidden = !show
    }

    private func refreshImmersiveChromePinnedState() {
        if immersiveChromePinnedVisible {
            setImmersiveChromeVisible(true, animated: true)
        }
    }

    private func setupPlaybackTopRowLayout() {
        guard !playbackTopRowLayoutConfigured else { return }
        playbackTopRowLayoutConfigured = true

        playbackTopRowView.translatesAutoresizingMaskIntoConstraints = false
        playbackTopRowView.clipsToBounds = false
        volumeCluster.translatesAutoresizingMaskIntoConstraints = false
        libraryButton.translatesAutoresizingMaskIntoConstraints = false
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        transportClusterStack.clipsToBounds = false

        // Far left: library. Left of transport: subs. Right of transport: queue + volume.
        // Far right: settings.
        playbackTopRowView.addSubview(libraryButton)
        playbackTopRowView.addSubview(playbackLeadingAccessoryCluster)
        playbackTopRowView.addSubview(playbackAccessoryCluster)
        playbackTopRowView.addSubview(volumeCluster)
        playbackTopRowView.addSubview(settingsButton)
        // Transport above side clusters so a layout squeeze can’t bury the fast button.
        playbackTopRowView.addSubview(transportClusterStack, positioned: .above, relativeTo: nil)

        playbackAccessoryToVolumeConstraint = playbackAccessoryCluster.trailingAnchor.constraint(
            equalTo: volumeCluster.leadingAnchor,
            constant: -playbackControlClusterSpacing
        )
        volumeToSettingsConstraint = volumeCluster.trailingAnchor.constraint(
            equalTo: settingsButton.leadingAnchor,
            constant: -playbackControlClusterSpacing
        )
        playbackAccessoryToSettingsConstraint = playbackAccessoryCluster.trailingAnchor.constraint(
            equalTo: settingsButton.leadingAnchor,
            constant: -playbackControlClusterSpacing
        )

        // Prefer centered transport, but yield so Next/Fast stay clear of the queue control.
        let transportCenterX = transportClusterStack.centerXAnchor.constraint(
            equalTo: playbackTopRowView.centerXAnchor
        )
        transportCenterX.priority = NSLayoutConstraint.Priority(700)
        transportCenterXConstraint = transportCenterX

        NSLayoutConstraint.activate([
            playbackTopRowView.heightAnchor.constraint(equalToConstant: 28),

            libraryButton.leadingAnchor.constraint(equalTo: playbackTopRowView.leadingAnchor),
            libraryButton.centerYAnchor.constraint(equalTo: playbackTopRowView.centerYAnchor),

            playbackLeadingAccessoryCluster.trailingAnchor.constraint(
                equalTo: transportClusterStack.leadingAnchor,
                constant: -8
            ),
            playbackLeadingAccessoryCluster.leadingAnchor.constraint(
                greaterThanOrEqualTo: libraryButton.trailingAnchor,
                constant: 8
            ),
            playbackLeadingAccessoryCluster.centerYAnchor.constraint(equalTo: playbackTopRowView.centerYAnchor),

            transportCenterX,
            transportClusterStack.centerYAnchor.constraint(equalTo: playbackTopRowView.centerYAnchor),
            transportClusterStack.leadingAnchor.constraint(
                greaterThanOrEqualTo: libraryButton.trailingAnchor,
                constant: 8
            ),
            transportClusterStack.trailingAnchor.constraint(
                lessThanOrEqualTo: playbackAccessoryCluster.leadingAnchor,
                constant: -8
            ),

            playbackAccessoryCluster.leadingAnchor.constraint(
                greaterThanOrEqualTo: transportClusterStack.trailingAnchor,
                constant: 8
            ),
            playbackAccessoryCluster.centerYAnchor.constraint(equalTo: playbackTopRowView.centerYAnchor),

            volumeCluster.centerYAnchor.constraint(equalTo: playbackTopRowView.centerYAnchor),

            settingsButton.trailingAnchor.constraint(equalTo: playbackTopRowView.trailingAnchor),
            settingsButton.centerYAnchor.constraint(equalTo: playbackTopRowView.centerYAnchor),

            playbackAccessoryToVolumeConstraint!,
            volumeToSettingsConstraint!
        ])
        volumeClusterCollapsedWidthConstraint = volumeCluster.widthAnchor.constraint(equalToConstant: 0)
        volumeClusterCollapsedWidthConstraint?.priority = .required
        // Prefer collapsing volume / accessory spacing before crushing transport icons.
        playbackAccessoryCluster.setContentCompressionResistancePriority(
            NSLayoutConstraint.Priority(740),
            for: .horizontal
        )
        volumeCluster.setContentCompressionResistancePriority(
            NSLayoutConstraint.Priority(730),
            for: .horizontal
        )
        playbackAccessoryToSettingsConstraint?.isActive = false
        updatePlaybackVolumeChromeVisibility()
        // Keep outer accessories above edge chrome; keep transport above queue/volume so Fast stays tappable.
        playbackTopRowView.addSubview(libraryButton, positioned: .above, relativeTo: nil)
        playbackTopRowView.addSubview(settingsButton, positioned: .above, relativeTo: nil)
        playbackTopRowView.addSubview(transportClusterStack, positioned: .above, relativeTo: playbackAccessoryCluster)
    }

    private enum SpeedBadgePin {
        case leading
        case trailing
    }

    /// Tiny speed badges on the step buttons — slow hugs bottom-left, fast hugs bottom-right.
    private func attachTransportSpeedIndicatorOverlays() {
        transportSpeedLeftCluster.clipsToBounds = false
        transportSpeedRightCluster.clipsToBounds = false
        attachTransportSpeedBadge(playbackSpeedSlowLabel, to: speedStepDownButton, pin: .leading)
        attachTransportSpeedBadge(playbackSpeedFastLabel, to: speedStepUpButton, pin: .trailing)
    }

    private func attachTransportSpeedBadge(_ label: NSTextField, to button: NSButton, pin: SpeedBadgePin) {
        guard button.superview != nil else { return }
        label.removeFromSuperview()
        button.clipsToBounds = false
        button.addSubview(label, positioned: .above, relativeTo: nil)
        let outward = Self.transportSpeedBadgeOutwardOffset
        let horizontal: NSLayoutConstraint
        switch pin {
        case .leading:
            horizontal = label.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: -outward)
        case .trailing:
            horizontal = label.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: outward)
        }
        NSLayoutConstraint.activate([
            horizontal,
            // Hang below the icon so the × rate reads under the chevron, not inside it.
            label.topAnchor.constraint(equalTo: button.bottomAnchor, constant: -1),
        ])
    }

    private static let transportSpeedBadgeHeight: CGFloat = 10
    private static let transportSpeedBadgeOutwardOffset: CGFloat = 24

    private func configureTransportSpeedLabel(_ label: NSTextField, alignment: NSTextAlignment) {
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        label.font = .monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.alignment = alignment
        label.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.widthAnchor.constraint(equalToConstant: Self.transportSpeedLabelReservedWidth).isActive = true
        label.heightAnchor.constraint(equalToConstant: Self.transportSpeedBadgeHeight).isActive = true
    }

    private func setTransportSpeedLabelText(_ text: String, on label: NSTextField, alignment: NSTextAlignment) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.minimumLineHeight = Self.transportSpeedBadgeHeight
        style.maximumLineHeight = Self.transportSpeedBadgeHeight
        label.attributedStringValue = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style
            ]
        )
    }

    private func clearTransportSpeedLabel(_ label: NSTextField) {
        label.attributedStringValue = NSAttributedString()
        label.stringValue = ""
    }

    /// Fixed slot so transport controls do not shift when a speed label appears.
    private static let transportSpeedLabelReservedWidth: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
        let samples = PlaybackSpeedSteps.rates.map { rate -> String in
            let rounded = (rate * 100).rounded() / 100
            if rounded == rounded.rounded() {
                return String(format: "%.0f×", rounded)
            }
            return String(format: "%.2f×", rounded)
        }
        let width = samples.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 28
        return ceil(width) + 2
    }()

    private static let playbackBarAccessoryButtonSize = NSSize(
        width: MusicStylePlaybackBar.controlSize,
        height: MusicStylePlaybackBar.controlSize
    )
    private static let playbackBarAccessoryIconPointSize: CGFloat = MusicStylePlaybackBar.controlIconPointSize

    private func configurePlaybackBarAccessoryButton(_ button: NSButton, symbol: String, label: String) {
        styleIconButton(
            button,
            symbol: symbol,
            label: label,
            pointSize: Self.playbackBarAccessoryIconPointSize
        )
        pinTransportIconButtonSize(
            button,
            width: Self.playbackBarAccessoryButtonSize.width,
            height: Self.playbackBarAccessoryButtonSize.height
        )
        button.imagePosition = .imageOnly
        (button.cell as? NSButtonCell)?.imageScaling = .scaleProportionallyDown
    }

    private func styleIconButton(_ button: NSButton, symbol: String, label: String, pointSize: CGFloat = 15) {
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.title = ""
        button.toolTip = label
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            button.image = image.withSymbolConfiguration(config)
            button.image?.isTemplate = true
        }
        if let chrome = button as? ChromeHoverButton {
            chrome.idleTintColor = MusicStylePlaybackBar.accessoryIconTintColor
        } else {
            button.contentTintColor = MusicStylePlaybackBar.accessoryIconTintColor
        }
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private func updatePlaybackBarWidth() {
        let contentWidth = view.bounds.width
        playbackBarWidthConstraint?.constant = MusicStylePlaybackBar.preferredBarWidth(
            forContentWidthPoints: contentWidth
        )
        imageBarWidthConstraint?.constant = MusicStylePlaybackBar.preferredBarWidth(
            forContentWidthPoints: contentWidth
        )
        let bottomInset = MusicStylePlaybackBar.preferredBarBottomInset(forContentWidthPoints: contentWidth)
        playbackBarBottomConstraint?.constant = -bottomInset
        // Image tools stay pinned above the meta bar (not the window bottom).
        imageBarBottomConstraint?.constant = -10
    }

    private func applyResponsiveControlsLayout() {
        guard activeMediaKind == .video else { return }
        updatePlaybackBarWidth()
        let start = CFAbsoluteTimeGetCurrent()
        let width = view.bounds.width
        let newTier: ControlDensityTier
        if width < 700 {
            newTier = .compact
        } else if width <= 1200 {
            newTier = .regular
        } else {
            newTier = .spacious
        }

        guard newTier != currentControlTier || controlsStack.arrangedSubviews.isEmpty else { return }
        currentControlTier = newTier
        rebuildControlsForTier(newTier)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print(String(format: "[DEBUG-ui] controls tier=%@ layout=%.2fms", String(describing: newTier), elapsedMs))
    }

    private func rebuildControlsForTier(_ tier: ControlDensityTier) {
        controlsStack.arrangedSubviews.forEach { view in
            controlsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        topControlsStack.arrangedSubviews.forEach { view in
            topControlsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        playbackLeadingAccessoryCluster.arrangedSubviews.forEach { view in
            playbackLeadingAccessoryCluster.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        bottomLeftControlsStack.arrangedSubviews.forEach { view in
            bottomLeftControlsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        bottomRightControlsStack.arrangedSubviews.forEach { view in
            bottomRightControlsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        bottomControlsStack.arrangedSubviews.forEach { view in
            bottomControlsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        switch tier {
        case .compact:
            controlsContainer.constraints.first { $0.firstAttribute == .height }?.constant = 72
        case .regular:
            controlsContainer.constraints.first { $0.firstAttribute == .height }?.constant = 76
        case .spacious:
            controlsContainer.constraints.first { $0.firstAttribute == .height }?.constant = 80
        }

        controlsStack.addArrangedSubview(topControlsStack)
        controlsStack.addArrangedSubview(bottomControlsStack)

        detachImageAccessoryClusterFromImageControls()
        moveQueueButtonToPlaybackAccessoryCluster()

        transportClusterStack.arrangedSubviews.forEach {
            transportClusterStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        transportClusterStack.addArrangedSubview(queuePreviousButton)
        transportClusterStack.addArrangedSubview(transportSpeedLeftCluster)
        transportClusterStack.addArrangedSubview(playPauseButton)
        transportClusterStack.addArrangedSubview(transportSpeedRightCluster)
        transportClusterStack.addArrangedSubview(queueNextButton)
        updateQueueTransportButtons()

        // Subs sit immediately left of the transport cluster — library is pinned far left.
        if libraryButton.superview !== playbackTopRowView {
            libraryButton.removeFromSuperview()
            playbackTopRowView.addSubview(libraryButton)
        }
        if settingsButton.superview !== playbackTopRowView {
            settingsButton.removeFromSuperview()
            playbackTopRowView.addSubview(settingsButton)
        }
        playbackLeadingAccessoryCluster.addArrangedSubview(playbackSubtitleToggle)
        MusicStylePlaybackBar.configureSubtitleToggleButton(playbackSubtitleToggle)
        playbackSubtitleToggle.target = self
        playbackSubtitleToggle.action = #selector(playbackSubtitleTogglePressed)
        updateQueueButtonState()

        if playbackTopRowView.superview != topControlsStack {
            topControlsStack.addArrangedSubview(playbackTopRowView)
            playbackTopRowView.widthAnchor.constraint(equalTo: topControlsStack.widthAnchor).isActive = true
        }
        playbackTopRowView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        attachTransportSpeedIndicatorOverlays()
        updatePlaybackSpeedTransportLabels()

        bottomLeftControlsStack.addArrangedSubview(currentTimeLabel)
        bottomRightControlsStack.addArrangedSubview(totalTimeLabel)

        bottomControlsStack.addArrangedSubview(bottomLeftControlsStack)
        bottomControlsStack.addArrangedSubview(seekSlider)
        bottomControlsStack.addArrangedSubview(bottomRightControlsStack)

        currentTimeLabel.widthAnchor.constraint(equalToConstant: 40).isActive = true
        totalTimeLabel.widthAnchor.constraint(equalToConstant: 40).isActive = true
        updatePlaybackVolumeChromeVisibility()
        bottomControlsStack.widthAnchor.constraint(equalTo: controlsStack.widthAnchor).isActive = true
    }

    private func volumeSliderWidth(for tier: ControlDensityTier) -> CGFloat {
        switch tier {
        case .compact: return 48
        case .regular: return 58
        case .spacious: return 68
        }
    }

    private func pinTransportIconButtonSize(
        _ button: NSButton,
        width: CGFloat = MusicStylePlaybackBar.controlSize,
        height: CGFloat = MusicStylePlaybackBar.controlSize
    ) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: width).isActive = true
        button.heightAnchor.constraint(equalToConstant: height).isActive = true
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
    }

    private func updatePlayPauseButtonIcon() {
        let playing = mpvBackendActive ? (activeSession?.isPlaying == true) : (player.rate > 0)
        let symbol = playing ? "pause.fill" : "play.fill"
        let label = playing ? "Pause" : "Play"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
            let config = NSImage.SymbolConfiguration(
                pointSize: MusicStylePlaybackBar.playPauseIconPointSize,
                weight: .semibold
            )
            playPauseButton.image = image.withSymbolConfiguration(config)
            playPauseButton.image?.isTemplate = true
        }
        playPauseButton.title = ""
        playPauseButton.idleTintColor = MusicStylePlaybackBar.accessoryIconTintColor
        playbackMiniPreview.setPlaying(playing)
        syncIdleSleepGuard(isPlaying: playing)
    }

    private func syncIdleSleepGuard(isPlaying: Bool) {
        let shouldHold = PlaybackIdleSleepPolicy.shouldPreventIdleSleep(
            isPlaying: isPlaying,
            mediaKind: activeMediaKind
        )
        idleSleepGuard.update(shouldHold: shouldHold)
    }

    private func updateTimelineUI() {
        guard !isSeekingFromUI else { return }
        clearTimelineBlockIfItemMatches()
        if blockTimelineUntilItemMatches {
            presentTimelinePlaceholders()
            updateSeekBarPreparingState()
            return
        }
        // Never paint/persist the previous item's clock onto a newly selected source.
        if let source = playbackSourceURL ?? currentMediaURL {
            if mpvBackendActive {
                guard mpvPlaybackStarted else {
                    presentTimelinePlaceholders()
                    updateSeekBarPreparingState()
                    return
                }
            } else if player.currentItem != nil, !currentPlayerItemMatchesSource(source) {
                presentTimelinePlaceholders()
                updateSeekBarPreparingState()
                return
            }
        }
        if mpvBackendActive, let session = activeSession {
            seekSlider.flatBarCell?.availableFraction = nil
            seekSlider.flatBarCell?.availableStartFraction = nil
            let durationSec = session.durationSec
            let currentSec = session.currentTimeSec
            if durationSec.isFinite, durationSec > 0 {
                seekSlider.maxValue = durationSec
                if !seekSliderTracking {
                    seekSlider.doubleValue = max(0, min(currentSec, durationSec))
                    currentTimeLabel.stringValue = formatTime(currentSec)
                }
                totalTimeLabel.stringValue = formatTime(durationSec)
            }
            persistPlaybackResumePosition()
            updateSeekBarPreparingState()
            return
        }
        guard let currentItem = player.currentItem else {
            updateSeekBarPreparingState()
            return
        }
        logBufferStateChanges(item: currentItem)
        let itemDurationSec = CMTimeGetSeconds(currentItem.duration)
        let localSec = CMTimeGetSeconds(player.currentTime())
        let durationSec: Double
        // Incomplete tip / seek-window: bar + labels use absolute movie time.
        let labelDurationSec: Double
        var availableStartFraction: CGFloat?
        var availableEndFraction: CGFloat?
        let displaySec: Double
        if hlsStreamActive, let sourceDuration = activePreviewSourceDurationSec, sourceDuration > 1 {
            // Continuous stream: absolute timeline; highlight the segmented (seekable) part.
            durationSec = sourceDuration
            labelDurationSec = sourceDuration
            availableStartFraction = 0
            availableEndFraction = CGFloat(max(0, min(1, hlsStreamSegmentedSec / sourceDuration)))
            displaySec = localSec.isFinite ? max(0, localSec) : 0
        } else if activePreviewRefusesExtend {
            guard let sourceDuration = activePreviewSourceDurationSec, sourceDuration > 1 else {
                seekSlider.flatBarCell?.availableFraction = nil
                seekSlider.flatBarCell?.availableStartFraction = nil
                totalTimeLabel.stringValue = "--:--"
                updateSeekBarPreparingState()
                return
            }
            labelDurationSec = sourceDuration
            durationSec = sourceDuration
            let loadedEndSec = currentItem.loadedTimeRanges
                .map { CMTimeGetSeconds($0.timeRangeValue.end) }
                .filter { $0.isFinite && $0 > 0 }
                .max()
            let reportedPlayable: Double
            if activePlayableDurationSec > 3 {
                reportedPlayable = activePlayableDurationSec
            } else if itemDurationSec.isFinite, itemDurationSec > 1 {
                reportedPlayable = itemDurationSec
            } else {
                reportedPlayable = min(sourceDuration, FFmpegVideoFallback.incompleteTipPackageCapSec)
            }
            let tipPlayable = IncompletePlaybackUpgrade.effectiveTipPlayableSec(
                reportedPlayableSec: reportedPlayable,
                itemDurationSec: itemDurationSec,
                loadedEndSec: loadedEndSec
            )
            if tipPlayable > 3, tipPlayable + 0.5 < activePlayableDurationSec {
                activePlayableDurationSec = tipPlayable
            }
            let windowStart = max(0, activeSeekWindowStartSec)
            let scrubMax = IncompletePlaybackUpgrade.tipSeekBarMaxSec(playableSec: tipPlayable)
            availableStartFraction = CGFloat(max(0, min(1, windowStart / sourceDuration)))
            availableEndFraction = CGFloat(
                max(0, min(1, (windowStart + scrubMax) / sourceDuration))
            )
            let localSafe = localSec.isFinite ? max(0, localSec) : 0
            // HEVC tip packages often freewheel the clock past real media without EOS —
            // clamp the UI clock and force chain/soft-land at the package boundary.
            if !tipPackageBoundaryHandlingActive,
               !playbackPrepareActive,
               incompleteSeekWindowInFlightTargetSec == nil,
               player.rate > 0.01,
               IncompletePlaybackUpgrade.shouldForceTipPackageBoundary(
                   localPlaybackSec: localSafe,
                   playableSec: tipPlayable
               ) {
                tipPackageBoundaryHandlingActive = true
                PlaybackTrace.emit(String(
                    format: "[DEBUG-fallback] tip clock past package local=%.1fs playable=%.1fs loaded=%.1fs — forcing boundary",
                    localSafe,
                    tipPlayable,
                    loadedEndSec ?? -1
                ))
                player.pause()
                _ = handleIncompleteTipEndOfStreamIfNeeded()
            } else if !tipPackageBoundaryHandlingActive,
                      !playbackPrepareActive,
                      incompleteSeekWindowInFlightTargetSec == nil,
                      player.rate > 0.01 {
                prefetchNextSeekWindowIfNeeded(localSec: localSafe, playableSec: tipPlayable)
            }
            displaySec = windowStart + min(localSafe, scrubMax)
        } else if isPreviewPlaybackActive, let sourceDuration = activePreviewSourceDurationSec, sourceDuration > 0 {
            durationSec = sourceDuration
            labelDurationSec = sourceDuration
            displaySec = localSec
        } else if itemDurationSec.isFinite && itemDurationSec > 0 {
            durationSec = itemDurationSec
            labelDurationSec = itemDurationSec
            displaySec = localSec
        } else {
            seekSlider.flatBarCell?.availableFraction = nil
            seekSlider.flatBarCell?.availableStartFraction = nil
            updateSeekBarPreparingState()
            return
        }
        if durationSec.isFinite && durationSec > 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if abs(seekSlider.maxValue - durationSec) > 0.5 {
                seekSlider.maxValue = durationSec
            }
            if let flat = seekSlider.flatBarCell {
                if flat.availableStartFraction != availableStartFraction
                    || flat.availableFraction != availableEndFraction {
                    flat.availableStartFraction = availableStartFraction
                    flat.availableFraction = availableEndFraction
                    seekSlider.needsDisplay = true
                }
            }
            if !isSeekBarPreparing, !seekSliderTracking {
                let clamped = max(0, min(displaySec, durationSec))
                if abs(seekSlider.doubleValue - clamped) > 0.04 {
                    seekSlider.doubleValue = clamped
                }
            }
            CATransaction.commit()
            // Don't fight the scrub preview — left time follows the thumb while dragging.
            if !seekSliderTracking {
                currentTimeLabel.stringValue = formatTime(displaySec)
            }
            totalTimeLabel.stringValue = formatTime(labelDurationSec)
        }
        if !mpvBackendActive, primarySubtitlesEnabled, nativeSubtitleOverlay.usesSidecarPlayback,
           let sidecarSec = nativeSidecarTimeSec(for: nativeSubtitleOverlay) {
            nativeSubtitleOverlay.updateSidecar(
                at: sidecarSec,
                enabled: true,
                store: SettingsStore.shared
            )
        }
        if nativeSecondarySubtitleOverlay.usesSidecarPlayback {
            if !mpvBackendActive, secondarySubtitlesEnabled,
               let sidecarSec = nativeSidecarTimeSec(for: nativeSecondarySubtitleOverlay) {
                nativeSecondarySubtitleOverlay.updateSidecar(
                    at: sidecarSec,
                    enabled: true,
                    store: SettingsStore.shared
                )
            } else if mpvBackendActive || !secondarySubtitlesEnabled {
                clearNativeSecondarySubtitles()
            }
        }
        persistPlaybackResumePosition()
        updateSeekBarPreparingState()
    }

    /// True only while waiting for the first playable frame — not during background full remux.
    private var isSeekBarPreparing: Bool {
        playbackPrepareActive || (fallbackInProgress && committedPlayerItemID == nil)
    }

    private func updateSeekBarPreparingState() {
        let preparing = isSeekBarPreparing
        seekSlider.flatBarCell?.isPreparing = preparing

        if preparing {
            if seekBarPrepareTimer == nil {
                seekBarPrepareTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                    self?.tickSeekBarPreparingAnimation()
                }
            }
            if (fallbackInProgress || playbackPrepareActive) && player.currentItem == nil {
                seekSlider.isEnabled = false
                currentTimeLabel.stringValue = "···"
                if let sourceDuration = activePreviewSourceDurationSec, sourceDuration > 0 {
                    seekSlider.maxValue = sourceDuration
                    totalTimeLabel.stringValue = formatTime(sourceDuration)
                } else {
                    totalTimeLabel.stringValue = "--:--"
                }
            } else {
                seekSlider.isEnabled = true
            }
        } else {
            seekBarPrepareTimer?.invalidate()
            seekBarPrepareTimer = nil
            seekSlider.isEnabled = true
        }
        seekSlider.needsDisplay = true
        syncPlaybackBarVisibilityForCurrentState()
    }

    private func tickSeekBarPreparingAnimation() {
        guard isSeekBarPreparing, let flat = seekSlider.flatBarCell else {
            updateSeekBarPreparingState()
            return
        }
        let cycle = sin(CACurrentMediaTime() * 2.4)
        flat.preparingPhase = CGFloat((cycle + 1) / 2)
        seekSlider.needsDisplay = true
    }

    private func stopSeekBarPreparingAnimation() {
        seekBarPrepareTimer?.invalidate()
        seekBarPrepareTimer = nil
        seekSlider.flatBarCell?.isPreparing = false
        seekSlider.isEnabled = true
        seekSlider.needsDisplay = true
    }

    /// Seek chrome while the logical source and AVPlayer item disagree (A→B handoff).
    private func presentTimelinePlaceholders() {
        currentTimeLabel.stringValue = "···"
        seekSlider.flatBarCell?.availableFraction = nil
        seekSlider.flatBarCell?.availableStartFraction = nil
        // Keep a probed duration for the *new* source if we already have one; never keep the
        // previous item's maxValue (that is the visible "wrong duration" bug).
        if let preview = activePreviewSourceDurationSec, preview > 1 {
            seekSlider.maxValue = preview
            totalTimeLabel.stringValue = formatTime(preview)
        } else {
            totalTimeLabel.stringValue = "--:--"
            seekSlider.maxValue = 1
        }
        seekSlider.doubleValue = 0
    }

    private func formatTime(_ sec: Double) -> String {
        guard sec.isFinite, sec >= 0 else { return "00:00" }
        let total = Int(sec.rounded(.down))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func tracePlaybackTick(seconds: Double) {
        let rounded = String(format: "%.2f", seconds)
        if mpvBackendActive {
            let playing = activeSession?.isPlaying == true
            PlaybackTrace.emit("[DEBUG-playback] t=\(rounded)s backend=mpv playing=\(playing)")
            return
        }
        let rate = player.rate
        // Auto-heal stuck mute while the clock is running (switch-mute left behind, AVPlayer hang).
        if rate > 0.01, audioOutputEnabled, !isUserVolumeMuted {
            if isMutedForSwitch || player.isMuted || player.volume < 0.01 {
                clearSwitchMuteIfNeeded()
                applyEffectivePlaybackVolume()
            }
        }
        if rate > 0.01 {
            checkSparseIncompleteRemuxFreeze()
        }
        guard let item = player.currentItem else {
            PlaybackTrace.emit("[DEBUG-playback] t=\(rounded)s rate=\(String(format: "%.2f", rate)) buffer=none")
            return
        }
        let health = PlaybackBufferHealth.classify(
            keepUp: item.isPlaybackLikelyToKeepUp,
            empty: item.isPlaybackBufferEmpty,
            full: item.isPlaybackBufferFull
        )
        PlaybackTrace.emit(
            "[DEBUG-playback] t=\(rounded)s rate=\(String(format: "%.2f", rate)) buffer=\(health.logLabel) keepUp=\(item.isPlaybackLikelyToKeepUp) empty=\(item.isPlaybackBufferEmpty) full=\(item.isPlaybackBufferFull)"
        )
    }

    private func checkSparseIncompleteRemuxFreeze() {
        // The stream has no remux file to inspect; its download edge is handled by the feeder.
        guard !hlsStreamActive else { return }
        guard let playable = activePlaybackFileURL, isGeneratedFallbackURL(playable) else { return }
        guard sparseRemuxFreezeCheckedPath != playable.path else { return }
        sparseRemuxFreezeCheckedPath = playable.path
        guard let source = playbackSourceURL ?? currentMediaURL,
              IncompleteMediaProbe.looksLikeIncompleteDownload(at: source) else { return }

        let playableURL = playable
        let sourceURL = source
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            guard FFmpegVideoFallback.remuxLooksTooSparseForPlayback(at: playableURL) else { return }
            await MainActor.run {
                guard self.activePlaybackFileURL?.path == playableURL.path else { return }
                self.player.pause()
                self.showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: sourceURL))
                PlaybackTrace.emit(
                    "[DEBUG-fallback] paused sparse remux freeze (clock advanced, picture stuck) path=\(playableURL.lastPathComponent)"
                )
            }
        }
    }

    private func logBufferStateChanges(item: AVPlayerItem) {
        let likely = item.isPlaybackLikelyToKeepUp
        let empty = item.isPlaybackBufferEmpty
        let full = item.isPlaybackBufferFull

        if lastLikelyToKeepUp != likely || lastBufferEmpty != empty || lastBufferFull != full {
            lastLikelyToKeepUp = likely
            lastBufferEmpty = empty
            lastBufferFull = full
            let health = PlaybackBufferHealth.classify(keepUp: likely, empty: empty, full: full)
            PlaybackTrace.emit("[DEBUG-qos] buffer_state \(health.logLabel) keepUp=\(likely) empty=\(empty) full=\(full)")
        }
    }

    private func logPlaybackHealthSnapshot(reason: String, item: AVPlayerItem) {
        let keepUp = item.isPlaybackLikelyToKeepUp
        let empty = item.isPlaybackBufferEmpty
        let full = item.isPlaybackBufferFull
        let health = PlaybackBufferHealth.classify(keepUp: keepUp, empty: empty, full: full)

        if let event = item.accessLog()?.events.last {
            PlaybackTrace.emit(String(
                format: "[DEBUG-qos] %@ buffer=%@ keepUp=%@ empty=%@ full=%@ bitrate=%.0f indicated=%.0f droppedFrames=%ld stalls=%ld transfer=%.3fs",
                reason,
                health.logLabel,
                keepUp.description,
                empty.description,
                full.description,
                event.observedBitrate,
                event.indicatedBitrate,
                event.numberOfDroppedVideoFrames,
                event.numberOfStalls,
                event.transferDuration
            ))
        } else {
            PlaybackTrace.emit("[DEBUG-qos] \(reason) buffer=\(health.logLabel) keepUp=\(keepUp) empty=\(empty) full=\(full) (no access log events yet)")
        }
    }

    private func logErrorLogSnapshot(reason: String, item: AVPlayerItem) {
        guard let event = item.errorLog()?.events.last else {
            PlaybackTrace.emit("[DEBUG-qos] \(reason) no error log events")
            return
        }
        PlaybackTrace.emit(
            "[DEBUG-qos] \(reason) domain=\(event.errorDomain) code=\(event.errorStatusCode) comment=\(event.errorComment ?? "none") uri=\(event.uri ?? "none") server=\(event.serverAddress ?? "none")"
        )
    }

    @objc func togglePlayPause() {
        let start = CFAbsoluteTimeGetCurrent()
        if mpvBackendActive, let session = activeSession {
            if session.isPlaying {
                session.pause()
            } else {
                startPlaybackAtPreferredRate()
            }
        } else if player.rate > 0 {
            player.pause()
        } else {
            // Tip soft-land can leave the playhead on the last frame; nudge inside before play
            // so we do not immediately re-enter DidPlayToEndTime → pause.
            if activePreviewRefusesExtend,
               let tip = IncompletePlaybackUpgrade.clampSeekIntoTipPackage(
                   targetSec: CMTimeGetSeconds(player.currentTime()),
                   playableSec: activePlayableDurationSec,
                   refusesExtend: true
               ) {
                player.seek(
                    to: CMTime(seconds: tip, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                ) { [weak self] _ in
                    self?.startPlaybackAtPreferredRate()
                    self?.updatePlayPauseButtonIcon()
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                print(String(format: "[DEBUG-ui] playPause=%.2fms tipNudge", elapsedMs))
                return
            }
            startPlaybackAtPreferredRate()
        }
        updatePlayPauseButtonIcon()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print(String(format: "[DEBUG-ui] playPause=%.2fms", elapsedMs))
    }

    @objc private func seekSliderChanged() {
        // Stream seeks queue behind an in-flight seek instead of being dropped.
        guard !isSeekingFromUI || hlsStreamActive else { return }
        let start = CFAbsoluteTimeGetCurrent()
        let targetSec = seekSlider.doubleValue
        PlaybackTrace.emit(String(format: "[DEBUG-ui] seek_bar target=%.2fs rate=%.2f", targetSec, player.rate))
        if hlsStreamActive {
            let current = CMTimeGetSeconds(player.currentTime())
            performHLSStreamSeek(to: targetSec, precise: abs(targetSec - (current.isFinite ? current : 0)) < 1.5)
            return
        }
        // Incomplete tip / seek-window: slider is absolute movie time. Stay inside the
        // current package when possible; otherwise remux a new window at the click.
        if activePreviewRefusesExtend {
            handleIncompleteAbsoluteSeek(to: targetSec)
            return
        }
        if isPreviewPlaybackActive,
           !activePreviewRefusesExtend,
           targetSec > activePlayableDurationSec - 5,
           let sourceDuration = activePreviewSourceDurationSec,
           targetSec < sourceDuration - 5 {
            performProgressiveSeek(to: targetSec)
            return
        }
        let target = CMTime(seconds: targetSec, preferredTimescale: 600)
        // Large scrub jumps: slight tolerance is much faster on HEVC remuxes and still
        // lands near the click. Tiny nudges stay exact.
        let currentSec = mpvBackendActive
            ? (activeSession?.currentTimeSec ?? 0)
            : CMTimeGetSeconds(player.currentTime())
        let jump = abs(targetSec - (currentSec.isFinite ? currentSec : 0))
        let precise = jump < 1.5
        performCooperativeSeek(to: target, precise: precise) { [weak self] _ in
            guard let self else { return }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            PlaybackTrace.emit(String(
                format: "[DEBUG-ui] seek_bar done=%.0fms precise=%@ rate=%.2f t=%.2f",
                elapsedMs,
                precise.description,
                self.player.rate,
                self.mpvBackendActive
                    ? (self.activeSession?.currentTimeSec ?? 0)
                    : CMTimeGetSeconds(self.player.currentTime())
            ))
        }
        DispatchQueue.main.async { [weak self] in
            self?.focusPlaybackSurfaceForTransportShortcuts()
        }
    }

    /// Absolute timeline scrub while on an incomplete tip / seek-window package.
    private func handleIncompleteAbsoluteSeek(to absoluteTargetSec: Double) {
        guard let sourceURL = playbackSourceURL ?? currentMediaURL else { return }
        let sourceIncomplete = IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL)
        let fullReady = activePreviewFullTargetURL.map {
            FFmpegVideoFallback.isFullRemuxReady(at: $0)
        } ?? false
        // Download finished + full package ready → leave seek-window mode (precise AVPlayer seek).
        if IncompletePlaybackUpgrade.shouldAttachFullRemuxForAbsoluteSeek(
            sourceIncomplete: sourceIncomplete,
            fullRemuxReady: fullReady
        ), let fullTarget = activePreviewFullTargetURL {
            attachFullRemuxForAbsoluteSeek(
                fullTarget: fullTarget,
                sourceURL: sourceURL,
                absoluteTargetSec: absoluteTargetSec
            )
            return
        }
        // Source complete but full remux still cooking — keep it hot so the next scrub can land precisely.
        if !sourceIncomplete, let fullTarget = activePreviewFullTargetURL {
            _ = FFmpegVideoFallback.ensureBackgroundFullRemux(
                inputURL: sourceURL,
                outputURL: fullTarget
            )
        }

        let playable: Double = {
            if activePlayableDurationSec > 3 { return activePlayableDurationSec }
            let itemDur = CMTimeGetSeconds(player.currentItem?.duration ?? .invalid)
            return itemDur.isFinite && itemDur > 3 ? itemDur : 0
        }()
        let windowStart = activeSeekWindowStartSec
        let localTarget = absoluteTargetSec - windowStart
        let safeLocal = IncompletePlaybackUpgrade.tipSeekBarMaxSec(playableSec: playable)
        if localTarget >= -0.25, localTarget <= safeLocal + 0.25 {
            let clampedLocal = min(max(0, localTarget), safeLocal)
            let wasPlaying = player.rate > 0.01
            PlaybackTrace.emit(String(
                format: "[DEBUG-ui] incomplete local seek abs=%.1fs → local=%.1fs (window=%.1fs)",
                absoluteTargetSec,
                clampedLocal,
                windowStart
            ))
            performCooperativeSeek(
                to: CMTime(seconds: clampedLocal, preferredTimescale: 600),
                precise: true
            ) { [weak self] _ in
                guard let self else { return }
                if wasPlaying { self.startPlaybackAtPreferredRate() }
                self.updatePlayPauseButtonIcon()
            }
            return
        }
        performIncompleteSeekWindow(to: absoluteTargetSec)
    }

    /// Swap tip/seek-window → finished full remux and land on the absolute click time.
    private func attachFullRemuxForAbsoluteSeek(
        fullTarget: URL,
        sourceURL: URL,
        absoluteTargetSec: Double
    ) {
        let wasPlaying = player.rate > 0.01 || (pendingResumePlayingAfterLoad == true)
        let generation = videoLoadGeneration
        let target = max(0, absoluteTargetSec)
        progressiveSeekToken += 1
        incompleteSeekWindowInFlightTargetSec = nil
        incompleteSeekWindowPendingTargetSec = nil
        // Pin the thumb on the click while the item swaps — avoids the preparing/buffering jump.
        isSeekingFromUI = true
        seekSlider.doubleValue = target
        hideCompatibilityFailure()
        pendingStartTimeAfterLoad = CMTime(seconds: target, preferredTimescale: 600)
        pendingResumePlayingAfterLoad = wasPlaying
        clearPreviewPlaybackState()
        fallbackConvertedOutputPaths.insert(fullTarget.path)
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] absolute seek → full remux ready t=%.1fs",
            target
        ))
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.videoLoadGeneration else { return }
            self.resolveAndAttach(
                playableURL: fullTarget,
                sourceURL: sourceURL,
                generation: generation
            )
            self.isSeekingFromUI = false
        }
    }

    /// `continuingPlayback`: chained from the end of the previous window. When that time
    /// isn't downloaded yet, wait for the torrent instead of soft-landing paused.
    private func performIncompleteSeekWindow(to absoluteTargetSec: Double, continuingPlayback: Bool = false) {
        downloadEdgeWaitToken += 1
        guard let sourceURL = playbackSourceURL ?? currentMediaURL else { return }
        let sourceDuration = activePreviewSourceDurationSec
            ?? {
                let itemDur = CMTimeGetSeconds(player.currentItem?.duration ?? .invalid)
                return itemDur.isFinite && itemDur > 1 ? itemDur : nil
            }()
        guard let sourceDuration, sourceDuration > 1 else {
            softLandIncompleteSeekFailure(sourceURL: sourceURL, absoluteTargetSec: absoluteTargetSec)
            return
        }
        let target = min(max(0, absoluteTargetSec), max(0, sourceDuration - 5))
        // Pin thumb on the click immediately — preparing wash used to leave the bar feeling
        // like a random buffering scrub.
        isSeekingFromUI = true
        seekSlider.doubleValue = target
        currentTimeLabel.stringValue = formatTime(target)
        // One seek-window remux at a time — superseding mid-ffmpeg caused Tahoe SIGSEGV.
        // Queue the latest click and apply when the in-flight window finishes.
        if let inFlight = incompleteSeekWindowInFlightTargetSec {
            incompleteSeekWindowPendingTargetSec = target
            PlaybackTrace.emit(String(
                format: "[DEBUG-fallback] incomplete seek window busy t=%.1fs (in-flight %.1fs) → queued",
                target,
                inFlight
            ))
            return
        }
        incompleteSeekWindowPendingTargetSec = nil
        let wasPlaying = player.rate > 0.01 || (pendingResumePlayingAfterLoad == true)
        let generation = videoLoadGeneration
        progressiveSeekToken += 1
        let seekToken = progressiveSeekToken
        incompleteSeekWindowInFlightTargetSec = target

        playbackPrepareActive = true
        updateSeekBarPreparingState()
        // No banner here — addSubview during seek-window attach still stresses Tahoe layout.
        // Seek-bar preparing wash is enough feedback.
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] incomplete seek window request t=%.1fs path=%@",
            target,
            sourceURL.lastPathComponent
        ))

        // User scrub: userInitiated so the window lands quickly. Tip-background remux stays
        // utility elsewhere so playback isn't starved.
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let pollIntervalNs: UInt64 = 100_000_000
            let maxWaitNs: UInt64 = 90 * 1_000_000_000
            var waited: UInt64 = 0
            var outputURL: URL?
            var refusedHollow = false
            var ready = false
            // One retry: a window can die mid-run (superseded / output unlinked). Waiting the
            // full 90s on a dead ffmpeg froze playback, then soft-landed paused.
            for attempt in 0..<2 {
                let startResult = FFmpegVideoFallback.beginSeekWindowRemux(
                    inputURL: sourceURL,
                    startSec: target,
                    sourceDurationSec: sourceDuration
                )
                switch startResult {
                case .cacheHit(let url), .started(let url):
                    outputURL = url
                case .refusedHollow:
                    outputURL = nil
                    refusedHollow = true
                case .failed:
                    outputURL = nil
                }
                guard let url = outputURL else { break }

                var attemptWaited: UInt64 = 0
                while waited < maxWaitNs {
                    if FFmpegVideoFallback.isOutputReadyForPlayback(at: url),
                       !FFmpegVideoFallback.remuxLooksTooSparseForPlayback(at: url) {
                        break
                    }
                    // ffmpeg exited without a usable output — stop waiting now.
                    if attemptWaited >= 500_000_000,
                       !FFmpegVideoFallback.isRemuxing(outputURL: url) {
                        // Termination handler marks ready asynchronously; one more beat.
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        waited += 300_000_000
                        break
                    }
                    try? await Task.sleep(nanoseconds: pollIntervalNs)
                    waited += pollIntervalNs
                    attemptWaited += pollIntervalNs
                }
                ready = FFmpegVideoFallback.isOutputReadyForPlayback(at: url)
                    && !FFmpegVideoFallback.remuxLooksTooSparseForPlayback(at: url)
                if ready || waited >= maxWaitNs { break }
                // Finished but sparse = ran into undownloaded bytes; retrying can't help.
                if FileManager.default.fileExists(atPath: url.path)
                    || FFmpegVideoFallback.lastRemuxWasRejectedSparse(at: url) { break }
                let stillCurrent = await MainActor.run {
                    seekToken == self.progressiveSeekToken && generation == self.videoLoadGeneration
                }
                guard stillCurrent else { return }
                PlaybackTrace.emit(String(
                    format: "[DEBUG-fallback] seek window died t=%.1fs attempt=%d — %@",
                    target,
                    attempt + 1,
                    attempt == 0 ? "retrying" : "giving up"
                ))
            }

            let wasRefusedHollow = refusedHollow
            let windowReady = ready
            guard let outputURL else {
                await MainActor.run {
                    guard seekToken == self.progressiveSeekToken, generation == self.videoLoadGeneration else { return }
                    self.clearIncompleteSeekWindowInFlight(matching: target)
                    self.playbackPrepareActive = false
                    self.isSeekingFromUI = false
                    self.updateSeekBarPreparingState()
                    if continuingPlayback {
                        self.waitForDownloadThenContinue(sourceURL: sourceURL, absoluteTargetSec: target)
                    } else {
                        self.softLandIncompleteSeekFailure(sourceURL: sourceURL, absoluteTargetSec: target)
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.flushPendingIncompleteSeekWindowIfNeeded()
                    }
                }
                return
            }
            let playableSec = windowReady
                ? (FFmpegVideoFallback.remuxOutputDurationSec(at: outputURL) ?? FFmpegVideoFallback.incompleteTipPackageCapSec)
                : 0
            let waitedMs = Double(waited) / 1_000_000

            await MainActor.run {
                guard seekToken == self.progressiveSeekToken, generation == self.videoLoadGeneration else { return }
                self.clearIncompleteSeekWindowInFlight(matching: target)
                self.playbackPrepareActive = false
                self.updateSeekBarPreparingState()
                guard windowReady, playableSec > 3 else {
                    self.isSeekingFromUI = false
                    if continuingPlayback {
                        // Usually a sparse window at the torrent's download edge.
                        self.waitForDownloadThenContinue(sourceURL: sourceURL, absoluteTargetSec: target)
                    } else {
                        self.softLandIncompleteSeekFailure(sourceURL: sourceURL, absoluteTargetSec: target)
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.flushPendingIncompleteSeekWindowIfNeeded()
                    }
                    return
                }
                PlaybackTrace.emit(String(
                    format: "[DEBUG-fallback] incomplete seek window ready t=%.1fs playable=%.1fs waitedMs=%.0f",
                    target,
                    playableSec,
                    waitedMs
                ))
                // Prefer a newer scrub queued while we remuxed.
                if let pending = self.incompleteSeekWindowPendingTargetSec, abs(pending - target) > 2 {
                    // Defer flush so we don't nest remux+attach in this MainActor turn.
                    DispatchQueue.main.async { [weak self] in
                        self?.flushPendingIncompleteSeekWindowIfNeeded()
                    }
                    return
                }
                self.incompleteSeekWindowPendingTargetSec = nil
                self.deepResumeFallbackTip = nil
                self.activeSeekWindowStartSec = target
                self.activePlayableDurationSec = playableSec
                self.activePreviewRefusesExtend = true
                self.tipPackageBoundaryHandlingActive = false
                // New window owns the timeline — allow prefetch of the *following* package.
                self.tipPackagePrefetchTargetSec = nil
                self.pendingStartTimeAfterLoad = .zero
                self.pendingResumePlayingAfterLoad = wasPlaying
                self.hideCompatibilityFailure()
                // Keep thumb pinned through attach so the bar doesn't snap to old local time.
                self.seekSlider.doubleValue = target
                // Past the CA display-cycle — bare async still lands inside a layout flush
                // on Tahoe and SIGSEGVs DesignLibrary during showVideoChrome / title sync.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self,
                          seekToken == self.progressiveSeekToken,
                          generation == self.videoLoadGeneration else { return }
                    self.resolveAndAttach(
                        playableURL: outputURL,
                        sourceURL: sourceURL,
                        generation: generation
                    )
                    self.isSeekingFromUI = false
                }
            }
        }
    }

    /// Warm the next tip/seek-window remux before EOS so chain attach is a cache hit.
    private func prefetchNextSeekWindowIfNeeded(localSec: Double, playableSec: Double) {
        guard IncompletePlaybackUpgrade.shouldPrefetchNextSeekWindow(
            refusesExtend: activePreviewRefusesExtend,
            localSec: localSec,
            playableSec: playableSec
        ) else { return }
        guard let sourceURL = playbackSourceURL ?? currentMediaURL,
              let sourceDuration = activePreviewSourceDurationSec,
              sourceDuration > 10 else { return }
        let absoluteEnd = max(0, activeSeekWindowStartSec) + max(0, playableSec)
        guard IncompletePlaybackUpgrade.shouldChainSeekWindowAtPackageEndOfStream(
            refusesExtend: true,
            tipOnlySession: true,
            absolutePackageEndSec: absoluteEnd,
            sourceDurationSec: sourceDuration,
            tipPackageCapSec: FFmpegVideoFallback.incompleteTipPackageCapSec
        ) else { return }
        let nextStart = IncompletePlaybackUpgrade.nextSeekWindowStartSec(
            windowStartSec: activeSeekWindowStartSec,
            playableSec: playableSec
        )
        if tipPackagePrefetchTargetSec == nextStart { return }
        // Starting a remux terminates any other running one — never kill a window that
        // playback / a scrub is waiting on just to warm the next package.
        if incompleteSeekWindowInFlightTargetSec != nil { return }
        tipPackagePrefetchTargetSec = nextStart
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] prefetch next seek window t=%.1fs (local=%.1fs playable=%.1fs)",
            nextStart,
            localSec,
            playableSec
        ))
        Task.detached(priority: .utility) {
            _ = FFmpegVideoFallback.beginSeekWindowRemux(
                inputURL: sourceURL,
                startSec: nextStart,
                sourceDurationSec: sourceDuration
            )
        }
    }

    private func clearIncompleteSeekWindowInFlight(matching target: Double) {
        if incompleteSeekWindowInFlightTargetSec == target {
            incompleteSeekWindowInFlightTargetSec = nil
        }
    }

    private func flushPendingIncompleteSeekWindowIfNeeded() {
        guard incompleteSeekWindowInFlightTargetSec == nil,
              let pending = incompleteSeekWindowPendingTargetSec else { return }
        incompleteSeekWindowPendingTargetSec = nil
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] incomplete seek window flush pending t=%.1fs",
            pending
        ))
        performIncompleteSeekWindow(to: pending)
    }

    /// Playback reached the torrent's download edge: hold on the last frame, poll until
    /// the bytes at `absoluteTargetSec` arrive, then continue — instead of pausing forever.
    private func waitForDownloadThenContinue(sourceURL: URL, absoluteTargetSec: Double) {
        downloadEdgeWaitToken += 1
        let token = downloadEdgeWaitToken
        let generation = videoLoadGeneration
        guard let sourceDuration = activePreviewSourceDurationSec, sourceDuration > 1 else {
            softLandIncompleteSeekFailure(sourceURL: sourceURL, absoluteTargetSec: absoluteTargetSec)
            return
        }
        showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: sourceURL))
        updatePlayPauseButtonIcon()
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] download edge t=%.1fs — waiting for bytes",
            absoluteTargetSec
        ))
        let started = CFAbsoluteTimeGetCurrent()
        // Whole next window must sit inside the contiguous head (one sample can land on a
        // stray downloaded piece and still yield a sparse window).
        let neededFraction = min(1, (absoluteTargetSec + FFmpegVideoFallback.incompleteTipPackageCapSec) / sourceDuration)
        let windowDownloaded: @Sendable () -> Bool = {
            IncompletePlaybackUpgrade.downloadEdgeWindowCovered(
                sourceComplete: !IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL),
                contiguousHeadFraction: IncompleteMediaProbe.contiguousHeadFraction(at: sourceURL),
                neededFraction: neededFraction
            )
        }
        Task.detached(priority: .utility) { [weak self] in
            // Already downloaded yet the window failed → not a download problem; don't loop.
            if windowDownloaded() {
                guard let strongSelf = self else { return }
                await MainActor.run {
                    guard token == strongSelf.downloadEdgeWaitToken,
                          generation == strongSelf.videoLoadGeneration else { return }
                    strongSelf.softLandIncompleteSeekFailure(sourceURL: sourceURL, absoluteTargetSec: absoluteTargetSec)
                }
                return
            }
            while true {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self else { return }
                let current = await MainActor.run {
                    token == self.downloadEdgeWaitToken && generation == self.videoLoadGeneration
                }
                guard current else { return }
                guard windowDownloaded() else { continue }
                await MainActor.run {
                    guard token == self.downloadEdgeWaitToken,
                          generation == self.videoLoadGeneration else { return }
                    PlaybackTrace.emit(String(
                        format: "[DEBUG-fallback] download edge t=%.1fs arrived after %.0fs — continuing",
                        absoluteTargetSec,
                        CFAbsoluteTimeGetCurrent() - started
                    ))
                    self.hideCompatibilityFailure()
                    self.pendingResumePlayingAfterLoad = true
                    self.performIncompleteSeekWindow(to: absoluteTargetSec, continuingPlayback: true)
                }
                return
            }
        }
    }

    private func softLandIncompleteSeekFailure(sourceURL: URL, absoluteTargetSec: Double) {
        showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: sourceURL))
        if let tip = deepResumeFallbackTip {
            deepResumeFallbackTip = nil
            if tip.generation == videoLoadGeneration, tip.sourceURL == sourceURL {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-fallback] deep resume window fail abs=%.1fs → attach tip from 0",
                    absoluteTargetSec
                ))
                pendingStartTimeAfterLoad = .zero
                pendingResumePlayingAfterLoad = true
                resolveAndAttach(playableURL: tip.playableURL, sourceURL: tip.sourceURL, generation: tip.generation)
                return
            }
        }
        let playable = activePlayableDurationSec > 3 ? activePlayableDurationSec : 0
        let local = IncompletePlaybackUpgrade.tipSeekBarMaxSec(playableSec: playable)
        let wasPlaying = player.rate > 0.01
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] incomplete seek window fail abs=%.1fs → local=%.1fs window=%.1fs",
            absoluteTargetSec,
            local,
            activeSeekWindowStartSec
        ))
        performCooperativeSeek(
            to: CMTime(seconds: local, preferredTimescale: 600),
            precise: false
        ) { [weak self] _ in
            guard let self else { return }
            if wasPlaying { self.startPlaybackAtPreferredRate() }
            self.updatePlayPauseButtonIcon()
        }
    }

    private func performProgressiveSeek(to targetSec: Double) {
        guard let previewURL = observedItemPlayableURL,
              let sourceURL = playbackSourceURL ?? currentMediaURL else { return }
        let wasPlaying = player.rate > 0 || (pendingResumePlayingAfterLoad == true)
        let generation = videoLoadGeneration

        // Tip-only / incomplete / oversized: absolute seek windows.
        if activePreviewRefusesExtend || FFmpegVideoFallback.sourceTooLargeForRetainedRemux(sourceURL) {
            performIncompleteSeekWindow(to: targetSec)
            return
        }

        // Full remux already ready → attach and land there.
        if let fullTarget = activePreviewFullTargetURL,
           FFmpegVideoFallback.isFullRemuxReady(at: fullTarget) {
            progressiveSeekToken += 1
            hideCompatibilityFailure()
            pendingStartTimeAfterLoad = CMTime(seconds: targetSec, preferredTimescale: 600)
            pendingResumePlayingAfterLoad = wasPlaying
            clearPreviewPlaybackState()
            fallbackConvertedOutputPaths.insert(fullTarget.path)
            PlaybackTrace.emit(String(
                format: "[DEBUG-fallback] progressive seek → full remux ready t=%.1fs",
                targetSec
            ))
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.videoLoadGeneration else { return }
                self.resolveAndAttach(
                    playableURL: fullTarget,
                    sourceURL: sourceURL,
                    generation: generation
                )
            }
            return
        }

        // Keep cooking the full remux, but do NOT soft-land the tip and wait —
        // mid-bar scrub must land via seek window immediately (soft-land felt broken
        // and stacked layout churn that crashed DesignLibrary on Tahoe).
        if let fullTarget = activePreviewFullTargetURL {
            _ = FFmpegVideoFallback.ensureBackgroundFullRemux(
                inputURL: sourceURL,
                outputURL: fullTarget
            )
        }

        // Growing tip already covers the click → seek inside the tip package.
        let playable = max(
            activePlayableDurationSec,
            FFmpegVideoFallback.remuxOutputDurationSec(at: previewURL) ?? 0
        )
        let tipCoversTarget = playable >= targetSec - 2 && playable > 3
        if tipCoversTarget {
            progressiveSeekToken += 1
            activePlayableDurationSec = max(activePlayableDurationSec, playable)
            PlaybackTrace.emit(String(
                format: "[DEBUG-fallback] progressive seek → tip extent t=%.1fs playable=%.1fs",
                targetSec,
                playable
            ))
            performCooperativeSeek(
                to: CMTime(seconds: min(targetSec, playable - 0.5), preferredTimescale: 600),
                precise: false
            ) { [weak self] _ in
                guard let self else { return }
                if wasPlaying { self.startPlaybackAtPreferredRate() }
            }
            return
        }

        // fullRemuxReady already handled above — deep seek → window.
        guard IncompletePlaybackUpgrade.shouldOpenSeekWindowForProgressiveDeepSeek(
            fullRemuxReady: false,
            tipCoversTarget: tipCoversTarget
        ) else { return }
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] progressive seek → window (full remux not ready) t=%.1fs playable=%.1fs",
            targetSec,
            playable
        ))
        performIncompleteSeekWindow(to: targetSec)
    }

    @objc private func volumeSliderChanged() {
        guard audioOutputEnabled else { return }
        let start = CFAbsoluteTimeGetCurrent()
        desiredPlaybackVolume = Float(volumeSlider.doubleValue)
        if desiredPlaybackVolume < 0.01 {
            isUserVolumeMuted = true
        } else {
            isUserVolumeMuted = false
            volumeLevelBeforeUserMute = desiredPlaybackVolume
        }
        applyEffectivePlaybackVolume()
        updateVolumeMuteButtonIcon()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print(String(format: "[DEBUG-ui] volume=%.2fms", elapsedMs))
        DispatchQueue.main.async { [weak self] in
            self?.focusPlaybackSurfaceForTransportShortcuts()
        }
    }

    /// Pause and mute Laugh only (not system output) before swapping items.
    private func preparePlayerForVideoSwitch() {
        volumeRampToken += 1
        isMutedForSwitch = true
        if mpvBackendActive {
            activeSession?.pause()
        }
        player.pause()
        player.isMuted = true
        updatePlayPauseButtonIcon()
        print("[DEBUG-playback] paused Laugh for video switch (player muted, volume unchanged)")
    }

    /// Stop Laugh audio/video output without `replaceCurrentItem(nil)` — that call can reset Core Audio for all apps.
    private func suspendPlayerOutputForStillOrEmpty() {
        stopMpvBackend()
        volumeRampToken += 1
        isMutedForSwitch = true
        renderMonitor.reset()
        freezeWatchdog.reset()
        detachCurrentPlayerItemObserver()
        lastPlaybackStartedItemID = nil
        player.pause()
        player.isMuted = true
        player.volume = 0
        disconnectPlayerFromVideoSurfaces()
        updatePlayPauseButtonIcon()
        print("[DEBUG-playback] suspended AVPlayer output (still image / empty — no item teardown)")
    }

    private func startFreezeWatchdog(for item: AVPlayerItem) {
        freezeWatchdog.isSeekingProvider = { [weak self] in
            self?.isSeekingFromUI == true
        }
        freezeWatchdog.isDisplaySuppressedProvider = { [weak self] in
            self?.isPlaybackDisplaySuppressed() ?? false
        }
        freezeWatchdog.onFreezeDetected = { [weak self] in
            self?.recoverFromPlaybackFreeze()
        }
        freezeWatchdog.begin(player: player, item: item)
    }

    /// Tip / seek-window packages can stall the AV clock with rate still >0 — the periodic
    /// time observer then goes silent. Poll on a wall timer so we can nudge or chain.
    private func startTipPackageStallMonitorIfNeeded() {
        guard activePreviewRefusesExtend else {
            stopTipPackageStallMonitor()
            return
        }
        stopTipPackageStallMonitor()
        tipPackageStallLastLocalSec = -1
        tipPackageStallLastMotionAt = CFAbsoluteTimeGetCurrent()
        tipPackageStallRecoveryCount = 0
        tipPackageStallTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.pollTipPackageStall()
        }
    }

    private func stopTipPackageStallMonitor() {
        tipPackageStallTimer?.invalidate()
        tipPackageStallTimer = nil
        tipPackageStallLastLocalSec = -1
        tipPackageStallLastMotionAt = 0
        tipPackageStallRecoveryCount = 0
    }

    private func pollTipPackageStall() {
        guard activePreviewRefusesExtend else {
            stopTipPackageStallMonitor()
            return
        }
        guard !playbackPrepareActive,
              incompleteSeekWindowInFlightTargetSec == nil,
              !tipPackageBoundaryHandlingActive,
              !isSeekingFromUI else {
            tipPackageStallLastMotionAt = CFAbsoluteTimeGetCurrent()
            return
        }
        let local = CMTimeGetSeconds(player.currentTime())
        let rate = player.rate
        let now = CFAbsoluteTimeGetCurrent()
        guard local.isFinite else { return }

        if tipPackageStallLastLocalSec < 0 {
            tipPackageStallLastLocalSec = local
            tipPackageStallLastMotionAt = now
            return
        }

        if abs(local - tipPackageStallLastLocalSec) > 0.2 {
            tipPackageStallLastLocalSec = local
            tipPackageStallLastMotionAt = now
            tipPackageStallRecoveryCount = 0
            return
        }

        let sinceMotion = now - tipPackageStallLastMotionAt
        guard IncompletePlaybackUpgrade.shouldRecoverTipPackageStall(
            rate: rate,
            localSec: local,
            lastLocalSec: tipPackageStallLastLocalSec,
            secondsSinceMotion: sinceMotion
        ) else { return }

        recoverTipPackageStall(localSec: local)
    }

    private func recoverTipPackageStall(localSec: Double) {
        tipPackageStallRecoveryCount += 1
        tipPackageStallLastMotionAt = CFAbsoluteTimeGetCurrent()
        PlaybackTrace.emit(String(
            format: "[DEBUG-fallback] tip/window clock stall local=%.2fs rate=%.2f recovery=%d",
            localSec,
            player.rate,
            tipPackageStallRecoveryCount
        ))

        if tipPackageStallRecoveryCount <= 2 {
            kickVideoDisplayAfterSeek()
            let nudgeSec = max(0, localSec + 0.05)
            player.seek(
                to: CMTime(seconds: nudgeSec, preferredTimescale: 600),
                toleranceBefore: .positiveInfinity,
                toleranceAfter: .positiveInfinity
            ) { [weak self] _ in
                self?.startPlaybackAtPreferredRate()
            }
            return
        }

        // Nudges failed — treat as package EOS and chain / soft-land.
        tipPackageBoundaryHandlingActive = true
        player.pause()
        if !handleIncompleteTipEndOfStreamIfNeeded() {
            tipPackageBoundaryHandlingActive = false
            if let sourceURL = playbackSourceURL ?? currentMediaURL {
                showCompatibilityFailure(PlaybackErrorFormatter.stillDownloadingNotice(for: sourceURL))
            }
            updatePlayPauseButtonIcon()
        }
    }

    /// VideoOutput stops delivering frames when Laugh is inactive or covered — not a real freeze.
    private func isPlaybackDisplaySuppressed() -> Bool {
        if NSApp.isActive == false { return true }
        guard let window = view.window else { return true }
        if window.occlusionState.contains(.visible) == false { return true }
        return false
    }

    /// Soft recovery when the clock advances but frames/audio have died (long-session AVPlayer hang).
    /// Seeks without pausing — cooperative pause was audible as playback "stopping" on false positives.
    private func recoverFromPlaybackFreeze() {
        guard !mpvBackendActive else { return }
        guard let item = player.currentItem, item === observedItem else { return }
        guard player.rate > 0.01 else { return }
        guard !isPlaybackDisplaySuppressed() else { return }

        let current = item.currentTime()
        let currentSec = CMTimeGetSeconds(current)
        guard currentSec.isFinite else { return }

        freezeWatchdog.noteRecoveryStarted()
        let nudge = CMTimeAdd(current, CMTime(seconds: 0.05, preferredTimescale: 600))
        let resumeRate = player.rate
        PlaybackTrace.emit(String(
            format: "[DEBUG-qos] freeze_watchdog recovering with seek nudge at %.2fs",
            currentSec
        ))
        player.seek(to: nudge, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.isMutedForSwitch {
                    self.restoreAudioAfterSwitchSmoothly()
                }
                self.ensureLaughVolumeIfPlaying()
                self.kickVideoDisplayAfterSeek()
                if finished, self.player.rate < 0.01, !self.isMutedForSwitch {
                    self.player.rate = resumeRate > 0.01 ? resumeRate : self.preferredPlaybackRate
                }
                // Force volume even if safety-net guards thought we were fine — freeze
                // recoveries often leave isMuted=true with volume still at the UI value.
                if self.audioOutputEnabled, !self.isUserVolumeMuted {
                    self.applyEffectivePlaybackVolume()
                }
                self.freezeWatchdog.noteRecoveryFinished()
            }
        }
    }

    private func connectPlayerToVideoSurfaces() {
        guard !mpvBackendActive else { return }
        playerSurfaceView.setMpvEmbeddingActive(false)
        if !isMutedForSwitch {
            player.isMuted = false
        }
        if playerSurfaceView.player !== player {
            playerSurfaceView.player = player
        }
    }

    private func disconnectPlayerFromVideoSurfaces() {
        if playerSurfaceView.player != nil {
            playerSurfaceView.player = nil
        }
        playbackMiniPreview.detachVideoPlayer()
    }

    private func restoreAudioAfterSwitchSmoothly() {
        guard audioOutputEnabled else {
            isMutedForSwitch = false
            return
        }
        isMutedForSwitch = false
        applyEffectivePlaybackVolume()
        updateVolumeMuteButtonIcon()
        print(String(format: "[DEBUG-playback] restored Laugh volume=%.2f muted=%@", effectivePlaybackVolume(), isUserVolumeMuted.description))
    }

    /// Safety net after playback has actually started — never during an in-flight switch.
    private func ensureLaughVolumeIfPlaying() {
        guard activeMediaKind == .video else { return }
        guard audioOutputEnabled else { return }
        guard !isMutedForSwitch else { return }
        guard !isUserVolumeMuted, desiredPlaybackVolume > 0.01 else { return }
        if mpvBackendActive {
            guard mpvPlaybackStarted, activeSession?.isPlaying == true else { return }
            guard effectivePlaybackVolume() > 0.01 else { return }
            activeSession?.setVolume(effectivePlaybackVolume())
            return
        }
        guard lastPlaybackStartedItemID != nil else { return }
        guard player.currentItem != nil else { return }
        // Also fix mute while paused — user often hits play after a freeze and expects sound.
        guard player.volume < 0.01 || player.isMuted else { return }
        applyEffectivePlaybackVolume()
        print(String(format: "[DEBUG-playback] volume safety restore=%.2f", effectivePlaybackVolume()))
    }

    @objc private func queuePreviousPressed() {
        playPreviousInQueue()
    }

    @objc private func queueNextPressed() {
        playNextInQueue()
    }

    @objc private func speedStepDownPressed() {
        stepPlaybackSpeed(by: -1)
    }

    @objc private func speedStepUpPressed() {
        stepPlaybackSpeed(by: 1)
    }

    @objc private func queuePressed() {
        toggleQueuePopover()
    }

    @objc private func settingsPressed() {
        guard activeMediaKind != .empty, playbackLibraryOverlay == .closed else { return }
        if isSettingsPanelFullyOpen() {
            hideSettingsSheet()
        } else {
            showSettingsSheet()
        }
    }

    @objc private func imageInfoPressed() {
        guard activeMediaKind == .image, playbackLibraryOverlay == .closed else { return }
        if isLeftImageInfoFullyOpen() {
            hideLeftImageInfoSheet()
        } else {
            showLeftImageInfoSheet()
        }
    }

    private func updateImageInfoButtonAppearance() {
        let open = activeMediaKind == .image && isLeftImageInfoFullyOpen()
        imageInfoButton.toolTip = open ? "Hide Info" : "Show Info"
        imageInfoButton.idleTintColor = MusicStylePlaybackBar.accessoryIconTintColor
    }

    @objc private func libraryPressed() {
        if activeMediaKind == .empty {
            librarySidebar.reloadRoots()
            libraryBrowse.reloadContent()
            return
        }
        if playbackLibraryOverlay != .closed {
            collapsePlaybackLibraryOverlay()
        } else {
            showPlaybackLibraryPanel()
        }
    }

    @objc private func videoSettingsTabPressed(_ sender: NSButton) {
        let index = videoSettingsTabButtons.firstIndex(where: { $0 === sender }) ?? sender.tag
        selectVideoSettingsTab(index: index)
    }

    func selectVideoSettingsTab(index: Int) {
        guard activeMediaKind == .video else { return }
        selectedVideoSettingsTabIndex = max(0, min(index, 2))
        applySettingsTabButtonState()
        updateSettingsTabVisibility()
        if selectedVideoSettingsTabIndex == 1 {
            updateAudioEQAvailability()
            Task { await refreshAudioTrackPicker() }
        } else if selectedVideoSettingsTabIndex == 2 {
            let syncPlayback = isSubtitlePlaybackReady()
            Task { await refreshSubtitleSettings(syncPlayback: syncPlayback, applyAppearance: false) }
        }
    }

    @objc private func imageSettingsTabPressed(_ sender: NSButton) {
        let index = imageSettingsTabButtons.firstIndex(where: { $0 === sender }) ?? sender.tag
        guard activeMediaKind == .image else { return }
        selectedImageSettingsTabIndex = max(0, min(index, 1))
        applySettingsTabButtonState()
        updateSettingsTabVisibility()
    }

    @objc func imageZoomIn() {
        imageSurfaceView.setZoomScale(min(imageSurfaceView.zoomScale * 1.15, 24.0))
        updateImageZoomPercentLabel()
    }

    @objc func imageZoomOut() {
        imageSurfaceView.setZoomScale(max(imageSurfaceView.zoomScale / 1.15, 0.2))
        updateImageZoomPercentLabel()
    }

    @objc func imageFit() {
        imageSurfaceView.resetZoom()
        updateImageZoomPercentLabel()
    }

    @objc func imageCropPressed() {
        guard activeMediaKind == .image else { return }
        if isImageCropMode {
            cancelImageCropMode()
        } else {
            beginImageCropMode()
        }
    }

    @objc private func imageCropAspectChanged() {
        guard isImageCropMode else { return }
        imageSurfaceView.setCropAspect(imageCropBar.selectedAspect)
    }

    @objc private func imageCropCancelPressed() {
        cancelImageCropMode()
    }

    @objc private func imageCropApplyPressed() {
        guard isImageCropMode else { return }
        imageSurfaceView.applyCropDraft()
        isImageCropMode = false
        updateImageCropChrome()
        updateImageStudioCommitFooter()
        updateImageZoomPercentLabel()
    }

    private func beginImageCropMode() {
        guard imageSurfaceView.enterCropMode(aspect: imageCropBar.selectedAspect) else { return }
        isImageCropMode = true
        updateImageCropChrome()
        updateImageZoomPercentLabel()
    }

    private func cancelImageCropMode() {
        guard isImageCropMode || imageSurfaceView.isCropMode else { return }
        // Cancel abandons the session: clear crop/straighten and undo mid-session
        // rotate/flip (restored to orientation at crop entry).
        imageSurfaceView.cancelCropMode(restoreOriginal: true)
        isImageCropMode = false
        updateImageCropChrome()
        updateImageStudioCommitFooter()
        updateImageZoomPercentLabel()
    }

    private func updateImageCropChrome() {
        let cropping = isImageCropMode
        imageCropBar.isHidden = !cropping
        imageLeadingAccessoryCluster.isHidden = cropping
        imageTransportCluster.isHidden = cropping
        imageAccessoryCluster.isHidden = cropping
        imageRotateLeftButton.isEnabled = !cropping
        imageRotateRightButton.isEnabled = !cropping
        imageBarHeightConstraint?.constant = cropping
            ? ImageCropBarView.preferredChromeHeight
            : 52
        if cropping {
            // Crop chrome uses a compact aspect popup + transform actions.
            imageBarWidthConstraint?.constant = max(
                imageBarWidthConstraint?.constant ?? 420,
                420
            )
        } else {
            let contentWidth = view.bounds.width > 1 ? view.bounds.width : 1100
            imageBarWidthConstraint?.constant = MusicStylePlaybackBar.preferredBarWidth(
                forContentWidthPoints: contentWidth
            )
        }
        // Recrop the photo against the updated tools bar.
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        updateImageStudioLayoutInsets()
    }

    @objc func imageActualSize() {
        let scale = view.window?.backingScaleFactor
            ?? view.window?.screen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        imageSurfaceView.setActualSizeZoom(backingScaleFactor: scale)
        updateImageZoomPercentLabel()
    }

    @objc func imageRotateLeft() {
        imageSurfaceView.rotateLeft()
        updateImageStudioCommitFooter()
        updateImageZoomPercentLabel()
    }

    @objc func imageRotateRight() {
        imageSurfaceView.rotateRight()
        updateImageStudioCommitFooter()
        updateImageZoomPercentLabel()
    }

    @objc private func imageCropFlipHorizontal() {
        imageSurfaceView.flipHorizontalAxis()
        updateImageStudioCommitFooter()
        updateImageZoomPercentLabel()
    }

    @objc private func imageCropFlipVertical() {
        imageSurfaceView.flipVerticalAxis()
        updateImageStudioCommitFooter()
        updateImageZoomPercentLabel()
    }

    private func toggleImageFitActualSize() {
        guard activeMediaKind == .image else { return }
        let scale = view.window?.backingScaleFactor
            ?? view.window?.screen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        if imageSurfaceView.isApproximatelyFitZoom {
            imageSurfaceView.setActualSizeZoom(backingScaleFactor: scale)
        } else {
            imageSurfaceView.resetZoom()
        }
        updateImageZoomPercentLabel()
    }
}

extension PlayerViewController: SettingsColorWellInteractionDelegate {
    func colorWellDidBeginInteraction(_ colorWell: SettingsColorWell) {
        suppressSettingsDismissForColorPicker = true
    }

    func colorWellDidEndInteraction(_ colorWell: SettingsColorWell) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.suppressSettingsDismissForColorPicker = false
        }
    }
}

// MARK: - Shortcut command funnel

extension PlayerViewController {
    private static let standardSeekSeconds = PlaybackTransportShortcuts.standardSeekSeconds
    private static let fineSeekSeconds = PlaybackTransportShortcuts.fineSeekSeconds
    private static let volumeStep = PlaybackTransportShortcuts.volumeStep

    func installVideoDoubleClickFullscreenMonitor() {
        guard videoDoubleClickMonitor == nil else { return }
        videoDoubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return event }
            guard event.clickCount == 2 else { return event }

            if self.shouldZoomWindowForTitleBarDoubleClick(at: event.locationInWindow) {
                self.zoomMainWindowToFillVisibleDesktop()
                return event
            }

            guard self.activeMediaKind == .video,
                  self.shouldToggleFullscreenForVideoDoubleClick(at: event.locationInWindow) else {
                return event
            }
            self.prepareImmersiveChromeForFullscreenToggle()
            self.view.window?.toggleFullScreen(nil)
            return event
        }
    }

    private func shouldToggleFullscreenForVideoDoubleClick(at windowLocation: NSPoint) -> Bool {
        guard !playerSurfaceView.isHidden else { return false }
        let pointInSurface = playerSurfaceView.convert(windowLocation, from: nil)
        guard playerSurfaceView.bounds.contains(pointInSurface) else { return false }
        return !isPointOverVideoChrome(windowLocation)
    }

    /// Double-click the immersive title-bar band to zoom the window (menu bar + Dock stay).
    /// Works in image studio and folder/library view — the chrome strip is hit-through, so
    /// library content underneath must not block this gesture.
    private func shouldZoomWindowForTitleBarDoubleClick(at windowLocation: NSPoint) -> Bool {
        let libraryOpen = playbackLibraryOverlay != .closed
        let imageStudio = activeMediaKind == .image
        let libraryHome = activeMediaKind == .empty
        guard libraryOpen || imageStudio || libraryHome else { return false }

        let point = view.convert(windowLocation, from: nil)
        guard view.bounds.contains(point) else { return false }
        let titleHeight = max(
            ImmersiveWindowChrome.titleBarChromeStripHeight(for: view.window),
            titleBarChromeStrip.isHidden ? 28 : titleBarChromeStrip.bounds.height
        )
        // NSView: y=0 at bottom — title bar occupies the top strip.
        guard point.y >= (view.bounds.maxY - titleHeight - 2) else { return false }

        // Ignore interactive chrome that can sit in/near the strip (settings, banners, etc.),
        // but allow library sidebar/browse which intentionally extend under the title bar.
        if isPointOverTitleBarBlockingChrome(windowLocation) { return false }
        return true
    }

    private func isPointOverTitleBarBlockingChrome(_ windowLocation: NSPoint) -> Bool {
        let blockers: [NSView] = [
            controlsContainer,
            imageControlsContainer,
            imageFolderCarousel,
            imageStudioMetaBar,
            leftImageInfoSheet,
            rightSettingsSheet,
            compatibilityBanner,
            queueDropZone,
            openButton,
            hintLabel,
            playbackMiniPreview
        ]
        for chrome in blockers where !chrome.isHidden {
            let local = chrome.convert(windowLocation, from: nil)
            if chrome.bounds.contains(local) {
                return true
            }
        }
        return false
    }

    /// Fill the screen’s visible frame (excludes menu bar / Dock). Toggles back via `zoom`.
    private func zoomMainWindowToFillVisibleDesktop() {
        guard let window = view.window else { return }
        // Soft invalidate only — never force layout before zoom (same Tahoe DesignLibrary rule).
        prepareImmersiveChromeForFullscreenToggle()
        // Standard macOS zoom — fills visible desktop, does not enter Spaces fullscreen.
        if window.styleMask.contains(.resizable) {
            window.zoom(nil)
        }
    }

    private func isPointOverVideoChrome(_ windowLocation: NSPoint) -> Bool {
        let chrome: [NSView] = [
            controlsContainer,
            imageControlsContainer,
            imageFolderCarousel,
            imageStudioMetaBar,
            leftImageInfoSheet,
            rightSettingsSheet,
            librarySidebar,
            libraryBrowse,
            compatibilityBanner,
            queueDropZone,
            openButton,
            hintLabel,
            playbackMiniPreview
        ]
        for view in chrome where !view.isHidden {
            let local = view.convert(windowLocation, from: nil)
            if view.bounds.contains(local) {
                return true
            }
        }
        return false
    }

    func installKeyboardShortcutMonitor() {
        guard keyboardShortcutMonitor == nil else { return }
        keyboardShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard self.view.window?.isKeyWindow == true else { return event }
            if self.handleKeyboardEvent(event) {
                return nil
            }
            return event
        }
    }

    func installScrollShortcutMonitor() {
        guard scrollShortcutMonitor == nil else { return }
        scrollShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            guard event.window === self.view.window || self.view.window?.isKeyWindow == true else {
                return event
            }
            guard self.handlePlaybackScrollEvent(event) else { return event }
            return nil
        }
    }

    /// Vertical wheel → volume; horizontal / ⇧+vertical → seek.
    @discardableResult
    func handlePlaybackScrollEvent(_ event: NSEvent) -> Bool {
        guard activeMediaKind == .video else { return false }
        guard !keyboardFocusBlocksTransportShortcuts else { return false }
        guard shouldHandlePlaybackScroll(at: event.locationInWindow) else { return false }

        let flags = PlaybackTransportShortcuts.chordModifiers(from: event)
        guard !flags.contains(.command), !flags.contains(.option), !flags.contains(.control) else {
            return false
        }

        var deltaX = event.scrollingDeltaX
        var deltaY = event.scrollingDeltaY
        if abs(deltaX) < 0.01, abs(deltaY) < 0.01 {
            deltaX = event.deltaX
            deltaY = event.deltaY
        }
        // Ignore pure momentum crumbs with no delta.
        guard abs(deltaX) > 0.01 || abs(deltaY) > 0.01 else { return false }

        let action = PlaybackTransportShortcuts.consumeScroll(
            deltaX: deltaX,
            deltaY: deltaY,
            shiftPressed: flags.contains(.shift),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            volumeAccumulator: &scrollVolumeAccumulator,
            seekAccumulator: &scrollSeekAccumulator
        )
        guard let action else { return false }

        switch action {
        case .volume(let delta):
            commandAdjustVolume(by: delta)
        case .seek(let seconds):
            commandSeek(bySeconds: seconds)
        }
        return true
    }

    private func shouldHandlePlaybackScroll(at windowLocation: NSPoint) -> Bool {
        guard !playerSurfaceView.isHidden else { return false }
        let pointInView = view.convert(windowLocation, from: nil)
        guard view.bounds.contains(pointInView) else { return false }

        // Let settings / library keep their own scrolling.
        if !rightSettingsSheet.isHidden {
            let local = rightSettingsSheet.convert(windowLocation, from: nil)
            if rightSettingsSheet.bounds.contains(local) { return false }
        }
        if playbackLibraryOverlay != .closed {
            if librarySidebar.frame.contains(pointInView) || libraryBrowse.frame.contains(pointInView) {
                return false
            }
        }
        return true
    }

    /// Keep the playback bar visible while seek / volume is being adjusted.
    private func noteTransportChromeActivity() {
        noteImmersiveChromePointerActivity()
    }

    /// Prefer keyboard focus on the video surface so chrome controls do not keep key focus.
    func focusPlaybackSurfaceForTransportShortcuts() {
        guard activeMediaKind == .video else { return }
        guard let window = view.window else { return }
        if keyboardFocusBlocksTransportShortcuts { return }
        window.makeFirstResponder(playerSurfaceView)
    }

    func commandToggleLibraryPanel() {
        if isImageSlideshowActive {
            exitImageSlideshow()
        }
        if activeMediaKind == .empty {
            librarySidebar.reloadRoots()
            libraryBrowse.reloadContent()
            if playbackLibraryOverlay == .closed {
                showFullMediaLibrary()
            } else {
                hideMediaLibrary()
            }
            return
        }
        if playbackLibraryOverlay != .closed {
            collapsePlaybackLibraryOverlay()
        } else {
            showPlaybackLibraryPanel()
        }
    }

    func commandToggleSettingsInspector() {
        if isImageSlideshowActive {
            exitImageSlideshow()
            return
        }
        guard activeMediaKind != .empty, playbackLibraryOverlay == .closed else { return }
        if isSettingsPanelFullyOpen() {
            hideSettingsSheet()
        } else {
            showSettingsSheet()
        }
    }

    func commandSelectSettingsTab(_ index: Int) {
        guard activeMediaKind == .video else { return }
        if rightSettingsSheet.isHidden, playbackLibraryOverlay == .closed {
            showSettingsSheet()
        }
        selectVideoSettingsTab(index: index)
    }

    func commandStopAndClose() {
        hidePlaybackMiniPreview()
        guard activeMediaKind != .empty else { return }
        showEmptySurface()
    }

    /// Stop all audio backends before the process exits. Window close does not reliably run `deinit`.
    func prepareForTermination() {
        persistPlaybackResumePosition(force: true)
        stopMpvBackend()
        MpvPlaybackController.terminateRunningProcesses()
        volumeRampToken += 1
        activeSession?.pause()
        player.pause()
        player.isMuted = true
        player.volume = 0
        FFmpegVideoFallback.terminateRunningProcesses()
    }

    /// Remember playhead for the current source video (UserDefaults). Skips remux cache paths.
    private func persistPlaybackResumePosition(force: Bool = false) {
        guard activeMediaKind == .video else { return }
        clearTimelineBlockIfItemMatches()
        if blockTimelineUntilItemMatches { return }
        let source = playbackSourceURL ?? currentMediaURL
        guard let source, !isGeneratedFallbackURL(source) else { return }
        // Refuse to write while the player/mpv is still on another file (or not ready yet).
        if mpvBackendActive {
            guard mpvPlaybackStarted else { return }
            if let active = activePlaybackFileURL?.standardizedFileURL {
                let sourcePath = source.standardizedFileURL
                let activeIsSource = active == sourcePath
                let activeIsRemuxOfSource = isGeneratedFallbackURL(active)
                    && playbackSourceURL?.standardizedFileURL == sourcePath
                guard activeIsSource || activeIsRemuxOfSource else { return }
            }
        } else {
            guard player.currentItem != nil, currentPlayerItemMatchesSource(source) else { return }
        }

        let now = CFAbsoluteTimeGetCurrent()
        if !force, (now - lastResumePersistAt) < 2.5 {
            return
        }
        // A freshly (re)attached stream reads 0:00 until its start seek lands; saving that
        // would wipe the resume point (saves under 3s clear it).
        if hlsStreamActive,
           pendingStartTimeAfterLoad != nil || player.currentItem?.status != .readyToPlay || isSeekingFromUI {
            return
        }

        let currentSec: Double
        let durationSec: Double?
        if mpvBackendActive, let session = activeSession {
            currentSec = session.currentTimeSec
            let d = session.durationSec
            durationSec = (d.isFinite && d > 0) ? d : nil
        } else {
            let local = CMTimeGetSeconds(player.currentTime())
            if activePreviewRefusesExtend {
                let absolute = activeSeekWindowStartSec + (local.isFinite ? max(0, local) : 0)
                // Freewheel past tip/window must not poison resume past real media.
                currentSec = IncompletePlaybackUpgrade.clampedAbsoluteResumeSec(
                    absoluteSec: absolute,
                    windowStartSec: activeSeekWindowStartSec,
                    playableSec: activePlayableDurationSec > 3
                        ? activePlayableDurationSec
                        : IncompletePlaybackUpgrade.tipPackageCapDefaultSec
                )
            } else {
                currentSec = local
            }
            if (activePreviewRefusesExtend || hlsStreamActive),
               let preview = activePreviewSourceDurationSec, preview > 0 {
                // Stream item duration is only the downloaded part — never "near the end".
                durationSec = preview
            } else {
                let itemDuration = player.currentItem.map { CMTimeGetSeconds($0.duration) }
                if let itemDuration, itemDuration.isFinite, itemDuration > 0 {
                    durationSec = itemDuration
                } else if let preview = activePreviewSourceDurationSec, preview > 0 {
                    durationSec = preview
                } else {
                    durationSec = nil
                }
            }
        }
        guard currentSec.isFinite, currentSec >= 0 else { return }
        lastResumePersistAt = now
        PlaybackResumeStore.save(seconds: currentSec, duration: durationSec, for: source)
    }

    func commandHandleEscapeKey() {
        guard activeMediaKind != .empty else { return }
        switch activeMediaKind {
        case .video:
            if isVideoPlaying {
                commandTogglePlayPause()
            } else {
                showEmptySurface()
            }
        case .image:
            if isImageSlideshowActive {
                exitImageSlideshow()
                return
            }
            showEmptySurface()
        case .empty:
            break
        }
    }

    func commandTogglePlayPause() {
        guard activeMediaKind == .video else { return }
        togglePlayPause()
    }

    func commandSeek(bySeconds seconds: Double) {
        guard activeMediaKind == .video else { return }
        noteTransportChromeActivity()
        let local: Double
        if mpvBackendActive, let session = activeSession {
            local = session.currentTimeSec
        } else {
            local = CMTimeGetSeconds(player.currentTime())
        }
        guard local.isFinite else { return }
        let maxSec = max(seekSlider.maxValue, 0)
        let absoluteCurrent = activePreviewRefusesExtend
            ? activeSeekWindowStartSec + local
            : local
        let absoluteTarget = min(
            max(absoluteCurrent + seconds, 0),
            maxSec > 0 ? maxSec : .greatestFiniteMagnitude
        )
        if hlsStreamActive {
            // Step from where the previous key press is heading, not the not-yet-moved clock.
            let base = hlsQueuedSeekSec ?? hlsSeekInFlightSec ?? absoluteCurrent
            performHLSStreamSeek(to: max(0, base + seconds), precise: true)
            return
        }
        if activePreviewRefusesExtend {
            handleIncompleteAbsoluteSeek(to: absoluteTarget)
            return
        }
        performCooperativeSeek(to: CMTime(seconds: absoluteTarget, preferredTimescale: 600))
    }

    func commandSeekToStart() {
        guard activeMediaKind == .video else { return }
        noteTransportChromeActivity()
        if activePreviewRefusesExtend, activeSeekWindowStartSec > 0.5 {
            handleIncompleteAbsoluteSeek(to: 0)
            return
        }
        performCooperativeSeek(to: .zero)
    }

    func commandSeekToEnd() {
        guard activeMediaKind == .video else { return }
        noteTransportChromeActivity()
        let end = seekSlider.maxValue
        guard end > 0 else { return }
        if hlsStreamActive {
            performHLSStreamSeek(to: end, precise: false)
            return
        }
        if activePreviewRefusesExtend {
            handleIncompleteAbsoluteSeek(to: end)
            return
        }
        performCooperativeSeek(to: CMTime(seconds: end, preferredTimescale: 600))
    }

    func commandAdjustVolume(by delta: Float) {
        guard activeMediaKind == .video, audioOutputEnabled else { return }
        noteTransportChromeActivity()
        clearSwitchMuteIfNeeded()
        isUserVolumeMuted = false
        desiredPlaybackVolume = min(1, max(0, desiredPlaybackVolume + delta))
        volumeSlider.doubleValue = Double(desiredPlaybackVolume)
        applyEffectivePlaybackVolume()
        updateVolumeMuteButtonIcon()
    }

    func commandToggleMute() {
        guard activeMediaKind == .video else { return }
        volumeMuteButtonPressed()
    }

    func commandPlaybackQueuePrevious() {
        guard activeMediaKind == .video || activeMediaKind == .image else { return }
        guard !playbackHistory.isEmpty else { return }
        playPreviousInQueue()
    }

    func commandPlaybackQueueNext() {
        guard activeMediaKind == .video || activeMediaKind == .image else { return }
        playNextInQueue()
    }

    /// ← / → while viewing **ImageMedia**: previous / next sibling in the folder filmstrip order.
    /// Hold-to-scrub adapts quality: fast = cached/low, slow = sharper sooner.
    /// In **ImageSlideshow**, steps wrap and reset the auto-advance timer.
    func commandStepImageSibling(forward: Bool) {
        guard activeMediaKind == .image, playbackLibraryOverlay == .closed else { return }
        if isImageSlideshowActive {
            stepImageSlideshow(forward: forward)
            return
        }
        guard let current = currentMediaURL else { return }
        let urls = imageFolderSiblings.map(\.url)
        guard let next = FolderPlaybackNeighbors.adjacentURL(in: urls, around: current, forward: forward) else {
            return
        }
        stashDevelopWorkingForCurrentIfNeeded()
        scrubToImageSibling(next, from: current, forward: forward)
    }

    private enum ImageSiblingScrubPace {
        case slow   // single / deliberate steps → full quality ASAP
        case medium // paced taps → quick then fit
        case fast   // spam / key-repeat → soft preview only until parked

        var settleDelay: TimeInterval {
            switch self {
            case .slow: return 0
            case .medium: return 0.14
            case .fast: return 0.28
            }
        }

        var upgradeDelay: TimeInterval {
            switch self {
            case .slow: return 0
            case .medium: return 0.10
            case .fast: return 0.32
            }
        }

        var filmstripScrollMotion: ImageFolderCarouselView.ScrollMotion {
            switch self {
            case .slow, .medium: return .deliberate
            case .fast: return .none
            }
        }

        /// Soft recenter after medium/fast parks; slow already eased on the step.
        var settleFilmstrip: Bool {
            self != .slow
        }

        /// Decode tier used once the scrub settles.
        var settleDecode: ImageSiblingSettleDecode {
            switch self {
            case .slow: return .fit
            case .medium: return .quickThenFit
            case .fast: return .scrubThenFit
            }
        }
    }

    private enum ImageSiblingSettleDecode {
        case fit
        case quickThenFit
        case scrubThenFit
    }

    /// Ultra-light sibling step: paint best available placeholder now; decode after pace-based settle.
    private func scrubToImageSibling(_ next: URL, from previous: URL, forward: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let interval = imageSiblingScrubLastStepAt > 0 ? (now - imageSiblingScrubLastStepAt) : 1
        imageSiblingScrubLastStepAt = now

        let startingBurst = imageSiblingScrubSettleWork == nil && !imageSiblingScrubBurstActive
        if startingBurst {
            imageSiblingScrubStepCount = 0
            if !suppressPlaybackHistoryAppend {
                playbackHistory.append(previous)
            }
        }
        imageSiblingScrubStepCount += 1

        // Any rapid re-step latches burst mode so settle/decode can’t sneak in between taps.
        if interval < 0.28 || imageSiblingScrubStepCount >= 2 {
            imageSiblingScrubBurstActive = true
        }

        let pace: ImageSiblingScrubPace
        if imageSiblingScrubBurstActive || interval < 0.12 || imageSiblingScrubStepCount >= 2 {
            pace = .fast
        } else if interval < 0.28 {
            pace = .medium
        } else {
            pace = .slow
        }

        currentMediaURL = next
        lastLoadRequestURL = next.path
        lastLoadRequestAt = now
        imageLoadGeneration += 1
        imageSiblingScrubUpgradeWork?.cancel()
        imageSiblingScrubUpgradeWork = nil
        imageSelectionSession.setSourceToken(next.path)
        applyDevelopDocument(for: next)

        imageFolderCarousel.selectSibling(next, scrollMotion: pace.filmstripScrollMotion)
        paintSiblingScrubPlaceholder(for: next, pace: pace)
        restoreDevelopGeometryFromBaseline()
        applyOpenImageAdjustPresentation()
        refreshFilmstripDevelopMarks()

        // Only touch chrome on slow — burst keeps previous title/meta until settle.
        if pace == .slow {
            refreshImageStudioMetaBar()
            syncPlayingWindowTitle()
        }

        // Preload only the next 1–2 ahead during spam — avoid flooding ImageIO.
        if pace == .fast {
            if imageSiblingScrubStepCount % 2 == 1 {
                preloadSiblingScrubPreviews(around: next, forwardBias: forward, radius: 2, aheadOnly: true)
            }
        } else {
            preloadSiblingScrubPreviews(around: next, forwardBias: forward, radius: 2, aheadOnly: false)
        }

        imageSiblingScrubSettleWork?.cancel()
        let settleURL = next
        let settlePace = pace
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.imageSiblingScrubSettleWork = nil
            self.imageSiblingScrubStepCount = 0
            self.imageSiblingScrubBurstActive = false
            guard self.currentMediaURL?.standardizedFileURL == settleURL.standardizedFileURL else { return }
            self.settleImageSiblingScrub(at: settleURL, pace: settlePace)
        }
        imageSiblingScrubSettleWork = work
        if pace == .slow {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + pace.settleDelay, execute: work)
        }
    }

    private func paintSiblingScrubPlaceholder(for url: URL, pace: ImageSiblingScrubPace) {
        // First fast step still clears crop/zoom; later spam steps only swap pixels.
        let lightweight = pace == .fast && imageSiblingScrubStepCount > 1
        let key = url.path
        if let cached = imageSiblingPreviewCache[key] {
            lastImageSize = cached.pixelSize
            imageSurfaceView.setScrubPlaceholder(
                cached.image,
                naturalSize: cached.pixelSize,
                faded: pace == .slow,
                notifyChrome: pace == .slow,
                lightweight: lightweight
            )
            return
        }

        // Filmstrip thumb + cached aspect only. Never ImageIO on the fast path.
        let natural = siblingPixelSize(for: url, allowImageIO: false) ?? lastImageSize
        if let natural, let thumb = imageFolderCarousel.thumbnailImage(for: url) {
            lastImageSize = natural
            imageSurfaceView.setScrubPlaceholder(
                thumb,
                naturalSize: natural,
                faded: pace == .slow,
                notifyChrome: pace == .slow,
                lightweight: lightweight
            )
            return
        }
    }

    private func siblingPixelSize(for url: URL, allowImageIO: Bool) -> CGSize? {
        let key = url.path
        if let cached = imageSiblingPixelSizeCache[key] { return cached }
        if let fromPreview = imageSiblingPreviewCache[key]?.pixelSize {
            imageSiblingPixelSizeCache[key] = fromPreview
            return fromPreview
        }
        guard allowImageIO, let read = ImageDisplayLoader.pixelSize(at: url) else { return nil }
        imageSiblingPixelSizeCache[key] = read
        return read
    }

    private func settleImageSiblingScrub(at url: URL, pace: ImageSiblingScrubPace) {
        RecentlyViewedStore.shared.record(url: url, kind: .image)
        imageSelectionSession.setSourceToken(url.path)
        refreshImageStudioMetaBar()
        syncPlayingWindowTitle()

        if pace.settleFilmstrip {
            imageFolderCarousel.settleScrollToSelection()
        }

        imageLoadGeneration += 1
        let generation = imageLoadGeneration

        switch pace.settleDecode {
        case .fit:
            refreshImageInfoSidebar()
            decodeSiblingImage(url, generation: generation, tier: .fit, thenUpgrade: false, upgradeDelay: 0)
            preloadSiblingScrubPreviews(around: url, forwardBias: nil, radius: 2, aheadOnly: false)
        case .quickThenFit:
            refreshImageInfoSidebar()
            decodeSiblingImage(
                url,
                generation: generation,
                tier: .quick,
                thenUpgrade: true,
                upgradeDelay: pace.upgradeDelay
            )
        case .scrubThenFit:
            decodeSiblingImage(
                url,
                generation: generation,
                tier: .scrub,
                thenUpgrade: true,
                upgradeDelay: pace.upgradeDelay,
                refreshInfoAfterPaint: true
            )
        }
    }

    private enum ImageSiblingDecodeTier {
        case scrub
        case quick
        case fit
    }

    private func decodeSiblingImage(
        _ url: URL,
        generation: Int,
        tier: ImageSiblingDecodeTier,
        thenUpgrade: Bool,
        upgradeDelay: TimeInterval,
        refreshInfoAfterPaint: Bool = false
    ) {
        // Scrub/quick share a serial queue with preload so spam can’t stampede ImageIO.
        let queue: DispatchQueue = tier == .fit
            ? DispatchQueue.global(qos: .userInitiated)
            : imageSiblingPreloadQueue
        queue.async { [weak self] in
            let loaded: (image: NSImage, pixelSize: CGSize)?
            switch tier {
            case .scrub:
                loaded = ImageDisplayLoader.loadScrubPreview(at: url)
            case .quick:
                loaded = ImageDisplayLoader.loadQuickPreview(at: url)
            case .fit:
                loaded = ImageDisplayLoader.loadDisplayImage(at: url)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                guard generation == self.imageLoadGeneration else { return }
                guard self.currentMediaURL?.standardizedFileURL == url.standardizedFileURL else { return }
                guard let loaded else { return }
                self.cacheSiblingScrubPreview(loaded, for: url)
                self.applyDecodedImage(loaded, for: url, replacingPixelsOnly: true)
                if refreshInfoAfterPaint {
                    self.refreshImageInfoSidebar()
                }
                self.preloadSiblingScrubPreviews(around: url, forwardBias: nil, radius: 2, aheadOnly: false)

                guard thenUpgrade else { return }
                self.imageSiblingScrubUpgradeWork?.cancel()
                let upgrade = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    guard generation == self.imageLoadGeneration else { return }
                    guard self.currentMediaURL?.standardizedFileURL == url.standardizedFileURL else { return }
                    self.decodeSiblingImage(
                        url,
                        generation: generation,
                        tier: .fit,
                        thenUpgrade: false,
                        upgradeDelay: 0
                    )
                }
                self.imageSiblingScrubUpgradeWork = upgrade
                DispatchQueue.main.asyncAfter(deadline: .now() + upgradeDelay, execute: upgrade)
            }
        }
    }

    private func cacheSiblingScrubPreview(
        _ loaded: (image: NSImage, pixelSize: CGSize),
        for url: URL
    ) {
        imageSiblingPreviewCache[url.path] = loaded
        imageSiblingPixelSizeCache[url.path] = loaded.pixelSize
        // Soft bound so long folders don’t retain every full decode.
        if imageSiblingPreviewCache.count > 80 {
            let excess = imageSiblingPreviewCache.keys.prefix(imageSiblingPreviewCache.count - 48)
            for key in excess {
                imageSiblingPreviewCache.removeValue(forKey: key)
                imageSiblingPixelSizeCache.removeValue(forKey: key)
            }
        }
    }

    /// Warm neighbors so the next ←/→ can paint an aspect-correct frame immediately.
    private func preloadSiblingScrubPreviews(
        around url: URL,
        forwardBias: Bool?,
        radius: Int,
        aheadOnly: Bool
    ) {
        let urls = imageFolderSiblings.map(\.url)
        guard let index = urls.firstIndex(where: { $0.standardizedFileURL == url.standardizedFileURL }) else {
            return
        }
        var targets: [URL] = []
        let primaryForward = forwardBias ?? true
        for offset in 1...max(radius, 1) {
            let primaryIndex = primaryForward ? index + offset : index - offset
            if urls.indices.contains(primaryIndex) {
                targets.append(urls[primaryIndex])
            }
            if !aheadOnly {
                let secondaryIndex = primaryForward ? index - offset : index + offset
                if urls.indices.contains(secondaryIndex) {
                    targets.append(urls[secondaryIndex])
                }
            }
        }
        for target in targets {
            let key = target.path
            if imageSiblingPreviewCache[key] != nil { continue }
            if imageSiblingPreloadInFlight.contains(key) { continue }
            imageSiblingPreloadInFlight.insert(key)
            imageSiblingPreloadQueue.async { [weak self] in
                let loaded = ImageDisplayLoader.loadScrubPreview(at: target)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.imageSiblingPreloadInFlight.remove(key)
                    guard let loaded else { return }
                    if self.imageSiblingPreviewCache[key] == nil {
                        self.cacheSiblingScrubPreview(loaded, for: target)
                    }
                }
            }
        }
    }

    func commandStepPlaybackSpeed(by delta: Int) {
        guard activeMediaKind == .video else { return }
        stepPlaybackSpeed(by: delta)
    }

    func commandResetPlaybackSpeed() {
        guard activeMediaKind == .video else { return }
        applyPlaybackSpeed(1.0)
    }

    func commandToggleLoopPlayback() {
        guard activeMediaKind == .video else { return }
        let store = SettingsStore.shared
        store.loopPlaybackEnabled.toggle()
        loopPlaybackCheckbox.state = store.loopPlaybackEnabled ? .on : .off
    }

    func commandToggleVideoFitMode() {
        guard activeMediaKind == .video else { return }
        let store = SettingsStore.shared
        let next: VideoFitMode = store.videoFitMode == .fill ? .fit : .fill
        store.videoFitMode = next
        videoFitModeControl.selectedSegment = next == .fill ? 1 : 0
        applyVideoFitMode(next)
    }

    func commandCycleWindowAspectPreset() {
        guard activeMediaKind == .video else { return }
        let presets = WindowAspectPreset.selectablePresets
        let current = SettingsStore.shared.windowAspectPreset
        let nextIndex = (presets.firstIndex(of: current).map { $0 + 1 } ?? 0) % presets.count
        SettingsStore.shared.windowAspectPreset = presets[nextIndex]
        windowAspectControl.selectedSegment = nextIndex
        updateLockAspectControlAvailability()
        applyWindowAspectFromSettings()
    }

    func commandToggleLockAspect() {
        guard activeMediaKind == .video else { return }
        let store = SettingsStore.shared
        store.lockAspectRatioEnabled.toggle()
        lockAspectCheckbox.state = store.lockAspectRatioEnabled ? .on : .off
        applyWindowAspectFromSettings()
    }

    func commandTogglePlaybackSource() {
        guard activeMediaKind == .video else { return }
        guard playbackSourcePopUp.isEnabled, playbackSourcePopUp.numberOfItems > 1 else { return }
        let next = playbackSourcePopUp.indexOfSelectedItem == 0 ? 1 : 0
        playbackSourcePopUp.selectItem(at: next)
        playbackSourceChanged()
    }

    func commandStepAudioTrack(forward: Bool) {
        guard activeMediaKind == .video else { return }
        let count = audioSettings.trackPopUp.numberOfItems
        guard count > 2 else { return }
        var index = audioSettings.trackPopUp.indexOfSelectedItem
        if index < 0 { index = 1 }
        if forward {
            index = min(index + 1, count - 1)
        } else {
            index = max(index - 1, 1)
        }
        audioSettings.trackPopUp.selectItem(at: index)
        audioTrackPopUpChanged(audioSettings.trackPopUp)
    }

    func commandCycleEQPreset() {
        guard activeMediaKind == .video, mpvBackendActive, mpvPlaybackStarted else { return }
        let presets = PlaybackEQPreset.allCases
        let current = SettingsStore.shared.playbackEQPreset
        guard let idx = presets.firstIndex(of: current) else { return }
        let next = presets[(idx + 1) % presets.count]
        SettingsStore.shared.playbackEQPreset = next
        if next != .manual {
            SettingsStore.shared.playbackEQBands = next.bandGains
            audioSettings.loadBandsFromStore()
        }
        if let item = audioSettings.eqPresetPopUp.itemArray.first(where: {
            ($0.representedObject as? String) == next.rawValue
        }) {
            audioSettings.eqPresetPopUp.select(item)
        }
        applyPlaybackEQToActiveMpv()
    }

    func commandImageZoomIn() {
        guard activeMediaKind == .image else { return }
        imageZoomIn()
    }

    func commandImageZoomOut() {
        guard activeMediaKind == .image else { return }
        imageZoomOut()
    }

    func commandImageResetZoom() {
        guard activeMediaKind == .image else { return }
        imageFit()
    }

    func commandLibraryBrowseBack() {
        guard playbackLibraryOverlay == .sidebarAndBrowse else { return }
        mediaLibraryController.goBack()
    }

    func commandLibraryBrowseForward() {
        guard playbackLibraryOverlay == .sidebarAndBrowse else { return }
        mediaLibraryController.goForward()
    }

    func toggleQueuePopoverFromShortcut() {
        guard activeMediaKind == .video || activeMediaKind == .image else { return }
        toggleQueuePopover()
    }

    @discardableResult
    func handleKeyboardEvent(_ event: NSEvent) -> Bool {
        // Ignore .numericPad / .function — arrow keys always carry them on macOS.
        let flags = PlaybackTransportShortcuts.chordModifiers(from: event)

        if event.keyCode == 53 {
            if keyboardFocusBlocksTransportShortcuts { return false }
            commandHandleEscapeKey()
            return activeMediaKind != .empty
        }

        if flags.contains(.command), event.charactersIgnoringModifiers == "." {
            commandStopAndClose()
            return true
        }

        if keyboardFocusBlocksTransportShortcuts, !flags.contains(.command) {
            return false
        }

        if flags == .command, event.charactersIgnoringModifiers == "l" {
            commandToggleLibraryPanel()
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers == "i" {
            commandToggleSettingsInspector()
            return true
        }
        if flags == .command, let ch = event.charactersIgnoringModifiers, ch.count == 1, let tab = Int(String(ch)), (1...3).contains(tab) {
            commandSelectSettingsTab(tab - 1)
            return true
        }

        if flags == [.command, .option] {
            switch event.keyCode {
            case 123:
                if playbackLibraryOverlay == .sidebarAndBrowse {
                    commandLibraryBrowseBack()
                    return true
                }
                if activeMediaKind == .video {
                    commandStepAudioTrack(forward: false)
                    return true
                }
            case 124:
                if playbackLibraryOverlay == .sidebarAndBrowse {
                    commandLibraryBrowseForward()
                    return true
                }
                if activeMediaKind == .video {
                    commandStepAudioTrack(forward: true)
                    return true
                }
            default:
                break
            }
        }

        if flags == [.command, .option], event.charactersIgnoringModifiers == "e" {
            commandCycleEQPreset()
            return true
        }

        if flags == [.command, .shift], event.charactersIgnoringModifiers == "l" {
            commandToggleLoopPlayback()
            return true
        }
        if flags == [.command, .shift], event.charactersIgnoringModifiers == "u" {
            guard activeMediaKind == .video || activeMediaKind == .image else { return false }
            toggleQueuePopover()
            return true
        }
        if flags == [.command, .shift], event.charactersIgnoringModifiers == "k" {
            commandToggleLockAspect()
            return true
        }
        if flags == [.command, .shift], event.charactersIgnoringModifiers == "s" {
            commandTogglePlaybackSource()
            return true
        }

        if flags == [.command, .option], event.charactersIgnoringModifiers == "s" {
            guard canToggleImageSlideshow else { return false }
            toggleImageSlideshow()
            return true
        }

        if flags == [.control, .command], event.charactersIgnoringModifiers == "a" {
            commandCycleWindowAspectPreset()
            return true
        }

        if flags == .command {
            switch event.charactersIgnoringModifiers {
            case "=", "+":
                if activeMediaKind == .image {
                    commandImageZoomIn()
                    return true
                }
                if activeMediaKind == .video {
                    commandStepPlaybackSpeed(by: 1)
                    return true
                }
            case "-":
                if activeMediaKind == .image {
                    commandImageZoomOut()
                    return true
                }
                if activeMediaKind == .video {
                    commandStepPlaybackSpeed(by: -1)
                    return true
                }
            case "0":
                if activeMediaKind == .image {
                    commandImageResetZoom()
                    return true
                }
                if activeMediaKind == .video {
                    commandResetPlaybackSpeed()
                    return true
                }
            default:
                break
            }
        }

        if flags == .option, event.charactersIgnoringModifiers == "m" {
            commandToggleMute()
            return true
        }

        if flags.isEmpty {
            switch event.keyCode {
            case 49:
                if activeMediaKind == .image, isImageSlideshowActive {
                    toggleImageSlideshowPlayback()
                    return true
                }
                if activeMediaKind == .video {
                    commandTogglePlayPause()
                    return true
                }
            case 123:
                if activeMediaKind == .video {
                    commandSeek(bySeconds: -Self.standardSeekSeconds)
                    return true
                }
                if activeMediaKind == .image {
                    commandStepImageSibling(forward: false)
                    return true
                }
            case 124:
                if activeMediaKind == .video {
                    commandSeek(bySeconds: Self.standardSeekSeconds)
                    return true
                }
                if activeMediaKind == .image {
                    commandStepImageSibling(forward: true)
                    return true
                }
            case 126:
                if activeMediaKind == .video {
                    commandAdjustVolume(by: Self.volumeStep)
                    return true
                }
            case 125:
                if activeMediaKind == .video {
                    commandAdjustVolume(by: -Self.volumeStep)
                    return true
                }
            case 115:
                if activeMediaKind == .video {
                    commandSeekToStart()
                    return true
                }
            case 119:
                if activeMediaKind == .video {
                    commandSeekToEnd()
                    return true
                }
            case 3:
                if activeMediaKind == .image {
                    toggleImageImmersivePresentation()
                    return true
                }
                if activeMediaKind == .video {
                    commandToggleVideoFitMode()
                    return true
                }
            default:
                break
            }
        }

        if flags == .option {
            switch event.keyCode {
            case 123:
                if activeMediaKind == .video {
                    commandSeek(bySeconds: -Self.fineSeekSeconds)
                    return true
                }
            case 124:
                if activeMediaKind == .video {
                    commandSeek(bySeconds: Self.fineSeekSeconds)
                    return true
                }
            default:
                break
            }
        }

        return false
    }

    var keyboardFocusBlocksTransportShortcuts: Bool {
        PlaybackTransportShortcuts.blocksTransportShortcuts(firstResponder: view.window?.firstResponder)
    }

    var isVideoPlaying: Bool {
        guard activeMediaKind == .video else { return false }
        if mpvBackendActive {
            return activeSession?.isPlaying == true
        }
        return player.rate > 0
    }
}

final class ImageSurfaceView: NSView {
    var onDoubleClick: (() -> Void)?
    /// Fired whenever zoom changes (buttons, scroll, pinch).
    var onZoomScaleChanged: (() -> Void)?
    /// Fired when applied crop changes (apply / clear).
    var onCropChanged: (() -> Void)?
    /// Selection brush stroke in source pixel space (when brush enabled).
    var onSelectionBrushStroke: ((CGPoint) -> Void)?
    var onSelectionBrushStrokeEnded: (() -> Void)?
    /// Click Select: point in source pixels, negative flag, additive flag.
    var onSelectionClick: ((CGPoint, Bool, Bool) -> Void)?
    /// Click Select box in source pixels.
    var onSelectionBox: ((CGRect, Bool) -> Void)?
    /// Develop tool sample (WB eyedropper / vignette center) in source pixels.
    var onDevelopSample: ((CGPoint) -> Void)?
    var developSampleEnabled = false

    private let imageView = NSImageView()
    private let cropOverlay = ImageCropOverlayView()
    private var baseImage: NSImage?
    private var baseCIImage: CIImage?
    private var previewCIImage: CIImage?
    private var cachedSourceToken: ObjectIdentifier?
    private(set) var naturalPixelSize: CGSize = .zero
    private(set) var zoomScale: CGFloat = 1.0
    private(set) var rotationQuarterTurns: Int = 0
    private(set) var flipHorizontal = false
    private(set) var flipVertical = false
    /// Normalized crop in post-rotation + straighten space (bottom-leading). `nil` = full frame.
    private(set) var appliedCropNormalized: CGRect?
    /// Fine straighten angle after quarter-turns (radians). Applied with crop.
    private(set) var appliedStraightenRadians: CGFloat = 0
    private var draftStraightenRadians: CGFloat = 0
    private(set) var isCropMode = false
    private var cropAspect: ImageCropAspect = .free
    /// Orientation at crop-mode entry — restored on Cancel so mid-session rotate/flip are abandoned.
    private var cropSessionRotationQuarterTurns = 0
    private var cropSessionFlipHorizontal = false
    private var cropSessionFlipVertical = false
    private var adjustParameters = ImageAdjustParameters.identity
    private var selectionMask: SelectionMask?
    private var selectionDisplayMode: SelectionDisplayMode = .none
    private var selectionRefine = SelectionRefineParameters.identity
    private var marchingAntsPhase: CGFloat = 0
    private var marchingAntsTimer: Timer?
    private let antsWhiteLayer = CAShapeLayer()
    private let antsBlackLayer = CAShapeLayer()
    /// Vision-normalized contour (0…1) in the current display matte space.
    private var antsNormalizedPath: CGPath?
    private var selectionBrushEnabled = false
    private var selectionClickEnabled = false
    private var selectionBrushRadius: CGFloat = 24
    private var isBrushing = false
    private var lastBrushPixelPoint: CGPoint?
    private var brushCursorViewPoint: CGPoint?
    private var brushTrackingArea: NSTrackingArea?
    private let brushRingLayer = CAShapeLayer()
    private var clickDragStartView: CGPoint?
    private var clickDragStartPixel: CGPoint?
    private var clickDragCurrentView: CGPoint?
    private let clickBoxLayer = CAShapeLayer()
    /// Offset from centered fit frame while zoomed in (points).
    private var panOffset: CGPoint = .zero
    private var isPanning = false
    private var panGestureStartMouse: CGPoint = .zero
    private var panGestureStartOffset: CGPoint = .zero
    private static let minZoom: CGFloat = 0.2
    private static let maxZoom: CGFloat = 24.0
    private static let boxDragThresholdPoints: CGFloat = 8
    /// Metal-backed when available — better quality/perf for interactive preview.
    private let ciContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false
            ])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()
    private var fullRenderGeneration = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.clear.cgColor
        if #available(macOS 10.14, *) {
            imageView.layer?.contentsGravity = .resizeAspect
        }
        addSubview(imageView)

        brushRingLayer.fillColor = NSColor.clear.cgColor
        brushRingLayer.strokeColor = LaughTheme.interactiveAccent.withAlphaComponent(0.9).cgColor
        brushRingLayer.lineWidth = 1.25
        brushRingLayer.isHidden = true
        brushRingLayer.zPosition = 50
        layer?.addSublayer(brushRingLayer)

        clickBoxLayer.fillColor = LaughTheme.interactiveAccent.withAlphaComponent(0.12).cgColor
        clickBoxLayer.strokeColor = LaughTheme.interactiveAccent.withAlphaComponent(0.95).cgColor
        clickBoxLayer.lineWidth = 1.0
        clickBoxLayer.lineDashPattern = [4, 3]
        clickBoxLayer.isHidden = true
        clickBoxLayer.zPosition = 51
        layer?.addSublayer(clickBoxLayer)

        configureAntsOverlayLayer(antsWhiteLayer, color: .white, dashPhase: 0)
        configureAntsOverlayLayer(antsBlackLayer, color: .black, dashPhase: 5)
        layer?.addSublayer(antsWhiteLayer)
        layer?.addSublayer(antsBlackLayer)

        cropOverlay.translatesAutoresizingMaskIntoConstraints = false
        cropOverlay.isHidden = true
        cropOverlay.onDraftChanged = { [weak self] _ in
            self?.needsDisplay = true
        }
        cropOverlay.onStraightenChanged = { [weak self] radians in
            guard let self, self.isCropMode else { return }
            self.draftStraightenRadians = radians
            self.refreshDisplayedImage(quality: .preview)
            self.needsLayout = true
        }
        cropOverlay.onStraightenDragEnded = { [weak self] in
            guard let self, self.isCropMode else { return }
            self.refreshDisplayedImage(quality: .full)
            self.needsLayout = true
        }
        cropOverlay.onApplyRequested = { [weak self] in
            self?.applyCropDraft()
        }
        addSubview(cropOverlay)
        NSLayoutConstraint.activate([
            cropOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            cropOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            cropOverlay.topAnchor.constraint(equalTo: topAnchor),
            cropOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    /// Keep pan / crop drags from becoming a window move under full-size content chrome.
    override var mouseDownCanMoveWindow: Bool { false }

    var image: NSImage? {
        imageView.image
    }

    var isApproximatelyFitZoom: Bool {
        abs(zoomScale - 1.0) < 0.02
    }

    var hasNonIdentityCrop: Bool {
        !ImageCropGeometry.isIdentity(appliedCropNormalized)
            || !ImageCropGeometry.isIdentityStraighten(appliedStraightenRadians)
            || flipHorizontal
            || flipVertical
    }

    var draftCropNormalized: CGRect {
        cropOverlay.draftNormalized
    }

    /// Oriented full-frame pixel size (before applied crop), including live straighten in crop mode.
    private var orientedPixelSize: CGSize {
        let base: CGSize
        if rotationQuarterTurns % 2 != 0 {
            base = CGSize(width: naturalPixelSize.height, height: naturalPixelSize.width)
        } else {
            base = naturalPixelSize
        }
        let straighten = isCropMode ? draftStraightenRadians : appliedStraightenRadians
        guard !ImageCropGeometry.isIdentityStraighten(straighten) else { return base }
        // Bounding box of a rect rotated about center.
        let cosA = abs(cos(straighten))
        let sinA = abs(sin(straighten))
        return CGSize(
            width: base.width * cosA + base.height * sinA,
            height: base.width * sinA + base.height * cosA
        )
    }

    private var displayPixelSize: CGSize {
        let oriented = orientedPixelSize
        guard !isCropMode, let crop = appliedCropNormalized, !ImageCropGeometry.isIdentity(crop) else {
            return oriented
        }
        let pixel = ImageCropGeometry.pixelRect(normalized: crop, imageSize: oriented)
        return CGSize(width: max(pixel.width, 1), height: max(pixel.height, 1))
    }

    func setImage(_ image: NSImage, naturalSize: CGSize) {
        adoptDisplayPixels(image, naturalSize: naturalSize)
        rotationQuarterTurns = 0
        flipHorizontal = false
        flipVertical = false
        appliedCropNormalized = nil
        appliedStraightenRadians = 0
        draftStraightenRadians = 0
        exitCropMode(apply: false)
        zoomScale = 1.0
        panOffset = .zero
        selectionMask = nil
        selectionDisplayMode = .none
        syncMarchingAntsAnimation()
        refreshDisplayedImage(quality: .full)
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        onZoomScaleChanged?()
        onCropChanged?()
    }

    /// Swap decoded pixels after a quick preview without resetting zoom / crop / selection.
    func replaceBaseImage(_ image: NSImage, naturalSize: CGSize) {
        adoptDisplayPixels(image, naturalSize: naturalSize)
        refreshDisplayedImage(quality: .full)
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        onZoomScaleChanged?()
    }

    /// `NSImageView` identity path cannot draw ImageIO YCbCr / 24-bit RGB without stripe artefacts.
    private func adoptDisplayPixels(_ image: NSImage, naturalSize: CGSize) {
        let display = ImageStudioCISource.displayNSImage(from: image)
        baseImage = display
        naturalPixelSize = naturalSize
        rebuildSourceCIImages(from: display)
    }

    /// Hold-to-scrub placeholder: paint without CI rebuild. Optional short fade for slow steps.
    /// `lightweight: true` only swaps pixels (fast arrow spam) — no edit-state / layout thrash.
    func setScrubPlaceholder(
        _ image: NSImage,
        naturalSize: CGSize,
        faded: Bool = false,
        notifyChrome: Bool = true,
        lightweight: Bool = false
    ) {
        if lightweight {
            let aspectChanged =
                abs(naturalPixelSize.width - naturalSize.width) > 0.5
                || abs(naturalPixelSize.height - naturalSize.height) > 0.5
            baseImage = image
            naturalPixelSize = naturalSize
            baseCIImage = nil
            previewCIImage = nil
            cachedSourceToken = nil
            if imageView.layer != nil {
                imageView.layer?.removeAnimation(forKey: "scrubFade")
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageView.image = image
            CATransaction.commit()
            if aspectChanged {
                needsLayout = true
            }
            return
        }

        baseImage = image
        naturalPixelSize = naturalSize
        baseCIImage = nil
        previewCIImage = nil
        cachedSourceToken = nil
        rotationQuarterTurns = 0
        flipHorizontal = false
        flipVertical = false
        appliedCropNormalized = nil
        appliedStraightenRadians = 0
        draftStraightenRadians = 0
        if isCropMode { exitCropMode(apply: false) }
        zoomScale = 1.0
        panOffset = .zero
        selectionMask = nil
        selectionDisplayMode = .none
        syncMarchingAntsAnimation()
        if faded, imageView.layer != nil {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.05
            transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
            imageView.layer?.add(transition, forKey: "scrubFade")
        } else if imageView.layer != nil {
            imageView.layer?.removeAnimation(forKey: "scrubFade")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageView.image = image
        CATransaction.commit()
        needsLayout = true
        if notifyChrome {
            onZoomScaleChanged?()
            onCropChanged?()
        }
    }

    func clearImage() {
        baseImage = nil
        baseCIImage = nil
        previewCIImage = nil
        cachedSourceToken = nil
        imageView.image = nil
        naturalPixelSize = .zero
        zoomScale = 1.0
        panOffset = .zero
        isPanning = false
        rotationQuarterTurns = 0
        flipHorizontal = false
        flipVertical = false
        appliedCropNormalized = nil
        appliedStraightenRadians = 0
        draftStraightenRadians = 0
        exitCropMode(apply: false)
        adjustParameters = .identity
        selectionMask = nil
        selectionDisplayMode = .none
        syncMarchingAntsAnimation()
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        onZoomScaleChanged?()
        onCropChanged?()
    }

    func resetZoom() {
        panOffset = .zero
        applyZoomScale(1.0)
    }

    func setZoomScale(_ scale: CGFloat) {
        applyZoomScale(scale)
    }

    func setActualSizeZoom(backingScaleFactor: CGFloat) {
        applyZoomScale(actualSizeZoomScale(backingScaleFactor: backingScaleFactor))
    }

    func actualSizeZoomScale(backingScaleFactor: CGFloat) -> CGFloat {
        let fit = fitSize(in: bounds)
        guard fit.width > 0 else { return 1 }
        let targetWidth = displayPixelSize.width / max(backingScaleFactor, 1)
        return max(targetWidth / fit.width, Self.minZoom)
    }

    override func resetCursorRects() {
        if selectionBrushEnabled, selectionMask != nil {
            addCursorRect(bounds, cursor: .crosshair)
            return
        }
        if selectionClickEnabled {
            addCursorRect(bounds, cursor: .crosshair)
            return
        }
        if canPanImage {
            addCursorRect(bounds, cursor: isPanning ? .closedHand : .openHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let brushTrackingArea {
            removeTrackingArea(brushTrackingArea)
            self.brushTrackingArea = nil
        }
        guard selectionBrushEnabled || selectionClickEnabled else { return }
        let options: NSTrackingArea.Options = [
            .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect
        ]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        brushTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        if selectionBrushEnabled, selectionMask != nil {
            let viewPoint = convert(event.locationInWindow, from: nil)
            brushCursorViewPoint = viewPoint
            updateBrushRing()
            return
        }
        super.mouseMoved(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        if selectionBrushEnabled {
            brushRingLayer.isHidden = false
            updateBrushRing()
        }
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        brushCursorViewPoint = nil
        brushRingLayer.isHidden = true
        super.mouseExited(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard baseImage != nil, !isCropMode else {
            super.scrollWheel(with: event)
            return
        }
        // Trackpad / mouse wheel over the photo zooms fit size.
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 12
        guard abs(dy) > 0.05 else { return }
        // Scroll up / pinch-out feel → zoom in.
        let factor = exp(dy * 0.012)
        applyZoomScale(zoomScale * factor)
    }

    override func magnify(with event: NSEvent) {
        guard baseImage != nil, !isCropMode else {
            super.magnify(with: event)
            return
        }
        applyZoomScale(zoomScale * (1 + event.magnification))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if isCropMode { return }
        if event.clickCount == 2 {
            isPanning = false
            isBrushing = false
            clearClickDrag()
            onDoubleClick?()
            return
        }
        if developSampleEnabled, !selectionBrushEnabled, !selectionClickEnabled {
            let viewPoint = convert(event.locationInWindow, from: nil)
            if let pixel = selectionPixelPoint(fromViewPoint: viewPoint) {
                onDevelopSample?(pixel)
                return
            }
        }
        if selectionBrushEnabled, selectionMask != nil {
            let viewPoint = convert(event.locationInWindow, from: nil)
            brushCursorViewPoint = viewPoint
            updateBrushRing()
            if let pixel = selectionPixelPoint(fromViewPoint: viewPoint) {
                isBrushing = true
                lastBrushPixelPoint = pixel
                onSelectionBrushStroke?(pixel)
                return
            }
        }
        if selectionClickEnabled {
            let viewPoint = convert(event.locationInWindow, from: nil)
            if let pixel = selectionPixelPoint(fromViewPoint: viewPoint) {
                clickDragStartView = viewPoint
                clickDragStartPixel = pixel
                clickDragCurrentView = viewPoint
                updateClickBoxOverlay()
                return
            }
        }
        if canPanImage {
            isPanning = true
            panGestureStartMouse = event.locationInWindow
            panGestureStartOffset = panOffset
            NSCursor.closedHand.set()
            window?.invalidateCursorRects(for: self)
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if developSampleEnabled, !selectionBrushEnabled, !selectionClickEnabled {
            let viewPoint = convert(event.locationInWindow, from: nil)
            if let pixel = selectionPixelPoint(fromViewPoint: viewPoint) {
                onDevelopSample?(pixel)
                return
            }
        }
        if isBrushing {
            let viewPoint = convert(event.locationInWindow, from: nil)
            brushCursorViewPoint = viewPoint
            updateBrushRing()
            guard let pixel = selectionPixelPoint(fromViewPoint: viewPoint) else { return }
            if let last = lastBrushPixelPoint {
                let dx = pixel.x - last.x
                let dy = pixel.y - last.y
                let dist = hypot(dx, dy)
                let step = max(2, selectionBrushRadius * 0.35)
                if dist < step { return }
            }
            lastBrushPixelPoint = pixel
            onSelectionBrushStroke?(pixel)
            return
        }
        if clickDragStartView != nil {
            let viewPoint = convert(event.locationInWindow, from: nil)
            clickDragCurrentView = viewPoint
            updateClickBoxOverlay()
            return
        }
        guard isPanning else {
            super.mouseDragged(with: event)
            return
        }
        let loc = event.locationInWindow
        let proposed = CGPoint(
            x: panGestureStartOffset.x + (loc.x - panGestureStartMouse.x),
            y: panGestureStartOffset.y + (loc.y - panGestureStartMouse.y)
        )
        let clamped = clampPanOffset(proposed)
        guard abs(clamped.x - panOffset.x) > 0.05 || abs(clamped.y - panOffset.y) > 0.05 else { return }
        panOffset = clamped
        needsLayout = true
    }

    override func mouseUp(with event: NSEvent) {
        if isBrushing {
            isBrushing = false
            lastBrushPixelPoint = nil
            onSelectionBrushStrokeEnded?()
            return
        }
        if let startView = clickDragStartView, let startPixel = clickDragStartPixel {
            let viewPoint = convert(event.locationInWindow, from: nil)
            let dragDist = hypot(viewPoint.x - startView.x, viewPoint.y - startView.y)
            let flags = event.modifierFlags.intersection([.shift, .option])
            let additive = flags.contains(.shift)
            let negative = flags.contains(.option)
            if dragDist >= Self.boxDragThresholdPoints,
               let endPixel = selectionPixelPoint(fromViewPoint: viewPoint)
            {
                let box = CGRect(
                    x: min(startPixel.x, endPixel.x),
                    y: min(startPixel.y, endPixel.y),
                    width: abs(endPixel.x - startPixel.x),
                    height: abs(endPixel.y - startPixel.y)
                )
                if box.width > 2, box.height > 2 {
                    onSelectionBox?(box, additive)
                } else {
                    onSelectionClick?(startPixel, negative, additive)
                }
            } else {
                onSelectionClick?(startPixel, negative, additive)
            }
            clearClickDrag()
            return
        }
        if isPanning {
            isPanning = false
            window?.invalidateCursorRects(for: self)
            if canPanImage {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }
        super.mouseUp(with: event)
    }

    private func applyZoomScale(_ scale: CGFloat) {
        let clamped = min(max(scale, Self.minZoom), Self.maxZoom)
        let zoomChanged = abs(clamped - zoomScale) > 0.0005
        zoomScale = clamped
        if canPanImage {
            panOffset = clampPanOffset(panOffset)
        } else {
            panOffset = .zero
        }
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        if zoomChanged {
            onZoomScaleChanged?()
        }
    }

    func setAdjustParameters(_ parameters: ImageAdjustParameters, quality: ImageAdjustRenderQuality = .full) {
        let paramsChanged = parameters != adjustParameters
        adjustParameters = parameters
        guard paramsChanged || quality == .full else { return }
        refreshDisplayedImage(quality: quality)
    }

    func setSelectionPreview(
        mask: SelectionMask?,
        displayMode: SelectionDisplayMode,
        refine: SelectionRefineParameters = .identity,
        quality: ImageAdjustRenderQuality = .full
    ) {
        selectionMask = mask
        selectionDisplayMode = displayMode
        selectionRefine = refine
        rebuildAntsContour()
        syncMarchingAntsAnimation()
        refreshDisplayedImage(quality: quality)
    }

    private func syncMarchingAntsAnimation() {
        let shouldAnimate = selectionMask != nil && selectionDisplayMode == .marchingAnts
        if shouldAnimate {
            updateAntsOverlayGeometry()
            guard marchingAntsTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.marchingAntsPhase += 1.25
                // Opposite phase on black/white layers → classic ------ ants along the path.
                self.antsWhiteLayer.lineDashPhase = self.marchingAntsPhase
                self.antsBlackLayer.lineDashPhase = self.marchingAntsPhase + 5
            }
            RunLoop.main.add(timer, forMode: .common)
            marchingAntsTimer = timer
        } else {
            marchingAntsTimer?.invalidate()
            marchingAntsTimer = nil
            marchingAntsPhase = 0
            antsWhiteLayer.isHidden = true
            antsBlackLayer.isHidden = true
            antsWhiteLayer.path = nil
            antsBlackLayer.path = nil
        }
    }

    /// Extract exact silhouette path (display-space matte) for CAShapeLayer ants.
    private func rebuildAntsContour() {
        guard let selectionMask,
              selectionDisplayMode == .marchingAnts,
              let baseCIImage
        else {
            antsNormalizedPath = nil
            updateAntsOverlayGeometry()
            return
        }

        let crop = effectiveCropForDisplay()
        let straighten = effectiveStraightenForDisplay()
        var maskCI = selectionMask.ciImageMatching(extent: baseCIImage.extent)
        maskCI = selectionRefine.applying(to: maskCI, extent: baseCIImage.extent)
        maskCI = Self.rotatedCIImage(maskCI, quarterTurns: rotationQuarterTurns)
        maskCI = Self.flippedCIImage(maskCI, horizontal: flipHorizontal, vertical: flipVertical)
        maskCI = Self.straightenedCIImage(maskCI, radians: straighten)
        if let crop, !ImageCropGeometry.isIdentity(crop) {
            let size = CGSize(width: maskCI.extent.width, height: maskCI.extent.height)
            let pixel = ImageCropGeometry.pixelRect(normalized: crop, imageSize: size)
            let cropInExtent = pixel.offsetBy(dx: maskCI.extent.minX, dy: maskCI.extent.minY)
            maskCI = maskCI.cropped(to: cropInExtent)
            if maskCI.extent.origin != .zero {
                maskCI = maskCI.transformed(
                    by: CGAffineTransform(translationX: -maskCI.extent.minX, y: -maskCI.extent.minY)
                )
            }
        }
        let plateExtent = maskCI.extent.integral
        var plate = SelectionMatteNormalization.opaqueCoverage(
            matte: maskCI,
            extent: plateExtent,
            context: ciContext
        )
        plate = SelectionCompositor.hardBinaryMatte(mask: plate, extent: plateExtent)

        let longEdge = max(plateExtent.width, plateExtent.height)
        if longEdge > SelectionAntsContour.plateMaxEdge {
            let scale = SelectionAntsContour.plateMaxEdge / longEdge
            plate = plate.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let renderExtent = plate.extent.integral
        // Re-threshold after downscale so the boundary stays on the half-coverage line,
        // then fill pinholes that would otherwise read as spurious interior contours.
        plate = SelectionCompositor.hardBinaryMatte(mask: plate, extent: renderExtent)
        plate = SelectionAntsContour.cleanedHardMatte(plate, extent: renderExtent)
        guard let cg = ciContext.createCGImage(plate, from: renderExtent) else {
            antsNormalizedPath = nil
            updateAntsOverlayGeometry()
            return
        }
        antsNormalizedPath = SelectionAntsContour.normalizedPath(fromHardMatte: cg)
        updateAntsOverlayGeometry()
    }

    private func updateAntsOverlayGeometry() {
        guard let antsNormalizedPath,
              selectionMask != nil,
              selectionDisplayMode == .marchingAnts
        else {
            antsWhiteLayer.isHidden = true
            antsBlackLayer.isHidden = true
            antsWhiteLayer.path = nil
            antsBlackLayer.path = nil
            return
        }
        let frame = photoFrameInOverlay()
        guard let viewPath = SelectionAntsContour.pathInView(
            normalized: antsNormalizedPath,
            photoFrame: frame
        ) else {
            antsWhiteLayer.isHidden = true
            antsBlackLayer.isHidden = true
            return
        }
        antsWhiteLayer.path = viewPath
        antsBlackLayer.path = viewPath
        antsWhiteLayer.isHidden = false
        antsBlackLayer.isHidden = false
        antsWhiteLayer.lineDashPhase = marchingAntsPhase
        antsBlackLayer.lineDashPhase = marchingAntsPhase + 5
    }

    /// Base CIImage in source pixel space for selection providers.
    var selectionSourceCIImage: CIImage? { baseCIImage }

    /// Average linear RGB in a 3×3 neighborhood around a source-pixel point.
    func sampleLinearRGB(at pixel: CGPoint) -> (r: Double, g: Double, b: Double)? {
        guard let baseCIImage else { return nil }
        let extent = baseCIImage.extent
        let x = min(max(pixel.x - 1.5, extent.minX), max(extent.minX, extent.maxX - 3))
        let y = min(max(pixel.y - 1.5, extent.minY), max(extent.minY, extent.maxY - 3))
        let rect = CGRect(x: x, y: y, width: 3, height: 3)
        var bitmap = [Float](repeating: 0, count: 4 * 9)
        ciContext.render(
            baseCIImage,
            toBitmap: &bitmap,
            rowBytes: 3 * MemoryLayout<Float>.size * 4,
            bounds: rect,
            format: .RGBAf,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        var r = 0.0, g = 0.0, b = 0.0
        for i in 0..<9 {
            let o = i * 4
            r += Double(bitmap[o])
            g += Double(bitmap[o + 1])
            b += Double(bitmap[o + 2])
        }
        return (r / 9, g / 9, b / 9)
    }

    func setSelectionBrushEnabled(_ enabled: Bool) {
        selectionBrushEnabled = enabled
        if enabled { selectionClickEnabled = false }
        if !enabled {
            isBrushing = false
            lastBrushPixelPoint = nil
            brushCursorViewPoint = nil
            brushRingLayer.isHidden = true
        } else {
            brushRingLayer.isHidden = brushCursorViewPoint == nil
            updateBrushRing()
        }
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
    }

    func setSelectionClickEnabled(_ enabled: Bool) {
        selectionClickEnabled = enabled
        if enabled {
            selectionBrushEnabled = false
            brushRingLayer.isHidden = true
        }
        if !enabled {
            clearClickDrag()
        }
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
    }

    func setSelectionBrushRadius(_ radius: CGFloat) {
        selectionBrushRadius = min(120, max(4, radius))
        updateBrushRing()
    }

    private func clearClickDrag() {
        clickDragStartView = nil
        clickDragStartPixel = nil
        clickDragCurrentView = nil
        clickBoxLayer.isHidden = true
        clickBoxLayer.path = nil
    }

    private func updateClickBoxOverlay() {
        guard let start = clickDragStartView, let current = clickDragCurrentView else {
            clickBoxLayer.isHidden = true
            return
        }
        let rect = CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
        guard rect.width >= Self.boxDragThresholdPoints || rect.height >= Self.boxDragThresholdPoints else {
            clickBoxLayer.isHidden = true
            return
        }
        clickBoxLayer.path = CGPath(rect: rect, transform: nil)
        clickBoxLayer.isHidden = false
    }

    /// View-space radius matching `selectionBrushRadius` image pixels on the fitted photo.
    private func brushRadiusInViewPoints() -> CGFloat {
        let photo = photoFrameInOverlay()
        let pixelW = max(orientedPixelSize.width, 1)
        return selectionBrushRadius * (photo.width / pixelW)
    }

    private func updateBrushRing() {
        guard selectionBrushEnabled, selectionMask != nil, let point = brushCursorViewPoint else {
            brushRingLayer.isHidden = true
            return
        }
        let photo = photoFrameInOverlay()
        guard photo.contains(point) else {
            brushRingLayer.isHidden = true
            return
        }
        let r = brushRadiusInViewPoints()
        // Layer-backed NSView geometry matches view coords (origin bottom-left).
        let path = CGPath(
            ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2),
            transform: nil
        )
        brushRingLayer.path = path
        brushRingLayer.strokeColor = LaughTheme.interactiveAccent.withAlphaComponent(0.95).cgColor
        brushRingLayer.isHidden = false
    }

    /// Map a view point onto source (base) pixel space. Best when orientation is identity.
    func selectionPixelPoint(fromViewPoint viewPoint: CGPoint) -> CGPoint? {
        guard let baseCIImage else { return nil }
        let photo = photoFrameInOverlay()
        guard photo.width > 1, photo.height > 1, photo.contains(viewPoint) else { return nil }
        let nx = (viewPoint.x - photo.minX) / photo.width
        let ny = (viewPoint.y - photo.minY) / photo.height
        let oriented = orientedPixelSize
        guard oriented.width > 1, oriented.height > 1 else { return nil }
        var ox = nx * oriented.width
        var oy = ny * oriented.height
        // Undo flip (applied after rotate in the display pipeline).
        if flipHorizontal { ox = oriented.width - ox }
        if flipVertical { oy = oriented.height - oy }
        // Undo quarter-turns (CI rotates CCW by turns * 90°).
        let turns = ((rotationQuarterTurns % 4) + 4) % 4
        let baseSize = naturalPixelSize
        let bx: CGFloat
        let by: CGFloat
        switch turns {
        case 1: // 90° CCW display ← inverse 90° CW
            bx = oy
            by = oriented.width - ox
        case 2:
            bx = oriented.width - ox
            by = oriented.height - oy
        case 3: // 270° CCW ← inverse 90° CCW
            bx = oriented.height - oy
            by = ox
        default:
            bx = ox
            by = oy
        }
        let extent = baseCIImage.extent
        return CGPoint(
            x: extent.minX + min(max(bx, 0), baseSize.width - 0.5),
            y: extent.minY + min(max(by, 0), baseSize.height - 0.5)
        )
    }

    func rotateLeft() {
        rotationQuarterTurns = (rotationQuarterTurns + 3) % 4
        applyOrientationChange()
    }

    func rotateRight() {
        rotationQuarterTurns = (rotationQuarterTurns + 1) % 4
        applyOrientationChange()
    }

    func flipHorizontalAxis() {
        flipHorizontal.toggle()
        applyOrientationChange()
    }

    func flipVerticalAxis() {
        flipVertical.toggle()
        applyOrientationChange()
    }

    /// Restore saved develop geometry without replacing the base image.
    func applyDevelopGeometry(
        rotationQuarterTurns: Int,
        flipHorizontal: Bool,
        flipVertical: Bool,
        cropNormalized: CGRect?,
        straightenRadians: CGFloat
    ) {
        if isCropMode {
            exitCropMode(apply: false)
        }
        self.rotationQuarterTurns = ((rotationQuarterTurns % 4) + 4) % 4
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        if let cropNormalized, !ImageCropGeometry.isIdentity(cropNormalized) {
            appliedCropNormalized = ImageCropGeometry.sanitized(cropNormalized)
        } else {
            appliedCropNormalized = nil
        }
        let clamped = ImageCropGeometry.clampStraightenRadians(straightenRadians)
        appliedStraightenRadians = ImageCropGeometry.isIdentityStraighten(clamped) ? 0 : clamped
        draftStraightenRadians = appliedStraightenRadians
        panOffset = .zero
        rebuildAntsContour()
        refreshDisplayedImage(quality: .full)
        needsLayout = true
        layoutSubtreeIfNeeded()
        updateAntsOverlayGeometry()
        onCropChanged?()
        onZoomScaleChanged?()
    }

    /// Shared path for rotate / flip: clears crop+straighten draft and refreshes.
    private func applyOrientationChange() {
        appliedStraightenRadians = 0
        draftStraightenRadians = 0
        if !isCropMode {
            appliedCropNormalized = nil
        }
        panOffset = .zero
        rebuildAntsContour()
        refreshDisplayedImage(quality: .full)
        needsLayout = true
        layoutSubtreeIfNeeded()
        updateAntsOverlayGeometry()
        if isCropMode {
            let draft = ImageCropGeometry.defaultNormalizedRect(
                aspect: cropAspect,
                imageSize: orientedPixelSize
            )
            layoutCropOverlay(draft: draft)
            window?.invalidateCursorRects(for: cropOverlay)
        }
        window?.invalidateCursorRects(for: self)
        onCropChanged?()
    }

    @discardableResult
    func enterCropMode(aspect: ImageCropAspect = .free) -> Bool {
        guard baseImage != nil else { return false }
        isCropMode = true
        cropAspect = aspect
        cropSessionRotationQuarterTurns = rotationQuarterTurns
        cropSessionFlipHorizontal = flipHorizontal
        cropSessionFlipVertical = flipVertical
        draftStraightenRadians = appliedStraightenRadians
        resetZoom()
        isPanning = false
        cropOverlay.isHidden = false
        let draft = appliedCropNormalized ?? ImageCropGeometry.defaultNormalizedRect(
            aspect: aspect,
            imageSize: orientedPixelSize
        )
        layoutCropOverlay(draft: draft)
        refreshDisplayedImage(quality: .full)
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        window?.invalidateCursorRects(for: cropOverlay)
        return true
    }

    func setCropAspect(_ aspect: ImageCropAspect) {
        guard isCropMode else { return }
        cropAspect = aspect
        cropOverlay.setAspect(aspect)
        layoutCropOverlay(draft: cropOverlay.draftNormalized)
    }

    func applyCropDraft() {
        guard isCropMode else { return }
        let draft = ImageCropGeometry.sanitized(cropOverlay.draftNormalized)
        appliedCropNormalized = ImageCropGeometry.isIdentity(draft) ? nil : draft
        appliedStraightenRadians = ImageCropGeometry.clampStraightenRadians(draftStraightenRadians)
        if ImageCropGeometry.isIdentityStraighten(appliedStraightenRadians) {
            appliedStraightenRadians = 0
        }
        exitCropMode(apply: true)
        onCropChanged?()
    }

    /// - Parameter restoreOriginal: when true (Cancel), clears applied crop/straighten and
    ///   restores rotation/flips to the values from crop-mode entry.
    func cancelCropMode(restoreOriginal: Bool = false) {
        if restoreOriginal {
            appliedCropNormalized = nil
            appliedStraightenRadians = 0
            draftStraightenRadians = 0
            rotationQuarterTurns = cropSessionRotationQuarterTurns
            flipHorizontal = cropSessionFlipHorizontal
            flipVertical = cropSessionFlipVertical
        }
        exitCropMode(apply: false)
        if restoreOriginal {
            onCropChanged?()
        }
    }

    /// Clears crop, straighten, flips, and quarter-turn rotation.
    func resetDisplayGeometry() {
        if isCropMode {
            exitCropMode(apply: false)
        }
        appliedCropNormalized = nil
        appliedStraightenRadians = 0
        draftStraightenRadians = 0
        rotationQuarterTurns = 0
        flipHorizontal = false
        flipVertical = false
        panOffset = .zero
        zoomScale = 1.0
        refreshDisplayedImage(quality: .full)
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        onZoomScaleChanged?()
        onCropChanged?()
    }

    private func exitCropMode(apply: Bool) {
        guard isCropMode || !cropOverlay.isHidden else { return }
        isCropMode = false
        if !apply {
            draftStraightenRadians = appliedStraightenRadians
        }
        cropOverlay.isHidden = true
        refreshDisplayedImage(quality: .full)
        needsLayout = true
        window?.invalidateCursorRects(for: self)
    }

    private func layoutCropOverlay(draft: CGRect? = nil) {
        guard isCropMode else { return }
        let draftRect = draft ?? cropOverlay.draftNormalized
        let preSize = ImageCropGeometry.preStraightenSize(
            natural: naturalPixelSize,
            quarterTurns: rotationQuarterTurns
        )
        cropOverlay.configure(
            draftNormalized: draftRect,
            aspect: cropAspect,
            imageSize: orientedPixelSize,
            preStraightenSize: preSize,
            imageFrameInOverlay: photoFrameInOverlay(),
            straightenRadians: draftStraightenRadians
        )
    }

    /// Visible photo rect inside the surface (accounts for aspect-fit letterboxing in the image view).
    private func photoFrameInOverlay() -> CGRect {
        let frame = imageView.frame
        guard let image = imageView.image else { return frame }
        let fitted = Self.aspectFitRect(imageSize: image.size, in: frame.size)
        return fitted.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    private static func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0.5, imageSize.height > 0.5,
              container.width > 0.5, container.height > 0.5 else {
            return CGRect(origin: .zero, size: container)
        }
        let imageAspect = imageSize.width / imageSize.height
        let containerAspect = container.width / container.height
        if imageAspect > containerAspect {
            let height = container.width / imageAspect
            return CGRect(
                x: 0,
                y: (container.height - height) / 2,
                width: container.width,
                height: height
            )
        }
        let width = container.height * imageAspect
        return CGRect(
            x: (container.width - width) / 2,
            y: 0,
            width: width,
            height: container.height
        )
    }

    override func layout() {
        super.layout()
        guard displayPixelSize.width > 0, displayPixelSize.height > 0 else {
            imageView.frame = bounds
            return
        }

        let viewWidth = bounds.width
        let viewHeight = bounds.height
        guard viewWidth > 0, viewHeight > 0 else { return }

        let displayed = displayedImageSize(in: bounds)
        panOffset = isCropMode ? .zero : clampPanOffset(panOffset)
        imageView.frame = NSRect(
            x: (viewWidth - displayed.width) / 2 + panOffset.x,
            y: (viewHeight - displayed.height) / 2 + panOffset.y,
            width: displayed.width,
            height: displayed.height
        )
        if isCropMode {
            layoutCropOverlay()
        }
        updateBrushRing()
        updateAntsOverlayGeometry()
    }

    private func configureAntsOverlayLayer(_ layer: CAShapeLayer, color: NSColor, dashPhase: CGFloat) {
        layer.fillColor = nil
        layer.strokeColor = color.cgColor
        layer.lineWidth = 1.5
        layer.lineJoin = .round
        layer.lineCap = .butt
        layer.lineDashPattern = [5, 5]
        layer.lineDashPhase = dashPhase
        layer.isHidden = true
        layer.zPosition = 45
        layer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
    }

    private var canPanImage: Bool {
        guard baseImage != nil, !isCropMode, bounds.width > 1, bounds.height > 1 else { return false }
        let displayed = displayedImageSize(in: bounds)
        return displayed.width > bounds.width + 0.5 || displayed.height > bounds.height + 0.5
    }

    private func displayedImageSize(in bounds: NSRect) -> CGSize {
        let fit = fitSize(in: bounds)
        let contentScale: CGFloat = 0.92
        return CGSize(
            width: fit.width * zoomScale * contentScale,
            height: fit.height * zoomScale * contentScale
        )
    }

    private func clampPanOffset(_ proposed: CGPoint) -> CGPoint {
        guard bounds.width > 1, bounds.height > 1 else { return .zero }
        let displayed = displayedImageSize(in: bounds)
        let maxX = max(0, (displayed.width - bounds.width) / 2)
        let maxY = max(0, (displayed.height - bounds.height) / 2)
        return CGPoint(
            x: min(max(proposed.x, -maxX), maxX),
            y: min(max(proposed.y, -maxY), maxY)
        )
    }

    private func fitSize(in bounds: NSRect) -> CGSize {
        let viewWidth = bounds.width
        let viewHeight = bounds.height
        guard viewWidth > 0, viewHeight > 0,
              displayPixelSize.width > 0, displayPixelSize.height > 0 else {
            return .zero
        }

        let imageAspect = displayPixelSize.width / displayPixelSize.height
        let viewAspect = viewWidth / viewHeight
        if imageAspect > viewAspect {
            return CGSize(width: viewWidth, height: viewWidth / imageAspect)
        }
        return CGSize(width: viewHeight * imageAspect, height: viewHeight)
    }

    private func rebuildSourceCIImages(from image: NSImage) {
        cachedSourceToken = ObjectIdentifier(image)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            baseCIImage = nil
            previewCIImage = nil
            return
        }
        let full = ImageStudioCISource.ciImage(from: cgImage)
        baseCIImage = full
        previewCIImage = Self.scaledCIImage(full, maxEdge: ImageAdjustRenderQuality.preview.maxPixelEdge)
    }

    private func refreshDisplayedImage(quality: ImageAdjustRenderQuality) {
        guard let baseImage else {
            imageView.image = nil
            return
        }
        if cachedSourceToken != ObjectIdentifier(baseImage) {
            rebuildSourceCIImages(from: baseImage)
        }

        let crop = effectiveCropForDisplay()
        let straighten = effectiveStraightenForDisplay()
        let hasSelectionPreview = selectionMask != nil && selectionDisplayMode != .none
        let needsPipeline = !adjustParameters.isIdentity
            || crop != nil
            || rotationQuarterTurns != 0
            || flipHorizontal
            || flipVertical
            || !ImageCropGeometry.isIdentityStraighten(straighten)
            || hasSelectionPreview

        if !needsPipeline {
            imageView.image = baseImage
            return
        }

        // Always render orientation via CI — the NSImage CGContext path silently
        // no-ops for many still formats when no crop/adjusts are active yet.
        let generation = fullRenderGeneration + 1
        fullRenderGeneration = generation
        let parameters = adjustParameters
        let turns = rotationQuarterTurns
        let flipH = flipHorizontal
        let flipV = flipVertical
        let cropRect = crop
        let straightenRadians = straighten

        if quality == .preview {
            if let preview = renderAdjustedImage(
                parameters: parameters,
                quarterTurns: turns,
                flipHorizontal: flipH,
                flipVertical: flipV,
                straightenRadians: straightenRadians,
                cropNormalized: cropRect,
                quality: .preview
            ) {
                imageView.image = preview
            }
            return
        }

        // Keep rotate/flip snappy: run sync when develop is identity (crop chrome / toolbar).
        if parameters.isIdentity {
            if let rendered = renderAdjustedImage(
                parameters: parameters,
                quarterTurns: turns,
                flipHorizontal: flipH,
                flipVertical: flipV,
                straightenRadians: straightenRadians,
                cropNormalized: cropRect,
                quality: .full
            ) {
                imageView.image = rendered
            }
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let rendered = self.renderAdjustedImage(
                parameters: parameters,
                quarterTurns: turns,
                flipHorizontal: flipH,
                flipVertical: flipV,
                straightenRadians: straightenRadians,
                cropNormalized: cropRect,
                quality: .full
            )
            DispatchQueue.main.async {
                guard self.fullRenderGeneration == generation else { return }
                if let rendered {
                    self.imageView.image = rendered
                }
            }
        }
    }

    /// Crop applied to the on-screen bitmap. Skipped while editing crop so the full frame stays visible.
    private func effectiveCropForDisplay() -> CGRect? {
        if isCropMode { return nil }
        guard let crop = appliedCropNormalized, !ImageCropGeometry.isIdentity(crop) else { return nil }
        return crop
    }

    private func effectiveStraightenForDisplay() -> CGFloat {
        if isCropMode { return draftStraightenRadians }
        return appliedStraightenRadians
    }

    private func renderAdjustedImage(
        parameters: ImageAdjustParameters,
        quarterTurns: Int,
        flipHorizontal: Bool,
        flipVertical: Bool,
        straightenRadians: CGFloat,
        cropNormalized: CGRect?,
        quality: ImageAdjustRenderQuality
    ) -> NSImage? {
        guard let baseCIImage else { return nil }
        let source: CIImage
        if quality == .preview, let previewCIImage {
            source = previewCIImage
        } else {
            source = baseCIImage
        }
        var current = Self.rotatedCIImage(source, quarterTurns: quarterTurns)
        current = Self.flippedCIImage(current, horizontal: flipHorizontal, vertical: flipVertical)
        current = Self.straightenedCIImage(current, radians: straightenRadians)
        // Empty AABB corners after straighten must not render as black — match the studio floor.
        if cropNormalized == nil,
           !ImageCropGeometry.isIdentityStraighten(straightenRadians) || isCropMode {
            current = Self.compositeOverStudioFloor(current, appearance: effectiveAppearance)
        }
        if let cropNormalized, !ImageCropGeometry.isIdentity(cropNormalized) {
            let size = CGSize(width: current.extent.width, height: current.extent.height)
            let pixel = ImageCropGeometry.pixelRect(normalized: cropNormalized, imageSize: size)
            let cropInExtent = pixel.offsetBy(dx: current.extent.minX, dy: current.extent.minY)
            current = current.cropped(to: cropInExtent)
            if current.extent.origin != .zero {
                current = current.transformed(
                    by: CGAffineTransform(translationX: -current.extent.minX, y: -current.extent.minY)
                )
            }
        }
        if let output = parameters.applying(to: current) {
            current = output
        }
        if let selectionMask, selectionDisplayMode != .none {
            // Mask is in source pixel space; transform like the photo into the display frame.
            let pipelineSource = quality == .preview ? (previewCIImage ?? baseCIImage) : baseCIImage
            var maskCI = selectionMask.ciImageMatching(extent: pipelineSource.extent)
            maskCI = Self.rotatedCIImage(maskCI, quarterTurns: quarterTurns)
            maskCI = Self.flippedCIImage(maskCI, horizontal: flipHorizontal, vertical: flipVertical)
            maskCI = Self.straightenedCIImage(maskCI, radians: straightenRadians)
            if let cropNormalized, !ImageCropGeometry.isIdentity(cropNormalized) {
                let size = CGSize(width: maskCI.extent.width, height: maskCI.extent.height)
                let pixel = ImageCropGeometry.pixelRect(normalized: cropNormalized, imageSize: size)
                let cropInExtent = pixel.offsetBy(dx: maskCI.extent.minX, dy: maskCI.extent.minY)
                maskCI = maskCI.cropped(to: cropInExtent)
                if maskCI.extent.origin != .zero {
                    maskCI = maskCI.transformed(
                        by: CGAffineTransform(translationX: -maskCI.extent.minX, y: -maskCI.extent.minY)
                    )
                }
            }
            current = SelectionCompositor.apply(
                image: current,
                maskCI: maskCI,
                mode: selectionDisplayMode,
                appearance: effectiveAppearance,
                refine: selectionRefine,
                antsPhase: marchingAntsPhase
            )
        }
        return nsImage(from: current)
    }

    private func nsImage(from ciImage: CIImage) -> NSImage? {
        let extent = ciImage.extent.integral
        guard extent.width > 1, extent.height > 1 else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgImage = ciContext.createCGImage(
            ciImage,
            from: extent,
            format: .RGBA8,
            colorSpace: colorSpace,
            deferred: false
        ) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    /// Fill transparent straighten corners with the image-studio floor (never hard black).
    private static func compositeOverStudioFloor(
        _ image: CIImage,
        appearance: NSAppearance
    ) -> CIImage {
        let floor = LaughTheme.imageStudioFloorColor(appearance: appearance)
        guard let rgb = floor.usingColorSpace(.deviceRGB) else { return image }
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        rgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        let backdrop = CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1))
            .cropped(to: image.extent)
        return image.composited(over: backdrop)
    }

    private static func scaledCIImage(_ image: CIImage, maxEdge: CGFloat) -> CIImage {
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest > maxEdge else { return image }
        let scale = maxEdge / longest
        return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    private static func rotatedCIImage(_ image: CIImage, quarterTurns: Int) -> CIImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return image }
        let radians = CGFloat(turns) * (.pi / 2)
        let extent = image.extent
        var transform = CGAffineTransform.identity
        transform = transform.translatedBy(x: extent.midX, y: extent.midY)
        transform = transform.rotated(by: radians)
        transform = transform.translatedBy(x: -extent.midX, y: -extent.midY)
        let rotated = image.transformed(by: transform)
        return normalizeExtent(rotated.cropped(to: rotated.extent.integral))
    }

    private static func flippedCIImage(
        _ image: CIImage,
        horizontal: Bool,
        vertical: Bool
    ) -> CIImage {
        guard horizontal || vertical else { return image }
        let extent = image.extent
        var transform = CGAffineTransform.identity
        transform = transform.translatedBy(x: extent.midX, y: extent.midY)
        transform = transform.scaledBy(x: horizontal ? -1 : 1, y: vertical ? -1 : 1)
        transform = transform.translatedBy(x: -extent.midX, y: -extent.midY)
        let flipped = image.transformed(by: transform)
        return normalizeExtent(flipped.cropped(to: flipped.extent.integral))
    }

    private static func straightenedCIImage(_ image: CIImage, radians: CGFloat) -> CIImage {
        let angle = ImageCropGeometry.clampStraightenRadians(radians)
        guard !ImageCropGeometry.isIdentityStraighten(angle) else { return image }
        let extent = image.extent
        var transform = CGAffineTransform.identity
        transform = transform.translatedBy(x: extent.midX, y: extent.midY)
        transform = transform.rotated(by: angle)
        transform = transform.translatedBy(x: -extent.midX, y: -extent.midY)
        let rotated = image.transformed(by: transform)
        // Keep transparent corners (don’t bake black). Crop chrome dims the pad instead.
        return normalizeExtent(rotated.cropped(to: rotated.extent.integral))
    }

    private static func normalizeExtent(_ image: CIImage) -> CIImage {
        var out = image
        if out.extent.origin != .zero {
            out = out.transformed(
                by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY)
            )
        }
        return out
    }
}

private enum PlaybackMiniPreviewMetrics {
    static let aspectRatio: CGFloat = 16 / 9
    static let compactWidth: CGFloat = 264
    static let mediumWidth: CGFloat = 336
    static let largeWidth: CGFloat = 432
    static let mediumBreakpoint: CGFloat = 1200
    static let largeBreakpoint: CGFloat = 1440

    static func preferredSize(forContentWidth width: CGFloat) -> NSSize {
        let previewWidth: CGFloat
        if width < mediumBreakpoint {
            previewWidth = compactWidth
        } else if width < largeBreakpoint {
            let progress = (width - mediumBreakpoint) / (largeBreakpoint - mediumBreakpoint)
            previewWidth = compactWidth + (mediumWidth - compactWidth) * progress
        } else {
            previewWidth = largeWidth
        }
        return NSSize(width: previewWidth, height: round(previewWidth / aspectRatio))
    }
}

final class PlaybackMiniPreviewView: NSView {
    var onExpand: (() -> Void)?
    var onClose: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?

    private let videoSurface = MiniPlayerSurfaceView()
    private let imageSurface = NSImageView()
    private let expandBackdrop = NSView()
    private let expandButton = NSButton()
    private let closeBackdrop = NSView()
    private let closeButton = NSButton()
    private let playPauseBackdrop = NSView()
    private let playPauseButton = NSButton()
    private var isPlaying = false
    private var showsPlayPause = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.backgroundColor = NSColor.black.cgColor

        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        imageSurface.translatesAutoresizingMaskIntoConstraints = false
        imageSurface.imageScaling = .scaleProportionallyUpOrDown
        imageSurface.isHidden = true

        styleChromeBackdrop(expandBackdrop)
        styleChromeBackdrop(closeBackdrop)
        styleChromeBackdrop(playPauseBackdrop)

        expandButton.translatesAutoresizingMaskIntoConstraints = false
        expandButton.bezelStyle = .accessoryBarAction
        expandButton.isBordered = false
        expandButton.toolTip = "Return to full playback"
        expandButton.setButtonType(.momentaryPushIn)
        expandButton.target = self
        expandButton.action = #selector(expandClicked)
        if let image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Return to full playback") {
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            expandButton.image = image.withSymbolConfiguration(config)
            expandButton.contentTintColor = .white
        }

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.isBordered = false
        closeButton.toolTip = "Stop playback"
        closeButton.setButtonType(.momentaryPushIn)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        if let image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Stop playback") {
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            closeButton.image = image.withSymbolConfiguration(config)
            closeButton.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        }

        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.bezelStyle = .accessoryBarAction
        playPauseButton.isBordered = false
        playPauseButton.setButtonType(.momentaryPushIn)
        playPauseButton.target = self
        playPauseButton.action = #selector(playPauseClicked)
        playPauseButton.title = ""

        addSubview(videoSurface)
        addSubview(imageSurface)
        addSubview(expandBackdrop)
        addSubview(expandButton)
        addSubview(closeBackdrop)
        addSubview(closeButton)
        addSubview(playPauseBackdrop)
        addSubview(playPauseButton)

        videoSurface.onDoubleClick = { [weak self] in
            self?.expandClicked()
        }
        let imageDoubleClick = NSClickGestureRecognizer(target: self, action: #selector(expandClicked))
        imageDoubleClick.numberOfClicksRequired = 2
        imageSurface.addGestureRecognizer(imageDoubleClick)

        NSLayoutConstraint.activate([
            videoSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: bottomAnchor),

            imageSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageSurface.topAnchor.constraint(equalTo: topAnchor),
            imageSurface.bottomAnchor.constraint(equalTo: bottomAnchor),

            expandBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            expandBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            expandBackdrop.widthAnchor.constraint(equalToConstant: 26),
            expandBackdrop.heightAnchor.constraint(equalToConstant: 26),

            expandButton.centerXAnchor.constraint(equalTo: expandBackdrop.centerXAnchor),
            expandButton.centerYAnchor.constraint(equalTo: expandBackdrop.centerYAnchor),
            expandButton.widthAnchor.constraint(equalToConstant: 26),
            expandButton.heightAnchor.constraint(equalToConstant: 26),

            playPauseBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            playPauseBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            playPauseBackdrop.widthAnchor.constraint(equalToConstant: 26),
            playPauseBackdrop.heightAnchor.constraint(equalToConstant: 26),

            playPauseButton.centerXAnchor.constraint(equalTo: playPauseBackdrop.centerXAnchor),
            playPauseButton.centerYAnchor.constraint(equalTo: playPauseBackdrop.centerYAnchor),
            playPauseButton.widthAnchor.constraint(equalToConstant: 26),
            playPauseButton.heightAnchor.constraint(equalToConstant: 26),

            closeBackdrop.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            closeBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeBackdrop.widthAnchor.constraint(equalToConstant: 26),
            closeBackdrop.heightAnchor.constraint(equalToConstant: 26),

            closeButton.centerXAnchor.constraint(equalTo: closeBackdrop.centerXAnchor),
            closeButton.centerYAnchor.constraint(equalTo: closeBackdrop.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 26),
            closeButton.heightAnchor.constraint(equalToConstant: 26)
        ])

        videoSurface.toolTip = "Double-click to return to full playback"
        imageSurface.toolTip = "Double-click to return to full playback"
        setPlaying(false)
        setPlayPauseVisible(false)
    }

    private func styleChromeBackdrop(_ backdrop: NSView) {
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 13
        backdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor
        backdrop.layer?.borderWidth = 0.5
        backdrop.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Always claim the preview rect so library tiles scrolled underneath cannot win.
        guard !isHidden, alphaValue > 0.01, frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        if closeButton.frame.insetBy(dx: -4, dy: -4).contains(local)
            || closeBackdrop.frame.insetBy(dx: -4, dy: -4).contains(local) {
            return closeButton
        }
        if expandButton.frame.insetBy(dx: -4, dy: -4).contains(local)
            || expandBackdrop.frame.insetBy(dx: -4, dy: -4).contains(local) {
            return expandButton
        }
        if showsPlayPause,
           playPauseButton.frame.insetBy(dx: -4, dy: -4).contains(local)
            || playPauseBackdrop.frame.insetBy(dx: -4, dy: -4).contains(local) {
            return playPauseButton
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            expandClicked()
            return
        }
        // Absorb single clicks on the preview body — do not let them fall through.
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showVideo(player: AVPlayer) {
        videoSurface.isHidden = false
        imageSurface.isHidden = true
        videoSurface.player = player
        setPlayPauseVisible(true)
    }

    func detachVideoPlayer() {
        clearContent()
    }

    func clearContent() {
        videoSurface.player = nil
        imageSurface.image = nil
        imageSurface.isHidden = true
        videoSurface.isHidden = false
        setPlayPauseVisible(false)
    }

    func showImage(_ image: NSImage?) {
        videoSurface.isHidden = true
        videoSurface.player = nil
        imageSurface.isHidden = false
        imageSurface.image = image
        setPlayPauseVisible(false)
    }

    func setPlaying(_ playing: Bool) {
        isPlaying = playing
        let symbol = playing ? "pause.fill" : "play.fill"
        let label = playing ? "Pause" : "Play"
        playPauseButton.toolTip = label
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            playPauseButton.image = image.withSymbolConfiguration(config)
            playPauseButton.contentTintColor = .white
        }
        playPauseButton.title = ""
    }

    private func setPlayPauseVisible(_ visible: Bool) {
        showsPlayPause = visible
        playPauseBackdrop.isHidden = !visible
        playPauseButton.isHidden = !visible
    }

    func applyLayoutScale(forWidth width: CGFloat) {
        let scale = max(1, width / PlaybackMiniPreviewMetrics.compactWidth)
        layer?.cornerRadius = min(14, 10 * scale)
    }

    @objc private func expandClicked() {
        onExpand?()
    }

    @objc private func closeClicked(_ sender: Any?) {
        _ = sender
        onClose?()
    }

    @objc private func playPauseClicked() {
        onTogglePlayPause?()
    }
}

/// Flat title-bar plate — matches the left library sidebar (`windowBackgroundColor`).
/// Draws the playing title itself (system `titleVisibility` stays hidden on Tahoe).
/// Visual only: clicks pass through so the window can drag / zoom and fullscreen double-click works.
private final class TitleBarChromeStripView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        titleLabel.refusesFirstResponder = true
        addSubview(titleLabel)

        // Clear of traffic lights (~78pt) and a matching trailing inset so the title stays centered.
        let sideInset: CGFloat = 88
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: sideInset),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -sideInset),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        titleLabel.textColor = .labelColor
    }

    func refreshPlate() {
        needsDisplay = true
    }

    func setTitleText(_ text: String) {
        guard titleLabel.stringValue != text else { return }
        titleLabel.stringValue = text
    }

    override func updateLayer() {
        layer?.backgroundColor = LaughTheme.librarySidebarBackground(appearance: effectiveAppearance).cgColor
    }
}

private final class HoverTextButton: NSButton {
    var onHoverChanged: ((Bool) -> Void)?
    var tabLabel: String = "" {
        didSet { updateTabAppearance() }
    }
    var uiScale: CGFloat = 1 {
        didSet { updateTabAppearance() }
    }
    var symbolName: String = "" {
        didSet { updateTabAppearance() }
    }
    var textColor: NSColor = .secondaryLabelColor {
        didSet { updateTabAppearance() }
    }
    var iconTintColor: NSColor = .secondaryLabelColor {
        didSet { updateTabAppearance() }
    }
    /// When true, icon is a rainbow gradient (selected image Edits/Presets tabs).
    var usesRainbowIcon: Bool = false {
        didSet { updateTabAppearance() }
    }
    private(set) var isHovered = false {
        didSet { onHoverChanged?(isHovered) }
    }

    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageLeading
        imageHugsTitle = true
        alignment = .center
        setButtonType(.momentaryChange)
        font = .systemFont(ofSize: 12, weight: .medium)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        updateTabAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        let tracking = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(tracking)
        trackingAreaRef = tracking
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    private func updateTabAppearance() {
        let baseFont = NSFont.systemFont(ofSize: 12 * uiScale, weight: .medium)
        // Keep icon + label as one side-by-side group; a little air beyond a thin space.
        let titleWithGap = "\u{2009}\u{2009}" + tabLabel
        title = titleWithGap
        attributedTitle = NSAttributedString(
            string: titleWithGap,
            attributes: [
                .foregroundColor: textColor,
                .font: baseFont
            ]
        )
        setAccessibilityLabel(tabLabel)
        imageHugsTitle = true
        imagePosition = .imageLeading
        let pointSize = 11 * uiScale
        if usesRainbowIcon,
           let rainbow = LaughTheme.rainbowGradientSymbolImage(
            systemName: symbolName,
            pointSize: pointSize,
            weight: .medium
           ) {
            contentTintColor = nil
            image = rainbow
        } else if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: tabLabel) {
            contentTintColor = iconTintColor
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            image = symbol.withSymbolConfiguration(config)
            image?.isTemplate = true
        } else {
            contentTintColor = iconTintColor
            image = nil
        }
    }
}

private final class SettingsTabHeaderItemView: NSView {
    private static let activeUnderlineGap: CGFloat = 6

    private let tabButton: HoverTextButton
    private let activeUnderline = NSView()

    var isActive = false {
        didSet { activeUnderline.isHidden = !isActive }
    }

    init(button: HoverTextButton, showsSeparator: Bool) {
        tabButton = button
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)

        activeUnderline.translatesAutoresizingMaskIntoConstraints = false
        activeUnderline.wantsLayer = true
        activeUnderline.isHidden = true
        addSubview(activeUnderline)
        applyActiveUnderlineColor()

        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            button.bottomAnchor.constraint(equalTo: activeUnderline.topAnchor, constant: -Self.activeUnderlineGap),
            activeUnderline.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            activeUnderline.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            activeUnderline.bottomAnchor.constraint(equalTo: bottomAnchor),
            activeUnderline.heightAnchor.constraint(equalToConstant: 2)
        ])

        if showsSeparator {
            let separator = NSBox()
            separator.boxType = .separator
            separator.translatesAutoresizingMaskIntoConstraints = false
            addSubview(separator, positioned: .below, relativeTo: button)
            NSLayoutConstraint.activate([
                separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                separator.centerYAnchor.constraint(equalTo: centerYAnchor),
                separator.widthAnchor.constraint(equalToConstant: 1),
                separator.heightAnchor.constraint(equalToConstant: 14)
            ])
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyActiveUnderlineColor()
    }

    private func applyActiveUnderlineColor() {
        activeUnderline.layer?.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.55).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        tabButton.performClick(nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class MiniPlayerSurfaceView: NSView {
    var onDoubleClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        applyLetterboxBackground()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
        }
        super.mouseDown(with: event)
    }

    override func makeBackingLayer() -> CALayer {
        AVPlayerLayer()
    }

    var player: AVPlayer? {
        get { playerLayer.player }
        set {
            playerLayer.player = newValue
            playerLayer.videoGravity = .resizeAspectFill
            applyLetterboxBackground()
        }
    }

    private var playerLayer: AVPlayerLayer {
        guard let layer = layer as? AVPlayerLayer else {
            fatalError("Expected AVPlayerLayer backing layer.")
        }
        return layer
    }

    private func applyLetterboxBackground() {
        playerLayer.backgroundColor = NSColor.black.cgColor
    }
}

final class DragHostView: NSView {
    var readURLs: ((NSDraggingInfo) -> [URL])?
    var onPerformDrop: (([URL], NSPoint) -> Bool)?
    var onDragSessionActive: ((Bool) -> Void)?
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseEnteredView: (() -> Void)?
    var onMouseExitedView: (() -> Void)?
    private var trackingAreaRef: NSTrackingArea?
    private var activeDragSessions = 0
    private let studioGradientLayer = CAGradientLayer()
    private var imageStudioGradientActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        applyChromeBackdrop()
        registerForDraggedTypes([.fileURL])
    }

    func setPlaybackBackdropActive(_ active: Bool) {
        if active {
            setImageStudioGradientActive(false)
            layer?.backgroundColor = NSColor.black.cgColor
        } else if !imageStudioGradientActive {
            applyChromeBackdrop()
        }
    }

    /// Soft diagonal wash for image studio (must stay very subtle).
    func setImageStudioGradientActive(_ active: Bool) {
        imageStudioGradientActive = active
        studioGradientLayer.isHidden = true
        if active {
            layer?.backgroundColor = LaughTheme.imageStudioFloorColor(appearance: effectiveAppearance).cgColor
        } else if layer?.backgroundColor == NSColor.black.cgColor {
            // Keep playback letterbox black when leaving image mode.
        } else {
            applyChromeBackdrop()
        }
        needsLayout = true
    }

    private func installStudioGradientIfNeeded() {
        guard studioGradientLayer.superlayer == nil else { return }
        studioGradientLayer.name = "imageStudioBackdrop"
        // True corner-to-corner diagonal (top-leading → bottom-trailing).
        studioGradientLayer.startPoint = CGPoint(x: 0, y: 1)
        studioGradientLayer.endPoint = CGPoint(x: 1, y: 0)
        layer?.insertSublayer(studioGradientLayer, at: 0)
    }

    private func refreshStudioGradientColors() {
        let colors = LaughTheme.imageStudioBackdropColors(appearance: effectiveAppearance)
        studioGradientLayer.colors = [colors.leading.cgColor, colors.mid.cgColor, colors.trailing.cgColor]
        studioGradientLayer.locations = [0, 0.55, 1]
    }

    private func applyChromeBackdrop() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    override func layout() {
        super.layout()
        if imageStudioGradientActive {
            studioGradientLayer.frame = bounds
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if imageStudioGradientActive {
            refreshStudioGradientColors()
        } else if layer?.backgroundColor != NSColor.black.cgColor {
            applyChromeBackdrop()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let urls = readURLs?(sender), !urls.isEmpty else { return [] }
        if activeDragSessions == 0 {
            onDragSessionActive?(true)
        }
        activeDragSessions += 1
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        endDragSessionIfNeeded()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        endDragSessionIfNeeded()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = readURLs?(sender) else { return false }
        return !urls.isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = readURLs?(sender), !urls.isEmpty else { return false }
        let locationInView = convert(sender.draggingLocation, from: nil)
        let accepted = onPerformDrop?(urls, locationInView) ?? false
        endDragSessionIfNeeded()
        return accepted
    }

    private func endDragSessionIfNeeded() {
        guard activeDragSessions > 0 else { return }
        activeDragSessions = 0
        onDragSessionActive?(false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let options: NSTrackingArea.Options = [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        let tracking = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(tracking)
        trackingAreaRef = tracking
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseEnteredView?()
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        onMouseMoved?(point)
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExitedView?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }
}

final class PlayerSurfaceView: NSView {
    var onMpvLayoutChanged: (() -> Void)?
    /// Backup scroll handler when the local monitor does not consume the event.
    var onScrollWheel: ((NSEvent) -> Bool)?
    private var mpvEmbeddingActive = false
    private var lastReportedMpvBounds: CGRect = .null
    private let avPlayerLayer = AVPlayerLayer()
    private let mpvHostView = MpvRenderHostView()

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if onScrollWheel?(event) == true { return }
        super.scrollWheel(with: event)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        avPlayerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        avPlayerLayer.videoGravity = .resizeAspect
        avPlayerLayer.backgroundColor = NSColor.black.cgColor
        mpvHostView.isHidden = true
        mpvHostView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mpvHostView)
        NSLayoutConstraint.activate([
            mpvHostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            mpvHostView.trailingAnchor.constraint(equalTo: trailingAnchor),
            mpvHostView.topAnchor.constraint(equalTo: topAnchor),
            mpvHostView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let container = CALayer()
        container.backgroundColor = NSColor.black.cgColor
        avPlayerLayer.frame = bounds
        container.addSublayer(avPlayerLayer)
        return container
    }

    override func layout() {
        super.layout()
        avPlayerLayer.frame = bounds
        notifyMpvLayoutIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        lastReportedMpvBounds = .null
        notifyMpvLayoutIfNeeded()
    }

    /// In-process libmpv draws into this layer. `--wid` is not used on modern macOS mpv.
    var mpvRenderLayer: MpvOpenGLLayer? {
        guard mpvEmbeddingActive else { return nil }
        return mpvHostView.renderLayer
    }

    var mpvHostViewIfEmbedded: MpvRenderHostView? {
        guard mpvEmbeddingActive else { return nil }
        return mpvHostView
    }

    var mpvEmbeddingWindowID: Int {
        guard mpvEmbeddingActive else { return 0 }
        return 1
    }

    func setMpvEmbeddingActive(_ active: Bool) {
        mpvEmbeddingActive = active
        lastReportedMpvBounds = .null
        if active {
            avPlayerLayer.player = nil
            avPlayerLayer.isHidden = true
            mpvHostView.isHidden = false
            mpvHostView.presentCapability = MpvPresentCapability.preferred
            mpvHostView.requestPresentRefresh()
        } else {
            mpvHostView.isHidden = true
            avPlayerLayer.isHidden = false
        }
        applyLetterboxBackground()
        notifyMpvLayoutIfNeeded()
    }

    /// Force mpv to re-bind after fullscreen / display changes (avoids drifted video + subs).
    func forceMpvLayoutResync() {
        lastReportedMpvBounds = .null
        notifyMpvLayoutIfNeeded()
        if mpvEmbeddingActive {
            mpvHostView.requestPresentRefresh()
        }
    }

    private func notifyMpvLayoutIfNeeded() {
        guard mpvEmbeddingActive else { return }
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }
        if !lastReportedMpvBounds.isNull,
           abs(lastReportedMpvBounds.minX - bounds.minX) < 0.5,
           abs(lastReportedMpvBounds.minY - bounds.minY) < 0.5,
           abs(lastReportedMpvBounds.width - bounds.width) < 0.5,
           abs(lastReportedMpvBounds.height - bounds.height) < 0.5 {
            return
        }
        lastReportedMpvBounds = bounds
        onMpvLayoutChanged?()
        mpvHostView.requestPresentRefresh()
    }

    var player: AVPlayer? {
        get { mpvEmbeddingActive ? nil : avPlayerLayer.player }
        set {
            guard !mpvEmbeddingActive else { return }
            avPlayerLayer.player = newValue
        }
    }

    var videoGravity: AVLayerVideoGravity {
        get { avPlayerLayer.videoGravity }
        set { avPlayerLayer.videoGravity = newValue }
    }

    private func applyLetterboxBackground() {
        avPlayerLayer.backgroundColor = NSColor.black.cgColor
        layer?.backgroundColor = NSColor.black.cgColor
    }
}

private enum PlaybackSpeedSteps {
    /// Quarter-step speeds from 0.5× through 2× (seven stops).
    static let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    static func index(for rate: Float) -> Int {
        nearestRateIndex(to: rate)
    }

    static func rate(for index: Int) -> Float {
        rates[max(0, min(index, rates.count - 1))]
    }

    static func nearestRate(to speed: Float) -> Float {
        rates[nearestRateIndex(to: speed)]
    }

    private static func nearestRateIndex(to speed: Float) -> Int {
        var bestIndex = 0
        var bestDelta = Float.greatestFiniteMagnitude
        for (index, candidate) in rates.enumerated() {
            let delta = abs(candidate - speed)
            if delta < bestDelta {
                bestDelta = delta
                bestIndex = index
            }
        }
        return bestIndex
    }
}

final class QueueDropZoneView: NSView {
    private let label: NSTextField = {
        let field = NSTextField(labelWithString: "Drop Here To Queue")
        field.alignment = .center
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        field.textColor = .secondaryLabelColor
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.tertiaryLabelColor.cgColor
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.72).cgColor

        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func flashAccepted() {
        guard let layer else { return }
        let oldColor = layer.backgroundColor
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            layer.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.35).cgColor
        } completionHandler: {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                layer.backgroundColor = oldColor
            }
        }
    }
}

