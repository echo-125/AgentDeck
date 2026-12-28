import SwiftUI

struct RepeatKeyButton<Label: View>: View {
    let repeatsWhileHeld: Bool
    let action: () -> Void
    @ViewBuilder let label: (_ isPressed: Bool) -> Label

    @State private var isPressed = false
    @State private var delayTimer: Timer?
    @State private var repeatTimer: Timer?

    init(
        repeatsWhileHeld: Bool = true,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping (_ isPressed: Bool) -> Label
    ) {
        self.repeatsWhileHeld = repeatsWhileHeld
        self.action = action
        self.label = label
    }

    var body: some View {
        label(isPressed)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        action()
                        if repeatsWhileHeld {
                            startRepeatTimers()
                        }
                    }
                    .onEnded { _ in
                        stopTimers()
                        isPressed = false
                    }
            )
            .onDisappear {
                stopTimers()
                isPressed = false
            }
    }

    private func startRepeatTimers() {
        stopTimers()
        delayTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { _ in
            repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.085, repeats: true) { _ in
                action()
            }
        }
    }

    private func stopTimers() {
        delayTimer?.invalidate()
        delayTimer = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}
