import SwiftUI
import CoreGraphics

struct DateScrollbarOverlay: View {
    let monthMarkers: [LayoutMonthMarker]
    let totalHeight: CGFloat
    let viewportHeight: CGFloat
    @Binding var currentScrollY: CGFloat
    let isScrolling: Bool
    let onJumpToY: (CGFloat) -> Void

    @State private var isDragging: Bool = false
    @State private var isHoveringTrack: Bool = false
    @State private var dragFraction: CGFloat = 0

    private var maxScrollY: CGFloat {
        max(1, totalHeight - viewportHeight)
    }

    private var currentFraction: CGFloat {
        isDragging ? dragFraction : min(max(currentScrollY / maxScrollY, 0), 1)
    }

    private var activeMarkerTitle: String {
        let targetY = currentFraction * maxScrollY
        var low = 0
        var high = monthMarkers.count - 1
        var best = 0
        while low <= high {
            let mid = (low + high) / 2
            if monthMarkers[mid].offsetY <= targetY + 40 {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return monthMarkers.indices.contains(best) ? monthMarkers[best].title : ""
    }

    private var showCapsule: Bool {
        !monthMarkers.isEmpty
    }

    var body: some View {
        GeometryReader { geo in
            let trackHeight = max(80, geo.size.height - 28)
            let knobY = 14 + currentFraction * (trackHeight - 36)

            HStack(spacing: 8) {
                Spacer()

                if AppSettings.shared.showDateOnScrollbar && showCapsule && !activeMarkerTitle.isEmpty {
                    Text(activeMarkerTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .glassEffect(.regular, in: Capsule())
                        .offset(y: knobY + 18 - geo.size.height / 2)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        .allowsHitTesting(false)
                }

                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(isHoveringTrack || isDragging ? 0.14 : 0.0))
                        .frame(width: isHoveringTrack || isDragging ? 10 : 6, height: trackHeight)
                        .padding(.vertical, 14)

                    // Subtle month tick marks when hovering/dragging
                    if isHoveringTrack || isDragging {
                        let sampled = sampledMarkers(maxCount: 16)
                        ForEach(sampled) { marker in
                            let f = min(max(marker.offsetY / maxScrollY, 0), 1)
                            Circle()
                                .fill(Color.primary.opacity(0.35))
                                .frame(width: 3, height: 3)
                                .offset(y: 14 + f * (trackHeight - 3))
                        }
                    }

                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(isDragging ? 0.72 : (isHoveringTrack || isScrolling ? 0.50 : 0.30)))
                        .frame(width: isHoveringTrack || isDragging ? 8 : 5, height: 36)
                        .offset(y: knobY)
                }
                .frame(width: 22)
                .contentShape(Rectangle())
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isHoveringTrack = hovering
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                withAnimation(.easeOut(duration: 0.12)) {
                                    isDragging = true
                                }
                            }
                            let clamped = min(max((value.location.y - 14) / max(trackHeight - 36, 1), 0), 1)
                            dragFraction = clamped
                            onJumpToY(clamped * maxScrollY)
                        }
                        .onEnded { _ in
                            withAnimation(.easeOut(duration: 0.2)) {
                                isDragging = false
                            }
                        }
                )
            }
            .padding(.trailing, 2)
        }
        .animation(.easeInOut(duration: 0.18), value: showCapsule)
        .allowsHitTesting(totalHeight > viewportHeight + 20)
    }

    private func sampledMarkers(maxCount: Int) -> [LayoutMonthMarker] {
        guard monthMarkers.count > maxCount else { return monthMarkers }
        let step = Double(monthMarkers.count - 1) / Double(max(1, maxCount - 1))
        return (0..<maxCount).map { i in
            monthMarkers[min(monthMarkers.count - 1, Int((Double(i) * step).rounded()))]
        }
    }
}
