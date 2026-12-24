import ApplicationServices
import CoreGraphics

/// Запись позиции/размера окна через Accessibility API. Общий код для всех
/// сервисов, которые двигают/ресайзят чужие окна (`WindowSnapService`,
/// `WindowScreenMoveService`).
///
/// Важно: AX-записи на мульти-мониторных конфигурациях с разным scale-фактором
/// (например, Retina MacBook + внешний FullHD) применяются асинхронно и «гоняются»,
/// поэтому одиночная пара «размер + позиция» ненадёжна: либо размер, либо позиция
/// теряются (зависит от направления и порядка). Универсальная последовательность
/// размер → позиция → размер → позиция с паузами покрывает оба случая:
/// - рост (снап на весь экран): первый «размер» может вылезти за край и быть
///   отброшен, но после переноса позиции повторный «размер» применяется;
/// - сжатие + перенос (перемещение на меньший экран): первый «размер» уменьшает
///   окно, чтобы его вообще можно было перенести на меньший экран, затем позиция
///   переносит, повторные шаги страхуют.
@MainActor
enum AXWindowFrameWriter {
    static let toleranceInPoints: CGFloat = 2
    private static let stepDelay: TimeInterval = 0.3
    private static let operations = WindowFrameOperationCoordinator()
    private static var pendingFrames: [String: CGRect] = [:]

    static func pendingFrame(for windowID: String) -> CGRect? { pendingFrames[windowID] }

    // A newer operation for the same window supersedes any queued write/retry.
    static func applyWithRetry(_ frame: CGRect, to axElement: AXUIElement,
                               windowID: String, attemptsLeft: Int = 2) {
        guard frame.width > 0, frame.height > 0,
              [frame.minX, frame.minY, frame.width, frame.height].allSatisfy({ $0.isFinite })
        else { return }
        let generation = operations.begin(for: windowID)
        pendingFrames[windowID] = frame
        runAttempt(frame, element: axElement, windowID: windowID,
                   generation: generation, attemptsLeft: attemptsLeft)
    }

    private static func runAttempt(_ frame: CGRect, element: AXUIElement,
                                   windowID: String, generation: UUID, attemptsLeft: Int) {
        let steps: [WriteStep] = [
            .size(frame.size), .position(frame.origin),
            .size(frame.size), .position(frame.origin)
        ]
        write(steps, index: 0, element: element, windowID: windowID, generation: generation) {
            // The final step has completed and the app had time to settle.
            guard operations.isCurrent(generation, for: windowID) else { return }
            if let current = currentFrame(of: element),
               !isApproximatelyEqual(current, frame), attemptsLeft > 0 {
                runAttempt(frame, element: element, windowID: windowID,
                           generation: generation, attemptsLeft: attemptsLeft - 1)
            } else {
                pendingFrames.removeValue(forKey: windowID)
                operations.finish(generation, for: windowID)
            }
        }
    }

    // AX attribute values may be missing, malformed or unsupported.
    static func currentFrame(of axElement: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        let posResult = AXUIElementCopyAttributeValue(axElement, kAXPositionAttribute as CFString, &positionRef)
        let sizeResult = AXUIElementCopyAttributeValue(axElement, kAXSizeAttribute as CFString, &sizeRef)
        guard posResult == .success, sizeResult == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              [origin.x, origin.y, size.width, size.height].allSatisfy({ $0.isFinite }),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    static func isApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= toleranceInPoints &&
        abs(lhs.origin.y - rhs.origin.y) <= toleranceInPoints &&
        abs(lhs.width - rhs.width) <= toleranceInPoints &&
        abs(lhs.height - rhs.height) <= toleranceInPoints
    }

    private enum WriteStep {
        case size(CGSize)
        case position(CGPoint)

        func write(to axElement: AXUIElement) {
            switch self {
            case .size(let size):
                var value = size
                guard let axValue = AXValueCreate(.cgSize, &value) else { return }
                AXUIElementSetAttributeValue(axElement, kAXSizeAttribute as CFString, axValue)
            case .position(let origin):
                var value = origin
                guard let axValue = AXValueCreate(.cgPoint, &value) else { return }
                AXUIElementSetAttributeValue(axElement, kAXPositionAttribute as CFString, axValue)
            }
        }
    }

    private static func write(_ steps: [WriteStep], index: Int, element: AXUIElement,
                              windowID: String, generation: UUID, completion: @escaping () -> Void) {
        guard operations.isCurrent(generation, for: windowID) else { return }
        guard index < steps.count else {
            completion()
            return
        }
        steps[index].write(to: element)
        DispatchQueue.main.asyncAfter(deadline: .now() + stepDelay) {
            write(steps, index: index + 1, element: element, windowID: windowID,
                  generation: generation, completion: completion)
        }
    }
}
