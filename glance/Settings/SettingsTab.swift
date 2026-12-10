//
//  SettingsTab.swift
//  glance
//
//  The tab bar's tab list. Debug-only Face Lab — the remaining live test
//  harness, kept for ongoing tuning — is appended only once revealed.
//

import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
    case general
    case yourFace
    case password
    case camera
    case recognition
    case places
    case about
    case debugFaceLab

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return String(localized: "General")
        case .yourFace: return String(localized: "Face")
        case .password: return String(localized: "Password")
        case .camera: return String(localized: "Camera")
        case .recognition: return String(localized: "Recognition")
        case .places: return String(localized: "Places")
        case .about: return String(localized: "About")
        case .debugFaceLab: return String(localized: "Face Lab")
        }
    }

    /// `.yourFace` uses the menu bar mark (`MenuBarIcon`) — SF Symbols has no equivalent.
    /// Every other tab is a built-in symbol; see `SettingsTabIcon`.
    var icon: SettingsTabIcon {
        switch self {
        case .general: return .system("gearshape.fill")
        case .yourFace: return .asset("MenuBarIcon")
        case .password: return .system("lock.fill")
        case .camera: return .system("video.fill")
        case .recognition: return .system("sparkle")
        case .places: return .system("location.fill")
        case .about: return .system("info.circle.fill")
        case .debugFaceLab: return .system("flask")
        }
    }

    /// Tabs in tab bar order, minus `.debugFaceLab` unless it's been
    /// unlocked this launch — see `AppEnvironment.isDebugSectionRevealed`.
    static func visibleTabs(includingDebug: Bool) -> [SettingsTab] {
        includingDebug ? allCases : allCases.filter { $0 != .debugFaceLab }
    }
}
