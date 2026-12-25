import AppKit
import ScreenCaptureKit

/// Разовый (по требованию) захват превью окна по CGWindowID через ScreenCaptureKit —
/// не постоянный стрим. Требует разрешение Screen Recording; при его отсутствии тихо
/// возвращает nil, UI просто не показывает превью.
///
/// Заимствовано из macTaskbar (https://github.com/damonroberts95/macTaskbar),
/// лицензия MIT, адаптировано под нашу архитектуру.
@MainActor
final class ThumbnailProvider {

    static let shared = ThumbnailProvider()

    private init() {}

    func captureThumbnails(for windows: [WindowInfo], onImage: (String, NSImage) -> Void) async {
        guard #available(macOS 14.0, *), CGPreflightScreenCaptureAccess(), !Task.isCancelled else { return }
        let candidates = windows.filter { !$0.isMinimized && $0.windowNumber != nil }
        guard !candidates.isEmpty else { return }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              !Task.isCancelled else { return }
        for window in candidates {
            guard !Task.isCancelled else { return }
            guard let scWindow = content.windows.first(where: {
                $0.windowID == window.windowNumber && $0.owningApplication?.processID == window.ownerPID
            }) else { continue }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            let width = max(scWindow.frame.width, 1)
            let height = max(scWindow.frame.height, 1)
            let scale = min(640 / width, 400 / height, 1)
            config.width = max(Int(width * scale), 1)
            config.height = max(Int(height * scale), 1)
            config.showsCursor = false
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                  !Task.isCancelled else { continue }
            onImage(window.id, NSImage(cgImage: image, size: scWindow.frame.size))
        }
    }
}
