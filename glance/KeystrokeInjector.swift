//
//  KeystrokeInjector.swift
//  glance
//
//  Synthesizes keystrokes via CGEvent, posted directly to loginwindow so they can only ever reach the lock screen's password field.
//

import AppKit
import ApplicationServices
import CoreGraphics

enum KeystrokeError: LocalizedError {
    case accessibilityNotGranted
    case authorizationExpired
    case eventCreationFailed
    /// The lock screen went away mid-injection, so the remaining keystrokes would have landed in a desktop app instead.
    case lockScreenDismissed
    /// Couldn't find this session's loginwindow to send the keystrokes to.
    case loginWindowNotFound

    var errorDescription: String? {
        switch self {
        case .accessibilityNotGranted:
            return "Accessibility permission required. Open System Settings → Privacy & Security → Accessibility and enable glance."
        case .authorizationExpired:
            return "Unlock authorization expired."
        case .eventCreationFailed:
            return "Couldn't create CGEvent for keystroke."
        case .lockScreenDismissed:
            return "Lock screen dismissed mid-injection — stopped typing."
        case .loginWindowNotFound:
            return "Couldn't find loginwindow to type the password into."
        }
    }
}

enum KeystrokeInjector {
    // Keep the clear-field commands at their existing pace. Use a shorter
    // yield between Unicode event transitions; authorization still runs
    // immediately before each key-down, never once for a batched password.
    private static let characterPause: Duration = .milliseconds(4)
    private static let controlPause: Duration = .milliseconds(12)

    /// Returns true if the app has Accessibility permission (no prompt).
    nonisolated static func isAccessibilityTrusted() -> Bool {
        return AXIsProcessTrusted()
    }

    /// Triggers the system prompt to grant Accessibility (deep links to System Settings).
    @discardableResult
    nonisolated static func promptForAccessibility() -> Bool {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue()
        let options = [promptKey: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Types the UTF-8 bytes into the lock screen's password field, then presses Return. Takes `Data` rather than `String` so
    /// the caller can hold the plaintext as a zero-able buffer; the brief internal `String` decode is scoped to this call.
    ///
    /// Events go straight to loginwindow (`postToPid`), not the HID tap. A HID-tap event goes to whatever has focus when it's
    /// *delivered*, and on a Touch ID unlock loginwindow hands focus to the previous app ~12 ms after `screenIsUnlocked`
    /// (measured from loginwindow's own logs), so no amount of checking could close that race. Sent to loginwindow, a key
    /// that arrives after the lock screen is gone has nowhere to land but a process with no text field.
    ///
    /// `canContinue` (is the lock screen still up?) and `stillAuthorized` (is this unlock still allowed?) are both asked before
    /// every key-down, the Return included, and anything already pressed is released before this throws.
    /// `postEvent` replaces the destination, for tests only.
    @MainActor static func typeAndReturn(_ passwordBytes: Data, canContinue: @MainActor () -> Bool = { true },
                                        stillAuthorized: @MainActor () -> Bool = { true },
                                        accessibilityCheck: () -> Bool = { KeystrokeInjector.isAccessibilityTrusted() },
                                        postEvent: ((CGEvent) -> Void)? = nil) async throws {
        guard accessibilityCheck() else { throw KeystrokeError.accessibilityNotGranted }
        let post: (CGEvent) -> Void
        if let postEvent {
            post = postEvent
        } else {
            // Fail closed: falling back to the HID tap would reopen the leak this exists to prevent.
            guard let pid = loginWindowProcessID() else { throw KeystrokeError.loginWindowNotFound }
            post = { $0.postToPid(pid) }
        }
        guard let text = String(data: passwordBytes, encoding: .utf8) else { throw KeystrokeError.eventCreationFailed }
        func authorize() throws {
            guard canContinue() else { throw KeystrokeError.lockScreenDismissed }
            guard stillAuthorized() else { throw KeystrokeError.authorizationExpired }
        }
        let source = CGEventSource(stateID: .hidSystemState)
        // ⌘→ then ⌘⌫ wipes anything already typed into the field (e.g. a stray keypress) so it isn't prepended to the
        // password. Both are positional keys, so this works on every keyboard layout — unlike ⌘A, whose "A" moves.
        try await postKey(0x7C, flags: .maskCommand, source: source, authorize: authorize, post: post)
        try await postKey(0x33, flags: .maskCommand, source: source, authorize: authorize, post: post)
        for char in text {
            try authorize()
            let utf16 = Array(String(char).utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                throw KeystrokeError.eventCreationFailed
            }
            utf16.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                    up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                }
            }
            try await postPair(down: down, up: up, pause: characterPause, authorize: authorize, post: post)
        }
        try await postKey(0x24, source: source, finishesSubmission: true, authorize: authorize, post: post)
    }

    /// This login session's loginwindow, which owns the lock screen UI. `runningApplications` only lists the current GUI
    /// session, so with Fast User Switching this can't pick another user's loginwindow.
    nonisolated static func loginWindowProcessID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow").first?.processIdentifier
    }

    @MainActor private static func postPair(down: CGEvent, up: CGEvent, pause: Duration,
                                           finishesSubmission: Bool = false, authorize: () throws -> Void, post: (CGEvent) -> Void) async throws {
        try Task.checkCancellation()
        try authorize()
        post(down)
        // Always release a posted key even if cancellation interrupts the delay.
        var released = false
        defer { if !released { post(up) } }
        do { try await Task.sleep(for: pause) }
        catch {
            // Return was already posted with fresh authorization. An unlock
            // notification can cancel the scan during this yield; release
            // the key and report submission, not a misleading interruption.
            // This reports event submission, not macOS accepting a password.
            if finishesSubmission { return }
            throw error
        }
        post(up)
        released = true
        if !finishesSubmission { try await Task.sleep(for: pause) }
    }

    @MainActor private static func postKey(_ key: CGKeyCode, flags: CGEventFlags = [], source: CGEventSource?,
                                          finishesSubmission: Bool = false, authorize: () throws -> Void, post: (CGEvent) -> Void) async throws {
        try Task.checkCancellation()
        try authorize()
        var commandUp: CGEvent?
        if flags.contains(.maskCommand) {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false) else {
                throw KeystrokeError.eventCreationFailed
            }
            down.flags = .maskCommand
            up.flags = []
            commandUp = up
            post(down)
        }
        defer { if let commandUp { post(commandUp) } }
        try Task.checkCancellation()
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw KeystrokeError.eventCreationFailed
        }
        down.flags = flags; up.flags = flags
        try await postPair(down: down, up: up, pause: controlPause, finishesSubmission: finishesSubmission,
                           authorize: authorize, post: post)
    }
}
