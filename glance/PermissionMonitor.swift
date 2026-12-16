//
//  PermissionMonitor.swift
//  glance
//
//  Keeps re-checking Camera and Accessibility after onboarding, since macOS can revoke either one behind the app's back
//  (OS updates, TCC resets, the user toggling them off) and glance silently stops working when that happens.
//  Drives the Settings banner and the menu bar error state, and re-prompts once per loss.
//

import AppKit
@preconcurrency import AVFoundation
import Observation

enum GlancePermission: Hashable {
    case camera
    case accessibility

    var title: String {
        switch self {
        case .camera: return "Camera access is off"
        case .accessibility: return "Accessibility access is off"
        }
    }

    var detail: String {
        switch self {
        case .camera: return "Glance needs the camera to recognise your face."
        case .accessibility: return "Glance needs Accessibility to type your password on the lock screen."
        }
    }

    var settingsPane: String {
        switch self {
        case .camera: return "Privacy_Camera"
        case .accessibility: return "Privacy_Accessibility"
        }
    }
}

@Observable
@MainActor
final class PermissionMonitor {
    private(set) var cameraStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    private(set) var accessibilityGranted: Bool = KeystrokeInjector.isAccessibilityTrusted()

    /// Called whenever `missing` changes, so AppKit code (the status item) can follow without observing.
    @ObservationIgnored var onMissingChanged: (() -> Void)?

    /// Permissions that are off. Always empty before onboarding finishes — the onboarding flow asks for these itself.
    var missing: [GlancePermission] {
        guard GlanceSettings.shared.hasCompletedOnboarding else { return [] }
        var result: [GlancePermission] = []
        if cameraStatus != .authorized { result.append(.camera) }
        if !accessibilityGranted { result.append(.accessibility) }
        return result
    }

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Notification observers (focus, lock/unlock, wake) kept for the monitor's lifetime.
    @ObservationIgnored private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    /// Permissions already prompted for during the current loss; cleared once the permission comes back, so a later
    /// revocation prompts again but a user who dismisses the prompt isn't nagged every poll.
    @ObservationIgnored private var promptedForCurrentLoss: Set<GlancePermission> = []
    @ObservationIgnored private var lastMissing: [GlancePermission] = []

    /// Only a backstop: the triggers in `start()` cover the moments a missing permission actually matters.
    private static let pollInterval: Duration = .seconds(30 * 60)
    /// Lets macOS batch this wakeup with others instead of firing at an exact instant.
    private static let pollTolerance: Duration = .seconds(5 * 60)

    func start() {
        guard pollTask == nil else { return }
        refresh()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval, tolerance: Self.pollTolerance)
                self?.refresh()
            }
        }

        // Returning from System Settings should clear the banner right away, not on the next poll.
        observe(NotificationCenter.default, NSApplication.didBecomeActiveNotification)
        // Lock: catch a loss before face unlock needs it. Unlock: a prompt held back while locked fires now, not 30 min later.
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked"))
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked"))
        // Waking from sleep is when a permission is most likely to have changed unnoticed.
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.didWakeNotification)
        observe(workspace, NSWorkspace.screensDidWakeNotification)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        observers.append((center, token))
    }

    func refresh() {
        let camera = AVCaptureDevice.authorizationStatus(for: .video)
        let accessibility = KeystrokeInjector.isAccessibilityTrusted()
        if camera != cameraStatus { cameraStatus = camera }
        if accessibility != accessibilityGranted { accessibilityGranted = accessibility }

        let current = missing
        promptedForCurrentLoss.formIntersection(current)
        if current != lastMissing {
            lastMissing = current
            onMissingChanged?()
        }
        promptForMissingPermissions(current)
    }

    // MARK: - Prompting

    /// Asks immediately once per loss. Held back while the screen is locked (nobody can answer a dialog there) and
    /// retried on the next tick.
    private func promptForMissingPermissions(_ current: [GlancePermission]) {
        guard !current.isEmpty, !LockMonitor.isScreenActuallyLocked() else { return }
        for permission in current where !promptedForCurrentLoss.contains(permission) {
            promptedForCurrentLoss.insert(permission)
            request(permission)
        }
    }

    /// What the Grant button does: the system prompt where macOS still offers one, otherwise the right System Settings pane.
    func request(_ permission: GlancePermission) {
        switch permission {
        case .camera:
            if cameraStatus == .notDetermined {
                Task {
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                    refresh()
                }
            } else {
                openSystemSettings(for: permission)
            }
        case .accessibility:
            // Shows the system dialog (with an "Open System Settings" button) and also registers glance in the list.
            KeystrokeInjector.promptForAccessibility()
        }
    }

    /// Settings-page button: a re-prompt is silent if the user already dismissed one, so go straight to the pane —
    /// except a never-asked camera, which only the system prompt can resolve.
    func grant(_ permission: GlancePermission) {
        if permission == .camera, cameraStatus == .notDetermined {
            request(.camera)
        } else {
            openSystemSettings(for: permission)
        }
    }

    private func openSystemSettings(for permission: GlancePermission) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(permission.settingsPane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
