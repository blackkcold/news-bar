import CoreGraphics
import XCTest
@testable import NewsBar

final class ReaderSearchReadingAnchorTests: XCTestCase {
    func testTopWithoutSelectionAllowsPrepend() {
        XCTAssertFalse(ReaderSearchAnchorPolicy.shouldMaintain(oldY: 0, keyboardSelectionActive: false))
        XCTAssertFalse(ReaderSearchAnchorPolicy.shouldMaintain(oldY: 1, keyboardSelectionActive: false))
        XCTAssertTrue(ReaderSearchAnchorPolicy.shouldMaintain(oldY: 1.01, keyboardSelectionActive: false))
        XCTAssertTrue(ReaderSearchAnchorPolicy.shouldMaintain(oldY: 0, keyboardSelectionActive: true))

        let snapshot = ReaderSearchAnchorPolicy.capture(
            oldY: 0,
            keyboardSelectionActive: false,
            anchor: ReaderSearchReadingAnchor(id: "local:0", offset: 0),
            visibleIDs: ["local:0", "local:1"]
        )
        XCTAssertNil(snapshot)
    }

    func testSelectedTopRowIsAnchored() throws {
        let snapshot = try XCTUnwrap(ReaderSearchAnchorPolicy.capture(
            oldY: 0,
            keyboardSelectionActive: true,
            anchor: ReaderSearchReadingAnchor(id: "local:0", offset: 0),
            visibleIDs: ["local:0", "local:1"]
        ))
        let resolved = ReaderSearchAnchorPolicy.resolve(
            snapshot,
            currentVisibleIDs: ["web:new", "local:0", "local:1"]
        )
        XCTAssertEqual(resolved, ReaderSearchReadingAnchor(id: "local:0", offset: 0))
    }

    func testFifthRowSurvivesPrependAndCorrectionIsIdempotent() {
        let saved = ReaderSearchReadingAnchor(id: "local:4", offset: -8)
        let snapshot = ReaderSearchAnchorPolicy.capture(
            oldY: 120,
            keyboardSelectionActive: false,
            anchor: saved,
            visibleIDs: ["local:4", "local:5"]
        )
        let resolved = ReaderSearchAnchorPolicy.resolve(
            snapshot,
            currentVisibleIDs: ["web:0", "web:1", "local:4", "local:5"]
        )
        XCTAssertEqual(resolved?.id, "local:4")
        XCTAssertEqual(resolved?.offset, CGFloat(-8))

        let newY = ReaderSearchAnchorPolicy.correctedY(
            currentY: 120,
            savedOffset: -8,
            currentOffset: 50,
            maxY: 1000
        )
        XCTAssertEqual(newY, 178)

        // The system already moved to 178 and the row offset remains -8:
        // the delta is zero, so the correction must not add 58 again.
        let alreadyAdjusted = ReaderSearchAnchorPolicy.correctedY(
            currentY: 178,
            savedOffset: -8,
            currentOffset: -8,
            maxY: 1000
        )
        XCTAssertEqual(alreadyAdjusted, 178)
    }

    func testCorrectionClampsAndRespectsDragOrUserMovement() {
        XCTAssertEqual(
            ReaderSearchAnchorPolicy.correctedY(currentY: 10, savedOffset: 0, currentOffset: 100, maxY: 500),
            110
        )
        XCTAssertEqual(
            ReaderSearchAnchorPolicy.correctedY(currentY: 10, savedOffset: 0, currentOffset: -100, maxY: 500),
            0
        )
        XCTAssertEqual(
            ReaderSearchAnchorPolicy.correctedY(currentY: 490, savedOffset: 0, currentOffset: 100, maxY: 500),
            500
        )
        XCTAssertEqual(
            ReaderSearchAnchorPolicy.correctedY(currentY: 10, savedOffset: 0, currentOffset: 100, maxY: -5),
            0
        )

        XCTAssertNil(ReaderSearchAnchorPolicy.correctedY(
            currentY: 120,
            savedOffset: -8,
            currentOffset: 50,
            maxY: 1000,
            isDragging: true,
            userMoved: false
        ))
        XCTAssertNil(ReaderSearchAnchorPolicy.correctedY(
            currentY: 120,
            savedOffset: -8,
            currentOffset: 50,
            maxY: 1000,
            isDragging: false,
            userMoved: true
        ))
        XCTAssertEqual(
            ReaderSearchAnchorPolicy.correctedY(
                currentY: 120,
                savedOffset: -8,
                currentOffset: 50,
                maxY: 1000,
                isDragging: false,
                userMoved: false
            ),
            178
        )
    }

    func testMissingAnchorPrefersNextOldNeighborThenPrevious() {
        let primary = ReaderSearchReadingAnchor(id: "r1", offset: -20)
        let snapshot = ReaderSearchAnchorPolicy.Snapshot(
            anchor: primary,
            visibleIDs: ["r0", "r1", "r2", "r3"]
        )

        XCTAssertEqual(
            ReaderSearchAnchorPolicy.resolve(snapshot, currentVisibleIDs: ["r0", "r2", "r3"]),
            ReaderSearchReadingAnchor(id: "r2", offset: -20)
        )
        XCTAssertEqual(
            ReaderSearchAnchorPolicy.resolve(snapshot, currentVisibleIDs: ["r0"]),
            ReaderSearchReadingAnchor(id: "r0", offset: -20)
        )
        XCTAssertNil(ReaderSearchAnchorPolicy.resolve(snapshot, currentVisibleIDs: ["other"]))
        XCTAssertNil(ReaderSearchAnchorPolicy.resolve(nil, currentVisibleIDs: ["r1"]))
    }

    func testReturnAffordanceAndKeyboardScrollingRules() {
        XCTAssertFalse(ReaderSearchAnchorPolicy.shouldOfferReturnToSummary(settledY: 0))
        XCTAssertFalse(ReaderSearchAnchorPolicy.shouldOfferReturnToSummary(settledY: 1))
        XCTAssertTrue(ReaderSearchAnchorPolicy.shouldOfferReturnToSummary(settledY: 1.5))

        XCTAssertFalse(ReaderSearchAnchorPolicy.shouldScrollSelectionIntoView(
            keyboardInitiated: false,
            isVisibleInViewport: false
        ))
        XCTAssertFalse(ReaderSearchAnchorPolicy.shouldScrollSelectionIntoView(
            keyboardInitiated: true,
            isVisibleInViewport: true
        ))
        XCTAssertTrue(ReaderSearchAnchorPolicy.shouldScrollSelectionIntoView(
            keyboardInitiated: true,
            isVisibleInViewport: false
        ))
    }
}
