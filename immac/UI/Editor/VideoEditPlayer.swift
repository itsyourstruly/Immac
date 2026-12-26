import AVFoundation
import CoreImage
import Observation
import SwiftUI

/// Plays the kept part of a video while it is being edited.
@Observable
@MainActor
final class VideoEditPlayer {
    @ObservationIgnored let player: AVPlayer
    let duration: Double
    private(set) var currentTime: Double
    private(set) var isPlaying = false
    private(set) var filmstrip: [CGImage] = []

    @ObservationIgnored private let asset: AVURLAsset
    @ObservationIgnored private var clip = VideoClip()
    @ObservationIgnored private var color = PhotoColor()
    @ObservationIgnored private var coloring: Task<Void, Never>?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var seekTarget: Double?
    @ObservationIgnored private var isSeeking = false

    init(asset: AVURLAsset, duration: Double, startTime: Double) {
        self.asset = asset
        self.duration = duration
        currentTime = min(max(startTime, 0), duration)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        seek(to: currentTime)
    }

    isolated deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func tick(_ time: Double) {
        isPlaying = player.rate != 0
        guard !isSeeking, time.isFinite else { return }
        currentTime = min(max(time, 0), duration)
        if isPlaying, currentTime >= clip.range(in: duration).upperBound - 0.01 { pause() }
    }

    func apply(_ newClip: VideoClip) {
        guard newClip != clip else { return }
        clip = newClip
        let range = clip.range(in: duration)
        player.currentItem?.forwardPlaybackEndTime = clip.end == nil ? .invalid : CMTime(seconds: range.upperBound, preferredTimescale: 600)
        player.volume = Float(clip.volume / 100)
        if player.rate != 0 { player.rate = Float(clip.speed) }
        if !range.contains(currentTime) {
            pause()
            seek(to: min(max(currentTime, range.lowerBound), range.upperBound))
        }
    }

    /// Shows the video in other colors. While they are being put in place, only the newest ones are kept.
    func apply(_ newColor: PhotoColor) {
        guard newColor != color else { return }
        color = newColor
        guard coloring == nil else { return }
        coloring = Task {
            var shown: PhotoColor?
            while shown != color {
                let color = color
                shown = color
                var composition: AVVideoComposition?
                if !color.isNeutral {
                    if #available(macOS 26.0, *) {
                        composition = try? await AVVideoComposition(applyingFiltersTo: asset) { request in
                            AVCIImageFilteringResult(resultImage: color.apply(to: request.sourceImage))
                        }
                    } else {
                        composition = try? await AVVideoComposition.videoComposition(with: asset) { request in
                            request.finish(with: color.apply(to: request.sourceImage), context: nil)
                        }
                    }
                }
                player.currentItem?.videoComposition = composition
                // A video that isn't playing shows its frame anew
                if player.rate == 0 { seek(to: currentTime) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            coloring = nil
        }
    }

    func togglePlaying() {
        if player.rate != 0 { return pause() }
        let range = clip.range(in: duration)
        let isAtEnd = currentTime >= range.upperBound - 0.05
        Task {
            if isAtEnd || currentTime < range.lowerBound {
                currentTime = range.lowerBound
                await player.seek(to: CMTime(seconds: range.lowerBound, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            player.rate = Float(clip.speed)
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    /// Shows the frame at a time. While one is still being fetched, only the newest request is kept.
    func seek(to time: Double) {
        let time = min(max(time, 0), duration)
        currentTime = time
        seekTarget = time
        guard !isSeeking else { return }
        isSeeking = true
        Task {
            while let target = seekTarget {
                seekTarget = nil
                await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            isSeeking = false
        }
    }

    func loadFilmstrip() async {
        let count = 14
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        let times = (0..<count).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(count), preferredTimescale: 600) }
        for await result in generator.images(for: times) {
            // A frame that can't be read repeats the one before it.
            if let image = (try? result.image) ?? filmstrip.last { filmstrip.append(image) }
        }
    }
}

/// The video itself, turned, flipped and tilted the way the edit asks for.
struct VideoEditStage: NSViewRepresentable {
    let player: AVPlayer
    let edit: PhotoEdit
    let frame: CGRect

    func makeNSView(context: Context) -> StageView {
        let view = StageView()
        view.video.player = player
        view.video.videoGravity = .resize
        return view
    }

    func updateNSView(_ view: StageView, context: Context) {
        view.show(edit, in: frame)
    }

    static func dismantleNSView(_ view: StageView, coordinator: ()) {
        view.video.player = nil
    }

    final class StageView: NSView {
        let video = AVPlayerLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(video)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ edit: PhotoEdit, in frame: CGRect) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let isSideways = !edit.quarterTurns.isMultiple(of: 2)
            video.bounds = CGRect(
                x: 0, y: 0, width: isSideways ? frame.height : frame.width, height: isSideways ? frame.width : frame.height
            )
            video.position = CGPoint(x: frame.midX, y: frame.midY)

            var transform = CATransform3DMakeRotation(CGFloat(edit.quarterTurns) * .pi / 2, 0, 0, 1)
            if edit.isFlipped { transform = CATransform3DConcat(transform, CATransform3DMakeScale(-1, 1, 1)) }
            if let perspective = edit.perspective(in: frame.size) {
                // The same division by depth, measured from the middle like the layer does.
                var depth = CATransform3DIdentity
                depth.m14 = perspective.kx
                depth.m24 = perspective.ky
                depth.m44 = perspective.w0 + perspective.center.x * perspective.kx + perspective.center.y * perspective.ky
                transform = CATransform3DConcat(transform, depth)
            }
            video.transform = CATransform3DConcat(transform, CATransform3DMakeRotation(edit.straighten * .pi / 180, 0, 0, 1))
            CATransaction.commit()
        }
    }
}

/// Play button and filmstrip. Dragging the yellow ends trims, dragging between them looks through the video.
struct VideoTrimBar: View {
    let session: PhotoEditSession
    let video: VideoEditPlayer

    private enum Part { case start, end, playhead }
    @State private var dragged: Part?
    @State private var hovered: Part?

    private static let grip: CGFloat = 11

    var body: some View {
        HStack(spacing: 10) {
            Button { video.togglePlaying() } label: {
                Image(systemName: video.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 26, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(video.isPlaying ? "Pause (Space)" : "Play (Space)")

            GeometryReader { geo in strip(width: geo.size.width) }
                .frame(height: 40)

            Text(length)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 40, alignment: .trailing)
                .help("Length of the edited video")
        }
        .padding(.horizontal, 12)
        .frame(height: PhotoCropView.barHeight)
        .frame(maxWidth: 720)
        .barBackground(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var range: ClosedRange<Double> { session.edit.clip.range(in: video.duration) }

    private var length: String {
        let seconds = (range.upperBound - range.lowerBound) / session.edit.clip.speed
        let tenths = Int((seconds * 10).rounded())
        return seconds < 60
            ? String(format: "0:%02d.%d", tenths / 10, tenths % 10)
            : String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    private func strip(width: CGFloat) -> some View {
        // The grips sit outside the kept part, so the strip leaves room for them at both ends.
        let grip = Self.grip, room = max(1, width - 2 * grip)
        func x(_ time: Double) -> CGFloat { grip + room * time / max(video.duration, 0.01) }
        let left = x(range.lowerBound), right = x(range.upperBound)
        let isTrimmed = session.edit.clip.start > 0 || session.edit.clip.end != nil

        return ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                ForEach(Array(video.filmstrip.enumerated()), id: \.offset) { _, image in
                    Color.clear
                        .overlay { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                        .clipped()
                }
            }
            .frame(width: room, height: 40)
            .background(Color.primary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .offset(x: grip)

            Group {
                Color.black.opacity(0.55).frame(width: max(0, left - grip), height: 40).offset(x: grip)
                Color.black.opacity(0.55).frame(width: max(0, width - grip - right), height: 40).offset(x: right)
            }

            trimFrame(isOn: isTrimmed || dragged == .start || dragged == .end)
                .frame(width: right - left + 2 * grip, height: 40)
                .offset(x: left - grip)

            Capsule()
                .fill(.white)
                .shadow(color: .black.opacity(0.4), radius: 1)
                .frame(width: 3, height: 46)
                .offset(x: x(video.currentTime) - 1.5, y: -3)
        }
        // Keeps the whole strip clickable, however short the kept part gets.
        .frame(width: width, height: 40, alignment: .topLeading)
        .contentShape(Rectangle().inset(by: -4))
        .onContinuousHover { phase in
            if case let .active(point) = phase { hovered = part(at: point.x, left: left, right: right) } else { hovered = nil }
        }
        .pointerStyle((dragged ?? hovered) == .start || (dragged ?? hovered) == .end ? .columnResize : .default)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if dragged == nil {
                        dragged = part(at: value.startLocation.x, left: left, right: right)
                        video.pause()
                        if dragged != .playhead { session.beginChange() }
                    }
                    let duration = video.duration
                    let time = (value.location.x - grip) / room * duration
                    switch dragged {
                    case .start:
                        // The grip's inner edge marks the time.
                        session.update { $0.clip.trimStart(to: time + grip / 2 / room * duration, in: duration) }
                        video.seek(to: range.lowerBound)
                    case .end:
                        session.update { $0.clip.trimEnd(to: time - grip / 2 / room * duration, in: duration) }
                        video.seek(to: range.upperBound)
                    default:
                        video.seek(to: min(max(time, range.lowerBound), range.upperBound))
                    }
                }
                .onEnded { _ in
                    if dragged != .playhead { session.endChange() }
                    dragged = nil
                }
        )
        .accessibilityElement()
        .accessibilityLabel("Trim")
        .accessibilityValue(length)
    }

    private func part(at x: CGFloat, left: CGFloat, right: CGFloat) -> Part {
        if x <= left + 3 { return .start }
        return x >= right - 3 ? .end : .playhead
    }

    private func trimFrame(isOn: Bool) -> some View {
        let color = isOn ? Color.yellow : Color(white: 0.45)
        return ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(color)
                .mask {
                    Rectangle()
                        .overlay { Rectangle().padding(.horizontal, Self.grip).padding(.vertical, 2.5).blendMode(.destinationOut) }
                        .compositingGroup()
                }
            HStack {
                Image(systemName: "chevron.compact.left").frame(width: Self.grip)
                Spacer(minLength: 0)
                Image(systemName: "chevron.compact.right").frame(width: Self.grip)
            }
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(isOn ? .black : .white)
        }
        .allowsHitTesting(false)
    }
}
