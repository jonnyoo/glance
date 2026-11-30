//
//  POCController.swift
//  glance
//
//  Orchestration for credential storage: wires SecureCredentialManager to
//  KeystrokeInjector and exposes password status for Settings.
//

import Foundation
import Observation

@Observable
@MainActor
final class POCController {
    var accessibilityGranted: Bool = KeystrokeInjector.isAccessibilityTrusted()

    var hasStoredPassword: Bool = SecureCredentialManager.hasStoredPassword()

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
    }

    // MARK: - Setup flow

    /// Encrypts and stores `passwordInput`.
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
    /// confirms the screen is actually locked. Returns `true` only if injection succeeded.
    @discardableResult
    func injectStoredPassword(requireAuthoritativeLock: Bool = false) async -> Bool {
        accessibilityGranted = KeystrokeInjector.isAccessibilityTrusted()
        guard accessibilityGranted else {
            statusMessage = "Accessibility not granted — open System Settings and enable glance."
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
            try await Task.detached(priority: .userInitiated) {
                var bytes = try SecureCredentialManager.readPassword()
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try KeystrokeInjector.typeAndReturn(bytes)
            }.value
            statusMessage = "Injected stored password + Return at \(Date().formatted(date: .omitted, time: .standard))"
            return true
        } catch {
            statusMessage = "Injection failed: \(error.localizedDescription)"
            return false
        }
    }

    /// Reads, decrypts, and injects the stored password into an unlocked-screen prompt
    /// (`terminalSudo` or `systemDialog`), re-verifying prompt validity and target focus
    /// right before typing so the password can never be sent to an unrelated window.
    @discardableResult
    func injectStoredPassword(for prompt: ActivePasswordPrompt) async -> Bool {
        guard KeystrokeInjector.isAccessibilityTrusted() else {
            statusMessage = "Accessibility not granted — open System Settings and enable glance."
            return false
        }
        guard !LockMonitor.isScreenActuallyLocked() else {
            statusMessage = "Skipped: screen locked before injection."
            return false
        }

        statusMessage = "Injecting…"
        do {
            let injected = try await Task.detached(priority: .userInitiated) { () -> Bool in
                guard PasswordPromptMonitor.isPromptStillValid(prompt) else {
                    return false
                }

                let clearExistingField: Bool
                switch prompt.kind {
                case .terminalSudo:
                    clearExistingField = false
                case .systemDialog(let pid, let bundleID, _, let requiresUsePasswordButton):
                    guard SystemPasswordDialogDetector.prepareAndFocusDialog(
                        pid: pid,
                        bundleID: bundleID,
                        requiresUsePasswordButton: requiresUsePasswordButton
                    ) else {
                        return false
                    }
                    clearExistingField = true
                }

                var bytes = try SecureCredentialManager.readPassword()
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try KeystrokeInjector.typeAndReturn(bytes, clearExistingField: clearExistingField)
                return true
            }.value

            if injected {
                statusMessage = "Injected stored password + Return at \(Date().formatted(date: .omitted, time: .standard))"
            } else {
                statusMessage = "Prompt disappeared or lost focus before injection."
            }
            return injected
        } catch {
            statusMessage = "Injection failed: \(error.localizedDescription)"
            return false
        }
    }
}
