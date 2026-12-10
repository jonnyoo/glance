//
//  SettingsControls.swift
//  glance
//
//  Reusable pieces for the Settings window: a pill-shaped setting row, a
//  custom toggle, a slider row, an action-button row, the background blur,
//  and the NSWindow chrome configurator.
//

import SwiftUI
import AppKit
import CoreImage


/// What a tab's icon actually is — a built-in SF Symbol, or a template
/// image from the asset catalog for marks with no SF Symbol equivalent.
enum SettingsTabIcon {
    case system(String)
    case asset(String)
}

/// Small "i" glyph that reveals a short explanation in a native popover on
/// tap. Drop it next to a row's title (see `SettingsRowContent.info`) or
/// standalone anywhere a setting needs a one-line explanation. `.warning`
/// swaps the glyph for an amber triangle, for a choice that works but has a catch.
struct SettingsInfoButton: View {
    enum Style {
        case info
        case warning
    }

    let text: String
    var style: Style = .info
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: style == .info ? "info.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(style == .info ? SettingsMetrics.textTertiary : SettingsMetrics.cautionColor)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style == .info ? "More information" : "Warning")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(SettingsMetrics.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 220, alignment: .leading)
                .padding(12)
        }
    }
}

/// One settings row: label (+ optional subtitle) on the leading edge,
/// arbitrary trailing control. Pill-shaped, 430x50, radius 17, translucent
/// fill + hairline border.
struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    /// Explanatory text for an inline `SettingsInfoButton`; `nil` renders no icon.
    var info: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        SettingsRowContent(title: title, subtitle: subtitle, info: info, trailing: trailing)
            .background(SettingsMetrics.rowColor)
            .overlay(
                RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius)
                    .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
            )
            .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius))
    }
}

/// Inner label + trailing control shared by standalone rows and grouped cards.
struct SettingsRowContent<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    /// Caps the subtitle's width so it wraps instead of stretching toward
    /// the trailing control; `nil` (the default) leaves it unconstrained.
    var subtitleMaxWidth: CGFloat? = nil
    /// Explanatory text for an inline `SettingsInfoButton`; `nil` renders no icon.
    var info: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(SettingsMetrics.rowFont)
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    if let info {
                        SettingsInfoButton(text: info)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: subtitleMaxWidth, alignment: .leading)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        // `minHeight`, not a fixed `height` — every existing (subtitle-less)
        // row still sizes to exactly `rowHeight`, but a wrapped subtitle can
        // grow the row taller instead of getting clipped.
        .frame(minHeight: SettingsMetrics.rowHeight)
        .padding(.vertical, subtitle == nil ? 0 : 10)
        .scrollEdgeBlur()
    }
}

/// A trailing `Menu` rendered as a pill that hugs its label — the capsule
/// grows and shrinks with the current selection's text rather than sitting
/// at a fixed width. Shared by General's "Display on" row and Camera's
/// per-slot device pickers, so every dropdown in Settings looks the same.
struct SettingsMenuPickerPill<MenuContent: View>: View {
    let label: String
    @ViewBuilder var menuContent: () -> MenuContent

    var body: some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: 6) {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(SettingsMetrics.textPrimary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textSecondary)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Capsule().fill(SettingsMetrics.pickerPillFill))
            .overlay {
                Capsule()
                    .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
            }
            .contentShape(Capsule())
        }
        // `.button` + `.plain` renders the label as ordinary SwiftUI
        // content, so the capsule chrome and padding above are honored.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        // Window-level accent tint otherwise paints the menu label blue.
        .tint(SettingsMetrics.textPrimary)
    }
}

/// Multiple `SettingsRowContent` rows in one card, separated by hairline
/// dividers that match `rowBorder`.
struct SettingsGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .background(SettingsMetrics.rowColor)
        .overlay(
            RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius)
                .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
        )
        .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius))
    }
}

/// Hairline between rows inside a `SettingsGroup`, inset to line up with
/// the rows' own text and trailing controls rather than the card's edges.
struct SettingsGroupDivider: View {
    var body: some View {
        Rectangle()
            .fill(SettingsMetrics.rowBorder)
            .frame(height: SettingsMetrics.rowBorderWidth)
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
    }
}

/// The system switch, so it picks up AppKit's own rendering rather than a
/// hand-drawn approximation. Only renders correctly because the window is
/// `.titled` and can become key — see `WindowConfiguringView.configure`;
/// a never-key window draws this desaturated and ignores `.tint`.
struct GlanceToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("", isOn: $isOn)
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.small)
            .tint(GlanceTheme.accent)
    }
}

/// A row combining a title/subtitle with a slider and its live numeric
/// value — used for the raw threshold controls on the Recognition page.
struct SettingsSlider: View {
    let title: String
    var subtitle: String? = nil
    let value: Binding<Float>
    let range: ClosedRange<Float>
    var format: (Float) -> String = { String(format: "%.2f", $0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(SettingsMetrics.rowFont)
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(SettingsMetrics.textSecondary)
                    }
                }
                Spacer()
                Text(format(value.wrappedValue))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(SettingsMetrics.textSecondary)
            }
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Float($0) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            )
            .tint(GlanceTheme.accent)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 10)
        .background(SettingsMetrics.rowColor)
        .overlay(
            RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius)
                .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
        )
        .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius))
    }
}

/// A row pairing a title/subtitle with an action button — used for "Redo
/// Face Enrollment", "Change Password", etc.
struct SettingsActionRow: View {
    let title: String
    var subtitle: String? = nil
    let buttonTitle: String
    var isDestructive: Bool = false
    var isEnabled: Bool = true
    let action: () -> Void

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle) {
            SettingsActionButton(title: buttonTitle, isDestructive: isDestructive, isEnabled: isEnabled, action: action)
        }
    }
}

/// The un-chromed twin of `SettingsActionRow`, for dropping directly inside
/// a `SettingsGroup` alongside other rows.
struct SettingsActionRowContent: View {
    let title: String
    var subtitle: String? = nil
    let buttonTitle: String
    var isDestructive: Bool = false
    var isEnabled: Bool = true
    let action: () -> Void

    var body: some View {
        SettingsRowContent(title: title, subtitle: subtitle) {
            SettingsActionButton(title: buttonTitle, isDestructive: isDestructive, isEnabled: isEnabled, action: action)
        }
    }
}

/// The accent pill button both action-row flavors above render.
struct SettingsActionButton: View {
    let title: String
    var isDestructive: Bool = false
    var isEnabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(isDestructive ? Color.red.opacity(0.85) : GlanceTheme.accent)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
    }
}

/// A grouped row whose control is a discrete slider: title on the leading
/// edge, the currently-selected option's label on the trailing edge, and
/// the slider itself beneath both. Sized by its content, not
/// `SettingsMetrics.rowHeight`, since it needs two stacked lines.
struct SettingsSteppedSliderRowContent: View {
    let title: String
    let valueLabel: String
    /// Index into the option list, not a real quantity — see `AutoLockInterval.sliderIndex`.
    @Binding var index: Double
    let stopCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(SettingsMetrics.rowFont)
                    .foregroundStyle(SettingsMetrics.textPrimary)
                Spacer(minLength: 8)
                Text(valueLabel)
                    .font(SettingsMetrics.rowFont)
                    .foregroundStyle(SettingsMetrics.textSecondary)
            }
            Slider(value: $index, in: 0...Double(max(stopCount - 1, 1)), step: 1)
                .controlSize(.regular)
                .tint(GlanceTheme.accent)
                .padding(.top, 8)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, SettingsMetrics.sliderRowVerticalPadding)
    }
}

/// A grouped row whose control is a discrete slider with every stop's own
/// label laid out beneath it instead of a single "current value" readout on
/// the title line. Used by Recognition's confidence, distance and edge-light
/// sliders, which snap to three or four named stops.
struct SettingsOptionSliderRowContent: View {
    let title: String
    /// One label per stop, left-to-right; the first is leading-aligned, the
    /// last trailing-aligned, and any in between centered under its stop.
    let stepLabels: [String]
    /// Index into the option list, not a real quantity — see `AutoLockInterval.sliderIndex`.
    @Binding var index: Double
    let stopCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(SettingsMetrics.rowFont)
                .foregroundStyle(SettingsMetrics.textPrimary)
            // Tighter than the title-to-slider gap above, so the labels
            // read as annotating the slider's stops rather than floating a
            // full row's worth of space below it.
            VStack(alignment: .leading, spacing: 2) {
                Slider(value: $index, in: 0...Double(max(stopCount - 1, 1)), step: 1)
                    .controlSize(.regular)
                    .tint(GlanceTheme.accent)
                SliderStopLabelsLayout {
                    ForEach(Array(stepLabels.enumerated()), id: \.offset) { _, label in
                        Text(label)
                            .font(.system(size: 13))
                            .foregroundStyle(SettingsMetrics.textTertiary)
                            .fixedSize()
                    }
                }
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, SettingsMetrics.sliderRowVerticalPadding)
    }
}

/// Lays a slider's stop labels out under their stops. Equal-width columns
/// only line up for three stops (the middle one at exactly half-way); with
/// four, the inner labels would sit at 3/8 and 5/8 rather than the stops'
/// 1/3 and 2/3. The ends stay flush with the track's edges, as before.
private struct SliderStopLabelsLayout: Layout {
    /// Half the slider knob's width — how far the first/last stop's centre
    /// sits in from the track's ends.
    private let knobInset: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(
            width: proposal.width ?? sizes.reduce(0) { $0 + $1.width },
            height: sizes.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let last = subviews.count - 1
        guard last >= 0 else { return }
        let track = max(0, bounds.width - knobInset * 2)
        for (position, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let x: CGFloat
            if position == 0 {
                x = bounds.minX
            } else if position == last {
                x = bounds.maxX - size.width
            } else {
                let stopX = bounds.minX + knobInset + track * CGFloat(position) / CGFloat(last)
                x = stopX - size.width / 2
            }
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(size))
        }
    }
}

/// A destructive button that only fires after being held down continuously,
/// filling with red left-to-right as confirmation of progress — used
/// instead of a confirmation dialog so the commitment is cancellable
/// mid-hold rather than a single easy-to-reflex click.
struct HoldToConfirmButton: View {
    let title: String
    var holdDuration: TimeInterval = 3
    let action: () -> Void

    @State private var fillProgress: CGFloat = 0

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(SettingsMetrics.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        SettingsMetrics.neutralButtonFill
                        // Plain rectangle, not a capsule — a capsule scaled
                        // down renders as a shrunken pill, not a growing edge.
                        Rectangle()
                            .fill(SettingsMetrics.destructiveFill)
                            .frame(width: proxy.size.width * fillProgress)
                    }
                }
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .onLongPressGesture(minimumDuration: holdDuration) {
                action()
                // Drain right away rather than waiting on release: if the
                // action covers this button (e.g. About's confirmation
                // popup), the release may never reach `onPressingChanged`.
                withAnimation(.easeOut(duration: 0.18)) { fillProgress = 0 }
            } onPressingChanged: { isPressing in
                // The animation itself is the progress indicator, driven
                // purely off press state — no separate timer to drift out
                // of step with the gesture's `minimumDuration`.
                withAnimation(.linear(duration: isPressing ? holdDuration : 0.18)) {
                    fillProgress = isPressing ? 1 : 0
                }
            }
    }
}

/// Standalone accent-filled button matching `SettingsActionRow`'s trailing
/// button. Used both inside rows (`compact`) and on its own in centered
/// empty/locked states.
struct SettingsPrimaryButton: View {
    let title: String
    var isEnabled: Bool = true
    /// Row-height padding; `false` gives the roomier standalone size.
    var compact: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, compact ? 14 : 16)
                .padding(.vertical, compact ? 6 : 7)
                .background(GlanceTheme.accent)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
    }
}

/// Centered icon + message + primary button — a settings page's "needs
/// unlocking" or "nothing set up yet" state. Shared by Password and Your
/// Face rather than each page keeping its own copy.
struct SettingsEmptyStateView: View {
    let icon: String
    let message: String
    let buttonTitle: String
    var isButtonEnabled: Bool = true
    var caption: String? = nil
    let action: () -> Void

    var body: some View {
        VStack(spacing: SettingsMetrics.emptyStateSpacing) {
            Image(systemName: icon)
                .font(.system(size: SettingsMetrics.emptyStateIconSize, weight: .regular))
                .foregroundStyle(SettingsMetrics.textTertiary)

            Text(message)
                .font(SettingsMetrics.rowFont)
                .foregroundStyle(SettingsMetrics.textSecondary)

            SettingsPrimaryButton(title: buttonTitle, isEnabled: isButtonEnabled, action: action)

            if let caption {
                SettingsCaption(text: caption)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, minHeight: SettingsMetrics.emptyStateMinHeight)
    }
}

/// Centered icon + title + subtitle + primary button — a feature's "off" page
/// that explains what it does before switching it on (today, Places). The
/// optional `warning` sits above the button, e.g. a missing permission.
struct SettingsIntroView: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    let buttonTitle: String
    var isButtonEnabled: Bool = true
    var warning: String? = nil
    /// Plain text under the button, e.g. why the last attempt failed.
    var caption: String? = nil
    let action: () -> Void

    var body: some View {
        VStack(spacing: SettingsMetrics.emptyStateSpacing) {
            Image(systemName: icon)
                .font(.system(size: SettingsMetrics.emptyStateIconSize, weight: .regular))
                .foregroundStyle(GlanceTheme.accent)

            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(SettingsMetrics.rowFont)
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let warning {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(GlanceTheme.statusDenied)
                    Text(warning)
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12))
                .frame(maxWidth: 340)
            }

            SettingsPrimaryButton(title: buttonTitle, isEnabled: isButtonEnabled, action: action)
                .padding(.top, 4)

            if let caption {
                SettingsCaption(text: caption)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, minHeight: SettingsMetrics.emptyStateMinHeight)
    }
}

/// The shared "Glance is off" screen every session-gated page shows while locked — the Places intro's layout, with a
/// lock. "Turn on" still goes through Touch ID; the prompt itself says so.
///
/// If turning on failed because the session key is gone but its encrypted data isn't (a migrated or restored Mac),
/// "Turn on" can never succeed — so the button becomes "Clear all data", opening the same confirmation as About's row.
struct GlanceOffStateView: View {
    let isUnlocking: Bool
    var error: String? = nil
    let action: () -> Void

    @State private var isConfirmingClear = false

    /// Recorded by the failed attempt itself — `unlockSession` confirmed the key's absence with an authenticated context.
    private var isDataUnreadable: Bool {
        error != nil && !isUnlocking && SecureCredentialManager.isSessionKeyMissing
    }

    var body: some View {
        if isDataUnreadable {
            SettingsIntroView(
                icon: "lock.trianglebadge.exclamationmark.fill",
                title: String(localized: "Glance can't read its data"),
                subtitle: String(localized: "It was encrypted on another Mac, likely before a migration or Time Machine restore. ")
                    + "Clear all data to set Glance up again.",
                buttonTitle: String(localized: "Clear all data"),
                action: { withAnimation(SettingsMetrics.popupAnimation) { isConfirmingClear = true } }
            )
            .clearAllDataPopup(isPresented: $isConfirmingClear)
        } else {
            SettingsIntroView(
                icon: "lock.fill",
                title: String(localized: "Glance is off"),
                buttonTitle: isUnlocking ? "Authenticating…" : "Turn on",
                isButtonEnabled: !isUnlocking,
                caption: error,
                action: action
            )
        }
    }
}

/// Section caption used above a group of rows on a settings page (distinct
/// from the sidebar's own section headers).
struct SettingsCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(SettingsMetrics.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .scrollEdgeBlur()
    }
}

/// Left-aligned section title sitting above a settings card.
struct SettingsSectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(SettingsMetrics.sectionTitleFont)
            .foregroundStyle(SettingsMetrics.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, SettingsMetrics.sectionTitleHorizontalInset)
            .padding(.top, SettingsMetrics.sectionTitleVerticalPadding)
            .scrollEdgeBlur()
    }
}

/// A row of `SettingsOptionTile`s with no chrome of its own — the option
/// picker's equivalent of `SettingsRowContent`. Drop directly inside a
/// `SettingsGroup`, or wrap in `SettingsOptionCard` for a standalone picker.
struct SettingsOptionRow<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: SettingsMetrics.optionItemSpacing) {
            content()
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, SettingsMetrics.optionCardVerticalPadding)
        .scrollEdgeBlur()
    }
}

/// `SettingsOptionRow` with its own card chrome, for a picker that stands
/// alone rather than connecting to a row above it.
struct SettingsOptionCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        SettingsOptionRow(content: content)
            .background(
                RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius)
                    .fill(SettingsMetrics.rowColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius)
                    .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
            )
    }
}

/// A title (+ optional subtitle) on the leading edge and a trailing run of
/// fixed-width `SettingsOptionTile`s — for pickers compact enough to share
/// a row with their label. Drop directly inside a `SettingsGroup`.
struct SettingsLabeledOptionRow<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        // Top-aligned, and the vertical padding puts the title's first line
        // where a single-line `SettingsRowContent`'s title sits.
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(SettingsMetrics.rowFont)
                    .foregroundStyle(SettingsMetrics.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        // Same cap as `SettingsRowContent`'s Liveness
                        // detection subtitle, so both wrap at the same
                        // width instead of one stretching further than the
                        // other depending on how many tiles sit beside it.
                        .frame(maxWidth: SettingsMetrics.rowSubtitleMaxWidth, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 12)

            HStack(alignment: .top, spacing: SettingsMetrics.optionItemSpacing) {
                content()
            }
            // Tiles keep their size; a long subtitle wraps instead.
            .layoutPriority(1)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, SettingsMetrics.optionCardVerticalPadding)
        .scrollEdgeBlur()
    }
}

/// One selectable preview tile: artwork on a filled rounded rect, a label
/// beneath, and an accent ring when selected. Selection is just a `Bool`, so
/// this serves single-select and multi-select pickers alike.
struct SettingsOptionTile<Preview: View>: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    /// Defaults to the standard swatch height every other option picker
    /// uses; `UnlockAnimationPicker` passes a taller value so its artwork
    /// has real room — see `SettingsMetrics.unlockAnimationOptionPreviewSize`.
    var previewHeight: CGFloat = SettingsMetrics.optionPreviewHeight
    /// `nil` shares the row's width equally with sibling tiles; a value
    /// pins it, for tiles in a `SettingsLabeledOptionRow`.
    var previewWidth: CGFloat? = nil
    @ViewBuilder var preview: () -> Preview

    /// Tint for artwork drawn as plain shapes, so tiles that don't supply
    /// their own coloring still read as selected/unselected.
    static func previewTint(isSelected: Bool) -> Color {
        isSelected
            ? SettingsMetrics.textPrimary.opacity(0.55)
            : SettingsMetrics.textSecondary.opacity(0.7)
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                preview()
                    .frame(width: previewWidth)
                    .frame(maxWidth: previewWidth == nil ? .infinity : nil)
                    .frame(height: previewHeight)
                    .background {
                        SettingsMetrics.optionPreviewFill
                        if isSelected {
                            GlanceTheme.accent.opacity(SettingsMetrics.optionPreviewSelectedTintOpacity)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.optionPreviewCornerRadius, style: .continuous))
                    // Shadow the filled tile alone — selection stroke is overlaid
                    // after so it never changes shadow weight across options.
                    .compositingGroup()
                    .shadow(
                        color: SettingsMetrics.optionPreviewShadowColor,
                        radius: SettingsMetrics.optionPreviewShadowRadius,
                        x: 0,
                        y: 0
                    )
                    .overlay(
                        // Outer black ring (dark mode only) — sits just outside
                        // the rowBorder stroke.
                        RoundedRectangle(
                            cornerRadius: SettingsMetrics.optionPreviewCornerRadius
                                + SettingsMetrics.optionPreviewOuterStrokeWidth,
                            style: .continuous
                        )
                        .strokeBorder(
                            SettingsMetrics.optionPreviewOuterStroke,
                            lineWidth: SettingsMetrics.optionPreviewOuterStrokeWidth
                        )
                        .padding(-SettingsMetrics.optionPreviewOuterStrokeWidth)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: SettingsMetrics.optionPreviewCornerRadius, style: .continuous)
                            .strokeBorder(
                                SettingsMetrics.rowBorder,
                                lineWidth: SettingsMetrics.optionPreviewBorderWidth
                            )
                    )
                    .overlay {
                        if isSelected {
                            // Accent ring ~4pt outside the tile, in addition to
                            // the always-on rowBorder above.
                            let expansion = SettingsMetrics.optionSelectionOutset
                                + SettingsMetrics.optionSelectionStrokeWidth
                            RoundedRectangle(
                                cornerRadius: SettingsMetrics.optionPreviewCornerRadius + expansion,
                                style: .continuous
                            )
                            .strokeBorder(
                                GlanceTheme.accent,
                                lineWidth: SettingsMetrics.optionSelectionStrokeWidth
                            )
                            .padding(-expansion)
                        }
                    }

                Text(title)
                    .font(SettingsMetrics.optionLabelFont)
                    .foregroundStyle(isSelected ? SettingsMetrics.textPrimary : SettingsMetrics.textSecondary)
            }
            .frame(maxWidth: previewWidth == nil ? .infinity : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Unlock animation picker — connects, inside one `SettingsGroup`, to the
/// "Show animation" toggle above it (see `GeneralSettingsPage`).
struct UnlockAnimationPicker: View {
    @Binding var selection: UnlockAnimationStyle
    var isEnabled: Bool = true

    /// How long the live preview holds on the success animation before collapsing.
    private static let previewHoldDuration: Duration = .seconds(1.5)

    var body: some View {
        SettingsLabeledOptionRow(
            title: String(localized: "Style"),
            subtitle: String(localized: "The animation that appears when unlocking your Mac")
        ) {
            ForEach(UnlockAnimationStyle.selectableCases) { style in
                SettingsOptionTile(
                    title: style.title,
                    isSelected: selection == style,
                    action: { selectAndPreview(style) },
                    previewHeight: SettingsMetrics.unlockAnimationOptionPreviewSize.height,
                    previewWidth: SettingsMetrics.unlockAnimationOptionPreviewSize.width
                ) {
                    UnlockAnimationStylePreview(style: style)
                }
            }
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
    }

    /// Picks the tile (a re-tap replays the preview too) and plays that
    /// style's real animation on the notch/pill via `styleOverride`.
    private func selectAndPreview(_ style: UnlockAnimationStyle) {
        selection = style
        NotchOverlayController.shared.present(styleOverride: style)
        Task {
            try? await Task.sleep(for: Self.previewHoldDuration)
            NotchOverlayController.shared.finish(success: true)
        }
    }
}

/// A tile's artwork for one unlock animation style: a black pill (minimal) or
/// rounded panel (original), each showing the real unlock animation's still
/// frame. Shared by Settings' `UnlockAnimationPicker` and onboarding.
struct UnlockAnimationStylePreview: View {
    let style: UnlockAnimationStyle

    var body: some View {
        switch style {
        case .minimal:
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 6)
                UnlockStillThumbnail()
                    .frame(width: 18, height: 18)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Color.black, in: Capsule(style: .continuous))
            .padding(.horizontal, 12)
        case .original:
            VStack {
            UnlockStillThumbnail()
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // .padding(4)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .frame(width: 50, height: 50)
            .padding(.vertical, 10)
        case .none:
            EmptyView()
        }
    }
}

private struct UnlockStillThumbnail: View {
    var body: some View {
        if let url = Bundle.main.url(forResource: "unlockstatic", withExtension: "png"),
           let nsImage = NSImage(contentsOf: url) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Color.clear
        }
    }
}

/// Liveness depth picker — connects, inside one `SettingsGroup`, to the
/// "Liveness checks" toggle above it (see `RecognitionSettingsPage`). Same
/// title-left/tiles-right shape as `UnlockTriggerPicker`.
struct LivenessModePicker: View {
    @Binding var selection: LivenessMode
    var isEnabled: Bool = true

    var body: some View {
        SettingsLabeledOptionRow(
            title: String(localized: "Strength"),
            subtitle: String(localized: "Light includes basic protection. Heavy requires you to blink or slightly move your head.")
        ) {
            ForEach(LivenessMode.allCases) { mode in
                SettingsOptionTile(
                    title: mode.title,
                    isSelected: selection == mode,
                    action: { selection = mode },
                    previewHeight: SettingsMetrics.triggerOptionPreviewSize.height,
                    previewWidth: SettingsMetrics.triggerOptionPreviewSize.width
                ) {
                    Image(systemName: iconName(for: mode))
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(SettingsOptionTile<EmptyView>.previewTint(isSelected: selection == mode))
                }
            }
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
    }

    /// A half-filled shield for Light (it only screens *out* spoofs) versus
    /// a checked one for Heavy (it also demands positive proof of life).
    private func iconName(for mode: LivenessMode) -> String {
        switch mode {
        case .light: return "sun.min.fill"
        case .heavy: return "sun.max.fill"
        }
    }
}

/// Multi-select picker for what arms Face Unlock — connects, inside one
/// `SettingsGroup`, to the "Enable Face Unlock" toggle above it. Tiles
/// toggle rather than replace, but the last remaining selection is sticky:
/// with nothing selected the notch would never appear.
struct UnlockTriggerPicker: View {
    @Binding var selection: Set<UnlockTrigger>
    var isEnabled: Bool = true

    var body: some View {
        SettingsLabeledOptionRow(title: String(localized: "Triggers"), subtitle: String(localized: "Select multiple")) {
            UnlockTriggerTiles(
                selection: $selection,
                tileWidth: SettingsMetrics.triggerOptionPreviewSize.width
            )
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
    }
}

/// The trigger tiles on their own, for `UnlockTriggerPicker` and onboarding's
/// Triggers step. Tiles toggle; the last remaining selection is sticky.
struct UnlockTriggerTiles: View {
    @Binding var selection: Set<UnlockTrigger>
    /// `nil` shares the available width equally between the tiles.
    var tileWidth: CGFloat? = nil

    var body: some View {
        ForEach(UnlockTrigger.allCases) { trigger in
            let isSelected = selection.contains(trigger)
            SettingsOptionTile(
                title: trigger.title,
                isSelected: isSelected,
                action: { toggle(trigger, isSelected: isSelected) },
                previewHeight: SettingsMetrics.triggerOptionPreviewSize.height,
                previewWidth: tileWidth
            ) {
                Image(systemName: trigger.iconName)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(SettingsOptionTile<EmptyView>.previewTint(isSelected: isSelected))
            }
        }
    }

    private func toggle(_ trigger: UnlockTrigger, isSelected: Bool) {
        guard isSelected else {
            selection.insert(trigger)
            return
        }
        // Deselecting the last one is a no-op rather than an error state.
        guard selection.count > 1 else { return }
        selection.remove(trigger)
    }
}

/// Wraps an `NSVisualEffectView` for the window's background blur.
///
/// `.sidebar`, not `.hudWindow` — Apple's own purpose-built material for
/// this element (Finder/Mail/Xcode sidebars), reading as a properly light,
/// neutral glass panel on its own. Both materials still desaturate heavily
/// against real wallpaper, though, which is what `saturationFilter` restores.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    /// `CALayer.filters` is the property that actually reaches this view's
    /// rendered content (confirmed empirically — `.backgroundFilters` moved
    /// saturation by far less).
    private static let lightSaturationFilter: CIFilter = {
        let filter = CIFilter(name: "CIColorControls")!
        filter.setValue(1.55, forKey: "inputSaturation")
        return filter
    }()

    private static let darkSaturationFilter: CIFilter = {
        let filter = CIFilter(name: "CIColorControls")!
        filter.setValue(1.1, forKey: "inputSaturation")
        return filter
    }()

    func makeNSView(context: Context) -> AppearanceAdaptiveVisualEffectView {
        let view = AppearanceAdaptiveVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        // `.followsWindowActiveState`, not `.active` — `.active` pins the
        // material on permanently, so the window stays translucent even
        // when it's neither key nor main.
        view.state = .followsWindowActiveState
        view.wantsLayer = true
        view.lightFilter = Self.lightSaturationFilter
        view.darkFilter = Self.darkSaturationFilter
        view.applyFilterForCurrentAppearance()
        return view
    }

    func updateNSView(_ nsView: AppearanceAdaptiveVisualEffectView, context: Context) {
        // Guarded: the tab bar's copy is updated on every frame of a swipe,
        // and reassigning a material can make AppKit rebuild its layers.
        if nsView.material != material { nsView.material = material }
        if nsView.blendingMode != blendingMode { nsView.blendingMode = blendingMode }
    }
}

/// Swaps between `VisualEffectView`'s light/dark saturation filters live,
/// reacting to the user toggling System Settings' appearance while open,
/// and thins the material's frosted tint for a more transparent window —
/// see `SettingsMetrics.windowMaterialTintOpacityDark`.
final class AppearanceAdaptiveVisualEffectView: NSVisualEffectView {
    var lightFilter: CIFilter?
    var darkFilter: CIFilter?

    private var windowObservers: [NSObjectProtocol] = []

    private var isDark: Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFilterForCurrentAppearance()
        scheduleTintOpacity()
    }

    func applyFilterForCurrentAppearance() {
        let filter = isDark ? darkFilter : lightFilter
        layer?.filters = filter.map { [$0] }
    }

    // MARK: Tint opacity
    //
    // There's no public knob for a material's translucency, and lowering
    // the view's own alpha only reveals the window's opaque grey behind it
    // (the window stays opaque for its native corner mask — see
    // `WindowConfiguringView`). Instead this turns down the material's
    // internal `fill` and `tone` tint layers, leaving its `backdrop` blur
    // as is. Those are AppKit-internal layer names (identical in light and
    // dark, verified on macOS 26); if a future macOS renames them this
    // simply finds nothing and the stock material shows.
    //
    // AppKit rebuilds the material's layers on appearance and key-state
    // changes, so the opacity is reapplied after each.

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
        ]
        windowObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleTintOpacity() }
            }
        }
        scheduleTintOpacity()
    }

    override func layout() {
        super.layout()
        applyTintOpacity()
    }

    /// Next runloop turn: AppKit swaps the material's layers in after the
    /// notification that triggered the change.
    private func scheduleTintOpacity() {
        DispatchQueue.main.async { [weak self] in self?.applyTintOpacity() }
    }

    private func applyTintOpacity() {
        guard let root = layer else { return }
        let opacity = isDark
            ? SettingsMetrics.windowMaterialTintOpacityDark
            : SettingsMetrics.windowMaterialTintOpacityLight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        func visit(_ container: CALayer) {
            let children = container.sublayers ?? []
            // Only a material that's actually blurring the desktop; the
            // inactive state's opaque fill has no backdrop, and thinning it
            // would just expose the window's grey.
            let isTranslucent = children.contains { $0.name?.lowercased() == "backdrop" }
            for child in children {
                if child.name == "fill" || child.name == "tone" {
                    // Restores 1 if AppKit reuses the layer for that state.
                    let target = isTranslucent ? opacity : 1
                    if child.opacity != target { child.opacity = target }
                } else {
                    visit(child)
                }
            }
        }
        visit(root)
    }

    deinit {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
    }
}

/// Configures the hosting `NSWindow`'s chrome once it's available: fully
/// borderless (see `WindowConfiguringView` for why), fixed-size, and
/// background-draggable since there's no title bar to grab.
struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowConfiguringView {
        WindowConfiguringView()
    }

    func updateNSView(_ nsView: WindowConfiguringView, context: Context) {}
}

/// Makes the hosting window an ordinary macOS window that simply doesn't
/// draw a title bar.
///
/// Note: no `setFrame`/`setContentSize` on every layout pass — that fights
/// SwiftUI's resize-to-fit-content pass in a mutual invalidation loop and
/// can crash. Size is set exactly once, here.
final class WindowConfiguringView: NSView {
    private var hasConfigured = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, !hasConfigured else { return }
        hasConfigured = true

        // Deferred by one runloop turn — mutating the window synchronously
        // here (mid SwiftUI render pass) corrupts an AppKit-internal lock
        // and hard-crashes in `_NSSetBoolValueAndNotify`.
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            Self.configure(window)
        }
    }

    private static func configure(_ window: NSWindow) {
        // `.fullSizeContentView` + transparent titlebar + hidden title keeps
        // real titlebar machinery (traffic lights, native corner mask,
        // active/inactive appearance) without drawing a chrome band.
        //
        // `.titled` is also load-bearing: AppKit only lets a window become
        // key if it has a title bar, and a never-key window draws every
        // control desaturated with tint ignored.
        //
        // `.miniaturizable` makes the yellow button work; `.resizable` is
        // deliberately absent, which natively disables the green button too.
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden

        // An empty, item-less `NSToolbar` with `.unified` style is what
        // buys the macOS 26 corner radius (measured: 17.5pt with no
        // toolbar vs. Finder's own radius with `.unified`). Nothing of it
        // is visible; it only reserves the band the traffic lights sit in.
        let toolbar = NSToolbar(identifier: "GlanceSettingsToolbar")
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        window.isMovableByWindowBackground = true
        window.hasShadow = true

        // Deliberately NOT `isOpaque = false` / `backgroundColor = .clear` —
        // that pairing stops AppKit from masking to the window's own native
        // rounded frame. Left at defaults, the system mask applies and the
        // corner is the real thing. Translucency still works since the
        // `NSVisualEffectView` behind the content blends on its own.

        let target = SettingsMetrics.windowSize
        var frame = window.frame
        frame.origin.y += frame.height - target.height // keep the top edge fixed
        frame.size = NSSize(width: target.width, height: target.height)
        window.setFrame(frame, display: true)

        // Belt-and-suspenders non-resizability alongside the absent
        // `.resizable` style flag — pinning min == max forecloses other
        // paths to a size change (e.g. window-manager tiling/snap).
        window.minSize = target
        window.maxSize = target

        // `ignoringOtherApps` covers the automatic post-onboarding path
        // (window created after an `.accessory` stretch, no click in the
        // activation chain) — otherwise the window opens in the inactive
        // look until the user Cmd-Tabs.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
