import AppKit
import CoreImage
import PaperKit
import PencilKit
import simd
import UniformTypeIdentifiers

/// Checks that marks and removed backgrounds end up in the saved file, in the right place.
@MainActor
enum EditingSelfTest {
    private static let size = CGSize(width: 400, height: 300)

    static func run(check: (Bool, String) -> Void) async {
        do {
            if #available(macOS 26.0, *) { try await checkMarks(check: check) }
            try await checkBackground(check: check)
            try await checkRepairs(check: check)
        } catch {
            check(false, "Editing threw error: \(error)")
        }
    }

    // MARK: Repairs

    /// A photo with a soft pattern and a dark spot on it, repaired as in the editor and saved in full size.
    private static func checkRepairs(check: (Bool, String) -> Void) async throws {
        let full = CGSize(width: 1200, height: 900), spot = CGPoint(x: 0.3, y: 0.4)
        func photo(_ size: CGSize, hasSpot: Bool, light: CGFloat = 1) -> CIImage {
            let scale = size.width / full.width, space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
            func gray(_ value: CGFloat) -> CIColor { CIColor(red: value * light, green: value * light * 0.9, blue: value * light * 0.7, colorSpace: space)! }
            let ground = CIImage(color: .clear).applyingFilter("CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: size.width, y: 0), "inputColor0": gray(0.3), "inputColor1": gray(0.7)
            ]).cropped(to: CGRect(origin: .zero, size: size))
            guard hasSpot else { return ground }
            let radius = 14 * scale, center = CGPoint(x: spot.x * size.width, y: (1 - spot.y) * size.height)
            return CIImage(color: gray(0.02)).cropped(to: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)).composited(over: ground)
        }
        func light(_ image: CIImage?, at point: CGPoint) -> SIMD4<Float> {
            guard let image else { return .zero }
            var pixel = SIMD4<Float>.zero
            let place = CGRect(x: (point.x * image.extent.width).rounded(.down), y: ((1 - point.y) * image.extent.height).rounded(.down), width: 1, height: 1)
            CIContext().render(image, toBitmap: &pixel, rowBytes: 16, bounds: place, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
            return pixel
        }

        // The editor works on a smaller photo than the one that is saved
        let small = photo(CGSize(width: 600, height: 450), hasSpot: true)
        let repairer = PhotoRepairer(small)
        let repair = try await repairer.repair(stroke: [spot], radius: 0.02, source: nil, after: [])
        check(repair.parts.first?.offset != nil, "A place to repair a spot from is found")
        var edit = PhotoEdit()
        edit.repairs = [repair]
        check(edit.immichEdits(for: full) == nil && edit != PhotoEdit(), "A repair is a change, and needs a new file")

        let preview = try await repairer.image(with: [repair])
        let png = CIContext().pngRepresentation(of: photo(full, hasSpot: true), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!) ?? Data()
        let saved = CIImage(data: try await PhotoExporter.export(png, edit: edit, fileName: "a.png").data)
        let clean = photo(full, hasSpot: false)
        var worst: Float = 0, apart: Float = 0
        for dx in stride(from: -0.03, through: 0.03, by: 0.005) {
            for dy in stride(from: -0.03, through: 0.03, by: 0.005) {
                let point = CGPoint(x: spot.x + dx, y: spot.y + dy), pixel = light(saved, at: point)
                worst = max(worst, simd_abs(pixel - light(clean, at: point)).max())
                apart = max(apart, simd_abs(pixel - light(preview, at: point)).max())
            }
        }
        check(saved?.extent.size == full && worst < 0.03, "A repaired spot is gone from the saved photo (off by \(worst) at most)")
        check(apart < 0.03, "The saved photo looks like the preview (off by \(apart) at most)")
        let far = CGPoint(x: 0.8, y: 0.8)
        check(simd_abs(light(saved, at: far) - light(clean, at: far)).max() < 0.01, "The rest of the photo stays as it was")

        // Turned, flipped and cropped, the repair stays on its spot
        var turned = edit
        turned.turnClockwise()
        turned.flip()
        turned.crop = CGRect(x: 0.2, y: 0.1, width: 0.7, height: 0.7)
        let turnedFile = CIImage(data: try await PhotoExporter.export(png, edit: turned, fileName: "a.png").data)
        let place = turned.framePoint(of: spot, in: full), back = turned.sourcePoint(at: place, of: full)
        let inCrop = CGPoint(x: (place.x - turned.crop.minX) / turned.crop.width, y: (place.y - turned.crop.minY) / turned.crop.height)
        check(hypot(back.x - spot.x, back.y - spot.y) < 1e-6 && simd_abs(light(turnedFile, at: inCrop) - light(clean, at: spot)).max() < 0.03,
              "Repairs stay in place when the photo is turned, flipped and cropped")
        var tilted = turned
        tilted.straighten = 7
        tilted.vertical = 12
        tilted.horizontal = -9
        let there = tilted.sourcePoint(at: tilted.framePoint(of: spot, in: full), of: full)
        check(hypot(there.x - spot.x, there.y - spot.y) < 1e-6, "The brush finds the right place on a tilted photo")

        // Long strokes, and a place chosen by hand
        let line = stride(from: 0.2, through: 0.6, by: 0.01).map { CGPoint(x: $0, y: 0.4) }
        let long = try await repairer.repair(stroke: line, radius: 0.02, source: nil, after: [])
        let middle = light(try await repairer.image(with: [long]), at: spot)
        check(long.parts.count > 1 && simd_abs(middle - light(clean, at: spot)).max() < 0.03, "A long stroke is repaired in \(long.parts.count) parts")
        let manual = try await repairer.repair(stroke: [spot], radius: 0.02, source: CGPoint(x: 0.5, y: 0.7), after: [])
        let offset = manual.parts.first?.offset ?? .zero
        check(abs(offset.width - 0.2) < 1e-9 && abs(offset.height - 0.3) < 1e-9, "The chosen place is used")

        // HDR
        let bright = photo(full, hasSpot: true, light: 5)
        let hdr = CIContext().heifRepresentation(
            of: bright.applyingFilter("CIColorClamp"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, options: [.hdrImage: bright]
        ) ?? Data()
        edit.color[.saturation] = 5
        let hdrFile = CIImage(data: try await PhotoExporter.export(hdr, edit: edit, fileName: "a.heic").data, options: [.expandToHDR: true])
        let shine = light(hdrFile, at: spot).x, beside = light(hdrFile, at: CGPoint(x: spot.x, y: spot.y + 0.08)).x
        check((hdrFile?.contentHeadroom ?? 0) > 1.5 && shine > 1.4 && abs(shine - beside) < 0.25, "A repair keeps a photo's HDR (\(shine) next to \(beside))")
    }

    // MARK: Marks

    @available(macOS 26.0, *)
    private static func checkMarks(check: (Bool, String) -> Void) async throws {
        // On the canvas of 1000 x 750: a red square at the top left and an arrow near the bottom
        let canvas = PhotoMarkup.canvas(for: size)
        var paper = PaperMarkup(bounds: canvas)
        check(PhotoMarkup(paper).isEmpty, "A new drawing is empty")
        let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), green = CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        paper.insertNewShape(configuration: ShapeConfiguration(type: .rectangle, fillColor: red), frame: CGRect(x: 100, y: 100, width: 100, height: 100))
        paper.insertNewLine(
            configuration: ShapeConfiguration(type: .line, fillColor: nil, strokeColor: green, lineWidth: 30),
            from: CGPoint(x: 500, y: 600), to: CGPoint(x: 800, y: 600)
        )
        paper.insertNewTextbox(attributedText: NSAttributedString(string: "Hello"), frame: CGRect(x: 100, y: 400, width: 200, height: 60))
        let points = stride(from: 0.0, through: 200, by: 10).map {
            PKStrokePoint(location: CGPoint(x: 600 + $0, y: 200), timeOffset: $0 / 1000, size: CGSize(width: 30, height: 30), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        paper.append(contentsOf: PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .red), path: PKStrokePath(controlPoints: points, creationDate: Date()))]))
        let markup = PhotoMarkup(paper)

        /// Colors at places on the canvas, given as fractions: the square, both ends of the line, the stroke, and an empty spot.
        let spots = [CGPoint(x: 0.15, y: 0.2), CGPoint(x: 0.52, y: 0.8), CGPoint(x: 0.78, y: 0.8), CGPoint(x: 0.7, y: 200 / 750), CGPoint(x: 0.4, y: 0.4)]
        let expected = "red green green red gray"
        let photo = file(photoImage(), as: .jpeg)
        var plain = PhotoEdit()
        plain.markup = markup
        plain.color[.exposure] = -40
        check(plain.immichEdits(for: size) == nil && plain != PhotoEdit(), "Marks are a change, and need a new file")
        let output = try await PhotoExporter.export(photo, edit: plain, fileName: "a.jpg")
        let found = names(at: spots, in: output.data)
        check(found == expected && output.fileName == "a_edited.jpg", "Marks are saved in their place, and colors don't change them (\(found))")

        guard PhotoMarkup.canMove else { return }
        var turned = plain
        turned.turnClockwise()
        let turnedFile = try await PhotoExporter.export(photo, edit: turned, fileName: "a.jpg").data
        let afterTurn = names(at: spots.map { CGPoint(x: 1 - $0.y, y: $0.x) }, in: turnedFile)
        check(afterTurn == expected && PhotoExporter.uprightSize(of: turnedFile) == CGSize(width: 300, height: 400), "Marks turn with the photo (\(afterTurn))")
        var flipped = plain
        flipped.flip()
        let afterFlip = names(at: spots.map { CGPoint(x: 1 - $0.x, y: $0.y) }, in: try await PhotoExporter.export(photo, edit: flipped, fileName: "a.jpg").data)
        check(afterFlip == expected, "Marks are mirrored with the photo (\(afterFlip))")
        if #available(macOS 27.0, *) {
            let text = flipped.markup?.paper.subelements.compactMap { $0 as? ShapeMarkup }.first { !$0.attributedText.characters.isEmpty }
            check(text?.frame == CGRect(x: 700, y: 400, width: 200, height: 60) && text?.rotation == 0, "Text moves to the other side and stays readable (\(String(describing: text?.frame)))")
        }

        // Straightened, tilted back and cropped: the exporter and the clicks on the photo agree on where things are
        var bent = plain
        bent.straighten = 8
        bent.vertical = 15
        bent.horizontal = -10
        bent.flip()
        bent.turnClockwise()
        bent.crop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let crop = bent.visibleCrop(of: size)
        let bentImage = NSBitmapImageRep(data: try await PhotoExporter.export(photo, edit: bent, fileName: "a.jpg").data)
        // The square is at the same place of the photo in every version of it
        var hits = 0, misses = 0
        for x in stride(from: 0.01, to: 1, by: 0.02) {
            for y in stride(from: 0.01, to: 1, by: 0.02) {
                let source = bent.sourcePoint(at: CGPoint(x: crop.minX + x * crop.width, y: crop.minY + y * crop.height), of: size)
                let isInside = CGRect(x: 0.11, y: 100.0 / 750 + 0.015, width: 0.08, height: 100.0 / 750 - 0.03).contains(source)
                guard isInside else { continue }
                if name(at: CGPoint(x: x, y: y), in: bentImage) == "red" { hits += 1 } else { misses += 1 }
            }
        }
        check(hits > 0 && misses == 0, "Marks follow perspective, straightening and crop (\(hits) of \(hits + misses))")

        // Drawing on a straightened photo turns the marks there and back
        let back = markup.tilted(by: 12).tilted(by: -12)
        var again = PhotoEdit()
        again.markup = back
        let afterTilt = names(at: spots, in: try await PhotoExporter.export(photo, edit: again, fileName: "a.jpg").data)
        check(afterTilt == expected, "Marks drawn on a straightened photo stay in place (\(afterTilt))")

        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let bright = CIImage(color: CIColor(red: 3, green: 1.5, blue: 0.6, colorSpace: space)!).cropped(to: CGRect(origin: .zero, size: size))
        let hdr = CIContext().heifRepresentation(
            of: bright.applyingFilter("CIColorClamp"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, options: [.hdrImage: bright]
        ) ?? Data()
        var marked = PhotoEdit()
        marked.markup = markup
        let hdrFile = try await PhotoExporter.export(hdr, edit: marked, fileName: "a.heic")
        let headroom = CIImage(data: hdrFile.data, options: [.expandToHDR: true])?.contentHeadroom ?? 0
        let ordinary = CIImage(data: hdrFile.data).map { pixel(of: $0, at: CGPoint(x: 60, y: 240)) } ?? []
        let expanded = CIImage(data: hdrFile.data, options: [.expandToHDR: true]).map { pixel(of: $0, at: CGPoint(x: 60, y: 240)) } ?? []
        check(headroom > 2 && hdrFile.fileName == "a_edited.heic" && ordinary.count == 4 && ordinary[0] > 220 && ordinary[1] < 80 && ordinary[2] < 80,
              "A photo with marks keeps its HDR (\(headroom), \(ordinary), \(expanded), \(hdrFile.fileName))")
    }

    // MARK: Background

    private static func checkBackground(check: (Bool, String) -> Void) async throws {
        // Left half stays, with a mask smaller than the photo
        let photo = CIImage(cgImage: photoImage())
        let mask = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 20, height: 30))
            .composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 40, height: 30)))
        var edit = PhotoEdit()
        edit.background = PhotoBackground(subjects: [1])
        edit.color[.vignette] = 100
        check(edit.immichEdits(for: size) == nil, "A photo without its background needs a new file")
        let clear = PhotoExporter.apply(edit, to: photo, mask: mask)
        let kept = pixel(of: clear, at: CGPoint(x: 100, y: 150)), gone = pixel(of: clear, at: CGPoint(x: 398, y: 2))
        check(kept[3] > 250 && kept[0] > 60 && gone == [0, 0, 0, 0], "The background is clear, also under a vignette (\(kept), \(gone))")
        edit.color = PhotoColor(filter: .noir)
        edit.background?.fill = .color(SIMD3(1, 0, 0))
        let filled = pixel(of: PhotoExporter.apply(edit, to: photo, mask: mask), at: CGPoint(x: 300, y: 150))
        check(filled[0] > 250 && filled[1] < 60 && filled[3] == 255, "Colors and filters leave the new background alone (\(filled))")

        // A real photo that comes with macOS
        guard let owl = NSImage(contentsOfFile: "/Library/User Pictures/Animals/Owl.heic")?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let context = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0.6, green: 0.7, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        context.draw(owl, in: CGRect(x: 600, y: 100, width: 500, height: 500))
        let scene = context.makeImage()!
        guard let subjects = try await Task.detached(operation: { try PhotoSubjects(in: scene) }).value else {
            return check(false, "Vision finds the owl")
        }
        check(subjects.subject(at: CGPoint(x: 0.71, y: 0.55)) != nil && subjects.subject(at: CGPoint(x: 0.1, y: 0.1)) == nil, "Clicks find the subject and not the background")
        edit = PhotoEdit()
        edit.background = PhotoBackground(subjects: subjects.all)
        edit.flip()
        let cutout = try await PhotoExporter.export(file(scene, as: .jpeg), edit: edit, subjects: subjects, fileName: "owl.jpg")
        let bitmap = NSBitmapImageRep(data: cutout.data)
        let owlAlpha = bitmap?.colorAt(x: 350, y: 440)?.alphaComponent ?? 0, restAlpha = bitmap?.colorAt(x: 1000, y: 100)?.alphaComponent ?? 1
        check(cutout.fileName == "owl_edited.png" && owlAlpha > 0.98 && restAlpha < 0.02, "A photo without background is saved as a PNG that is clear around the subject (\(cutout.fileName), \(owlAlpha), \(restAlpha))")
        edit.background?.fill = .white
        let onWhite = try await PhotoExporter.export(file(scene, as: .jpeg), edit: edit, subjects: subjects, fileName: "owl.jpg")
        let white = NSBitmapImageRep(data: onWhite.data)?.colorAt(x: 1000, y: 100)
        check(onWhite.fileName == "owl_edited.jpg" && (white?.blueComponent ?? 0) > 0.98 && (white?.redComponent ?? 0) > 0.98, "With a white background it keeps its file type")
        let missing = try? await PhotoExporter.export(file(scene, as: .jpeg), edit: edit, fileName: "owl.jpg")
        check(missing == nil, "Nothing is saved when the background can't be removed again")
    }

    // MARK: Pictures

    private static func photoImage() -> CGImage {
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        return context.makeImage()!
    }

    private static func file(_ image: CGImage, as type: UTType) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private static func names(at spots: [CGPoint], in file: Data) -> String {
        let bitmap = NSBitmapImageRep(data: file)
        return spots.map { name(at: $0, in: bitmap) }.joined(separator: " ")
    }

    private static func name(at spot: CGPoint, in bitmap: NSBitmapImageRep?) -> String {
        guard let bitmap, let color = bitmap.colorAt(x: Int(spot.x * CGFloat(bitmap.pixelsWide)), y: Int(spot.y * CGFloat(bitmap.pixelsHigh)))?.usingColorSpace(.sRGB) else { return "none" }
        if color.redComponent > 0.85, color.greenComponent < 0.35, color.blueComponent < 0.35 { return "red" }
        if color.greenComponent > 0.85, color.redComponent < 0.35, color.blueComponent < 0.35 { return "green" }
        return "gray"
    }

    /// Red, green, blue and alpha. `point` starts at the bottom left.
    private static func pixel(of image: CIImage, at point: CGPoint) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        CIContext().render(image, toBitmap: &bytes, rowBytes: 4, bounds: CGRect(origin: point, size: CGSize(width: 1, height: 1)), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
        return bytes
    }
}
