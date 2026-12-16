import CoreGraphics

/// A row's stable ID paired with its top offset from the scroll viewport top.
/// Offsets are measured in the single scroll container's coordinate space with
/// container padding removed; the top visible row may have a negative offset.
struct ReaderSearchReadingAnchor: Equatable, Sendable {
    let id: String
    let offset: CGFloat

    init(id: String, offset: CGFloat) {
        self.id = id
        self.offset = offset
    }
}

/// Pure reading-anchor policy for result/summary insertions. Scroll position
/// itself stays view-owned; this only decides when to preserve it, which row
/// to fall back to, and the single correction to apply.
enum ReaderSearchAnchorPolicy {
    /// Positions within 1pt of the container top count as the top.
    static let topTolerance: CGFloat = 1

    /// Only a reader who has scrolled away from the top or has an active
    /// keyboard selection is pinned. At the top with no selection, insertions
    /// above the list naturally enter view and Y remains 0.
    static func shouldMaintain(oldY: CGFloat, keyboardSelectionActive: Bool) -> Bool {
        oldY > topTolerance || keyboardSelectionActive
    }

    /// Snapshot captured before a layout change.
    struct Snapshot: Equatable, Sendable {
        let anchor: ReaderSearchReadingAnchor
        /// Old displayed rows (including the anchor) in reading order. Used to
        /// choose the next, then previous, surviving neighbor if the anchor row
        /// disappears. Offsets are not needed for neighbors because a fallback
        /// only restores the viewport near the saved offset.
        let visibleIDs: [String]

        init(anchor: ReaderSearchReadingAnchor, visibleIDs: [String]) {
            self.anchor = anchor
            var ordered = visibleIDs
            if !ordered.contains(anchor.id) {
                ordered.insert(anchor.id, at: 0)
            }
            self.visibleIDs = ordered
        }
    }

    /// Returns nil at the top without keyboard selection so no correction is
    /// scheduled and Y stays at 0.
    static func capture(
        oldY: CGFloat,
        keyboardSelectionActive: Bool,
        anchor: ReaderSearchReadingAnchor,
        visibleIDs: [String]
    ) -> Snapshot? {
        guard shouldMaintain(oldY: oldY, keyboardSelectionActive: keyboardSelectionActive) else {
            return nil
        }
        return Snapshot(anchor: anchor, visibleIDs: visibleIDs)
    }

    /// Resolves the saved anchor against the rows present after the layout
    /// change. The original row wins when still present; otherwise the next
    /// surviving old neighbor is preferred, then the previous one. The saved
    /// offset is reused so only the viewport is restored; selection is never
    /// changed here.
    static func resolve(
        _ snapshot: Snapshot?,
        currentVisibleIDs: [String]
    ) -> ReaderSearchReadingAnchor? {
        guard let snapshot else { return nil }
        let current = Set(currentVisibleIDs)
        let saved = snapshot.anchor
        if current.contains(saved.id) { return saved }
        guard let index = snapshot.visibleIDs.firstIndex(of: saved.id) else {
            guard let fallback = snapshot.visibleIDs.first(where: { current.contains($0) }) else {
                return nil
            }
            return ReaderSearchReadingAnchor(id: fallback, offset: saved.offset)
        }
        if index + 1 < snapshot.visibleIDs.count {
            for id in snapshot.visibleIDs[(index + 1)...] where current.contains(id) {
                return ReaderSearchReadingAnchor(id: id, offset: saved.offset)
            }
        }
        if index > 0 {
            for id in snapshot.visibleIDs[..<index].reversed() where current.contains(id) {
                return ReaderSearchReadingAnchor(id: id, offset: saved.offset)
            }
        }
        return nil
    }

    /// One-shot, no-animation correction:
    /// `newY = clamp(currentY + newOffset - oldOffset, 0...maxY)`.
    ///
    /// `currentY` is the new layout's actual scroll amount, including any
    /// adjustment the system already applied. If the system already reached
    /// 178 while the row offset stayed -8, the delta is zero and it stays 178.
    static func correctedY(
        currentY: CGFloat,
        savedOffset: CGFloat,
        currentOffset: CGFloat,
        maxY: CGFloat
    ) -> CGFloat {
        let limit = max(0, maxY)
        let target = currentY + currentOffset - savedOffset
        return min(max(target, 0), limit)
    }

    /// Dragging or reader-initiated movement since capture suppresses the
    /// correction instead of fighting the reader.
    static func correctedY(
        currentY: CGFloat,
        savedOffset: CGFloat,
        currentOffset: CGFloat,
        maxY: CGFloat,
        isDragging: Bool,
        userMoved: Bool
    ) -> CGFloat? {
        guard !isDragging, !userMoved else { return nil }
        return correctedY(
            currentY: currentY,
            savedOffset: savedOffset,
            currentOffset: currentOffset,
            maxY: maxY
        )
    }

    /// After a correction, the transient return-to-summary affordance is only
    /// eligible when the reading position actually sits below the top.
    static func shouldOfferReturnToSummary(settledY: CGFloat) -> Bool {
        settledY > topTolerance
    }

    /// Only keyboard navigation should scroll a selection into view; a hover,
    /// batch insert or in-viewport selection must not recenter it.
    static func shouldScrollSelectionIntoView(
        keyboardInitiated: Bool,
        isVisibleInViewport: Bool
    ) -> Bool {
        keyboardInitiated && !isVisibleInViewport
    }
}
