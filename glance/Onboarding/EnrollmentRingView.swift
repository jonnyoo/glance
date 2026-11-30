//
//  EnrollmentRingView.swift
//  glance
//
//  80 ticks tile the circle in 45deg sectors that light up once captured. The ring is
//  hidden until center is captured, then draws in tick by tick clockwise from the top
//  (center has no sector of its own — the ring appearing is its feedback). A wide band
//  also tracks where the head is turned, growing longer and wider the further it goes.
//  It shows over captured sectors too, so it always reflects the real direction.
//  On finish, every tick thickens at once until they overlap into one band, which then
//  hands off to a solid ring drawn on exactly that band.
//

import SwiftUI

struct EnrollmentRingView: View {
    let controller: OnboardingController

    private var diameter: CGFloat { OnboardingMetrics.tickRingOuterDiameter }
    private var radius: CGFloat { diameter / 2 }
    /// Capture is done — the live indicator stops.
    private var isComplete: Bool { controller.enrollmentComplete }
    /// The finish animation is running (a beat after `isComplete`).
    private var isMerging: Bool { controller.completionRingVisible }
    /// The merged band: from the ring radius outward. Ticks settle to this length as they
    /// merge; the solid ring is centred on the same band, a little thinner.
    private var bandWidth: CGFloat { OnboardingMetrics.completionMergedTickLength }

    var body: some View {
        let turn = controller.headTurn
        ZStack {
            ZStack {
                ForEach(0..<OnboardingMetrics.tickCount, id: \.self) { index in
                    let intensity = turnIntensity(for: index, turn: turn)
                    let length = length(for: index, intensity: intensity)
                    let redness = tipRedness(intensity: intensity, turn: turn)
                    Capsule()
                        .fill(fill(for: index, intensity: intensity, redness: redness))
                        .frame(width: width(for: index, intensity: intensity), height: length)
                        // Finish: every tick thickens at once until neighbours overlap into a band.
                        // Innermost, so it only drives the width/colour/length change.
                        .animation(OnboardingMetrics.completionMerge, value: isMerging)
                        // Reveal grows each tick outward from its inner end, in place on the ring.
                        .scaleEffect(x: 1, y: controller.ticksRevealed ? 1 : 0, anchor: .bottom)
                        // Inner tip anchored at the ring radius; growing `length` extends outward, not inward.
                        .offset(y: -(radius + length / 2))
                        .rotationEffect(.degrees(angle(for: index)))
                        // Hidden until center is captured, then each tick pops in after the
                        // one before it, clockwise from the top (index 0 is 12 o'clock).
                        .opacity(controller.ticksRevealed ? 1 : 0)
                        .animation(
                            .easeOut(duration: OnboardingMetrics.tickRevealDuration)
                                .delay(controller.ticksRevealed ? Double(index) * OnboardingMetrics.tickRevealStagger : 0),
                            value: controller.ticksRevealed
                        )
                        // Once merged, the ticks hand off to the solid ring below.
                        .opacity(isMerging ? 0 : 1)
                        .animation(
                            .easeInOut(duration: OnboardingMetrics.completionRingHandoff)
                                .delay(isMerging ? OnboardingMetrics.completionMergeDuration : 0),
                            value: isMerging
                        )
                        .animation(
                            .easeOut(duration: 0.3).delay(Double(index % OnboardingMetrics.ticksPerSector) * OnboardingMetrics.tickStagger),
                            value: isLit(index)
                        )
                        // Undelayed — tracks a live head, so it has to keep up.
                        .animation(.easeOut(duration: 0.15), value: intensity)
                        .animation(.easeOut(duration: 0.15), value: redness)
                }
            }
            // Finish: the ticks soften as they thicken, blurring together into one band.
            .blur(radius: isMerging ? OnboardingMetrics.completionMergeBlurRadius : 0)
            .animation(OnboardingMetrics.completionMerge, value: isMerging)

            // On the merged ticks' band (path radius = its middle, nudged outward by
            // `completionRingRadiusOffset`), slightly thinner, trading their slightly
            // scalloped capsule edges for clean ones.
            Circle()
                .stroke(GlanceTheme.accent, lineWidth: OnboardingMetrics.completionRingThickness)
                .frame(
                    width: diameter + bandWidth + 2 * OnboardingMetrics.completionRingRadiusOffset,
                    height: diameter + bandWidth + 2 * OnboardingMetrics.completionRingRadiusOffset
                )
                // Arrives at the ticks' blur, then sharpens into the finished ring.
                .blur(radius: isMerging ? 0 : OnboardingMetrics.completionMergeBlurRadius)
                .animation(
                    .easeOut(duration: OnboardingMetrics.completionRingSharpen)
                        .delay(isMerging ? OnboardingMetrics.completionMergeDuration : 0),
                    value: isMerging
                )
                .opacity(isMerging ? 1 : 0)
                .animation(
                    .easeInOut(duration: OnboardingMetrics.completionRingHandoff)
                        .delay(isMerging ? OnboardingMetrics.completionMergeDuration : 0),
                    value: isMerging
                )
        }
        .frame(width: diameter, height: diameter)
    }

    private func angle(for index: Int) -> Double {
        Double(index) * (360.0 / Double(OnboardingMetrics.tickCount))
    }

    /// Which of the 8 directional poses a tick's angle falls under —
    /// buckets each tick into the nearest 45deg sector.
    private func sectorPose(for index: Int) -> EnrollmentPose? {
        let raw = Int((angle(for: index) / 45.0).rounded()) % 8
        let sectorAngle = Double(raw) * 45
        return EnrollmentPose.allCases.first { $0.compassAngle == sectorAngle }
    }

    private func isLit(_ index: Int) -> Bool {
        if isMerging { return true }
        guard let pose = sectorPose(for: index) else { return false }
        return controller.capturedPoses.contains(pose)
    }

    private func length(for index: Int, intensity: Double) -> CGFloat {
        if isMerging { return bandWidth }
        let base = isLit(index) ? OnboardingMetrics.tickLengthLit : OnboardingMetrics.tickLengthUnlit
        // `intensity` runs 0...maxProgress; length grows linearly from unlit to the max.
        let unit = (OnboardingMetrics.turnIndicatorMaxLength - OnboardingMetrics.tickLengthUnlit)
            / CGFloat(OnboardingController.HeadTurn.maxProgress)
        return max(base, OnboardingMetrics.tickLengthUnlit + unit * CGFloat(intensity))
    }

    private func width(for index: Int, intensity: Double) -> CGFloat {
        if isMerging { return OnboardingMetrics.tickWidthComplete }
        let growth = min(intensity / OnboardingController.HeadTurn.maxProgress, 1)
        return OnboardingMetrics.tickWidth + OnboardingMetrics.turnIndicatorWidthBoost * growth
    }

    private func color(for index: Int, intensity: Double) -> Color {
        if isLit(index) || isMerging { return GlanceTheme.accent }
        // Fully accent by the time the turn is far enough to count.
        return GlanceTheme.whiteToAccent(intensity)
    }

    /// Body colour from the inner end, shading into a red tip at the outer end when the
    /// turn has gone too far — the tip sits where the band reaches toward the limit.
    private func fill(for index: Int, intensity: Double, redness: Double) -> LinearGradient {
        let base = color(for: index, intensity: intensity)
        let tip = base.mix(with: GlanceTheme.statusDenied, by: redness)
        return LinearGradient(
            stops: [
                .init(color: base, location: 0),
                .init(color: base, location: 0.45),
                .init(color: tip, location: 0.8),
                .init(color: tip, location: 1),
            ],
            // `.top` is the outer end: ticks are offset upward before being rotated into place.
            startPoint: .bottom,
            endPoint: .top
        )
    }

    /// 0...1 red for a tick's tip: zero unless the turn is too far, then following the
    /// band's own falloff so the red peaks where the head points.
    private func tipRedness(intensity: Double, turn: OnboardingController.HeadTurn?) -> Double {
        guard let turn, turn.isExcessive, turn.progress > 0 else { return 0 }
        return min(intensity / turn.progress, 1)
    }

    /// Drives a tick's colour and length: peaks where the turn points and eases off
    /// smoothly to either side. Tracks the real angle, not the 45deg sectors. The band
    /// widens with the turn, so a bigger turn lights more of the ring.
    private func turnIntensity(for index: Int, turn: OnboardingController.HeadTurn?) -> Double {
        guard let turn, !isComplete else { return 0 }

        var delta = abs(angle(for: index) - turn.angle)
        if delta > 180 { delta = 360 - delta }

        let degreesPerTick = 360.0 / Double(OnboardingMetrics.tickCount)
        let growth = min(turn.progress / OnboardingController.HeadTurn.maxProgress, 1)
        let span = Double(OnboardingMetrics.turnIndicatorTickSpanMin)
            + Double(OnboardingMetrics.turnIndicatorTickSpanMax - OnboardingMetrics.turnIndicatorTickSpanMin) * growth
        let ticksAway = delta / degreesPerTick
        guard ticksAway < span / 2 else { return 0 }
        // Raised-cosine falloff: a broad, soft peak rather than a sharp triangle.
        let falloff = 0.5 * (1 + cos(.pi * ticksAway / (span / 2)))
        return turn.progress * falloff
    }
}
