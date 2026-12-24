import AppKit
import AVFoundation
import Observation
import SwiftUI

/// One photo or video being edited, from opening the sidebar until the edit is saved or dropped.
@Observable
@MainActor
final class PhotoEditSession {
    enum Shape: String, CaseIterable, Identifiable {
        case free = "Free", original = "Original", square = "Square"
        case wide = "16:9", photo = "3:2", classic = "4:3", portrait = "5:4"

        var id: Self { self }

        /// Longer side divided by shorter side, for the shapes that have a fixed one.
        var ratio: CGFloat? {
            switch self {
            case .free, .original: nil
            case .square: 1
            case .wide: 16 / 9
            case .photo: 3 / 2
            case .classic: 4 / 3
            case .portrait: 5 / 4
            }
        }
    }

    let asset: AssetRecord
    private(set) var image: NSImage?
    private(set) var sourceSize: CGSize = .zero
    @ObservationIgnored private(set) var originalData: Data?
    /// Set when editing a video. `image` is then its frame at `startTime`.
    private(set) var video: VideoEditPlayer?
    @ObservationIgnored private(set) var originalVideo: AVURLAsset?
    /// Where the viewer's own player stopped, so the picture stays the same as the editor opens.
    @ObservationIgnored var startTime: Double = 0
    var isSavingFrame = false
    private(set) var loadError: String?
    /// Whether the crop frame has taken the place of the viewer's photo.
    private(set) var isCropVisible = false
    @ObservationIgnored private var hasMovedAside = false

    /// The photo with its color changes, or nil when there are none.
    private(set) var colored: CGImage?
    private(set) var filterPreviews: [PhotoColor.Filter?: CGImage] = [:]
    @ObservationIgnored private var colorPreview: PhotoColorPreview?
    @ObservationIgnored private var isColoring = false
    @ObservationIgnored private var isDragging = false

    private(set) var edit = PhotoEdit()
    /// The edit Immich already had for this photo when editing began.
    private(set) var savedEdit = PhotoEdit()
    private(set) var shape = Shape.free
    private(set) var isTall = false
    private var undoSteps: [PhotoEdit] = []
    private var redoSteps: [PhotoEdit] = []

    var isComparing = false
    var isConfirmingDiscard = false
    /// Close the whole viewer, not just the editor, once unsaved changes are dropped.
    @ObservationIgnored var closesViewerAfterDiscard = false
    var savingMessage: String?

    init(asset: AssetRecord) {
        self.asset = asset
    }

    var isSaving: Bool { savingMessage != nil }
    var isReady: Bool { image != nil }
    var hasChanges: Bool { edit != savedEdit }
    /// What to ask before quitting, or nil when nothing would be lost.
    var quitWarning: String? {
        if isSaving { return "Your edit is still being saved." }
        return hasChanges ? discardQuestion : nil
    }
    var discardQuestion: String { "Discard your changes to this \(asset.isVideo ? "video" : "photo")?" }
    var canUndo: Bool { !undoSteps.isEmpty && !isSaving }
    var canRedo: Bool { !redoSteps.isEmpty && !isSaving }

    func load(from api: ImmichAPIClient) async {
        loadError = nil
        if asset.isVideo { return await loadVideo(from: api) }
        do {
            async let storedEdits = api.fetchAssetEdits(id: asset.id)
            let data = try await api.fetchOriginalData(assetId: asset.id)
            let decoded = await Task.detached(priority: .userInitiated) {
                (ImageDecoder.decodeDownsampledImage(data: data, maxPixelSize: 3000), PhotoExporter.uprightSize(of: data))
            }.value
            let stored = try await storedEdits
            guard !Task.isCancelled else { return }
            guard let preview = decoded.0, let size = decoded.1 else { throw PhotoExporter.ExportError.unreadable }
            originalData = data
            sourceSize = size
            savedEdit = PhotoEdit(immichEdits: stored, source: size)
            edit = savedEdit
            isTall = frame.height > frame.width
            image = preview
            showCropIfReady()
            if let bitmap = preview.cgImage(forProposedRect: nil, context: nil, hints: nil) { await prepareColors(bitmap) }
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func loadVideo(from api: ImmichAPIClient) async {
        do {
            let options = ["AVURLAssetHTTPHeaderFieldsKey": await api.authHeaders()]
            let original = AVURLAsset(url: try await api.originalAssetURL(assetId: asset.id), options: options)
            guard let track = try? await original.loadTracks(withMediaType: .video).first,
                  try await original.load(.isComposable) else { throw VideoExporter.ExportError.unreadable }
            let size = try await VideoExporter.uprightSize(of: track)
            let duration = try await original.load(.duration).seconds
            guard duration.isFinite, duration > 0, size.width > 0, size.height > 0 else { throw VideoExporter.ExportError.unreadable }

            // Immich's own version is lighter to play over a network. The original is only needed for saving.
            let light = AVURLAsset(url: try await api.videoPlaybackURL(assetId: asset.id), options: options)
            let preview = (try? await light.load(.isPlayable)) == true ? light : original
            let generator = AVAssetImageGenerator(asset: preview)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 2400, height: 2400)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let time = min(startTime, max(0, duration - 0.1))
            let still = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
            guard !Task.isCancelled else { return }

            originalVideo = original
            sourceSize = size
            isTall = size.height > size.width
            let player = VideoEditPlayer(asset: preview, duration: duration, startTime: time)
            video = player
            image = NSImage(cgImage: still, size: CGSize(width: still.width, height: still.height))
            showCropIfReady()
            await player.loadFilmstrip()
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    /// Call when the viewer's photo has finished sliding to where the crop frame draws it.
    func didMoveAside() {
        hasMovedAside = true
        showCropIfReady()
    }

    private func showCropIfReady() {
        guard hasMovedAside, isReady, !isCropVisible else { return }
        withAnimation(.easeOut(duration: 0.2)) { isCropVisible = true }
    }

    // MARK: Looking closer

    /// How far the view is zoomed in. This never changes the edit.
    private(set) var zoom: CGFloat = 1
    private(set) var pan: CGSize = .zero
    /// Size of the area the photo is drawn in, handles included.
    @ObservationIgnored var stageSize: CGSize = .zero

    /// The photo at normal size, centered in its area.
    var fittedFrame: CGRect {
        let room = CGSize(width: max(1, stageSize.width - 2 * PhotoCropView.margin), height: max(1, stageSize.height - 2 * PhotoCropView.margin))
        let scale = min(room.width / max(frame.width, 1), room.height / max(frame.height, 1))
        let size = CGSize(width: frame.width * scale, height: frame.height * scale)
        return CGRect(x: (stageSize.width - size.width) / 2, y: (stageSize.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// Zooms around a point, or around the middle.
    func zoom(by factor: CGFloat, at point: CGPoint? = nil) {
        guard isCropVisible, stageSize != .zero else { return }
        let next = min(max(zoom * factor, 1), 8)
        let middle = CGPoint(x: stageSize.width / 2, y: stageSize.height / 2), point = point ?? middle
        let offset = CGSize(width: point.x - middle.x, height: point.y - middle.y), change = next / zoom
        zoom = next
        movePan(to: CGSize(
            width: offset.width - (offset.width - pan.width) * change, height: offset.height - (offset.height - pan.height) * change
        ))
    }

    func movePan(to proposed: CGSize) {
        let fitted = fittedFrame.size
        let x = max(0, (fitted.width * zoom + 2 * PhotoCropView.margin - stageSize.width) / 2)
        let y = max(0, (fitted.height * zoom + 2 * PhotoCropView.margin - stageSize.height) / 2)
        pan = zoom <= 1 ? .zero : CGSize(width: min(max(proposed.width, -x), x), height: min(max(proposed.height, -y), y))
    }

    func resetZoom() {
        zoom = 1
        pan = .zero
    }

    // MARK: Color preview

    private func prepareColors(_ bitmap: CGImage) async {
        let preview = PhotoColorPreview(bitmap)
        colorPreview = preview
        filterPreviews = await Task.detached(priority: .userInitiated) {
            var images: [PhotoColor.Filter?: CGImage] = [:]
            for filter in [nil] + PhotoColor.Filter.allCases.map(Optional.some) { images[filter] = preview.thumbnail(filter) }
            return images
        }.value
    }

    /// Redraws the colors when they changed. Steps that come in while one is being drawn are skipped.
    private func refreshColors() {
        guard !isColoring, let colorPreview else { return }
        isColoring = true
        Task {
            var shown: (color: PhotoColor, isDraft: Bool)?
            while shown?.color != edit.color.beforeCrop || (shown?.isDraft == true && !isDragging) {
                let color = edit.color.beforeCrop, isDraft = isDragging
                colored = color.isNeutral ? nil : await Task.detached(priority: .userInitiated) {
                    colorPreview.render(color, isDraft: isDraft)
                }.value
                shown = (color, isDraft)
            }
            isColoring = false
        }
    }

    func adjustAutomatically() async {
        guard let colorPreview else { return }
        let automatic = await Task.detached(priority: .userInitiated) { colorPreview.automatic() }.value
        perform { edit in
            for adjustment in [PhotoColor.Adjustment.exposure, .highlights, .shadows, .contrast, .vibrance] {
                edit.color[adjustment] = automatic[adjustment]
            }
        }
    }

    func choose(_ filter: PhotoColor.Filter?) {
        perform {
            $0.color.filter = filter
            $0.color.filterStrength = 100
        }
    }

    // MARK: Changes

    private var frame: CGSize { edit.frameSize(of: sourceSize) }

    /// Width divided by height the crop is held to, or nil when it can be any shape.
    var lockedRatio: CGFloat? {
        if shape == .original { return frame.height > 0 ? frame.width / frame.height : nil }
        return shape.ratio.map { isTall ? 1 / $0 : $0 }
    }

    /// Call once before a change, or before the first step of a drag.
    func beginChange() {
        isDragging = true
        undoSteps.append(edit)
        redoSteps.removeAll()
    }

    /// Drops the undo step of a drag that ended where it started.
    func endChange() {
        isDragging = false
        if undoSteps.last == edit { undoSteps.removeLast() }
        refreshColors()
    }

    func update(_ change: (inout PhotoEdit) -> Void) {
        let color = edit.color
        change(&edit)
        if edit.color != color { refreshColors() }
        video?.apply(edit.clip)
    }

    private func perform(_ change: (inout PhotoEdit) -> Void) {
        guard isReady, !isSaving else { return }
        beginChange()
        change(&edit)
        endChange()
        video?.apply(edit.clip)
    }

    func turn(clockwise: Bool) {
        perform { clockwise ? $0.turnClockwise() : $0.turnCounterclockwise() }
        isTall.toggle()
        movePan(to: pan)
    }

    func flip() {
        perform { $0.flip() }
    }

    func setSpeed(_ speed: Double) {
        perform { $0.clip.speed = speed }
    }

    func toggleMute() {
        perform { $0.clip.volume = $0.clip.volume == 0 ? 100 : 0 }
    }

    func choose(_ newShape: Shape) {
        shape = newShape
        applyShape()
    }

    func swapShapeDirection() {
        isTall.toggle()
        applyShape()
    }

    private func applyShape() {
        guard let ratio = lockedRatio else { return }
        let size = sourceSize
        perform { $0.fillFrame(ratio: ratio, in: size) }
    }

    func reset() {
        perform { $0 = PhotoEdit() }
        shape = .free
        isTall = sourceSize.height > sourceSize.width
    }

    func undo() {
        guard canUndo, let previous = undoSteps.popLast() else { return }
        redoSteps.append(edit)
        restore(previous)
    }

    func redo() {
        guard canRedo, let next = redoSteps.popLast() else { return }
        undoSteps.append(edit)
        restore(next)
    }

    private func restore(_ step: PhotoEdit) {
        if edit.quarterTurns.isMultiple(of: 2) != step.quarterTurns.isMultiple(of: 2) { isTall.toggle() }
        if edit.crop != step.crop, edit.quarterTurns == step.quarterTurns { shape = .free }
        edit = step
        refreshColors()
        video?.apply(edit.clip)
    }
}
