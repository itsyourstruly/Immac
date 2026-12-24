import AppKit
import CoreText
import Vision

// Points are normalized to the image with the origin at the lower left, as Vision reports them.

/// One line of text found in a photo, with a position for every gap between its characters.
struct RecognizedLine: Sendable, Equatable {
    let text: String
    let topLeft: CGPoint
    let topRight: CGPoint
    let bottomLeft: CGPoint
    let bottomRight: CGPoint
    let isRightToLeft: Bool
    /// `characterCount + 1` ascending positions from the reading start (0) to the end (1) of the line.
    let boundaries: [CGFloat]

    var characterCount: Int { boundaries.count - 1 }

    /// Vision's accurate mode only locates whole words, so positions inside a word are spread
    /// by the widths its characters have in a normal typeface.
    init(
        text: String,
        topLeft: CGPoint,
        topRight: CGPoint,
        bottomLeft: CGPoint,
        bottomRight: CGPoint,
        imageSize: CGSize,
        wordEdges: (Range<String.Index>) -> (left: CGPoint, right: CGPoint)?
    ) {
        self.text = text
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
        let rtl = Self.startsRightToLeft(text)
        isRightToLeft = rtl

        let start = CGPoint(x: (topLeft.x + bottomLeft.x) / 2 * imageSize.width, y: (topLeft.y + bottomLeft.y) / 2 * imageSize.height)
        let end = CGPoint(x: (topRight.x + bottomRight.x) / 2 * imageSize.width, y: (topRight.y + bottomRight.y) / 2 * imageSize.height)
        let axis = CGPoint(x: end.x - start.x, y: end.y - start.y)
        let lengthSquared = max(axis.x * axis.x + axis.y * axis.y, .leastNonzeroMagnitude)
        func fraction(_ p: CGPoint) -> CGFloat {
            let t = ((p.x * imageSize.width - start.x) * axis.x + (p.y * imageSize.height - start.y) * axis.y) / lengthSquared
            return min(max(rtl ? 1 - t : t, 0), 1)
        }

        let widths = text.map(Self.typicalWidth)
        var positions = [CGFloat?](repeating: nil, count: widths.count + 1)
        var index = text.startIndex
        var offset = 0
        while index < text.endIndex {
            guard !text[index].isWhitespace else {
                index = text.index(after: index)
                offset += 1
                continue
            }
            let wordEnd = text[index...].firstIndex(where: \.isWhitespace) ?? text.endIndex
            let count = text.distance(from: index, to: wordEnd)
            if let edges = wordEdges(index..<wordEnd) {
                let a = fraction(edges.left), b = fraction(edges.right)
                let from = min(a, b), to = max(a, b)
                let total = max(widths[offset..<(offset + count)].reduce(0, +), .leastNonzeroMagnitude)
                var run: CGFloat = 0
                positions[offset] = from
                for i in 0..<count {
                    run += widths[offset + i]
                    positions[offset + i + 1] = from + (to - from) * run / total
                }
            }
            index = wordEnd
            offset += count
        }
        boundaries = Self.filled(positions, widths: widths)
    }

    /// Fills the gaps between known positions by character width and keeps the result ascending.
    private static func filled(_ known: [CGFloat?], widths: [CGFloat]) -> [CGFloat] {
        var result = known
        if result[0] == nil { result[0] = 0 }
        if result[result.count - 1] == nil { result[result.count - 1] = 1 }
        var last = 0
        for i in 1..<max(result.count, 1) where result[i] != nil {
            let from = result[last]!
            let to = max(result[i]!, from)
            let total = max(widths[last..<i].reduce(0, +), .leastNonzeroMagnitude)
            var run: CGFloat = 0
            for j in last..<i {
                run += widths[j]
                result[j + 1] = from + (to - from) * min(run / total, 1)
            }
            last = i
        }
        return result.map { $0 ?? 1 }
    }

    private static func typicalWidth(_ character: Character) -> CGFloat {
        let font = CTFontCreateWithName("Helvetica Neue" as CFString, 100, nil)
        let string = NSAttributedString(string: String(character), attributes: [.font: font])
        return max(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil), 1)
    }

    private static func startsRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            return (0x0590...0x08FF).contains(scalar.value) || (0xFB1D...0xFEFC).contains(scalar.value)
        }
        return false
    }

    // MARK: Geometry inside a view of the given size

    /// The corners around part of the line: top left, top right, bottom right, bottom left.
    func corners(of range: Range<Int>, in size: CGSize) -> [CGPoint] {
        var from = boundaries[range.lowerBound], to = boundaries[range.upperBound]
        if isRightToLeft { (from, to) = (1 - to, 1 - from) }
        func point(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
            CGPoint(x: (a.x + (b.x - a.x) * t) * size.width, y: (a.y + (b.y - a.y) * t) * size.height)
        }
        return [
            point(topLeft, topRight, from), point(topLeft, topRight, to),
            point(bottomLeft, bottomRight, to), point(bottomLeft, bottomRight, from)
        ]
    }

    struct Hit {
        /// How far along the line the point is, from the reading start (0) to the end (1).
        let position: CGFloat
        let height: CGFloat
        /// Distance past either end of the line, 0 when beside or on the text.
        let outsideX: CGFloat
        /// Distance above or below the line, 0 when level with it.
        let outsideY: CGFloat
    }

    func hit(_ point: CGPoint, in size: CGSize) -> Hit {
        let c = corners(of: 0..<characterCount, in: size)
        let start = CGPoint(x: (c[0].x + c[3].x) / 2, y: (c[0].y + c[3].y) / 2)
        let end = CGPoint(x: (c[1].x + c[2].x) / 2, y: (c[1].y + c[2].y) / 2)
        let axis = CGPoint(x: end.x - start.x, y: end.y - start.y)
        let length = max(hypot(axis.x, axis.y), 0.001)
        let height = (hypot(c[0].x - c[3].x, c[0].y - c[3].y) + hypot(c[1].x - c[2].x, c[1].y - c[2].y)) / 2
        let dx = point.x - start.x, dy = point.y - start.y
        let along = (dx * axis.x + dy * axis.y) / length
        let across = abs(dx * axis.y - dy * axis.x) / length
        // `corners` covers the characters only, so map back to the whole line.
        let inner = along / length
        let first = boundaries[0], last = boundaries[characterCount]
        let reading = isRightToLeft ? 1 - inner : inner
        return Hit(
            position: first + (last - first) * reading,
            height: height,
            outsideX: max(0, -along, along - length),
            outsideY: max(0, across - height / 2)
        )
    }

    /// The gap between characters closest to a position, where a caret would go.
    func caret(at position: CGFloat) -> Int {
        boundaries.indices.min { abs(boundaries[$0] - position) < abs(boundaries[$1] - position) } ?? 0
    }

    func character(at position: CGFloat) -> Int {
        max(0, min((boundaries.lastIndex { $0 <= position } ?? 0), characterCount - 1))
    }

    /// The word around a character, chosen the way macOS does for a double-click.
    func word(around character: Int) -> Range<Int> {
        guard characterCount > 0 else { return 0..<0 }
        let index = text.index(text.startIndex, offsetBy: min(character, characterCount - 1))
        let ns = NSAttributedString(string: text).doubleClick(at: NSRange(index...index, in: text).location)
        guard let range = Range(ns, in: text) else { return character..<(character + 1) }
        let lower = text.distance(from: text.startIndex, to: range.lowerBound)
        return lower..<(lower + text.distance(from: range.lowerBound, to: range.upperBound))
    }

    func substring(_ range: Range<Int>) -> String {
        String(text.dropFirst(range.lowerBound).prefix(range.count))
    }
}

// MARK: - Selection

struct TextPosition: Comparable, Hashable, Sendable {
    var line: Int
    var offset: Int

    static func < (a: TextPosition, b: TextPosition) -> Bool {
        (a.line, a.offset) < (b.line, b.offset)
    }
}

/// Selection over the text in a photo, with the click and drag rules of normal text.
struct PhotoTextSelection {
    enum Unit { case character, word, line }

    var lines: [RecognizedLine] = []
    private(set) var range: Range<TextPosition>?
    private var anchor: Range<TextPosition>?
    private var unit = Unit.character

    var isEmpty: Bool { range?.isEmpty ?? true }

    var text: String {
        parts.map { lines[$0.line].substring($0.range) }.joined(separator: "\n")
    }

    /// The selected part of each line, in reading order.
    var parts: [(line: Int, range: Range<Int>)] {
        guard let range, !range.isEmpty else { return [] }
        return (range.lowerBound.line...range.upperBound.line).compactMap { index in
            let from = index == range.lowerBound.line ? range.lowerBound.offset : 0
            let to = index == range.upperBound.line ? range.upperBound.offset : lines[index].characterCount
            return from < to ? (index, from..<to) : nil
        }
    }

    /// The line at a point, allowing a small margin so a drag can start just beside the text.
    func line(at point: CGPoint, in size: CGSize) -> Int? {
        lines.indices
            .map { ($0, lines[$0].hit(point, in: size)) }
            .filter { $0.1.outsideX <= min($0.1.height * 0.5, 10) && $0.1.outsideY <= min($0.1.height * 0.2, 6) }
            .min { $0.1.outsideY < $1.1.outsideY }?.0
    }

    func contains(_ point: CGPoint, in size: CGSize) -> Bool {
        guard let line = line(at: point, in: size), let part = parts.first(where: { $0.line == line }) else { return false }
        return part.range.contains(lines[line].character(at: lines[line].hit(point, in: size).position))
    }

    mutating func begin(at point: CGPoint, in size: CGSize, unit: Unit) {
        guard let line = line(at: point, in: size) else { return clear() }
        self.unit = unit
        anchor = span(line: line, position: lines[line].hit(point, in: size).position)
        range = anchor
    }

    mutating func extend(to point: CGPoint, in size: CGSize) {
        guard let anchor, let line = nearestLine(to: point, in: size) else { return }
        let target = span(line: line, position: lines[line].hit(point, in: size).position)
        range = min(anchor.lowerBound, target.lowerBound)..<max(anchor.upperBound, target.upperBound)
    }

    mutating func selectAll() {
        guard let last = lines.indices.last else { return }
        unit = .character
        range = TextPosition(line: 0, offset: 0)..<TextPosition(line: last, offset: lines[last].characterCount)
        anchor = TextPosition(line: 0, offset: 0)..<TextPosition(line: 0, offset: 0)
    }

    mutating func clear() {
        range = nil
        anchor = nil
    }

    private func span(line: Int, position: CGFloat) -> Range<TextPosition> {
        let item = lines[line]
        let offsets: Range<Int>
        switch unit {
        case .character:
            let caret = item.caret(at: position)
            offsets = caret..<caret
        case .word:
            offsets = item.word(around: item.character(at: position))
        case .line:
            offsets = 0..<item.characterCount
        }
        return TextPosition(line: line, offset: offsets.lowerBound)..<TextPosition(line: line, offset: offsets.upperBound)
    }

    /// The line a drag has reached: the one under the pointer, else the one level with it in the
    /// column where the drag began, else the closest.
    private func nearestLine(to point: CGPoint, in size: CGSize) -> Int? {
        let hits = lines.indices.map { ($0, lines[$0].hit(point, in: size)) }
        if let under = hits.filter({ $0.1.outsideX == 0 && $0.1.outsideY <= $0.1.height * 0.35 }).min(by: { $0.1.outsideY < $1.1.outsideY }) {
            return under.0
        }
        if let anchor {
            let column = horizontalExtent(anchor.lowerBound.line)
            let level = hits.filter { $0.1.outsideY == 0 && horizontalExtent($0.0).overlaps(column) }
            if let closest = level.min(by: { $0.1.outsideX < $1.1.outsideX }) { return closest.0 }
        }
        return hits.min { hypot($0.1.outsideX, $0.1.outsideY) < hypot($1.1.outsideX, $1.1.outsideY) }?.0
    }

    private func horizontalExtent(_ line: Int) -> ClosedRange<CGFloat> {
        let xs = [lines[line].topLeft.x, lines[line].topRight.x, lines[line].bottomLeft.x, lines[line].bottomRight.x]
        return xs.min()!...xs.max()!
    }
}

// MARK: - Recognition

enum PhotoTextRecognizer {
    /// Reads the text in an image. Large images are also read in overlapping sections, which
    /// finds small print that is lost when the whole picture is looked at in one go.
    static func recognize(_ image: CGImage, inSections: Bool = true) async throws -> [RecognizedLine] {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var lines = try await read(image, section: full, of: full.size)
        guard inSections, max(image.width, image.height) > sectionLength * 3 / 2 else { return lines }

        let sections = sections(of: full.size)
        let found = try await withThrowingTaskGroup(of: (Int, [RecognizedLine]).self) { group in
            for (index, section) in sections.enumerated() {
                guard let part = image.cropping(to: section) else { continue }
                group.addTask { (index, try await read(part, section: section, of: full.size)) }
            }
            return try await group.reduce(into: [Int: [RecognizedLine]]()) { $0[$1.0] = $1.1 }
        }
        var hasNewLines = false
        for (index, section) in sections.enumerated() {
            for line in found[index] ?? [] where !touchesInnerEdge(line, of: section, in: full.size) {
                let matches = lines.indices.filter { overlaps(lines[$0], line) }
                if matches.isEmpty {
                    lines.append(line)
                    hasNewLines = true
                } else if matches.count == 1, bounds(line).width >= bounds(lines[matches[0]]).width * 0.97 {
                    // A section shows the same line larger, so it is read better there.
                    lines[matches[0]] = line
                } else if let first = matches.first, case let pieces = matches.map({ bounds(lines[$0]) }).reduce(bounds(lines[first]), { $0.union($1) }),
                          bounds(line).width >= pieces.width * 0.97, pieces.height < bounds(line).height * 1.6 {
                    // The whole picture broke this line into pieces. Pieces on more than one row are different lines.
                    lines[first] = line
                    for index in matches.dropFirst().reversed() { lines.remove(at: index) }
                }
            }
        }
        return hasNewLines ? inReadingOrder(lines, imageSize: full.size) : lines
    }

    /// Top to bottom within a column, and a left column before the one to its right.
    static func inReadingOrder(_ lines: [RecognizedLine], imageSize: CGSize) -> [RecognizedLine] {
        struct Block {
            var lines: [RecognizedLine]
            var box: CGRect
            var last: CGRect
            let isSpanning: Bool
        }
        func shareColumn(_ a: CGRect, _ b: CGRect) -> Bool {
            min(a.maxX, b.maxX) - max(a.minX, b.minX) > 0.3 * min(a.width, b.width)
        }

        // Lines close below one another belong together, and so do lines further apart that start at the same edge.
        func continues(_ last: CGRect, _ box: CGRect) -> Bool {
            guard shareColumn(last, box) else { return false }
            let height = max(last.height, box.height), gap = last.minY - box.maxY
            let isAligned = abs(last.minX - box.minX) * imageSize.width <= height * imageSize.height
            return gap < (isAligned ? 8 : 1.2) * height
        }
        // A heading over two columns, or a line under them, belongs to neither.
        let boxes = lines.map(bounds)
        var sideBySide: [(CGRect, CGRect)] = []
        for (index, a) in boxes.enumerated() {
            for b in boxes[(index + 1)...] where min(a.maxY, b.maxY) > max(a.minY, b.minY) && min(a.maxX, b.maxX) <= max(a.minX, b.minX) {
                sideBySide.append((a, b))
            }
        }
        func spansColumns(_ box: CGRect) -> Bool {
            sideBySide.contains { shareColumn(box, $0.0) && shareColumn(box, $0.1) }
        }
        var blocks: [Block] = []
        for line in lines.sorted(by: { bounds($0).midY > bounds($1).midY }) {
            let box = bounds(line), isSpanning = spansColumns(box)
            let above = blocks.indices.filter {
                continues(blocks[$0].last, box) && blocks[$0].isSpanning == isSpanning
            }
            if let index = above.min(by: { blocks[$0].last.minY < blocks[$1].last.minY }) {
                blocks[index].lines.append(line)
                blocks[index].box = blocks[index].box.union(box)
                blocks[index].last = box
            } else {
                blocks.append(Block(lines: [line], box: box, last: box, isSpanning: isSpanning))
            }
        }

        func comes(_ a: CGRect, before b: CGRect) -> Bool {
            if shareColumn(a, b) { return a.midY > b.midY }
            return min(a.maxY, b.maxY) > max(a.minY, b.minY) && a.midX < b.midX
        }
        var ordered: [RecognizedLine] = []
        while !blocks.isEmpty {
            let free = blocks.indices.filter { index in
                !blocks.indices.contains { $0 != index && comes(blocks[$0].box, before: blocks[index].box) }
            }
            let next = (free.isEmpty ? Array(blocks.indices) : free).max { blocks[$0].box.maxY < blocks[$1].box.maxY }!
            ordered += blocks.remove(at: next).lines
        }
        return ordered
    }

    private static let sectionLength = 2000

    private static func sections(of size: CGSize) -> [CGRect] {
        func starts(_ total: CGFloat) -> (starts: [CGFloat], length: CGFloat) {
            let count = max(1, (total / CGFloat(sectionLength)).rounded(.up))
            let step = total / count
            let length = count == 1 ? total : (step * 1.25).rounded()
            return ((0..<Int(count)).map { min((CGFloat($0) * step).rounded(), total - length) }, length)
        }
        let x = starts(size.width), y = starts(size.height)
        return y.starts.flatMap { top in
            x.starts.map { CGRect(x: $0, y: top, width: x.length, height: y.length) }
        }
    }

    private static func read(_ image: CGImage, section: CGRect, of size: CGSize) async throws -> [RecognizedLine] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeightFraction = 0
        let supported = request.supportedRecognitionLanguages
        let preferred = Locale.preferredLanguages.compactMap { identifier in
            let code = Locale.Language(identifier: identifier).languageCode
            return supported.first { $0.languageCode == code }
        }
        if !preferred.isEmpty { request.recognitionLanguages = preferred }

        // The section is measured from the top of the image, Vision's points from the bottom.
        func place(_ p: NormalizedPoint) -> CGPoint {
            CGPoint(
                x: (section.minX + p.x * section.width) / size.width,
                y: (size.height - section.maxY + p.y * section.height) / size.height
            )
        }
        return try await request.perform(on: image).compactMap { found in
            guard let best = found.topCandidates(1).first, best.confidence >= 0.3,
                  best.string.contains(where: { !$0.isWhitespace }) else { return nil }
            return RecognizedLine(
                text: best.string,
                topLeft: place(found.topLeft),
                topRight: place(found.topRight),
                bottomLeft: place(found.bottomLeft),
                bottomRight: place(found.bottomRight),
                imageSize: size
            ) { range in
                guard let box = best.boundingBox(for: range) else { return nil }
                let topLeft = place(box.topLeft), bottomLeft = place(box.bottomLeft)
                let topRight = place(box.topRight), bottomRight = place(box.bottomRight)
                return (
                    CGPoint(x: (topLeft.x + bottomLeft.x) / 2, y: (topLeft.y + bottomLeft.y) / 2),
                    CGPoint(x: (topRight.x + bottomRight.x) / 2, y: (topRight.y + bottomRight.y) / 2)
                )
            }
        }
    }

    private static func bounds(_ line: RecognizedLine) -> CGRect {
        let xs = [line.topLeft.x, line.topRight.x, line.bottomLeft.x, line.bottomRight.x]
        let ys = [line.topLeft.y, line.topRight.y, line.bottomLeft.y, line.bottomRight.y]
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    private static func overlaps(_ a: RecognizedLine, _ b: RecognizedLine) -> Bool {
        let first = bounds(a), second = bounds(b)
        let shared = first.intersection(second)
        guard !shared.isNull else { return false }
        return shared.width * shared.height > 0.2 * min(first.width * first.height, second.width * second.height)
    }

    /// Text that runs into a cut between sections may be incomplete; the next section has it whole.
    private static func touchesInnerEdge(_ line: RecognizedLine, of section: CGRect, in size: CGSize) -> Bool {
        let box = bounds(line)
        let margin: CGFloat = 4
        let left = box.minX * size.width, right = box.maxX * size.width
        let top = (1 - box.maxY) * size.height, bottom = (1 - box.minY) * size.height
        return (section.minX > 0 && left < section.minX + margin)
            || (section.maxX < size.width && right > section.maxX - margin)
            || (section.minY > 0 && top < section.minY + margin)
            || (section.maxY < size.height && bottom > section.maxY - margin)
    }
}
