//
//  TrustedPlace.swift
//  glance
//
//  The two kinds of rule Places can hold. Either one matching makes the Mac's current spot trusted — see `PlacesMonitor`.
//

import Foundation

/// A Wi-Fi network trusted by name alone, so every access point of a mesh network counts. Anyone can broadcast the same
/// name, which is why Places is a "where Glance runs" limit rather than a security guarantee.
struct TrustedNetwork: Codable, Identifiable, Hashable {
    var id = UUID()
    var ssid: String
    var addedAt = Date()
}

/// A circle around where the Mac was when the user added it. Mac location comes from Wi-Fi positioning (no GPS), so
/// radii start at 100 m — anything tighter is below the fix's own accuracy.
struct TrustedLocation: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var radius: PlaceRadius
    var addedAt = Date()
}

enum PlaceRadius: Int, Codable, CaseIterable, Identifiable {
    /// Tight: needs a fix accurate to 50 m both to save and on every check,
    /// which Wi-Fi positioning often can't give — expect more pauses.
    case extraSmall = 50
    /// The default.
    case small = 100
    case medium = 250
    case large = 500

    var id: Int { rawValue }

    var meters: Double { Double(rawValue) }

    var title: String { "\(rawValue) m" }
}
