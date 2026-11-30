//
//  UnlockActivityLog.swift
//  glance
//
//  Privacy-safe in-memory log of recent unlock attempts (max 20 entries).
//  Stores timestamps, target kind, outcome label, and optional non-sensitive tags only;
//  never persists to disk and never records images, passwords, or window text.
//

import Foundation
import Observation

nonisolated enum UnlockActivityTarget: Sendable {
    case lockScreen
    case terminalSudo
    case systemDialog

    var title: String {
        switch self {
        case .lockScreen: return "Lock Screen"
        case .terminalSudo: return "Terminal sudo"
        case .systemDialog: return "System Dialog"
        }
    }

    var symbolName: String {
        switch self {
        case .lockScreen: return "lock.fill"
        case .terminalSudo: return "terminal.fill"
        case .systemDialog: return "key.fill"
        }
    }
}

nonisolated struct UnlockActivityEntry: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let target: UnlockActivityTarget
    let outcomeLabel: String
    let succeeded: Bool
    let detail: String?

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        target: UnlockActivityTarget,
        outcomeLabel: String,
        succeeded: Bool,
        detail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.target = target
        self.outcomeLabel = outcomeLabel
        self.succeeded = succeeded
        self.detail = detail
    }
}

@Observable
@MainActor
final class UnlockActivityLog {
    private static let maxEntries = 20

    private(set) var entries: [UnlockActivityEntry] = []

    func record(
        target: UnlockActivityTarget,
        outcomeLabel: String,
        succeeded: Bool,
        detail: String? = nil
    ) {
        let entry = UnlockActivityEntry(
            target: target,
            outcomeLabel: outcomeLabel,
            succeeded: succeeded,
            detail: detail
        )
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }
}
