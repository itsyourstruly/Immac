import Foundation
import SwiftUI
import AVFoundation

extension AppState {
    /// Whether the open item can be edited: your own photos and videos, outside Trash and the Locked Folder.
    func canEditPhoto(_ asset: AssetRecord) -> Bool { editingObstacle(for: asset) == nil }

    /// Why a photo or video can't be edited, or `nil` when it can.
    func editingObstacle(for asset: AssetRecord) -> String? {
        let myId = currentUser?.id ?? credentials?.userId
        let fileType = (asset.originalFileName as NSString?)?.pathExtension.lowercased() ?? ""
        if asset.isTrashed { return "Can't edit items in the Trash" }
        if asset.visibility == AssetDestination.locked.rawValue { return "Can't edit items in the Locked Folder" }
        if let ownerId = asset.ownerId, let myId, ownerId != myId { return "Can't edit someone else's items" }
        if ["gif", "svg"].contains(fileType) { return "Can't edit \(fileType.uppercased()) files" }
        if !(capabilities.canUpdate && capabilities.canUpload && capabilities.canDownload) { return "Your API key doesn't allow editing" }
        return nil
    }

    func togglePhotoEditor() {
        if photoEditor != nil {
            guard showInspector else { return cancelPhotoEdit() }
            // Back from the info panel to the editing tools
            return withAnimation(.spring(duration: 0.25, bounce: 0.0)) { showInspector = false }
        }
        guard heroPhase == .open, let asset = currentViewerAsset, canEditPhoto(asset) else { return }
        let session = PhotoEditSession(asset: asset)
        withAnimation(.spring(duration: 0.32, bounce: 0.0), completionCriteria: .logicallyComplete) {
            showInspector = false
            photoEditor = session
        } completion: {
            session.didMoveAside()
        }
        Task { await session.load(from: apiClient) }
    }

    /// Closes the editor, asking first when there are unsaved changes.
    func cancelPhotoEdit(closingViewer: Bool = false) {
        guard let session = photoEditor, !session.isSaving else { return }
        session.closesViewerAfterDiscard = closingViewer
        showInspector = false
        if session.hasChanges {
            session.isConfirmingDiscard = true
        } else {
            discardPhotoEdit()
        }
    }

    func discardPhotoEdit() {
        let closesViewer = photoEditor?.closesViewerAfterDiscard ?? false
        withAnimation(.spring(duration: 0.25, bounce: 0.0)) { photoEditor = nil }
        if closesViewer { dismissViewer() } else { photoEditEnded() }
    }

    /// Save keeps one item in the library: Immich's own edit where it can do the job, otherwise a
    /// new file stacked over the original. A copy is always a separate item.
    func savePhotoEdit(asCopy: Bool) async {
        guard let session = photoEditor, session.isReady, session.hasChanges, !session.isSaving else { return }
        session.savingMessage = "Saving…"
        defer { session.savingMessage = nil }
        await session.finishMarkup()
        await session.finishRepairs()
        do {
            if session.asset.isVideo { return try await saveVideo(session, asCopy: asCopy) }
            if !asCopy, try await saveInImmich(session) { return }
            try await saveAsNewFile(session, asCopy: asCopy)
        } catch {
            showToast("Couldn't save the edit: \(error.localizedDescription)", duration: 6)
        }
    }

    /// Returns false when the edit needs a new file instead.
    private func saveInImmich(_ session: PhotoEditSession) async throws -> Bool {
        let asset = session.asset
        guard asset.livePhotoVideoId == nil, let edits = session.edit.immichEdits(for: session.sourceSize) else { return false }
        let previous = try? await apiClient.fetchAssetEdits(id: asset.id)
        do {
            try await send(edits, for: asset.id)
        } catch ImmichAPIError.httpError(statusCode: 400, _) {
            return false // Immich refuses some photos, such as panoramas
        } catch ImmichAPIError.notFound {
            return false // Older servers can't edit
        }

        // Immich makes the new preview in the background.
        session.savingMessage = "Updating the preview…"
        let updated = await newPreview(than: asset)
        finishPhotoEdit(session, showing: updated)
        let undo = previous.map { previous in
            UndoStep(title: "Photo Edit") { [self] in try await revertEdit(of: asset.id, to: previous) }
        }
        lastUndo = nil
        showToast(updated != nil ? "Saved" : "Saved. Immich is still updating the preview.", icon: "slider.horizontal.3", undo: undo)
        await performDeltaSync()
        return true
    }

    private func send(_ edits: [AssetEditDTO], for id: String) async throws {
        if edits.isEmpty {
            try await apiClient.removeAssetEdits(id: id)
        } else {
            try await apiClient.setAssetEdits(id: id, edits: edits)
        }
    }

    /// Waits for Immich to have made a new preview, and loads it.
    private func newPreview(than asset: AssetRecord) async -> AssetRecord? {
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(500))
            guard let dto = try? await apiClient.fetchAsset(id: asset.id) else { continue }
            let record = AssetRecord(from: dto)
            if record.thumbhash != asset.thumbhash || record.width != asset.width || record.height != asset.height {
                _ = try? await imageCache.loadImage(assetId: record.id, variant: .preview, thumbhash: record.thumbhash, maxPixelSize: 1800)
                return record
            }
        }
        return nil
    }

    private func revertEdit(of id: String, to edits: [AssetEditDTO]) async throws -> String {
        guard photoEditor?.asset.id != id else { throw UndoProblem(errorDescription: "Close the editor first.") }
        let edited = AssetRecord(from: try await apiClient.fetchAsset(id: id))
        try await send(edits, for: id)
        let reverted = await newPreview(than: edited)
        if let reverted {
            updateAssetRecordLocally(reverted)
            if currentViewerAsset?.id == id { viewerContentRevision += 1 }
        }
        await performDeltaSync()
        return reverted != nil ? "Undid the edit" : "Undid the edit. Immich is still updating the preview."
    }

    private func saveAsNewFile(_ session: PhotoEditSession, asCopy: Bool) async throws {
        let asset = session.asset
        guard let data = session.originalData else { return }
        let edit = session.edit, subjects = session.subjects
        let name = asset.originalFileName ?? "\(asset.id).jpg"
        let output = try await PhotoExporter.export(data, edit: edit, subjects: subjects, fileName: name)

        session.savingMessage = "Uploading…"
        let newId = try await uploadManager.uploadEditedPhoto(
            output.data, fileName: output.fileName, createdAt: captureTime(of: asset).date, visibility: asset.visibility
        )
        try await addEditedFile(
            newId, to: session, preview: output.data, size: PhotoExporter.uprightSize(of: output.data), asCopy: asCopy
        )
    }

    private func saveVideo(_ session: PhotoEditSession, asCopy: Bool) async throws {
        let asset = session.asset, edit = session.edit, capture = captureTime(of: asset)
        session.video?.pause()
        let name = (asset.originalFileName ?? "\(asset.id).mov") as NSString
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("immac-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        session.savingMessage = "Downloading the original…"
        let fileExtension = name.pathExtension.isEmpty ? "mov" : name.pathExtension
        let original = try await apiClient.downloadOriginalToFile(
            assetId: asset.id, destinationURL: folder.appendingPathComponent("original.\(fileExtension)")
        )

        session.savingMessage = "Making the video…"
        let edited = folder.appendingPathComponent("\(name.deletingPathExtension)_edited.mov")
        let size = try await VideoExporter.export(AVURLAsset(url: original), edit: edit, capture: capture, to: edited) { fraction in
            Task { @MainActor in
                if session.savingMessage?.hasPrefix("Making") == true { session.savingMessage = "Making the video… \(Int(fraction * 100))%" }
            }
        }

        session.savingMessage = "Uploading…"
        let newId = try await uploadManager.uploadEditedFile(edited, createdAt: capture.date, visibility: asset.visibility) { fraction in
            if session.savingMessage?.hasPrefix("Uploading") == true { session.savingMessage = "Uploading… \(Int(fraction * 100))%" }
        }
        let firstFrame = try? await VideoExporter.frame(of: AVURLAsset(url: edited), at: 0, edit: PhotoEdit(), capture: capture)
        try await addEditedFile(newId, to: session, preview: firstFrame, size: size, asCopy: asCopy)
    }

    /// Adds the frame shown in the video editor to the library as a photo of its own.
    func saveVideoFrame() async {
        guard let session = photoEditor, let video = session.video, let original = session.originalVideo, !session.isSavingFrame else { return }
        video.pause()
        session.isSavingFrame = true
        defer { session.isSavingFrame = false }
        do {
            let asset = session.asset, time = min(video.currentTime, max(0, video.duration - 0.05)), start = captureTime(of: asset)
            let capture = VideoExporter.Capture(date: start.date.addingTimeInterval(time), secondsFromGMT: start.secondsFromGMT)
            let data = try await VideoExporter.frame(of: original, at: time, edit: session.edit, capture: capture)
            let name = ((asset.originalFileName ?? asset.id) as NSString).deletingPathExtension
            let newId = try await uploadManager.uploadEditedPhoto(
                data, fileName: "\(name)_frame.jpg", createdAt: capture.date, visibility: asset.visibility
            )
            showToast("Frame saved to your library", icon: "photo", actions: [showPhotoAction([newId])])
            await performDeltaSync()
        } catch {
            showToast("Couldn't save the frame: \(error.localizedDescription)", duration: 6)
        }
    }

    /// When a photo or video was taken, with its time zone. Immich keeps the local time as if it were UTC.
    private func captureTime(of asset: AssetRecord) -> VideoExporter.Capture {
        // It may have been changed in the info panel since the editor was opened
        let asset = viewerAssets.first { $0.id == asset.id } ?? asset
        let local = MediaFormatting.parseISODate(asset.localDateTime)
        let date = MediaFormatting.parseISODate(asset.fileCreatedAt) ?? local ?? Date()
        let offset = Int(((local ?? date).timeIntervalSince(date) / 900).rounded()) * 900
        return VideoExporter.Capture(date: date, secondsFromGMT: abs(offset) <= 14 * 3600 ? offset : 0)
    }

    /// Gives an uploaded edit the original's place: its albums, favorite, stack and spot in the viewer.
    /// `preview` is shown until Immich has made its own.
    private func addEditedFile(_ newId: String, to session: PhotoEditSession, preview: Data?, size: CGSize?, asCopy: Bool) async throws {
        let asset = session.asset

        // Making the same edit again gives the same file, and Immich answers with the one it has, even from the Trash.
        if (try? await apiClient.fetchAsset(id: newId))?.isTrashed == true {
            try await apiClient.restoreTrashAssets(ids: [newId])
        }

        // The new file is safely in Immich from here on, so later steps report problems instead of stopping.
        var problem: String?
        do {
            try await apiClient.copyAssetDetails(from: asset.id, to: newId, includingFavoriteAndLinks: !asCopy)
        } catch {
            problem = "its albums couldn't be copied"
        }
        if !asCopy {
            do {
                var ids = [newId, asset.id]
                if let stackId = asset.stackId, let stack = try? await apiClient.fetchStack(id: stackId) {
                    ids += stack.assets.map(\.id).filter { !ids.contains($0) }
                }
                try await apiClient.createStack(assetIds: ids)
            } catch {
                problem = "it couldn't be stacked with the original"
            }
        }

        if let dto = try? await apiClient.fetchAsset(id: newId) {
            var record = AssetRecord(from: dto)
            if record.width <= 4, let size {
                record.width = Int(size.width)
                record.height = Int(size.height)
            }
            // Immich has no preview yet, so show the file that was just made.
            if let preview {
                await imageCache.storeRawData(preview, assetId: newId, variant: .preview, thumbhash: record.thumbhash)
                await imageCache.storeRawData(preview, assetId: newId, variant: .thumbnail, thumbhash: record.thumbhash)
            }
            _ = try? await imageCache.loadImage(assetId: newId, variant: .preview, thumbhash: record.thumbhash, maxPixelSize: 1800)
            finishPhotoEdit(session, showing: asCopy ? nil : record)
        } else {
            finishPhotoEdit(session, showing: nil)
        }
        lastUndo = nil
        if let problem {
            showToast("The edit was saved, but \(problem).", duration: 6)
        } else {
            showToast(
                asCopy ? "Saved as a copy" : "Saved. The original is stacked under it.", icon: "slider.horizontal.3",
                actions: asCopy ? [showPhotoAction([newId])] : []
            )
        }
        await performDeltaSync()
    }

    private func finishPhotoEdit(_ session: PhotoEditSession, showing record: AssetRecord?) {
        guard photoEditor === session else { return }
        if let record, viewerAssets.indices.contains(viewerCurrentIndex) {
            viewerAssets[viewerCurrentIndex] = record
            if record.id == session.asset.id { updateAssetRecordLocally(record) }
            viewerContentRevision += 1
        }
        withAnimation(.spring(duration: 0.25, bounce: 0.0)) { photoEditor = nil }
        photoEditEnded()
    }
}
