import UIKit

enum ADHapticStyle: String, Codable, CaseIterable, Identifiable {
    case soft
    case rigid
    case medium
    case heavy

    var id: String { rawValue }

    var label: String {
        switch self {
        case .soft: return "轻柔"
        case .rigid: return "清脆"
        case .medium: return "标准"
        case .heavy: return "强劲"
        }
    }

    var detail: String {
        switch self {
        case .soft: return "柔和细腻的反馈"
        case .rigid: return "短促利落的机械感"
        case .medium: return "均衡清晰（默认）"
        case .heavy: return "厚重明显的确认感"
        }
    }

    var feedbackStyle: UIImpactFeedbackGenerator.FeedbackStyle {
        switch self {
        case .soft: return .soft
        case .rigid: return .rigid
        case .medium: return .medium
        case .heavy: return .heavy
        }
    }
}

/// Configurable Taptic Engine manager with persisted enabled flag, style, and intensity.
/// Uses iOS 13+ native `UIImpactFeedbackGenerator.impactOccurred(intensity:)`.
@MainActor
final class ADHapticManager {
    static let shared = ADHapticManager()

    var isEnabled: Bool = true
    var style: ADHapticStyle = .medium {
        didSet {
            if oldValue != style && impactGeneratorInstance != nil {
                impactGeneratorInstance = UIImpactFeedbackGenerator(style: style.feedbackStyle)
            }
        }
    }
    var intensity: Double = 0.75

    // Lazily instantiated on first use to avoid blocking cold launch before frame 1.
    private var impactGeneratorInstance: UIImpactFeedbackGenerator?
    private var heavyLockGeneratorInstance: UIImpactFeedbackGenerator?
    private var notificationGeneratorInstance: UINotificationFeedbackGenerator?
    private var selectionGeneratorInstance: UISelectionFeedbackGenerator?

    private var impactGenerator: UIImpactFeedbackGenerator {
        if let existing = impactGeneratorInstance { return existing }
        let created = UIImpactFeedbackGenerator(style: style.feedbackStyle)
        impactGeneratorInstance = created
        return created
    }

    private var heavyLockGenerator: UIImpactFeedbackGenerator {
        if let existing = heavyLockGeneratorInstance { return existing }
        let created = UIImpactFeedbackGenerator(style: .heavy)
        heavyLockGeneratorInstance = created
        return created
    }

    private var notificationGenerator: UINotificationFeedbackGenerator {
        if let existing = notificationGeneratorInstance { return existing }
        let created = UINotificationFeedbackGenerator()
        notificationGeneratorInstance = created
        return created
    }

    private var selectionGenerator: UISelectionFeedbackGenerator {
        if let existing = selectionGeneratorInstance { return existing }
        let created = UISelectionFeedbackGenerator()
        selectionGeneratorInstance = created
        return created
    }

    private init() {}

    func configure(enabled: Bool, style: ADHapticStyle, intensity: Double) {
        self.isEnabled = enabled
        self.style = style
        self.intensity = max(0.20, min(1.00, intensity))
    }

    func prepare() {
        guard isEnabled else { return }
        impactGenerator.prepare()
        notificationGenerator.prepare()
        selectionGenerator.prepare()
    }

    private var clampedIntensity: CGFloat {
        CGFloat(max(0.20, min(1.00, intensity)))
    }

    /// Standard button / key tap using user's chosen style & intensity.
    func keyTap() {
        guard isEnabled else { return }
        impactGenerator.impactOccurred(intensity: clampedIntensity)
    }

    /// Slightly fuller tap for primary actions (send / enter / voice start).
    func recordStart() {
        guard isEnabled else { return }
        impactGenerator.impactOccurred(intensity: min(1.0, clampedIntensity * 1.15))
    }

    /// Distinct lock confirmation when sliding right to lock hands-free recording.
    func recordLock() {
        guard isEnabled else { return }
        heavyLockGenerator.impactOccurred(intensity: max(0.45, clampedIntensity))
    }

    /// Preview buzz for Settings slider release / "点击试震" button.
    func preview() {
        let gen = UIImpactFeedbackGenerator(style: style.feedbackStyle)
        gen.prepare()
        gen.impactOccurred(intensity: clampedIntensity)
    }

    func selectionTick() {
        guard isEnabled else { return }
        selectionGenerator.selectionChanged()
    }

    func cancelThreshold() {
        guard isEnabled else { return }
        notificationGenerator.notificationOccurred(.warning)
    }

    func success() {
        guard isEnabled else { return }
        notificationGenerator.notificationOccurred(.success)
    }

    func error() {
        guard isEnabled else { return }
        notificationGenerator.notificationOccurred(.error)
    }
}
