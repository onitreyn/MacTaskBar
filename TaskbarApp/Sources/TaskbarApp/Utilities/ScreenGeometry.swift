import Foundation

enum ScreenGeometry {
    // All coordinates must be expressed in one point-based coordinate system.
    // Prefer the greatest visible intersection, not the center of the window:
    // a large window can span unequal or offset displays with its center in a gap.
    static func bestScreenIndex(window: CGRect, screens: [CGRect]) -> Int? {
        guard !window.isNull, !window.isEmpty else { return nil }
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, screen) in screens.enumerated() {
            let intersection = window.intersection(screen)
            guard !intersection.isNull, !intersection.isEmpty else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestIndex = index
                bestArea = area
            }
        }
        return bestIndex
    }
}
