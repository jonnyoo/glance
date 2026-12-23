//
//  SecureCredentialManager.swift
//  glance
//
//  Two-tier storage on KeychainManager: a Touch-ID-gated session key wraps an ungated encrypted password blob, safe to read
//  anytime — including the lock screen, where no app UI exists to host a Touch ID prompt. After the first Touch ID an ungated
//  copy of the key is remembered, so later launches unlock silently until the session is explicitly locked.
//  Touch ID authorizes the session; nothing yet authorizes each individual unlock beyond that (face recognition will).
//

import Foundation
import CryptoKit
import LocalAuthentication

enum SecureCredentialError: LocalizedError {
    case emptyPassword
    case sessionLocked
    case encryptionFailed
    case decryptionFailed
    case sessionKeyUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyPassword:
            return "Password cannot be empty."
        case .sessionLocked:
            return "Session is locked. Authenticate with Touch ID before storing or using the password."
        case .encryptionFailed:
            return "Encryption failed."
        case .decryptionFailed:
            return "Decryption failed. The stored credential may be corrupted."
        case .sessionKeyUnavailable:
            return "Glance's data was encrypted on another Mac (ex. before a migration or Time Machine restore) and can't be read here. Clear all data on the About page to set Glance up again."
        }
    }
}

extension Notification.Name {
    /// Fires whenever the cached session key changes, so anything encrypted under it (e.g. `FaceEnrollmentStore`) can reload
    /// itself instead of relying on each call site to remember to — a past bug had the sidebar's unlock forget this, leaving
    /// face unlock silently running on stale pre-unlock data.
    static let secureCredentialSessionDidChange = Notification.Name("SecureCredentialManager.sessionDidChange")
}

enum SecureCredentialManager {
    nonisolated private static let sessionKeyAccount = "sessionKey"
    /// Ungated copy of the session key. Exists only between a successful Touch ID and the next `lockSession()`.
    nonisolated private static let rememberedKeyAccount = "rememberedSessionKey"
    nonisolated private static let passwordBlobAccount = "encryptedPassword"

    // MARK: - Session state (thread-safe via NSLock)

    nonisolated private static let sessionLock = NSLock()
    nonisolated(unsafe) private static var _cachedKey: SymmetricKey?
    /// Last unlock or successful `readPassword` — what `SessionAutoLocker` compares against the idle limit. Guarded by
    /// `sessionLock` alongside the key so the two can never be observed out of step.
    nonisolated(unsafe) private static var _lastActivityAt: Date?

    nonisolated static var isSessionUnlocked: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _cachedKey != nil
    }

    /// `nil` whenever the session is locked — there is no activity to age.
    nonisolated static var lastActivityAt: Date? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _lastActivityAt
    }

    nonisolated private static func cachedKey() -> SymmetricKey? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _cachedKey
    }

    nonisolated private static func setCachedKey(_ key: SymmetricKey?) {
        sessionLock.lock()
        let changed = (key != nil) != (_cachedKey != nil)
        _cachedKey = key
        _lastActivityAt = key == nil ? nil : Date()
        sessionLock.unlock()
        // Posted after releasing the lock — observers may call back into `isSessionUnlocked` (re-acquiring it) from a
        // background thread, so posting while still locked risks a real self-deadlock, not a theoretical one.
        guard changed else { return }
        NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
    }

    /// Resets the idle countdown on each successful use, so an actively-used session never auto-locks.
    nonisolated private static func recordActivity() {
        sessionLock.lock()
        if _cachedKey != nil { _lastActivityAt = Date() }
        sessionLock.unlock()
    }

    // MARK: - Generic session-key crypto (shared by passwords here and face embeddings in SecureFaceStore; requires an unlocked session)

    nonisolated static func encrypt(_ plaintext: Data) throws -> Data {
        guard let key = cachedKey() else { throw SecureCredentialError.sessionLocked }
        do {
            let sealed = try AES.GCM.seal(plaintext, using: key)
            guard let combined = sealed.combined else { throw SecureCredentialError.encryptionFailed }
            return combined
        } catch {
            throw SecureCredentialError.encryptionFailed
        }
    }

    nonisolated static func decrypt(_ ciphertext: Data) throws -> Data {
        guard let key = cachedKey() else { throw SecureCredentialError.sessionLocked }
        do {
            let sealed = try AES.GCM.SealedBox(combined: ciphertext)
            return try AES.GCM.open(sealed, using: key)
        } catch {
            throw SecureCredentialError.decryptionFailed
        }
    }

    // MARK: - Public API

    nonisolated static func hasStoredPassword() -> Bool {
        KeychainManager.exists(account: passwordBlobAccount)
    }

    /// Restores the remembered session key without a prompt when there is one. Otherwise prompts Touch ID (or the Mac password)
    /// once, unwraps the session key — creating it Touch-ID-gated on first run — and remembers it for later launches.
    /// Must succeed before `savePassword`/`readPassword`.
    nonisolated static func unlockSession(reason: String) async throws {
        if cachedKey() != nil { return }

        if let data = try? KeychainManager.read(account: rememberedKeyAccount) {
            setCachedKey(SymmetricKey(data: data))
            return
        }

        let context = LAContext()
        do {
            _ = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            throw KeychainError.authenticationFailed
        }

        // With an already-authenticated context this read can't prompt or be cancelled, so `itemNotFound` genuinely means
        // there is no key — unlike an interactive lookup, where a cancelled prompt also reported `errSecItemNotFound`.
        do {
            rememberAndCache(try KeychainManager.read(account: sessionKeyAccount, context: context))
            return
        } catch KeychainError.itemNotFound {
            // Fall through to first-run creation.
        }

        // No key at all, but minting one is still destructive if data is already encrypted under a previous key (e.g. a
        // re-signed dev build) — refuse rather than silently render it unreadable forever.
        guard !hasSessionEncryptedData else {
            setSessionKeyMissing(true)
            throw SecureCredentialError.sessionKeyUnavailable
        }

        let key = SymmetricKey(size: .bits256)
        let access = try KeychainManager.makeUserPresenceAccessControl()
        try KeychainManager.save(
            account: sessionKeyAccount,
            data: key.withUnsafeBytes { Data($0) },
            accessControl: access
        )

        // Read back through the gated path rather than trusting the write — proves the item is really readable with this
        // authentication. Reuses `context`, so no second prompt.
        rememberAndCache(try KeychainManager.read(account: sessionKeyAccount, context: context))
    }

    /// Failing to remember isn't an unlock failure — it only means the next launch asks for Touch ID again.
    nonisolated private static func rememberAndCache(_ keyData: Data) {
        try? KeychainManager.save(account: rememberedKeyAccount, data: keyData)
        setCachedKey(SymmetricKey(data: keyData))
    }

    /// Checked without needing the key itself, so this stays answerable precisely when the key can't be read.
    nonisolated static var hasSessionEncryptedData: Bool {
        KeychainManager.exists(account: passwordBlobAccount) || SecureFaceStore.exists
    }

    /// True once `unlockSession` has found encrypted data with no session key to read it — the state it refuses with
    /// `.sessionKeyUnavailable`. Typical after Migration Assistant or a Time Machine restore: the key is `ThisDeviceOnly` and
    /// stays on the old Mac, while the face store file (and possibly the password blob) comes across. Nothing can ever read
    /// that data again, so the only way forward is clearing it.
    ///
    /// Recorded by the unlock rather than queried, deliberately: any lookup of the user-presence session key outside an
    /// authenticated context — even an attributes-only existence check — raises its own Touch ID prompt. Only the unlock's
    /// already-authenticated read can tell "missing" apart without one.
    nonisolated static var isSessionKeyMissing: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _sessionKeyMissing
    }

    nonisolated(unsafe) private static var _sessionKeyMissing = false

    nonisolated private static func setSessionKeyMissing(_ missing: Bool) {
        sessionLock.lock(); defer { sessionLock.unlock() }
        _sessionKeyMissing = missing
    }

    /// Clears the cached session key and forgets the remembered copy, so turning Glance off (or the idle limit) sticks across
    /// relaunches. Next save/read requires Touch ID again.
    nonisolated static func lockSession() {
        try? KeychainManager.delete(account: rememberedKeyAccount)
        setCachedKey(nil)
    }

    /// Encrypts and stores `passwordBytes`. Requires an unlocked session —
    /// call `unlockSession(reason:)` first. Blocking; call from a background task.
    nonisolated static func savePassword(_ passwordBytes: Data) throws {
        guard !passwordBytes.isEmpty else { throw SecureCredentialError.emptyPassword }
        let combined = try encrypt(passwordBytes)
        try KeychainManager.save(account: passwordBlobAccount, data: combined)
    }

    /// No separate Touch ID prompt — only the session key was gated, at unlock time. Caller MUST zero the returned bytes via
    /// `.resetBytes(in:)` after use. Blocking; call from a background task.
    nonisolated static func readPassword() throws -> Data {
        guard cachedKey() != nil else { throw SecureCredentialError.sessionLocked }
        let ciphertext = try KeychainManager.read(account: passwordBlobAccount)
        let plaintext = try decrypt(ciphertext)
        // Only on success: a failed read shouldn't extend the idle window.
        recordActivity()
        return plaintext
    }

    /// Deletes every Keychain item and clears the cached session key. The remembered copy goes before the session key: outliving
    /// it would let new data be encrypted under a key that no longer has a Touch-ID-gated original.
    nonisolated static func deletePassword() throws {
        try KeychainManager.delete(account: passwordBlobAccount)
        try KeychainManager.delete(account: rememberedKeyAccount)
        try KeychainManager.delete(account: sessionKeyAccount)
        setSessionKeyMissing(false)
        setCachedKey(nil)
    }
}
