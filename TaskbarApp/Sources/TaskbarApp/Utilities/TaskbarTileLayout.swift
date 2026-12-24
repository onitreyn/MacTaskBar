import Foundation

struct TaskbarTileLayout {
    let visibleCount: Int
    let tileWidth: CGFloat
    let showsTitle: Bool
    let hasOverflow: Bool

    static func calculate(appCount: Int, availableWidth: CGFloat, spacing: CGFloat = 4,
                          minWidth: CGFloat = 44, maxWidth: CGFloat = 140,
                          overflowWidth: CGFloat = 36) -> Self {
        guard appCount > 0 else {
            return Self(visibleCount: 0, tileWidth: maxWidth, showsTitle: true, hasOverflow: false)
        }
        let count = CGFloat(appCount)
        let required = count * minWidth + max(0, count - 1) * spacing
        let overflow = required > availableWidth
        let visible: Int
        let remaining: CGFloat
        if overflow {
            // Every visible tile needs its width plus a gap before the overflow button.
            remaining = max(0, availableWidth - overflowWidth)
            visible = min(appCount, max(0, Int(remaining / (minWidth + spacing))))
        } else {
            remaining = availableWidth
            visible = appCount
        }
        let gapCount = overflow ? visible : max(visible - 1, 0)
        let width = visible > 0
            ? min(maxWidth, max(minWidth, (remaining - CGFloat(gapCount) * spacing) / CGFloat(visible)))
            : minWidth
        return Self(visibleCount: visible, tileWidth: width, showsTitle: width >= 84, hasOverflow: overflow)
    }
}
