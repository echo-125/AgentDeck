import SwiftUI

/// Draggable glass pill tab bar modeled on Kumone's `GlassTabBar.swift`.
/// Supports tap-to-slide AND finger drag scrubbing across tabs with haptic ticks.
struct ADGlassTabBar<Tab: Hashable>: View {
    struct Item: Identifiable {
        let tab: Tab
        let title: String
        let icon: String
        var id: Tab { tab }
    }

    let items: [Item]
    @Binding var selection: Tab

    @Environment(\.colorScheme) private var colorScheme
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private let contentHeight: CGFloat = 40

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            let cellW = geo.size.width / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX

            ZStack(alignment: .leading) {
                selectionPill
                    .frame(width: max(0, cellW - 4), height: contentHeight)
                    .position(x: pillX, y: geo.size.height / 2)

                HStack(spacing: 0) {
                    ForEach(items) { item in
                        tabLabel(item)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .contentShape(Capsule(style: .continuous))
            .highPriorityGesture(dragGesture(cellW: cellW, count: count))
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .adGlassCapsule(.pillBar, shadow: true)
    }

    private func tabLabel(_ item: Item) -> some View {
        let isSelected = (selection == item.tab)
        return HStack(spacing: 5) {
            Image(systemName: item.icon)
                .font(.system(size: 13, weight: .semibold))
            Text(item.title)
                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
        }
        .foregroundStyle(isSelected ? ADTheme.accent : Color.primary.opacity(0.76))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(
                colorScheme == .dark
                    ? Color.white.opacity(0.13)
                    : Color.black.opacity(0.075)
            )
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark
                            ? Color.white.opacity(0.14)
                            : Color.white.opacity(0.75),
                        lineWidth: 0.5
                    )
            }
    }

    private func clampedIndex(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        guard cellW > 0 else { return 0 }
        return min(max(Int(x / cellW), 0), count - 1)
    }

    private func dragGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !isDragging && abs(value.translation.width) < 7 { return }
                isDragging = true
                dragX = value.location.x
                let nextTab = items[clampedIndex(for: value.location.x, cellW: cellW, count: count)].tab
                if nextTab != selection {
                    ADHapticManager.shared.selectionTick()
                    withAnimation(ADSpring.quick) {
                        selection = nextTab
                    }
                }
            }
            .onEnded { value in
                let targetTab = items[clampedIndex(for: value.location.x, cellW: cellW, count: count)].tab
                if isDragging {
                    withAnimation(ADSpring.pill) {
                        selection = targetTab
                        dragX = nil
                    }
                } else if targetTab != selection {
                    ADHapticManager.shared.selectionTick()
                    withAnimation(ADSpring.pill) {
                        selection = targetTab
                    }
                }
                isDragging = false
            }
    }
}
