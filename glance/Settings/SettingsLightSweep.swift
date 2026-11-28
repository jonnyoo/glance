//
//  SettingsLightSweep.swift
//  glance
//
//  An ambient take on onboarding's light sweep (EnrollmentDirectionSweep):
//  the same layered, blurred accent ribbons, but rising out of the bottom of
//  a Settings page on a loop — trails pointing up, each one dissolving well
//  before the page's content — instead of one full-screen pass.
//
//  Shown behind a page that publishes `SettingsLightSweepKey` (today, Places'
//  "Turn on" intro). Drawn in one flattened `drawingGroup`, only exists while
//  that page state is on screen, and holds still under Reduce Motion.
//

import SwiftUI

/// A page sets this to `true` while it wants the light sweep behind it; see
/// `SettingsPageScroll`.
struct SettingsLightSweepKey: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct SettingsLightSweep: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var start = Date()

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(paused: reduceMotion)) { timeline in
                // Offset so the loop opens mid-flow, with ribbons already
                // rising, rather than from an empty frame.
                let elapsed = timeline.date.timeIntervalSince(start) + 6
                ZStack {
                    ForEach(Self.specs) { spec in
                        RisingStreak(spec: spec, elapsed: elapsed, canvas: geo.size)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        // Flattened into one GPU pass — dozens of blurred layers otherwise.
        .drawingGroup()
        .opacity(colorScheme == .dark ? SettingsMetrics.lightSweepOpacityDark : SettingsMetrics.lightSweepOpacityLight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Specs

private struct RisingStreakSpec: Identifiable {
    let id: Int
    /// Horizontal lane, 0…1 across the page.
    let x: CGFloat
    /// Width of the ribbon (perpendicular to travel).
    let thickness: CGFloat
    /// Length of the ribbon along its travel.
    let length: CGFloat
    let blurScale: CGFloat
    let peakOpacity: Double
    /// Seconds for one rise.
    let duration: Double
    /// Seconds of rest after a rise before this ribbon rises again.
    let gap: Double
    /// Where in its own loop this ribbon starts, so they don't move in lockstep.
    let phase: Double
    /// How far up the page the head travels, as a fraction of its height.
    let reach: CGFloat
    /// Sideways arc over the rise, as a fraction of the page width.
    let bow: CGFloat
    let isVivid: Bool
    let hasHighlight: Bool
}

extension SettingsLightSweep {
    fileprivate static let specs: [RisingStreakSpec] = {
        let count = 12
        return (0..<count).map { index in
            let lane = index % 7
            // Spread across the width with a little jitter so it isn't a comb.
            let jitter: CGFloat = [0.012, -0.018, 0.02, -0.008, 0.016, -0.014, 0.006][lane]
            let x = 0.06 + CGFloat(index) / CGFloat(count - 1) * 0.88 + jitter
            let isVivid = index % 5 == 1 || index % 5 == 3
            let pace = SettingsMetrics.lightSweepSlowdown
            let duration: Double = [3.2, 2.8, 2.6, 3.0, 2.4, 3.4, 2.7][lane] * pace
            let gap: Double = [0.8, 1.4, 0.6, 1.1, 1.8, 0.9, 1.3][lane] * pace
            return RisingStreakSpec(
                id: index,
                x: x,
                thickness: [92, 60, 36, 50, 26, 74, 32][lane],
                length: [300, 240, 195, 230, 160, 275, 185][lane],
                blurScale: [1.3, 1.0, 0.8, 1.15, 0.7, 1.25, 0.9][lane],
                peakOpacity: [0.62, 0.74, 0.82, 0.56, 0.7, 0.48, 0.6][lane] * (isVivid ? 1.3 : 1),
                duration: duration,
                gap: gap,
                phase: Double(index) * 0.73,
                reach: [0.42, 0.36, 0.30, 0.40, 0.26, 0.44, 0.32][lane],
                bow: [0.06, -0.05, 0.04, -0.07, 0.08, 0.03, -0.04][lane],
                isVivid: isVivid,
                hasHighlight: isVivid || lane == 2 || lane == 4
            )
        }
    }()
}

// MARK: - Streak

private struct RisingStreak: View {
    let spec: RisingStreakSpec
    let elapsed: Double
    let canvas: CGSize

    var body: some View {
        let period = spec.duration + spec.gap
        let local = (elapsed + spec.phase).truncatingRemainder(dividingBy: period)
        let t = min(1, local / spec.duration)
        let eased = Self.easeInOut(t)

        // A shallow curve from just below the bottom edge up toward `reach`.
        let startPoint = CGPoint(x: spec.x * canvas.width, y: canvas.height + spec.length * 0.5)
        let endPoint = CGPoint(x: startPoint.x + spec.bow * canvas.width * 0.5, y: canvas.height * (1 - spec.reach))
        let control = CGPoint(
            x: (startPoint.x + endPoint.x) / 2 + spec.bow * canvas.width,
            y: (startPoint.y + endPoint.y) / 2
        )
        let point = Self.bezier(startPoint, control, endPoint, eased)
        let heading = Self.heading(startPoint, control, endPoint, eased)

        layers
            .rotationEffect(.radians(heading))
            .position(point)
            .opacity(Self.opacity(at: t, peak: spec.peakOpacity))
    }

    /// The onboarding ribbon recipe, scaled down and kept in the saturated
    /// blues (the near-white shades washed out to grey against the window's
    /// material): a wide soft glow, a body, a bright core, and on the vivid
    /// ones a pale highlight — dim tail at the back, brightest toward the head.
    private var layers: some View {
        ZStack {
            ribbon(
                thickness: spec.thickness * 2.2, length: spec.length, blur: 30 * spec.blurScale,
                opacity: spec.isVivid ? 0.34 : 0.22,
                colors: [GlanceTheme.accentDeep, GlanceTheme.accent]
            )
            ribbon(
                thickness: spec.thickness, length: spec.length, blur: 14 * spec.blurScale,
                opacity: spec.isVivid ? 0.58 : 0.4,
                colors: [GlanceTheme.accent, GlanceTheme.accentBright]
            )
            ribbon(
                thickness: spec.thickness * 0.4, length: spec.length, blur: 6 * spec.blurScale,
                opacity: spec.isVivid ? 0.72 : 0.48,
                colors: [GlanceTheme.accent, GlanceTheme.accentBright]
            )
            if spec.hasHighlight, spec.isVivid {
                ribbon(
                    thickness: spec.thickness * 0.12, length: spec.length * 0.7, blur: 3,
                    opacity: 0.3,
                    colors: [GlanceTheme.accentBright, GlanceTheme.accentPale]
                )
            }
        }
    }

    private func ribbon(
        thickness: CGFloat, length: CGFloat, blur: CGFloat, opacity: Double, colors: [Color]
    ) -> some View {
        Capsule()
            .fill(
                LinearGradient(
                    stops: [
                        .init(color: colors[0].opacity(0), location: 0),
                        .init(color: colors[0].opacity(0.6), location: 0.18),
                        .init(color: colors[1], location: 0.55),
                        .init(color: colors[1].opacity(0.85), location: 0.82),
                        .init(color: colors[1].opacity(0), location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(width: length, height: thickness)
            .blur(radius: blur)
            .opacity(opacity)
    }

    // MARK: Curve

    private static func easeInOut(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    private static func bezier(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * a.x + 2 * u * t * c.x + t * t * b.x,
            y: u * u * a.y + 2 * u * t * c.y + t * t * b.y
        )
    }

    private static func heading(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: Double) -> Double {
        let dx = 2 * (1 - t) * (c.x - a.x) + 2 * t * (b.x - c.x)
        let dy = 2 * (1 - t) * (c.y - a.y) + 2 * t * (b.y - c.y)
        return atan2(dy, dx)
    }

    /// Quick fade in as it clears the bottom edge, a hold, then a long
    /// dissolve through the upper half of the rise.
    private static func opacity(at t: Double, peak: Double) -> Double {
        guard t > 0, t < 1 else { return 0 }
        if t < 0.12 {
            let u = t / 0.12
            return peak * u * u * (3 - 2 * u)
        }
        if t > 0.45 {
            let u = (t - 0.45) / 0.55
            return peak * (1 - u * u * (3 - 2 * u))
        }
        return peak
    }
}
