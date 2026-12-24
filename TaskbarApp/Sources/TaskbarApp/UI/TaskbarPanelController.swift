import AppKit
import Combine

/// Управляет одной панелью на одном экране: создаёт NSPanel, рендерит плитки приложений,
/// подписывается на TaskbarStore и перестраивает содержимое при изменениях.
///
/// Многомониторность (Фаза 2 по архитектуре) добавляется через создание нескольких
/// экземпляров этого контроллера — один на NSScreen. Для MVP используется один
/// экран (main), полноценный менеджер под все NSScreen.screens подключается отдельно.
@MainActor
final class TaskbarPanelController: NSObject {

    private let panel: TaskbarPanel
    private let stackView = NSStackView()
    private let startButton = StartButtonView()
    private let store: TaskbarStore
    private var cancellable: AnyCancellable?
    private var tiles: [AppTileView] = []
    private var tileIDs: [String] = []
    private var lastShowsTitle: Bool?
    private var lastTileWidth: CGFloat?
    private var overflowApps: [RunningAppInfo] = []
    private var overflowButton: NSButton?


    // Геометрия левой зоны с кнопкой "Пуск" (используется и в layout, и в расчёте ширины плиток).
    private let startButtonLeading: CGFloat = 8
    private let startButtonWidth: CGFloat = 32
    private let startButtonGap: CGFloat = 4

    init(screen: NSScreen, store: TaskbarStore) {
        self.panel = TaskbarPanel(screen: screen)
        self.store = store
        super.init()
        setupStackView()
        subscribe()
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func hide() {
        tiles.forEach { $0.stopPreview() }
        panel.orderOut(nil)
    }

    private func setupStackView() {
        guard let contentView = panel.contentView else { return }

        startButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(startButton)

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 4
        // Левый отступ уже обеспечивает кнопка "Пуск", поэтому слева 0.
        stackView.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 8)
        stackView.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(stackView)
        NSLayoutConstraint.activate([
            startButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: startButtonLeading),
            startButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            startButton.widthAnchor.constraint(equalToConstant: startButtonWidth),
            startButton.heightAnchor.constraint(equalToConstant: startButtonWidth),

            stackView.leadingAnchor.constraint(equalTo: startButton.trailingAnchor, constant: startButtonGap),
            stackView.topAnchor.constraint(equalTo: contentView.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            stackView.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor)
        ])
    }

    private func subscribe() {
        cancellable = store.$apps
            .receive(on: DispatchQueue.main)
            .sink { [weak self] apps in
                self?.render(apps: apps)
            }
    }

    private func render(apps: [RunningAppInfo]) {
        let layout = layoutMetrics(appCount: apps.count)
        let shown = Array(apps.prefix(layout.visibleCount))
        overflowApps = Array(apps.dropFirst(layout.visibleCount))
        let ids = shown.map { $0.id }
        // Update existing tiles for changes in focus, previews or pin state.
        if ids == tileIDs, layout.showsTitle == lastShowsTitle,
           layout.tileWidth == lastTileWidth, layout.hasOverflow == (overflowButton != nil) {
            for (tile, app) in zip(tiles, shown) {
                tile.update(app: app, isPinned: app.bundleIdentifier.map { store.isPinned($0) } ?? false)
            }
            return
        }

        for view in stackView.views {
            stackView.removeView(view)
            view.removeFromSuperview()
        }
        tiles.removeAll()
        overflowButton = nil
        tileIDs = ids
        lastShowsTitle = layout.showsTitle
        lastTileWidth = layout.tileWidth
        for app in shown {
            let tile = AppTileView(
                app: app,
                showsTitle: layout.showsTitle,
                isPinned: app.bundleIdentifier.map { store.isPinned($0) } ?? false,
                onClick: { [weak self] tappedApp in
                    self?.handleTileClick(app: tappedApp)
                },
                onSnapToggle: { [weak self] tappedApp in
                    self?.handleSnapToggle(app: tappedApp)
                },
                onMoveToScreen: { [weak self] tappedApp, screenIndex in
                    self?.handleMoveToScreen(app: tappedApp, screenIndex: screenIndex)
                },
                onWindowActivate: { [weak self] tappedApp, window in
                    self?.handleWindowActivate(app: tappedApp, window: window)
                },
                onCloseWindow: { [weak self] tappedApp in
                    self?.handleCloseWindow(app: tappedApp)
                },
                onTerminateApp: { [weak self] tappedApp in
                    self?.handleTerminateApp(app: tappedApp)
                },
                onTogglePin: { [weak self] tappedApp in
                    self?.handleTogglePin(app: tappedApp)
                }
            )
            tile.translatesAutoresizingMaskIntoConstraints = false
            tile.widthAnchor.constraint(equalToConstant: layout.tileWidth).isActive = true
            tile.heightAnchor.constraint(equalToConstant: 32).isActive = true
            stackView.addView(tile, in: .leading)
            tiles.append(tile)
        }

        if layout.hasOverflow {
            let button = NSButton(title: "•••", target: self, action: #selector(showOverflow))
            button.bezelStyle = .rounded
            button.toolTip = L10n.t("taskbar.overflow")
            button.setAccessibilityLabel(L10n.t("taskbar.overflow"))
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 36).isActive = true
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
            stackView.addView(button, in: .leading)
            overflowButton = button
        }
    }

    private func layoutMetrics(appCount: Int) -> TaskbarTileLayout {
        let reserved = startButtonLeading + startButtonWidth + startButtonGap + stackView.edgeInsets.right
        return TaskbarTileLayout.calculate(appCount: appCount,
                                           availableWidth: panel.frame.width - reserved,
                                           spacing: stackView.spacing)
    }

    @objc private func showOverflow() {
        guard let button = overflowButton else { return }
        let menu = NSMenu(title: L10n.t("taskbar.overflow"))
        for app in overflowApps {
            let item = NSMenuItem(title: app.localizedName,
                                  action: #selector(activateOverflowApp(_:)), keyEquivalent: "")
            item.image = app.icon
            item.target = self
            item.representedObject = app
            if app.windows.count > 1 {
                let windowsMenu = NSMenu(title: app.localizedName)
                let appItem = NSMenuItem(title: L10n.t("action.activateApp"),
                                         action: #selector(activateOverflowApp(_:)), keyEquivalent: "")
                appItem.target = self
                appItem.representedObject = app
                windowsMenu.addItem(appItem)
                windowsMenu.addItem(.separator())
                for window in app.windows {
                    let title = window.title.isEmpty ? L10n.t("window.untitled") : window.title
                    let windowItem = NSMenuItem(title: title, action: #selector(activateOverflowWindow(_:)),
                                               keyEquivalent: "")
                    windowItem.target = self
                    windowItem.representedObject = window
                    windowsMenu.addItem(windowItem)
                }
                item.action = nil
                item.submenu = windowsMenu
            }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
    }

    @objc private func activateOverflowApp(_ item: NSMenuItem) {
        guard let app = item.representedObject as? RunningAppInfo else { return }
        DispatchQueue.main.async { [weak self] in self?.handleTileClick(app: app) }
    }

    @objc private func activateOverflowWindow(_ item: NSMenuItem) {
        guard let window = item.representedObject as? WindowInfo else { return }
        DispatchQueue.main.async { [weak self] in self?.store.activate(window: window) }
    }

    private func handleTileClick(app: RunningAppInfo) {
        if app.isRunning {
            // Клик по активному приложению сворачивает его, по неактивному — активирует.
            store.activateOrMinimize(app: app)
        } else if let bundleIdentifier = app.bundleIdentifier {
            // Закреплённое, но не запущенное приложение — запускаем.
            store.launch(bundleIdentifier: bundleIdentifier)
        }
    }

    private func handleTogglePin(app: RunningAppInfo) {
        store.togglePin(app: app)
    }

    private func handleSnapToggle(app: RunningAppInfo) {
        // Та же логика выбора целевого окна, что и у обычного клика активации.
        guard let window = WindowActionService.preferredWindow(in: app) else { return }
        WindowSnapService.shared.toggleSnap(window)
    }

    private func handleMoveToScreen(app: RunningAppInfo, screenIndex: Int) {
        guard let window = WindowActionService.preferredWindow(in: app) else { return }
        WindowScreenMoveService.moveWindow(window, toScreenAt: screenIndex)
    }

    private func handleWindowActivate(app: RunningAppInfo, window: WindowInfo) {
        store.activate(window: window)
    }

    private func handleCloseWindow(app: RunningAppInfo) {
        // Та же логика выбора целевого окна, что и у остальных действий.
        guard let window = WindowActionService.preferredWindow(in: app) else { return }
        store.close(window: window)
    }

    private func handleTerminateApp(app: RunningAppInfo) {
        store.terminateApp(pid: app.pid)
    }
}
