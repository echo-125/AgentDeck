import SwiftUI

/// Horizontal scrollable shelf modeled on Kumone's Shelf component,
/// using internal edge padding so capsules slide cleanly under the edges.
struct ADHorizontalShelf<Content: View>: View {
    var spacing: CGFloat = 7
    var verticalPadding: CGFloat = 2
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: spacing) {
                content()
            }
            .padding(.horizontal, 2)
            .padding(.vertical, verticalPadding)
        }
    }
}
