import Foundation
import ApplicationServices
import XCTest
@testable import TaskbarApp

final class TaskbarPresentationTests: XCTestCase {
    private func window(_ id: String, title: String, pid: pid_t = 123, document: String? = nil) -> WindowInfo {
        WindowInfo(id: id, ownerPID: pid, axElement: AXUIElementCreateApplication(pid),
                   title: title, isMinimized: false, frame: .zero, windowNumber: nil,
                   documentIdentifier: document)
    }

    private func app(_ name: String, pid: pid_t = 123, running: Bool = true,
                     windows: [WindowInfo], focused: String? = nil) -> RunningAppInfo {
        RunningAppInfo(pid: pid, bundleIdentifier: "com.example." + name, localizedName: name,
                       icon: nil, windows: windows, isActive: focused != nil,
                       focusedWindowID: focused, isRunning: running)
    }

    func testGroupedAndWindowModesPreservePinnedLauncherAndFocus() {
        let first = window("w1", title: "First")
        let second = window("w2", title: "Second")
        let editor = app("Editor", windows: [first, second], focused: "w2")
        let launcher = app("Pinned", pid: 0, running: false, windows: [])
        let p = TaskbarPresentation()
        let grouped = p.items(from: [launcher, editor], mode: .applications, saved: [])
        XCTAssertEqual(grouped.map(\.title), ["Pinned", "Editor"])
        XCTAssertEqual(grouped.last?.app.windows.count, 2)
        XCTAssertFalse(grouped.last?.individualWindow ?? true)
        let split = p.items(from: [launcher, editor], mode: .windows, saved: [])
        XCTAssertEqual(split.map(\.title), ["Pinned", "First", "Second"])
        XCTAssertEqual(split.map { $0.app.isActive }, [false, false, true])
        XCTAssertTrue(split[1].individualWindow)
        XCTAssertEqual(Set([split[1].windowOrdinal, split[2].windowOrdinal].compactMap { $0 }), Set([1, 2]))
        XCTAssertEqual(split[1].app.windows.map(\.id), ["w1"])
        XCTAssertTrue(split[2].tooltip.hasPrefix("Editor - Second (#"))
        XCTAssertFalse(split[0].app.isRunning)
    }

    func testDuplicateWindowTitleKeysSurviveRefreshAndRename() {
        let p = TaskbarPresentation()
        let a = window("one", title: "Same")
        let b = window("two", title: "Same")
        let initial = p.items(from: [app("Browser", windows: [a, b])], mode: .windows, saved: [])
        XCTAssertEqual(Set(initial.map(\.orderKey)).count, 2)
        let keyA = initial[0].orderKey
        let keyB = initial[1].orderKey
        var renamed = b
        renamed.title = "Renamed"
        let refreshed = p.items(from: [app("Browser", windows: [renamed, a])],
                                mode: .windows, saved: [keyA, keyB])
        XCTAssertEqual(refreshed.map(\.orderKey), [keyA, keyB])
        XCTAssertEqual(refreshed.map(\.title), ["Same", "Renamed"])
    }

    func testExistingIdentityIsReservedBeforeNewDuplicateArrives() {
        let p = TaskbarPresentation()
        let a = window("existing", title: "Same")
        let original = p.items(from: [app("Browser", windows: [a])], mode: .windows, saved: [])
        let b = window("new", title: "Same")
        let refreshed = p.items(from: [app("Browser", windows: [b, a])], mode: .windows, saved: [])
        XCTAssertEqual(refreshed.last?.orderKey, original.first?.orderKey)
        XCTAssertNotEqual(refreshed.first?.orderKey, refreshed.last?.orderKey)
    }

    func testDocumentOrderRestoresAcrossNewAXIdentifiers() {
        let firstSession = TaskbarPresentation()
        let a = window("old-1", title: "Untitled", document: "file:///example/a.txt")
        let b = window("old-2", title: "Untitled", document: "file:///example/b.txt")
        let initial = firstSession.items(from: [app("Editor", windows: [a, b])], mode: .windows, saved: [])
        let saved = initial.map(\.orderKey).reversed()
        let secondSession = TaskbarPresentation()
        let reopened = secondSession.items(from: [app("Editor", pid: 456, windows: [
            window("new-1", title: "A", pid: 456, document: "file:///example/a.txt"),
            window("new-2", title: "B", pid: 456, document: "file:///example/b.txt")
        ])], mode: .windows, saved: Array(saved))
        XCTAssertEqual(reopened.map(\.title), ["B", "A"])
        XCTAssertTrue(reopened.allSatisfy { !$0.orderKey.contains("file:") })
    }

    func testGroupOrderSurvivesProcessIDChangeAndModeHasIndependentOrder() {
        let p = TaskbarPresentation()
        let a = app("A", windows: [window("a", title: "A")])
        let b = app("B", pid: 456, windows: [window("b", title: "B", pid: 456)])
        let initial = p.items(from: [a, b], mode: .applications, saved: [])
        let groupedOrder = initial.map(\.orderKey).reversed()
        let windowMode = p.items(from: [a, b], mode: .windows, saved: [])
        XCTAssertEqual(windowMode.map(\.title), ["A", "B"])
        let reopened = TaskbarPresentation().items(from: [
            app("A", pid: 789, windows: [window("new-a", title: "A", pid: 789)]), b
        ], mode: .applications, saved: Array(groupedOrder))
        XCTAssertEqual(reopened.map(\.title), ["B", "A"])
    }

    func testMovingBeforeAndAfterPreservesClosedEntries() {
        let saved = ["A", "closed", "B", "C"]
        let visible = ["A", "B", "C", "D"]
        let moved = TaskbarOrdering.moving("C", relativeTo: "A", after: false, visible: visible, saved: saved)!
        XCTAssertEqual(moved, ["C", "A", "closed", "B", "D"])
        XCTAssertEqual(TaskbarOrdering.ordered(visible, saved: moved), ["C", "A", "B", "D"])
        XCTAssertEqual(TaskbarOrdering.ordered(visible + ["closed"], saved: moved), moved)
        let after = TaskbarOrdering.moving("A", relativeTo: "D", after: true, visible: visible, saved: moved)
        XCTAssertEqual(after, ["C", "closed", "B", "D", "A"])
        XCTAssertNil(TaskbarOrdering.moving("A", relativeTo: "A", after: false, visible: visible, saved: saved))
        XCTAssertNil(TaskbarOrdering.moving("missing", relativeTo: "A", after: true, visible: visible, saved: saved))
    }

    func testHoverStateRetainsPanelDuringPointerTransferAndManualOpen() {
        var state = PreviewHoverState()
        XCTAssertFalse(state.shouldStayOpen)
        state.tileInside = true
        XCTAssertTrue(state.shouldStayOpen)
        state.tileInside = false
        XCTAssertFalse(state.shouldStayOpen) // UI starts a grace-period timer, not immediate dismissal.
        state.panelInside = true
        XCTAssertTrue(state.shouldStayOpen)
        state.panelInside = false
        XCTAssertFalse(state.shouldStayOpen)
        state.manuallyOpened = true
        XCTAssertTrue(state.shouldStayOpen)
        state.reset()
        XCTAssertFalse(state.shouldStayOpen)
    }
}
