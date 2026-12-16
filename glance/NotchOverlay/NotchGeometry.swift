//
//  NotchGeometry.swift
//  glance
//
//  Pure geometry — no AppKit window knowledge.
//

import AppKit
import CoreGraphics

struct NotchGeometry {
    /// Physical notch's own dimensions, or `pillClosedSize`.
    let closedSize: CGSize
    /// True if this screen has a real physical notch (vs. the pill fallback).
    let isPhysicalNotch: Bool

    var style: NotchPanelStyle { isPhysicalNotch ? .notch : .pill }

    /// Fixed footprint of expanded scan-mode content in notch style. Sized for the
    /// square (432x432) scan animation plus breathing room. Pill has its own `pillOpenSize`.
    static let notchOpenSize = CGSize(width: 220, height: 200)

    /// Corner radii for the notch silhouette. The top radius doubles as the
    /// width of the outward flare on each side (see NotchShape).
    static let closedTopRadius: CGFloat = 8
    static let closedBottomRadius: CGFloat = 12
    static let openTopRadius: CGFloat = 16
    static let openBottomRadius: CGFloat = 60

    /// A shape drawn in a rect of width `w` has a visible body of `w - 2 * topRadius`;
    /// zero in pill style, which has no flare.
    static func flareAllowance(topRadius: CGFloat, style: NotchPanelStyle) -> CGFloat {
        style == .notch ? topRadius * 2 : 0
    }

    // MARK: - Pill style (non-notched displays) — EDIT HERE
    //
    // The dynamic-island fallback. Collapsed it's a capsule; expanded it's a
    // floating rounded rectangle sized by `pillOpenSize` in scan mode, or
    // whatever step onboarding is on.

    /// Deliberately narrower than every expanded footprint so growth reads as visible.
    static let pillClosedSize = CGSize(width: 80, height: 24)

    /// Independent of `notchOpenSize`; larger by default since the pill has no camera housing.
    static let pillOpenSize = CGSize(width: 160, height: 160)

    /// Never zero — the whole point of the pill is that it's detached from the edge.
    static let pillTopGap: CGFloat = 3

    /// Uniform on all four corners (unlike the notch); matches `openBottomRadius`.
    static let pillOpenCornerRadius: CGFloat = 48

    /// Blur applied to the whole panel while off-screen, resolving to zero as it slides into place.
    static let pillEnterBlur: CGFloat = 0

    /// Comfortably more than `pillEnterBlur` — a Gaussian blur spreads past its nominal
    /// radius, and without this margin the parked pill smears a faint band at the screen top.
    static let pillOffscreenSlack: CGFloat = 20

    /// Pill's equivalent of `notchContentPadding*` below, independent so it can be tuned separately.
    static let pillContentPaddingTop: CGFloat = 28
    static let pillContentPaddingLeading: CGFloat = 28
    static let pillContentPaddingTrailing: CGFloat = 28
    static let pillContentPaddingBottom: CGFloat = 28

    // MARK: - Panel open/close springs — EDIT HERE
    //
    // Shared by both styles. Opening overshoots slightly; closing is critically damped.
    static let openSpringResponse: Double = 0.45
    static let openSpringDamping: Double = 0.75
    /// Scan content's own scale-and-fade-in on open (Minimal's lock + video, Original's
    /// video). Higher than `openSpringDamping` so the content settles without overshoot
    /// while the panel around it keeps its bounce. 1.0 removes the content's bounce entirely.
    static let scanContentOpenSpringDamping: Double = 0.9
    /// Original style only: how far above its resting spot the video starts, in points.
    /// It drifts down into place as the panel opens (and back up as it closes). 0 disables it.
    static let originalContentEntryRise: CGFloat = 16

    // MARK: - Original video depth tilt — EDIT HERE
    //
    // Original style only: while collapsed the video is tilted back around its top edge
    // (bottom far away), and it swings forward flat as the panel expands — reversed on
    // dismiss. Rides the same damped content spring. See `ScanAnimationHostView.applyDepth`.

    /// Tilt at the start of the swing. 0 disables the whole effect's rotation.
    static let scanDepthMaxTiltDegrees: CGFloat = 60
    /// Lower is a stronger, closer-up perspective; higher flattens it.
    static let scanDepthPerspectiveDistance: CGFloat = 300
    /// How much the bottom edge fades into the panel's black at full tilt (0 = none, 1 = fully black). The top stays clear.
    static let scanDepthBottomFade: CGFloat = 0.75
    /// Blur radius, in points, at full tilt.
    static let scanDepthMaxBlur: CGFloat = 3
    /// Tilt progress (0 flat … 1 full) at which the blur reaches zero and is removed.
    /// Kept well above 0 so removing it lands mid-swing, not after the video settles.
    static let scanDepthBlurCutoff: CGFloat = 0.35
    /// On open, how long the video holds fully tilted after the panel starts expanding
    /// before swinging forward, so the tilt is visible rather than lost in the fade-in.
    static let scanDepthEnterDelay: Double = 0.1
    /// Pill's own hold, longer than the notch's: the pill's slide-in and fade-in
    /// otherwise use up the tilt before it reads.
    static let pillScanDepthEnterDelay: Double = 0.13
    /// Spring for the swing forward on open. Dismiss uses the close spring.
    static let scanDepthOpenSpringResponse: Double = 0.42
    static let scanDepthOpenSpringDamping: Double = 0.9
    /// On dismiss, how far ahead of the panel's collapse the video starts tilting back.
    /// Keep the total exit (this + collapse/slide) under the controller's 700ms
    /// `collapseAnimationDuration`, after which the window is hidden.
    static let scanDepthExitLead: Double = 0.06
    static let closeSpringResponse: Double = 0.45
    static let closeSpringDamping: Double = 1.0

    // MARK: - Pill enter/exit choreography — EDIT HERE
    //
    // Style `.pill` only. Slide and expansion run on independent timelines:
    // enter slides first then grows; exit shrinks first then slides away.

    /// Ease-out rather than a spring — a straight-line move, not a bouncy resize.
    static let pillSlideDuration: Double = 0.25
    /// Expansion starts this long after the slide begins.
    static let pillEnterExpansionDelay: Double = 0.16
    /// Slide starts this long after the shrink begins.
    static let pillExitSlideDelay: Double = 0.18

    // MARK: - Minimal unlock style — EDIT HERE
    //
    // `UnlockAnimationStyle.minimal`: the silhouette widens only, revealing a lock
    // icon on one side and the unlock video on the other. See MinimalUnlockView.

    /// Total notch body width is `geometry.closedSize.width + 2 * this`. Window is
    /// ~434pt wide (see `windowSize(for:)`), so much past 100 will start to clip.
    static let minimalNotchFlankWidth: CGFloat = 42

    /// Taller than `pillClosedSize.height` for legibility; radius stays `height / 2`
    /// so it remains a true capsule while stretching.
    static let minimalPillOpenWidth: CGFloat = 150
    static let minimalPillOpenHeight: CGFloat = 40

    /// Extra height added only in notch style — the physical notch's height can't
    /// change, so this appears as real, visible black below it.
    static let minimalNotchHeightBump: CGFloat = 12

    /// More rounded than the resting silhouette's radii (8/12), same ratio the
    /// full-expand style uses (16/60).
    static let minimalNotchTopRadius: CGFloat = 12
    static let minimalNotchBottomRadius: CGFloat = 22

    /// In notch style the flare already occupies `topRadius` of this margin.
    static let minimalContentEdgeInset: CGFloat = 4

    /// Point size of the lock glyph, pill style (and the shared fallback).
    static let minimalLockIconSize: CGFloat = 14
    /// The video is square and aspect-fit, so its rendered size is really
    /// `min(this, panelHeight - 2 * minimalMediaVerticalInset)`.
    static let minimalMediaWidth: CGFloat = 34
    /// Without this the square aspect-fits to the full panel height and touches both edges.
    static let minimalMediaVerticalInset: CGFloat = 8

    /// Notch-style counterparts of the three above, bumped up to match `minimalNotchHeightBump`.
    static let minimalNotchLockIconSize: CGFloat = 16
    static let minimalNotchMediaWidth: CGFloat = 40
    static let minimalNotchMediaVerticalInset: CGFloat = 11

    /// So the lock glyph can be nudged to land with the video's own resolve beat.
    static let minimalLockUnlockDelay: Double = 0
    static let minimalLockAnimationDuration: Double = 0.4


    // MARK: - Scan "breathing" pulse — EDIT HERE
    //
    // While `.scanning`, content ping-pongs between full size/opacity and
    // `scanPulseScale`/`scanPulseOpacity` so the panel reads as searching, not frozen.
    // See `NotchOverlayView.startScanPulse()`.

    /// Scale at the dimmed end of the ping-pong. 1.0 disables the size part.
    static let scanPulseScale: CGFloat = 0.97
    /// Opacity at the dimmed end. 1.0 disables the fade part.
    static let scanPulseOpacity: Double = 0.65
    /// One half-cycle — full → dimmed, or dimmed → full.
    static let scanPulseHalfCycleDuration: Double = 0.4
    /// Pause at each end before reversing. 0 makes it a continuous breathe.
    static let scanPulseHoldDuration: Double = 0.05
    /// Deliberately quicker than a half-cycle so content is back at full while the
    /// success/failure animation is still early in its playback.
    static let scanPulseSettleDuration: Double = 0.2

    /// Wait before the first pulse cycle so breathing starts only once the panel has
    /// finished expanding. Hand-tuned approximation — springs have no hard end time.
    static let scanPulseStartDelay: Double = 0.6

    /// Notch-style padding around scan-mode content. Pill has its own independent set below.
    static let notchContentPaddingTop: CGFloat = 26
    static let notchContentPaddingLeading: CGFloat = 40
    static let notchContentPaddingTrailing: CGFloat = 40
    static let notchContentPaddingBottom: CGFloat = 30

    /// Cosmetic size bump applied on hover in NotchOverlayView. Included here so the
    /// fixed window has margin for it instead of clipping.
    static let hoverBump: CGFloat = 6

    // MARK: - Window size, per style — EDIT HERE
    //
    // Created once and never resized afterward (see NotchWindow.swift). Each style is
    // floored to its own scan-mode footprint and gets its own shadow margin, tuned independently.

    /// Extra margin so SwiftUI's `.shadow()` isn't clipped (the window itself has
    /// `hasShadow = false` — the shadow is drawn in-content).
    static let notchShadowPadding: CGFloat = 24
    static let pillShadowPadding: CGFloat = 24

    static func windowSize(for style: NotchPanelStyle) -> CGSize {
        switch style {
        case .notch:
            let contentWidth = max(notchOpenSize.width, OnboardingMetrics.maxPanelWidth)
            let contentHeight = max(notchOpenSize.height, OnboardingMetrics.maxPanelHeight(for: .notch))
            return CGSize(
                width: contentWidth + notchShadowPadding * 2 + hoverBump,
                height: contentHeight + notchShadowPadding + hoverBump
            )
        case .pill:
            let contentWidth = max(pillOpenSize.width, OnboardingMetrics.maxPanelWidth)
            let contentHeight = max(pillOpenSize.height, OnboardingMetrics.maxPanelHeight(for: .pill))
            return CGSize(
                width: contentWidth + pillShadowPadding * 2 + hoverBump,
                // `pillTopGap` since the detached pill's panel is pushed down by that much.
                height: contentHeight + pillShadowPadding + hoverBump + pillTopGap
            )
        }
    }

    static func forMainScreen() -> NotchGeometry {
        guard let screen = NSScreen.main else {
            return NotchGeometry(closedSize: pillClosedSize, isPhysicalNotch: false)
        }
        return forScreen(screen)
    }

    static func forScreen(_ screen: NSScreen) -> NotchGeometry {
        guard screen.safeAreaInsets.top > 0 else {
            return NotchGeometry(closedSize: pillClosedSize, isPhysicalNotch: false)
        }

        // Width derived from the menu-bar areas flanking the notch — nil/empty on
        // displays without one, hence the safeAreaInsets check above.
        let leftPadding = screen.auxiliaryTopLeftArea?.width ?? 0
        let rightPadding = screen.auxiliaryTopRightArea?.width ?? 0
        // These are all AppKit point values. Do not impose a model-derived minimum:
        // the camera housing on a 13-inch MacBook Air is legitimately narrower than
        // the 200-point housing on several MacBook Pro models.
        let width = screen.frame.width - leftPadding - rightPadding
        let height = screen.safeAreaInsets.top

        return NotchGeometry(closedSize: CGSize(width: width, height: height), isPhysicalNotch: true)
    }

    /// Onboarding's camera step moves the panel next to the built-in camera while enrolling. Held in memory only and
    /// cleared when onboarding tears down, so it never becomes the user's "Display on" choice.
    @MainActor
    static var onboardingScreenOverrideID: String?

    /// Picks the screen the overlay should show on. Onboarding's temporary override wins while set. If a display is
    /// pinned (`GlanceSettings.preferredDisplayID`), it's used only if still connected — no fallback. Otherwise: the
    /// physical notch if any display has one, else the primary screen.
    @MainActor
    static func preferredScreen() -> NSScreen? {
        if let overrideID = onboardingScreenOverrideID, let screen = NSScreen.screen(withStoredID: overrideID) {
            return screen
        }
        if let targetID = GlanceSettings.shared.preferredDisplayID {
            let screen = NSScreen.screen(withStoredID: targetID)
            // A pin saved before display UUIDs were used: rewrite it now that it's matched, so it survives the next
            // reboot/reconnect (when the old display number may be reassigned).
            if let screen, let uuid = screen.stableDisplayID, uuid != targetID {
                GlanceSettings.shared.preferredDisplayID = uuid
            }
            return screen
        }
        return NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }
}

extension NSScreen {
    /// The display's current `CGDirectDisplayID`. Not persistable on its own: macOS can hand out a different number after
    /// a reboot, a reconnect, or opening/closing the lid.
    private var displayNumber: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// The display's permanent UUID (derived from vendor/model/serial), so a saved display choice survives reboots and
    /// reconnects. This is what gets persisted.
    var stableDisplayID: String? {
        guard let number = displayNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Whether a saved display ID refers to this screen — either its UUID, or (for pins saved by older versions) its
    /// display number.
    func matches(storedDisplayID id: String) -> Bool {
        if id == stableDisplayID { return true }
        return displayNumber.map { String($0) } == id
    }

    static func screen(withStoredID id: String) -> NSScreen? {
        screens.first { $0.matches(storedDisplayID: id) }
    }

    /// True for the Mac's own display (vs. an external monitor) — used to pin the Face
    /// Unlock panel there while the built-in camera is selected.
    var isBuiltIn: Bool {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return false
        }
        return CGDisplayIsBuiltin(number) != 0
    }
}
