import ApplicationServices

/// Подписка на AX-события окон одного приложения (per-pid): создание/уничтожение,
/// смена заголовка, минимизация/разминимизация, смена фокуса.
///
/// Системного «окна изменились»-уведомления не существует, поэтому регистрируем
/// отдельного AXObserver на каждый pid. Это событийный аналог поллинга в
/// `TaskbarStore` — изменения подхватываются мгновенно, а периодический опрос
/// остаётся только как self-heal подстраховка (медленнее, чем был поллинг).
///
/// Заимствовано из macTaskbar (https://github.com/damonroberts95/macTaskbar),
/// лицензия MIT, адаптировано под нашу архитектуру.
final class AXWindowObserver {

    private let observer: AXObserver
    private let onEvent: () -> Void
    private var observedWindows: [String: AXUIElement] = [:]

    private static let applicationNotifications: [CFString] = [
        kAXWindowCreatedNotification as CFString,
        kAXFocusedWindowChangedNotification as CFString
    ]

    private static let windowNotifications: [CFString] = [
        kAXUIElementDestroyedNotification as CFString,
        kAXTitleChangedNotification as CFString,
        kAXWindowMiniaturizedNotification as CFString,
        kAXWindowDeminiaturizedNotification as CFString,
        kAXMovedNotification as CFString,
        kAXResizedNotification as CFString
    ]

    /// Возвращает nil, если не удалось создать observer (например, процесс ещё
    /// не готов отдавать AX-дерево) — вызывающий код просто пропускает такой pid.
    init?(pid: pid_t, onEvent: @escaping () -> Void) {
        self.onEvent = onEvent

        var observerRef: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<AXWindowObserver>.fromOpaque(refcon).takeUnretainedValue().onEvent()
        }

        guard AXObserverCreate(pid, callback, &observerRef) == .success, let observerRef else {
            return nil
        }
        self.observer = observerRef

        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for notification in Self.applicationNotifications {
            AXObserverAddNotification(observerRef, appElement, notification, refcon)
        }

        // Observer доставляет события через собственный run loop source; подключаем
        // его к главному run loop, чтобы callback'и приходили в main thread.
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observerRef), .defaultMode)
    }

    /// Window-level notifications are registered against the actual window element.
    /// The periodic refresh remains a fallback for unsupported notifications.
    func synchronize(windows: [WindowInfo]) {
        let currentIDs = Set(windows.map { $0.id })
        for id in Array(observedWindows.keys) where !currentIDs.contains(id) {
            guard let element = observedWindows.removeValue(forKey: id) else { continue }
            for notification in Self.windowNotifications {
                AXObserverRemoveNotification(observer, element, notification)
            }
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for window in windows where observedWindows[window.id] == nil {
            observedWindows[window.id] = window.axElement
            for notification in Self.windowNotifications {
                AXObserverAddNotification(observer, window.axElement, notification, refcon)
            }
        }
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }
}
