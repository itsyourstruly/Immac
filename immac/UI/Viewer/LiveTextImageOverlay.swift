import SwiftUI
import AppKit
import VisionKit
import CoreGraphics

// MARK: - Universal SwiftUI Hero Source Tile Anchor (Memories, Places, etc.)

private final class HeroTileAnchorNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct HeroSourceTileAnchorRepresentable: NSViewRepresentable {
    let assetId: String
    let bridge: GridGeometryBridge

    final class Coordinator {
        var registeredAssetId: String?
        weak var registeredView: NSView?
        weak var bridge: GridGeometryBridge?

        deinit {
            if let id = registeredAssetId, let view = registeredView, let bridge {
                Task { @MainActor in
                    bridge.unregisterSwiftUITile(view, for: id)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = HeroTileAnchorNSView()
        context.coordinator.registeredAssetId = assetId
        context.coordinator.registeredView = view
        context.coordinator.bridge = bridge
        bridge.registerSwiftUITile(view, for: assetId)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coord = context.coordinator
        if coord.registeredAssetId != assetId {
            if let oldId = coord.registeredAssetId {
                bridge.unregisterSwiftUITile(nsView, for: oldId)
            }
            coord.registeredAssetId = assetId
        }
        coord.registeredView = nsView
        coord.bridge = bridge
        bridge.registerSwiftUITile(nsView, for: assetId)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let oldId = coordinator.registeredAssetId {
            coordinator.bridge?.unregisterSwiftUITile(nsView, for: oldId)
        }
        coordinator.registeredAssetId = nil
        coordinator.registeredView = nil
    }
}

extension View {
    /// Registers any SwiftUI thumbnail tile with `GridGeometryBridge` so opening and closing
    /// the Hero Media Viewer expands directly from and shrinks cleanly back into this tile,
    /// while hiding the tile during the transition.
    func heroSourceTile(assetId: String, bridge: GridGeometryBridge) -> some View {
        self
            .background(HeroSourceTileAnchorRepresentable(assetId: assetId, bridge: bridge))
            .opacity(bridge.hiddenHeroAssetId == assetId ? 0 : 1)
    }
}

// MARK: - Native macOS VisionKit Live Text Overlay

@MainActor
final class LiveTextController {
    weak var overlayView: ImageAnalysisOverlayView?

    var hasActiveTextSelection: Bool {
        overlayView?.hasActiveTextSelection ?? false
    }

    /// True whenever the cursor is currently displaying an I-beam over recognized text
    /// or text is actively highlighted.
    var isPointerOverText: Bool {
        NSCursor.current == NSCursor.iBeam || hasActiveTextSelection
    }

    /// Copies the currently highlighted Live Text via VisionKit's native responder action.
    /// Returns `true` if text was selected and handled.
    func copySelectedTextIfAny() -> Bool {
        guard let overlayView, overlayView.hasActiveTextSelection else { return false }
        if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) {
            return true
        }
        if NSApp.sendAction(#selector(NSText.copy(_:)), to: overlayView, from: nil) {
            return true
        }
        return false
    }

    func clearSelection() {
        overlayView?.selectableItemsHighlighted = false
        if let window = overlayView?.window, window.firstResponder === overlayView {
            window.makeFirstResponder(nil)
        }
    }
}

final class LiveTextContainerNSView: NSView {
    let overlayView = ImageAnalysisOverlayView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        overlayView.autoresizingMask = [.width, .height]
        overlayView.frame = bounds
        overlayView.preferredInteractionTypes = [.textSelection, .dataDetectors]
        overlayView.isSupplementaryInterfaceHidden = true
        overlayView.selectableItemsHighlighted = false
        addSubview(overlayView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        overlayView.frame = bounds
        overlayView.setContentsRectNeedsUpdate()
    }
}

/// Mounts macOS VisionKit's native `ImageAnalysisOverlayView` directly over the opened photo
/// for seamless Live Text cursor hover (I-beam), click-and-drag text highlighting, Look Up, and Copy.
struct LiveTextImageOverlay: NSViewRepresentable {
    let assetId: String
    let image: NSImage
    let imageQuality: Int
    let controller: LiveTextController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeNSView(context: Context) -> LiveTextContainerNSView {
        let container = LiveTextContainerNSView()
        container.overlayView.delegate = context.coordinator
        controller.overlayView = container.overlayView
        context.coordinator.scheduleAnalysisIfNeeded(
            for: container.overlayView,
            assetId: assetId,
            image: image,
            quality: imageQuality
        )
        return container
    }

    func updateNSView(_ nsView: LiveTextContainerNSView, context: Context) {
        controller.overlayView = nsView.overlayView
        nsView.overlayView.setContentsRectNeedsUpdate()
        context.coordinator.scheduleAnalysisIfNeeded(
            for: nsView.overlayView,
            assetId: assetId,
            image: image,
            quality: imageQuality
        )
    }

    static func dismantleNSView(_ nsView: LiveTextContainerNSView, coordinator: Coordinator) {
        coordinator.cancel()
        nsView.overlayView.analysis = nil
        if coordinator.controller.overlayView === nsView.overlayView {
            coordinator.controller.overlayView = nil
        }
    }

    @MainActor
    final class Coordinator: NSObject, ImageAnalysisOverlayViewDelegate {
        let controller: LiveTextController
        private let analyzer = ImageAnalyzer()
        private var analysisTask: Task<Void, Never>?
        private var analyzedAssetId: String?
        private var analyzedQuality: Int = -1

        init(controller: LiveTextController) {
            self.controller = controller
        }

        func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
            CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        func cancel() {
            analysisTask?.cancel()
            analysisTask = nil
        }

        func scheduleAnalysisIfNeeded(
            for overlayView: ImageAnalysisOverlayView,
            assetId: String,
            image: NSImage,
            quality: Int
        ) {
            guard ImageAnalyzer.isSupported else { return }

            // Avoid re-running analysis on SwiftUI redraws unless asset changed or image resolution upgraded
            if analyzedAssetId == assetId && analyzedQuality >= quality {
                return
            }

            if analyzedAssetId != assetId {
                overlayView.analysis = nil
            }
            analyzedAssetId = assetId
            analyzedQuality = quality

            analysisTask?.cancel()
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            let analyzer = self.analyzer

            analysisTask = Task { @MainActor [weak self, weak overlayView] in
                guard let self, let overlayView else { return }
                let config = ImageAnalyzer.Configuration([.text])
                do {
                    let analysis: ImageAnalysis
                    if let cgImage {
                        analysis = try await analyzer.analyze(cgImage, orientation: .up, configuration: config)
                    } else {
                        analysis = try await analyzer.analyze(image, orientation: .up, configuration: config)
                    }
                    guard !Task.isCancelled, self.analyzedAssetId == assetId else { return }
                    overlayView.analysis = analysis
                    overlayView.setContentsRectNeedsUpdate()
                } catch {
                    // Ignore cancellations or unsupported image errors gracefully
                }
            }
        }
    }
}
