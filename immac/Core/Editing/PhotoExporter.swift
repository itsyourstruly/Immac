import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes an edited photo as a new file, keeping its date, location, camera details and HDR.
enum PhotoExporter {
    struct Output: Sendable {
        let data: Data
        let fileName: String
    }

    enum ExportError: LocalizedError {
        case unreadable, notWritten

        var errorDescription: String? {
            switch self {
            case .unreadable: "This photo's file couldn't be opened for editing."
            case .notWritten: "The edited photo couldn't be created."
            }
        }
    }

    /// Size of the photo the way it is meant to be seen.
    static func uprightSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    static func export(_ data: Data, edit: PhotoEdit, fileName: String) throws -> Output {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier) else { throw ExportError.unreadable }
        let isRaw = type.conforms(to: .rawImage)
        let photo = isRaw
            ? CIRAWFilter(imageData: data, identifierHint: identifier)?.outputImage
            : CIImage(data: data, options: [.applyOrientationProperty: true])
        guard let photo, !photo.extent.isEmpty else { throw ExportError.unreadable }

        let image = apply(edit, to: photo).settingProperties(metadata(of: source))
        var options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.93
        ]
        if !isRaw, let hdr = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]), hdr.contentHeadroom > 1 {
            // Filters drop the headroom, and without it the file would be written without HDR.
            options[.hdrImage] = apply(edit, to: hdr).settingContentHeadroom(hdr.contentHeadroom)
        }
        let colorSpace = photo.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            ?? CGColorSpace(name: isRaw ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!

        let context = CIContext()
        let written: Data?
        let fileExtension: String
        if type.conforms(to: .heic) || type.conforms(to: .heif) || isRaw {
            written = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: options)
            fileExtension = "heic"
        } else if type.conforms(to: .png) || hasTransparency(source) {
            written = context.pngRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: [:])
            fileExtension = "png"
        } else {
            written = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options)
            fileExtension = "jpg"
        }
        guard let written else { throw ExportError.notWritten }
        let name = (fileName as NSString).deletingPathExtension
        return Output(data: written, fileName: "\(name)_edited.\(fileExtension)")
    }

    static func apply(_ edit: PhotoEdit, to original: CIImage) -> CIImage {
        let photo = edit.color.apply(to: original)
        let source = photo.extent.size
        let frame = edit.frameSize(of: source)
        // Core Image measures upwards, so clockwise turns are negative angles. Quarter turns are
        // written out so they stay exact and don't soften the photo.
        let turns = [
            CGAffineTransform.identity,
            CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0),
            CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0),
            CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        ]
        var transform = CGAffineTransform(translationX: -photo.extent.midX, y: -photo.extent.midY)
            .concatenating(turns[edit.quarterTurns])
        if edit.isFlipped { transform = transform.concatenating(CGAffineTransform(scaleX: -1, y: 1)) }
        let toFrame = CGAffineTransform(translationX: frame.width / 2, y: frame.height / 2)
        let moved: CIImage
        if let perspective = edit.perspective(in: frame) {
            // Where a corner of the turned photo ends up, straightening included, so the photo is only resampled once.
            let angle = edit.straighten * .pi / 180
            func corner(_ x: CGFloat, _ y: CGFloat) -> CIVector {
                let point = perspective.move(CGPoint(x: x * frame.width, y: y * frame.height))
                let dx = point.x - frame.width / 2, dy = point.y - frame.height / 2
                return CIVector(
                    x: frame.width / 2 + dx * cos(angle) - dy * sin(angle),
                    y: frame.height / 2 - (dx * sin(angle) + dy * cos(angle))
                )
            }
            moved = photo.transformed(by: transform.concatenating(toFrame)).applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": corner(0, 0), "inputTopRight": corner(1, 0),
                "inputBottomLeft": corner(0, 1), "inputBottomRight": corner(1, 1)
            ])
        } else {
            if edit.straighten != 0 {
                transform = transform.concatenating(CGAffineTransform(rotationAngle: -edit.straighten * .pi / 180))
            }
            moved = photo.transformed(by: transform.concatenating(toFrame))
        }

        let crop = edit.visibleCrop(of: source)
        let width = max(1, (crop.width * frame.width).rounded(edit.straighten == 0 ? .toNearestOrAwayFromZero : .down))
        let height = max(1, (crop.height * frame.height).rounded(edit.straighten == 0 ? .toNearestOrAwayFromZero : .down))
        let rect = CGRect(
            x: (crop.minX * frame.width).rounded(), y: ((1 - crop.maxY) * frame.height).rounded(),
            width: width, height: height
        )
        return edit.color.applyVignette(
            to: moved.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        )
    }

    /// Everything the original says about itself, except its old size and turn. Apple's private
    /// notes are left out because they would tie the edited still to the original's Live Photo video.
    private static func metadata(of source: CGImageSource) -> [String: Any] {
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard var properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else { return [:] }
        for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyMakerAppleDictionary, kCGImagePropertyDepth] {
            properties[key as String] = nil
        }
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = nil
            exif[kCGImagePropertyExifPixelYDimension as String] = nil
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        return properties
    }

    private static func hasTransparency(_ source: CGImageSource) -> Bool {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return properties?[kCGImagePropertyHasAlpha] as? Bool ?? false
    }
}
