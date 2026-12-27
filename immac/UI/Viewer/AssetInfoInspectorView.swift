import SwiftUI
import MapKit

struct AssetInfoInspectorView: View {
    let asset: AssetRecord
    @Bindable var appState: AppState

    /// The toolbar's height when the first row lies next to it, at the very top of the window.
    var titlebarHeight: CGFloat?

    @State private var detailedDTO: AssetResponseDTO?
    @State private var people: [PersonDTO] = []
    @State private var hasOpened = false
    @State private var descriptionText: String = ""
    @State private var latitudeText: String = ""
    @State private var longitudeText: String = ""
    @State private var rating: Int = 0
    @State private var captureDate: Date = Date()
    /// Values last loaded from or saved to the server, so Save sends only what was edited.
    @State private var savedFields: EditableFields?
    @State private var isSaving: Bool = false
    @State private var isLoading: Bool = true
    @State private var saveMessage: String?
    @State private var isEditingLocation = false

    var body: some View {
        VStack(spacing: 0) {
            header
            details
        }
    }

    private var header: some View {
        HStack {
            Text("Info")
                .font(.headline)
                .allowsHitTesting(false)
            Spacer()
            Button {
                withAnimation(.spring(duration: 0.22, bounce: 0.0)) {
                    appState.showInspector = false
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            // A plain one would leave its clicks to the drag area behind it
            .buttonStyle(.borderless)
            .help("Close Info (I)")
            .accessibilityLabel("Close Info")
        }
        .sidePanelHeader(titlebarHeight: titlebarHeight)
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // File summary
                VStack(alignment: .leading, spacing: 4) {
                    Text(detailedDTO?.originalFileName ?? asset.originalFileName ?? asset.id)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        Text("\(detailedDTO?.exifInfo?.exifImageWidth ?? asset.width) × \(detailedDTO?.exifInfo?.exifImageHeight ?? asset.height)")
                        if let sizeBytes = detailedDTO?.exifInfo?.fileSizeInByte ?? asset.fileSizeInByte {
                            Text("•")
                            Text(ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                Divider()

                // Editable Metadata
                VStack(alignment: .leading, spacing: 10) {
                    Text("Details")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextField("Add a description…", text: $descriptionText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(2...5)
                        .padding(8)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Captured")
                            .foregroundStyle(.secondary)
                        DatePicker("Captured", selection: $captureDate, displayedComponents: [.date, .hourAndMinute])
                            .labelsHidden()
                    }
                    .font(.caption)

                    HStack {
                        Text("Rating")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 3) {
                            ForEach(1...5, id: \.self) { star in
                                Image(systemName: star <= rating ? "star.fill" : "star")
                                    .font(.caption)
                                    .foregroundStyle(star <= rating ? .yellow : .secondary)
                                    .onTapGesture {
                                        rating = (rating == star) ? 0 : star
                                    }
                            }
                        }
                    }

                    HStack {
                        Text("Location")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(locationTitle ?? (latitudeText.isEmpty ? "None" : "Unnamed Place"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if appState.capabilities.canUpdate {
                            Button { isEditingLocation.toggle() } label: {
                                Image(systemName: "pencil")
                                    .foregroundStyle(isEditingLocation ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            }
                            .buttonStyle(.plain)
                            .help("Edit Location")
                        }
                    }
                    .font(.caption)

                    if isEditingLocation {
                        HStack(spacing: 8) {
                            coordinateField("Latitude", $latitudeText)
                            coordinateField("Longitude", $longitudeText)
                        }
                    }

                    if appState.capabilities.canUpdate, hasChanges || isSaving || saveMessage != nil {
                        HStack {
                            if hasChanges || isSaving {
                                Button(isSaving ? "Saving…" : "Save Changes") {
                                    Task { await saveChanges() }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(isSaving)
                            }

                            if let saveMessage, !(hasChanges && saveMessage == "Saved") {
                                Text(saveMessage)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Mini MapKit Pin
                if let lat = Double(latitudeText), let lon = Double(longitudeText),
                   (-90...90).contains(lat), (-180...180).contains(lon) {
                    Divider()
                    let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                    VStack(alignment: .leading, spacing: 6) {
                        Map(initialPosition: .region(MKCoordinateRegion(
                            center: coord,
                            span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
                        ))) {
                            Marker(locationTitle ?? "Photo", coordinate: coord)
                        }
                        .frame(height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }

                // Camera / EXIF
                if hasCameraInfo {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Camera & Exposure")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        let exif = detailedDTO?.exifInfo
                        if let make = exif?.make ?? asset.cameraMake, let model = exif?.model ?? asset.cameraModel {
                            infoRow("Camera", "\(make) \(model)")
                        } else if let model = exif?.model ?? asset.cameraModel {
                            infoRow("Camera", model)
                        }
                        if let lens = exif?.lensModel ?? asset.lensModel {
                            infoRow("Lens", lens)
                        }
                        if let fl = exif?.focalLength ?? asset.focalLength {
                            infoRow("Focal Length", String(format: "%.0f mm", fl))
                        }
                        if let fn = exif?.fNumber ?? asset.fNumber {
                            infoRow("Aperture", String(format: "ƒ/%.1f", fn))
                        }
                        if let exp = exif?.exposureTime ?? asset.exposureTime {
                            infoRow("Shutter", "\(exp)s")
                        }
                        if let iso = exif?.iso ?? asset.iso {
                            infoRow("ISO", "\(iso)")
                        }
                    }
                }

                // Detected Faces
                if !people.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("People")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(people) { person in
                                    VStack(spacing: 4) {
                                        PersonThumbnailCircle(
                                            personId: person.id,
                                            imageCache: appState.imageCache,
                                            size: 40
                                        )
                                        Text(person.name.isEmpty ? "Unnamed" : person.name)
                                            .font(.caption2)
                                            .lineLimit(1)
                                    }
                                    .frame(width: 52)
                                }
                            }
                        }
                    }
                }

                // Tags
                if let tags = detailedDTO?.tags, !tags.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Tags")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        FlowChipsWrap(items: tags.map(\.name))
                    }
                }

                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(16)
        }
        .task(id: asset.id) {
            showKnownDetails()
            // While flipping through photos, only the one the person stops at is asked for
            if hasOpened {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            hasOpened = true
            let id = asset.id
            await appState.loadAndFollow(showsUnseen: true) { changes in
                changes.updated.contains(id) || changes.assets[id] != nil || changes.hasDetails || changes.hasPeople
            } load: { isQuiet in
                try await loadDetails(isQuiet: isQuiet)
            }
        }
    }

    private var hasCameraInfo: Bool {
        let e = detailedDTO?.exifInfo
        return (e?.make ?? asset.cameraMake) != nil
            || (e?.model ?? asset.cameraModel) != nil
            || (e?.lensModel ?? asset.lensModel) != nil
            || (e?.fNumber ?? asset.fNumber) != nil
            || (e?.iso ?? asset.iso) != nil
    }

    private var locationTitle: String? {
        let city = detailedDTO?.exifInfo?.city ?? asset.city
        let country = detailedDTO?.exifInfo?.country ?? asset.country
        let parts = [city, country].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }

    private struct EditableFields: Equatable {
        var description: String
        var latitudeText: String
        var longitudeText: String
        var rating: Int
        var captureDate: Date
    }

    private var currentFields: EditableFields {
        EditableFields(
            description: descriptionText,
            latitudeText: latitudeText,
            longitudeText: longitudeText,
            rating: rating,
            captureDate: captureDate
        )
    }

    private var hasChanges: Bool { savedFields.map { $0 != currentFields } ?? false }

    private func coordinateField(_ title: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text(""))
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
        }
    }

    /// What the library already has, until the server's answer adds the rest.
    private func showKnownDetails() {
        isLoading = true
        isEditingLocation = false
        saveMessage = nil
        detailedDTO = nil
        people = []
        descriptionText = asset.description ?? ""
        rating = asset.rating ?? 0
        latitudeText = asset.latitude.map { String(format: "%.6f", $0) } ?? ""
        longitudeText = asset.longitude.map { String(format: "%.6f", $0) } ?? ""
        captureDate = MediaFormatting.parseISODate(asset.localDateTime) ?? Date()
        savedFields = currentFields
    }

    /// Fields the person has changed but not saved stay as they are.
    private func loadDetails(isQuiet: Bool) async throws {
        guard !isSaving else { return }
        let id = asset.id
        defer { if !Task.isCancelled { isLoading = false } }
        let dto = try await appState.apiClient.fetchAsset(id: id)
        // Older servers may leave people out
        var known = dto.people
        if known == nil { known = (try? await appState.apiClient.fetchFaces(assetId: id))?.compactMap(\.person) }
        guard !Task.isCancelled, !isSaving, asset.id == id else { return }

        let saved = savedFields ?? currentFields
        var latest = saved
        if let exif = dto.exifInfo {
            latest.description = exif.description ?? ""
            latest.rating = exif.rating ?? 0
            latest.latitudeText = exif.latitude.map { String(format: "%.6f", $0) } ?? ""
            latest.longitudeText = exif.longitude.map { String(format: "%.6f", $0) } ?? ""
        }
        if let date = MediaFormatting.parseISODate(dto.exifInfo?.dateTimeOriginal ?? dto.localDateTime) { latest.captureDate = date }
        if descriptionText == saved.description { descriptionText = latest.description }
        if rating == saved.rating { rating = latest.rating }
        if latitudeText == saved.latitudeText, longitudeText == saved.longitudeText {
            latitudeText = latest.latitudeText
            longitudeText = latest.longitudeText
        }
        if captureDate == saved.captureDate { captureDate = latest.captureDate }
        savedFields = latest

        if detailedDTO != dto {
            detailedDTO = dto
            appState.updateAssetRecordLocally(AssetRecord(from: dto))
        }
        if let known {
            var seen = Set<String>()
            people = known.filter { $0.isHidden != true && seen.insert($0.id).inserted }
        }
    }

    private func saveChanges() async {
        isSaving = true
        saveMessage = nil
        defer { isSaving = false }

        let edited = currentFields
        // Another photo may be open by the time this one is saved
        let before = detailedDTO.flatMap { $0.id == asset.id ? $0 : nil }
        var update = AssetUpdateRequest()
        if edited.description != savedFields?.description { update.description = edited.description }
        if edited.captureDate != savedFields?.captureDate {
            update.dateTimeOriginal = MediaFormatting.isoStandard.string(from: edited.captureDate)
        }
        if edited.latitudeText != savedFields?.latitudeText || edited.longitudeText != savedFields?.longitudeText {
            // Immich only accepts the two together.
            guard let lat = Double(edited.latitudeText), let lon = Double(edited.longitudeText) else {
                saveMessage = "Enter both latitude and longitude"
                return
            }
            update.latitude = lat
            update.longitude = lon
        }
        if edited.rating != savedFields?.rating { update.rating = edited.rating }
        do {
            let updated = try await appState.apiClient.updateAsset(id: asset.id, update: update)
            appState.offerUndo(of: update, before: before)
            detailedDTO = updated
            savedFields = edited
            appState.updateAssetRecordLocally(AssetRecord(from: updated))
            saveMessage = "Saved"
            isEditingLocation = false
        } catch {
            saveMessage = "Error"
            appState.showToast("Couldn't save the changes: \(error.localizedDescription)")
        }
    }
}

struct PersonThumbnailCircle: View {
    let personId: String
    let imageCache: ImageCacheManager
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(Color.primary.opacity(0.12))
                    .overlay {
                        Image(systemName: "person.fill")
                            .font(.system(size: size * 0.42))
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: personId) {
            if let loaded = try? await imageCache.loadImage(
                assetId: personId,
                variant: .person,
                thumbhash: nil,
                maxPixelSize: Int(size * 2)
            ) {
                self.image = loaded
            }
        }
    }
}

struct FlowChipsWrap: View {
    let items: [String]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items, id: \.self) { item in
                    Text(item)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.1), in: Capsule())
                }
            }
        }
    }
}
