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
    private var overflowApps: [TaskbarItem] = []
    private var overflowButton: NSButton?
    private let overflowPreview = WindowPreviewController()
    private var overflowPreviewItemID: String?
    private var overflowPreviewSignature: [String] = []

    private func previewSignature(_ tile: TaskbarItem) -> [String] {
        tile.app.windows.map { window in
            [window.id, window.title, String(window.isMinimized), window.windowNumber.map { String($0) } ?? "-"].joined(separator: "|")
        }
    }

    private func hideOverflowPreview() {
        overflowPreview.hide()
        overflowPreviewItemID = nil
        overflowPreviewSignature = []
    }


    // Геометрия левой зоны с кнопкой "Пуск" (используется и в layout, и в расчёте ширины плиток).
    private let startButtonLeading: CGFloat = 8
    private let startButtonWidth: CGFloat = 32
    private let startButtonGap: CGFloat = 4

    init(screen: NSScreen, store: TaskbarStore) {
        self.panel = TaskbarPanel(screen: screen)
        self.store = store
        super.init()
        setupStackView()
        startButton.configureTaskbarActions(
            currentMode: { [weak store] in store?.groupingMode ?? .applications },
            changeMode: { [weak store] in store?.setGrouping($0) },
            resetOrder: { [weak store] in store?.resetOrder() }
        )
        subscribe()
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func hide() {
        tiles.forEach { $0.stopPreview() }
        hideOverflowPreview()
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
        cancellable = store.$tiles
            .receive(on: DispatchQueue.main)
            .sink { [weak self] apps in
                self?.render(apps: apps)
            }
    }

    private func render(apps: [TaskbarItem]) {
        let layout = layoutMetrics(appCount: apps.count)
        let shown = Array(apps.prefix(layout.visibleCount))
        overflowApps = Array(apps.dropFirst(layout.visibleCount))
        if overflowPreview.isVisible, let id = overflowPreviewItemID {
            // A hidden tile can disappear or change while its modal preview is open.
            // Close rather than keep stale controls aimed at an obsolete AX element.
            if let current = overflowApps.first(where: { $0.id == id }) {
                if previewSignature(current) != overflowPreviewSignature { hideOverflowPreview() }
            } else {
                hideOverflowPreview()
            }
        }
        let ids = shown.map { $0.id }
        // Update existing tiles for changes in focus, previews or pin state.
        if ids == tileIDs, layout.showsTitle == lastShowsTitle,
           layout.tileWidth == lastTileWidth, layout.hasOverflow == (overflowButton != nil) {
            for (tile, item) in zip(tiles, shown) {
                tile.update(item: item, isPinned: item.app.bundleIdentifier.map { store.isPinned($0) } ?? false)
            }
            return
        }

        hideOverflowPreview()
        for view in stackView.views {
            stackView.removeView(view)
            view.removeFromSuperview()
        }
        tiles.removeAll()
        overflowButton = nil
        tileIDs = ids
        lastShowsTitle = layout.showsTitle
        lastTileWidth = layout.tileWidth
        for item in shown {
            let tile = AppTileView(
                item: item,
                showsTitle: layout.showsTitle,
                isPinned: item.app.bundleIdentifier.map { store.isPinned($0) } ?? false,
                onClick: { [weak self] tappedItem in
                    self?.handleTileClick(item: tappedItem)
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
                },
                onPreviewAction: { [weak self] action, window in
                    self?.handlePreviewAction(action, window: window)
                },
                onReorder: { [weak self] source, target, after in
                    self?.store.moveTile(source, relativeTo: target, after: after)
                },
                onMoveRelative: { [weak self] source, offset in
                    self?.store.moveTile(source, by: offset)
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
        for tile in overflowApps {
            let app = tile.app
            let item = NSMenuItem(title: tile.tooltip, action: nil, keyEquivalent: "")
            item.image = app.icon
            let actions = NSMenu(title: tile.title)
            let activateItem = NSMenuItem(title: L10n.t(app.isRunning ? "action.activateApp" : "action.launch"),
                                          action: #selector(activateOverflowApp(_:)), keyEquivalent: "")
            activateItem.target = self
            activateItem.representedObject = tile
            actions.addItem(activateItem)
            if !app.windows.isEmpty {
                let previewItem = NSMenuItem(title: L10n.t("preview.show"), action: #selector(previewOverflowApp(_:)), keyEquivalent: "")
                previewItem.target = self
                previewItem.representedObject = tile
                actions.addItem(previewItem)
            }
            if app.windows.count > 1 {
                actions.addItem(.separator())
                for window in app.windows {
                    let title = window.title.isEmpty ? L10n.t("window.untitled") : window.title
                    let windowItem = NSMenuItem(title: title, action: #selector(activateOverflowWindow(_:)),
                                               keyEquivalent: "")
                    windowItem.target = self
                    windowItem.representedObject = window
                    actions.addItem(windowItem)
                }
            }
            actions.addItem(.separator())
            let front = NSMenuItem(title: L10n.t("action.moveToFront"), action: #selector(moveOverflowToFront(_:)), keyEquivalent: "")
            front.target = self
            front.representedObject = tile.orderKey
            actions.addItem(front)
            item.submenu = actions
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
    }

    @objc private func previewOverflowApp(_ item: NSMenuItem) {
        guard let tile = item.representedObject as? TaskbarItem else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let anchor = self.overflowButton else { return }
            guard let current = self.overflowApps.first(where: { $0.id == tile.id }) else { return }
            self.overflowPreviewItemID = current.id
            self.overflowPreviewSignature = self.previewSignature(current)
            self.overflowPreview.show(item: current, anchor: anchor, manual: true,
                                      onInsideChange: { _ in },
                                      onDismiss: { [weak self] in self?.hideOverflowPreview() },
                                      onAction: { [weak self] action, window in
                                          guard let self else { return }
                                          self.hideOverflowPreview()
                                          DispatchQueue.main.async { [weak self] in
                                              self?.handlePreviewAction(action, window: window)
                                          }
                                      })
        }
    }

    @objc private func moveOverflowToFront(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        DispatchQueue.main.async { [weak self] in self?.store.moveTileToFront(key) }
    }

    @objc private func activateOverflowApp(_ item: NSMenuItem) {
        guard let tile = item.representedObject as? TaskbarItem else { return }
        DispatchQueue.main.async { [weak self] in self?.handleTileClick(item: tile) }
    }

    @objc private func activateOverflowWindow(_ item: NSMenuItem) {
        guard let window = item.representedObject as? WindowInfo else { return }
        DispatchQueue.main.async { [weak self] in self?.store.activate(window: window) }
    }

    private func handleTileClick(item: TaskbarItem) {
        let app = item.app
        if app.isRunning {
            // Клик по активному приложению сворачивает его, по неактивному — активирует.
            store.activateOrMinimize(app: app, exactWindow: item.individualWindow)
        } else if let bundleIdentifier = app.bundleIdentifier {
            // Закреплённое, но не запущенное приложение — запускаем.
            store.launch(bundleIdentifier: bundleIdentifier)
        }
    }

    private func handlePreviewAction(_ action: WindowPreviewAction, window: WindowInfo) {
        switch action {
        case .activate: store.activate(window: window)
        case .minimize: store.minimize(window: window)
        case .fill: WindowSnapService.shared.toggleSnap(window)
        case .close: store.close(window: window)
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
