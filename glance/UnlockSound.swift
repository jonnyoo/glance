//
//  UnlockSound.swift
//  glance
//
//  The chime played when face unlock succeeds, gated by `GlanceSettings.playUnlockSound`.
//

import AppKit

@MainActor
enum UnlockSound {
    /// Loaded once and reused — creating an `NSSound` per unlock would add decode latency right when it should be instant.
    /// WAV, trimmed to start right at the attack: an MP3 carries encoder priming/padding silence that delays the chime.
    private static let sound: NSSound? = Bundle.main
        .url(forResource: "unlocksound", withExtension: "wav")
        .flatMap { NSSound(contentsOf: $0, byReference: true) }

    /// Set just before glance types the password. The chime itself waits for macOS to actually dismiss the lock screen, so it
    /// lands on the unlock rather than on when typing finished (loginwindow still has to verify the password after Return).
    private static var armedUntil: ContinuousClock.Instant?
    /// Long enough to cover typing + password verification; short enough that a later, unrelated unlock never chimes.
    private static let armWindow: Duration = .seconds(5)
    private static var observers: [NSObjectProtocol] = []

    /// The earliest unlock signals first: `shieldWindowLowered` / `screenLockUIIsHidden` arrive 13–24 ms before
    /// `screenIsUnlocked` (see `LockMonitor`). Whichever lands first plays; the rest find it already disarmed.
    private static let unlockSignals = [
        "com.apple.shieldWindowLowered",
        "com.apple.screenLockUIIsHidden",
        "com.apple.screenIsUnlocked",
    ]

    static func armIfEnabled() {
        guard GlanceSettings.shared.playUnlockSound, sound != nil else { return }
        installObserversIfNeeded()
        armedUntil = .now + armWindow
    }

    /// For when the injection didn't go through — a manual unlock right after must not chime.
    static func disarm() {
        armedUntil = nil
    }

    private static func handleUnlockSignal() {
        guard let deadline = armedUntil, ContinuousClock.now <= deadline, let sound else { return }
        armedUntil = nil
        sound.stop() // Rewinds if a previous play is somehow still going.
        sound.play()
    }

    private static func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        for name in unlockSignals {
            observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handleUnlockSignal() }
            })
        }
    }
}
