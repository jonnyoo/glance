//
//  IntroSweepWindowController.swift
//  glance
//
//  Owns the full-screen, click-through panel the intro's one-time light sweep plays in;
//  kept separate from NotchOverlay so the notch panel always composites on top of it.
//

import AppKit
import SwiftUI

@MainActor
final class IntroSweepWindowController {
    private var window: NSPanel?
    private var dismissTask: Task<Void, Never>?

    /// Light pouring out of the notch (`IntroNotchSweep`), played once, then torn down on a
    /// timer — `dismiss()` only matters if onboarding ends before that.
    func presentIntroSweep() {
        dismissTask?.cancel()
        dismissTask = nil
        tearDownWindow()

        guard let screen = NotchGeometry.preferredScreen() else { return }

        let hostingView = NSHostingView(rootView: IntroNotchSweep())
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: screen.frame.size)

        let window = makePanel(on: screen, contentView: hostingView)
        window.orderFrontRegardless()
        self.window = window

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(OnboardingMetrics.introSweepAutoDismissDelay))
            guard let self, !Task.isCancelled else { return }
            self.tearDownWindow()
            self.dismissTask = nil
        }
    }

    /// Shared panel setup; callers must set `sizingOptions = []` and an explicit `frame`
    /// on the hosting view first — near-empty SwiftUI roots report zero intrinsic size,
    /// which collapses the window if left to size to it.
    private func makePanel(on screen: NSScreen, contentView: NSView) -> NSPanel {
        let window = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovable = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        // One below NotchWindow's `.mainMenu + 3` so the notch panel reads on top.
        window.level = .mainMenu + 2
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = contentView
        window.setFrame(screen.frame, display: true)
        return window
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        tearDownWindow()
    }

    private func tearDownWindow() {
        window?.orderOut(nil)
        window = nil
    }
}
