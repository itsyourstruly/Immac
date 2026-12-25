import SwiftUI

/// Takes the strokes painted over blemishes, and shows the brush.
struct PhotoRepairBrush: View {
    let session: PhotoEditSession
    /// Where the turned photo is drawn.
    let frame: CGRect

    @State private var pointer: CGPoint?
    /// Places on the original, as fractions.
    @State private var stroke: [CGPoint] = []
    @State private var isPicking = false

    var body: some View {
        ZStack {
            Color.clear
            Canvas { context, _ in
                for pending in session.pendingStrokes { paint(pending.points, radius: pending.radius * longSide, in: context) }
                if !stroke.isEmpty { paint(stroke, radius: session.brushSize / 2, in: context) }
                if let source = shownSource { mark(source, in: context) }
                if let pointer {
                    let circle = Path(ellipseIn: CGRect(origin: pointer, size: .zero).insetBy(dx: -session.brushSize / 2, dy: -session.brushSize / 2))
                    context.stroke(circle, with: .color(.black.opacity(0.5)), lineWidth: 2.5)
                    context.stroke(circle, with: .color(.white), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case let .active(point) = phase { pointer = point } else { pointer = nil }
        }
        .pointerStyle(.rectSelection)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !session.isSaving, !isPicking else { return }
                    pointer = value.location
                    if stroke.isEmpty {
                        guard frame.contains(value.startLocation) else { return }
                        if NSEvent.modifierFlags.contains(.option) {
                            isPicking = true
                            session.repairSource = original(value.startLocation)
                            return
                        }
                        stroke = [original(value.startLocation)]
                    }
                    if value.location != value.startLocation { stroke.append(original(value.location)) }
                }
                .onEnded { _ in
                    if !stroke.isEmpty { session.repair(stroke, radius: session.brushSize / 2 / max(longSide, 1)) }
                    stroke = []
                    isPicking = false
                }
        )
        .accessibilityLabel("Repair")
    }

    private var longSide: CGFloat { max(frame.width, frame.height) }

    /// Follows the brush while painting.
    private var shownSource: CGPoint? {
        guard let source = session.repairSource else { return nil }
        guard let first = stroke.first, let last = stroke.last else { return source }
        return CGPoint(x: source.x + last.x - first.x, y: source.y + last.y - first.y)
    }

    private func original(_ point: CGPoint) -> CGPoint {
        let spot = CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
        let place = session.edit.sourcePoint(at: spot, of: session.sourceSize)
        return CGPoint(x: min(max(place.x, 0), 1), y: min(max(place.y, 0), 1))
    }

    private func shown(_ place: CGPoint) -> CGPoint {
        let spot = session.edit.framePoint(of: place, in: session.sourceSize)
        return CGPoint(x: frame.minX + spot.x * frame.width, y: frame.minY + spot.y * frame.height)
    }

    private func paint(_ points: [CGPoint], radius: CGFloat, in context: GraphicsContext) {
        var path = Path()
        path.addLines(points.map(shown))
        if points.count == 1 { path.addLine(to: shown(points[0])) }
        context.stroke(path, with: .color(.white.opacity(0.45)), style: StrokeStyle(lineWidth: radius * 2, lineCap: .round, lineJoin: .round))
    }

    private func mark(_ place: CGPoint, in context: GraphicsContext) {
        let center = shown(place)
        var cross = Path()
        cross.move(to: CGPoint(x: center.x - 7, y: center.y))
        cross.addLine(to: CGPoint(x: center.x + 7, y: center.y))
        cross.move(to: CGPoint(x: center.x, y: center.y - 7))
        cross.addLine(to: CGPoint(x: center.x, y: center.y + 7))
        context.stroke(cross, with: .color(.black.opacity(0.5)), lineWidth: 3)
        context.stroke(cross, with: .color(.white), lineWidth: 1.5)
    }
}
