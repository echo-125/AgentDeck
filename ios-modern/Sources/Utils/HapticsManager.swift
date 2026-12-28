import UIKit

@MainActor
final class HapticsManager {
    static let shared = HapticsManager()

    var isEnabled: Bool = true

    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let heavyImpact = UIImpactFeedbackGenerator(style: .heavy)
    private let notification = UINotificationFeedbackGenerator()
    private let selection = UISelectionFeedbackGenerator()

    private init() {}

    func prepare() {
        guard isEnabled else { return }
        lightImpact.prepare()
        mediumImpact.prepare()
        notification.prepare()
    }

    func keyTap() {
        guard isEnabled else { return }
        lightImpact.impactOccurred()
    }

    func recordStart() {
        guard isEnabled else { return }
        mediumImpact.impactOccurred()
    }

    func recordLock() {
        guard isEnabled else { return }
        heavyImpact.impactOccurred()
    }

    func cancelThreshold() {
        guard isEnabled else { return }
        notification.notificationOccurred(.warning)
    }

    func success() {
        guard isEnabled else { return }
        notification.notificationOccurred(.success)
    }

    func error() {
        guard isEnabled else { return }
        notification.notificationOccurred(.error)
    }

    func select() {
        guard isEnabled else { return }
        selection.selectionChanged()
    }
}
