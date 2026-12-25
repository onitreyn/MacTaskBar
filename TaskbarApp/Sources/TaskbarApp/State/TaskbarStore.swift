import AppKit
import Combine

/// Единый источник истины для UI панели задач.
///
/// Для MVP (Фаза 1) используется гибридный подход:
/// - NSWorkspace-события (`AppLifecycleObserver`) дают немедленную реакцию на запуск/закрытие/активацию;
/// - лёгкий периодический опрос окон (`refreshTimer`) закрывает случаи, которые не ловятся событиями
///   NSWorkspace напрямую (переименование заголовка окна, открытие нового окна в уже запущенном приложении,
///   сворачивание через Cmd+M и т.п.). Полноценный AXObserver для этих событий запланирован в Фазе 2 —
///   он эффективнее, но сложнее в отладке, поэтому в MVP сознательно выбран более простой путь.
@MainActor
final class TaskbarStore: ObservableObject {

    @Published private(set) var apps: [RunningAppInfo] = []
    @Published private(set) var tiles: [TaskbarItem] = []
    @Published private(set) var groupingMode: TaskbarGroupingMode
    private let defaults: UserDefaults
    private let presentation = TaskbarPresentation()
    private static let groupingKey = "TaskbarApp.groupingMode"

    private var orderKey: String { "TaskbarApp.manualOrder." + groupingMode.rawValue }
    private var savedOrder: [String] { defaults.stringArray(forKey: orderKey) ?? [] }

    func setGrouping(_ mode: TaskbarGroupingMode) {
        guard mode != groupingMode else { return }
        groupingMode = mode
        defaults.set(mode.rawValue, forKey: Self.groupingKey)
        publishTiles()
    }

    func resetOrder() {
        defaults.removeObject(forKey: orderKey)
        publishTiles()
    }

    func moveTile(_ source: String, relativeTo target: String, after: Bool) {
        guard let order = TaskbarOrdering.moving(source, relativeTo: target, after: after,
                                                visible: tiles.map({ $0.orderKey }), saved: savedOrder) else { return }
        defaults.set(order, forKey: orderKey)
        publishTiles()
    }

    func moveTile(_ source: String, by offset: Int) {
        guard let index = tiles.firstIndex(where: { $0.orderKey == source }) else { return }
        let target = index + offset
        guard tiles.indices.contains(target) else { return }
        moveTile(source, relativeTo: tiles[target].orderKey, after: offset > 0)
    }

    func moveTileToFront(_ source: String) {
        guard let target = tiles.first?.orderKey, target != source else { return }
        moveTile(source, relativeTo: target, after: false)
    }

    private func publishTiles() {
        tiles = presentation.items(from: apps, mode: groupingMode, saved: savedOrder)
    }
    @Published private(set) var isAccessibilityGranted: Bool = PermissionsService.shared.isAccessibilityGranted

    private let lifecycleObserver = AppLifecycleObserver()
    private let pinnedItemsStore: PinnedItemsStore
    private var windowManagers: [pid_t: WindowManager] = [:]
    private var axObservers: [pid_t: AXWindowObserver] = [:]
    private var refreshTimer: Timer?
    private var refreshWorkItem: DispatchWorkItem?
    private var cancellables: Set<AnyCancellable> = []
    private var lastPinnedBundleIDs: [String] = []

    /// Self-heal интервал опроса. Событийный AXObserver подхватывает изменения
    /// мгновенно, а этот медленный опрос страхует от приложений с неполным AX-деревом,
    /// которые не шлют нужные уведомления (подход заимствован из macTaskbar).
    private let pollInterval: TimeInterval = 1.0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.groupingMode = defaults.string(forKey: Self.groupingKey).flatMap(TaskbarGroupingMode.init(rawValue:)) ?? .applications
        pinnedItemsStore = PinnedItemsStore(defaults: defaults)
        setupLifecycleCallbacks()
        AppLauncherIndex.shared.refresh()
        setupPinSubscription()
    }

    /// Запускает наблюдение. Вызывается после того, как получено разрешение Accessibility,
    /// иначе AXUIElement-вызовы будут молча возвращать пустые данные.
    func start() {
        guard isAccessibilityGranted else {
            PermissionsService.shared.requestAccessibilityIfNeeded()
            PermissionsService.shared.pollUntilGranted { [weak self] in
                self?.isAccessibilityGranted = true
                self?.start()
            }
            return
        }

        refreshAllApps()
        registerObserversForAllRunningApps()
        startPolling()
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: - Actions (проксируем в WindowActionService, чтобы UI не знал про AX напрямую)

    func activate(window: WindowInfo) {
        WindowActionService.activate(window)
    }

    /// Клик по плитке: если приложение уже активно — сворачиваем его окно,
    /// иначе активируем. Поведение заимствовано из macTaskbar (activateOrMinimize).
    func activateOrMinimize(app: RunningAppInfo, exactWindow: Bool = false) {
        guard let window = WindowActionService.preferredWindow(in: app) else { return }
        let appActive = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid
        let active = appActive && (!exactWindow || WindowActionService.focusedWindow(in: app)?.id == window.id)
        if active, !window.isMinimized {
            WindowActionService.minimize(window)
            refreshAllApps()
        } else {
            WindowActionService.activate(window)
        }
    }

    func minimize(window: WindowInfo) {
        WindowActionService.minimize(window)
        refreshAllApps()
    }

    func close(window: WindowInfo) {
        WindowActionService.close(window)
        // Небольшая задержка, чтобы AX-дерево успело обновиться после закрытия окна.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.refreshAllApps()
        }
    }

    func terminateApp(pid: pid_t) {
        WindowActionService.terminateApp(pid: pid)
        // Обновление подхватит onAppTerminated (app.terminate() шлёт событие NSWorkspace),
        // но страхуемся ручным рефрешем на случай, если событие задержалось.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refreshAllApps()
        }
    }

    // MARK: - Pinning & launching

    func isPinned(_ bundleIdentifier: String) -> Bool {
        pinnedItemsStore.isPinned(bundleIdentifier)
    }

    func togglePin(app: RunningAppInfo) {
        guard let bundleIdentifier = app.bundleIdentifier else { return }
        pinnedItemsStore.togglePin(bundleIdentifier: bundleIdentifier)
        refreshAllApps()
    }

    func launch(bundleIdentifier: String) {
        AppLauncherIndex.shared.launch(bundleIdentifier: bundleIdentifier)
    }

    // MARK: - Private

    private func setupLifecycleCallbacks() {
        lifecycleObserver.onAppLaunched = { [weak self] app in
            self?.registerAXObserver(for: app.processIdentifier)
            self?.refreshAllApps()
        }
        lifecycleObserver.onAppTerminated = { [weak self] app in
            self?.windowManagers.removeValue(forKey: app.processIdentifier)
            self?.axObservers.removeValue(forKey: app.processIdentifier)
            self?.refreshAllApps()
        }
        lifecycleObserver.onAppActivated = { [weak self] app in
            self?.markActive(pid: app.processIdentifier)
            self?.scheduleRefresh()
        }
    }

    private func startPolling() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllApps()
            }
        }
    }

    private func markActive(pid: pid_t) {
        let updated = apps.map { app in
            var item = app
            item.isActive = item.pid == pid
            item.focusedWindowID = item.isActive ? WindowActionService.focusedWindow(in: item)?.id : nil
            return item
        }
        assignApps(updated)
    }

    private func setupPinSubscription() {
        pinnedItemsStore.$pinnedBundleIdentifiers
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshAllApps()
            }
            .store(in: &cancellables)
    }

    /// Коалесцирует всплески AX-уведомлений (например, приложение при запуске
    /// открывает несколько окон подряд) в один пересбор панели.
    private func scheduleRefresh() {
        refreshWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.refreshAllApps()
        }
        refreshWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }

    private func registerObserversForAllRunningApps() {
        for app in lifecycleObserver.currentRegularApplications() {
            registerAXObserver(for: app.processIdentifier)
        }
    }

    private func registerAXObserver(for pid: pid_t) {
        guard isAccessibilityGranted, axObservers[pid] == nil else { return }
        axObservers[pid] = AXWindowObserver(pid: pid) { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh()
            }
        }
    }

    private func refreshAllApps() {
        // Retry observer registration for applications that were not AX-ready at launch.
        if isAccessibilityGranted { registerObserversForAllRunningApps() }
        let onScreenWindows = CGWindowResolver.currentOnScreenWindows()
        let runningApps = currentRunningApps(onScreenWindows: onScreenWindows)

        // Закреплённые приложения первыми (в порядке закрепления): запущенные — как
        // обычные плитки, не запущенные — как плитки-лаунчеры (клик запускает).
        var runningByBundleID: [String: [RunningAppInfo]] = [:]
        for app in runningApps {
            if let bundleID = app.bundleIdentifier {
                runningByBundleID[bundleID, default: []].append(app)
            }
        }

        var items: [RunningAppInfo] = []
        var pinnedBundleIDs = Set<String>()

        for bundleID in pinnedItemsStore.pinnedBundleIdentifiers {
            pinnedBundleIDs.insert(bundleID)
            if let running = runningByBundleID[bundleID] {
                items.append(contentsOf: running)
            } else if let entry = AppLauncherIndex.shared.entry(forBundleIdentifier: bundleID) {
                items.append(
                    RunningAppInfo(
                        pid: 0,
                        bundleIdentifier: entry.bundleIdentifier,
                        localizedName: entry.name,
                        icon: entry.icon,
                        windows: [],
                        isActive: false,
                        isRunning: false
                    )
                )
            }
        }

        // Остальные запущенные приложения — после закреплённых.
        for app in runningApps {
            if let bundleID = app.bundleIdentifier, pinnedBundleIDs.contains(bundleID) { continue }
            items.append(app)
        }

        assignApps(items)
    }

    /// Присваивает `apps` только если снапшот реально изменился. Без этого
    /// `@Published` публикует на каждую пересборку (в т.ч. на 1-секундный self-heal
    /// поллинг), панель перерисовывается и плитки пересоздаются — из-за чего
    /// моргает hover-превью.
    private func assignApps(_ items: [RunningAppInfo]) {
        let pins = pinnedItemsStore.pinnedBundleIdentifiers
        guard pins != lastPinnedBundleIDs || !sameSnapshot(items, apps) else { return }
        lastPinnedBundleIDs = pins
        apps = items
        publishTiles()
    }

    private func sameSnapshot(_ a: [RunningAppInfo], _ b: [RunningAppInfo]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.id != y.id || x.isActive != y.isActive || x.isRunning != y.isRunning ||
                x.localizedName != y.localizedName || x.bundleIdentifier != y.bundleIdentifier ||
                x.focusedWindowID != y.focusedWindowID { return false }
            guard x.windows.count == y.windows.count else { return false }
            for (wx, wy) in zip(x.windows, y.windows) {
                if wx.id != wy.id || wx.title != wy.title ||
                    wx.isMinimized != wy.isMinimized || wx.windowNumber != wy.windowNumber ||
                    wx.documentIdentifier != wy.documentIdentifier ||
                    !AXWindowFrameWriter.isApproximatelyEqual(wx.frame, wy.frame) { return false }
            }
        }
        return true
    }

    private func currentRunningApps(onScreenWindows: [CGWindowResolver.OnScreenWindow]) -> [RunningAppInfo] {
        let runningApps = lifecycleObserver.currentRegularApplications()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        var updated: [RunningAppInfo] = []

        for app in runningApps {
            let pid = app.processIdentifier
            let manager = windowManagers[pid] ?? {
                let newManager = WindowManager(pid: pid)
                windowManagers[pid] = newManager
                return newManager
            }()

            let windows = manager.fetchWindows(onScreenWindows: onScreenWindows)
            axObservers[pid]?.synchronize(windows: windows)

            // Приложения без окон (например, чисто фоновые agent-процессы,
            // случайно попавшие под .regular policy) не показываем в панели.
            guard !windows.isEmpty else { continue }

            var info = RunningAppInfo(
                pid: pid,
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName ?? app.bundleIdentifier ?? "Unknown",
                icon: app.icon,
                windows: windows,
                isActive: pid == frontmostPID,
                isRunning: true
            )
            if info.isActive {
                info.focusedWindowID = WindowActionService.focusedWindow(in: info)?.id
            }
            updated.append(info)
        }

        return updated.sorted {
            let comparison = $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName)
            return comparison == .orderedSame ? $0.pid < $1.pid : comparison == .orderedAscending
        }
    }
}
