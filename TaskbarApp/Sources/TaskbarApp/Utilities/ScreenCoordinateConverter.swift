import AppKit

/// Конвертация координат между двумя системами, используемыми в приложении:
/// - Cocoa: origin — нижний левый угол ГЛАВНОГО экрана, Y растёт вверх.
///   В этой системе заданы `NSScreen.frame` и `NSScreen.visibleFrame`.
/// - Quartz: origin — верхний левый угол ГЛАВНОГО экрана, Y растёт вниз.
///   В этой системе заданы координаты, которые возвращает и принимает
///   Accessibility API (`kAXPositionAttribute` и т.п.) и `CGWindowListCopyWindowInfo`.
///
/// Все методы статические и не хранят состояния — единственная "магия" здесь
/// в выборе якоря системы координат: используем `NSScreen.screens.first`
/// (экран с origin (0,0) в Cocoa, физически содержащий menu bar), а НЕ
/// `NSScreen.main` (тот следует за клавиатурным фокусом — см. ARCHITECTURE.md,
/// уже наступали на эти грабли при позиционировании панели).
enum ScreenCoordinateConverter {

    static func cocoaToQuartz(_ rect: CGRect) -> CGRect {
        let referenceHeight = NSScreen.screens.first?.frame.height ?? rect.height
        return CGRect(
            x: rect.origin.x,
            y: referenceHeight - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    /// Обратная операция. Cocoa <-> Quartz конвертация симметрична относительно
    /// той же формулы (переворот вокруг референсной высоты), поэтому повторное
    /// применение той же формулы даёт обратное преобразование.
    static func quartzToCocoa(_ rect: CGRect) -> CGRect {
        cocoaToQuartz(rect)
    }

    /// Select the physical display with the largest window intersection.
    /// Fallback is optional because moving an off-screen window must not be a no-op.
    static func screenContaining(quartzFrame: CGRect, fallbackToMain: Bool = true) -> NSScreen? {
        let screens = NSScreen.screens
        let frames = screens.map { cocoaToQuartz($0.frame) }
        if let index = ScreenGeometry.bestScreenIndex(window: quartzFrame, screens: frames) {
            return screens[index]
        }
        return fallbackToMain ? NSScreen.main : nil
    }

    /// Высота системного menu bar в points. Меню-бар есть на КАЖДОМ экране
    /// (macOS с «Displays have separate Spaces»), но `NSScreen.visibleFrame`
    /// вычитает его только у основного экрана — поэтому для вторичных экранов
    /// нельзя полагаться на visibleFrame и нужна отдельная константа.
    /// Вычисляем по главному экрану как разницу frame/visibleFrame сверху —
    /// это надёжнее, чем `NSApp.mainMenu?.menuBarHeight` (тот возвращал разные
    /// значения в рантайме приложения: то 30, то 33, при реальных ~34).
    static var menuBarHeight: CGFloat {
        guard let primary = NSScreen.screens.first else { return 0 }
        return primary.frame.maxY - primary.visibleFrame.maxY
    }
}
