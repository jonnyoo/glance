//
//  launch_unlock_selftest.swift
//  glance (tools)
//
//  Offline test for finishing the silent unlock-at-login after the screen unlocks. Never touches the keychain. This
//  project has no test target, so this compiles as a standalone script against the real file:
//
//      swiftc -parse-as-library -o /tmp/launch_unlock_selftest \
//        glance/LaunchSessionUnlock.swift \
//        tools/infrared/launch_unlock_selftest.swift \
//      && /tmp/launch_unlock_selftest
//

import Foundation

@main struct LaunchUnlockSelfTest {
    /// Scripted outcomes, one per attempt; the last one repeats.
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [LaunchSessionUnlock.Outcome]
        private(set) var attempts = 0
        init(_ outcomes: LaunchSessionUnlock.Outcome...) { self.outcomes = outcomes }
        func next() -> LaunchSessionUnlock.Outcome {
            lock.lock(); defer { lock.unlock() }
            attempts += 1
            return outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
        }
    }

    @MainActor static func main() async {
        func run(_ script: Script, then body: (LaunchSessionUnlock, () async -> Void, () -> [LaunchSessionUnlock.Outcome]) async -> Void) async {
            let center = NotificationCenter()
            var reported: [LaunchSessionUnlock.Outcome] = []
            let unlock = LaunchSessionUnlock(center: center, attempt: { script.next() }, onAttempt: { reported.append($0) })
            await unlock.start()
            await body(unlock, {
                center.post(name: LaunchSessionUnlock.screenUnlocked, object: nil)
                try? await Task.sleep(for: .milliseconds(100))
            }, { reported })
        }

        // Regression (macOS 27.3 update): macOS logs the user in behind the lock screen to finish an update, so Glance
        // launches before the keychain opens. The first screen unlock must finish the job, with no prompt.
        var script = Script(.keychainLocked, .unlocked)
        await run(script) { unlock, unlockScreen, reported in
            precondition(unlock.isPending && script.attempts == 1)
            await unlockScreen()
            precondition(!unlock.isPending && script.attempts == 2)
            precondition(reported() == [.keychainLocked, .unlocked])
            await unlockScreen()
            precondition(script.attempts == 2, "later screen unlocks must not reopen a session locked on purpose")
        }

        // An ordinary login works first time and never listens again.
        script = Script(.unlocked)
        await run(script) { unlock, unlockScreen, _ in
            await unlockScreen()
            precondition(!unlock.isPending && script.attempts == 1)
        }

        // Not opted in (or the copy was rejected): waiting can't help. Reported exactly once, so the app asks exactly once.
        script = Script(.unavailable)
        await run(script) { unlock, unlockScreen, reported in
            await unlockScreen()
            precondition(!unlock.isPending && script.attempts == 1 && reported() == [.unavailable])
        }

        // The copy turns out unusable only once the keychain opens: the app may ask then, not before.
        script = Script(.keychainLocked, .unavailable)
        await run(script) { unlock, unlockScreen, reported in
            precondition(reported() == [.keychainLocked])
            await unlockScreen()
            await unlockScreen()
            precondition(!unlock.isPending && reported() == [.keychainLocked, .unavailable])
        }

        // The screen unlocks while the first attempt is still running: two attempts overlap, but only one may ask.
        let center = NotificationCenter()
        var overlapping: [LaunchSessionUnlock.Outcome] = []
        let slow = LaunchSessionUnlock(center: center, attempt: { Thread.sleep(forTimeInterval: 0.2); return .unavailable },
                                       onAttempt: { overlapping.append($0) })
        let started = Task { await slow.start() }
        try? await Task.sleep(for: .milliseconds(50))
        center.post(name: LaunchSessionUnlock.screenUnlocked, object: nil)
        await started.value
        try? await Task.sleep(for: .milliseconds(400))
        precondition(overlapping == [.unavailable], "overlapping attempts must not prompt twice")

        // Still locked at the first notification: stays pending for the next one.
        script = Script(.keychainLocked, .keychainLocked, .unlocked)
        await run(script) { unlock, unlockScreen, _ in
            await unlockScreen()
            precondition(unlock.isPending && script.attempts == 2)
            await unlockScreen()
            precondition(!unlock.isPending && script.attempts == 3)
        }

        // Locking the session while waiting cancels the wait.
        script = Script(.keychainLocked, .unlocked)
        await run(script) { unlock, unlockScreen, _ in
            unlock.cancel()
            await unlockScreen()
            precondition(!unlock.isPending && script.attempts == 1)
        }
        print("Launch unlock retry tests passed.")
    }
}
