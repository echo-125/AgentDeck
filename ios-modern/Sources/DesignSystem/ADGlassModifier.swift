import SwiftUI

/// Glass surface tiers strictly reserved for top-level containers (max 4 live blurs per screen:
/// StatusHeaderView, HistoryCardView, ADGlassTabBar, HoldToTalkBar floating capsule).
/// All inner keys, symbol cells, phrase cards, and shelf chips use lightweight `adKeySurface` /
/// `adChipSurface` (zero backdrop blur, zero heavy per-key shadow) to stay ~25–30 MB & 60/120fps.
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
            return isDark ? 0.24 : 0.055
        case .floatingCapsule:
            return isDark ? 0.32 : 0.10
        case .pillBar:
            return isDark ? 0.26 : 0.08
        case .button:
            return isDark ? 0.18 : 0.045
        }
    }

    var shadowRadius: CGFloat {
        switch self {
        case .card: return 8
        case .floatingCapsule: return 12
        case .pillBar: return 10
        case .button: return 4
        }
    }

    var shadowY: CGFloat {
        switch self {
        case .card: return 2
        case .floatingCapsule: return 4
        case .pillBar: return 3
        case .button: return 1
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
                    color: showsShadow ? Color.black.opacity(tier.shadowOpacity(isDark: isDark) * 0.55) : .clear,
                    radius: showsShadow ? tier.shadowRadius * 0.65 : 0,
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
                    } else if tier == .card {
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

/// Ultra-lightweight translucent surface for inner buttons, symbol cells, phrase cards,
/// and horizontal shelf chips: ZERO backdrop blur, ZERO expensive shadow layer.
struct ADLightSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let isPressed: Bool

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let isDark = (colorScheme == .dark)
        let fill: Color = {
            if let tint = tint {
                return tint.opacity(isDark ? (isPressed ? 0.28 : 0.18) : (isPressed ? 0.20 : 0.11))
            }
            if isDark {
                return Color.white.opacity(isPressed ? 0.18 : 0.10)
            } else {
                return Color.white.opacity(isPressed ? 0.62 : 0.82)
            }
        }()

        let border: Color = {
            if let tint = tint {
                return tint.opacity(isDark ? 0.36 : 0.24)
            }
            return isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.07)
        }()

        content
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(border, lineWidth: 0.5))
    }
}

extension View {
    /// Applies a live glass surface with automatic Liquid Glass upgrade on iOS 26+.
    /// Reserve strictly for top-level containers (max 4 per screen).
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

    func adGlassCapsule(
        _ tier: ADGlassTier = .floatingCapsule,
        tint: Color? = nil,
        shadow: Bool = true
    ) -> some View {
        adGlass(tier, in: Capsule(style: .continuous), tint: tint, shadow: shadow)
    }

    /// Lightweight flat-translucent rounded key surface (zero backdrop blur, zero GPU overdraw).
    func adKeySurface(
        cornerRadius: CGFloat = ADTheme.Radius.key,
        tint: Color? = nil,
        pressed: Bool = false
    ) -> some View {
        modifier(
            ADLightSurfaceModifier(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                tint: tint,
                isPressed: pressed
            )
        )
    }

    /// Lightweight flat-translucent capsule chip surface (zero backdrop blur, zero GPU overdraw).
    func adChipSurface(
        tint: Color? = nil,
        pressed: Bool = false
    ) -> some View {
        modifier(
            ADLightSurfaceModifier(
                shape: Capsule(style: .continuous),
                tint: tint,
                isPressed: pressed
            )
        )
    }
}
