//
//  IntroNotchSweep.swift
//  glance
//
//  The first onboarding page's one-time flourish: ribbons of accent light
//  shot out of the top of the screen as the notch panel opens, falling down
//  and slightly outward and fading away just before they reach the edge.
//
//  • Motion and fade, together: each ribbon shoots out at full speed and
//    full brightness. From a point partway down (its own, so they don't
//    all turn at once) it slows to `introSweepEndSpeed` of that pace and
//    dims on the very same curve — slowing down *is* fading out. It crosses
//    the screen edge still faintly lit and finishes dissolving as it leaves.
//  • Varied: start points spread across the middle half of the top edge,
//    heading mostly straight down. A few strays lean a little further left
//    or right, some leave a beat late, and some move faster than the rest —
//    re-rolled every time it plays.
//
//  Two layers travel together: the same streaks as the Places page's rising
//  sweep (see LightRibbon), scaled for a full screen, over a wash of very
//  wide, soft haze (`HazeBlob`) that fills the gaps between them so the
//  whole fall reads as moving blue light rather than separate lines. Shown once in the click-through sweep panel
//  (`EnrollmentSweepWindowController.presentIntroSweep()`), which tears
//  itself down after `totalDuration`.
//

import SwiftUI

struct IntroNotchSweep: View {
    @State private var start = Date()
    /// Rolled once per showing, so each play scatters a little differently.
    @State private var specs = IntroNotchSweep.makeSpecs()

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation) { timeline in
                let elapsed = timeline.date.timeIntervalSince(start)
                ZStack {
                    ForEach(specs) { spec in
                        PushedRibbon(spec: spec, elapsed: elapsed, canvas: geo.size)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        // Flattened into one GPU pass rather than dozens of separately
        // blurred layers across the whole screen.
        .drawingGroup()
        .opacity(OnboardingMetrics.introSweepOpacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Upper bound on any ribbon's delay plus lifetime — the panel's lifetime.
    static let totalDuration: Double = maxDelay + maxLifetime

    private static let maxDelay: Double = 0.4
    private static let maxLifetime: Double = 0.86 * OnboardingMetrics.introSweepSlowdown
}

// MARK: - Specs

private struct PushedRibbonSpec: Identifiable {
    let id: Int
    /// Where along the top edge it starts, as a fraction of the screen width.
    let x: CGFloat
    /// Heading from straight down, in radians; negative heads left.
    let angle: Double
    /// Points it drifts further outward by the time it leaves the screen,
    /// so the path curves rather than running dead straight.
    let bend: CGFloat
    let thickness: CGFloat
    let length: CGFloat
    let blurScale: CGFloat
    let peakOpacity: Double
    /// Seconds after the notch starts opening before this ribbon is pushed.
    let delay: Double
    /// Seconds from leaving the top to its tail clearing the screen edge.
    let lifetime: Double
    /// Point in its life (0…1) where it begins slowing down and fading out
    /// together — earlier for some than others.
    let settleStart: Double
    let isVivid: Bool
    /// A wide, shapeless glow in the background layer rather than a streak.
    var isHaze = false
}

extension IntroNotchSweep {
    /// Haze first, so it's drawn behind the streaks.
    fileprivate static func makeSpecs() -> [PushedRibbonSpec] {
        makeHazeSpecs() + makeStreakSpecs()
    }

    /// The background wash: a handful of very wide, soft glows riding the
    /// same push and fall as the streaks, overlapping each other so there
    /// are no dark holes between streaks.
    private static func makeHazeSpecs() -> [PushedRibbonSpec] {
        let count = OnboardingMetrics.introSweepHazeCount
        let fan = OnboardingMetrics.introSweepFanAngle * .pi / 180
        // A little wider than the streaks, so the wash frames them.
        let spread = min(OnboardingMetrics.introSweepOriginSpread * 1.2, 1)
        let strength = OnboardingMetrics.introSweepHazeStrength

        return (0..<count).map { index in
            let slot = (Double(index) + .random(in: -0.3...0.3)) / Double(max(count - 1, 1))
            let offCentre = min(max(slot, 0), 1) * 2 - 1
            let isLate = Double.random(in: 0..<1) < OnboardingMetrics.introSweepLateChance * 0.6
            return PushedRibbonSpec(
                id: 1000 + index,
                x: 0.5 + CGFloat(offCentre) * spread / 2,
                angle: offCentre * fan + .random(in: -0.03...0.03),
                bend: 0,
                thickness: .random(in: 300...480),
                length: .random(in: 650...950),
                blurScale: 1,
                peakOpacity: .random(in: 0.2...0.32) * strength,
                delay: isLate ? .random(in: 0.08...0.25) : .random(in: 0...0.04),
                // A touch slower than a normal streak, so the wash lingers
                // just behind the leading lines.
                lifetime: .random(in: 0.7...0.86) * OnboardingMetrics.introSweepSlowdown,
                settleStart: .random(in: 0.3...0.45),
                isVivid: false,
                isHaze: true
            )
        }
    }

    private static func makeStreakSpecs() -> [PushedRibbonSpec] {
        let count = OnboardingMetrics.introSweepRibbonCount
        let fan = OnboardingMetrics.introSweepFanAngle * .pi / 180
        let stray = OnboardingMetrics.introSweepStrayAngle * .pi / 180
        let spread = OnboardingMetrics.introSweepOriginSpread

        return (0..<count).map { index in
            let lane = index % 6
            // Evenly across the middle of the top edge, then nudged so it
            // isn't a perfect comb.
            let slot = (Double(index) + .random(in: -0.35...0.35)) / Double(count - 1)
            let offCentre = min(max(slot, 0), 1) * 2 - 1 // -1 … 1
            let x = 0.5 + CGFloat(offCentre) * spread / 2

            // Mostly straight down, leaning only gently outward with distance
            // from centre. A few strays break ranks — a touch further left or
            // right than their neighbours — while the rest barely waver.
            let isStray = Double.random(in: 0..<1) < OnboardingMetrics.introSweepStrayChance
            let wobble = isStray
                ? Double.random(in: stray * 0.5...stray) * (Bool.random() ? 1 : -1)
                : Double.random(in: -0.025...0.025)
            let angle = offCentre * fan + wobble

            // Most go together with the notch; some follow a beat behind.
            let isLate = Double.random(in: 0..<1) < OnboardingMetrics.introSweepLateChance
            let delay = isLate ? Double.random(in: 0.12...maxDelay) : Double.random(in: 0...0.05)

            // Lifetime sets speed (each must clear the screen by the end of
            // it), so a short one is a fast one.
            let isFast = Double.random(in: 0..<1) < OnboardingMetrics.introSweepFastChance
            let lifetime = (isFast ? Double.random(in: 0.4...0.5) : Double.random(in: 0.6...0.75))
                * OnboardingMetrics.introSweepSlowdown

            let isVivid = index % 5 == 1 || index % 5 == 3
            return PushedRibbonSpec(
                id: index,
                x: x,
                angle: angle,
                bend: CGFloat(offCentre.sign == .minus ? -1 : 1) * .random(in: 0...24),
                // Wider, softer and a little dimmer than the Places ribbons,
                // so they read as light in the haze rather than hard lines.
                thickness: [150, 100, 60, 120, 44, 85][lane] * 1.25,
                length: [460, 380, 300, 420, 260, 340][lane],
                blurScale: [1.3, 1.0, 0.8, 1.15, 0.7, 1.25][lane] * OnboardingMetrics.introSweepStreakSoftness,
                peakOpacity: [0.62, 0.74, 0.82, 0.56, 0.7, 0.5][lane] * (isVivid ? 1.3 : 1) * 0.85,
                delay: delay,
                lifetime: lifetime,
                settleStart: .random(in: 0.25...0.5),
                isVivid: isVivid
            )
        }
    }
}

// MARK: - Ribbon

private struct PushedRibbon: View {
    let spec: PushedRibbonSpec
    let elapsed: Double
    let canvas: CGSize

    var body: some View {
        let age = elapsed - spec.delay
        let life = age / spec.lifetime

        // Sized for a ~900pt-tall screen; scaled so they hold their presence
        // on bigger or wider displays.
        let scale = min(max(canvas.height / 900, 0.8), 1.5)
        let length = spec.length * scale

        // Centre starts half a length above the top edge, so the head sits
        // exactly at the top — where the panel's bottom edge starts.
        let origin = CGPoint(x: spec.x * canvas.width, y: -length / 2)
        let direction = CGVector(dx: sin(spec.angle), dy: cos(spec.angle))
        let outward = CGVector(dx: direction.dy, dy: -direction.dx) // perpendicular

        // Distance until its tail clears the screen — the bottom, or a side
        // if it gets there first. It's fully faded by then, but its head
        // crosses the edge a little earlier, still faintly lit.
        let toBottom = (canvas.height + length) / max(direction.dy, 0.3)
        let toSide: CGFloat = {
            guard abs(direction.dx) > 0.001 else { return .greatestFiniteMagnitude }
            let room = direction.dx > 0 ? canvas.width - origin.x : origin.x
            return (room + length) / abs(direction.dx)
        }()
        let exitDistance = min(toBottom, toSide)

        let travelled = exitDistance * Self.travelShape(
            min(max(life, 0), 1), settleStart: spec.settleStart
        )
        // Curves outward with distance (quadratic), so it leaves heading
        // mostly where it was pointed and arcs away as it goes.
        let progress = min(travelled / exitDistance, 1.2)
        let drift = spec.bend * progress * progress
        let point = CGPoint(
            x: origin.x + direction.dx * travelled + outward.dx * drift,
            y: origin.y + direction.dy * travelled + outward.dy * drift
        )
        let slope = spec.bend * 2 * progress / exitDistance
        let heading = atan2(direction.dy + outward.dy * slope, direction.dx + outward.dx * slope)

        Group {
            if spec.isHaze {
                HazeBlob(thickness: spec.thickness * scale, length: length)
            } else {
                LightRibbon(
                    thickness: spec.thickness * scale,
                    length: length,
                    blurScale: spec.blurScale * scale,
                    isVivid: spec.isVivid
                )
            }
        }
        .rotationEffect(.radians(heading))
        .position(point)
        .opacity(opacity(at: life))
    }

    // MARK: Motion

    /// Share of the way to the exit covered at `life` (0…1 → 0…1).
    ///
    /// Speed: snaps up almost instantly as the notch shoves it out, holds,
    /// then from `settleStart` eases down (smoothstep) to `introSweepEndSpeed`
    /// of its launch speed. Integrated in closed form and normalised so the
    /// tail clears the screen exactly at the end of its life.
    private static func travelShape(_ life: Double, settleStart: Double) -> CGFloat {
        let launch = 0.04
        let endSpeed = OnboardingMetrics.introSweepEndSpeed
        let span = 1 - settleStart

        func covered(_ u: Double) -> Double {
            if u < settleStart {
                return u - launch * (1 - exp(-u / launch))
            }
            let atSettle = settleStart - launch * (1 - exp(-settleStart / launch))
            let w = (u - settleStart) / span
            // ∫ (1 − (1 − endSpeed)·smoothstep(w)) dw
            let settled = w - (1 - endSpeed) * (w * w * w - w * w * w * w / 2)
            return atSettle + span * settled
        }
        return CGFloat(covered(life) / covered(1))
    }

    /// Lit almost immediately (it's emerging from behind the panel anyway),
    /// full while it's at full speed, then dims on the same smoothstep its
    /// speed eases on — reaching nothing as its tail clears the screen.
    private func opacity(at life: Double) -> Double {
        guard life > 0, life < 1 else { return 0 }
        let peak = spec.peakOpacity
        let lit = life < 0.05 ? Self.smoothstep(life / 0.05) : 1
        guard life > spec.settleStart else { return peak * lit }
        let w = (life - spec.settleStart) / (1 - spec.settleStart)
        return peak * lit * (1 - Self.smoothstep(w))
    }

    private static func smoothstep(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Haze

/// A wide, shapeless glow of accent blue: an ellipse whose gradient fades to
/// nothing at its rim, so it has no edge to read as a streak. A gradient,
/// not a blur — a blur this wide across a whole screen would be far costlier
/// for the same look. Drawn horizontally like `LightRibbon` (length along x).
private struct HazeBlob: View {
    let thickness: CGFloat
    let length: CGFloat

    var body: some View {
        Rectangle()
            .fill(
                EllipticalGradient(
                    stops: [
                        .init(color: GlanceTheme.accent, location: 0),
                        .init(color: GlanceTheme.accent.opacity(0.6), location: 0.3),
                        .init(color: GlanceTheme.accentDeep.opacity(0.25), location: 0.62),
                        .init(color: GlanceTheme.accentDeep.opacity(0), location: 1),
                    ],
                    center: .center,
                    startRadiusFraction: 0,
                    endRadiusFraction: 0.5
                )
            )
            .frame(width: length, height: thickness)
    }
}
