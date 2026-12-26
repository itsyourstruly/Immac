import AVFoundation
import CoreImage
import Foundation
import ImageIO

/// The time and sound part of a video edit.
struct VideoClip: Equatable, Sendable {
    /// Seconds from the start of the original.
    var start: Double = 0
    /// Nil keeps everything up to the end.
    var end: Double?
    /// 2 plays twice as fast.
    var speed: Double = 1
    /// 0 to 100.
    var volume: Double = 100

    static let shortest = 0.5
    static let speeds = [0.25, 0.5, 1, 1.5, 2, 4]

    func range(in duration: Double) -> ClosedRange<Double> {
        let last = min(end ?? duration, duration)
        return min(start, last)...last
    }

    /// Moves the start, keeping a little of the video.
    mutating func trimStart(to time: Double, in duration: Double) {
        start = max(0, min(time, range(in: duration).upperBound - min(Self.shortest, duration)))
    }

    mutating func trimEnd(to time: Double, in duration: Double) {
        let last = min(duration, max(time, start + min(Self.shortest, duration)))
        end = last >= duration - 0.01 ? nil : last
    }
}

/// Writes an edited video as a new file, keeping its date and location.
enum VideoExporter {
    enum ExportError: LocalizedError {
        case unreadable, notWritten

        var errorDescription: String? {
            switch self {
            case .unreadable: "This video's format can't be edited on a Mac."
            case .notWritten: "The edited video couldn't be created."
            }
        }
    }

    /// When and where a video was taken, for files that don't say so themselves.
    struct Capture: Sendable {
        let date: Date
        let secondsFromGMT: Int
    }

    /// Size of a video the way it is meant to be seen.
    static func uprightSize(of track: AVAssetTrack) async throws -> CGSize {
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let upright = CGRect(origin: .zero, size: size).applying(transform)
        return CGSize(width: abs(upright.width), height: abs(upright.height))
    }

    /// Trimming and muting copy the original's picture as it is. Everything else makes a new one.
    /// Returns the size of the new video.
    static func export(
        _ source: AVURLAsset, edit: PhotoEdit, capture: Capture, to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CGSize {
        let clip = edit.clip
        guard let sourceVideo = try await source.loadTracks(withMediaType: .video).first else { throw ExportError.unreadable }
        let duration = try await source.load(.duration).seconds
        let wanted = clip.range(in: duration)
        let range = CMTimeRange(
            start: CMTime(seconds: wanted.lowerBound, preferredTimescale: 600),
            end: CMTime(seconds: wanted.upperBound, preferredTimescale: 600)
        )
        var picture = edit
        picture.clip = VideoClip()
        let changesPicture = picture != PhotoEdit()
        let isCopy = !changesPicture && clip.speed == 1 && (clip.volume == 100 || clip.volume == 0)

        let composition = AVMutableComposition()
        func add(_ track: AVAssetTrack) async throws -> AVMutableCompositionTrack? {
            let (available, transform) = try await track.load(.timeRange, .preferredTransform)
            let used = range.intersection(available)
            guard !used.isEmpty, let copy = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
            try copy.insertTimeRange(used, of: track, at: used.start - range.start)
            copy.preferredTransform = transform
            return copy
        }
        guard try await add(sourceVideo) != nil else { throw ExportError.unreadable }
        var mix: AVMutableAudioMix?
        if clip.volume > 0 {
            // An iPhone video can hold the same sound twice, in stereo and as spatial audio.
            let sounds = try await source.loadTracks(withMediaType: .audio)
            for sound in isCopy ? sounds : Array(sounds.prefix(1)) {
                guard let track = try await add(sound), !isCopy else { continue }
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(Float(clip.volume / 100), at: .zero)
                parameters.audioTimePitchAlgorithm = .spectral
                mix = AVMutableAudioMix()
                mix?.inputParameters = [parameters]
            }
        }
        if clip.speed != 1 {
            let whole = CMTimeRange(start: .zero, duration: composition.duration)
            composition.scaleTimeRange(whole, toDuration: CMTimeMultiplyByFloat64(composition.duration, multiplier: 1 / clip.speed))
        }

        let format = try await sourceVideo.load(.formatDescriptions).first
        var size = try await uprightSize(of: sourceVideo)
        var pictureChange: AVVideoComposition?
        if changesPicture {
            let blank = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
            let edited = PhotoExporter.apply(picture, to: blank).extent
            // Video sides have to be even.
            let output = CGSize(width: max(2, (edited.width / 2).rounded(.down) * 2), height: max(2, (edited.height / 2).rounded(.down) * 2))
            // Keep HDR video HDR.
            func color(_ key: CFString) -> String? {
                format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String }
            }
            let primaries = color(kCMFormatDescriptionExtension_ColorPrimaries)
            let transfer = color(kCMFormatDescriptionExtension_TransferFunction)
            let matrix = color(kCMFormatDescriptionExtension_YCbCrMatrix)
            let hasColors = primaries != nil && transfer != nil && matrix != nil
            let filter: @Sendable (CIImage) -> CIImage = { [picture] in
                PhotoExporter.apply(picture, to: $0).cropped(to: CGRect(origin: .zero, size: output))
            }
            if #available(macOS 26.0, *) {
                let filtered = try await AVVideoComposition(applyingFiltersTo: composition) { request in
                    AVCIImageFilteringResult(resultImage: filter(request.sourceImage))
                }
                var change = AVVideoComposition.Configuration(
                    customVideoCompositorClass: filtered.customVideoCompositorClass, frameDuration: filtered.frameDuration,
                    instructions: filtered.instructions, renderSize: output, sourceTrackIDForFrameTiming: filtered.sourceTrackIDForFrameTiming
                )
                if hasColors {
                    change.colorPrimaries = primaries
                    change.colorTransferFunction = transfer
                    change.colorYCbCrMatrix = matrix
                }
                pictureChange = AVVideoComposition(configuration: change)
            } else {
                // A copy of its own, which nothing changes anymore
                guard let copy = composition.copy() as? AVComposition else { throw ExportError.notWritten }
                nonisolated(unsafe) let fixed = copy
                let change = try await AVMutableVideoComposition.videoComposition(with: fixed) { request in
                    request.finish(with: filter(request.sourceImage), context: nil)
                }
                change.renderSize = output
                if hasColors {
                    change.colorPrimaries = primaries
                    change.colorTransferFunction = transfer
                    change.colorYCbCrMatrix = matrix
                }
                pictureChange = change
            }
            size = output
        }

        let preset = isCopy ? AVAssetExportPresetPassthrough
            : format?.mediaSubType == .h264 ? AVAssetExportPresetHighestQuality : AVAssetExportPresetHEVCHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else { throw ExportError.notWritten }
        session.videoComposition = pictureChange
        session.audioMix = mix
        session.metadata = try await metadata(of: source, capture: capture)
        session.shouldOptimizeForNetworkUse = true
        // Slowed or sped up sound can run a little past the picture.
        if clip.speed != 1 { session.timeRange = CMTimeRange(start: .zero, duration: composition.duration) }

        let states = session.states(updateInterval: 0.25)
        let watcher = Task {
            for await state in states {
                if case let .exporting(step) = state { progress(step.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }
        try await session.export(to: destination, as: .mov)
        return size
    }

    /// A still from the video with the crop applied, dated to that moment.
    static func frame(of source: AVURLAsset, at seconds: Double, edit: PhotoEdit, capture: Capture) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: source)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let still = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let image = PhotoExporter.apply(edit, to: CIImage(cgImage: still))

        let zone = TimeZone(secondsFromGMT: capture.secondsFromGMT) ?? .gmt
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let date = formatter.string(from: capture.date)
        formatter.dateFormat = "xxx"
        let offset = formatter.string(from: capture.date)
        let dated = image.settingProperties([
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifDateTimeOriginal as String: date,
                kCGImagePropertyExifDateTimeDigitized as String: date,
                kCGImagePropertyExifOffsetTimeOriginal as String: offset
            ]
        ])
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = CIContext().jpegRepresentation(
            of: dated, colorSpace: still.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!, options: [quality: 0.95]
        ) else { throw ExportError.notWritten }
        return data
    }

    /// The original's own details. The Live Photo link is left out, and the date is always there,
    /// or Immich would take the day of the edit for it.
    private static func metadata(of source: AVURLAsset, capture: Capture) async throws -> [AVMetadataItem] {
        let all = try await source.load(.metadata)
        var items = all.filter { $0.keySpace == .quickTimeMetadata && $0.identifier != .quickTimeMetadataContentIdentifier }
        if !items.contains(where: { $0.identifier == .quickTimeMetadataCreationDate }) {
            let style = ISO8601DateFormatter()
            style.timeZone = TimeZone(secondsFromGMT: capture.secondsFromGMT)
            let date = AVMutableMetadataItem()
            date.identifier = .quickTimeMetadataCreationDate
            date.dataType = kCMMetadataBaseDataType_UTF8 as String
            date.value = style.string(from: capture.date) as NSString
            items.append(date)
        }
        if !items.contains(where: { $0.identifier == .quickTimeMetadataLocationISO6709 }),
           let place = AVMetadataItem.metadataItems(from: all, filteredByIdentifier: .commonIdentifierLocation).first,
           let text = try await place.load(.stringValue) {
            let location = AVMutableMetadataItem()
            location.identifier = .quickTimeMetadataLocationISO6709
            location.dataType = kCMMetadataBaseDataType_UTF8 as String
            location.value = text as NSString
            items.append(location)
        }
        return items
    }
}
