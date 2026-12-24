import Foundation

/// Tracks the latest queued frame change for each individual window.
final class WindowFrameOperationCoordinator {
    private var generations: [String: UUID] = [:]

    func begin(for windowID: String) -> UUID {
        let generation = UUID()
        generations[windowID] = generation
        return generation
    }

    func isCurrent(_ generation: UUID, for windowID: String) -> Bool {
        generations[windowID] == generation
    }

    func finish(_ generation: UUID, for windowID: String) {
        guard isCurrent(generation, for: windowID) else { return }
        generations.removeValue(forKey: windowID)
    }
}
