import SwiftUI

/// Four progressive glass tiers for AgentDeckModern surfaces.
/// - On Swift 6.2+ / iOS 26.0+, upgrades transparently to native Liquid Glass (`.glassEffect`).
/// - On iOS 15–18 (and older toolchains), uses native SwiftUI materials + top-bright/bottom-dark
///   specular hairline border + soft ambient drop shadow.
enum ADGlassTier {
    case card
    case floatingCapsule
    case pillBar
    case button

    var material: Material {
        switch self {
        case .card:
            return .ultraThinMaterial
        case .floatingCapsule:
            return .regularMaterial
        case .pillBar:
            return .regularMaterial
        case .button:
            return .thinMaterial
        }
    }

    var isInteractiveOnLiquidGlass: Bool {
        switch self {
        case .card:
            return false
        case .floatingCapsule, .pillBar, .button:
            return true
        }
    }

    func shadowOpacity(isDark: Bool) -> Double {
        switch self {
        case .card:
            return isDark ? 0.24 : 0.06
        case .floatingCapsule:
            return isDark ? 0.34 : 0.11
        case .pillBar:
            return isDark ? 0.28 : 0.09
        case .button:
            return isDark ? 0.22 : 0.055
        }
    }

    var shadowRadius: CGFloat {
        switch self {
        case .card: return 10
        case .floatingCapsule: return 14
        case .pillBar: return 12
        case .button: return 5
        }
    }

    var shadowY: CGFloat {
        switch self {
        case .card: return 3
        case .floatingCapsule: return 5
        case .pillBar: return 4
        case .button: return 2
        }
    }
}

struct ADGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let tier: ADGlassTier
    let shape: S
    let tint: Color?
    let showsShadow: Bool

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let isDark = (colorScheme == .dark)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
                .background {
                    if let tint = tint {
                        shape.fill(tint.opacity(isDark ? 0.22 : 0.10))
                    }
                }
                .glassEffect(
                    tier.isInteractiveOnLiquidGlass ? .regular.interactive() : .regular,
                    in: shape
                )
                .shadow(
                    color: showsShadow ? Color.black.opacity(tier.shadowOpacity(isDark: isDark) * 0.6) : .clear,
                    radius: showsShadow ? tier.shadowRadius * 0.7 : 0,
                    y: showsShadow ? tier.shadowY : 0
                )
        } else {
            legacyMaterialBody(content: content, isDark: isDark)
        }
        #else
        legacyMaterialBody(content: content, isDark: isDark)
        #endif
    }

    private func legacyMaterialBody(content: Content, isDark: Bool) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(tier.material)
                    if let tint = tint {
                        shape.fill(tint.opacity(isDark ? 0.18 : 0.08))
                    } else if tier == .card || tier == .button {
                        shape.fill(isDark ? Color.white.opacity(0.03) : Color.white.opacity(0.32))
                    }
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: isDark
                            ? [Color.white.opacity(0.18), Color.white.opacity(0.04)]
                            : [Color.white.opacity(0.85), Color.black.opacity(0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.6
                )
            }
            .clipShape(shape)
            .shadow(
                color: showsShadow ? Color.black.opacity(tier.shadowOpacity(isDark: isDark)) : .clear,
                radius: showsShadow ? tier.shadowRadius : 0,
                y: showsShadow ? tier.shadowY : 0
            )
    }
}

extension View {
    /// Applies a unified glass surface with automatic Liquid Glass upgrade on iOS 26+.
    func adGlass<S: InsettableShape>(
        _ tier: ADGlassTier = .card,
        in shape: S,
        tint: Color? = nil,
        shadow: Bool = true
    ) -> some View {
        modifier(ADGlassSurfaceModifier(tier: tier, shape: shape, tint: tint, showsShadow: shadow))
    }

    func adGlassCard(
        cornerRadius: CGFloat = ADTheme.Radius.card,
        tint: Color? = nil,
        shadow: Bool = true
    ) -> some View {
        adGlass(.card, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), tint: tint, shadow: shadow)
    }

    func adGlassButton(
        cornerRadius: CGFloat = ADTheme.Radius.key,
        tint: Color? = nil,
        shadow: Bool = true
    ) -> some View {
        adGlass(.button, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), tint: tint, shadow: shadow)
    }

    func adGlassCapsule(
        _ tier: ADGlassTier = .floatingCapsule,
        tint: Color? = nil,
        shadow: Bool = true
    ) -> some View {
        adGlass(tier, in: Capsule(style: .continuous), tint: tint, shadow: shadow)
    }
}
