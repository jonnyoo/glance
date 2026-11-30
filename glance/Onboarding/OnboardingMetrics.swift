//
//  OnboardingMetrics.swift
//  glance
//
//  Onboarding's layout numbers, centralized so panel-fit tuning happens in
//  one place instead of being scattered across the step views.
//

import SwiftUI

enum OnboardingMetrics {
    /// Shared spring for both the notch panel's resize and the step content's
    /// scroll+blur transition, so the two always move together.
    static let stepAnimation = Animation.spring(response: 0.42, dampingFraction: 0.8)
    /// Wait for `stepAnimation` to settle before focusing a text field — focusing during
    /// the spring is a no-op since the field isn't in a key window yet.
    static let fieldAutofocusDelay: Double = 0.48

    // MARK: - Panel size — EDIT HERE
    //
    // `panelWidth` is shared by every step except `.enroll`; widths are not split per
    // style, but height is fully independent per step and per style.

    /// Width used by every step except `.enroll`.
    static let panelWidth: CGFloat = 380

    /// The camera/enrollment step's width — deliberately independent of `panelWidth`.
    static let enrollPanelWidth: CGFloat = 320

    static let notchIntroHeight: CGFloat = 175
    static let pillIntroHeight: CGFloat = 175
    static let notchPermissionsHeight: CGFloat = 245
    static let pillPermissionsHeight: CGFloat = 245
    static let notchSecurityNoticeHeight: CGFloat = 260
    static let pillSecurityNoticeHeight: CGFloat = 260
    static let notchPreSetupHeight: CGFloat = 220
    static let pillPreSetupHeight: CGFloat = 220
    static let notchSelectCameraHeight: CGFloat = 228
    static let pillSelectCameraHeight: CGFloat = 228
    static let notchEnrollHeight: CGFloat = 364
    static let pillEnrollHeight: CGFloat = 370
    static let notchNameHeight: CGFloat = 230
    static let pillNameHeight: CGFloat = 230
    static let notchPasswordHeight: CGFloat = 260
    static let pillPasswordHeight: CGFloat = 260
    static let notchLivenessHeight: CGFloat = 290
    static let pillLivenessHeight: CGFloat = 290
    static let notchAnimationStyleHeight: CGFloat = 270
    static let pillAnimationStyleHeight: CGFloat = 270
    static let notchTriggersHeight: CGFloat = 260
    static let pillTriggersHeight: CGFloat = 260
    static let notchCompleteHeight: CGFloat = 95
    static let pillCompleteHeight: CGFloat = 95

    static func panelHeight(for step: OnboardingStep, style: NotchPanelStyle) -> CGFloat {
        switch (step, style) {
        case (.intro, .notch): return notchIntroHeight
        case (.intro, .pill): return pillIntroHeight
        case (.permissions, .notch): return notchPermissionsHeight
        case (.permissions, .pill): return pillPermissionsHeight
        case (.securityNotice, .notch): return notchSecurityNoticeHeight
        case (.securityNotice, .pill): return pillSecurityNoticeHeight
        case (.preSetup, .notch): return notchPreSetupHeight
        case (.preSetup, .pill): return pillPreSetupHeight
        case (.selectCamera, .notch): return notchSelectCameraHeight
        case (.selectCamera, .pill): return pillSelectCameraHeight
        case (.enroll, .notch): return notchEnrollHeight
        case (.enroll, .pill): return pillEnrollHeight
        case (.name, .notch): return notchNameHeight
        case (.name, .pill): return pillNameHeight
        case (.password, .notch): return notchPasswordHeight
        case (.password, .pill): return pillPasswordHeight
        case (.liveness, .notch): return notchLivenessHeight
        case (.liveness, .pill): return pillLivenessHeight
        case (.animationStyle, .notch): return notchAnimationStyleHeight
        case (.animationStyle, .pill): return pillAnimationStyleHeight
        case (.triggers, .notch): return notchTriggersHeight
        case (.triggers, .pill): return pillTriggersHeight
        case (.complete, .notch): return notchCompleteHeight
        case (.complete, .pill): return pillCompleteHeight
        }
    }

    static func panelSize(for step: OnboardingStep, style: NotchPanelStyle) -> CGSize {
        let width = step == .enroll ? enrollPanelWidth : panelWidth
        return CGSize(width: width, height: panelHeight(for: step, style: style))
    }

    static func panelBottomRadius(for step: OnboardingStep) -> CGFloat {
        switch step {
        case .enroll: return 51.5
        default: return 55
        }
    }

    /// The envelope the fixed notch window itself must be sized to fit — see
    /// `NotchGeometry.windowSize(for:)`.
    static let maxPanelWidth: CGFloat = max(panelWidth, enrollPanelWidth)

    static func maxPanelHeight(for style: NotchPanelStyle) -> CGFloat {
        switch style {
        case .notch:
            return [
                notchIntroHeight, notchPermissionsHeight, notchSecurityNoticeHeight, notchPreSetupHeight,
                notchSelectCameraHeight, notchEnrollHeight, notchNameHeight, notchPasswordHeight, notchLivenessHeight,
                notchAnimationStyleHeight, notchTriggersHeight,
                notchCompleteHeight,
            ].max() ?? notchEnrollHeight
        case .pill:
            return [
                pillIntroHeight, pillPermissionsHeight, pillSecurityNoticeHeight, pillPreSetupHeight,
                pillSelectCameraHeight, pillEnrollHeight, pillNameHeight, pillPasswordHeight, pillLivenessHeight,
                pillAnimationStyleHeight, pillTriggersHeight,
                pillCompleteHeight,
            ].max() ?? pillEnrollHeight
        }
    }

    // MARK: - Content insets, per style — EDIT HERE
    //
    // Independent top/left/right/bottom insets for onboarding step content — does NOT
    // apply to scan/unlock content (see `NotchGeometry.notchContentPadding*` for that).

    /// Deliberately generous in notch style: the physical notch's camera
    /// housing overlaps the very top of the panel, so title/text content
    /// needs real clearance below it or it reads as clipped.
    static let titleTopInset: CGFloat = 50
    /// Pill style has no housing to clear — the panel floats free of the
    /// screen edge — so the same inset just leaves content sitting low.
    static let pillTitleTopInset: CGFloat = 32

    static let notchContentLeadingInset: CGFloat = 28
    static let notchContentTrailingInset: CGFloat = 28
    static let notchContentBottomInset: CGFloat = 40

    static let pillContentLeadingInset: CGFloat = 30
    static let pillContentTrailingInset: CGFloat = 30
    static let pillContentBottomInset: CGFloat = 36

    static func titleTopInset(for style: NotchPanelStyle) -> CGFloat {
        style == .pill ? pillTitleTopInset : titleTopInset
    }

    static func contentLeadingInset(for style: NotchPanelStyle) -> CGFloat {
        style == .pill ? pillContentLeadingInset : notchContentLeadingInset
    }

    static func contentTrailingInset(for style: NotchPanelStyle) -> CGFloat {
        style == .pill ? pillContentTrailingInset : notchContentTrailingInset
    }

    static func contentBottomInset(for style: NotchPanelStyle) -> CGFloat {
        style == .pill ? pillContentBottomInset : notchContentBottomInset
    }

    // MARK: - Shared control geometry

    static let controlHorizontalPadding: CGFloat = 24

    static let pillButtonHeight: CGFloat = 38
    static let pillButtonRadius: CGFloat = 17
    static let primaryButtonWidth: CGFloat = 160

    static let permissionRowHeight: CGFloat = 44
    static let grantButtonSize = CGSize(width: 60, height: 26)
    static let statusDotSize: CGFloat = 16

    // MARK: - Camera / tick ring
    //
    // The preview is kept smaller than the ring so the tick marks stay
    // visible around its edge instead of being covered by the video.

    static let cameraCircleDiameter: CGFloat = 185
    static let tickRingOuterDiameter: CGFloat = 200

    /// 10 ticks per 45deg sector x 8 sectors = 80 ticks tiling the ring.
    static let tickCount = 80
    static let ticksPerSector = 10
    /// Width of the live turn indicator, in ticks: it starts at the small span for a slight
    /// turn and widens toward the large one as the turn grows (~80deg-160deg of the ring).
    static let turnIndicatorTickSpanMin = 18
    static let turnIndicatorTickSpanMax = 36
    /// Longest an indicator tick gets, at `HeadTurn.maxProgress`. Allowed past
    /// `tickLengthLit` (it's the live pointer, not a captured sector) and slightly past the
    /// cluster frame, which only reserves room for lit ticks — capped so the overflow stays
    /// within the enroll panel's minimum spacing above the instruction text.
    static let turnIndicatorMaxLength: CGFloat = 28
    /// Extra tick width at the indicator's peak, so it reads as bolder, not just longer.
    static let turnIndicatorWidthBoost: CGFloat = 1.2
    static let tickLengthUnlit: CGFloat = 12
    static let tickLengthLit: CGFloat = 20
    static let tickWidth: CGFloat = 2.4
    /// Per-tick stagger so a captured sector fills as a sweep rather than
    /// snapping all ten ticks at once.
    static let tickStagger: Double = 0.008

    /// Diameter reserved for the camera + ring, including room for lit
    /// ticks that grow outward from `tickRingOuterDiameter`.
    static var enrollCameraClusterDiameter: CGFloat {
        tickRingOuterDiameter + tickLengthLit * 2
    }

    // MARK: - Enrollment camera-complete sequence timings (seconds)

    static let guideOverlayFadeOut: Double = 0.35
    static let previewFadeOut: Double = 0.4
    static let checkmarkDelay: Double = 0.2
    static let checkmarkDrawDuration: Double = 0.28
    /// How long the checkmark holds after the nine poses before the panel
    /// moves on to the naming step.
    static let cameraCompleteToNameDelay: Double = 3.0
    static let completeScreenDismissDelay: Double = 3.0

    // MARK: - In-panel enrollment chrome

    static let enrollInstructionBottomPadding: CGFloat = 30
    static let enrollInstructionHorizontalPadding: CGFloat = 20
    static let enrollCameraTopPaddingNotch: CGFloat = 40
    static let enrollCameraTopPaddingPill: CGFloat = 30

    static let enrollCloseButtonSize: CGFloat = 28
    /// Inset from the panel's top and trailing edges — independent of
    /// enroll content padding so the control sits on the window chrome,
    /// not the camera cluster.
    static let enrollCloseButtonEdgePadding: CGFloat = 18

    static let enrollTooFarChevronSize: CGFloat = 32

    // MARK: - Enrollment opening reveal
    //
    // Idle animation inside the grey ring → blurs out as the camera blurs in → ticks draw
    // in clockwise once center is captured.

    /// Camera starts fading a beat after the idle animation starts leaving, so the two
    /// read as one hand-off rather than a hard swap.
    static let enrollRevealCameraDelay: Double = 0.15
    static let enrollRevealCameraFadeIn: Double = 0.3
    static let enrollRevealBlurRadius: CGFloat = 24
    static let enrollRevealStartScale: CGFloat = 0.94
    /// Per-tick delay as the ring draws in clockwise from the top — 80 ticks x 12ms ≈ 1s.
    static let tickRevealStagger: Double = 0.012
    static let tickRevealDuration: Double = 0.22
    /// Dark grey ring hugging the camera circle, shown from the start until center is
    /// captured. Its inner edge is fixed at `enrollPlaceholderRingGap` outside the preview,
    /// so extra width grows it outward only.
    static let enrollPlaceholderRingWidth: CGFloat = 11
    static let enrollPlaceholderRingGap: CGFloat = 9
    static var enrollPlaceholderRingDiameter: CGFloat {
        cameraCircleDiameter + 2 * enrollPlaceholderRingGap + enrollPlaceholderRingWidth
    }
    static let enrollPlaceholderRingFadeOut: Double = 0.45
    static let enrollPlaceholderRingBlurOut: CGFloat = 8
    /// The opening text, grey ring and idle animation arrive out of a blur.
    static let enrollIntroBlurIn: Double = 0.6
    static let enrollIntroBlurRadius: CGFloat = 10
    /// The idle animation (`idleanimation2`) played inside the ring while the camera
    /// starts up, and how it blurs away as the camera arrives.
    /// Same size as the camera preview, so it sits exactly where the camera will appear,
    /// with the same gap to the grey ring.
    static var enrollIdleAnimationSize: CGFloat { cameraCircleDiameter }
    static let enrollIdleAnimationFadeOut: Double = 0.5
    static let enrollIdleAnimationBlurOut: CGFloat = 12

    // MARK: - Enrollment finish
    //
    // A short pause after the last pose, then every tick thickens at once until they
    // overlap into a solid band, which hands off to a clean ring drawn on the same band.

    /// Beat between the last pose landing and the finish animation starting.
    static let completionBuffer: Double = 0.5
    static let completionMerge: Animation = .easeInOut(duration: completionMergeDuration)
    static let completionMergeDuration: Double = 0.45
    /// Length the ticks settle to as they thicken and merge into one band.
    static let completionMergedTickLength: CGFloat = 18
    /// The solid ring that takes over is slightly thinner than that band, centred on it,
    /// so the hand-off reads as the band tightening into a clean ring.
    static let completionRingThickness: CGFloat = 15
    /// Moves the solid ring this far outward from the middle of the merged band.
    static let completionRingRadiusOffset: CGFloat = 2
    /// Tick width once merged — just over the spacing between ticks at the ring's inner
    /// edge, so neighbours overlap into one band.
    static var tickWidthComplete: CGFloat {
        2 * .pi * (tickRingOuterDiameter / 2) / CGFloat(tickCount) * 1.2
    }
    /// The solid ring fades in over the merged ticks (and they fade out) as the merge
    /// lands — the capsules' rounded ends would otherwise leave a scalloped edge.
    static let completionRingHandoff: Double = 0.15
    /// Slight blur the ticks pick up while thickening; the solid ring takes over at this
    /// blur and sharpens over `completionRingSharpen`.
    static let completionMergeBlurRadius: CGFloat = 3
    static let completionRingSharpen: Double = 0.3
    static let completionCheckmarkSize = CGSize(width: 88, height: 74)
    static let completionCheckmarkLineWidth: CGFloat = 10
    static let enrollInstructionFadeOut: Double = 0.35

    // MARK: - Intro sweep (see IntroNotchSweep)

    /// Overall strength of the ribbons pouring out of the notch on the first page.
    static let introSweepOpacity: Double = 0.85
    /// How far the outermost ribbons lean from straight down, in degrees.
    static let introSweepFanAngle: Double = 12
    /// Share of ribbons that stray off their neighbours' heading, and by up
    /// to how much (degrees, left or right).
    static let introSweepStrayChance: Double = 0.3
    static let introSweepStrayAngle: Double = 7
    /// Share of ribbons that leave a beat after the rest (0.12–0.4s late).
    static let introSweepLateChance: Double = 0.4
    /// Share of ribbons that move noticeably faster than the rest.
    static let introSweepFastChance: Double = 0.3
    /// How many ribbons pour out of the notch.
    static let introSweepRibbonCount = 28
    /// How many soft haze glows fill in behind the streaks, and how strong
    /// they are (1 = as designed; lower lets the gaps show through again).
    static let introSweepHazeCount = 12
    static let introSweepHazeStrength: Double = 1
    /// Blur on the streaks, relative to the Places page's ribbons (1 = the
    /// same, higher = hazier).
    static let introSweepStreakSoftness: CGFloat = 1.6
    /// Share of the top edge the ribbons start from, centred (0.5 = 25%–75%).
    static let introSweepOriginSpread: Double = 0.5
    /// Each ribbon's speed at the end of its fall, relative to its speed
    /// shooting out of the top (1 = no slowdown, lower = eases off more).
    static let introSweepEndSpeed: Double = 0.25
    /// Stretches every ribbon's fall (streaks and haze alike); 1 is the
    /// original pace, higher is slower.
    static let introSweepSlowdown: Double = 1.35
    /// How long `presentIntroSweep()` waits before tearing its window down —
    /// the last ribbon's finish, plus a small buffer.
    static var introSweepAutoDismissDelay: Double { IntroNotchSweep.totalDuration + 0.15 }
}

extension View {
    /// All four content-edge insets for a step view, sized to whichever silhouette the
    /// panel is currently wearing. Reads style from the environment so every step view
    /// stays a plain `(controller) -> View`.
    func onboardingContentPadding() -> some View {
        modifier(OnboardingContentPadding())
    }

    /// Just the left/right insets — for steps (like `.complete`) that use
    /// their own top/bottom spacing instead of the standard title/content
    /// insets.
    func onboardingContentHorizontalPadding() -> some View {
        modifier(OnboardingContentHorizontalPadding())
    }
}

private struct OnboardingContentHorizontalPadding: ViewModifier {
    @Environment(\.notchPanelStyle) private var style

    func body(content: Content) -> some View {
        content
            .padding(.leading, OnboardingMetrics.contentLeadingInset(for: style))
            .padding(.trailing, OnboardingMetrics.contentTrailingInset(for: style))
    }
}

private struct OnboardingContentPadding: ViewModifier {
    @Environment(\.notchPanelStyle) private var style

    func body(content: Content) -> some View {
        content
            .onboardingContentHorizontalPadding()
            .padding(.top, OnboardingMetrics.titleTopInset(for: style))
            .padding(.bottom, OnboardingMetrics.contentBottomInset(for: style))
    }
}
