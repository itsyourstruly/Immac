import SwiftUI
import AppKit
import AVFoundation
import CoreMedia

/// Streams Immich video with authenticated HTTP headers inside a borderless `AVPlayerLayer`
/// paired with a slim floating Liquid Glass playback pill containing only Play/Pause and a scrubber.
struct AuthenticatedVideoPlayerView: View {
    let asset: AssetRecord
    let apiClient: ImmichAPIClient
    var posterImage: NSImage? = nil
    var autoPlayDelay: TimeInterval = 0.25
    @Binding var togglePlayTrigger: Int
    @Binding var shuttleCommand: VideoShuttleCommand?
    /// While set, the editor plays the video and this one waits underneath.
    var editor: PhotoEditSession?

    @State private var player: AVPlayer?
    @State private var isPlaying: Bool = false
    @State private var isReadyToDisplay: Bool = false
    @State private var isBuffering: Bool = true
    @State private var loadError: String?
    @State private var usedFallback: Bool = false
    @State private var playbackRate: Float = 1.0

    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isScrubbing: Bool = false
    @State private var scrubFraction: Double = 0

    @State private var controlsVisible: Bool = true
    @State private var isHoveringControls: Bool = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var autoPlayTask: Task<Void, Never>?
    @State private var userInteractedWithPlayback: Bool = false
    @State private var statusObservation: NSKeyValueObservation?
    @State private var rateObservation: NSKeyValueObservation?
    @State private var endObserver: NSObjectProtocol?
    @State private var timeObserver: Any?
    /// False once the video is off screen, when no player may be made for it anymore.
    @State private var isShown = false

    var body: some View {
        ZStack(alignment: .bottom) {
            if let posterImage {
                Image(nsImage: posterImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let player {
                VideoPlayerLayerRepresentable(player: player, videoGravity: .resizeAspect)
                    .opacity(isReadyToDisplay ? 1 : 0)
                    .animation(.easeOut(duration: 0.16), value: isReadyToDisplay)
            }

            if isBuffering && posterImage == nil {
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let loadError {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if loadError == nil && editor == nil {
                slimPlaybackBar
                    .padding(.horizontal, 24)
                    .padding(.bottom, 18)
                    .opacity(controlsVisible || !isPlaying || isScrubbing || isHoveringControls ? 1 : 0)
                    .animation(.easeInOut(duration: 0.2), value: controlsVisible)
                    .animation(.easeInOut(duration: 0.2), value: isPlaying)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active:
                revealControlsTemporarily()
            case .ended:
                break
            }
        }
        .task(id: asset.id) {
            isShown = true
            await preparePlayer(fallbackToOriginal: false)
        }
        .onDisappear {
            isShown = false
            tearDownPlayer()
        }
        .onChange(of: editor != nil) { _, isEditing in
            guard isEditing else { return }
            userInteractedWithPlayback = true
            autoPlayTask?.cancel()
            player?.pause()
            editor?.startTime = player.map { $0.currentTime().seconds }.flatMap { $0.isFinite ? $0 : nil } ?? 0
        }
        .onChange(of: togglePlayTrigger) { _, _ in
            userInteractedWithPlayback = true
            autoPlayTask?.cancel()
            togglePlayPause()
            revealControlsTemporarily()
        }
        .onChange(of: shuttleCommand) { _, cmd in
            guard let cmd else { return }
            userInteractedWithPlayback = true
            autoPlayTask?.cancel()
            handleShuttle(cmd)
            shuttleCommand = nil
            revealControlsTemporarily()
        }
    }

    private var slimPlaybackBar: some View {
        HStack(spacing: 10) {
            Button {
                userInteractedWithPlayback = true
                autoPlayTask?.cancel()
                togglePlayPause()
                revealControlsTemporarily()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isPlaying ? "Pause (Space)" : "Play (Space)")

            SlimVideoScrubber(
                fraction: Binding(
                    get: {
                        if isScrubbing { return scrubFraction }
                        guard duration > 0.01 else { return 0 }
                        return min(max(currentTime / duration, 0), 1)
                    },
                    set: { newVal in
                        scrubFraction = min(max(newVal, 0), 1)
                        seekToFraction(scrubFraction)
                    }
                ),
                isScrubbing: $isScrubbing
            )
            .frame(height: 18)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: 420)
        .glassEffect(.regular, in: Capsule())
        .onHover { hovering in
            isHoveringControls = hovering
            if hovering {
                hideControlsTask?.cancel()
                controlsVisible = true
            } else {
                scheduleControlsAutoHide()
            }
        }
    }

    private func revealControlsTemporarily() {
        if !controlsVisible {
            controlsVisible = true
            if !isScrubbing, let seconds = player?.currentTime().seconds, seconds.isFinite { currentTime = max(seconds, 0) }
        }
        scheduleControlsAutoHide()
    }

    private func scheduleControlsAutoHide() {
        hideControlsTask?.cancel()
        guard isPlaying, !isScrubbing, !isHoveringControls else { return }
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled, isPlaying, !isScrubbing, !isHoveringControls else { return }
            controlsVisible = false
        }
    }

    private func seekToFraction(_ fraction: Double) {
        guard let player, duration > 0.01 else { return }
        let targetSeconds = fraction * duration
        currentTime = targetSeconds
        let cmTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func preparePlayer(fallbackToOriginal: Bool) async {
        tearDownPlayer()
        isBuffering = true
        isReadyToDisplay = false
        loadError = nil
        usedFallback = fallbackToOriginal
        userInteractedWithPlayback = false
        currentTime = 0
        duration = 0
        controlsVisible = true

        // Schedule the 1-second post-open auto-play timer starting right as the settled viewer opens
        let delay = autoPlayDelay
        let scheduledStartDate = Date().addingTimeInterval(delay)

        let headers = await apiClient.authHeaders()
        guard let url = fallbackToOriginal
            ? (try? await apiClient.originalAssetURL(assetId: asset.id))
            : (try? await apiClient.videoPlaybackURL(assetId: asset.id)) else {
            loadError = "Unable to resolve video URL."
            isBuffering = false
            return
        }

        guard !Task.isCancelled, isShown else { return }
        let urlAsset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: urlAsset)
        let newPlayer = AVPlayer(playerItem: item)
        self.player = newPlayer

        // Periodic time observer for smooth scrubber updates
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak newPlayer] time in
            Task { @MainActor in
                // Nothing shows the time while the controls are hidden
                guard !isScrubbing, controlsVisible || !isPlaying || isHoveringControls else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
                    currentTime = sec
                }
                if let itemDur = newPlayer?.currentItem?.duration.seconds, itemDur.isFinite && itemDur > 0 {
                    duration = itemDur
                }
            }
        }

        rateObservation = newPlayer.observe(\.rate, options: [.new]) { observedPlayer, _ in
            Task { @MainActor in
                let playing = observedPlayer.rate > 0.01
                isPlaying = playing
                if playing {
                    scheduleControlsAutoHide()
                } else {
                    hideControlsTask?.cancel()
                    controlsVisible = true
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak newPlayer] _ in
            Task { @MainActor in
                newPlayer?.seek(to: .zero)
                currentTime = 0
                isPlaying = false
                controlsVisible = true
            }
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak newPlayer] observedItem, _ in
            Task { @MainActor in
                switch observedItem.status {
                case .readyToPlay:
                    isBuffering = false
                    isReadyToDisplay = true
                    let d = observedItem.duration.seconds
                    if d.isFinite && d > 0 {
                        duration = d
                    }
                    // Automatically start playing 1 second after the video finished opening
                    guard !userInteractedWithPlayback else { return }
                    let remaining = scheduledStartDate.timeIntervalSinceNow
                    autoPlayTask?.cancel()
                    autoPlayTask = Task { @MainActor in
                        if remaining > 0 {
                            try? await Task.sleep(for: .seconds(remaining))
                        }
                        guard !Task.isCancelled, !userInteractedWithPlayback, let p = newPlayer else { return }
                        p.play()
                        p.rate = 1.0
                        playbackRate = 1.0
                    }
                case .failed:
                    guard isShown else { return }
                    if !usedFallback {
                        await preparePlayer(fallbackToOriginal: true)
                    } else {
                        isBuffering = false
                        loadError = observedItem.error?.localizedDescription ?? "Couldn't play this video."
                    }
                default:
                    break
                }
            }
        }
    }

    private func tearDownPlayer() {
        autoPlayTask?.cancel()
        autoPlayTask = nil
        hideControlsTask?.cancel()
        hideControlsTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        rateObservation?.invalidate()
        rateObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        player?.pause()
        // Otherwise the item and its buffers stay for as long as anything still holds the player
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
        isReadyToDisplay = false
    }

    private func togglePlayPause() {
        guard let player else { return }
        if player.rate > 0 {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0.1 && currentTime >= duration - 0.1 {
                player.seek(to: .zero)
                currentTime = 0
            }
            player.play()
            player.rate = 1.0
            playbackRate = 1.0
            isPlaying = true
        }
    }

    private func handleShuttle(_ cmd: VideoShuttleCommand) {
        guard let player else { return }
        let current = player.currentTime().seconds
        let dur = player.currentItem?.duration.seconds ?? 0
        switch cmd.kind {
        case .rewind:
            let target = max(0, (current.isFinite ? current : 0) - 10)
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        case .pause:
            player.pause()
            isPlaying = false
            playbackRate = 0
        case .forward:
            if player.rate == 0 {
                player.play()
                playbackRate = 1.0
                isPlaying = true
            } else if playbackRate < 4.0 {
                playbackRate = playbackRate == 1.0 ? 2.0 : 4.0
                player.rate = playbackRate
            } else if dur.isFinite {
                let target = min(dur, (current.isFinite ? current : 0) + 10)
                player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
            }
        }
    }
}

/// Slim, responsive scrubber bar with click-to-seek and smooth drag scrubbing.
private struct SlimVideoScrubber: View {
    @Binding var fraction: Double
    @Binding var isScrubbing: Bool
    @State private var isHovering: Bool = false

    var body: some View {
        GeometryReader { geo in
            let trackH: CGFloat = (isHovering || isScrubbing) ? 5 : 3.5
            let knobSize: CGFloat = (isHovering || isScrubbing) ? 11 : 8
            let clamped = min(max(fraction, 0), 1)
            let fillW = geo.size.width * clamped

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.22))
                    .frame(height: trackH)

                Capsule()
                    .fill(Color.primary.opacity(0.88))
                    .frame(width: max(0, fillW), height: trackH)

                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                    .frame(width: knobSize, height: knobSize)
                    .offset(x: min(max(fillW - knobSize / 2, 0), max(0, geo.size.width - knobSize)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.14)) {
                    isHovering = hovering
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isScrubbing = true
                        let w = max(1, geo.size.width)
                        fraction = min(max(Double(value.location.x / w), 0), 1)
                    }
                    .onEnded { value in
                        let w = max(1, geo.size.width)
                        fraction = min(max(Double(value.location.x / w), 0), 1)
                        isScrubbing = false
                    }
            )
        }
    }
}

struct VideoShuttleCommand: Equatable {
    enum Kind: Equatable {
        case rewind
        case pause
        case forward
    }
    let id = UUID()
    let kind: Kind
}

/// Borderless `AVPlayerLayer` host supporting configurable `AVLayerVideoGravity`.
struct VideoPlayerLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer
    var videoGravity: AVLayerVideoGravity = .resizeAspect

    func makeNSView(context: Context) -> PlayerContainerNSView {
        let v = PlayerContainerNSView()
        v.playerLayer.videoGravity = videoGravity
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        if nsView.playerLayer.videoGravity != videoGravity {
            nsView.playerLayer.videoGravity = videoGravity
        }
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    static func dismantleNSView(_ nsView: PlayerContainerNSView, coordinator: ()) {
        nsView.playerLayer.player = nil
    }
}

/// Lightweight borderless video layer used for Live Photo press-and-hold motion playback.
struct AVPlayerLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerContainerNSView {
        let v = PlayerContainerNSView()
        v.playerLayer.videoGravity = .resizeAspectFill
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    static func dismantleNSView(_ nsView: PlayerContainerNSView, coordinator: ()) {
        nsView.playerLayer.player = nil
    }
}

final class PlayerContainerNSView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
