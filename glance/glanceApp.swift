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
    private var statusTilesMenuItem: NSMenuItem?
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
        environment.placesMonitor.onGateChanged = { [weak self] in
            self?.updateStatusItemForPermissions()
            self?.updateSessionMenuItem()
        }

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
                unlockSessionAtLaunch()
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
            statusTilesMenuItem = nil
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

        // Custom view, not a title/image: AppKit greys out disabled rows (ignoring our colours) and didn't draw item images
        // here. Two tiles — Glance on/off (click toggles, like the row below) and, while Places is on, where this Mac is.
        let tilesView = StatusTilesView()
        tilesView.onToggleSession = { [weak self] in self?.toggleSession() }
        let tilesRow = NSMenuItem()
        tilesRow.view = tilesView
        menu.addItem(tilesRow)
        statusTilesMenuItem = tilesRow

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

    /// Plain mark normally; struck through while the session is locked (Glance is off); a red dot (bottom right) while
    /// Camera/Accessibility is missing. A missing permission also gets a tooltip and a menu row.
    private func updateStatusItemForPermissions() {
        guard let statusItem else { return }
        let missing = environment.permissionMonitor.missing
        let hasProblem = !missing.isEmpty
        let isLocked = !SecureCredentialManager.isSessionUnlocked
        // A missing permission outranks everything — it's the thing the user needs to act on. Off comes next: the Places
        // arrow would be meaningless while Glance isn't running at all.
        let badge: MenuBarBadge
        if hasProblem {
            badge = .error
        } else if isLocked {
            badge = .off
        } else {
            switch environment.placesMonitor.gate {
            case .notRequired: badge = .none
            case .trusted: badge = .trustedPlace
            // Anything short of a confirmed match — unknown network, just woke, no Location access — is "not here".
            case .pending, .untrusted, .noPermission: badge = .awayFromTrustedPlace
            }
        }
        statusItem.button?.image = Self.menuBarIcon(badge: badge)
        // Paused by Places is expected, not a fault — tooltip only, no badge.
        let isPausedByPlaces = !environment.placesMonitor.allowsUnlock
        statusItem.button?.toolTip = hasProblem
            ? Self.permissionSummary(missing)
            : (isLocked ? "glance is locked" : (isPausedByPlaces ? "glance is paused — not at a trusted place" : nil))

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
    private static func menuBarIcon(badge: MenuBarBadge) -> NSImage? {
        guard let base = NSImage(named: "MenuBarIcon") else { return nil }
        var size = base.size
        if size.height > 0 {
            let menuBarHeight: CGFloat = 16
            size = NSSize(width: menuBarHeight * size.width / size.height, height: menuBarHeight)
        }
        switch badge {
        case .none:
            let icon = base.copy() as? NSImage ?? base
            icon.size = size
            icon.isTemplate = true // lets the menu bar tint it for light/dark/wallpaper
            return icon
        case .off:
            return crossedOutIcon(base: base, size: size)
        case .trustedPlace:
            return placesIcon(base: base, size: size, symbol: "location.fill")
        case .awayFromTrustedPlace:
            return placesIcon(base: base, size: size, symbol: "location.slash.fill")
        case .error:
            break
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

    /// The mark with a slash through it, like an SF Symbol `.slash` variant: a gap is knocked out along the slash so the
    /// line reads cleanly against the filled mark. Monochrome, so it stays a template and follows the menu bar's tint.
    private static func crossedOutIcon(base: NSImage, size: NSSize) -> NSImage {
        let icon = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: rect.minX + 1.5, y: rect.maxY - 0.5))
            slash.line(to: NSPoint(x: rect.maxX - 1.5, y: rect.minY + 0.5))
            slash.lineCapStyle = .round
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSColor.black.setStroke()
            slash.lineWidth = 3.6
            slash.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            slash.lineWidth = 1.4
            slash.stroke()
            return true
        }
        icon.isTemplate = true
        return icon
    }

    /// The Places tab's arrow (or crossed-out arrow) in the bottom-right corner. Monochrome, so unlike the error dot it stays
    /// a template image and follows the menu bar's tint.
    private static func placesIcon(base: NSImage, size: NSSize, symbol: String) -> NSImage {
        let canvas = NSSize(width: size.width + 3, height: size.height)
        let icon = NSImage(size: canvas, flipped: false) { rect in
            base.draw(in: NSRect(x: 0, y: 0, width: size.width, height: size.height))

            let badgeSide: CGFloat = 10
            // Nudged in from the right edge so the badge sits a touch closer to the mark.
            let badgeRect = NSRect(x: rect.maxX - badgeSide, y: rect.minY - 1.5, width: badgeSide, height: badgeSide)
            // Knock a ring out of the logo so the arrow reads as its own shape rather than merging into the mark.
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSColor.black.setFill()
            NSBezierPath(ovalIn: badgeRect.insetBy(dx: -1, dy: -1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver

            let config = NSImage.SymbolConfiguration(pointSize: badgeSide, weight: .bold)
            if let arrow = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                // Aspect-fit inside the badge square.
                let scale = min(badgeRect.width / arrow.size.width, badgeRect.height / arrow.size.height)
                let arrowSize = NSSize(width: arrow.size.width * scale, height: arrow.size.height * scale)
                arrow.draw(in: NSRect(
                    x: badgeRect.midX - arrowSize.width / 2,
                    y: badgeRect.midY - arrowSize.height / 2,
                    width: arrowSize.width,
                    height: arrowSize.height
                ))
            }
            return true
        }
        icon.isTemplate = true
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
            self?.unlockSessionAtLaunch()
        }
    }

    /// Unlocks silently if the user opted in on the Password page, and only otherwise asks. Observers of
    /// `secureCredentialSessionDidChange` reload the face store and menu bar on success.
    private func unlockSessionAtLaunch() {
        Task { [weak self] in
            await self?.environment.pocController.unlockSessionAtLaunch(orPrompt: { [weak self] in
                self?.promptToUnlockSessionAtLaunch()
            })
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
        let isPaused = isOn && !environment.placesMonitor.allowsUnlock

        if let row = statusTilesMenuItem {
            let session: StatusTilesView.SessionState = isPaused ? .paused : (isOn ? .on : .off)
            let places = Self.placesMenuPresentation(for: environment.placesMonitor.gate)
            (row.view as? StatusTilesView)?.update(session: session, places: places)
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

    /// Same arrow / crossed-out arrow as the menu bar badge. `nil` while Places is off — the tile hides. Titles are short:
    /// each tile is only ~100 pt wide.
    private static func placesMenuPresentation(for gate: PlacesGate) -> StatusTilesView.PlacesTile? {
        switch gate {
        case .notRequired: return nil
        case .trusted(.network(let ssid)): return .init(title: ssid, isTrusted: true)
        case .trusted(.location(let name)): return .init(title: name, isTrusted: true)
        case .pending: return .init(title: "Checking…", isTrusted: false)
        case .untrusted: return .init(title: "Not trusted", isTrusted: false)
        case .noPermission: return .init(title: "Location off", isTrusted: false)
        }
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

/// What sits in the bottom-right corner of the menu bar mark.
private enum MenuBarBadge {
    case none
    /// Red dot: a permission is missing.
    case error
    /// The mark struck through: Glance is off (session locked).
    case off
    /// Places arrow: Places is on and this is a trusted network or location.
    case trustedPlace
    /// Crossed-out Places arrow: Places is on but this isn't (or isn't yet confirmed as) a trusted place, so Glance is paused.
    case awayFromTrustedPlace
}

/// The menu's header: two rounded tiles, icon above text — Glance on/off/paused (clickable, toggles the session) and, while
/// Places is on, the trusted network or location (display only). With Places off the first tile spans the full width.
private final class StatusTilesView: NSView {
    enum SessionState { case on, off, paused }

    struct PlacesTile {
        let title: String
        /// Trusted: solid arrow, full colour like the "on" mark. Otherwise: crossed-out arrow, dimmed like "paused"/"off".
        let isTrusted: Bool
    }

    var onToggleSession: (() -> Void)?

    private let sessionTile = StatusTileView(isInteractive: true)
    private let placesTile = StatusTileView(isInteractive: false)

    private static let width: CGFloat = 250
    private static let tileHeight: CGFloat = 62
    private static let horizontalInset: CGFloat = 10
    private static let verticalInset: CGFloat = 5
    private static let spacing: CGFloat = 8

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.tileHeight + Self.verticalInset * 2))
        autoresizingMask = [.width]
        sessionTile.onClick = { [weak self] in self?.onToggleSession?() }
        addSubview(sessionTile)
        addSubview(placesTile)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(session: SessionState, places: PlacesTile?) {
        switch session {
        case .on:
            sessionTile.configure(image: Self.glanceIcon(crossedOut: false), tint: .labelColor, title: "Glance is on")
        case .paused:
            // On, but Places is holding it back here — the mark stays, dimmed.
            sessionTile.configure(image: Self.glanceIcon(crossedOut: false), tint: .secondaryLabelColor, title: "Glance paused")
        case .off:
            sessionTile.configure(image: Self.glanceIcon(crossedOut: true), tint: .secondaryLabelColor, title: "Glance is off")
        }
        sessionTile.setAccessibilityLabel(session == .off ? "Glance is off. Turn on" : "Glance is \(session == .paused ? "paused" : "on"). Turn off")

        if let places {
            let symbol = places.isTrusted ? "location.fill" : "location.slash.fill"
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
            placesTile.configure(
                image: image,
                tint: places.isTrusted ? .labelColor : .secondaryLabelColor,
                title: places.title
            )
            placesTile.setAccessibilityLabel(places.title)
        }
        placesTile.isHidden = places == nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let available = bounds.width - Self.horizontalInset * 2
        let y = Self.verticalInset
        if placesTile.isHidden {
            sessionTile.frame = NSRect(x: Self.horizontalInset, y: y, width: available, height: Self.tileHeight)
        } else {
            let tileWidth = (available - Self.spacing) / 2
            sessionTile.frame = NSRect(x: Self.horizontalInset, y: y, width: tileWidth, height: Self.tileHeight)
            placesTile.frame = NSRect(
                x: Self.horizontalInset + tileWidth + Self.spacing, y: y, width: tileWidth, height: Self.tileHeight
            )
        }
    }

    /// The menu bar mark (`MenuBarIcon`) as a template, optionally struck through like an SF Symbol `.slash` variant: a gap
    /// is knocked out along the slash so the line reads cleanly against the filled mark.
    private static func glanceIcon(crossedOut: Bool) -> NSImage? {
        guard let base = NSImage(named: "MenuBarIcon") else { return nil }
        let height: CGFloat = 20
        let size = NSSize(width: height * base.size.width / max(base.size.height, 1), height: height)
        let icon = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            guard crossedOut else { return true }
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: rect.minX + 2, y: rect.maxY - 1))
            slash.line(to: NSPoint(x: rect.maxX - 2, y: rect.minY + 1))
            slash.lineCapStyle = .round
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSColor.black.setStroke()
            slash.lineWidth = 4.5
            slash.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            slash.lineWidth = 1.7
            slash.stroke()
            return true
        }
        icon.isTemplate = true
        return icon
    }
}

/// One rounded tile: icon above a single line of text. Interactive tiles draw their own hover/pressed fill (menus don't
/// highlight custom views) and close the menu before acting.
private final class StatusTileView: NSView {
    var onClick: (() -> Void)?

    private let isInteractive: Bool
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false { didSet { needsDisplay = true } }
    private var isPressed = false { didSet { needsDisplay = true } }

    init(isInteractive: Bool) {
        self.isInteractive = isInteractive
        super.init(frame: .zero)
        icon.imageScaling = .scaleProportionallyDown
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        addSubview(icon)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(isInteractive ? .button : .staticText)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(image: NSImage?, tint: NSColor, title: String) {
        icon.image = image
        icon.contentTintColor = tint
        label.stringValue = title
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let iconSize: CGFloat = 22
        let labelHeight = ceil(label.intrinsicContentSize.height)
        let gap: CGFloat = 5
        let blockHeight = iconSize + gap + labelHeight
        let bottom = (bounds.height - blockHeight) / 2
        label.frame = NSRect(x: 6, y: bottom, width: bounds.width - 12, height: labelHeight)
        icon.frame = NSRect(x: (bounds.width - iconSize) / 2, y: bottom + labelHeight + gap, width: iconSize, height: iconSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        // `labelColor`-based fills resolve per appearance, so the tile reads on light and dark menus alike.
        let alpha: CGFloat = isPressed ? 0.20 : (isHovered ? 0.14 : 0.08)
        NSColor.labelColor.withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard isInteractive else { return }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false; isPressed = false }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else { return super.mouseDown(with: event) }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive else { return super.mouseUp(with: event) }
        isPressed = false
        // Like a normal menu row, releasing over the tile counts even if the press began elsewhere (press-drag-release
        // from the menu bar icon).
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        perform()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isInteractive else { return false }
        perform()
        return true
    }

    /// Closes the menu first; the action runs once tracking has ended (default run-loop mode), so a Touch ID prompt never
    /// appears behind a still-open menu.
    private func perform() {
        isHovered = false
        enclosingMenuItem?.menu?.cancelTracking()
        let action = onClick
        RunLoop.main.perform(inModes: [.default]) { action?() }
    }
}
