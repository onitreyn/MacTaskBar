import Foundation
import CryptoKit

enum TaskbarGroupingMode: String, CaseIterable {
    case applications
    case windows

    var localizationKey: String {
        switch self {
        case .applications: return "grouping.applications"
        case .windows: return "grouping.windows"
        }
    }
}

/// A display item is distinct from the running app state: in window mode an
/// app can produce several independent tiles while a pinned launcher survives.
struct TaskbarItem {
    let id: String
    let orderKey: String
    let app: RunningAppInfo
    let individualWindow: Bool
    var windowOrdinal: Int? = nil

    var title: String {
        if individualWindow, let window = app.windows.first {
            if !window.title.isEmpty { return window.title }
            if let windowOrdinal { return app.localizedName + " #" + String(windowOrdinal) }
            return app.localizedName
        }
        return app.localizedName
    }

    var tooltip: String {
        if individualWindow {
            let prefix = title == app.localizedName ? title : "\(app.localizedName) - \(title)"
            if let windowOrdinal { return prefix + " (#" + String(windowOrdinal) + ")" }
            return prefix
        }
        return title
    }
}

/// Stable ordering keys are independent of transient AX and CG identifiers.
/// Window titles are hashed before persistence and identity is retained while
/// a window lives. Identical windows get unique occurrence keys.
final class TaskbarIdentityRegistry {
    private var live: [String: String] = [:]

    func key(for id: String, base: String, reserved: inout Set<String>) -> String {
        if let key = live[id] { return key }
        let digest = SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
        var candidate = digest
        var ordinal = 2
        while !reserved.insert(candidate).inserted {
            candidate = "\(digest)#\(ordinal)"
            ordinal += 1
        }
        live[id] = candidate
        return candidate
    }

    func prepare(ids: Set<String>) -> Set<String> {
        live = live.filter { ids.contains($0.key) }
        return Set(live.values)
    }
}

enum TaskbarOrdering {
    static func ordered(_ keys: [String], saved: [String]) -> [String] {
        let available = Set(keys)
        var seen = Set<String>()
        return (saved + keys).filter { available.contains($0) && seen.insert($0).inserted }
    }

    /// Keep unavailable/closed tiles in the saved sequence, so reopening one
    /// restores its position. Unknown tiles are appended deterministically.
    static func moving(_ source: String, relativeTo target: String, after: Bool,
                       visible: [String], saved: [String]) -> [String]? {
        guard source != target, visible.contains(source), visible.contains(target) else { return nil }
        var seen = Set<String>()
        var result = (saved + visible).filter { seen.insert($0).inserted }
        result.removeAll { $0 == source }
        guard let index = result.firstIndex(of: target) else { return nil }
        result.insert(source, at: after ? index + 1 : index)
        return result
    }
}

final class TaskbarPresentation {
    private let appRegistry = TaskbarIdentityRegistry()
    private let windowRegistry = TaskbarIdentityRegistry()

    func items(from apps: [RunningAppInfo], mode: TaskbarGroupingMode,
               saved: [String]) -> [TaskbarItem] {
        let registry = mode == .applications ? appRegistry : windowRegistry
        let currentIDs = apps.flatMap { app -> [String] in
            if mode == .windows, !app.windows.isEmpty {
                return app.windows.map { "window-" + $0.id }
            }
            return ["app-" + app.id]
        }
        var reserved = registry.prepare(ids: Set(currentIDs))
        var items: [TaskbarItem] = []
        for app in apps {
            let appBase = app.bundleIdentifier ?? app.localizedName
            if mode == .windows, !app.windows.isEmpty {
                for window in app.windows {
                    let id = "window-" + window.id
                    let identifier = window.documentIdentifier.flatMap { $0.isEmpty ? nil : $0 }
                    let base = "window:" + appBase + ":" + (identifier.map { "document:" + $0 } ?? "title:" + window.title)
                    let key = registry.key(for: id, base: base, reserved: &reserved)
                    var narrowed = app
                    narrowed.windows = [window]
                    narrowed.isActive = app.isActive && app.focusedWindowID == window.id
                    items.append(TaskbarItem(id: id, orderKey: key, app: narrowed, individualWindow: true))
                }
            } else {
                let id = "app-" + app.id
                let base = "app:" + appBase
                let key = registry.key(for: id, base: base, reserved: &reserved)
                items.append(TaskbarItem(id: id, orderKey: key, app: app, individualWindow: false))
            }
        }
        // Window tiles in icon-only mode use a distinct occurrence badge.
        // Derive ordinals from stable keys, not AX focus-dependent window order.
        let groups = Dictionary(grouping: items.indices.filter { items[$0].individualWindow },
                                by: { items[$0].app.pid })
        for indices in groups.values where indices.count > 1 {
            let sorted = indices.sorted { items[$0].orderKey < items[$1].orderKey }
            for (offset, index) in sorted.enumerated() { items[index].windowOrdinal = offset + 1 }
        }
        let lookup = Dictionary(uniqueKeysWithValues: items.map { ($0.orderKey, $0) })
        return TaskbarOrdering.ordered(items.map { $0.orderKey }, saved: saved).compactMap { lookup[$0] }
    }
}
