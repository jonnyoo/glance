//
//  CollapseTransition.swift
//  glance
//
//  A list row leaving (or arriving): it blurs and fades while its height
//  closes to nothing, so the rows below glide up into the space instead of
//  jumping. Driven by whatever animation the removal runs in — use
//  `SettingsMetrics.rowTransitionAnimation`. Arriving rows play it in reverse.
//

import SwiftUI

extension AnyTransition {
    /// Blur + fade + height collapse. See `CollapseTransition`.
    static var collapseBlur: AnyTransition { AnyTransition(CollapseTransition()) }
}

struct CollapseTransition: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        let isShown = phase.isIdentity
        HeightFractionLayout(fraction: isShown ? 1 : 0) {
            content
                .blur(radius: isShown ? 0 : SettingsMetrics.rowTransitionBlur)
                .opacity(isShown ? 1 : 0)
        }
        // The row keeps its full height inside; only the slot it occupies
        // shrinks, so it's cut off from the bottom up rather than squashed.
        .clipped()
    }
}

/// Reports `fraction` of its child's natural height while laying the child
/// out at full height, pinned to the top. Animatable, so the slot closes
/// smoothly and everything after it follows frame by frame.
private struct HeightFractionLayout: Layout {
    var fraction: CGFloat

    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: size.height * min(max(fraction, 0), 1))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        child.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: size.height)
        )
    }
}
