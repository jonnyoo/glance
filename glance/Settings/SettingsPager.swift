//
//  SettingsPager.swift
//  glance
//
//  Interactive, finger-tracking page transitions between Settings tabs.
//
//  The whole transition is described by three values on `SettingsPagerModel`:
//  the settled `current` tab, the `incoming` tab being revealed (if any), and
//  `offset` — how far the current page has been pushed sideways, in points.
//  Every visual (both pages, the tab bar's sliding pill and unfurling title)
//  is a pure function of those, so a trackpad swipe, a settle spring, and a
//  tab-bar click all drive exactly the same picture.
//
//  Settling runs on a display link rather than `withAnimation`: SwiftUI
//  never exposes an in-flight animation's presented value, and a swipe that
//  lands mid-settle has to grab the page exactly where it is on screen and
//  carry the finger's velocity back into the next spring.
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

/// Spring expressed the way SwiftUI's `.spring(response:dampingFraction:)`
/// is, so values tune the same way.
struct PagerSpring {
    var response: Double
    var dampingRatio: Double
}

@Observable
final class SettingsPagerModel: NSObject {
    /// The settled page; the outgoing page while a transition is underway.
    private(set) var current: SettingsTab = .general
    /// The page being revealed. `nil` when settled — or while rubber-banding
    /// past the first/last tab, where there is nothing to reveal.
    private(set) var incoming: SettingsTab?
    /// Horizontal displacement of `current`. Negative pushes it left, which
    /// reveals the next tab from the trailing edge; positive reveals the
    /// previous tab from the leading edge.
    private(set) var offset: CGFloat = 0 {
        didSet { refreshEasterEggPeekEdge() }
    }

    @ObservationIgnored var pageWidth: CGFloat = SettingsMetrics.windowSize.width
    @ObservationIgnored private(set) var tabs: [SettingsTab] = SettingsTab.visibleTabs(includingDebug: false)

    // MARK: Interaction state

    @ObservationIgnored private(set) var isInteracting = false
    /// Set while a page's popup is up: no swiping or switching tabs beneath it.
    @ObservationIgnored var isLocked = false
    /// The finger's unresisted translation, so rubber-banding can be undone
    /// exactly as the finger comes back.
    @ObservationIgnored private var rawOffset: CGFloat = 0
    @ObservationIgnored private var velocitySamples: [(time: TimeInterval, delta: CGFloat)] = []
    /// The page a release would land on as of the last haptic, so the
    /// trackpad clicks exactly when that changes — see `updateLandingHaptic`.
    @ObservationIgnored private var hapticLandingTab: SettingsTab?
    /// How many of the easter egg's charge-up haptic ticks this pull has
    /// already played — see `updateEasterEgg`.
    @ObservationIgnored private var easterEggTicksPlayed = 0

    // MARK: Easter egg

    /// Bumped each time a pull past either end releases the easter egg; the
    /// burst layer watches it to spit out a fresh volley of icons.
    private(set) var easterEggReleases = 0
    /// Which window edge the latest release spat its icons out of.
    private(set) var lastEasterEggEdge: HorizontalEdge = .leading
    /// The edge whose easter egg icon is currently peeking in, if any.
    /// Stored (not derived from `offset`) and only written when it actually
    /// changes, so the peek views stay idle through ordinary swipes instead
    /// of re-rendering on every frame of every one.
    private(set) var easterEggPeekEdge: HorizontalEdge?

    // MARK: Spring state

    @ObservationIgnored private weak var hostView: NSView?
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var springTarget: CGFloat = 0
    @ObservationIgnored private var springVelocity: CGFloat = 0
    @ObservationIgnored private var spring = SettingsMetrics.pageSettleSpring
    @ObservationIgnored private var lastFrameTime: CFTimeInterval?

    private var isAnimating: Bool { displayLink != nil }

    // MARK: - Derived

    /// +1 when `incoming` slides in from the trailing edge (a later tab),
    /// -1 from the leading edge (an earlier one).
    var incomingEdge: CGFloat {
        guard let incoming, let from = index(of: current), let to = index(of: incoming) else { return 1 }
        return to > from ? 1 : -1
    }

    /// 0 with `current` fully in place, 1 once `incoming` has fully replaced
    /// it. Unclamped, so a spring's overshoot carries through to the visuals.
    var progress: CGFloat {
        guard incoming != nil, pageWidth > 0 else { return 0 }
        return -offset * incomingEdge / pageWidth
    }

    /// How far the current page is rubber-banded past the first/last tab,
    /// as a fraction of the page width. Signed toward the (missing) tab the
    /// swipe is reaching for: positive past the last tab, negative before
    /// the first. 0 whenever there's a real page being revealed.
    var edgeOverscroll: CGFloat {
        guard incoming == nil, pageWidth > 0 else { return 0 }
        return -offset / pageWidth
    }

    /// The window edge being pulled away from while overscrolling past the
    /// first tab (`.leading`) or the last (`.trailing`); `nil` otherwise.
    var easterEggEdge: HorizontalEdge? {
        easterEggEdge(forOffset: offset)
    }

    private func refreshEasterEggPeekEdge() {
        let edge = easterEggCharge > SettingsMetrics.easterEggPeekStart ? easterEggEdge : nil
        if edge != easterEggPeekEdge { easterEggPeekEdge = edge }
    }

    /// 0…1: how wound-up the easter egg is while pulling past either end.
    /// Read from the on-screen (rubber-banded) offset, so the peeking icon
    /// retracts with the page as it springs back.
    var easterEggCharge: CGFloat {
        guard easterEggEdge != nil else { return 0 }
        let full = rubberBand(easterEggPullDistance)
        return full > 0 ? min(1, abs(offset) / full) : 0
    }

    private func easterEggEdge(forOffset value: CGFloat) -> HorizontalEdge? {
        guard incoming == nil else { return nil }
        if value > 0, current == tabs.first { return .leading }
        if value < 0, current == tabs.last { return .trailing }
        return nil
    }

    /// Finger travel past the first/last tab that releases the easter egg.
    private var easterEggPullDistance: CGFloat {
        pageWidth * SettingsMetrics.easterEggPullDistance
    }

    /// The page that owns the shared header (e.g. Camera's refresh button)
    /// and receives clicks while a transition is in flight.
    var dominantTab: SettingsTab {
        if let incoming, progress >= 0.5 { return incoming }
        return current
    }

    // MARK: - Configuration

    func attach(hostView: NSView) {
        self.hostView = hostView
    }

    func setTabs(_ newTabs: [SettingsTab]) {
        guard newTabs != tabs else { return }
        tabs = newTabs
        if !newTabs.contains(current) || (incoming.map { !newTabs.contains($0) } ?? false) {
            reset(to: newTabs.first ?? .general)
        }
    }

    /// Jumps straight to `tab` with no transition.
    func reset(to tab: SettingsTab) {
        stopSpring()
        isInteracting = false
        current = tab
        incoming = nil
        offset = 0
        rawOffset = 0
    }

    // MARK: - Tab bar / programmatic selection

    func select(_ tab: SettingsTab) {
        guard tabs.contains(tab), !isInteracting, !isLocked else { return }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            reset(to: tab)
            return
        }

        if let incoming {
            if tab == incoming {
                animate(to: -incomingEdge * pageWidth, velocity: springVelocity, spring: SettingsMetrics.pageTapSpring)
                return
            }
            if tab == current {
                animate(to: 0, velocity: springVelocity, spring: SettingsMetrics.pageTapSpring)
                return
            }
            collapseToDominantPage()
        }

        guard tab != current else {
            // Possibly rubber-banded past an end; just settle back.
            if offset != 0 { animate(to: 0, velocity: springVelocity, spring: SettingsMetrics.pageTapSpring) }
            return
        }

        incoming = tab
        animate(to: -incomingEdge * pageWidth, velocity: 0, spring: SettingsMetrics.pageTapSpring)
    }

    // MARK: - Trackpad interaction

    func beginInteraction() {
        stopSpring()
        // A tab-bar click can be heading for a non-adjacent tab; a swipe only
        // ever reveals neighbours, so settle on whichever page dominates.
        if let incoming, !isAdjacent(incoming) {
            collapseToDominantPage()
        }
        rawOffset = incoming == nil ? inverseRubberBand(offset) : offset
        velocitySamples.removeAll()
        hapticLandingTab = dominantTab
        easterEggTicksPlayed = 0
        isInteracting = true
    }

    /// `delta` is in points, positive moving content toward the trailing edge.
    func updateInteraction(delta: CGFloat, timestamp: TimeInterval) {
        guard isInteracting else { return }
        rawOffset += delta

        // Dragging a whole page-width carries straight on into the page after.
        while rawOffset <= -pageWidth, let next = neighbor(of: current, step: 1) {
            current = next
            rawOffset += pageWidth
        }
        while rawOffset >= pageWidth, let previous = neighbor(of: current, step: -1) {
            current = previous
            rawOffset -= pageWidth
        }
        applyRawOffset()
        updateLandingHaptic()

        velocitySamples.append((timestamp, delta))
        velocitySamples.removeAll { timestamp - $0.time > 0.1 }

        updateEasterEgg()
    }

    func endInteraction(timestamp: TimeInterval) {
        guard isInteracting else { return }
        isInteracting = false
        let velocity = releaseVelocity(at: timestamp)

        guard incoming != nil, offset != 0 else {
            // Rubber-banded (or never moved): spring home. The finger's speed
            // is in unresisted points, so damp it to match the band.
            animate(to: 0, velocity: velocity * 0.35, spring: SettingsMetrics.pageSettleSpring)
            return
        }

        let direction: CGFloat = offset < 0 ? -1 : 1
        let towardIncoming = velocity * direction
        // Where a free-coasting page would come to rest — the same projection
        // UIKit uses to decide paging, so a short quick flick still commits.
        let projected = offset + velocity * 0.2
        var commit = projected * direction > pageWidth * 0.5
            || (towardIncoming > 550 && abs(offset) > 6)
        // Flicking back toward the current page always cancels.
        if towardIncoming < -150 { commit = false }

        // A flick can land somewhere other than where the fingers left it
        // (committing short of halfway, or cancelling past it); confirm that
        // too. The `.ended` event arrives as the fingers lift, so this may
        // only just register on the trackpad.
        let landing = commit ? incoming : current
        if let landing, landing != hapticLandingTab {
            SettingsHaptics.pageChanged()
        }
        hapticLandingTab = nil

        animate(
            to: commit ? direction * pageWidth : 0,
            velocity: velocity,
            spring: SettingsMetrics.pageSettleSpring
        )
    }

    // MARK: - Easter egg

    /// Pulling past General (or past the last tab, mirrored) winds the
    /// easter egg up: haptic ticks
    /// that come faster and land harder the further the fingers go, then —
    /// once they've gone far enough — a release that lets go of the page on
    /// its own, mid-swipe, and spits out the icons.
    private func updateEasterEgg() {
        guard let edge = easterEggEdge(forOffset: rawOffset), easterEggPullDistance > 0 else {
            easterEggTicksPlayed = 0
            return
        }
        // Measured on the finger's raw travel, not the rubber-banded page,
        // so the ramp keeps pace with the hand even as the band stiffens.
        let pull = abs(rawOffset) / easterEggPullDistance
        if pull >= 1 {
            releaseEasterEgg(from: edge)
            return
        }

        // Tick k sits at (k/N)^0.55 of the pull: sparse at first, bunching
        // up toward the release so it feels like it's revving.
        let count = SettingsMetrics.easterEggHapticTicks
        let ticks = Int(pow(pull, 1 / 0.55) * CGFloat(count))
        if ticks > easterEggTicksPlayed {
            SettingsHaptics.easterEggCharging(level: CGFloat(ticks) / CGFloat(count))
        }
        // Backing off un-plays ticks, so pulling out again replays them.
        easterEggTicksPlayed = ticks
    }

    private func releaseEasterEgg(from edge: HorizontalEdge) {
        // Ends the interaction outright: further events from this same
        // swipe are swallowed but ignored until the fingers lift.
        isInteracting = false
        easterEggTicksPlayed = 0
        hapticLandingTab = nil
        lastEasterEggEdge = edge
        easterEggReleases += 1
        SettingsHaptics.easterEggReleased()
        // Snaps back hard, as if the band was let go of.
        animate(to: 0, velocity: offset > 0 ? -1400 : 1400, spring: SettingsMetrics.pageSettleSpring)
    }

    // MARK: - Private helpers

    /// Clicks the trackpad whenever the page a release would land on
    /// changes — crossing the halfway snap point in either direction —
    /// like a detent. It has to happen mid-drag: Force Touch trackpads only
    /// play haptics while a finger is touching them. Dragging a full page
    /// width hands `current` over without changing the landing page, so it
    /// doesn't double-fire there.
    private func updateLandingHaptic() {
        let landing = dominantTab
        guard landing != hapticLandingTab else { return }
        hapticLandingTab = landing
        SettingsHaptics.pageChanged()
    }

    private func applyRawOffset() {
        guard rawOffset != 0 else {
            offset = 0
            incoming = nil
            return
        }
        if let neighbor = neighbor(of: current, step: rawOffset < 0 ? 1 : -1) {
            incoming = neighbor
            offset = rawOffset
        } else {
            incoming = nil
            offset = rubberBand(rawOffset)
        }
    }

    private func releaseVelocity(at timestamp: TimeInterval) -> CGFloat {
        // Fingers that paused before lifting carry no momentum.
        guard let first = velocitySamples.first, let last = velocitySamples.last,
              timestamp - last.time < 0.06
        else { return 0 }
        let span = max(last.time - first.time, 1.0 / 120)
        let distance = velocitySamples.dropFirst().reduce(0) { $0 + $1.delta }
        let velocity = velocitySamples.count > 1 ? distance / span : first.delta * 120
        return max(-5000, min(5000, velocity))
    }

    /// Apple's scroll-view rubber band: resistance grows the further it's pulled.
    private func rubberBand(_ x: CGFloat) -> CGFloat {
        let d = pageWidth, c: CGFloat = 0.55
        let magnitude = (1 - 1 / (abs(x) * c / d + 1)) * d
        return x < 0 ? -magnitude : magnitude
    }

    private func inverseRubberBand(_ f: CGFloat) -> CGFloat {
        let d = pageWidth, c: CGFloat = 0.55
        let magnitude = min(abs(f), d * 0.95)
        let x = magnitude * d / (c * (d - magnitude))
        return f < 0 ? -x : x
    }

    private func collapseToDominantPage() {
        let dominant = dominantTab
        stopSpring()
        current = dominant
        incoming = nil
        offset = 0
        rawOffset = 0
    }

    private func index(of tab: SettingsTab) -> Int? {
        tabs.firstIndex(of: tab)
    }

    private func neighbor(of tab: SettingsTab, step: Int) -> SettingsTab? {
        guard let i = index(of: tab), tabs.indices.contains(i + step) else { return nil }
        return tabs[i + step]
    }

    private func isAdjacent(_ tab: SettingsTab) -> Bool {
        guard let a = index(of: current), let b = index(of: tab) else { return false }
        return abs(a - b) == 1
    }

    // MARK: - Spring driver

    private func animate(to target: CGFloat, velocity: CGFloat, spring: PagerSpring) {
        springTarget = target
        springVelocity = velocity
        self.spring = spring

        guard let hostView, hostView.window != nil else {
            offset = target
            finishSpring()
            return
        }
        if displayLink == nil {
            let link = hostView.displayLink(target: self, selector: #selector(step(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            lastFrameTime = nil
        }
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let dt = min(lastFrameTime.map { now - $0 } ?? (link.targetTimestamp - link.timestamp), 1.0 / 30)
        lastFrameTime = now
        guard dt > 0 else { return }

        let stiffness = pow(2 * .pi / spring.response, 2)
        let damping = 4 * .pi * spring.dampingRatio / spring.response
        var x = Double(offset - springTarget)
        var v = Double(springVelocity)
        // Fixed small substeps keep the integration stable on any refresh rate.
        var remaining = dt
        while remaining > 0 {
            let h = min(remaining, 1.0 / 480)
            let a = -stiffness * x - damping * v
            v += a * h
            x += v * h
            remaining -= h
        }

        if abs(x) < 0.25, abs(v) < 4 {
            offset = springTarget
            finishSpring()
        } else {
            offset = springTarget + CGFloat(x)
            springVelocity = CGFloat(v)
        }
    }

    private func finishSpring() {
        stopSpring()
        if springTarget != 0, let incoming {
            current = incoming
        }
        incoming = nil
        offset = 0
        rawOffset = 0
    }

    private func stopSpring() {
        displayLink?.invalidate()
        displayLink = nil
        lastFrameTime = nil
        springVelocity = 0
    }
}

// MARK: - Stage

/// Hosts the settled page, plus the incoming one mid-transition. The
/// outgoing page tracks the finger 1:1 and stays crisp on top; the incoming
/// page travels a little less than a full page width, so it starts tucked
/// beneath the outgoing page's edge, and fades/blurs in from nothing with its
/// facing edge feathered so the overlap reads as one soft hand-off.
struct SettingsPagerStage<Page: View>: View {
    let model: SettingsPagerModel
    @ViewBuilder let page: (SettingsTab) -> Page

    var body: some View {
        let width = model.pageWidth
        let current = model.current
        let incoming = model.incoming
        let progress = model.progress
        let edge = model.incomingEdge
        let dominant = model.dominantTab
        let tabs = [current] + (incoming.map { [$0] } ?? [])

        ZStack(alignment: .topLeading) {
            ForEach(tabs, id: \.self) { tab in
                let isIncoming = tab == incoming
                page(tab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .modifier(
                        isIncoming
                            ? PagerPageStyle.incoming(progress: progress, edge: edge, width: width)
                            : PagerPageStyle.current(offset: model.offset)
                    )
                    .zIndex(isIncoming ? 0 : 1)
                    .allowsHitTesting(tab == dominant)
                    // Only the dominant page may publish into the shared header.
                    .transformPreference(HeaderTrailingActionKey.self) { value in
                        if tab != dominant { value = nil }
                    }
                    // …and only it may put up a popup (see SettingsPopup).
                    .transformPreference(SettingsPopupKey.self) { value in
                        if tab != dominant { value = nil }
                    }
                    .transformPreference(SettingsPopupActiveKey.self) { value in
                        if tab != dominant { value = false }
                    }
                    .accessibilityHidden(tab != dominant)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { newWidth in
            model.pageWidth = newWidth
        }
    }
}

private struct PagerPageStyle: ViewModifier {
    var offsetX: CGFloat
    var opacity: Double
    var blur: CGFloat
    /// Feathered width along the leading/trailing edge, in points.
    var leadingFade: CGFloat
    var trailingFade: CGFloat

    static func current(offset: CGFloat) -> PagerPageStyle {
        PagerPageStyle(offsetX: offset, opacity: 1, blur: 0, leadingFade: 0, trailingFade: 0)
    }

    static func incoming(progress: CGFloat, edge: CGFloat, width: CGFloat) -> PagerPageStyle {
        let p = max(0, progress)
        let remaining = max(0, 1 - p)
        let travel = max(0, width - SettingsMetrics.pageSwipeOverlap)
        // Ease-in so the page stays a ghost for the first stretch of the
        // swipe and resolves as it takes over.
        let reveal = min(1, p / 0.92)
        let opacity = Double(pow(reveal, 1.6))
        // Ease-out on the feather so it lingers until late in the swipe.
        let fade = SettingsMetrics.pageSwipeIncomingFade * (1 - pow(min(1, p), 0.8))
        return PagerPageStyle(
            offsetX: edge * remaining * travel,
            opacity: opacity,
            blur: SettingsMetrics.pageSwipeIncomingBlur * pow(remaining, 1.3),
            leadingFade: edge > 0 ? fade : 0,
            trailingFade: edge < 0 ? fade : 0
        )
    }

    func body(content: Content) -> some View {
        content
            .mask { EdgeFeatherMask(leading: leadingFade, trailing: trailingFade) }
            .blur(radius: blur)
            .opacity(opacity)
            .offset(x: offsetX)
    }
}

private struct EdgeFeatherMask: View {
    var leading: CGFloat
    var trailing: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            if leading <= 0.5, trailing <= 0.5 {
                Rectangle()
            } else {
                LinearGradient(stops: stops(width: width), startPoint: .leading, endPoint: .trailing)
            }
        }
    }

    /// A side with no feather gets no clear stop at all, so it can't leave a
    /// hairline seam at that edge.
    private func stops(width: CGFloat) -> [Gradient.Stop] {
        var stops: [Gradient.Stop] = []
        if leading > 0.5 {
            stops.append(.init(color: .clear, location: 0))
            stops.append(.init(color: .black, location: min(leading / width, 0.5)))
        } else {
            stops.append(.init(color: .black, location: 0))
        }
        if trailing > 0.5 {
            stops.append(.init(color: .black, location: 1 - min(trailing / width, 0.5)))
            stops.append(.init(color: .clear, location: 1))
        } else {
            stops.append(.init(color: .black, location: 1))
        }
        return stops
    }
}

// MARK: - Trackpad recognizer

/// Watches this window's trackpad scrolls. A gesture is axis-locked on its
/// first few points: vertical ones pass through untouched to the page's
/// scroll view; horizontal ones are swallowed (including their momentum
/// tail) and drive the pager 1:1 with the fingers.
struct SettingsPagerGestureRecognizer: NSViewRepresentable {
    let model: SettingsPagerModel

    func makeNSView(context: Context) -> PagerGestureView {
        PagerGestureView(model: model)
    }

    func updateNSView(_ view: PagerGestureView, context: Context) {
        view.model = model
        view.installEventMonitorIfNeeded()
    }
}

final class PagerGestureView: NSView {
    private enum Axis { case undecided, horizontal, vertical }

    var model: SettingsPagerModel
    private var eventMonitor: Any?
    private var axis: Axis = .undecided
    private var pendingX: CGFloat = 0
    private var pendingY: CGFloat = 0
    /// Momentum events arrive after `.ended`; they belong to whichever axis
    /// the gesture locked to.
    private var swallowMomentum = false

    /// Distance before the axis is decided — small enough to feel immediate,
    /// large enough that the first noisy event can't misjudge a scroll.
    private let axisLockDistance: CGFloat = 5

    init(model: SettingsPagerModel) {
        self.model = model
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { model.attach(hostView: self) }
        installEventMonitorIfNeeded()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func installEventMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window, event.hasPreciseScrollingDeltas else {
                return event
            }
            return self.handle(event)
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        // A popup is up: leave every scroll to whatever's under the pointer.
        if model.isLocked, axis != .horizontal { return event }
        if !event.momentumPhase.isEmpty {
            return swallowMomentum ? nil : event
        }

        // Content follows the fingers whichever scroll direction is set.
        let dx = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX

        switch event.phase {
        case .began:
            if axis == .horizontal { model.endInteraction(timestamp: event.timestamp) }
            axis = .undecided
            pendingX = 0
            pendingY = 0
            swallowMomentum = false
            return decide(event, dx: dx)

        case .changed:
            switch axis {
            case .undecided:
                return decide(event, dx: dx)
            case .horizontal:
                model.updateInteraction(delta: dx, timestamp: event.timestamp)
                return nil
            case .vertical:
                return event
            }

        case .ended, .cancelled:
            let wasHorizontal = axis == .horizontal
            axis = .undecided
            if wasHorizontal {
                // `.ended` usually carries no delta; recording a zero sample
                // would hide a pause before lift-off from the velocity check.
                if dx != 0 { model.updateInteraction(delta: dx, timestamp: event.timestamp) }
                model.endInteraction(timestamp: event.timestamp)
                swallowMomentum = true
                return nil
            }
            return event

        default:
            return event
        }
    }

    private func decide(_ event: NSEvent, dx: CGFloat) -> NSEvent? {
        pendingX += dx
        pendingY += event.scrollingDeltaY
        guard hypot(pendingX, pendingY) >= axisLockDistance else { return event }

        if abs(pendingX) > abs(pendingY) * 1.15 {
            axis = .horizontal
            model.beginInteraction()
            model.updateInteraction(delta: pendingX, timestamp: event.timestamp)
            return nil
        }
        axis = .vertical
        return event
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }
}

// MARK: - Haptics

/// Trackpad haptics for page swipes. AppKit offers only three patterns, all
/// fairly light on their own; `.levelChange` is the firmest, and two of them
/// fired a beat apart fuse into one solid, unmistakable "thunk" rather than
/// reading as a double click.
enum SettingsHaptics {
    /// Gap between the two pulses — short enough to feel like one event.
    private static let secondPulseDelay: TimeInterval = 0.03

    static func pageChanged() {
        let performer = NSHapticFeedbackManager.defaultPerformer
        performer.perform(.levelChange, performanceTime: .now)
        DispatchQueue.main.asyncAfter(deadline: .now() + secondPulseDelay) {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
    }

    /// One tick of the easter egg's wind-up; `level` 0…1 is how close to
    /// release. Steps up through all three patterns as it climbs, and
    /// doubles up near the top so the last stretch feels like it's straining.
    static func easterEggCharging(level: CGFloat) {
        let performer = NSHapticFeedbackManager.defaultPerformer
        switch level {
        case ..<0.35:
            performer.perform(.alignment, performanceTime: .now)
        case ..<0.65:
            performer.perform(.generic, performanceTime: .now)
        case ..<0.85:
            performer.perform(.levelChange, performanceTime: .now)
        default:
            pageChanged()
        }
    }

    /// The release: a rapid rattle of the firmest pattern, felt as one big
    /// "pop" — the strongest thing the trackpad can do.
    static func easterEggReleased() {
        for (index, delay) in [0, 0.025, 0.05, 0.08, 0.12].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                NSHapticFeedbackManager.defaultPerformer.perform(
                    index.isMultiple(of: 2) ? .levelChange : .generic,
                    performanceTime: .now
                )
            }
        }
    }
}
