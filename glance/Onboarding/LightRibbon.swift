//
//  LightRibbon.swift
//  glance
//
//  One soft ribbon of accent light — the building block shared by the
//  Places page's rising sweep (SettingsLightSweep) and onboarding's intro
//  sweep from the notch (IntroNotchSweep), so both read as the same light.
//
//  Drawn horizontally — tail at the leading edge, brightest toward the
//  trailing head — so callers rotate it to face its direction of travel.
//

import SwiftUI

struct LightRibbon: View {
    /// Width across the ribbon (perpendicular to travel).
    let thickness: CGFloat
    /// Length along its travel.
    let length: CGFloat
    var blurScale: CGFloat = 1
    /// Brighter, with a pale highlight down its core.
    var isVivid = false

    /// A wide soft glow, a body, a bright core and — on vivid ribbons — a
    /// pale highlight, kept in the saturated blues: the near-white shades
    /// wash out to grey against a window's material.
    var body: some View {
        ZStack {
            layer(
                thickness: thickness * 2.2, length: length, blur: 30 * blurScale,
                opacity: isVivid ? 0.34 : 0.22,
                colors: [GlanceTheme.accentDeep, GlanceTheme.accent]
            )
            layer(
                thickness: thickness, length: length, blur: 14 * blurScale,
                opacity: isVivid ? 0.58 : 0.4,
                colors: [GlanceTheme.accent, GlanceTheme.accentBright]
            )
            layer(
                thickness: thickness * 0.4, length: length, blur: 6 * blurScale,
                opacity: isVivid ? 0.72 : 0.48,
                colors: [GlanceTheme.accent, GlanceTheme.accentBright]
            )
            if isVivid {
                layer(
                    thickness: thickness * 0.12, length: length * 0.7, blur: 3,
                    opacity: 0.3,
                    colors: [GlanceTheme.accentBright, GlanceTheme.accentPale]
                )
            }
        }
    }

    private func layer(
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
}

/// Quadratic Bézier helpers for ribbons travelling a curved path.
enum LightRibbonPath {
    static func point(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * a.x + 2 * u * t * c.x + t * t * b.x,
            y: u * u * a.y + 2 * u * t * c.y + t * t * b.y
        )
    }

    /// Heading of travel at `t`, in radians — what to rotate a ribbon by.
    static func heading(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: Double) -> Double {
        let dx = 2 * (1 - t) * (c.x - a.x) + 2 * t * (b.x - c.x)
        let dy = 2 * (1 - t) * (c.y - a.y) + 2 * t * (b.y - c.y)
        return atan2(dy, dx)
    }
}
