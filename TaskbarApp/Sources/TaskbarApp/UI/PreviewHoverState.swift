import Foundation

struct PreviewHoverState {
    var tileInside = false
    var panelInside = false
    var manuallyOpened = false

    var shouldStayOpen: Bool { tileInside || panelInside || manuallyOpened }

    mutating func reset() {
        tileInside = false
        panelInside = false
        manuallyOpened = false
    }
}
