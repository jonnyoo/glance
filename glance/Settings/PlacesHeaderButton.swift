//
//  PlacesHeaderButton.swift
//  glance
//
//  Header pill beside `SessionLockButton`, shown while Places is on: where Glance thinks this Mac is (the trusted network
//  or location name), or a crossed-out arrow and "Not trusted". Clicking it jumps to the Places tab.
//

import SwiftUI

struct PlacesHeaderButton: View {
    var placesMonitor: PlacesMonitor
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: isTrusted ? "location.fill" : "location.slash.fill")
                    .font(.system(size: 12))
                    .contentTransition(.symbolEffect(.replace))

                Text(Self.shortened(label))
                    .font(SettingsMetrics.headerButtonFont)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
            .foregroundStyle(SettingsMetrics.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: SettingsMetrics.headerButtonHeight)
            .background(Capsule().fill(SettingsMetrics.rowColor))
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Hugs its text instead of taking the width the header's Spacer offers.
        .fixedSize()
        .help("Open Places settings")
        .animation(SettingsMetrics.stateTransitionAnimation, value: placesMonitor.gate)
    }

    /// Caps long names with a middle ellipsis. Done on the string rather than with a max-width frame, since a flexible
    /// frame would stretch the pill to that width even for a one-letter name.
    private static func shortened(_ text: String, limit: Int = 22) -> String {
        guard text.count > limit else { return text }
        let half = (limit - 1) / 2
        return String(text.prefix(half)) + "…" + String(text.suffix(half))
    }

    private var isTrusted: Bool {
        if case .trusted = placesMonitor.gate { return true }
        return false
    }

    private var label: String {
        switch placesMonitor.gate {
        case .trusted(.network(let ssid)): return ssid
        case .trusted(.location(let name)): return name
        case .pending: return String(localized: "Checking…")
        case .untrusted: return String(localized: "Not trusted")
        case .noPermission: return String(localized: "Location off")
        case .notRequired: return ""
        }
    }
}
