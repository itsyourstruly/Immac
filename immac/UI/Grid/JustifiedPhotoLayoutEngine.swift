import Foundation
import CoreGraphics
import AppKit

struct LayoutSectionHeader: Sendable, Equatable {
    let sectionIndex: Int
    let monthKey: String
    let title: String
    let frame: CGRect
    let sectionMaxY: CGFloat
}

struct LayoutSection: Sendable {
    let sectionIndex: Int
    let monthKey: String
    let title: String
    let headerFrame: CGRect?
    let items: [AssetRecord]
    let itemFrames: [CGRect]
    let minY: CGFloat
    let maxY: CGFloat
}

struct JustifiedGridLayoutResult: Sendable {
    let sections: [LayoutSection]
    let totalHeight: CGFloat
    let contentWidth: CGFloat
    let groupByMonth: Bool
    let assetIndexPaths: [String: IndexPath]
    let monthMarkers: [LayoutMonthMarker]

    static let empty = JustifiedGridLayoutResult(
        sections: [],
        totalHeight: 0,
        contentWidth: 0,
        groupByMonth: true,
        assetIndexPaths: [:],
        monthMarkers: []
    )

    func frame(for indexPath: IndexPath) -> CGRect? {
        guard sections.indices.contains(indexPath.section) else { return nil }
        let sec = sections[indexPath.section]
        guard sec.itemFrames.indices.contains(indexPath.item) else { return nil }
        return sec.itemFrames[indexPath.item]
    }

    func asset(at indexPath: IndexPath) -> AssetRecord? {
        guard sections.indices.contains(indexPath.section) else { return nil }
        let sec = sections[indexPath.section]
        guard sec.items.indices.contains(indexPath.item) else { return nil }
        return sec.items[indexPath.item]
    }

    func monthMarker(atScrollY y: CGFloat) -> LayoutMonthMarker? {
        guard !monthMarkers.isEmpty else { return nil }
        var low = 0
        var high = monthMarkers.count - 1
        var best = 0
        while low <= high {
            let mid = (low + high) / 2
            if monthMarkers[mid].offsetY <= y + 8 {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return monthMarkers[best]
    }
}

struct LayoutMonthMarker: Sendable, Equatable, Identifiable {
    let monthKey: String
    let title: String
    let offsetY: CGFloat
    let sectionMaxY: CGFloat

    var id: String { monthKey }
}

/// Pure O(N) justified aspect-ratio layout calculator driven strictly by GRDB metadata dimensions.
/// Supports selection-aware Apple Photos-style expansion with guaranteed non-overlapping multi-select repositioning.
enum JustifiedPhotoLayoutEngine {
    static let defaultSpacing: CGFloat = 4
    static let defaultHorizontalInset: CGFloat = 12
    static let multiSelectHorizontalInset: CGFloat = 4
    static let defaultTopInset: CGFloat = 14
    static let defaultHeaderHeight: CGFloat = 36
    static let defaultHeaderBottomSpacing: CGFloat = 8
    static let defaultSectionBottomSpacing: CGFloat = 18

    static func computeLayout(
        assets: [AssetRecord],
        containerWidth: CGFloat,
        targetRowHeight: CGFloat,
        groupByMonth: Bool,
        matchAspect: Bool = true,
        targetColumns: Int? = nil,
        selectedIds: Set<String> = [],
        spacing: CGFloat = defaultSpacing,
        horizontalInset: CGFloat = defaultHorizontalInset,
        headerHeight: CGFloat = defaultHeaderHeight,
        headerBottomSpacing: CGFloat = defaultHeaderBottomSpacing,
        sectionBottomSpacing: CGFloat = defaultSectionBottomSpacing
    ) -> JustifiedGridLayoutResult {
        let isMultiSelect = selectedIds.count > 1
        let activeInset = isMultiSelect ? multiSelectHorizontalInset : horizontalInset
        let usableWidth = max(120, containerWidth - activeInset * 2)

        guard !assets.isEmpty else {
            return JustifiedGridLayoutResult(
                sections: [],
                totalHeight: 0,
                contentWidth: containerWidth,
                groupByMonth: groupByMonth,
                assetIndexPaths: [:],
                monthMarkers: []
            )
        }

        let baseUsableWidth = max(120, containerWidth - horizontalInset * 2)
        let effectiveCols: Int? = targetColumns.map { max(1, $0) }
        let safeTargetRowHeight: CGFloat
        if let cols = effectiveCols {
            let colGaps = CGFloat(max(0, cols - 1)) * spacing
            if matchAspect {
                safeTargetRowHeight = max(64, min((baseUsableWidth - colGaps) / (CGFloat(cols) * 1.18), 720))
            } else {
                safeTargetRowHeight = max(64, min((baseUsableWidth - colGaps) / CGFloat(cols), 720))
            }
        } else {
            safeTargetRowHeight = max(80, min(targetRowHeight, 720))
        }
        let squareCols = effectiveCols ?? max(2, Int((baseUsableWidth / safeTargetRowHeight).rounded()))
        let squareCellSize = max(48, (baseUsableWidth - CGFloat(max(0, squareCols - 1)) * spacing) / CGFloat(squareCols))
        let grouped: [(monthKey: String, title: String, items: [AssetRecord])]
        if groupByMonth {
            var order: [String] = []
            var buckets: [String: [AssetRecord]] = [:]
            for asset in assets {
                let key = asset.monthKey
                if buckets[key] == nil {
                    order.append(key)
                    buckets[key] = []
                }
                buckets[key]?.append(asset)
            }
            grouped = order.map { key in
                (monthKey: key, title: MediaFormatting.monthDisplayTitle(from: key), items: buckets[key] ?? [])
            }
        } else {
            grouped = [(monthKey: "all", title: "", items: assets)]
        }

        var cursorY: CGFloat = groupByMonth ? horizontalInset : defaultTopInset
        var sections: [LayoutSection] = []
        sections.reserveCapacity(grouped.count)
        var assetIndexPaths: [String: IndexPath] = [:]
        assetIndexPaths.reserveCapacity(assets.count)
        var monthMarkers: [LayoutMonthMarker] = []
        var seenMonths = Set<String>()

        for (sectionIdx, group) in grouped.enumerated() {
            let sectionStartY = cursorY
            let headerFrame: CGRect?
            if groupByMonth {
                headerFrame = CGRect(
                    x: 0,
                    y: cursorY,
                    width: containerWidth,
                    height: headerHeight
                )
                cursorY += headerHeight + headerBottomSpacing
            } else {
                headerFrame = nil
            }

            let items = group.items
            var frames: [CGRect] = Array(repeating: .zero, count: items.count)
            var rowStart = 0

            while rowStart < items.count {
                var aspectSum: CGFloat = 0
                var rowEnd = rowStart

                // Row membership is computed from base horizontalInset so selecting/deselecting never
                // unpredictably jumps items across different rows.
                if !matchAspect {
                    rowEnd = min(items.count, rowStart + squareCols)
                    aspectSum = CGFloat(rowEnd - rowStart)
                } else {
                    while rowEnd < items.count {
                        let ratio = CGFloat(items[rowEnd].aspectRatio)
                        let nextSum = aspectSum + ratio
                        let gaps = CGFloat(rowEnd - rowStart) * spacing
                        let projectedWidth = nextSum * safeTargetRowHeight + gaps

                        aspectSum = nextSum
                        rowEnd += 1

                        if projectedWidth >= baseUsableWidth {
                            break
                        }
                    }
                }

                let rowCount = rowEnd - rowStart
                let rowRange = rowStart..<rowEnd
                let selectedInRow = rowRange.filter { selectedIds.contains(items[$0].id) }
                let rowHasSelection = !selectedInRow.isEmpty

                let totalGaps = CGFloat(max(0, rowCount - 1)) * spacing
                let isLastRow = (rowEnd == items.count)
                let naturalWidth = aspectSum * safeTargetRowHeight + totalGaps

                let baseRowHeight: CGFloat
                let justify: Bool
                if !matchAspect {
                    baseRowHeight = squareCellSize
                    justify = (rowCount == squareCols)
                } else if isLastRow && naturalWidth < baseUsableWidth * 0.72 {
                    baseRowHeight = safeTargetRowHeight
                    justify = false
                } else {
                    baseRowHeight = max(48, (baseUsableWidth - totalGaps) / max(aspectSum, 0.01))
                    justify = true
                }

                if isMultiSelect && rowHasSelection {
                    // Multi-select non-overlapping layout:
                    // Reduce side margins, expand selected items clearly (~7%), add breathing room
                    // vertically and between two selected neighbors. All other gaps stay as they are.
                    let isSelected = rowRange.map { selectedIds.contains(items[$0].id) }
                    let gaps = zip(isSelected, isSelected.dropFirst()).map { $0 && $1 ? spacing + 4 : spacing } + [0]
                    let rowGaps = gaps.reduce(0, +)
                    let multiScale: CGFloat = 1.07
                    let extraVerticalPad: CGFloat = 7.0

                    // Add breathing space above row so expanded selected tiles never touch the row above
                    cursorY += extraVerticalPad

                    // Compute natural base widths and desired widths
                    var desiredWidths: [CGFloat] = []
                    desiredWidths.reserveCapacity(rowCount)
                    var desiredSum: CGFloat = 0
                    for i in rowRange {
                        let ratio: CGFloat = matchAspect ? CGFloat(items[i].aspectRatio) : 1.0
                        let baseW = ratio * baseRowHeight
                        let isSel = selectedIds.contains(items[i].id)
                        let w = isSel ? (baseW * multiScale) : baseW
                        desiredWidths.append(w)
                        desiredSum += w
                    }

                    // Scale row cleanly if needed so all expanded selected items + unselected neighbors fit inside
                    // the reduced-margin container width with zero overlap.
                    let availableForTiles = max(60, usableWidth - rowGaps)
                    let fitScale: CGFloat
                    if justify || desiredSum > availableForTiles {
                        fitScale = availableForTiles / max(desiredSum, 1)
                    } else {
                        fitScale = 1.0
                    }

                    let rowHeight = (baseRowHeight * min(1.0, fitScale)).rounded()
                    let selectedHeight = (rowHeight * multiScale).rounded()
                    let verticalDelta = max(0, selectedHeight - rowHeight)

                    var cursorX = activeInset
                    for (localIdx, i) in rowRange.enumerated() {
                        let isSel = selectedIds.contains(items[i].id)
                        let itemWidth: CGFloat
                        if (justify || desiredSum > availableForTiles) && localIdx == rowCount - 1 {
                            itemWidth = max(1, (activeInset + usableWidth) - cursorX)
                        } else {
                            itemWidth = max(1, (desiredWidths[localIdx] * fitScale).rounded())
                        }
                        let itemHeight = isSel ? selectedHeight : rowHeight
                        let itemY = isSel ? cursorY : (cursorY + (verticalDelta / 2.0).rounded())
                        frames[i] = CGRect(x: cursorX, y: itemY, width: itemWidth, height: itemHeight)
                        assetIndexPaths[items[i].id] = IndexPath(item: i, section: sectionIdx)

                        if !groupByMonth {
                            let mKey = items[i].monthKey
                            if !seenMonths.contains(mKey) {
                                seenMonths.insert(mKey)
                                monthMarkers.append(
                                    LayoutMonthMarker(
                                        monthKey: mKey,
                                        title: MediaFormatting.monthDisplayTitle(from: mKey),
                                        offsetY: cursorY,
                                        sectionMaxY: cursorY + selectedHeight
                                    )
                                )
                            }
                        }
                        cursorX += itemWidth + gaps[localIdx]
                    }

                    cursorY += selectedHeight + spacing + extraVerticalPad
                } else {
                    // Normal row: keep tile frame exact so single-selected items expand strictly in-place
                    // via centered CALayer scale transform (zero origin jump or re-centering artifact).
                    let rowInset = horizontalInset
                    let rowHeightRounded = baseRowHeight.rounded()
                    var cursorX = rowInset
                    for i in rowRange {
                        let ratio: CGFloat = matchAspect ? CGFloat(items[i].aspectRatio) : 1.0
                        let itemWidth: CGFloat
                        if justify && i == rowEnd - 1 {
                            itemWidth = max(1, (rowInset + baseUsableWidth) - cursorX)
                        } else {
                            itemWidth = max(1, (ratio * baseRowHeight).rounded())
                        }

                        let frame = CGRect(x: cursorX, y: cursorY, width: itemWidth, height: rowHeightRounded)
                        frames[i] = frame
                        assetIndexPaths[items[i].id] = IndexPath(item: i, section: sectionIdx)

                        if !groupByMonth {
                            let mKey = items[i].monthKey
                            if !seenMonths.contains(mKey) {
                                seenMonths.insert(mKey)
                                monthMarkers.append(
                                    LayoutMonthMarker(
                                        monthKey: mKey,
                                        title: MediaFormatting.monthDisplayTitle(from: mKey),
                                        offsetY: cursorY,
                                        sectionMaxY: cursorY + rowHeightRounded
                                    )
                                )
                            }
                        }

                        cursorX += itemWidth + spacing
                    }

                    cursorY += rowHeightRounded + spacing
                }

                rowStart = rowEnd
            }

            let sectionMaxY = max(sectionStartY, cursorY - spacing)
            if groupByMonth {
                monthMarkers.append(
                    LayoutMonthMarker(
                        monthKey: group.monthKey,
                        title: group.title,
                        offsetY: sectionStartY,
                        sectionMaxY: sectionMaxY
                    )
                )
            }

            sections.append(
                LayoutSection(
                    sectionIndex: sectionIdx,
                    monthKey: group.monthKey,
                    title: group.title,
                    headerFrame: headerFrame,
                    items: items,
                    itemFrames: frames,
                    minY: sectionStartY,
                    maxY: sectionMaxY
                )
            )

            cursorY = sectionMaxY + (groupByMonth ? sectionBottomSpacing : horizontalInset)
        }

        if !groupByMonth && monthMarkers.isEmpty, let first = assets.first {
            monthMarkers.append(
                LayoutMonthMarker(
                    monthKey: first.monthKey,
                    title: MediaFormatting.monthDisplayTitle(from: first.monthKey),
                    offsetY: 0,
                    sectionMaxY: cursorY
                )
            )
        }

        return JustifiedGridLayoutResult(
            sections: sections,
            totalHeight: cursorY + 24,
            contentWidth: containerWidth,
            groupByMonth: groupByMonth,
            assetIndexPaths: assetIndexPaths,
            monthMarkers: monthMarkers
        )
    }
}
