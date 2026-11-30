//
//  SettingsMetrics.swift
//  glance
//
//  Design tokens for the Settings window — one file to tune sizing/color
//  in rather than scattered literals.
//

import SwiftUI

enum SettingsMetrics {
    static let windowSize = CGSize(width: 470, height: 620)
    /// No `outerCornerRadius` token — the window's outer corner is AppKit's
    /// own native mask (see WindowConfiguringView), not a hardcoded clip.
    ///
    /// Strip across the top of the window: AppKit draws the real traffic
    /// lights in it on the leading side, the session lock button sits on
    /// the trailing side.
    ///
    static let headerHeight: CGFloat = 52
    static let headerButtonHeight: CGFloat = 30
    static let headerButtonFont = Font.system(size: 13, weight: .medium)

    // Rows scrolling under the header (and, below, the tab bar) dissolve
    // and soften, the same way a page does mid-swipe — see ScrollEdgeEffect.

    /// Band at the very top where page content is fully faded out.
    static let headerFadeClearHeight: CGFloat = 0
    /// Where the fade ends and content is fully opaque again. Kept at
    /// `headerHeight`, just above where the first row rests (`headerHeight + 4`),
    /// so an unscrolled page is never faded.
    static let headerFadeHeight: CGFloat = headerHeight
    /// Blur on a row whose center has reached the window's top edge.
    static let headerScrollBlurRadius: CGFloat = 10

    /// Tint over `VisualEffectView`'s `.sidebar` material, which spans the
    /// whole window. Clear in both appearances — the material alone is the
    /// look — but kept as the one place to tune it.
    static let windowTintColor = adaptiveColor(
        dark: NSColor(red: 0x37 / 255, green: 0x37 / 255, blue: 0x37 / 255, alpha: 0),
        light: NSColor(red: 0xFF / 255, green: 0xFF / 255, blue: 0xFF / 255, alpha: 0)
    )

    /// Window background transparency: how much of the `.sidebar`
    /// material's own frosted tint to keep, while its blur stays untouched.
    /// 1 is the system's stock look; lower lets more of the desktop's
    /// colour through. Light mode reacts more strongly, so it gets its own,
    /// higher value. Only applies while the window is active — inactive,
    /// macOS swaps in an opaque fill and that look is left alone.
    static let windowMaterialTintOpacityDark: Float = 0.9
    static let windowMaterialTintOpacityLight: Float = 0.99

    // MARK: - Tab bar
    //
    // Floating pill pinned to the bottom edge, above the scrolling page. The
    // window's own `.sidebar` material (same saturation and tint opacity, so
    // it matches the window), plus `tabBarTint` to lift it a touch.

    static let tabBarHeight: CGFloat = 54
    static let tabBarBottomInset: CGFloat = 14
    /// Gap between the bar's edge and the first/last item's own padding.
    static let tabBarHorizontalPadding: CGFloat = 6
    static let tabBarTint = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.15),
        light: NSColor(white: 1, alpha: 0.5)
    )
    static let tabBarBorder = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.16),
        light: NSColor(white: 0, alpha: 0.08)
    )
    static let tabItemHeight: CGFloat = 42
    static let tabItemHorizontalPadding: CGFloat = 11
    static let selectedTabItemHorizontalPadding: CGFloat = 14
    static let tabGlyphSize: CGFloat = 15
    static let tabTitleFont = Font.system(size: 13, weight: .medium)
    static let selectedPillColor = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.1),
        light: NSColor(white: 1, alpha: 0.7)
    )
    /// Same treatment as `tabBarBorder`, one step subtler — the inner pill
    /// reads as sitting on the outer one rather than a separate outline.
    static let selectedPillBorder = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.12),
        light: NSColor(white: 0, alpha: 0.06)
    )
    // MARK: - Page swipe transition (see SettingsPager)

    /// How far the incoming page starts tucked beneath the outgoing page's
    /// edge; it shrinks to nothing as the swipe completes.
    static let pageSwipeOverlap: CGFloat = 64
    /// Feathered width on the incoming page's facing edge at the start of a swipe.
    static let pageSwipeIncomingFade: CGFloat = 160
    /// Blur on the incoming page at the start of a swipe; clears as it lands.
    static let pageSwipeIncomingBlur: CGFloat = 8
    /// Settling after the fingers lift — carries the swipe's velocity.
    static let pageSettleSpring = PagerSpring(response: 0.42, dampingRatio: 0.9)
    /// Tab bar clicks, which start from rest and cover any distance.
    static let pageTapSpring = PagerSpring(response: 0.4, dampingRatio: 0.86)
    /// Overscroll past the first/last tab, per unit of `edgeOverscroll` (the
    /// rubber-banded page offset as a fraction of the window width, which
    /// tops out around 0.35): the pill stretches out toward the missing tab,
    /// and the whole bar leans and stretches the same way.
    /// Keep below `tabBarOverscrollStretch`: the outer capsule must always
    /// grow more than the pill, or the pill eats through the bar's edge
    /// padding and pokes out of it.
    static let tabBarOverscrollPillStretch: CGFloat = 22
    static let tabBarOverscrollShift: CGFloat = 26
    /// Points the outer capsule grows toward the missing tab, per unit.
    static let tabBarOverscrollStretch: CGFloat = 30
    /// A touch of vertical squash as it stretches, so it reads as elastic.
    static let tabBarOverscrollSquash: CGFloat = 0.06

    // MARK: - Popup (see SettingsPopup)

    /// Scale-up / scale-down of the centred card and its backdrop.
    static let popupAnimation = Animation.spring(response: 0.36, dampingFraction: 0.84)
    /// The card grows from this scale as it appears.
    static let popupInitialScale: CGFloat = 0.88
    /// Opacity the whole window content (pages, header, tab bar) fades to
    /// behind the card — 0 leaves just the window's glass.
    static let popupBackdropOpacity: Double = 0
    /// Blur the window content picks up as it fades out (and loses as it returns).
    static let popupBackdropBlur: CGFloat = 12
    /// Blur the card sharpens from as it scales in (and blurs into as it leaves).
    static let popupEntranceBlur: CGFloat = 10
    /// Content width inside the card (before `popupPadding`).
    static let popupWidth: CGFloat = 270
    static let popupPadding: CGFloat = 22
    /// The card uses SettingsRow's fill and border; only the radius is its own.
    static let popupCornerRadius: CGFloat = 28

    // MARK: - Light sweep (see SettingsLightSweep)

    /// Overall strength of the rising light ribbons behind Places' "Turn on"
    /// intro. Light mode needs more to read against the pale material.
    /// Per-ribbon sizes, speeds and reach live in SettingsLightSweep.
    static let lightSweepOpacityDark: Double = 0.55
    static let lightSweepOpacityLight: Double = 0.8
    /// Multiplies every ribbon's rise time and rest; 1 is the original pace,
    /// higher is slower.
    static let lightSweepSlowdown: Double = 1.35

    // MARK: - Easter egg (see SettingsEasterEgg)

    /// Finger travel past General or the last tab, as a fraction of the window width, that
    /// releases the easter egg — well beyond a normal rubber-band tug.
    static let easterEggPullDistance: CGFloat = 1.2
    /// How wound-up (0…1, by the on-screen rubber band) before the glance
    /// mark starts to peek in, so an ordinary overscroll never shows it.
    /// 0.45 is roughly the first third of the finger's pull.
    static let easterEggPeekStart: CGFloat = 0.45
    /// Haptic ticks played while winding up to the release.
    static let easterEggHapticTicks = 16
    /// Icons spat out per release.
    static let easterEggIconCount = 28

    /// How far a tab's label slides toward its icon as it collapses away
    /// (or unfurls back out), in points.
    static let tabLabelRevealOffset: CGFloat = 10
    /// Max blur radius at the fully-collapsed end of the label reveal.
    static let tabLabelRevealBlur: CGFloat = 4

    /// Extra scroll room below a page's last row so it can clear the tab bar.
    static let pageBottomInset: CGFloat = tabBarHeight + tabBarBottomInset + 36

    // The bottom edge's twin of the header fade (see ScrollEdgeEffect).

    /// Band at the very bottom where page content is fully faded out.
    static let footerFadeClearHeight: CGFloat = 0
    /// Distance up from the bottom edge where content is fully opaque again:
    /// a little above the tab bar's top edge, and below `pageBottomInset`, so
    /// the last row of a fully scrolled page is never faded.
    static let footerFadeHeight: CGFloat = tabBarHeight + tabBarBottomInset + 32
    /// Blur on a row whose center has reached the window's bottom edge.
    static let footerScrollBlurRadius: CGFloat = headerScrollBlurRadius

    /// Light-mode values match the exact resolved alpha AppKit's own
    /// `NSColor.labelColor`/`.secondaryLabelColor` use (`black @ 0.85`/`0.50`),
    /// so text reads with the same contrast as every other native app.
    static let textPrimary = adaptiveColor(
        dark: NSColor(red: 0xEE / 255, green: 0xEE / 255, blue: 0xEE / 255, alpha: 1),
        light: NSColor(white: 0, alpha: 0.85)
    )
    static let textSecondary = adaptiveColor(
        dark: NSColor(red: 0xBF / 255, green: 0xBF / 255, blue: 0xBF / 255, alpha: 1),
        light: NSColor(white: 0, alpha: 0.50)
    )
    static let textTertiary = adaptiveColor(
        dark: NSColor(red: 0x99 / 255, green: 0x99 / 255, blue: 0x99 / 255, alpha: 1),
        light: NSColor(white: 0, alpha: 0.4)
    )

    static let rowHeight: CGFloat = 44
    static let rowRadius: CGFloat = 16
    /// Light mode goes slightly darker than the page instead of lighter,
    /// since a white tint is invisible over the light material.
    static let rowColor = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.08),
        light: NSColor(white: 1, alpha: 0.75)
    )
    static let rowBorder = adaptiveColor(
        dark: NSColor(white: 0.8, alpha: 0.12),
        light: NSColor(white: 0, alpha: 0.15)
    )
    static let rowBorderWidth: CGFloat = 1
    static let rowFont = Font.system(size: 13, weight: .regular)
    static let rowSpacing: CGFloat = 12
    static let rowHorizontalInset: CGFloat = 14
    /// Shared cap on a row's subtitle width — keeps a longer explanatory
    /// line from stretching toward the trailing control/tiles, and keeps
    /// every subtitle (plain rows and `SettingsLabeledOptionRow` alike)
    /// wrapping at the same width.
    static let rowSubtitleMaxWidth: CGFloat = 260
    /// Two-line slider rows size to their content instead of `rowHeight`;
    /// this keeps their total height visually in step with single-line rows
    /// in the same group.
    static let sliderRowVerticalPadding: CGFloat = 12

    /// Neutral (non-accent, non-destructive) button fill — the resting state
    /// of `HoldToConfirmButton`, which only turns red as it fills.
    static let neutralButtonFill = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.14),
        light: NSColor(white: 0, alpha: 0.10)
    )
    static let destructiveFill = Color(red: 0xE0 / 255, green: 0x3B / 255, blue: 0x2F / 255)

    /// Centered empty/locked-state block (icon, caption, action button).
    static let emptyStateIconSize: CGFloat = 34
    static let emptyStateSpacing: CGFloat = 12
    static let emptyStateMinHeight: CGFloat = 340
    /// Crossfade between the locked and unlocked states of the Password page.
    static let stateTransitionAnimation = Animation.easeInOut(duration: 0.28)
    /// A list row being added or removed: it un-blurs and opens up, or
    /// blurs, fades and closes up (see CollapseTransition). No bounce — an
    /// overshoot would briefly push the gap past its size.
    static let rowTransitionAnimation = Animation.smooth(duration: 0.4)
    /// How blurred the row is while hidden.
    static let rowTransitionBlur: CGFloat = 8
    /// After the add-location popup starts closing, how long before the new
    /// row opens up — so it plays once the page is visible again.
    static let rowAddAfterPopupDelay: Duration = .milliseconds(220)

    /// Taller card used by multi-option pickers (e.g. Unlock Animation).
    static let optionCardVerticalPadding: CGFloat = 14
    static let optionPreviewHeight: CGFloat = 58
    /// Fixed-size tiles for pickers that share their row with a leading
    /// title (`SettingsLabeledOptionRow`) instead of spanning the card.
    static let triggerOptionPreviewSize = CGSize(width: 70, height: 44)
    static let unlockAnimationOptionPreviewSize = CGSize(width: 112, height: 76)
    static let optionPreviewCornerRadius: CGFloat = 13
    static let optionPreviewFill = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.05),
        light: NSColor(white: 0, alpha: 0.05)
    )
    /// Fill for trailing menu/picker pills inside settings rows — stronger
    /// than `optionPreviewFill` so it still reads against `rowColor`.
    static let pickerPillFill = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.05),
        light: NSColor(white: 0, alpha: 0.10)
    )
    /// Accent wash over `optionPreviewFill` when the tile is selected.
    static let optionPreviewSelectedTintOpacity: CGFloat = 0.12
    static let optionLabelFont = Font.system(size: 12, weight: .medium)
    /// Blue selection ring sits this far outside the preview tile's edge.
    static let optionSelectionOutset: CGFloat = 2.5
    static let optionSelectionStrokeWidth: CGFloat = 3.5
    static let optionItemSpacing: CGFloat = 15
    /// Zero-offset soft edge so the preview tiles lift evenly on all sides.
    static let optionPreviewShadowColor = Color.black.opacity(0.15)
    static let optionPreviewShadowRadius: CGFloat = 4
    /// Dark-mode-only ring drawn just outside the rowBorder stroke.
    /// Clear in light mode so the overlay can stay unconditional.
    static let optionPreviewOuterStroke = adaptiveColor(
        dark: NSColor(white: 0.1, alpha: 0.35),
        light: NSColor(white: 0, alpha: 0)
    )
    static let optionPreviewOuterStrokeWidth: CGFloat = 1
    static let optionPreviewBorderWidth: CGFloat = 1
    static let sectionTitleFont = Font.system(size: 13, weight: .medium)
    static let sectionTitleHorizontalInset: CGFloat = 10
    static let sectionTitleVerticalPadding: CGFloat = 8

    /// Page content's inset from the window's side edges; the header's
    /// trailing button lines up with it.
    static let contentHorizontalPadding: CGFloat = 16

    // MARK: - Capture-quality tick strip (Your Face)
    //
    // One tick per stored sample, colored by `FaceSample.QualityTier`.
    // Fixed literals rather than `adaptiveColor` — semantic red/amber/green
    // that reads correctly against both dark and light content panels.

    static let qualityPoorColor = Color(red: 0xFF / 255, green: 0x54 / 255, blue: 0x54 / 255)
    static let qualityFairColor = Color(red: 0xFF / 255, green: 0xBE / 255, blue: 0x54 / 255)
    static let qualityGoodColor = Color(red: 0x85 / 255, green: 0xFF / 255, blue: 0x77 / 255)
    /// Samples with no recorded score — enrollments predating per-sample
    /// quality. Deliberately neutral: unrated is not the same as poor.
    static let qualityUnratedColor = adaptiveColor(
        dark: NSColor(white: 1, alpha: 0.22),
        light: NSColor(white: 0, alpha: 0.20)
    )

    /// A setting that works but has a catch (e.g. an iPhone camera that can't be used on the lock screen). Same amber
    /// as `qualityFairColor`, named for what it means here.
    static let cautionColor = qualityFairColor

    static let qualityTickWidth: CGFloat = 3.5
    static let qualityTickSpacing: CGFloat = 5.5
    static let qualityTickHeight: CGFloat = 26
    /// Caps the strip so an identity with an unusual number of samples
    /// compresses its ticks rather than running off the card.
    static let qualityStripMaxWidth: CGFloat = 250

    static let buttonBackgroundColor = Color(red: 0x3F / 255, green: 0x3F / 255, blue: 0x3F / 255)

    /// Resolves live against the current system appearance rather than a
    /// value fixed at evaluation time.
    private static func adaptiveColor(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}
