//
//  SettingsEasterEgg.swift
//  glance
//
//  A secret at both ends of the tab bar: keep swiping right past General
//  (or left past the last tab) and the glance mark peeks in from that edge
//  of the window, trembling harder as the
//  trackpad revs up (see `SettingsPagerModel.updateEasterEgg`). Pull far
//  enough and it lets go on its own — the page snaps back, and a stream of
//  glance marks spits out of that edge, arcs across the window, and falls
//  away out the bottom.
//
//  Purely decorative and never hit-testable. The burst is analytic
//  projectile motion drawn into one `Canvas`, so a few dozen icons cost a
//  single draw per frame and nothing at all once they've fallen away.
//

import SwiftUI

struct SettingsEasterEggLayer: View {
    let pager: SettingsPagerModel
    @State private var bursts: [IconBurst] = []

    private static let maxConcurrentBursts = 3

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                // Only built while its edge is actually peeking; otherwise
                // nothing here reads the page offset, so ordinary swipes
                // don't touch this layer at all.
                switch pager.easterEggPeekEdge {
                case .leading:
                    EasterEggPeek(pager: pager, edge: .leading)
                        .position(x: 0, y: proxy.size.height / 2)
                case .trailing:
                    EasterEggPeek(pager: pager, edge: .trailing)
                        .position(x: proxy.size.width, y: proxy.size.height / 2)
                case nil:
                    EmptyView()
                }

                if !bursts.isEmpty {
                    IconBurstCanvas(bursts: bursts)
                }
            }
            .onChange(of: pager.easterEggReleases) {
                spawnBurst(in: proxy.size)
            }
        }
        // Closing the window mid-burst drops the icons immediately rather
        // than leaving them to time out.
        .onDisappear { bursts.removeAll() }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func spawnBurst(in size: CGSize) {
        let fromLeading = pager.lastEasterEggEdge == .leading
        let burst = IconBurst(
            origin: CGPoint(
                x: fromLeading ? EasterEggPeek.mouthX : size.width - EasterEggPeek.mouthX,
                y: size.height / 2
            ),
            direction: fromLeading ? 1 : -1,
            windowHeight: size.height
        )
        // Back-to-back releases can overlap, but never pile up: only the
        // newest few are kept, bounding the per-frame draw count.
        bursts.append(burst)
        if bursts.count > Self.maxConcurrentBursts {
            bursts.removeFirst(bursts.count - Self.maxConcurrentBursts)
        }
        // Each burst retires itself once its last icon is past the bottom
        // edge. With none left the Canvas — and its per-frame timeline — is
        // removed entirely, so nothing keeps ticking afterwards.
        let lifetime = burst.lifetime
        Task {
            try? await Task.sleep(for: .seconds(lifetime + 0.1))
            bursts.removeAll { $0.id == burst.id }
        }
    }
}

// MARK: - Peek

/// The glance mark poking out of the window's left or right edge while the
/// pull winds up: it slides further in, grows, and — past halfway — starts to
/// tremble, harder and harder, like it's about to burst.
private struct EasterEggPeek: View {
    let pager: SettingsPagerModel
    let edge: HorizontalEdge

    static let iconSize: CGFloat = 34
    /// How much of the icon sticks out at full charge.
    static let maxVisibleFraction: CGFloat = 0.72
    /// Where the burst comes out: the peeking icon's exposed edge.
    static var mouthX: CGFloat { iconSize * (maxVisibleFraction - 0.5) }

    var body: some View {
        // Hidden through the first stretch of the pull, then the full peek
        // plays out over what's left of it.
        let start = SettingsMetrics.easterEggPeekStart
        let isActive = pager.easterEggEdge == edge
        let charge = isActive ? max(0, (pager.easterEggCharge - start) / (1 - start)) : 0
        // +1 pokes in rightward from the left edge; -1 mirrors it.
        let inward: CGFloat = edge == .leading ? 1 : -1
        if charge > 0 {
            TimelineView(.animation(paused: charge < 0.4)) { timeline in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let strain = max(0, (charge - 0.4) / 0.6)
                let tremble = strain * strain

                Image("MenuBarIcon")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(SettingsMetrics.textPrimary)
                    .frame(width: Self.iconSize, height: Self.iconSize)
                    .opacity(0.55 + 0.45 * charge)
                    .scaleEffect(0.85 + 0.25 * charge)
                    // Tilts in from a lean, then shakes once it's straining.
                    .rotationEffect(.degrees(inward * 14 * (1 - charge) + sin(time * 47) * 9 * tremble))
                    .offset(
                        x: inward * Self.iconSize * (charge * Self.maxVisibleFraction - 0.5) + sin(time * 61) * 2 * tremble,
                        y: cos(time * 53) * 2 * tremble
                    )
            }
        }
    }
}

// MARK: - Burst

private struct IconBurst: Identifiable {
    struct Particle {
        var delay: Double
        var velocity: CGVector
        var size: CGFloat
        var spin: Double
        var initialRotation: Double
    }

    /// Strong enough to make the arcs read as falling, not floating.
    static let gravity: CGFloat = 2200

    let id = UUID()
    let start = Date()
    let origin: CGPoint
    let particles: [Particle]
    /// Seconds until the last icon has fallen out the bottom.
    let lifetime: Double

    /// `direction` +1 sprays rightward (out of the left edge), -1 leftward.
    init(origin: CGPoint, direction: CGFloat, windowHeight: CGFloat) {
        self.origin = origin
        let count = SettingsMetrics.easterEggIconCount
        particles = (0..<count).map { index in
            // Up and away from the edge, mostly up: they're spat out in a
            // stream, not all at once.
            let angle = Double.random(in: -72 ... -4) * .pi / 180
            let speed = Double.random(in: 460...1050)
            return Particle(
                delay: Double(index) * 0.018 + Double.random(in: 0...0.012),
                velocity: CGVector(dx: direction * cos(angle) * speed, dy: sin(angle) * speed),
                size: .random(in: 15...30),
                spin: Double.random(in: 200...900) * (Bool.random() ? 1 : -1),
                initialRotation: .random(in: -30...30)
            )
        }

        // Solve y(t) = bottom edge + icon size for each, so the burst knows
        // when to retire itself.
        let g = Self.gravity
        lifetime = particles.map { particle in
            let drop = windowHeight + particle.size - origin.y
            let vy = particle.velocity.dy
            let t = (-vy + sqrt(vy * vy + 2 * g * drop)) / g
            return particle.delay + Double(t)
        }.max() ?? 0
    }
}

private struct IconBurstCanvas: View {
    let bursts: [IconBurst]

    var body: some View {
        let color = SettingsMetrics.textPrimary
        TimelineView(.animation) { timeline in
            let now = timeline.date
            Canvas { context, canvasSize in
                var icon = context.resolve(Image("MenuBarIcon").renderingMode(.template))
                icon.shading = .color(color)

                for burst in bursts {
                    let elapsed = now.timeIntervalSince(burst.start)
                    for particle in burst.particles {
                        let t = elapsed - particle.delay
                        guard t >= 0 else { continue }
                        let x = burst.origin.x + particle.velocity.dx * t
                        let y = burst.origin.y + particle.velocity.dy * t + 0.5 * IconBurst.gravity * t * t
                        // Already fallen or flown out of the window: skip
                        // the draw rather than render it off-screen.
                        let reach = particle.size
                        guard y - reach < canvasSize.height,
                              x + reach > 0, x - reach < canvasSize.width
                        else { continue }
                        // Pops out small and swells to full size, as if
                        // squeezed through the edge.
                        let grow = min(1, t / 0.12)
                        let scale = 0.35 + 0.65 * (1 - pow(1 - grow, 3))

                        var layer = context
                        layer.translateBy(x: x, y: y)
                        layer.rotate(by: .degrees(particle.initialRotation + particle.spin * t))
                        layer.scaleBy(x: scale, y: scale)
                        let side = particle.size
                        layer.draw(icon, in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side))
                    }
                }
            }
        }
    }
}
