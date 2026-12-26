import AppKit
import PaperKit
import PencilKit
import SwiftUI

/// The part of the drawing canvas that the editor needs on every macOS. There is a canvas from macOS 26 on.
@MainActor
protocol MarkupCanvas: AnyObject {
    /// Whether keys go to the canvas, for example while typing text.
    var hasFocus: Bool { get }
    /// Ends typing and waits for the last change to arrive.
    func finish() async
}

/// Apple's drawing canvas and its tools for one photo. macOS may run the canvas in a process of its own, so changes
/// arrive a moment later, and its scrolling and keys may not pass through the app.
@available(macOS 26.0, *)
@MainActor
final class PhotoMarkupCanvas: MarkupCanvas {
    private unowned let session: PhotoEditSession
    let view = PhotoMarkupHostView()
    let toolbar: MarkupToolbarViewController
    private let canvas: PaperMarkupViewController

    /// What the canvas was last given, or last reported.
    private var shown: (markup: PhotoMarkup?, tilt: Double, bounds: CGRect)?
    private var lastPaper: PaperMarkup?
    private var lastGiven = Date.distantPast
    private var lastChange: (time: Date, count: Int, wasPressed: Bool)?

    private var wantedView: CGRect = .zero
    /// False until the canvas shows what it was told to. Before that, what it reports isn't where anyone scrolled.
    private var hasArrived = false
    /// Whether the canvas was just given marks, and hasn't yet been put back from where that made it jump.
    private var mayJump = false
    private var settling: Task<Void, Never>?

    init(session: PhotoEditSession) {
        self.session = session
        canvas = PaperMarkupViewController(supportedFeatureSet: PhotoMarkup.features)
        toolbar = MarkupToolbarViewController(supportedFeatureSet: PhotoMarkup.features)
        // In dark mode the canvas would show black ink as white, unlike the saved photo.
        view.appearance = NSAppearance(named: .aqua)
        view.undo.session = session
        canvas.view.frame = view.bounds
        canvas.view.autoresizingMask = [.width, .height]
        view.addSubview(canvas.view)
        // Paper is white unless something of one's own lies under it. The photo does, but outside of the canvas.
        canvas.contentView = NSView()
        canvas.delegate = self

        let pen = PKInkingTool(.pen, color: .systemRed, width: 6)
        toolbar.delegate = canvas
        toolbar.selectedDrawingTool = pen
        toolbar.selectedIndirectPointerTouchMode = .drawing
        canvas.drawingTool = pen
        canvas.indirectPointerTouchMode = .drawing
    }

    var hasFocus: Bool {
        guard let focused = view.window?.firstResponder as? NSView else { return false }
        return focused.isDescendant(of: view)
    }

    func willAppear() { wantedView = .zero }

    // MARK: Marks

    /// Matches the canvas to the edit and to the part of the photo on screen.
    func update(isEditable: Bool) {
        let edit = session.edit, tilt = PhotoMarkup.canMove ? edit.straighten : 0
        let bounds = PhotoMarkup.canvas(for: edit.frameSize(of: session.sourceSize))
        if shown == nil || shown?.markup != edit.markup || shown?.tilt != tilt || shown?.bounds != bounds {
            shown = (edit.markup, tilt, bounds)
            let paper = edit.markup?.tilted(by: tilt).paper ?? PaperMarkup(bounds: bounds)
            lastPaper = paper
            lastGiven = Date()
            canvas.markup = paper
            // Given other marks, it can jump to a corner at its own size. That isn't someone scrolling, so the photo
            // must not follow, and the canvas has to be told again what to show.
            hasArrived = false
            wantedView = .zero
            mayJump = true
        }
        if canvas.isEditable != isEditable { canvas.isEditable = isEditable }
        // It gives itself a gray background, which would hide the photo
        canvas.view.layer?.backgroundColor = nil
        showVisiblePart()
    }

    /// Takes over what was drawn or typed since the last time.
    private func collect() {
        guard let paper = canvas.markup, paper != lastPaper, let shown else { return }
        // The canvas sends back what it was given, as a changed drawing. As a step of its own, that would end Redo.
        let isEcho = Date().timeIntervalSince(lastGiven) < 1 && lastPaper.map { Self.hasSameMarks($0, paper) } == true
        lastPaper = paper
        let markup = PhotoMarkup(paper)
        let stored = markup.isEmpty ? nil : markup.tilted(by: -shown.tilt)
        self.shown?.markup = stored
        if isEcho {
            lastChange = nil
            return session.markupChanged(to: stored, isNewStep: false)
        }

        // One step to undo for each stroke, element or stretch of typing
        let count = if #available(macOS 27.0, *) { paper.subelements.count } else { 0 }
        let isPressed = NSEvent.pressedMouseButtons & 1 == 1
        var isNewStep = true
        if let last = lastChange, session.canContinueMarkupStep {
            if isPressed, last.wasPressed { isNewStep = false }
            else { isNewStep = count != last.count || Date().timeIntervalSince(last.time) > 0.6 }
        }
        lastChange = (Date(), count, isPressed)
        session.markupChanged(to: stored, isNewStep: isNewStep)
    }

    private static func hasSameMarks(_ a: PaperMarkup, _ b: PaperMarkup) -> Bool {
        guard a.contentsRenderFrame == b.contentsRenderFrame else { return false }
        if #available(macOS 27.0, *) { return Array(a.subelements.ids) == Array(b.subelements.ids) }
        return true
    }

    func finish() async {
        if hasFocus { view.window?.makeFirstResponder(nil) }
        try? await Task.sleep(for: .milliseconds(150))
        collect()
    }

    // MARK: Zoom

    private var fittedScale: CGFloat {
        session.fittedFrame.width / PhotoMarkup.canvas(for: session.edit.frameSize(of: session.sourceSize)).width
    }

    /// The canvas fills the whole stage, so what it shows is the stage measured on the photo.
    private func showVisiblePart() {
        let stage = session.stageSize, scale = fittedScale * session.zoom, fitted = session.fittedFrame.size
        guard stage.width > 0, stage.height > 0, scale > 0, scale.isFinite else { return }
        let x = (stage.width - fitted.width * session.zoom) / 2 + session.pan.width
        let y = (stage.height - fitted.height * session.zoom) / 2 + session.pan.height
        let wanted = CGRect(x: -x / scale, y: -y / scale, width: stage.width / scale, height: stage.height / scale)
        guard !Self.isClose(wanted, wantedView, scale: scale) else { return }
        wantedView = wanted
        hasArrived = false
        canvas.zoomRange = fittedScale...(fittedScale * 8)
        canvas.setContentVisibleFrame(wanted, animated: false)
        settle()
    }

    private static func isClose(_ a: CGRect, _ b: CGRect, scale: CGFloat) -> Bool {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height)) * scale < 0.5
    }

    /// The photo follows the canvas when it was scrolled or zoomed there, or couldn't go where it was told to.
    private func follow() {
        let visible = canvas.contentVisibleFrame, stage = session.stageSize
        guard hasArrived, visible.width > 0, visible.height > 0, stage.width > 0, !Self.isClose(visible, wantedView, scale: stage.width / visible.width) else { return }
        wantedView = visible
        let scale = stage.width / visible.width, zoom = scale / fittedScale, fitted = session.fittedFrame.size
        session.follow(zoom: zoom, pan: CGSize(
            width: -visible.minX * scale - (stage.width - fitted.width * zoom) / 2,
            height: -visible.minY * scale - (stage.height - fitted.height * zoom) / 2
        ))
    }

    /// Undoes the jump right away, so marks don't show in the wrong place until `settle` looks.
    private func putBack() {
        guard mayJump, !hasArrived, wantedView.width > 0,
              !Self.isClose(canvas.contentVisibleFrame, wantedView, scale: session.stageSize.width / wantedView.width) else { return }
        mayJump = false
        canvas.setContentVisibleFrame(wantedView, animated: false)
    }

    /// Tells the canvas again until it is zoomed as it should be. While it starts, or has just got another size or
    /// zoom range, it drops what it is told.
    private func settle() {
        settling?.cancel()
        settling = Task { [weak self] in
            var last = CGRect.null
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                let visible = self.canvas.contentVisibleFrame, wanted = self.wantedView
                if Self.isClose(visible, wanted, scale: self.session.stageSize.width / wanted.width) { break }
                // Zoomed as it should be and staying where it is: it can't go further
                if abs(visible.width - wanted.width) < wanted.width * 0.01, visible == last { break }
                last = visible
                self.canvas.setContentVisibleFrame(self.wantedView, animated: false)
            }
            guard !Task.isCancelled, let self else { return }
            self.hasArrived = true
            self.follow()
            self.session.canvasArrived()
        }
    }
}

@available(macOS 26.0, *)
extension PhotoMarkupCanvas: @MainActor PaperMarkupViewController.Delegate {
    func paperMarkupViewControllerDidChangeMarkup(_ paperMarkupViewController: PaperMarkupViewController) {
        collect()
    }

    func paperMarkupViewControllerDidChangeContentVisibleFrame(_ paperMarkupViewController: PaperMarkupViewController) {
        putBack()
        follow()
    }
}

/// Holds the canvas, and has Undo in the menu go to the editor, which keeps marks and other changes in one order.
final class PhotoMarkupHostView: NSView {
    let undo = PhotoEditUndoManager()
    override var undoManager: UndoManager? { undo }
    override var isFlipped: Bool { true }
}

final class PhotoEditUndoManager: UndoManager {
    weak var session: PhotoEditSession?

    override init() {
        super.init()
        disableUndoRegistration()
    }

    override var canUndo: Bool { session?.canUndo ?? false }
    override var canRedo: Bool { session?.canRedo ?? false }
    override func undo() { session?.undo() }
    override func redo() { session?.redo() }
}

@available(macOS 26.0, *)
struct PhotoMarkupCanvasView: NSViewRepresentable {
    let canvas: PhotoMarkupCanvas
    let session: PhotoEditSession

    /// What the canvas follows. Listed here so that it is updated when any of them changes.
    let stage: CGSize, edit: PhotoEdit, zoom: CGFloat, pan: CGSize

    init(canvas: PhotoMarkupCanvas, session: PhotoEditSession, stage: CGSize) {
        self.canvas = canvas
        self.session = session
        self.stage = stage
        (edit, zoom, pan) = (session.edit, session.zoom, session.pan)
    }

    func makeNSView(context: Context) -> NSView {
        canvas.willAppear()
        return canvas.view
    }

    func updateNSView(_ view: NSView, context: Context) {
        session.stageSize = stage
        canvas.update(isEditable: !session.isSaving)
    }
}

/// Apple's drawing tools below the photo, where videos have their timeline.
@available(macOS 26.0, *)
struct PhotoMarkupBar: View {
    let session: PhotoEditSession
    let canvas: PhotoMarkupCanvas

    var body: some View {
        HStack(spacing: 10) {
            PhotoMarkupToolbar(canvas: canvas)
                .fixedSize()
            Button { session.removeMarkup() } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Remove All")
                .accessibilityLabel("Remove All")
                .disabled(session.edit.markup == nil)
        }
        .padding(.horizontal, 12)
        .frame(height: PhotoCropView.barHeight)
        .barBackground(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

@available(macOS 26.0, *)
private struct PhotoMarkupToolbar: NSViewRepresentable {
    let canvas: PhotoMarkupCanvas

    func makeNSView(context: Context) -> NSView { canvas.toolbar.view }
    func updateNSView(_ view: NSView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? { nsView.fittingSize }
}
