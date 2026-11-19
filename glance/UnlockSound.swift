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
    private static let sound: NSSound? = Bundle.main
        .url(forResource: "unlocksound", withExtension: "mp3")
        .flatMap { NSSound(contentsOf: $0, byReference: true) }

    static func playIfEnabled() {
        guard GlanceSettings.shared.playUnlockSound, let sound else { return }
        sound.stop() // Rewinds if a previous play is somehow still going.
        sound.play()
    }
}
