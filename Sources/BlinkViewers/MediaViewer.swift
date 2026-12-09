import AppKit
import AVKit
import BlinkShared

/// Video and audio through AVKit's standard controls. Zoom resizes the window around
/// the video (there is nothing to scroll), "fit" fills 90% of the screen, actual size
/// is the video's own pixel size. Doesn't autoplay; Space plays and pauses.
/// A video or recording a minute or longer reopens where you left off.
@objc(BlinkVideoViewer) class MediaViewer: NSObject, BlinkPlugin {
    let playerView = AVPlayerView()
    let player: AVPlayer
    private let audioOnly: Bool
    private var videoSize: NSSize?
    let asset: AVURLAsset
    let url: URL
    private(set) var frameRate: Double = 0
    private(set) var grabbedSeconds: Double = 0
    private(set) var grabbedFrame: Int = 0
    private var quitObserver: NSObjectProtocol?
    private var pauseWatch: NSKeyValueObservation?
    /// The headphones (or speakers), given a bigger buffer while playing.
    private let exclusive = ExclusiveAudio()

    var view: NSView { playerView }
    var preferredSize: NSSize { audioOnly ? NSSize(width: 480, height: 60) : videoSize ?? NSSize(width: 960, height: 540) }
    class var isAudio: Bool { false }

    required convenience init(url: URL) { self.init(url: url, audioOnly: Self.isAudio) }
    var supportsZoom: Bool { !audioOnly }

    init(url: URL, audioOnly: Bool) {
        self.audioOnly = audioOnly
        let asset = AVURLAsset(url: url)
        self.asset = asset
        self.url = url
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        super.init()
        playerView.player = player
        playerView.controlsStyle = audioOnly ? .inline : .floating
        playerView.showsFullScreenToggleButton = !audioOnly
        playerView.allowsPictureInPicturePlayback = !audioOnly
        if let resume = Self.resumePoints[url.path] {
            player.seek(to: CMTime(seconds: resume, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        // Tell the window when playback pauses (Space, the pause button, the end), so it can
        // put up the still for marking up.
        pauseWatch = player.observe(\.timeControlStatus, options: [.old, .new]) { [weak self] p, change in
            switch p.timeControlStatus {
            case .playing: self?.exclusive.take()
            case .paused: self?.exclusive.release()
            default: break
            }
            guard change.oldValue == .playing, p.timeControlStatus == .paused else { return }
            DispatchQueue.main.async {
                guard let view = self?.playerView else { return }
                NotificationCenter.default.post(name: Notification.Name("BlinkVideoDidPause"), object: view)
            }
        }
        // Quitting Blink (or logging out) doesn't close windows first, so save then too.
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rememberPosition() }
        }
        // The recording's sample rate, so the device can be set to match it.
        let exclusive = self.exclusive
        Task {
            if let track = try? await asset.loadTracks(withMediaType: .audio).first,
               let desc = try? await track.load(.formatDescriptions).first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                exclusive.wantedRate = asbd.pointee.mSampleRate
            }
        }
        if !audioOnly {
            Task { @MainActor [weak self] in
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return }
                let r = CGRect(origin: .zero, size: size).applying(transform)
                self?.frameRate = Double((try? await track.load(.nominalFrameRate)) ?? 0)
                self?.videoSize = NSSize(width: abs(r.width), height: abs(r.height))
                self?.halfSize()     // opens filling half the screen
            }
        }
    }

    func didAppear() {
        playerView.window?.makeFirstResponder(playerView)
        if audioOnly {
            // Fixed-height strip: only the width is resizable.
            playerView.window?.minSize = NSSize(width: 320, height: 0)
            playerView.window?.setContentSize(NSSize(width: 480, height: 60))
            playerView.window?.contentMinSize = NSSize(width: 320, height: 60)
            playerView.window?.contentMaxSize = NSSize(width: 4000, height: 60)
        }
    }

    func renderImage(_ request: any BlinkRenderRequest, completion: @escaping (CGImage?) -> Void) {
        let asset = self.asset
        Task { @MainActor in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let (size, transform) = try? await track.load(.naturalSize, .preferredTransform),
                  let duration = try? await asset.load(.duration) else { return completion(nil) }
            let r = CGRect(origin: .zero, size: size).applying(transform)
            let px = request.size(natural: NSSize(width: abs(r.width), height: abs(r.height)))
            let total = CMTimeGetSeconds(duration)
            let at = request.time >= 0 ? min(request.time, max(total - 0.01, 0)) : total / 10
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            gen.maximumSize = px
            guard let (image, _) = try? await gen.image(at: CMTime(seconds: at, preferredTimescale: 600)) else {
                return completion(nil)
            }
            completion(resized(image, to: px))
        }
    }

    func tearDown() {
        player.pause()
        rememberPosition()
        exclusive.restore()
        // Nothing left to play, so no route change or media key can start it again.
        player.replaceCurrentItem(with: nil)
        pauseWatch = nil
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        playerView.player = nil
    }

    // MARK: Where you left off

    private static let resumeKey = "ResumePoints"
    private static var resumePoints: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: resumeKey) as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: resumeKey) }
    }

    /// Kept for anything a minute or longer, stopped more than 5 s from either end;
    /// watching to the end (or rewinding to the start) forgets it. Only the last 200.
    private func rememberPosition() {
        guard let item = player.currentItem else { return }
        let duration = CMTimeGetSeconds(item.duration), at = CMTimeGetSeconds(player.currentTime())
        var points = Self.resumePoints
        if duration.isFinite, duration >= 60, at > 5, at < duration - 5 {
            points[url.path] = at
            var order = UserDefaults.standard.stringArray(forKey: Self.resumeKey + "Order") ?? []
            order.removeAll { $0 == url.path }
            order.append(url.path)
            for old in order.dropLast(200) { points[old] = nil }
            UserDefaults.standard.set(Array(order.suffix(200)), forKey: Self.resumeKey + "Order")
        } else {
            points[url.path] = nil
        }
        Self.resumePoints = points
    }

    // MARK: Marking up a frame

    var canMarkUpFrames: Bool { !audioOnly }
    var currentSeconds: Double { CMTimeGetSeconds(player.currentTime()) }
    func play() { player.play(); playerView.window?.makeFirstResponder(playerView) }

    func pauseAndGrabFrame() -> CGImage? {
        player.pause()
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        var actual = CMTime.zero
        let image = try? gen.copyCGImage(at: player.currentTime(), actualTime: &actual)
        grabbedSeconds = CMTimeGetSeconds(actual)
        grabbedFrame = frameRate > 0 ? Int((grabbedSeconds * frameRate).rounded()) : 0
        return image
    }

    var isPlaying: Bool { player.rate != 0 }
    func togglePlay() {
        if isPlaying { return player.pause() }
        // At the end, Space plays it again from the start.
        if let item = player.currentItem, item.duration.isNumeric,
           CMTimeGetSeconds(item.duration) - CMTimeGetSeconds(player.currentTime()) < 0.05 {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.play()
    }

    func step(by seconds: Double) {
        let duration = player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? .infinity
        let to = max(0, min(CMTimeGetSeconds(player.currentTime()) + seconds, duration.isFinite ? duration : .infinity))
        player.seek(to: CMTime(seconds: to, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func showControls(_ show: Bool) {
        playerView.controlsStyle = show ? (audioOnly ? .inline : .floating) : .none
    }

    private func resize(to size: NSSize) {
        guard let window = playerView.window, let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let chrome = window.frame.height - window.contentLayoutRect.height
        let scale = min(1, visible.width / size.width, (visible.height - chrome) / size.height)
        let content = NSSize(width: size.width * scale, height: size.height * scale)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: window.frame.midX - frame.width / 2, y: window.frame.maxY - frame.height)
        frame.origin.x = max(visible.minX, min(frame.origin.x, visible.maxX - frame.width))
        frame.origin.y = max(visible.minY, min(frame.origin.y, visible.maxY - frame.height))
        window.setFrame(frame, display: true, animate: true)
        window.contentAspectRatio = size
    }

    private var current: NSSize { playerView.window?.contentLayoutRect.size ?? playerView.bounds.size }

    func zoomIn() { guard !audioOnly else { return }; resize(to: NSSize(width: current.width * 1.25, height: current.height * 1.25)) }
    func zoomOut() { guard !audioOnly else { return }; resize(to: NSSize(width: current.width / 1.25, height: current.height / 1.25)) }

    func zoomToFit() {
        guard !audioOnly, let v = videoSize, let screen = playerView.window?.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame.size
        let scale = min(visible.width * 0.9 / v.width, visible.height * 0.85 / v.height)
        resize(to: NSSize(width: v.width * scale, height: v.height * scale))
    }

    func actualSize() {
        guard !audioOnly, let v = videoSize else { return }
        resize(to: v)
    }

    /// A video first opens filling half the screen (half its width and half its height,
    /// whichever comes first), whatever the video's own size.
    func halfSize() {
        guard !audioOnly, let v = videoSize, let screen = playerView.window?.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame.size
        let scale = min(visible.width * 0.5 / v.width, visible.height * 0.5 / v.height)
        resize(to: NSSize(width: v.width * scale, height: v.height * scale))
    }
}
