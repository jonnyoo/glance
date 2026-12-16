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
    /// Encrypted data left without its session key, as found by the last unlock attempt
    /// (see `SecureCredentialManager.isSessionKeyMissing`).
    var hasUnreadableData: Bool = SecureCredentialManager.isSessionKeyMissing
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
        hasUnreadableData = SecureCredentialManager.isSessionKeyMissing
    }

    // MARK: - Session (Touch ID gate)

    /// Must succeed before `savePassword()` or `injectStoredPassword()` will do anything.
    func unlockSession() async {
        sessionError = nil
        do {
            try await Task.detached(priority: .userInitiated) {
                try await SecureCredentialManager.unlockSession(reason: "Authenticate to set up or use Glance")
            }.value
            isSessionUnlocked = true
        } catch {
            isSessionUnlocked = false
            sessionError = error.localizedDescription
        }
        // Only an unlock attempt can learn this (see `SecureCredentialManager.isSessionKeyMissing`).
        hasUnreadableData = SecureCredentialManager.isSessionKeyMissing
    }

    @ObservationIgnored private var launchUnlock: LaunchSessionUnlock?

    /// Silent launch-time unlock for users who opted in to unlocking at login. If the Mac is still locked at launch (as after
    /// a macOS update), it finishes when the screen is first unlocked. `prompt` runs only once a silent unlock is known to be
    /// impossible (not opted in, or the saved copy is unusable), never while it could still succeed.
    func unlockSessionAtLaunch(orPrompt prompt: @escaping @MainActor () -> Void) async {
        launchUnlock?.cancel()
        let unlock = LaunchSessionUnlock(
            attempt: { SecureCredentialManager.unlockSessionFromLoginKey() },
            onAttempt: { [weak self] outcome in
                self?.refreshCredentialStatus()
                if outcome == .unavailable { prompt() }
            }
        )
        launchUnlock = unlock
        await unlock.start()
    }

    /// Throws so the toggle can revert itself; the state is re-read from the keychain either way.
    func setUnlockAtLogin(_ enabled: Bool) throws {
        defer { refreshCredentialStatus() }
        try SecureCredentialManager.setUnlockAtLogin(enabled)
    }

    func lockSession() {
        launchUnlock?.cancel()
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

    /// True while a password is being typed — a second injection must never start on top of the first.
    private var isInjecting = false
    /// When the last injection finished. `CGSSessionScreenIsLocked` can still read "locked" for a beat after the first
    /// injection unlocked the Mac, so a second matching scan cycle in that window would type into the desktop.
    private var lastInjectionAt: ContinuousClock.Instant?
    /// Longer than the post-unlock lag, shorter than any real retry (hover/auto-retry wait out the failure hold first).
    private static let reinjectionCooldown: Duration = .seconds(3)

    /// Reads + decrypts + injects the stored password, zeroing the plaintext
    /// buffer before returning. When `requireAuthoritativeLock` is true (the
    /// auto-trigger path), refuses to inject unless the screen is actually
    /// locked — checked again before every keystroke, not just once up front.
    /// `authorization` is asked before every keystroke too.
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
        guard !isInjecting else {
            statusMessage = "Skipped: an injection is already in progress."
            return false
        }
        if let lastInjectionAt, ContinuousClock.now - lastInjectionAt < Self.reinjectionCooldown {
            statusMessage = "Skipped: password was just typed."
            return false
        }
        // Cheap early-out only; the real gate is the live guard checked per keystroke below.
        if requireAuthoritativeLock {
            guard LockMonitor.isScreenActuallyLocked() else {
                statusMessage = "Skipped: CGSession reports screen is not actually locked."
                return false
            }
        }

        isInjecting = true
        defer {
            isInjecting = false
            lastInjectionAt = .now
        }
        // Taken before the Keychain read so an unlock during that read also counts.
        let lockGuard: LockScreenGuard? = requireAuthoritativeLock ? LockScreenGuard.begin() : nil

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
            try await KeystrokeInjector.typeAndReturn(bytes, canContinue: {
                lockGuard?.isStillLocked() ?? true
            }, stillAuthorized: {
                !Task.isCancelled && SecureCredentialManager.isSessionUnlocked && authorization()
                    && (!requireAuthoritativeLock || LockMonitor.isScreenActuallyLocked())
            })
            statusMessage = "Injected stored password + Return at \(Date().formatted(date: .omitted, time: .standard))"
            return true
        } catch KeystrokeError.lockScreenDismissed {
            statusMessage = "Skipped: lock screen dismissed mid-injection."
            return false
        } catch {
            statusMessage = "Injection failed: \(error.localizedDescription)"
            return false
        }
    }
}
