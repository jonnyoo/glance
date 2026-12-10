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
    case eventCreationFailed
    /// The lock screen went away mid-injection, so the remaining keystrokes would have landed in a desktop app instead.
    case lockScreenDismissed
    /// Couldn't find this session's loginwindow to send the keystrokes to.
    case loginWindowNotFound

    var errorDescription: String? {
        switch self {
        case .accessibilityNotGranted:
            return "Accessibility permission required. Open System Settings → Privacy & Security → Accessibility and enable glance."
        case .eventCreationFailed:
            return String(localized: "Couldn't create CGEvent for keystroke.")
        case .lockScreenDismissed:
            return String(localized: "Lock screen dismissed mid-injection — stopped typing.")
        case .loginWindowNotFound:
            return String(localized: "Couldn't find loginwindow to type the password into.")
        }
    }
}

enum KeystrokeInjector {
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
    /// the caller can hold the plaintext as a zero-able buffer; the brief internal `String` decode is scoped to this call. Blocking.
    ///
    /// Events go straight to loginwindow (`postToPid`), not the HID tap. A HID-tap event goes to whatever has focus when it's
    /// *delivered*, and on a Touch ID unlock loginwindow hands focus to the previous app ~12 ms after `screenIsUnlocked`
    /// (measured from loginwindow's own logs), so no amount of checking could close that race. Sent to loginwindow, a key
    /// that arrives after the lock screen is gone has nowhere to land but a process with no text field.
    ///
    /// `canContinue` is still asked before every key-down, so a dismissed lock screen stops the typing early; once it says no
    /// this throws `.lockScreenDismissed` after releasing anything already pressed, so no key or ⌘ is left held down.
    nonisolated static func typeAndReturn(_ passwordBytes: Data, canContinue: () -> Bool) throws {
        guard isAccessibilityTrusted() else {
            throw KeystrokeError.accessibilityNotGranted
        }
        guard let loginWindowPID = loginWindowProcessID() else {
            // Fail closed: falling back to the HID tap would reopen the leak this exists to prevent.
            throw KeystrokeError.loginWindowNotFound
        }
        guard let text = String(data: passwordBytes, encoding: .utf8) else {
            throw KeystrokeError.eventCreationFailed
        }
        // `Target` only lives for this call, so the closure never actually escapes.
        try withoutActuallyEscaping(canContinue) { canContinue in
            let target = Target(
                source: CGEventSource(stateID: .hidSystemState),
                pid: loginWindowPID,
                canContinue: canContinue
            )
            try clearFocusedField(target)
            try postUnicodeText(text, target)
            // Re-checked on its own inside `postReturn`: a leaked Return is the worst case (sends messages, submits forms).
            try postReturn(target)
        }
    }

    /// This login session's loginwindow, which owns the lock screen UI. `runningApplications` only lists the current GUI
    /// session, so with Fast User Switching this can't pick another user's loginwindow.
    nonisolated static func loginWindowProcessID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow").first?.processIdentifier
    }

    /// Where every event goes, plus the per-key "is the lock screen still up?" check.
    private struct Target {
        let source: CGEventSource?
        let pid: pid_t
        let canContinue: () -> Bool

        func post(_ event: CGEvent) {
            event.postToPid(pid)
        }

        func requireLocked() throws {
            guard canContinue() else { throw KeystrokeError.lockScreenDismissed }
        }

        func keyPair(_ keyCode: CGKeyCode) throws -> (down: CGEvent, up: CGEvent) {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                throw KeystrokeError.eventCreationFailed
            }
            return (down, up)
        }

        /// A key-down is always followed by its key-up — never abort between the two.
        func postDownUp(_ pair: (down: CGEvent, up: CGEvent), interval: TimeInterval = 0.012) {
            post(pair.down)
            Thread.sleep(forTimeInterval: interval)
            post(pair.up)
            Thread.sleep(forTimeInterval: interval)
        }
    }

    /// Wipes anything already typed into the focused field (e.g. a stray keypress
    /// on the lock screen) so it isn't prepended to the password: ⌘→ to the end,
    /// then ⌘⌫ to delete back to the start. Both are positional keys, so this
    /// behaves the same on every keyboard layout — unlike ⌘A, whose "A" moves.
    private nonisolated static func clearFocusedField(_ target: Target) throws {
        let rightArrow: CGKeyCode = 0x7C
        let delete: CGKeyCode = 0x33
        try postCommandKey(rightArrow, target)
        try postCommandKey(delete, target)
    }

    /// Posts a virtual key wrapped in a real ⌘ down/up — some text fields ignore a bare flag without it.
    /// Checks the lock before each key-down; a ⌘ already down is always released.
    private nonisolated static func postCommandKey(_ keyCode: CGKeyCode, _ target: Target) throws {
        let key = try target.keyPair(keyCode)
        key.down.flags = .maskCommand
        key.up.flags = .maskCommand
        let command = try target.keyPair(0x37)
        command.down.flags = .maskCommand
        command.up.flags = []

        try target.requireLocked()
        target.post(command.down)
        Thread.sleep(forTimeInterval: 0.012)
        // Released on every exit, including an abort below, so ⌘ is never left held.
        defer {
            target.post(command.up)
            Thread.sleep(forTimeInterval: 0.012)
        }
        try target.requireLocked()
        target.postDownUp(key)
    }

    /// Quartz reliably delivers only a small Unicode payload per keyboard event.
    /// Batching at this conservative limit avoids the undocumented truncation seen
    /// with longer payloads, while replacing one down/up pair per character with
    /// one pair per batch.
    nonisolated private static let maximumUnicodeBatchLength = 20
    nonisolated private static let unicodeEventInterval: TimeInterval = 0.004

    /// Posts the password in small UTF-16 batches. Splitting occurs only between
    /// surrogate pairs, so non-BMP password characters are never corrupted.
    private nonisolated static func postUnicodeText(_ text: String, _ target: Target) throws {
        let utf16 = Array(text.utf16)
        try utf16.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var start = 0

            while start < buffer.count {
                var end = min(start + maximumUnicodeBatchLength, buffer.count)
                // Do not split a high/low-surrogate pair across separate key events.
                if end < buffer.count,
                   (0xD800...0xDBFF).contains(buffer[end - 1]) {
                    end -= 1
                }
                try postUnicode(base.advanced(by: start), length: end - start, target)
                start = end
            }
        }
    }

    /// Unicode injection bypasses keyboard-layout issues. The password is placed
    /// on a key-down event as a text batch; the matching key-up maintains normal
    /// secure-field event semantics.
    private nonisolated static func postUnicode(_ unicode: UnsafePointer<UInt16>, length: Int, _ target: Target) throws {
        let key = try target.keyPair(0)
        key.down.keyboardSetUnicodeString(stringLength: length, unicodeString: unicode)
        key.up.keyboardSetUnicodeString(stringLength: length, unicodeString: unicode)
        try target.requireLocked()
        target.postDownUp(key, interval: unicodeEventInterval)
    }

    /// Physical Return key (virtual key 0x24).
    private nonisolated static func postReturn(_ target: Target) throws {
        let key = try target.keyPair(0x24)
        try target.requireLocked()
        target.postDownUp(key)
    }
}
