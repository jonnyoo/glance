//
//  glanceApp.swift
//  glance
//
//  Created by Jonathan Zhou on 2026-07-21.
//

import SwiftUI
import UserNotifications

@main
struct glanceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    /// Only reliable way to reopen a `Window` scene once its `NSWindow` has fully closed.
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        settingsWindow
    }

    /// Suppressed so Settings doesn't appear on launch/restore. `openWindow` is captured here, not in `onAppear`, since the
    /// window may never have appeared before the menu bar needs to open it.
    private var settingsWindow: some Scene {
        let open = openWindow
        let delegate = appDelegate
        DispatchQueue.main.async {
            delegate.bindOpenWindowAction { open(id: "settings") }
        }
        return Window("Glance Settings", id: "settings") {
            SettingsWindowView(environment: appDelegate.environment)
                .onAppear {
                    delegate.bindOpenWindowAction { open(id: "settings") }
                }
        }
        // Deliberately no `.windowResizability(.contentSize)`: it kept re-deriving the window size from the titlebar band,
        // growing the window whenever that band's height changed. Size is set once by WindowConfiguringView instead.
        //
        // Creates the window at its final size from the start. WindowConfiguringView only applies the size a runloop after
        // the window first draws, so without this the first frame showed SwiftUI's own guess (much wider, much shorter).
        .defaultSize(SettingsMetrics.windowSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    /// Owns the long-lived controllers so every Settings page and the menu bar's session row share the same instances instead of
    /// each spinning up its own camera/lock-monitor (see AppEnvironment.swift). Lives here rather than as `@State` because
    /// `@NSApplicationDelegateAdaptor` constructs this delegate before the scene body runs, so it's always safe to read.
    let environment = AppEnvironment()

    /// Kept alive for the app's lifetime — a local variable would vanish (and the icon with it) once `applicationDidFinishLaunching` returns.
    private var statusItem: NSStatusItem?
    /// Keeps the menu bar dot in step with the session locking/unlocking.
    private var sessionChangeObserver: NSObjectProtocol?
    /// Non-clickable "Glance is on/off" line. Kept separate from the action row below it so a row's text is never both the
    /// current state and the thing clicking it would change.
    private var sessionStatusMenuItem: NSMenuItem?
    /// Held so `menuNeedsUpdate` can refresh this row in place rather than rebuilding the whole menu.
    private var sessionMenuItem: NSMenuItem?
    /// Hidden unless a permission is missing — see `updateStatusItemForPermissions`.
    private var permissionMenuItem: NSMenuItem?
    /// Bridges SwiftUI's `openWindow(\.settings)` action in from `glanceApp.body`, since this plain `NSObject` has no
    /// `@Environment` of its own. Bound from the scene body (not `onAppear`) so it's ready before Settings has ever shown —
    /// `NSApp.windows` stops containing the window once fully closed, so only `openWindow(id:)` can reliably re-create it.
    var openSettingsWindowAction: (() -> Void)?

    /// Reassigned on every scene rebuild so the (cheap) action never goes stale.
    func bindOpenWindowAction(_ action: @escaping () -> Void) {
        openSettingsWindowAction = action
    }

    /// Guards `environment.updater.start()` against running twice — reachable from two call sites, and Sparkle doesn't promise
    /// starting an already-started `SPUUpdater` is a safe no-op.
    private var hasStartedUpdater = false

    /// Accessory before the Dock binds this launch to a persistent tile — starting `.regular` made the pinned icon bounce and
    /// get replaced by a Recents tile the moment the Dock icon was later hidden/shown.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        GlanceSettings.shared.bindMenuBarVisibility { [weak self] isVisible in
            self?.setMenuBarVisibility(isVisible)
        }

        // SwiftUI can flip the app back to `.regular` while installing scenes even with `.suppressed`; re-assert accessory.
        NSApp.setActivationPolicy(.accessory)

        environment.permissionMonitor.onMissingChanged = { [weak self] in
            self?.updateStatusItemForPermissions()
        }
        environment.permissionMonitor.start()

        UNUserNotificationCenter.current().delegate = self

        // Posted from whichever thread locked/unlocked the session (manual, auto-lock, screen lock), hence `queue: .main`.
        sessionChangeObserver = NotificationCenter.default.addObserver(
            forName: .secureCredentialSessionDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateStatusItemForPermissions()
                self?.updateSessionMenuItem()
                // The "turned off" notice is stale the moment Glance is back on.
                if SecureCredentialManager.isSessionUnlocked {
                    UNUserNotificationCenter.current()
                        .removeDeliveredNotifications(withIdentifiers: [SessionAutoLocker.noticeIdentifier])
                }
            }
        }

        // `object: nil` deliberately — the Settings window may not exist yet (SwiftUI creates scene content lazily), and this
        // still matches it by identity in the handler below once it does close.
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification, object: nil
        )

        // Deferred until onboarding is done — Sparkle's own "Check for updates automatically?" consent alert fires the moment
        // it starts on a fresh install, and starting unconditionally here used to pop it mid-onboarding.
        if GlanceSettings.shared.hasCompletedOnboarding {
            if GlanceSettings.shared.hasAcknowledgedSecurityNotice {
                startUpdaterIfNeeded()
                promptToUnlockSessionAtLaunch()
            } else {
                // Upgraded from a version before the notice existed — show it once, standalone.
                presentPostUpdateSecurityNotice()
            }
        } else {
            presentOnboardingGate()
        }
    }

    /// Creates or removes the status item without changing whether the app is
    /// running. This is deliberately separate from the Dock activation policy.
    private func setMenuBarVisibility(_ isVisible: Bool) {
        if isVisible {
            installStatusItemIfNeeded()
        } else if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
            sessionMenuItem = nil
            sessionStatusMenuItem = nil
            permissionMenuItem = nil
        }
    }

    private func installStatusItemIfNeeded() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        // Refreshes `sessionMenuItem` right before the menu displays — see `menuNeedsUpdate` below.
        menu.delegate = self

        // Only visible while a permission is missing; sits above the session row so the problem is the first thing seen.
        let permissionItem = NSMenuItem(title: "", action: #selector(openSettingsWindow), keyEquivalent: "")
        permissionItem.target = self
        permissionItem.isHidden = true
        menu.addItem(permissionItem)
        permissionMenuItem = permissionItem

        // Custom view, not a title/image: AppKit greys out disabled rows (ignoring our colours) and didn't draw item images here.
        let statusRow = NSMenuItem()
        statusRow.view = SessionStatusRowView()
        menu.addItem(statusRow)
        sessionStatusMenuItem = statusRow

        let sessionItem = NSMenuItem(title: "", action: #selector(toggleSession), keyEquivalent: "")
        sessionItem.target = self
        menu.addItem(sessionItem)
        sessionMenuItem = sessionItem

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.image = NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: nil)
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item

        updateSessionMenuItem()
        updateStatusItemForPermissions()
    }

    /// Plain mark normally; with a red dot (bottom right) while the session is locked (glance is effectively off) or
    /// Camera/Accessibility is missing. A missing permission also gets a tooltip and a menu row.
    private func updateStatusItemForPermissions() {
        guard let statusItem else { return }
        let missing = environment.permissionMonitor.missing
        let hasProblem = !missing.isEmpty
        let isLocked = !SecureCredentialManager.isSessionUnlocked
        statusItem.button?.image = Self.menuBarIcon(withErrorBadge: hasProblem || isLocked)
        statusItem.button?.toolTip = hasProblem ? Self.permissionSummary(missing) : (isLocked ? "glance is locked" : nil)

        permissionMenuItem?.isHidden = !hasProblem
        if hasProblem {
            permissionMenuItem?.title = Self.permissionSummary(missing) + " — Fix in Settings"
            permissionMenuItem?.image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: "Permission missing"
            )
        }
    }

    private static func permissionSummary(_ missing: [GlancePermission]) -> String {
        let names = missing.map { $0 == .camera ? "Camera" : "Accessibility" }
        return "glance needs " + names.joined(separator: " and ") + " access"
    }

    /// Custom mark, not an SF Symbol. A single-scale vector asset reports its design size with no scaling metadata, so left
    /// unset it renders ~10x too large; sized to the standard menu bar glyph height, width following the asset's aspect ratio.
    private static func menuBarIcon(withErrorBadge showsBadge: Bool) -> NSImage? {
        guard let base = NSImage(named: "MenuBarIcon") else { return nil }
        var size = base.size
        if size.height > 0 {
            let menuBarHeight: CGFloat = 16
            size = NSSize(width: menuBarHeight * size.width / size.height, height: menuBarHeight)
        }
        guard showsBadge else {
            let icon = base.copy() as? NSImage ?? base
            icon.size = size
            icon.isTemplate = true // lets the menu bar tint it for light/dark/wallpaper
            return icon
        }
        // A badge needs colour, which a template image can't carry, so draw the mark ourselves. The handler re-runs on each
        // draw, so `labelColor` still follows the current menu bar appearance.
        let canvas = NSSize(width: size.width + 3, height: size.height)
        let icon = NSImage(size: canvas, flipped: false) { rect in
            let glyphRect = NSRect(x: 0, y: 0, width: size.width, height: size.height)
            base.draw(in: glyphRect)
            NSColor.labelColor.set()
            glyphRect.fill(using: .sourceAtop)

            let dot: CGFloat = 7
            let dotRect = NSRect(x: rect.maxX - dot, y: rect.minY, width: dot, height: dot) // bottom right
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        icon.isTemplate = false
        return icon
    }

    /// First-run gate: onboarding lives entirely in the notch, so this stays accessory. Called once at launch if onboarding
    /// isn't done, and again from `revealSettingsWindow()` if the user reaches Settings mid-flow. Closing any main window here
    /// is defense in depth against SwiftUI's `.suppressed` scene timing not being guaranteed.
    private func presentOnboardingGate() {
        for window in NSApp.windows where window.canBecomeMain {
            window.close()
        }
        NSApp.setActivationPolicy(.accessory)
        OnboardingController.startFlow(
            resumingAt: GlanceSettings.shared.onboardingResumeStep,
            onFirstRunComplete: { [weak self] in
                // First time Settings should appear, which also brings the Dock icon back.
                self?.revealSettingsWindow()
                self?.startUpdaterIfNeeded()
            }
        )
    }

    /// One-time catch-up for users who completed onboarding before the security-notice step
    /// existed
    private func presentPostUpdateSecurityNotice() {
        for window in NSApp.windows where window.canBecomeMain {
            window.close()
        }
        NSApp.setActivationPolicy(.accessory)
        guard NotchOverlayController.shared.phase != .onboarding else { return }
        OnboardingController.startPostUpdateNotice { [weak self] in
            self?.startUpdaterIfNeeded()
            self?.promptToUnlockSessionAtLaunch()
        }
    }

    /// The session key lives only in memory, so every launch (including launch at login after a restart) starts locked and
    /// Glance does nothing until the user authenticates. Asking right away spares them noticing it's off and finding the menu.
    /// Skipped when there's nothing to protect yet, so this can never mint a key; cancelling just leaves Glance off.
    private func promptToUnlockSessionAtLaunch() {
        guard !SecureCredentialManager.isSessionUnlocked, SecureCredentialManager.hasSessionEncryptedData else { return }
        Task { await environment.pocController.unlockSession() }
    }

    /// Reachable from launch (onboarding already done) or from first-run completion — `hasStartedUpdater` collapses both into "exactly once."
    private func startUpdaterIfNeeded() {
        guard !hasStartedUpdater else { return }
        hasStartedUpdater = true
        environment.updater.start()
    }

    /// Hides the Dock icon once no `canBecomeMain` window is left (`revealSettingsWindow()` brings it back) — excludes non-main
    /// windows like the lock-screen notch overlay, and backs off while Sparkle's update window is showing.
    @objc private func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow, closingWindow.canBecomeMain else { return }
        guard !environment.updater.isPresentingUpdateUI else { return }
        let stillOpen = NSApp.windows.contains { $0 !== closingWindow && $0.canBecomeMain && $0.isVisible }
        guard !stillOpen else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    /// Fires right before the menu opens — simpler than keeping an `NSMenuItem` reactively bound to `isSessionUnlocked`.
    func menuNeedsUpdate(_ menu: NSMenu) {
        environment.permissionMonitor.refresh()
        updateSessionMenuItem()
    }

    /// "Glance is on/off" is the status; the row below it is the verb. Phrased as on/off rather than "session locked/unlocked"
    /// because that's what people actually notice (it stops/starts working). Reads `SecureCredentialManager` directly —
    /// the source of truth — since some unlock paths bypass `POCController` and leave its flag stale.
    private func updateSessionMenuItem() {
        let isOn = SecureCredentialManager.isSessionUnlocked

        if let row = sessionStatusMenuItem {
            (row.view as? SessionStatusRowView)?.update(isOn: isOn)
            row.title = isOn ? "Glance is on" : "Glance is off" // not drawn; read by accessibility
        }

        if let row = sessionMenuItem {
            row.title = isOn ? "Turn Off" : "Turn On with Touch ID…"
            row.image = nil
        }
    }

    // MARK: - Auto-lock notice

    /// Accessory apps count as foreground, so without this the banner would be suppressed whenever Settings is frontmost.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner])
    }

    /// Clicking the notice goes straight to the Touch ID prompt.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let isAutoLockNotice = response.notification.request.identifier == SessionAutoLocker.noticeIdentifier
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                if isAutoLockNotice, !SecureCredentialManager.isSessionUnlocked { self?.toggleSession() }
            }
        }
        completionHandler()
    }

    /// Locking is immediate; unlocking prompts Touch ID, so this can't be a plain synchronous action for that branch.
    @objc private func toggleSession() {
        guard !isBlockedByPostUpdateNotice else {
            presentPostUpdateSecurityNotice()
            return
        }
        if SecureCredentialManager.isSessionUnlocked {
            environment.pocController.lockSession()
        } else {
            Task { await environment.pocController.unlockSession() }
        }
    }

    /// Keeps the process alive after the window closes so it can still react to the screen locking (e.g. for face unlock).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    /// Reopening the already-running app from Finder, Spotlight, or the Dock is
    /// an intentional request for Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        revealSettingsWindow()
        return false
    }

    /// Menu bar "Settings" — the only user-facing way to open the window after onboarding.
    @objc private func openSettingsWindow() {
        revealSettingsWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// True whenever an updated user hasn't acknowledged the post-update security notice yet.
    private var isBlockedByPostUpdateNotice: Bool {
        GlanceSettings.shared.hasCompletedOnboarding && !GlanceSettings.shared.hasAcknowledgedSecurityNotice
    }

    /// Restores the Dock icon before bringing the window forward — doing it after the window is already key can leave the icon
    /// out of sync. During onboarding this only ensures the notch flow is up; it doesn't open Settings or show a Dock icon.
    private func revealSettingsWindow() {
        if isBlockedByPostUpdateNotice {
            presentPostUpdateSecurityNotice()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard GlanceSettings.shared.hasCompletedOnboarding else {
            // Re-present rather than restart: a fresh startFlow() would throw away the in-session step already navigated to,
            // since it only knows the last step written to disk.
            if NotchOverlayController.shared.phase != .onboarding {
                presentOnboardingGate()
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        NSApp.setActivationPolicy(.regular)
        if let openSettingsWindowAction {
            openSettingsWindowAction()
        } else {
            // `body` hasn't run yet somehow — falls back to a direct walk, which only works if a window instance still exists.
            for window in NSApp.windows where window.canBecomeMain {
                window.makeKeyAndOrderFront(nil)
            }
        }
        // Coming from `.accessory` there's no user gesture to activate the app, so without this Settings appears inactive and
        // won't take focus until the user Cmd-Tabs away and back.
        makeSettingsKeyAndActive()
    }

    /// Two runloop hops: `openWindow(id:)` hasn't created the `NSWindow` on this turn, and `WindowConfiguringView` configures it
    /// on the next — waiting one extra cycle orders front after the window actually exists.
    private func makeSettingsKeyAndActive() {
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            self?.orderSettingsFront()
            DispatchQueue.main.async {
                self?.orderSettingsFront()
            }
        }
    }

    private func orderSettingsFront() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        }
    }
}

/// Non-interactive "● Glance is on/off" row for the menu bar menu.
private final class SessionStatusRowView: NSView {
    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 22))
        autoresizingMask = [.width]
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.frame = NSRect(x: 18, y: 7, width: 8, height: 8)
        label.font = .menuFont(ofSize: 0)
        label.textColor = .labelColor
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 30, y: (22 - label.frame.height) / 2)
        addSubview(dot)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(isOn: Bool) {
        dot.layer?.backgroundColor = (isOn ? NSColor.systemGreen : NSColor.systemRed).cgColor
        label.stringValue = isOn ? "Glance is on" : "Glance is off"
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 32, y: (22 - label.frame.height) / 2)
    }
}
