import AppKit

/// Плитка одного приложения в панели задач: иконка + (опционально) название +
/// бейдж количества окон + клик для активации.
///
/// `showsTitle` управляет компактным режимом: когда места на панели мало и
/// плитки сжимаются до иконок, название скрывается (см. TaskbarPanelController).
final class AppTileView: NSView, NSDraggingSource {

    private var item: TaskbarItem
    private var app: RunningAppInfo { item.app }
    private let showsTitle: Bool
    private var isPinned: Bool
    private let onClick: (TaskbarItem) -> Void
    private let onSnapToggle: (RunningAppInfo) -> Void
    private let onMoveToScreen: (RunningAppInfo, Int) -> Void
    private let onWindowActivate: (RunningAppInfo, WindowInfo) -> Void
    private let onCloseWindow: (RunningAppInfo) -> Void
    private let onTerminateApp: (RunningAppInfo) -> Void
    private let onTogglePin: (RunningAppInfo) -> Void
    private let onPreviewAction: (WindowPreviewAction, WindowInfo) -> Void
    private let onReorder: (String, String, Bool) -> Void
    private let onMoveRelative: (String, Int) -> Void

    private let imageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let activeIndicator = NSView()
    private let countBadge = NSView()
    private let countBadgeLabel = NSTextField(labelWithString: "")

    private let preview = WindowPreviewController()
    private var hoverState = PreviewHoverState()
    private var previewTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?

    private static let dragType = NSPasteboard.PasteboardType("com.local.taskbarapp.tile-order")
    private let dropMarker = NSView()
    private var mouseDownPoint: NSPoint?
    private var isDraggingTile = false
    private var dropAfter = false

    init(
        item: TaskbarItem,
        showsTitle: Bool,
        isPinned: Bool,
        onClick: @escaping (TaskbarItem) -> Void,
        onSnapToggle: @escaping (RunningAppInfo) -> Void,
        onMoveToScreen: @escaping (RunningAppInfo, Int) -> Void,
        onWindowActivate: @escaping (RunningAppInfo, WindowInfo) -> Void,
        onCloseWindow: @escaping (RunningAppInfo) -> Void,
        onTerminateApp: @escaping (RunningAppInfo) -> Void,
        onTogglePin: @escaping (RunningAppInfo) -> Void,
        onPreviewAction: @escaping (WindowPreviewAction, WindowInfo) -> Void,
        onReorder: @escaping (String, String, Bool) -> Void,
        onMoveRelative: @escaping (String, Int) -> Void
    ) {
        self.item = item
        self.showsTitle = showsTitle
        self.isPinned = isPinned
        self.onClick = onClick
        self.onSnapToggle = onSnapToggle
        self.onMoveToScreen = onMoveToScreen
        self.onWindowActivate = onWindowActivate
        self.onCloseWindow = onCloseWindow
        self.onTerminateApp = onTerminateApp
        self.onTogglePin = onTogglePin
        self.onPreviewAction = onPreviewAction
        self.onReorder = onReorder
        self.onMoveRelative = onMoveRelative
        super.init(frame: .zero)
        setupSubviews()
        toolTip = item.tooltip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.tooltip)
        registerForDraggedTypes([Self.dragType])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func setupSubviews() {
        wantsLayer = true
        layer?.cornerRadius = 6

        imageView.image = app.icon
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        if showsTitle {
            titleLabel.stringValue = item.title
            titleLabel.font = .systemFont(ofSize: 12)
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.translatesAutoresizingMaskIntoConstraints = false
            addSubview(titleLabel)
        }

        activeIndicator.wantsLayer = true
        activeIndicator.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        activeIndicator.layer?.cornerRadius = 1.5
        activeIndicator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(activeIndicator)
        activeIndicator.isHidden = !app.isActive

        setupCountBadge()

        var constraints: [NSLayoutConstraint] = [
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 22),
            imageView.heightAnchor.constraint(equalToConstant: 22),

            activeIndicator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            activeIndicator.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            activeIndicator.widthAnchor.constraint(equalToConstant: 14),
            activeIndicator.heightAnchor.constraint(equalToConstant: 3),

            countBadge.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            countBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
        ]

        if showsTitle {
            constraints += [
                imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                titleLabel.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 6),
                // Оставляем запас справа под бейдж количества окон.
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -18),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            ]
        } else {
            constraints += [
                imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            ]
        }

        NSLayoutConstraint.activate(constraints)

        dropMarker.wantsLayer = true
        dropMarker.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dropMarker.layer?.cornerRadius = 1.5
        dropMarker.isHidden = true
        addSubview(dropMarker)

        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
    }

    deinit {
        previewTask?.cancel()
        dismissTask?.cancel()
    }

    /// Keep a tile alive across store snapshots; avoid losing its hover/menu state.
    func update(item: TaskbarItem, isPinned: Bool) {
        let oldPreview = previewSignature
        self.item = item
        self.isPinned = isPinned
        imageView.image = app.icon
        titleLabel.stringValue = item.title
        toolTip = item.tooltip
        setAccessibilityLabel(item.tooltip)
        activeIndicator.isHidden = !app.isActive
        refreshBadge()
        needsDisplay = true
        if oldPreview != previewSignature, preview.isVisible {
            if app.windows.isEmpty { stopPreview() }
            else { showPreview(manual: hoverState.manuallyOpened) }
        }
    }

    // MARK: - Interactive hover preview

    private struct PreviewSignature: Equatable {
        let id: String
        let title: String
        let minimized: Bool
        let windowNumber: CGWindowID?
    }

    private var previewSignature: [PreviewSignature] {
        app.windows.map { PreviewSignature(id: $0.id, title: $0.title,
                                          minimized: $0.isMinimized, windowNumber: $0.windowNumber) }
    }

    override func mouseEntered(with event: NSEvent) {
        hoverState.tileInside = true
        dismissTask?.cancel()
        guard !isDraggingTile, !preview.isVisible, !app.windows.isEmpty else { return }
        previewTask?.cancel()
        previewTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self, self.hoverState.tileInside,
                  !self.isDraggingTile else { return }
            self.showPreview(manual: false)
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoverState.tileInside = false
        previewTask?.cancel()
        schedulePreviewDismissal()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopPreview() }
        super.viewWillMove(toWindow: newWindow)
    }

    func stopPreview() {
        hoverState.reset()
        previewTask?.cancel()
        dismissTask?.cancel()
        preview.hide()
    }

    private func schedulePreviewDismissal() {
        dismissTask?.cancel()
        guard !hoverState.shouldStayOpen else { return }
        // Grace period allows the mouse to move over the gap into the panel.
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled, let self, !self.hoverState.shouldStayOpen else { return }
            self.stopPreview()
        }
    }

    private func showPreview(manual: Bool) {
        guard app.isRunning, !app.windows.isEmpty, window != nil else { return }
        hoverState.manuallyOpened = manual
        preview.show(item: item, anchor: self, manual: manual,
                     onInsideChange: { [weak self] inside in
                         guard let self else { return }
                         self.hoverState.panelInside = inside
                         if inside { self.dismissTask?.cancel() }
                         else { self.schedulePreviewDismissal() }
                     }, onDismiss: { [weak self] in self?.stopPreview() },
                     onAction: { [weak self] action, window in
                         guard let self else { return }
                         self.stopPreview()
                         DispatchQueue.main.async { [onPreviewAction = self.onPreviewAction] in
                             onPreviewAction(action, window)
                         }
                     })
    }

    // MARK: - Mouse and drag ordering

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            mouseDownPoint = nil
            return
        }
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        isDraggingTile = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !isDraggingTile else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - start.x, point.y - start.y) >= 5 else { return }
        isDraggingTile = true
        stopPreview()
        let pasteboard = NSPasteboardItem()
        pasteboard.setString(item.orderKey, forType: Self.dragType)
        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboard)
        let image = app.icon ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: item.title)
        draggingItem.setDraggingFrame(NSRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36),
                                      contents: image)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil }
        guard mouseDownPoint != nil, !isDraggingTile,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        handleClick()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDraggingTile = false
        mouseDownPoint = nil
        dropMarker.isHidden = true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrop(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrop(sender) }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropMarker.isHidden = true }

    private func updateDrop(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource as? AppTileView != nil,
              let source = sender.draggingPasteboard.string(forType: Self.dragType),
              source != item.orderKey else {
            dropMarker.isHidden = true
            return []
        }
        let location = convert(sender.draggingLocation, from: nil)
        dropAfter = location.x > bounds.midX
        dropMarker.frame = NSRect(x: dropAfter ? bounds.maxX - 3 : bounds.minX,
                                  y: 3, width: 3, height: max(1, bounds.height - 6))
        dropMarker.isHidden = false
        return .move
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        updateDrop(sender) == .move
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropMarker.isHidden = true }
        guard sender.draggingSource as? AppTileView != nil,
              let source = sender.draggingPasteboard.string(forType: Self.dragType),
              source != item.orderKey else { return false }
        let target = item.orderKey
        let after = dropAfter
        DispatchQueue.main.async { [onReorder] in onReorder(source, target, after) }
        return true
    }

    override func accessibilityPerformPress() -> Bool {
        handleClick()
        return true
    }

    private func refreshBadge() {
        let count = app.windows.count
        if let ordinal = item.windowOrdinal {
            countBadge.isHidden = false
            countBadge.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
            countBadgeLabel.stringValue = ordinal > 99 ? "99+" : String(ordinal)
        } else {
            countBadge.isHidden = count <= 1
            countBadge.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.85).cgColor
            countBadgeLabel.stringValue = count > 9 ? "9+" : String(count)
        }
    }

    private func setupCountBadge() {

        countBadge.wantsLayer = true
        countBadge.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.85).cgColor
        countBadge.layer?.cornerRadius = 7
        countBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(countBadge)

        refreshBadge()
        countBadgeLabel.font = .systemFont(ofSize: 9, weight: .bold)
        countBadgeLabel.textColor = .white
        countBadgeLabel.alignment = .center
        countBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        countBadge.addSubview(countBadgeLabel)

        NSLayoutConstraint.activate([
            countBadge.widthAnchor.constraint(equalToConstant: 14),
            countBadge.heightAnchor.constraint(equalToConstant: 14),
            countBadgeLabel.centerXAnchor.constraint(equalTo: countBadge.centerXAnchor),
            countBadgeLabel.centerYAnchor.constraint(equalTo: countBadge.centerYAnchor),
        ])
    }

    @objc private func handleClick() {
        stopPreview()
        onClick(item)
    }

    /// Стандартный AppKit-механизм показа контекстного меню по правому клику —
    /// не конфликтует с `NSClickGestureRecognizer`, который обрабатывает
    /// обычный (левый) клик активации окна.
    override func menu(for event: NSEvent) -> NSMenu? {
        stopPreview()
        let menu = NSMenu()

        if app.isRunning {
            buildRunningMenu(menu)
        } else {
            // Закреплённое, но не запущенное приложение — только запуск и открепление.
            menu.addItem(plainItem(title: L10n.t("action.launch"), action: #selector(handleLaunch)))
            menu.addItem(.separator())
            menu.addItem(plainItem(title: L10n.t("action.unpin"), action: #selector(handleTogglePin)))
        }

        menu.addItem(.separator())
        menu.addItem(plainItem(title: L10n.t("action.moveLeft"), action: #selector(moveTileLeft)))
        menu.addItem(plainItem(title: L10n.t("action.moveRight"), action: #selector(moveTileRight)))
        menu.items.forEach { $0.target = self }
        return menu
    }

    private func buildRunningMenu(_ menu: NSMenu) {
        menu.addItem(plainItem(title: L10n.t("preview.show"), action: #selector(handleShowPreview)))
        menu.addItem(.separator())
        // Если у приложения несколько окон — выводим их списком в начале меню,
        // чтобы можно было переключиться на конкретное окно (как у браузера).
        if app.windows.count > 1 {
            for window in app.windows {
                let item = NSMenuItem(title: "", action: #selector(handleWindowActivate(_:)), keyEquivalent: "")
                item.attributedTitle = windowListTitle(for: window)
                item.representedObject = window
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        menu.addItem(
            menuItem(title: L10n.t("action.snap"), dotColor: .systemPurple, action: #selector(handleSnapToggle))
        )

        // Пункты переноса на экран показываем, только если экранов больше
        // одного — иначе перенос "на экран 1" при единственном мониторе
        // бессмысленен и только загромождает меню.
        let screens = NSScreen.screens
        if screens.count > 1 {
            menu.addItem(.separator())
            // "Бежевый" — #D2B48C (tan). Системного named-цвета beige в AppKit нет.
            let beige = NSColor(srgbRed: 0.82, green: 0.71, blue: 0.55, alpha: 1.0)
            for index in screens.indices {
                let item = menuItem(
                    title: String(format: L10n.t("action.moveToScreen"), index + 1),
                    dotColor: beige,
                    action: #selector(handleMoveToScreen(_:))
                )
                item.tag = index
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        menu.addItem(
            menuItem(title: L10n.t("action.closeWindow"), dotColor: .systemOrange, action: #selector(handleCloseWindow))
        )
        menu.addItem(
            menuItem(title: L10n.t("action.quitApp"), dotColor: .systemRed, action: #selector(handleTerminateApp))
        )

        menu.addItem(.separator())
        menu.addItem(
            plainItem(title: isPinned ? L10n.t("action.unpin") : L10n.t("action.pin"), action: #selector(handleTogglePin))
        )
    }

    /// Заголовок пункта списка окон: цветная точка (зелёная — обычное,
    /// серая — свёрнутое) + название окна, обрезанное по длине.
    private func windowListTitle(for window: WindowInfo) -> NSAttributedString {
        let dotColor: NSColor = window.isMinimized ? .systemGray : .systemGreen

        var title = window.title.isEmpty ? L10n.t("window.untitled") : window.title
        if title.count > 50 {
            title = String(title.prefix(50)) + "…"
        }

        let attributed = NSMutableAttributedString(string: "●  \(title)")
        attributed.addAttribute(
            .foregroundColor,
            value: dotColor,
            range: NSRange(location: 0, length: 1)
        )
        return attributed
    }

    /// Пункт меню с цветной жирной точкой "●" перед названием.
    private func menuItem(title: String, dotColor: NSColor, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")

        let fullTitle = "●  \(title)"
        let attributed = NSMutableAttributedString(string: fullTitle)
        attributed.addAttribute(
            .foregroundColor,
            value: dotColor,
            range: NSRange(location: 0, length: 1)
        )
        item.attributedTitle = attributed
        return item
    }

    /// Обычный пункт меню без цветной точки (для pin/unpin/launch).
    private func plainItem(title: String, action: Selector) -> NSMenuItem {
        NSMenuItem(title: title, action: action, keyEquivalent: "")
    }

    // ВАЖНО: все действия контекстного меню откладываем на следующий tick
    // run loop через `DispatchQueue.main.async`. Причина: NSMenu запускает
    // собственный modal tracking session на закрытие; если внутри его
    // completion-обработчика (куда попадают #selector-действия пунктов меню)
    // сразу вызвать активацию ДРУГОГО приложения (`NSRunningApplication.activate`),
    // AppKit ещё не закончил возвращать фокус нашему процессу после закрытия
    // меню — и этот системный возврат фокуса "перебивает" нашу активацию,
    // окно визуально не поднимается поверх остальных. Обычный клик по плитке
    // (через NSClickGestureRecognizer, без NSMenu) этой проблемы не имеет —
    // там нет modal tracking session меню. Отложенный вызов даёт AppKit
    // время завершить закрытие меню до того, как мы дёргаем активацию.

    @objc private func handleSnapToggle() {
        DispatchQueue.main.async { [onSnapToggle, app] in
            onSnapToggle(app)
        }
    }

    @objc private func handleMoveToScreen(_ sender: NSMenuItem) {
        let screenIndex = sender.tag
        DispatchQueue.main.async { [onMoveToScreen, app] in
            onMoveToScreen(app, screenIndex)
        }
    }

    @objc private func handleWindowActivate(_ sender: NSMenuItem) {
        guard let window = sender.representedObject as? WindowInfo else { return }
        DispatchQueue.main.async { [onWindowActivate, app, window] in
            onWindowActivate(app, window)
        }
    }

    @objc private func handleCloseWindow() {
        DispatchQueue.main.async { [onCloseWindow, app] in
            onCloseWindow(app)
        }
    }

    @objc private func handleTerminateApp() {
        DispatchQueue.main.async { [onTerminateApp, app] in
            onTerminateApp(app)
        }
    }

    @objc private func handleTogglePin() {
        DispatchQueue.main.async { [onTogglePin, app] in
            onTogglePin(app)
        }
    }

    @objc private func handleLaunch() {
        DispatchQueue.main.async { [onClick, item] in onClick(item) }
    }

    @objc private func handleShowPreview() {
        DispatchQueue.main.async { [weak self] in self?.showPreview(manual: true) }
    }

    @objc private func moveTileLeft() {
        let key = item.orderKey
        DispatchQueue.main.async { [onMoveRelative] in onMoveRelative(key, -1) }
    }

    @objc private func moveTileRight() {
        let key = item.orderKey
        DispatchQueue.main.async { [onMoveRelative] in onMoveRelative(key, 1) }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = app.isActive
            ? NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
            : NSColor.clear.cgColor
    }
}
