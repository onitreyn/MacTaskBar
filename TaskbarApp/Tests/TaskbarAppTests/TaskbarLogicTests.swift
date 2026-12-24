import Foundation
import XCTest
@testable import TaskbarApp

final class TaskbarLogicTests: XCTestCase {
    func testOperationSupersessionAndCleanup() {
        let coordinator = WindowFrameOperationCoordinator()
        let oldA = coordinator.begin(for: "A")
        let currentB = coordinator.begin(for: "B")
        let currentA = coordinator.begin(for: "A")
        XCTAssertFalse(coordinator.isCurrent(oldA, for: "A"))
        XCTAssertTrue(coordinator.isCurrent(currentA, for: "A"))
        XCTAssertTrue(coordinator.isCurrent(currentB, for: "B"))
        coordinator.finish(oldA, for: "A")
        XCTAssertTrue(coordinator.isCurrent(currentA, for: "A"))
        coordinator.finish(currentA, for: "A")
        XCTAssertFalse(coordinator.isCurrent(currentA, for: "A"))
    }

    func testEmptyAndSpaciousLayout() {
        let empty = TaskbarTileLayout.calculate(appCount: 0, availableWidth: 400)
        XCTAssertEqual(empty.visibleCount, 0)
        XCTAssertFalse(empty.hasOverflow)
        let spacious = TaskbarTileLayout.calculate(appCount: 3, availableWidth: 600)
        XCTAssertEqual(spacious.visibleCount, 3)
        XCTAssertEqual(spacious.tileWidth, 140)
        XCTAssertTrue(spacious.showsTitle)
    }

    func testCompactLayout() {
        let compact = TaskbarTileLayout.calculate(appCount: 4, availableWidth: 220)
        XCTAssertEqual(compact.visibleCount, 4)
        XCTAssertEqual(compact.tileWidth, 52)
        XCTAssertFalse(compact.showsTitle)
        XCTAssertFalse(compact.hasOverflow)
    }

    func testOverflowKeepsEveryButtonInsideAvailableSpace() {
        for width in [CGFloat(320), 500, 720, 1280, 1440, 1920] {
            for count in 1...150 {
                let layout = TaskbarTileLayout.calculate(appCount: count, availableWidth: width)
                XCTAssertGreaterThanOrEqual(layout.tileWidth, 44)
                XCTAssertLessThanOrEqual(layout.tileWidth, 140)
                XCTAssertEqual(layout.hasOverflow, layout.visibleCount < count)
                let gaps = layout.hasOverflow ? layout.visibleCount : max(0, layout.visibleCount - 1)
                let used = CGFloat(layout.visibleCount) * layout.tileWidth
                    + CGFloat(gaps) * 4 + (layout.hasOverflow ? 36 : 0)
                XCTAssertLessThanOrEqual(used, width + 0.001)
            }
        }
    }

    func testOverflowOnlyOnVeryNarrowLayout() {
        let layout = TaskbarTileLayout.calculate(appCount: 10, availableWidth: 36)
        XCTAssertTrue(layout.hasOverflow)
        XCTAssertEqual(layout.visibleCount, 0)
    }

    func testScreenSelectionUsesLargestIntersectionAndRecognizesOffscreen() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1400, height: 900),
            CGRect(x: -1000, y: 800, width: 1000, height: 800)
        ]
        let onPrimary = CGRect(x: -200, y: 760, width: 600, height: 300)
        XCTAssertEqual(ScreenGeometry.bestScreenIndex(window: onPrimary, screens: screens), 0)
        let mostlySecond = CGRect(x: -800, y: 850, width: 1200, height: 250)
        XCTAssertEqual(ScreenGeometry.bestScreenIndex(window: mostlySecond, screens: screens), 1)
        XCTAssertNil(ScreenGeometry.bestScreenIndex(window: CGRect(x: 5000, y: 5000, width: 300, height: 200), screens: screens))
    }
}
