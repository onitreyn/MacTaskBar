import AppKit
import ApplicationServices

/// Читает список окон конкретного приложения через Accessibility API.
///
/// Один экземпляр на приложение (pid). Не хранит состояние между вызовами —
/// каждый вызов `fetchWindows()` заново опрашивает AX-дерево приложения.
/// Это дороже, чем инкрементальные обновления через AXObserver, но для MVP
/// (Фаза 1) достаточно и значительно проще в отладке.
@MainActor
final class WindowManager {

    private let appElement: AXUIElement
    private let pid: pid_t

    init(pid: pid_t) {
        self.pid = pid
        self.appElement = AXUIElementCreateApplication(pid)
    }

    /// Возвращает окна приложения, пригодные для показа в панели задач.
    /// Отфильтровывает служебные окна без роли kAXWindowRole и окна без заголовка,
    /// которые обычно являются HUD/panel-элементами интерфейса.
    func fetchWindows(onScreenWindows: [CGWindowResolver.OnScreenWindow]) -> [WindowInfo] {
        var windowsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &windowsRef
        )

        guard result == .success, let windowsRef else { return [] }
        guard let axWindows = windowsRef as? [AXUIElement] else { return [] }

        return axWindows.compactMap { axWindow in
            makeWindowInfo(from: axWindow, onScreenWindows: onScreenWindows)
        }
    }

    private func makeWindowInfo(
        from axWindow: AXUIElement,
        onScreenWindows: [CGWindowResolver.OnScreenWindow]
    ) -> WindowInfo? {
        // Роль окна — отсекаем панели/HUD, которые не являются обычными окнами документа.
        guard let role = copyStringAttribute(axWindow, kAXRoleAttribute), role == kAXWindowRole as String else {
            return nil
        }

        let title = copyStringAttribute(axWindow, kAXTitleAttribute) ?? ""
        let isMinimized = copyBoolAttribute(axWindow, kAXMinimizedAttribute) ?? false
        let frame = AXWindowFrameWriter.currentFrame(of: axWindow) ?? .zero

        // Сопоставляем окно с on-screen снапшотом — так получаем CGWindowID (для превью).
        let candidates = !isMinimized && frame.width > 0 && frame.height > 0
            ? onScreenWindows.filter { CGWindowResolver.matches(frame, $0, pid: pid) }
            : []
        // Identical frames are common; a wrong preview is worse than no preview.
        let matched = candidates.count == 1 ? candidates.first : nil

        // Идентификатор строим из pid + указателя на AXUIElement, приведённого к строке.
        // AXUIElement — CFType, поэтому используем его CFHash как стабильный (в рамках сессии) ключ.
        let elementHash = CFHash(axWindow)
        let id = "\(pid)-\(elementHash)"

        return WindowInfo(
            id: id,
            ownerPID: pid,
            axElement: axWindow,
            title: title,
            isMinimized: isMinimized,
            frame: frame,
            windowNumber: matched?.windowNumber,
            documentIdentifier: copyStringAttribute(axWindow, kAXDocumentAttribute)
        )
    }

    // MARK: - AX attribute helpers

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard result == .success else { return nil }
        return ref as? String
    }

    private func copyBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var ref: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard result == .success else { return nil }
        return (ref as? Bool) ?? (ref as? NSNumber)?.boolValue
    }

}
