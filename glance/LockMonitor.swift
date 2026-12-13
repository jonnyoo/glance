//
//  LockMonitor.swift
//  glance
//
//  Detects macOS lock/unlock state for the CGEvent injection POC.
//

import Foundation
import AppKit
import CoreGraphics
import Observation
import os

/// Which signal most recently fired — `withObservationTracking`'s `onChange` doesn't say which property changed, so observers
/// read this alongside the monotonic `eventCount` to tell events apart.
enum LockEventKind {
    case screenLocked
    case screenUnlocked
    case willSleep
    /// Display turned back on, from system sleep, display sleep, or the screensaver stopping.
    case wake
}

@Observable
final class LockMonitor {
    /// NOT trustworthy alone: any same-user process can post these distributed notifications, and this process can be
    /// suspended before one is delivered (e.g. lid-close sleep racing a lock). UI/trigger signal only, never a security gate.
    private(set) var isScreenLocked: Bool = false

    /// Catches the case above: lock may have already happened while suspended, so wake is the first chance to notice — callers
    /// should re-derive lock state via `isScreenActuallyLocked()` on change rather than trust `isScreenLocked`.
    private(set) var wakeEventCount: Int = 0

    /// True from `willSleepNotification` until the next wake. `screenIsLocked` fires ~150ms before the system actually finishes
    /// suspending (measured via pmset/os_log correlation), so callers should skip acting on a lock while this is true and wait
    /// for the wake trigger instead.
    private(set) var isSleeping: Bool = false

    /// Observers track `eventCount` (changes on every event, even repeats of the same kind) then read `lastEvent`.
    private(set) var lastEvent: LockEventKind?
    private(set) var eventCount: Int = 0

    private var distributedObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        startMonitoring()
    }

    deinit {
        returnWatchTimer?.invalidate()
        let distributed = DistributedNotificationCenter.default()
        for observer in distributedObservers {
            distributed.removeObserver(observer)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspace.removeObserver(observer)
        }
    }

    private func startMonitoring() {
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isScreenLocked = true
            self?.record(.screenLocked)
        })
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Bumped first and unconditionally: an injection in flight on another thread reads this to stop typing.
            LockScreenGuard.noteUnlock()
            self?.isScreenLocked = false
            self?.stopReturnWatch()
            self?.record(.screenUnlocked)
        })
        // Sent 13–24 ms *before* `screenIsUnlocked` during an unlock (loginwindow logs), so an in-flight injection stops sooner.
        // Stop signals only; they never drive `isScreenLocked` or arm anything.
        for name in ["com.apple.screenLockUIIsHidden", "com.apple.shieldWindowLowered"] {
            distributedObservers.append(distributed.addObserver(
                forName: Notification.Name(name),
                object: nil,
                queue: nil
            ) { _ in
                LockScreenGuard.noteUnlock()
            })
        }
        // Observing the key press that dismissed the screensaver isn't possible — Secure Event Input suppresses keyboard taps
        // on the lock screen regardless of Accessibility trust — so this notification stands in for it.
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screensaver.didstop"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopReturnWatch()
            self?.record(.wake)
        })
        // When the screensaver locks the screen, `didstop` only arrives after the password is accepted, so nothing fires when the
        // user comes back. Watch HID idle time instead (readable despite Secure Event Input) while the screensaver runs.
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screensaver.didstart"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.startReturnWatch()
        })

        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isSleeping = true
            self?.record(.willSleep)
        })
        // Display- and system-level wake are treated as equivalent triggers — they land within ~100ms of each other in either order.
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recordWake()
        })
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recordWake()
        })
    }

    private func recordWake() {
        isSleeping = false
        wakeEventCount += 1
        record(.wake)
    }

    private var returnWatchTimer: Timer?
    private var lastIdleSeconds: Double = 0

    private func startReturnWatch() {
        stopReturnWatch()
        lastIdleSeconds = 0
        returnWatchTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkUserReturned()
        }
    }

    private func stopReturnWatch() {
        returnWatchTimer?.invalidate()
        returnWatchTimer = nil
    }

    private func checkUserReturned() {
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
        // Idle dropping back near zero after a real absence = mouse moved or key pressed while the screensaver was up.
        if lastIdleSeconds >= 3, idle < 1 {
            recordWake()
        }
        lastIdleSeconds = idle
    }

    private func record(_ kind: LockEventKind) {
        lastEvent = kind
        eventCount += 1
    }

    /// Authoritative lock state from the CoreGraphics session server, not a spoofable notification. Fails closed if unavailable.
    nonisolated static func isScreenActuallyLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}

/// Answers "is the lock screen still up?" while a password is being typed, from two independent signals:
/// - `CGSSessionScreenIsLocked`: authoritative, but lags a real unlock by a beat (like it lags wake — see the settle delay in
///   `FaceUnlockCoordinator.observeLockAndWakeEvents`).
/// - `com.apple.screenIsUnlocked`: arrives immediately, but is spoofable and can be missed while the process is suspended.
/// The notification is only ever a stop signal, never a go-ahead, so a missed one can't block a legitimate unlock and a
/// spoofed one can only cancel an injection.
nonisolated struct LockScreenGuard: Sendable {
    /// Bumped on every unlock notification; a guard is spent once this moves past the value it started with.
    private static let unlockCount = OSAllocatedUnfairLock(initialState: UInt64(0))

    private let unlockCountAtStart: UInt64

    static func noteUnlock() {
        unlockCount.withLock { $0 &+= 1 }
    }

    /// Take this before the first keystroke and hold it for the whole injection.
    static func begin() -> LockScreenGuard {
        LockScreenGuard(unlockCountAtStart: unlockCount.withLock { $0 })
    }

    /// Cheap (one lock read plus one WindowServer call), so it's safe to ask before every key-down.
    func isStillLocked() -> Bool {
        guard Self.unlockCount.withLock({ $0 }) == unlockCountAtStart else { return false }
        return LockMonitor.isScreenActuallyLocked()
    }
}
