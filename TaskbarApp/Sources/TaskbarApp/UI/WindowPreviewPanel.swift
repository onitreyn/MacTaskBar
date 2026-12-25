import AppKit

enum WindowPreviewAction {
    case activate, minimize, fill, close
}

@MainActor
private final class PreviewPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onResignKey: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onEscape?() }

    override func resignKey() {
        super.resignKey()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isKeyWindow else { return }
            self.onResignKey?()
        }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() }
        else { super.keyDown(with: event) }
    }
}

@MainActor
private final class PreviewTrackingView: NSView {
    var onInsideChange: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { onInsideChange?(true) }
    override func mouseExited(with event: NSEvent) { onInsideChange?(false) }
}

@MainActor
private final class PreviewDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class PreviewActionButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class PreviewHeaderView: NSView {
    private let onClose: () -> Void
    override var isFlipped: Bool { true }

    init(frame: NSRect, title: String, onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init(frame: frame)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 12, y: 8, width: max(1, frame.width - 50), height: 18)
        addSubview(label)
        let close = PreviewActionButton(title: "×", target: self, action: #selector(closePanel))
        close.bezelStyle = .rounded
        close.frame = NSRect(x: frame.width - 34, y: 4, width: 28, height: 26)
        close.toolTip = L10n.t("preview.dismiss")
        close.setAccessibilityLabel(L10n.t("preview.dismiss"))
        addSubview(close)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
    @objc private func closePanel() { onClose() }
}

@MainActor
private final class WindowPreviewCard: NSView {
    private let info: WindowInfo
    private let onAction: (WindowPreviewAction, WindowInfo) -> Void
    private let thumbnail = PreviewActionButton()
    private let status = NSTextField(labelWithString: "")
    var primaryControl: NSButton { thumbnail }
    override var isFlipped: Bool { true }

    init(frame: NSRect, info: WindowInfo, appIcon: NSImage?,
         onAction: @escaping (WindowPreviewAction, WindowInfo) -> Void) {
        self.info = info
        self.onAction = onAction
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor

        let title = info.title.isEmpty ? L10n.t("window.untitled") : info.title
        thumbnail.frame = NSRect(x: 8, y: 8, width: 110, height: frame.height - 16)
        thumbnail.isBordered = false
        thumbnail.imagePosition = .imageOnly
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.image = appIcon ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: title)
        thumbnail.target = self
        thumbnail.action = #selector(activate)
        thumbnail.toolTip = title
        thumbnail.setAccessibilityLabel(L10n.t("preview.activate") + ": " + title)
        addSubview(thumbnail)

        let x: CGFloat = 126
        let available = max(1, frame.width - x - 8)
        let label = NSTextField(labelWithString: title)
        label.frame = NSRect(x: x, y: 10, width: available, height: 18)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = title
        addSubview(label)

        status.frame = NSRect(x: x, y: 32, width: available, height: 17)
        status.font = .systemFont(ofSize: 10)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.stringValue = info.isMinimized ? L10n.t("preview.minimized") : L10n.t("preview.noThumbnail")
        addSubview(status)

        let symbols: [(String, String, Selector)] = [
            ("↗", "preview.activate", #selector(activate)),
            ("−", "preview.minimize", #selector(minimize)),
            ("□", "action.snap", #selector(fill)),
            ("×", "action.closeWindow", #selector(closeWindow))
        ]
        for (index, action) in symbols.enumerated() {
            let width = min(34, (available - 9) / 4)
            let button = PreviewActionButton(title: action.0, target: self, action: action.2)
            button.bezelStyle = .rounded
            button.frame = NSRect(x: x + CGFloat(index) * (width + 3), y: 58, width: width, height: 28)
            button.toolTip = L10n.t(action.1)
            button.setAccessibilityLabel(L10n.t(action.1) + ": " + title)
            if info.isMinimized && (index == 1 || index == 2) { button.isEnabled = false }
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func displayThumbnail(_ image: NSImage) {
        thumbnail.image = image
        status.stringValue = L10n.t("preview.open")
    }

    @objc private func activate() { onAction(.activate, info) }
    @objc private func minimize() { onAction(.minimize, info) }
    @objc private func fill() { onAction(.fill, info) }
    @objc private func closeWindow() { onAction(.close, info) }
}

/// The panel is usable even without Screen Recording: titles, icons, and
/// Accessibility actions need no screenshot permission.
@MainActor
final class WindowPreviewController {
    private static weak var current: WindowPreviewController?
    private var dismissHandler: (() -> Void)?
    private var panel: PreviewPanel?
    private var captureTask: Task<Void, Never>?
    private var cards: [String: WindowPreviewCard] = [:]
    var isVisible: Bool { panel?.isVisible == true }

    func show(item: TaskbarItem, anchor: NSView, manual: Bool,
              onInsideChange: @escaping (Bool) -> Void,
              onDismiss: @escaping () -> Void,
              onAction: @escaping (WindowPreviewAction, WindowInfo) -> Void) {
        guard !item.app.windows.isEmpty, let host = anchor.window, let screen = host.screen else { return }
        if let current = Self.current, current !== self {
            current.dismissHandler?()
            current.hide()
        }
        Self.current = self
        dismissHandler = onDismiss
        captureTask?.cancel()
        let visible = screen.visibleFrame
        let width = min(380, max(260, visible.width - 20))
        let cardHeight: CGFloat = 100
        let gap: CGFloat = 7
        let headerHeight: CGFloat = 34
        let documentHeight = CGFloat(item.app.windows.count) * (cardHeight + gap) + gap
        let height = min(headerHeight + documentHeight, 420, max(180, visible.height - 70))
        let panel = self.panel ?? makePanel()
        panel.onEscape = onDismiss
        panel.onResignKey = manual ? onDismiss : nil
        let root = PreviewTrackingView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.onInsideChange = onInsideChange
        let header = PreviewHeaderView(frame: NSRect(x: 0, y: 0, width: width, height: headerHeight),
                                       title: item.app.localizedName, onClose: onDismiss)
        root.addSubview(header)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: headerHeight, width: width, height: height - headerHeight))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = documentHeight > height - headerHeight
        scroll.autohidesScrollers = true
        let document = PreviewDocumentView(frame: NSRect(x: 0, y: 0, width: width, height: documentHeight))
        cards.removeAll()
        for (index, window) in item.app.windows.enumerated() {
            let card = WindowPreviewCard(frame: NSRect(x: 8, y: gap + CGFloat(index) * (cardHeight + gap),
                                                       width: width - 28, height: cardHeight),
                                         info: window, appIcon: item.app.icon, onAction: onAction)
            document.addSubview(card)
            cards[window.id] = card
        }
        scroll.documentView = document
        root.addSubview(scroll)
        panel.contentView = root
        panel.setContentSize(NSSize(width: width, height: height))
        let tile = host.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let x = max(visible.minX, min(tile.midX - width / 2, visible.maxX - width))
        let y = max(visible.minY, min(tile.maxY + 2, visible.maxY - height))
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        if manual {
            panel.makeKeyAndOrderFront(nil)
            if let first = item.app.windows.first, let control = cards[first.id]?.primaryControl {
                panel.makeFirstResponder(control)
            }
        } else { panel.orderFrontRegardless() }

        let windows = item.app.windows
        captureTask = Task { @MainActor [weak self] in
            await ThumbnailProvider.shared.captureThumbnails(for: windows) { [weak self] id, image in
                guard !Task.isCancelled, self?.isVisible == true else { return }
                self?.cards[id]?.displayThumbnail(image)
            }
        }
    }

    func hide() {
        captureTask?.cancel()
        captureTask = nil
        if Self.current === self { Self.current = nil }
        dismissHandler = nil
        panel?.onEscape = nil
        panel?.onResignKey = nil
        panel?.orderOut(nil)
        cards.removeAll()
        panel?.contentView = nil
    }

    private func makePanel() -> PreviewPanel {
        let panel = PreviewPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.backgroundColor = .windowBackgroundColor
        panel.isOpaque = true
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.autorecalculatesKeyViewLoop = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle]
        panel.level = .statusBar
        self.panel = panel
        return panel
    }

    deinit {
        captureTask?.cancel()
    }
}
