//
//  ScrollEdgeEffect.swift
//  glance
//
//  How rows leave the page as they scroll beneath the header at the top or
//  the tab bar at the bottom: the same dissolve-and-soften as the incoming
//  page of a tab swipe (see SettingsPager), rather than frosted glass laid
//  over the content.
//
//  Two halves, because SwiftUI has no per-pixel variable blur that works
//  over AppKit-backed controls:
//  • `ScrollEdgeFeatherMask` fades the page's content out toward both edges,
//    pixel-precise and fixed to the viewport, so whatever is there — rows,
//    cards, previews — dissolves into the window's own material.
//  • `scrollEdgeBlur()` blurs each row by how far it has travelled into
//    either zone. Applied per row in the shared Settings components, so the
//    step between rows is hidden inside the fade.
//
//  Neither tints anything, so there's no visible band when nothing is
//  scrolled beneath the header or tab bar.
//

import SwiftUI

/// Mask for a page's scroll view: fully clear at the window's top and
/// bottom edges, easing to fully opaque by the bottom of the header and a
/// little above the tab bar — exactly where the first and last rows rest,
/// so content is only ever faded once it has actually scrolled under either.
struct ScrollEdgeFeatherMask: View {
    var body: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(height: SettingsMetrics.headerFadeClearHeight)
            LinearGradient(stops: Self.easedStops, startPoint: .top, endPoint: .bottom)
                .frame(height: SettingsMetrics.headerFadeHeight - SettingsMetrics.headerFadeClearHeight)
            Rectangle()
            LinearGradient(stops: Self.easedStops, startPoint: .bottom, endPoint: .top)
                .frame(height: SettingsMetrics.footerFadeHeight - SettingsMetrics.footerFadeClearHeight)
            Color.clear
                .frame(height: SettingsMetrics.footerFadeClearHeight)
        }
    }

    /// Clear → opaque, eased rather than linear so content holds on a little
    /// longer before thinning out — the same curve shape as the swipe's
    /// feathered edge.
    private static let easedStops: [Gradient.Stop] = [
        .init(color: .black.opacity(0), location: 0),
        .init(color: .black.opacity(0.12), location: 0.3),
        .init(color: .black.opacity(0.45), location: 0.6),
        .init(color: .black.opacity(0.85), location: 0.85),
        .init(color: .black, location: 1),
    ]
}

extension View {
    /// Blurs this view as it scrolls into the header zone at the top, or the
    /// tab bar zone at the bottom, of the enclosing Settings page. A no-op
    /// anywhere between the two.
    func scrollEdgeBlur() -> some View {
        modifier(ScrollEdgeBlur())
    }
}

private struct ScrollEdgeBlur: ViewModifier {
    func body(content: Content) -> some View {
        // Captured up front: `visualEffect`'s closure runs off the main actor.
        let topZone = SettingsMetrics.headerFadeHeight
        let topRadius = SettingsMetrics.headerScrollBlurRadius
        let bottomZone = SettingsMetrics.footerFadeHeight
        let bottomRadius = SettingsMetrics.footerScrollBlurRadius

        content.visualEffect { effect, proxy in
            let scrollSpace = NamedCoordinateSpace.scrollView(axis: .vertical)
            let midY = proxy.frame(in: scrollSpace).midY

            // Distance into each zone as 0…1, measured from the row's center.
            let topT = min(max((topZone - midY) / topZone, 0), 1)
            var bottomT: CGFloat = 0
            if let viewport = proxy.bounds(of: scrollSpace) {
                let distanceFromBottom = viewport.height - midY
                bottomT = min(max((bottomZone - distanceFromBottom) / bottomZone, 0), 1)
            }

            // Smoothstep, so the blur eases in rather than kicking on.
            func eased(_ t: CGFloat) -> CGFloat { t * t * (3 - 2 * t) }
            let radius = max(topRadius * eased(topT), bottomRadius * eased(bottomT))
            return effect.blur(radius: radius)
        }
    }
}
