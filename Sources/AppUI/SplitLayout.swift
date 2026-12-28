import SwiftUI

/// Keeps a pane's content from setting the window's height. A split view, and an inspector inside it, also measure a pane at zero width,
/// where any wrapped text is thousands of points tall; taking that height moved the sidebar, the message field and the scroll edges out
/// of the window. Every pane of a split view or an inspector stands in one (`noUnwrappedSplitOrInspectorPanes`).
struct SplitColumn: Layout {
    var minimumHeight: CGFloat = 0
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? subviews.first?.sizeThatFits(proposal).width ?? 0, height: max(proposal.height ?? 0, minimumHeight))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The child's size at the last measured width. A stack probes one width with many heights, and the capped layouts below measure the child
/// without regard to the offered height, so the probes share one measurement. SwiftUI calls `updateCache` when the layout or its content changes.
struct WidthSizeCache {
    private var entry: (width: CGFloat?, size: CGSize)?
    mutating func size(width: CGFloat?, measure: () -> CGSize) -> CGSize {
        if let entry, entry.width == width { return entry.size }
        let size = measure()
        entry = (width, size)
        return size
    }
}

/// Bounds a view's height to `maxHeight`; at zero width, where the split view's probe wraps every letter, it takes no height.
struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat
    func makeCache(subviews: Subviews) -> WidthSizeCache { WidthSizeCache() }
    func updateCache(_ cache: inout WidthSizeCache, subviews: Subviews) { cache = WidthSizeCache() }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout WidthSizeCache) -> CGSize {
        guard let child = subviews.first, proposal.width.map({ $0 > 0 }) ?? true else { return .zero }
        let cap = max(0, maxHeight)
        // The child gets the cap itself, so a `ViewThatFits` inside chooses by it.
        // Keep the reported height independent of `proposal.height` so an outer `VStack` with a sibling
        // `ScrollView` (such as `OverviewView`) treats this view as fixed-size up to `maxHeight` instead of
        // splitting space 50/50 and crushing it on its zero-height flexibility probe.
        let size = cache.size(width: proposal.width) { child.sizeThatFits(ProposedViewSize(width: proposal.width, height: cap)) }
        return CGSize(width: size.width, height: min(size.height, cap))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout WidthSizeCache) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Content at its own height up to `maxHeight`, scrolled beyond it. One view for both, so a card keeps its state when the window resizes;
/// `ViewThatFits` would build it again.
struct BoundedVerticalScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    var body: some View {
        CappedScrollHeightLayout(maxHeight: maxHeight) {
            ScrollView(.vertical) {
                VStack(spacing: 0) { content }.background(OverlayScrollers())
            }.scrollBounceBehavior(.basedOnSize)
        }
    }
}

private struct CappedScrollHeightLayout: Layout {
    let maxHeight: CGFloat
    func makeCache(subviews: Subviews) -> WidthSizeCache { WidthSizeCache() }
    func updateCache(_ cache: inout WidthSizeCache, subviews: Subviews) { cache = WidthSizeCache() }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout WidthSizeCache) -> CGSize {
        guard let scroll = subviews.first, proposal.width.map({ $0 > 0 }) ?? true else { return .zero }
        let cap = max(0, maxHeight)
        // A scroll view takes any height it is offered; only without an offer does it report its content's.
        // Keep the reported height independent of `proposal.height` so an outer `VStack` with a sibling
        // `ScrollView` (such as `OverviewView`) treats the bounded card as fixed-size up to `maxHeight`
        // instead of splitting space 50/50 and crushing the card to zero height.
        let natural = cache.size(width: proposal.width) { scroll.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        return CGSize(width: natural.width, height: min(natural.height, cap))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout WidthSizeCache) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The chat's column: bars at the top, the conversation, the cards that wait for a decision, strips, the message field. Whatever the bars
/// and cards need, the field stays inside the bounds and the conversation keeps a part of the middle.
/// Takes exactly five views; an `EmptyView` or a bare `if` would drop out and shift the others.
struct ChatPaneLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 5, bounds.width > 0 else { return }
        func natural(_ index: Int) -> CGFloat { subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height }
        let bottom = min(natural(4), bounds.height * 0.55)
        let top = min(natural(0), (bounds.height - bottom) * 0.25)
        let strips = min(natural(3), (bounds.height - top - bottom) * 0.45)
        let middle = max(0, bounds.height - top - strips - bottom)
        // At least three lines of the conversation, also under every card, strip and banner at once in a low window.
        let cards = min(natural(2), max(0, middle - min(max(middle * 0.28, 60), 140)))
        var y = bounds.minY
        for (index, height) in [top, middle - cards, cards, strips].enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.midX, y: y), anchor: .top, proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height
        }
        // From the lower edge: a field taller than its share covers the conversation, never the window's edge.
        subviews[4].place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom, proposal: ProposedViewSize(width: bounds.width, height: bottom))
    }
}

/// The Overview column: top chrome (a category's header), the scrolling page, and the coordinator panel at the bottom.
/// Whatever stands above or inside the coordinator, the panel stays inside the window and never clips its composer.
/// Takes exactly three views; an `EmptyView` or a bare `if` would drop out and shift the others.
struct OverviewPaneLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3, bounds.width > 0 else { return }
        let width = bounds.width, height = bounds.height
        let topNatural = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let coordinatorNatural = subviews[2].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let coordinatorHeight = min(coordinatorNatural, height)
        let topHeight = min(topNatural, max(0, height - coordinatorHeight))
        let pageHeight = max(0, height - topHeight - coordinatorHeight)
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                          proposal: ProposedViewSize(width: width, height: topHeight))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.minY + topHeight), anchor: .top,
                          proposal: ProposedViewSize(width: width, height: pageHeight))
        // From the lower edge: the coordinator panel and its composer never extend past the window's bottom edge.
        subviews[2].place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom,
                          proposal: ProposedViewSize(width: width, height: coordinatorHeight))
    }
}
