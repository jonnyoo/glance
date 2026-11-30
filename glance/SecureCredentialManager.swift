//
//  SecureCredentialManager.swift
//  glance
//
//  Two-tier storage on KeychainManager: an AES-256 key stored in macOS Keychain
//  encrypts both the stored Mac password and enrolled face embeddings via AES-GCM.
//  Loaded automatically on demand so Face Unlock remains active across launches and reboots.
//

import Foundation
import CryptoKit
import Security

enum SecureCredentialError: LocalizedError {
    case emptyPassword
    case encryptionFailed
    case decryptionFailed
    case sessionKeyUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyPassword:
            return "Password cannot be empty."
        case .encryptionFailed:
            return "Encryption failed."
        case .decryptionFailed:
            return "Decryption failed. The stored credential may be corrupted."
        case .sessionKeyUnavailable:
            return "The session key is missing, but encrypted data still exists that only it could read. Nothing has been deleted. Reset old face data on the Password tab to start fresh."
        }
    }
}

enum SecureCredentialManager {
    nonisolated private static let sessionKeyAccount = "sessionKey"
    nonisolated private static let passwordBlobAccount = "encryptedPassword"

    // MARK: - Cached key (thread-safe via NSLock)

    nonisolated private static let keyLock = NSLock()
    nonisolated(unsafe) private static var _cachedKey: SymmetricKey?

    nonisolated private static func cachedKey() -> SymmetricKey? {
        keyLock.lock(); defer { keyLock.unlock() }
        return _cachedKey
    }

    nonisolated private static func setCachedKey(_ key: SymmetricKey?) {
        keyLock.lock()
        _cachedKey = key
        keyLock.unlock()
    }

    /// Loads the Keychain-stored AES key into memory if present.
    /// Throws `sessionKeyUnavailable` if encrypted data exists without a readable key.
    nonisolated static func loadSessionKeyIfNeeded() throws {
        if cachedKey() != nil { return }
        if KeychainManager.exists(account: sessionKeyAccount) {
            let data = try KeychainManager.read(account: sessionKeyAccount)
            setCachedKey(SymmetricKey(data: data))
            return
        }
        if hasSessionEncryptedData {
            throw SecureCredentialError.sessionKeyUnavailable
        }
    }

    /// Returns the Keychain-stored AES key, creating and persisting one if nothing is stored yet.
    nonisolated static func ensureSessionKey() throws -> SymmetricKey {
        if let key = cachedKey() { return key }
        if KeychainManager.exists(account: sessionKeyAccount) {
            let data = try KeychainManager.read(account: sessionKeyAccount)
            let key = SymmetricKey(data: data)
            setCachedKey(key)
            return key
        }

        // Refuse to mint a new key when orphaned encrypted data exists from another signature.
        guard !hasSessionEncryptedData else {
            throw SecureCredentialError.sessionKeyUnavailable
        }

        let key = SymmetricKey(size: .bits256)
        try KeychainManager.save(
            account: sessionKeyAccount,
            data: key.withUnsafeBytes { Data($0) }
        )
        let readBack = try KeychainManager.read(account: sessionKeyAccount)
        let verifiedKey = SymmetricKey(data: readBack)
        setCachedKey(verifiedKey)
        return verifiedKey
    }

    // MARK: - Generic session-key crypto (shared by passwords and SecureFaceStore)

    nonisolated static func encrypt(_ plaintext: Data) throws -> Data {
        let key = try ensureSessionKey()
        do {
            let sealed = try AES.GCM.seal(plaintext, using: key)
            guard let combined = sealed.combined else { throw SecureCredentialError.encryptionFailed }
            return combined
        } catch {
            throw SecureCredentialError.encryptionFailed
        }
    }

    nonisolated static func decrypt(_ ciphertext: Data) throws -> Data {
        try loadSessionKeyIfNeeded()
        guard let key = cachedKey() else { throw SecureCredentialError.sessionKeyUnavailable }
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

    /// Checked without needing the key itself, so this stays answerable precisely when the key can't be read.
    nonisolated static var hasSessionEncryptedData: Bool {
        KeychainManager.exists(account: passwordBlobAccount) || SecureFaceStore.exists
    }

    /// True when an encrypted face store exists on disk from a different signing identity
    /// whose session key is missing and no password is stored in this build's Keychain partition.
    nonisolated static var hasOrphanedEncryptedFaceStore: Bool {
        !KeychainManager.exists(account: sessionKeyAccount) && !hasStoredPassword() && SecureFaceStore.exists
    }

    /// Encrypts and stores `passwordBytes`. Blocking; call from a background task.
    nonisolated static func savePassword(_ passwordBytes: Data) throws {
        guard !passwordBytes.isEmpty else { throw SecureCredentialError.emptyPassword }
        let combined = try encrypt(passwordBytes)
        try KeychainManager.save(account: passwordBlobAccount, data: combined)
    }

    /// Reads and decrypts the stored password. Caller MUST zero the returned bytes via
    /// `.resetBytes(in:)` after use. Blocking; call from a background task.
    nonisolated static func readPassword() throws -> Data {
        let ciphertext = try KeychainManager.read(account: passwordBlobAccount)
        return try decrypt(ciphertext)
    }

    /// Deletes both Keychain items and clears the cached key.
    nonisolated static func deletePassword() throws {
        try KeychainManager.delete(account: passwordBlobAccount)
        try KeychainManager.delete(account: sessionKeyAccount)
        setCachedKey(nil)
    }
}
