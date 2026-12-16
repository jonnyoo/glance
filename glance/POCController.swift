//
//  POCController.swift
//  glance
//
//  Orchestration for credential storage: wires SecureCredentialManager to
//  KeystrokeInjector and exposes session/password status for Settings.
//

import Foundation
import Observation

@Observable
@MainActor
final class POCController {
    var accessibilityGranted: Bool = KeystrokeInjector.isAccessibilityTrusted()

    var hasStoredPassword: Bool = SecureCredentialManager.hasStoredPassword()
    var isSessionUnlocked: Bool = SecureCredentialManager.isSessionUnlocked
    var unlocksAtLogin: Bool = SecureCredentialManager.unlocksAtLogin
    var sessionError: String? = nil

    /// Bound to the setup SecureField. Cleared immediately after a successful save.
    var passwordInput: String = ""

    var statusMessage: String = "Idle"

    func refreshAccessibilityStatus() {
        accessibilityGranted = KeystrokeInjector.isAccessibilityTrusted()
    }

    func requestAccessibility() {
        KeystrokeInjector.promptForAccessibility()
    }

    func refreshCredentialStatus() {
        hasStoredPassword = SecureCredentialManager.hasStoredPassword()
        isSessionUnlocked = SecureCredentialManager.isSessionUnlocked
        unlocksAtLogin = SecureCredentialManager.unlocksAtLogin
    }

    // MARK: - Session (Touch ID gate)

    /// Must succeed before `savePassword()` or `injectStoredPassword()` will do anything.
    func unlockSession() async {
        sessionError = nil
        do {
            try await Task.detached(priority: .userInitiated) {
                try SecureCredentialManager.unlockSession(reason: "Authenticate to set up or use glance")
            }.value
            isSessionUnlocked = true
        } catch {
            isSessionUnlocked = false
            sessionError = error.localizedDescription
        }
    }

    @ObservationIgnored private lazy var launchUnlock = LaunchSessionUnlock(
        attempt: { SecureCredentialManager.unlockSessionFromLoginKey() },
        onAttempt: { [weak self] in self?.refreshCredentialStatus() }
    )

    /// Silent launch-time unlock for users who opted in to unlocking at login. Never prompts; stays locked otherwise. If the
    /// Mac is still locked at launch (as after a macOS update), it finishes when the screen is first unlocked.
    func unlockSessionAtLaunch() async {
        await launchUnlock.start()
    }

    /// Throws so the toggle can revert itself; the state is re-read from the keychain either way.
    func setUnlockAtLogin(_ enabled: Bool) throws {
        defer { refreshCredentialStatus() }
        try SecureCredentialManager.setUnlockAtLogin(enabled)
    }

    func lockSession() {
        launchUnlock.cancel()
        SecureCredentialManager.lockSession()
        isSessionUnlocked = false
    }

    // MARK: - Setup flow

    /// Encrypts and stores `passwordInput`. Requires the session to already
    /// be unlocked (Touch ID happens in `unlockSession()`, not here).
    func savePassword() async {
        guard !passwordInput.isEmpty else {
            statusMessage = "Enter a password first."
            return
        }
        let plaintext = passwordInput
        passwordInput = ""

        do {
            try await Task.detached(priority: .userInitiated) {
                guard var bytes = plaintext.data(using: .utf8) else {
                    throw SecureCredentialError.emptyPassword
                }
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try SecureCredentialManager.savePassword(bytes)
            }.value
            statusMessage = "Password saved and encrypted."
            hasStoredPassword = true
        } catch {
            statusMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Injection

    /// Reads + decrypts + injects the stored password, zeroing the plaintext
    /// buffer before returning. When `requireAuthoritativeLock` is true (the
    /// auto-trigger path), refuses to inject unless the CGSession dictionary
    /// confirms the screen is actually locked.
    @discardableResult
    func injectStoredPassword(requireAuthoritativeLock: Bool = false,
                              authorization: @MainActor () -> Bool = { true }) async -> Bool {
        guard KeystrokeInjector.isAccessibilityTrusted() else {
            statusMessage = "Accessibility not granted — open System Settings and enable glance."
            return false
        }
        guard SecureCredentialManager.isSessionUnlocked else {
            statusMessage = "Session locked — authenticate with Touch ID first."
            return false
        }

        if requireAuthoritativeLock {
            guard LockMonitor.isScreenActuallyLocked() else {
                statusMessage = "Skipped: CGSession reports screen is not actually locked."
                return false
            }
        }

        statusMessage = "Injecting…"
        do {
            var bytes = try await Task.detached(priority: .userInitiated) {
                try SecureCredentialManager.readPassword()
            }.value
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard !Task.isCancelled, SecureCredentialManager.isSessionUnlocked, authorization(),
                  !requireAuthoritativeLock || LockMonitor.isScreenActuallyLocked() else {
                statusMessage = "Unlock authorization expired or was cancelled."
                return false
            }
            // Re-evaluate the complete gate before each character and Return.
            // Delays yield the actor, so cancellation/settings changes take effect.
            try await KeystrokeInjector.typeAndReturn(bytes, stillAuthorized: {
                !Task.isCancelled && SecureCredentialManager.isSessionUnlocked && authorization()
                    && (!requireAuthoritativeLock || LockMonitor.isScreenActuallyLocked())
            })
            statusMessage = "Injected stored password + Return at \(Date().formatted(date: .omitted, time: .standard))"
            return true
        } catch {
            statusMessage = "Injection failed: \(error.localizedDescription)"
            return false
        }
    }
}
