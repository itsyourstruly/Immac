import SwiftUI

/// The photo with its crop frame. Dragging a side or corner resizes the crop, dragging inside moves it.
struct PhotoCropView: View {
    let session: PhotoEditSession
    let image: NSImage

    @State private var drag: (handle: PhotoEdit.Handle, start: CGRect)?
    @State private var hovered: PhotoEdit.Handle?
    /// Where the view was when a drag began to move it instead of the crop.
    @State private var panStart: CGSize?

    /// Space around the photo, so the handles at its edges are easy to reach.
    static let margin: CGFloat = 44

    /// The part of the viewer the photo is centered in. Videos leave room for the timeline below.
    static func photoArea(in size: CGSize, isVideo: Bool) -> CGSize {
        CGSize(width: size.width, height: isVideo ? max(100, size.height - VideoTrimBar.height - 8) : size.height)
    }

    var body: some View {
        GeometryReader { geo in
            let edit = session.isComparing ? PhotoEdit() : session.edit
            let area = Self.photoArea(in: geo.size, isVideo: session.video != nil)
            let frame = photoFrame(for: edit, in: area)
            let crop = edit.visibleCrop(of: session.sourceSize)
            let cropRect = CGRect(
                x: frame.minX + crop.minX * frame.width, y: frame.minY + crop.minY * frame.height,
                width: crop.width * frame.width, height: crop.height * frame.height
            )

            ZStack {
                photo(edit, frame: frame)
                if let video = session.video {
                    VideoEditStage(player: video.player, edit: edit, frame: frame)
                }
                if !session.isComparing {
                    vignette(edit.color[.vignette], in: cropRect)
                    cropFrame(cropRect, in: geo.size)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case let .active(point): hovered = handle(at: point, crop: cropRect)
                case .ended: hovered = nil
                }
            }
            .pointerStyle(pointerStyle(drag?.handle ?? hovered))
            .gesture(cropDrag(cropRect: cropRect, crop: crop, frame: frame))
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { tap in
                    withAnimation(.spring(duration: 0.28, bounce: 0)) {
                        if session.zoom > 1 { session.resetZoom() } else { session.zoom(by: 2.5, at: tap.location) }
                    }
                }
            )
            .onChange(of: area, initial: true) { _, size in
                session.stageSize = size
                session.movePan(to: session.pan)
            }
            .overlay(alignment: .bottom) {
                if let video = session.video {
                    VideoTrimBar(session: session, video: video)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 18)
                        .disabled(session.isSaving)
                }
            }
        }
        .clipped()
        .onDisappear { session.video?.pause() }
    }

    /// Where the turned photo is drawn, zoom included.
    private func photoFrame(for edit: PhotoEdit, in size: CGSize) -> CGRect {
        let photo = edit.frameSize(of: session.sourceSize)
        let room = CGSize(width: max(1, size.width - 2 * Self.margin), height: max(1, size.height - 2 * Self.margin))
        let scale = min(room.width / max(photo.width, 1), room.height / max(photo.height, 1)) * session.zoom
        let width = photo.width * scale, height = photo.height * scale
        return CGRect(
            x: (size.width - width) / 2 + session.pan.width, y: (size.height - height) / 2 + session.pan.height,
            width: width, height: height
        )
    }

    private func photo(_ edit: PhotoEdit, frame: CGRect) -> some View {
        let isSideways = !edit.quarterTurns.isMultiple(of: 2)
        let colored = session.isComparing ? nil : session.colored
        return (colored.map { Image(decorative: $0, scale: 1) } ?? Image(nsImage: image))
            .resizable()
            .frame(width: isSideways ? frame.height : frame.width, height: isSideways ? frame.width : frame.height)
            .rotationEffect(.degrees(Double(edit.quarterTurns) * 90))
            .scaleEffect(x: edit.isFlipped ? -1 : 1)
            .frame(width: frame.width, height: frame.height)
            .projectionEffect(projection(edit, in: frame.size))
            .rotationEffect(.degrees(edit.straighten))
            .position(x: frame.midX, y: frame.midY)
    }

    private func projection(_ edit: PhotoEdit, in size: CGSize) -> ProjectionTransform {
        var matrix = ProjectionTransform()
        guard let perspective = edit.perspective(in: size) else { return matrix }
        let center = perspective.center
        matrix.m11 = 1 + center.x * perspective.kx
        matrix.m21 = center.x * perspective.ky
        matrix.m31 = center.x * (perspective.w0 - 1)
        matrix.m12 = center.y * perspective.kx
        matrix.m22 = 1 + center.y * perspective.ky
        matrix.m32 = center.y * (perspective.w0 - 1)
        matrix.m13 = perspective.kx
        matrix.m23 = perspective.ky
        matrix.m33 = perspective.w0
        return matrix
    }

    @ViewBuilder
    private func vignette(_ amount: Double, in rect: CGRect) -> some View {
        if amount > 0 {
            let stops = (0...16).map { step in
                let distance = Double(step) / 16
                return Gradient.Stop(color: .black.opacity(PhotoColor.vignetteOpacity(at: distance, amount: amount)), location: distance)
            }
            EllipticalGradient(stops: stops, center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5.squareRoot())
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)
        }
    }

    private func cropFrame(_ rect: CGRect, in size: CGSize) -> some View {
        ZStack {
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(rect)
            }
            .fill(Color(nsColor: .windowBackgroundColor).opacity(drag == nil ? 0.78 : 0.55), style: FillStyle(eoFill: true))

            // The shadow is for the lines only; on the dimmed area it would show through as grey.
            Group {
                if drag != nil {
                    Path { path in
                        for step in 1...2 {
                            let x = rect.minX + rect.width * CGFloat(step) / 3, y = rect.minY + rect.height * CGFloat(step) / 3
                            path.move(to: CGPoint(x: x, y: rect.minY))
                            path.addLine(to: CGPoint(x: x, y: rect.maxY))
                            path.move(to: CGPoint(x: rect.minX, y: y))
                            path.addLine(to: CGPoint(x: rect.maxX, y: y))
                        }
                    }
                    .stroke(.white.opacity(0.6), lineWidth: 0.5)
                }

                Path(rect).stroke(.white, lineWidth: 1)
                corners(of: rect)
                    .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
            .shadow(color: .black.opacity(0.35), radius: 1)
        }
        .allowsHitTesting(false)
    }

    private func corners(of rect: CGRect) -> Path {
        let length = min(18, rect.width / 3, rect.height / 3)
        return Path { path in
            for (x, dx) in [(rect.minX, length), (rect.maxX, -length)] {
                for (y, dy) in [(rect.minY, length), (rect.maxY, -length)] {
                    path.move(to: CGPoint(x: x + dx, y: y))
                    path.addLine(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x, y: y + dy))
                }
            }
        }
    }

    // MARK: Dragging

    private func handle(at point: CGPoint, crop: CGRect) -> PhotoEdit.Handle? {
        guard !session.isComparing, !session.isSaving else { return nil }
        let reach: CGFloat = 14
        guard crop.insetBy(dx: -reach, dy: -reach).contains(point) else { return nil }
        // Keep the middle of a very small crop free for moving it.
        let insideX = min(reach, crop.width / 4), insideY = min(reach, crop.height / 4)
        let x = point.x < crop.minX + insideX ? -1 : point.x > crop.maxX - insideX ? 1 : 0
        let y = point.y < crop.minY + insideY ? -1 : point.y > crop.maxY - insideY ? 1 : 0
        return PhotoEdit.Handle(x: x, y: y)
    }

    private func pointerStyle(_ handle: PhotoEdit.Handle?) -> PointerStyle {
        guard let handle else { return .default }
        switch (handle.x, handle.y) {
        case (0, 0): return drag == nil && panStart == nil ? .grabIdle : .grabActive
        case (-1, -1): return .frameResize(position: .topLeading)
        case (1, -1): return .frameResize(position: .topTrailing)
        case (-1, 1): return .frameResize(position: .bottomLeading)
        case (1, 1): return .frameResize(position: .bottomTrailing)
        case (-1, _): return .frameResize(position: .leading)
        case (1, _): return .frameResize(position: .trailing)
        case (_, -1): return .frameResize(position: .top)
        default: return .frameResize(position: .bottom)
        }
    }

    private func cropDrag(cropRect: CGRect, crop: CGRect, frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if let panStart {
                    session.movePan(to: CGSize(width: panStart.width + value.translation.width, height: panStart.height + value.translation.height))
                    return
                }
                if drag == nil {
                    let handle = handle(at: value.startLocation, crop: cropRect)
                    // Zoomed in, dragging moves the view wherever it couldn't move the crop.
                    if session.zoom > 1, handle == nil || (handle == .move && crop.width > 0.999 && crop.height > 0.999) {
                        panStart = session.pan
                        return
                    }
                    guard let handle else { return }
                    session.beginChange()
                    drag = (handle, crop)
                }
                guard let drag else { return }
                let delta = CGSize(width: value.translation.width / frame.width, height: value.translation.height / frame.height)
                let ratio = session.lockedRatio, size = session.sourceSize
                // Holding Shift or Command moves the opposite side as well.
                let symmetric = !NSEvent.modifierFlags.isDisjoint(with: [.shift, .command])
                session.update {
                    $0.crop = $0.crop(drag.start, dragging: drag.handle, by: delta, ratio: ratio, symmetric: symmetric, in: size)
                }
            }
            .onEnded { _ in
                if drag != nil { session.endChange() }
                drag = nil
                panStart = nil
            }
    }
}
