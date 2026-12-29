import SwiftUI

/// Visual tokens ported from Kumone's DesignSystem (read-only reference).
/// Strictly iOS 15.0+ compatible with zero third-party dependencies.
enum ADTheme {
    /// Kumone signature red (#EC4949)
    static let accent = Color(red: 0.925, green: 0.286, blue: 0.286)
    /// Deep accent red (#C92929)
    static let accentDeep = Color(red: 0.788, green: 0.161, blue: 0.161)
    /// Highlight red (#F85B5B)
    static let accentLight = Color(red: 0.973, green: 0.357, blue: 0.357)

    static let accentGradient = LinearGradient(
        colors: [accentLight, accentDeep],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let recordingGradient = LinearGradient(
        colors: [
            Color(red: 0.980, green: 0.365, blue: 0.310),
            Color(red: 0.855, green: 0.165, blue: 0.215),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let cancelGradient = LinearGradient(
        colors: [
            Color(red: 0.96, green: 0.26, blue: 0.21),
            Color(red: 0.74, green: 0.10, blue: 0.12),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    enum Radius {
        static let badge: CGFloat = 6
        static let small: CGFloat = 8
        static let key: CGFloat = 14
        static let standard: CGFloat = 16
        static let card: CGFloat = 20
        static let panel: CGFloat = 24
    }

    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
    }
}

/// Spring and motion tokens aligned with Kumone's AppAnimation feel.
enum ADSpring {
    static let quick = Animation.easeOut(duration: 0.15)
    static let standard = Animation.easeInOut(duration: 0.25)
    static let smooth = Animation.easeInOut(duration: 0.35)
    static let snappy = Animation.spring(response: 0.25, dampingFraction: 0.80)
    static let pill = Animation.spring(response: 0.35, dampingFraction: 0.82)
    static let bouncy = Animation.spring(response: 0.40, dampingFraction: 0.62)
    static let sheet = Animation.spring(response: 0.38, dampingFraction: 0.86)
}

/// Subtle multi-layer ambient gradient backdrop adapted for light/dark modes,
/// with a breathing Kumone red bottom glow while recording (inspired by NowPlayingView).
struct ADAmbientBackground: View {
    let isRecording: Bool
    let isCancelArmed: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            // Base canvas
            Group {
                if colorScheme == .dark {
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.075, blue: 0.095),
                            Color(red: 0.055, green: 0.055, blue: 0.068),
                            Color(red: 0.07, green: 0.058, blue: 0.068),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                } else {
                    LinearGradient(
                        colors: [
                            Color(red: 0.968, green: 0.962, blue: 0.968),
                            Color(red: 0.946, green: 0.948, blue: 0.962),
                            Color(red: 0.962, green: 0.948, blue: 0.948),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }

            // Soft upper-left ambient wash
            RadialGradient(
                colors: [
                    ADTheme.accent.opacity(colorScheme == .dark ? 0.14 : 0.08),
                    Color.clear,
                ],
                center: .topLeading,
                startRadius: 20,
                endRadius: 360
            )

            // Soft upper-right cool balance wash
            RadialGradient(
                colors: [
                    (colorScheme == .dark
                        ? Color(red: 0.25, green: 0.28, blue: 0.45)
                        : Color(red: 0.78, green: 0.83, blue: 0.96)
                    ).opacity(colorScheme == .dark ? 0.14 : 0.20),
                    Color.clear,
                ],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 340
            )

            // Recording breathing bottom glow
            RadialGradient(
                colors: [
                    (isCancelArmed ? Color.red : ADTheme.accent)
                        .opacity(isRecording ? (colorScheme == .dark ? 0.40 : 0.24) : 0.0),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.98),
                startRadius: 10,
                endRadius: isRecording ? 420 : 120
            )
            .animation(ADSpring.smooth, value: isRecording)
            .animation(ADSpring.quick, value: isCancelArmed)
        }
        .ignoresSafeArea()
    }
}

/// Press feedback button style modeled on Kumone's PressableButtonStyle.
struct ADPressableStyle: ButtonStyle {
    var pressScale: CGFloat = 0.95

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressScale : 1.0)
            .opacity(configuration.isPressed ? 0.84 : 1.0)
            .animation(ADSpring.quick, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == ADPressableStyle {
    static var adPressable: ADPressableStyle { ADPressableStyle() }
    static func adPressable(scale: CGFloat) -> ADPressableStyle { ADPressableStyle(pressScale: scale) }
}
