//
//  LaunchSessionUnlock.swift
//  glance
//
//  Runs the silent unlock-at-login attempt, and finishes it later if Glance launched before the keychain was open. After
//  installing an update macOS logs the user in behind the lock screen, so login items start while "when unlocked" keychain
//  items are still unreadable; a single attempt at launch then left the session locked until the next login.
//

import Foundation

@MainActor final class LaunchSessionUnlock {
    enum Outcome: Sendable {
        case unlocked
        /// Not opted in, or the saved copy is unusable. Trying again can't help.
        case unavailable
        /// The Mac is still locked. Trying again after the screen unlocks can.
        case keychainLocked
    }

    /// Posted by loginwindow after it has unlocked the keybag. Any process can forge it, but it only prompts another attempt,
    /// which fails the same way for as long as the keychain really is locked.
    nonisolated static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    private let center: NotificationCenter
    private let attempt: @Sendable () -> Outcome
    private let onAttempt: @MainActor (Outcome) -> Void
    private var observer: NSObjectProtocol?

    var isPending: Bool { observer != nil }

    /// `attempt` blocks, so it runs off the main actor. `onAttempt` gets the outcome of each one.
    init(center: NotificationCenter = DistributedNotificationCenter.default(),
         attempt: @escaping @Sendable () -> Outcome,
         onAttempt: @escaping @MainActor (Outcome) -> Void) {
        self.center = center
        self.attempt = attempt
        self.onAttempt = onAttempt
    }

    func start() async {
        guard observer == nil else { return }
        // Listening starts before the first attempt, so a screen unlock that lands during it isn't missed.
        observer = center.addObserver(forName: Self.screenUnlocked, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPending else { return }
                await self.tryOnce()
            }
        }
        await tryOnce()
    }

    /// Stops waiting, so a session locked on purpose isn't reopened by the next screen unlock.
    func cancel() {
        if let observer { center.removeObserver(observer) }
        observer = nil
    }

    private func tryOnce() async {
        let attempt = attempt
        let outcome = await Task.detached(priority: .userInitiated) { attempt() }.value
        // Attempts can overlap, and the wait can be cancelled during one. A leftover failure then means nothing; reporting it
        // could ask the user to authenticate twice, or right after they locked the session themselves.
        guard isPending || outcome == .unlocked else { return }
        if outcome != .keychainLocked { cancel() }
        onAttempt(outcome)
    }
}
