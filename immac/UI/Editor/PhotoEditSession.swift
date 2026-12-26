import AppKit
import AVFoundation
import Observation
import CoreImage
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

    /// Whether the photo is being drawn on, instead of cropped.
    private(set) var isMarkingUp = false
    private(set) var markupCanvas: (any MarkupCanvas)?
    /// Whether the canvas has started and lies exactly over the photo. Until then the marks are drawn without it.
    private(set) var isCanvasReady = false
    /// Tools or a timeline below the photo.
    var hasBottomBar: Bool { asset.isVideo || isMarkingUp }
    /// The marks while they aren't being changed, and what they were drawn from.
    private(set) var drawnMarks: (markup: PhotoMarkup, image: CGImage)?
    @ObservationIgnored private var isDrawingMarks = false
    @ObservationIgnored private(set) var canContinueMarkupStep = false

    private(set) var subjects: PhotoSubjects?
    private(set) var isFindingSubjects = false
    /// What went wrong when the background was to be removed.
    private(set) var backgroundProblem: String?
    @ObservationIgnored private var lastBackgroundColor = Date.distantPast

    /// The photo with its color changes and without its background, or nil when it is as it was taken.
    private(set) var colored: CGImage?
    private(set) var filterPreviews: [PhotoColor.Filter?: CGImage] = [:]
    @ObservationIgnored private var colorPreview: PhotoColorPreview?
    @ObservationIgnored private var isColoring = false
    @ObservationIgnored private var coloring: Task<Void, Never>?
    @ObservationIgnored private var isDragging = false

    // Repair
    /// Whether blemishes are being painted over, instead of cropping.
    private(set) var isRepairing = false
    /// The brush's width in points on the screen, so zooming in makes it finer.
    var brushSize: Double = 24
    static let brushSizes: ClosedRange<Double> = 6...60
    /// Where on the original the texture is taken from, when that was chosen by hand.
    var repairSource: CGPoint?
    /// Strokes still being worked on, as fractions of the original.
    private(set) var pendingStrokes: [(points: [CGPoint], radius: CGFloat)] = []
    private(set) var repairProblem: String?
    @ObservationIgnored private var repairing: Task<Void, Never>?
    @ObservationIgnored private var repairer: PhotoRepairer?
    /// The repairs that `colorPreview` starts from, and the photo with them.
    @ObservationIgnored private var repaired: (repairs: [PhotoRepair], image: CGImage?) = ([], nil)

    private(set) var edit = PhotoEdit()
    /// The edit Immich already had for this photo when editing began.
    private(set) var savedEdit = PhotoEdit()
    private(set) var shape = Shape.free
    private(set) var isTall = false
    private var undoSteps: [PhotoEdit] = []
    private var redoSteps: [PhotoEdit] = []

    /// The open sections of tools. Here rather than in the sidebar, so they stay open while the info is shown instead.
    var openSections: Set<ToolSection> = []
    enum ToolSection { case rotate, speed, filters, adjust }

    var isComparing = false { didSet { refreshVideo() } }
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
            await prepareColors(still)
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

    /// Takes over how the drawing canvas was zoomed or scrolled.
    func follow(zoom: CGFloat, pan: CGSize) {
        self.zoom = min(max(zoom, 1), 8)
        self.pan = self.zoom <= 1 ? .zero : pan
    }

    // MARK: Markup

    /// Before macOS 27, marks can't be turned or mirrored with the photo.
    var canTurn: Bool { edit.markup == nil || PhotoMarkup.canMove }

    func setMarkingUp(_ isOn: Bool) {
        guard PhotoMarkup.isAvailable, isReady, video == nil, isOn != isMarkingUp else { return }
        if isOn {
            isRepairing = false
            if #available(macOS 26.0, *), markupCanvas == nil { markupCanvas = PhotoMarkupCanvas(session: self) }
            withAnimation(Self.barAnimation) { isMarkingUp = true }
        } else {
            Task {
                await markupCanvas?.finish()
                // The marks are there before the canvas goes
                await drawMarks()
                isCanvasReady = false
                try? await Task.sleep(for: .milliseconds(30))
                withAnimation(Self.barAnimation) { isMarkingUp = false }
                refreshMarks()
            }
        }
    }

    private static let barAnimation = Animation.spring(duration: 0.28, bounce: 0)

    func canvasArrived() {
        if isMarkingUp { isCanvasReady = true }
    }

    /// Call before saving, so a text that is still being typed is saved too.
    func finishMarkup() async {
        if isMarkingUp { await markupCanvas?.finish() }
    }

    func markupChanged(to markup: PhotoMarkup?, isNewStep: Bool) {
        if isNewStep {
            undoSteps.append(edit)
            redoSteps.removeAll()
        }
        edit.markup = markup
        canContinueMarkupStep = true
    }

    func removeMarkup() {
        perform { $0.markup = nil }
    }

    private func drawMarks() async {
        guard let markup = edit.markup else { return drawnMarks = nil }
        guard drawnMarks?.markup != markup else { return }
        let scale = min(1, 3000 / max(frame.width, frame.height, 1))
        let size = CGSize(width: frame.width * scale, height: frame.height * scale)
        drawnMarks = await markup.image(size: size).map { (markup, $0) }
    }

    /// Redraws the marks when they changed. The canvas shows them itself while it is there.
    private func refreshMarks() {
        guard !isMarkingUp, !isDrawingMarks, drawnMarks?.markup != edit.markup else { return }
        isDrawingMarks = true
        Task {
            var drawn: PhotoMarkup?
            repeat {
                drawn = edit.markup
                await drawMarks()
            } while drawn != edit.markup
            isDrawingMarks = false
        }
    }

    // MARK: Repair

    func setRepairing(_ isOn: Bool) {
        guard isReady, video == nil, isOn != isRepairing else { return }
        if isOn { setMarkingUp(false) }
        isRepairing = isOn
        repairSource = nil
        repairProblem = nil
    }

    func changeBrush(by step: Double) {
        brushSize = min(max(brushSize + step, Self.brushSizes.lowerBound), Self.brushSizes.upperBound)
    }

    /// Hides what was painted over. `points` are fractions of the original, `radius` one of its longer side.
    /// Strokes made while one is still being worked on wait for their turn, as they can lie on top of each other.
    func repair(_ points: [CGPoint], radius: CGFloat) {
        guard isRepairing, !isSaving, !points.isEmpty,
              let photo = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        repairProblem = nil
        pendingStrokes.append((points, radius))
        let repairer = repairer ?? PhotoRepairer(CIImage(cgImage: photo))
        self.repairer = repairer
        let last = repairing, source = repairSource
        repairing = Task {
            await last?.value
            do {
                let repair = try await repairer.repair(stroke: points, radius: radius, source: source, after: edit.repairs)
                undoSteps.append(edit)
                redoSteps.removeAll()
                canContinueMarkupStep = false
                edit.repairs.append(repair)
                await refreshColors()?.value
            } catch {
                repairProblem = "This spot couldn't be repaired: \(error.localizedDescription)"
            }
            pendingStrokes.removeFirst()
        }
    }

    /// Call before saving, so the last stroke is saved too.
    func finishRepairs() async { await repairing?.value }

    // MARK: Background

    func removeBackground() async {
        guard isReady, !isSaving, !isFindingSubjects, let photo = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        backgroundProblem = nil
        if subjects == nil {
            isFindingSubjects = true
            defer { isFindingSubjects = false }
            do {
                subjects = try await Task.detached(priority: .userInitiated) { try PhotoSubjects(in: photo) }.value
                if subjects == nil { backgroundProblem = "No subject was found in this photo." }
            } catch {
                backgroundProblem = "The background couldn't be removed: \(error.localizedDescription)"
            }
        }
        guard let subjects else { return }
        perform { $0.background = PhotoBackground(subjects: subjects.all) }
    }

    func restoreBackground() {
        perform { $0.background = nil }
    }

    func fillBackground(with fill: PhotoBackground.Fill) {
        // The color panel sends every color the pointer passes
        if case .color = fill, Date().timeIntervalSince(lastBackgroundColor) < 1, case .color = edit.background?.fill {
            update { $0.background?.fill = fill }
        } else {
            perform { $0.background?.fill = fill }
        }
        lastBackgroundColor = Date()
    }

    /// Whether clicking the photo includes subjects or leaves them out.
    var canPickSubjects: Bool {
        !isMarkingUp && !isRepairing && !isSaving && edit.background != nil && (subjects?.all.count ?? 0) > 1
    }

    /// `point` is a fraction of the turned photo's frame.
    func pickSubject(at point: CGPoint) {
        guard canPickSubjects, var background = edit.background,
              let subject = subjects?.subject(at: edit.sourcePoint(at: point, of: sourceSize)) else { return }
        if background.subjects.contains(subject) { background.subjects.remove(subject) } else { background.subjects.insert(subject) }
        // Without any, nothing would be left of the photo
        guard !background.subjects.isEmpty else { return }
        perform { $0.background = background }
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

    /// Everything that changes the pixels of the photo itself.
    private struct Look: Equatable {
        let color: PhotoColor
        let background: PhotoBackground?
        let repairs: [PhotoRepair]
        var isNeutral: Bool { color.isNeutral && background == nil }
    }

    private var look: Look { Look(color: edit.color.beforeCrop, background: edit.background, repairs: edit.repairs) }

    /// Redraws the colors and background when they changed. Steps that come in while one is being drawn are skipped.
    @discardableResult
    private func refreshColors() -> Task<Void, Never>? {
        // A video is colored by its player
        guard video == nil, !isColoring, colorPreview != nil else { return coloring }
        isColoring = true
        let task = Task {
            var shown: (look: Look, isDraft: Bool)?
            while shown?.look != look || (shown?.isDraft == true && !isDragging) {
                let look = look, isDraft = isDragging, subjects = subjects
                if look.repairs != repaired.repairs { await refreshRepairs(look.repairs) }
                guard let colorPreview else { break }
                colored = look.isNeutral ? repaired.image : await Task.detached(priority: .userInitiated) {
                    colorPreview.render(look.color, background: look.background, subjects: subjects, isDraft: isDraft)
                }.value
                shown = (look, isDraft)
            }
            isColoring = false
        }
        coloring = task
        return task
    }

    /// Colors are drawn over the repaired photo.
    private func refreshRepairs(_ repairs: [PhotoRepair]) async {
        guard let photo = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let picture = repairs.isEmpty ? nil : try? await repairer?.picture(with: repairs)
        if !repairs.isEmpty, picture == nil { repairProblem = "The repaired photo couldn't be shown." }
        repaired = (repairs, picture)
        colorPreview = PhotoColorPreview(picture ?? photo)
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
        canContinueMarkupStep = false
        undoSteps.append(edit)
        redoSteps.removeAll()
    }

    /// Drops the undo step of a drag that ended where it started.
    func endChange() {
        isDragging = false
        if undoSteps.last == edit { undoSteps.removeLast() }
        refreshColors()
        refreshMarks()
    }

    private func refreshVideo() {
        video?.apply(edit.clip)
        video?.apply(isComparing ? PhotoColor() : edit.color.beforeCrop)
    }

    func update(_ change: (inout PhotoEdit) -> Void) {
        let old = look
        change(&edit)
        if look != old { refreshColors() }
        refreshVideo()
    }

    private func perform(_ change: (inout PhotoEdit) -> Void) {
        guard isReady, !isSaving else { return }
        beginChange()
        change(&edit)
        endChange()
        refreshVideo()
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
        canContinueMarkupStep = false
        refreshColors()
        refreshMarks()
        refreshVideo()
    }
}
