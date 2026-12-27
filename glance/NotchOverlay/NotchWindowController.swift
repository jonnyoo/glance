//
//  NotchWindowController.swift
//  glance
//
//  Owns the notch overlay window's lifecycle: creation, positioning, show/hide,
//  and SkyLight lock-screen delegation. Knows nothing about face recognition,
//  animation phases, or video playback — NotchOverlayController drives this.
//

import AppKit

@MainActor
final class NotchWindowController {
    private var window: NotchWindow?
    private var isSkyLightDelegated = false

    /// What the overlay controller asked for via `setInteractive(_:)`.
    private var wantsInteractive = false
    /// The visible panel's frame inside the window, in the hosting view's
    /// top-down coordinates — reported by `NotchOverlayView`.
    private var interactiveContentRect: CGRect?
    /// Re-checks the cursor while `wantsInteractive` when SkyLight event-shape is unavailable.
    private var cursorPollTimer: Timer?
    /// Tracks the last SkyLight event-shape rect applied to `window` to avoid redundant IPC.
    private var hasCustomEventShape = false
    private var lastEventShapeRect: CGRect?

    /// Slack around the visible panel before clicks pass through — keeps a
    /// click on the very edge of the shape (or mid hover-bump) from missing.
    private static let interactiveRectOutset: CGFloat = 6

    /// The SwiftUI content to host — set once by NotchOverlayController.
    var contentView: NSView? {
        didSet { window?.contentView = contentView }
    }

    /// Fired on display changes so the overlay controller can re-read `currentGeometry` —
    /// plugging in a notched display can change the panel's shape, not just its width.
    var onScreenParametersChanged: (@MainActor () -> Void)?

    init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Creates the window (once), positions and orders it front. If the screen is
    /// actually locked, also delegates it into the SkyLight space — see NotchSkyLight.swift.
    func show() {
        let window = windowIfNeeded()
        reposition(window)
        window.orderFrontRegardless()

        if LockMonitor.isScreenActuallyLocked(), let skyLight = NotchSkyLight.shared {
            skyLight.delegate(window)
            isSkyLightDelegated = true
        }
        updateCursorPolling()
    }

    /// Forces layout/composite now instead of waiting for the next display cycle —
    /// see `NotchOverlayController.primeWindowIfNeeded`.
    func displaySynchronously() {
        guard let window else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func hide() {
        guard let window else { return }
        if isSkyLightDelegated, let skyLight = NotchSkyLight.shared {
            skyLight.undelegate(window)
            isSkyLightDelegated = false
        }
        window.orderOut(nil)
        updateCursorPolling()
    }

    /// `key: true` additionally makes the panel key — needed only for onboarding's
    /// password field to receive keystrokes.
    func setInteractive(_ interactive: Bool, key: Bool = false) {
        wantsInteractive = interactive
        window?.acceptsKey = interactive
        updateCursorPolling()
        guard interactive, key, let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// Forwarded from `NotchOverlayView` every time the visible panel's frame changes.
    func setInteractiveContentRect(_ rect: CGRect?) {
        interactiveContentRect = rect
        updateMousePassthrough()
    }

    var currentGeometry: NotchGeometry {
        NotchGeometry.preferredScreen().map(NotchGeometry.forScreen) ?? NotchGeometry.forMainScreen()
    }

    // MARK: - Click-through outside the visible panel

    private func clearEventShapeIfNeeded(_ window: NSWindow) {
        guard hasCustomEventShape else { return }
        _ = NotchSkyLight.shared?.setEventShape(window, rect: nil)
        hasCustomEventShape = false
        lastEventShapeRect = nil
    }

    /// The window's fixed frame is sized for the largest thing it ever shows
    /// (e.g. onboarding's `.enroll` step, plus shadow margin), and `ignoresMouseEvents`
    /// applies to that whole frame — macOS picks which window gets a click from
    /// its frame, not from what's drawn, so a transparent margin still swallows
    /// clicks.
    ///
    /// Prefer SkyLight's per-window event shape (`SLSSetWindowEventShape`) so
    /// WindowServer routes clicks/direct touch taps inside the visible panel on
    /// the very first tap (without requiring cursor hover first) while letting
    /// clicks outside the panel pass straight through. Fall back to 60 Hz cursor
    /// polling only if SkyLight event-shape is unavailable.
    private func updateMousePassthrough() {
        guard let window else { return }
        guard wantsInteractive else {
            window.ignoresMouseEvents = true
            return
        }
        // Lock screen keeps the original whole-window behaviour: nothing there sits
        // under the notch to click, and hover-to-retry must not regress.
        if isSkyLightDelegated {
            clearEventShapeIfNeeded(window)
            window.ignoresMouseEvents = false
            return
        }
        guard let rect = interactiveContentRect else {
            window.ignoresMouseEvents = true
            return
        }
        let padded = rect
            .insetBy(dx: -Self.interactiveRectOutset, dy: -Self.interactiveRectOutset)
            .intersection(CGRect(origin: .zero, size: window.frame.size))
            .integral
        guard !padded.isEmpty else {
            window.ignoresMouseEvents = true
            return
        }
        if let skyLight = NotchSkyLight.shared, skyLight.supportsEventShape {
            if !hasCustomEventShape || lastEventShapeRect != padded {
                if skyLight.setEventShape(window, rect: padded) {
                    hasCustomEventShape = true
                    lastEventShapeRect = padded
                } else {
                    clearEventShapeIfNeeded(window)
                }
            }
            if hasCustomEventShape {
                window.ignoresMouseEvents = false
                return
            }
        }
        clearEventShapeIfNeeded(window)
        guard let hostView = window.contentView else {
            window.ignoresMouseEvents = false
            return
        }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let local = hostView.convert(windowPoint, from: nil)
        // `rect` is top-down (SwiftUI); normalise the AppKit point to match.
        let topDown = CGPoint(x: local.x, y: hostView.isFlipped ? local.y : hostView.bounds.height - local.y)
        let isOverPanel = padded.contains(topDown)
        if window.ignoresMouseEvents == isOverPanel {
            window.ignoresMouseEvents = !isOverPanel
        }
    }

    /// Polls only when SkyLight event-shape is unavailable: a window ignoring mouse
    /// events receives no mouse-moved events, and a global event monitor doesn't fire
    /// for movement over this app's own windows.
    private func updateCursorPolling() {
        let usesEventShape = NotchSkyLight.shared?.supportsEventShape ?? false
        let shouldPoll = wantsInteractive && (window?.isVisible ?? false) && !isSkyLightDelegated && !usesEventShape
        if shouldPoll, cursorPollTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMousePassthrough() }
            }
            RunLoop.main.add(timer, forMode: .common)
            cursorPollTimer = timer
        } else if !shouldPoll {
            cursorPollTimer?.invalidate()
            cursorPollTimer = nil
        }
        updateMousePassthrough()
    }

    private func windowIfNeeded() -> NotchWindow {
        if let window { return window }
        // Never resized afterward (see NotchWindow.swift), so a style change
        // mid-session keeps whatever margin it was created with.
        let size = NotchGeometry.windowSize(for: currentGeometry.style)
        let rect = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        let newWindow = NotchWindow(contentRect: rect)
        // The panel's own SwiftUI animation has already reached its closed notch
        // size before this window is ordered out. Do not add AppKit's separate
        // blur/fade transition at that point — revealing the hardware notch must
        // be instantaneous.
        newWindow.animationBehavior = .none
        newWindow.contentView = contentView
        window = newWindow
        return newWindow
    }

    private func reposition(_ window: NotchWindow) {
        guard let screen = NotchGeometry.preferredScreen() else { return }
        let screenFrame = screen.frame
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(
            x: screenFrame.midX - size.width / 2,
            y: screenFrame.maxY - size.height
        ))
    }

    @objc private func screenParametersChanged() {
        onScreenParametersChanged?()
        guard let window, window.isVisible else { return }
        reposition(window)
    }
}
