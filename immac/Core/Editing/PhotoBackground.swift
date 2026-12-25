import CoreImage
import Foundation
import Vision

/// What takes the place of a photo's background, and which of the found subjects stay.
struct PhotoBackground: Equatable, Sendable {
    enum Fill: Equatable, Sendable {
        case transparent, white, black, blur
        /// Red, green and blue in Display P3.
        case color(SIMD3<Double>)
    }

    var fill = Fill.transparent
    var subjects: IndexSet

    /// `mask` is white where the photo stays, and may have another size than the photo.
    func apply(to photo: CIImage, mask: CIImage) -> CIImage {
        let extent = photo.extent
        let fitted = mask.transformed(by: CGAffineTransform(
            scaleX: extent.width / max(mask.extent.width, 1), y: extent.height / max(mask.extent.height, 1)
        )).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        return photo.applyingFilter("CIBlendWithRedMask", parameters: [
            kCIInputBackgroundImageKey: background(for: photo), kCIInputMaskImageKey: fitted
        ]).cropped(to: extent)
    }

    private func background(for photo: CIImage) -> CIImage {
        let color: SIMD3<Double>
        switch fill {
        case .transparent: return CIImage.clear.cropped(to: photo.extent)
        case .blur:
            // The radius follows the photo's size, so a small preview looks like the full file.
            let radius = max(photo.extent.width, photo.extent.height) * 0.015
            return photo.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: photo.extent)
        case .white: color = SIMD3(1, 1, 1)
        case .black: color = SIMD3(0, 0, 0)
        case let .color(value): color = value
        }
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        return CIImage(color: CIColor(red: color.x, green: color.y, blue: color.z, colorSpace: space) ?? .white).cropped(to: photo.extent)
    }
}

/// The people, animals and things Vision finds in the foreground of a photo, on this Mac only.
final class PhotoSubjects: @unchecked Sendable { // the observation never changes, and the lock guards the rest
    private let observation: VNInstanceMaskObservation
    private let lock = NSLock()
    private var last: (subjects: IndexSet, mask: CIImage)?

    /// Nil when nothing stands out from the background. Takes a moment, so keep it off the main thread.
    init?(in photo: CGImage) throws {
        let request = VNGenerateForegroundInstanceMaskRequest()
        try VNImageRequestHandler(cgImage: photo).perform([request])
        guard let found = request.results?.first, !found.allInstances.isEmpty else { return nil }
        observation = found
    }

    var all: IndexSet { observation.allInstances }

    /// The subject at a point given as a fraction of the photo, from the top left.
    func subject(at point: CGPoint) -> Int? {
        let map = observation.instanceMask
        guard PhotoEdit.wholePhoto.contains(point), CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent8 else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let x = Int(point.x * CGFloat(CVPixelBufferGetWidth(map))), y = Int(point.y * CGFloat(CVPixelBufferGetHeight(map)))
        let value = base.load(fromByteOffset: y * CVPixelBufferGetBytesPerRow(map) + x, as: UInt8.self)
        return value == 0 ? nil : Int(value)
    }

    /// A mask as sharp as `photo`, which may be a larger version of the photo that was looked at.
    func mask(for subjects: IndexSet, from photo: CIImage) throws -> CIImage {
        let buffer = try observation.generateScaledMaskForImage(forInstances: subjects, from: VNImageRequestHandler(ciImage: photo))
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    }

    /// The same for the photo on screen, which is asked for again with every change of color.
    func previewMask(for subjects: IndexSet, from photo: CIImage) throws -> CIImage {
        lock.lock()
        defer { lock.unlock() }
        if let last, last.subjects == subjects { return last.mask }
        let mask = try mask(for: subjects, from: photo)
        last = (subjects, mask)
        return mask
    }
}
