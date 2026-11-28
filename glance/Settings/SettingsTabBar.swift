//
//  SettingsTabBar.swift
//  glance
//
//  Floating pill tab bar pinned to the bottom of the Settings window. The
//  selected tab sits on its own highlight pill, which slides between tabs
//  and widens to show that tab's title.
//
//  Fully driven by the pager's transition progress rather than its own
//  animations: mid-swipe, the outgoing tab's title is partway collapsed,
//  the incoming tab's partway unfurled, and the pill sits partway between
//  them — all tracking the fingers, and all settling on the same spring.
//

import SwiftUI

struct SettingsTabBar: View {
    let tabs: [SettingsTab]
    let current: SettingsTab
    let incoming: SettingsTab?
    /// 0…1 from `current` to `incoming`; may overshoot slightly on a spring.
    let progress: CGFloat
    /// Rubber-band past the first/last tab — see `SettingsPagerModel.edgeOverscroll`.
    /// Positive reaches past the trailing end, negative past the leading end.
    let overscroll: CGFloat
    let onSelect: (SettingsTab) -> Void

    private var clampedProgress: CGFloat { max(0, min(1, progress)) }

    /// How far each tab is "selected": 1 shows its title and owns the pill.
    private func reveal(for tab: SettingsTab) -> CGFloat {
        guard let incoming else { return tab == current ? 1 : 0 }
        if tab == current { return 1 - clampedProgress }
        if tab == incoming { return clampedProgress }
        return 0
    }

    var body: some View {
        TabBarLayout(
            currentIndex: tabs.firstIndex(of: current),
            incomingIndex: incoming.flatMap { tabs.firstIndex(of: $0) },
            progress: clampedProgress,
            pillStretch: overscroll * SettingsMetrics.tabBarOverscrollPillStretch
        ) {
            // First subview, so it's laid out (and drawn) beneath the items.
            Capsule()
                .fill(SettingsMetrics.selectedPillColor)
                .overlay(
                    Capsule()
                        .strokeBorder(SettingsMetrics.selectedPillBorder, lineWidth: 1)
                )

            ForEach(tabs) { tab in
                item(tab)
            }
        }
        .padding(.horizontal, SettingsMetrics.tabBarHorizontalPadding)
        .frame(height: SettingsMetrics.tabBarHeight)
        .background {
            // The window's own material — same saturation boost and thinned
            // tint (see `AppearanceAdaptiveVisualEffectView`) — so the bar
            // reads as a lighter pane of the same glass. SwiftUI's
            // `.regularMaterial` can't take those adjustments and showed the
            // desktop greyer and flatter than the window around it. Rows
            // passing beneath are already dissolved by the bottom scroll-edge
            // fade, so it needn't blur them itself.
            VisualEffectView()
                .clipShape(Capsule())
                .padding(outerStretchEdge, -outerStretch)
            Capsule()
                .fill(SettingsMetrics.tabBarTint)
                .padding(outerStretchEdge, -outerStretch)
        }
        .overlay(
            Capsule()
                .strokeBorder(SettingsMetrics.tabBarBorder, lineWidth: 1)
                .padding(outerStretchEdge, -outerStretch)
                .allowsHitTesting(false)
        )
        // Overscroll: the bar leans toward the tab the swipe is reaching for
        // while its capsule stretches out that way (above) — always a little
        // further than the pill inside it, so the pill keeps its gap and
        // never pokes through. Driven by the same rubber band as the page,
        // so it springs back in step when the fingers let go.
        .scaleEffect(
            x: 1,
            y: 1 - abs(overscroll) * SettingsMetrics.tabBarOverscrollSquash
        )
        .offset(x: overscroll * SettingsMetrics.tabBarOverscrollShift)
    }

    /// Points the outer capsule grows past its resting edge on overscroll.
    private var outerStretch: CGFloat {
        abs(overscroll) * SettingsMetrics.tabBarOverscrollStretch
    }

    /// The side facing the (missing) tab the swipe is reaching for.
    private var outerStretchEdge: Edge.Set {
        overscroll > 0 ? .trailing : .leading
    }

    private func item(_ tab: SettingsTab) -> some View {
        let amount = reveal(for: tab)
        let isSelected = amount >= 0.5
        let horizontalPadding = SettingsMetrics.tabItemHorizontalPadding
            + (SettingsMetrics.selectedTabItemHorizontalPadding - SettingsMetrics.tabItemHorizontalPadding) * amount

        return Button {
            onSelect(tab)
        } label: {
            HStack(spacing: 0) {
                SettingsTabGlyph(icon: tab.icon)
                TabTitleReveal(title: tab.title, amount: amount)
            }
            .foregroundStyle(SettingsMetrics.textPrimary)
            .padding(.horizontal, horizontalPadding)
            .frame(height: SettingsMetrics.tabItemHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(tab.title)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Lays the items out in a row at their natural (reveal-dependent) widths,
/// then places the pill — always the first subview — on the current tab's
/// frame, interpolated toward the incoming tab's frame by `progress`.
/// Doing it in one layout pass keeps the pill glued to the items with no
/// frame of lag, which matters when it's tracking a finger.
private struct TabBarLayout: Layout {
    var currentIndex: Int?
    var incomingIndex: Int?
    var progress: CGFloat
    /// Extra pill width, in points, toward the trailing end when positive or
    /// the leading end when negative; the opposite side stays put.
    var pillStretch: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.dropFirst().map { $0.sizeThatFits(.unspecified) }
        return CGSize(
            width: sizes.reduce(0) { $0 + $1.width },
            height: sizes.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var frames: [CGRect] = []
        for item in subviews.dropFirst() {
            let size = item.sizeThatFits(.unspecified)
            let frame = CGRect(x: x, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
            item.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(size))
            frames.append(frame)
            x += size.width
        }

        guard let pill = subviews.first else { return }
        guard let currentIndex, frames.indices.contains(currentIndex) else {
            pill.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .zero)
            return
        }
        var frame = frames[currentIndex]
        if let incomingIndex, frames.indices.contains(incomingIndex) {
            let target = frames[incomingIndex]
            frame = CGRect(
                x: frame.minX + (target.minX - frame.minX) * progress,
                y: frame.minY + (target.minY - frame.minY) * progress,
                width: frame.width + (target.width - frame.width) * progress,
                height: frame.height + (target.height - frame.height) * progress
            )
        }
        if pillStretch > 0 {
            frame.size.width += pillStretch
        } else if pillStretch < 0 {
            frame.origin.x += pillStretch
            frame.size.width -= pillStretch
        }
        pill.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
    }
}

/// A tab's title, partially unfurled: it occupies `amount` of its natural
/// width (so the item and the pill grow with it), and reads as sliding out
/// of the icon beside it — fading, unblurring, and feathered at its
/// trailing edge where it's still cut off.
private struct TabTitleReveal: View {
    let title: String
    let amount: CGFloat

    var body: some View {
        let hidden = 1 - amount
        RevealWidthLayout(amount: amount) {
            Text(title)
                .font(SettingsMetrics.tabTitleFont)
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 7)
                .opacity(Double(amount * amount))
                .blur(radius: hidden * SettingsMetrics.tabLabelRevealBlur)
                .offset(x: hidden * -SettingsMetrics.tabLabelRevealOffset)
        }
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: max(0, 1 - hidden * 0.6)),
                    .init(color: amount >= 1 ? .black : .clear, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            // Leave room for the blur's halo when fully shown.
            .padding(.vertical, -6)
        }
        // The button already carries the title as its label.
        .accessibilityHidden(true)
    }
}

/// Reports `amount` × its child's natural width, while still laying the
/// child out at full width from the leading edge.
private struct RevealWidthLayout: Layout {
    var amount: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified)
        return CGSize(width: ideal.width * max(0, amount), height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let ideal = child.sizeThatFits(.unspecified)
        child.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(ideal))
    }
}

/// A tab's bare glyph — an SF Symbol or template asset, no badge behind it.
private struct SettingsTabGlyph: View {
    let icon: SettingsTabIcon

    var body: some View {
        Group {
            switch icon {
            case .system(let name):
                Image(systemName: name)
                    .font(.system(size: SettingsMetrics.tabGlyphSize, weight: .medium))
            case .asset(let name):
                Image(name)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: SettingsMetrics.tabGlyphSize + 1, height: SettingsMetrics.tabGlyphSize + 1)
                    .offset(y: 1)
            }
        }
        // Fixed box so glyphs of different widths space evenly along the bar.
        .frame(width: SettingsMetrics.tabGlyphSize + 4, height: SettingsMetrics.tabGlyphSize + 4)
    }
}
