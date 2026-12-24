import SwiftUI
import MapKit
import CoreLocation

struct PlacesMapView: View {
    @Bindable var appState: AppState
    @State private var loadedMarkers: [MapMarkerDTO] = []
    private var markers: [MapMarkerDTO] { loadedMarkers.filter { appState.isCurrent($0.id) } }
    @State private var selectedMarker: MapMarkerDTO?
    @State private var previewImage: NSImage?
    @State private var position: MapCameraPosition = .automatic
    @State private var isLoading = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Map(position: $position) {
                ForEach(markers.prefix(1500)) { marker in
                    Annotation(
                        marker.city ?? "",
                        coordinate: CLLocationCoordinate2D(latitude: marker.lat, longitude: marker.lon)
                    ) {
                        Button {
                            selectedMarker = marker
                        } label: {
                            Circle()
                                .fill(selectedMarker?.id == marker.id ? Color.red : Color.accentColor)
                                .frame(width: selectedMarker?.id == marker.id ? 14 : 10, height: selectedMarker?.id == marker.id ? 14 : 10)
                                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                                .shadow(radius: 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .mapControls {
                MapCompass()
                MapZoomStepper()
                MapScaleView()
            }

            if isLoading {
                ProgressView("Loading locations…")
                    .padding(12)
                    .background(.regularMaterial, in: Capsule())
                    .padding(18)
            }

            if let marker = selectedMarker, appState.isCurrent(marker.id) {
                HStack(spacing: 12) {
                    Group {
                        if let previewImage {
                            Image(nsImage: previewImage)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Rectangle().fill(Color.primary.opacity(0.1))
                        }
                    }
                    .frame(width: 68, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .heroSourceTile(assetId: marker.id, bridge: appState.gridBridge)

                    VStack(alignment: .leading, spacing: 4) {
                        Text([marker.city, marker.country].compactMap { $0 }.joined(separator: ", ").isEmpty ? "Pinned Location" : [marker.city, marker.country].compactMap { $0 }.joined(separator: ", "))
                            .font(.subheadline.weight(.semibold))
                        Text(String(format: "%.4f, %.4f", marker.lat, marker.lon))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Button("Open") {
                                Task {
                                    if let dto = try? await appState.apiClient.fetchAsset(id: marker.id) {
                                        let rect = appState.gridBridge.rectForAsset(dto.id, includeSelectionZoom: false)
                                        appState.openViewer(assets: [AssetRecord(from: dto)], selectedAssetId: dto.id, sourceRect: rect)
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Close") {
                                selectedMarker = nil
                                previewImage = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                .padding(18)
                .task(id: marker.id) {
                    previewImage = try? await appState.imageCache.loadImage(
                        assetId: marker.id,
                        variant: .thumbnail,
                        thumbhash: nil,
                        maxPixelSize: 200
                    )
                }
            }
        }
        .task {
            isLoading = true
            await appState.loadAndFollow { changes in
                changes.hasDetails || !changes.added.isEmpty || !changes.restored.isEmpty
            } load: { _ in
                defer { isLoading = false }
                let fetched = try await appState.apiClient.fetchMapMarkers()
                if fetched != loadedMarkers { loadedMarkers = fetched }
            }
        }
    }
}
