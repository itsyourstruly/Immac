import Foundation
import AppKit
import CoreGraphics

final class JustifiedCollectionViewLayout: NSCollectionViewLayout {
    var selectedIds: Set<String> = []
    var layoutResult: JustifiedGridLayoutResult = .empty {
        didSet {
            invalidateLayout()
        }
    }

    override var collectionViewContentSize: NSSize {
        NSSize(
            width: max(layoutResult.contentWidth, collectionView?.enclosingScrollView?.contentSize.width ?? 0),
            height: max(layoutResult.totalHeight, 1)
        )
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        false
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        var attributes: [NSCollectionViewLayoutAttributes] = []

        for section in layoutResult.sections {
            if section.maxY < rect.minY - 80 { continue }
            if section.minY > rect.maxY + 80 { break }

            if layoutResult.groupByMonth, let headerFrame = section.headerFrame {
                if headerFrame.intersects(rect.insetBy(dx: 0, dy: -4)) {
                    let headerAttr = NSCollectionViewLayoutAttributes(
                        forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                        with: IndexPath(item: 0, section: section.sectionIndex)
                    )
                    headerAttr.frame = headerFrame
                    headerAttr.zIndex = 0
                    attributes.append(headerAttr)
                }
            }

            let frames = section.itemFrames
            var low = 0
            var high = frames.count - 1
            var startIndex = 0
            while low <= high {
                let mid = (low + high) / 2
                if frames[mid].maxY < rect.minY - 24 {
                    low = mid + 1
                } else {
                    startIndex = mid
                    high = mid - 1
                }
            }

            for i in startIndex..<frames.count {
                let frame = frames[i]
                if frame.minY > rect.maxY + 24 {
                    break
                }
                if frame.intersects(rect.insetBy(dx: -24, dy: -24)) {
                    let attr = NSCollectionViewLayoutAttributes(
                        forItemWith: IndexPath(item: i, section: section.sectionIndex)
                    )
                    attr.frame = frame
                    let isSelected = selectedIds.contains(section.items[i].id)
                    attr.zIndex = isSelected ? 5 : 0
                    attributes.append(attr)
                }
            }
        }
        return attributes
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard let frame = layoutResult.frame(for: indexPath) else { return nil }
        let attr = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        attr.frame = frame
        if let asset = layoutResult.asset(at: indexPath) {
            attr.zIndex = selectedIds.contains(asset.id) ? 5 : 0
        } else {
            attr.zIndex = 0
        }
        return attr
    }

    override func layoutAttributesForSupplementaryView(
        ofKind elementKind: NSCollectionView.SupplementaryElementKind,
        at indexPath: IndexPath
    ) -> NSCollectionViewLayoutAttributes? {
        guard elementKind == NSCollectionView.elementKindSectionHeader,
              layoutResult.groupByMonth,
              layoutResult.sections.indices.contains(indexPath.section) else {
            return nil
        }
        let section = layoutResult.sections[indexPath.section]
        guard let baseFrame = section.headerFrame else { return nil }
        let attr = NSCollectionViewLayoutAttributes(
            forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
            with: IndexPath(item: 0, section: section.sectionIndex)
        )
        attr.frame = baseFrame
        attr.zIndex = 0
        return attr
    }
}
