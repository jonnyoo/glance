//
//  PlacesMonitor.swift
//  glance
//
//  Keeps one cached answer — "may Face Unlock run here?" — up to date in the background, so the unlock path only ever reads
//  a Bool and never waits on the network or a location fix. Fails closed: whenever Places is on and the answer isn't a
//  confirmed match (no permission, just woke, unknown network), Face Unlock stays off.
//
//  Since macOS Sonoma the Wi-Fi network name is only readable with Location Services permission, so one grant covers both
//  rule types. Mac location comes from Wi-Fi positioning (no GPS): tens of metres accurate, seconds to a fresh fix, which is
//  why the network is the fast path and location the secondary one.
//

import AppKit
import CoreLocation
import CoreWLAN
import Observation
import os

enum PlacesTrustReason: Equatable {
    case network(String)
    case location(String)
}

enum PlacesGate: Equatable {
    /// Places is off — Face Unlock runs everywhere, as before.
    case notRequired
    case trusted(PlacesTrustReason)
    /// Just woke (or about to sleep): the network and location from before sleep no longer count, and the new ones aren't
    /// confirmed yet. Blocks like `.untrusted`; only shown differently.
    case pending
    case untrusted
    /// Places is on but Location access is missing, so neither rule can be checked.
    case noPermission
}

enum PlacesError: LocalizedError {
    case noPermission
    case noFix
    case inaccurate(meters: Int)

    var errorDescription: String? {
        switch self {
        case .noPermission:
            return String(localized: "Glance needs Location access to add a location.")
        case .noFix:
            return String(localized: "Couldn't find this Mac's location. Make sure Wi-Fi is on and try again.")
        case .inaccurate(let meters):
            return "This Mac's location is only accurate to about \(meters) m right now. Choose a larger radius or try again."
        }
    }
}

@Observable
@MainActor
final class PlacesMonitor {
    private(set) var authorization: CLAuthorizationStatus
    private(set) var currentSSID: String?
    /// Only fixes taken since the last wake are kept — one from before sleep may be from somewhere else entirely.
    private(set) var lastFix: CLLocation?
    private(set) var gate: PlacesGate = .notRequired
    /// Set by "Turn on" while Location access is still undecided or denied; finishes turning on once access is granted.
    private(set) var isTurnOnPending = false

    /// The only thing the unlock path reads.
    var allowsUnlock: Bool {
        switch gate {
        case .notRequired, .trusted: return true
        case .pending, .untrusted, .noPermission: return false
        }
    }

    /// macOS has a single granted state (no "when in use").
    var isAuthorized: Bool {
        authorization == .authorizedAlways
    }

    /// `.denied` also covers Location Services being switched off system-wide.
    var isPermissionDenied: Bool {
        authorization == .denied || authorization == .restricted
    }

    /// For AppKit code (the status item) that follows the gate without observing.
    @ObservationIgnored var onGateChanged: (() -> Void)?

    @ObservationIgnored private let locationManager = CLLocationManager()
    @ObservationIgnored private let locationDelegate = LocationDelegateProxy()
    @ObservationIgnored private let wifiDelegate = WiFiEventProxy()
    @ObservationIgnored private var isMonitoringWiFi = false
    @ObservationIgnored private var isMonitoringSignificantChanges = false
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var distributedObservers: [NSObjectProtocol] = []

    /// Between `willSleep` and wake nothing about where the Mac is can be trusted.
    @ObservationIgnored private var isAsleep = false
    /// Fixes older than this are from before the most recent wake (or launch) and are ignored.
    @ObservationIgnored private var lastWakeAt = Date()
    /// Keeps the gate on `.pending` (rather than `.untrusted`) for a short while after wake, purely for display.
    @ObservationIgnored private var isSettlingAfterWake = false
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    private static let wakeSettleDuration: Duration = .seconds(15)
    /// For the "wake → network name available" timing log.
    @ObservationIgnored private var wakeInstant: ContinuousClock.Instant?

    /// Callers of `freshFix()` waiting on the next location update.
    @ObservationIgnored private var fixWaiters: [UUID: CheckedContinuation<CLLocation, Error>] = [:]
    private static let fixTimeout: Duration = .seconds(15)

    private static let logger = Logger(subsystem: "com.jonathan.glance", category: "places")

    init() {
        authorization = locationManager.authorizationStatus
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        locationManager.delegate = locationDelegate
        locationDelegate.onAuthorizationChange = { [weak self] in self?.handleAuthorizationChange() }
        locationDelegate.onLocations = { [weak self] locations in self?.handleLocations(locations) }
        locationDelegate.onFailure = { [weak self] error in self?.handleLocationFailure(error) }
        wifiDelegate.onChange = { [weak self] in self?.refreshSSID() }

        observeSystemEvents()
        observeSettings()
        applyMonitoringState()
        // Compute the real gate now — left at its `.notRequired` placeholder, a launch with Places on would allow unlocks
        // until the first event arrived.
        refreshSSID()
    }

    // MARK: - Turning on / permission

    /// The intro page's "Turn on": asks for Location access if needed, then switches Places on and trusts the current
    /// network so Glance keeps working where the user is right now.
    func turnOn() {
        if isAuthorized {
            completeTurnOn()
        } else {
            isTurnOnPending = true
            if authorization == .notDetermined {
                NSApp.activate()
                locationManager.requestWhenInUseAuthorization()
            } else {
                openLocationSettings()
            }
        }
    }

    /// Leaving the page abandons a turn-on that was waiting on permission, so granting Location access later for some
    /// other reason doesn't switch Places on out of nowhere.
    func cancelPendingTurnOn() {
        isTurnOnPending = false
    }

    func turnOff() {
        isTurnOnPending = false
        GlanceSettings.shared.placesEnabled = false
    }

    func openLocationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") else { return }
        NSWorkspace.shared.open(url)
    }

    private func completeTurnOn() {
        isTurnOnPending = false
        GlanceSettings.shared.placesEnabled = true
        // Re-reads the network name itself, now that Places is on.
        addCurrentNetwork()
    }

    // MARK: - Editing rules

    var canAddCurrentNetwork: Bool {
        guard let currentSSID else { return false }
        return !GlanceSettings.shared.trustedNetworks.contains { $0.ssid == currentSSID }
    }

    func addCurrentNetwork() {
        refreshSSID()
        guard canAddCurrentNetwork, let currentSSID else { return }
        GlanceSettings.shared.trustedNetworks.append(TrustedNetwork(ssid: currentSSID))
    }

    func removeNetwork(_ network: TrustedNetwork) {
        GlanceSettings.shared.trustedNetworks.removeAll { $0.id == network.id }
    }

    /// Takes a fix and builds the place from it, without saving — the caller
    /// saves it with `addLocation(_:)` when it's ready to show the new row.
    func locateCurrentPlace(name: String, radius: PlaceRadius) async throws -> TrustedLocation {
        let fix = try await freshFix()
        guard fix.horizontalAccuracy <= radius.meters else {
            throw PlacesError.inaccurate(meters: Int(fix.horizontalAccuracy.rounded()))
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return TrustedLocation(
            name: trimmed.isEmpty ? "Location \(GlanceSettings.shared.trustedLocations.count + 1)" : trimmed,
            latitude: fix.coordinate.latitude,
            longitude: fix.coordinate.longitude,
            radius: radius
        )
    }

    func addLocation(_ location: TrustedLocation) {
        GlanceSettings.shared.trustedLocations.append(location)
    }

    func removeLocation(_ location: TrustedLocation) {
        GlanceSettings.shared.trustedLocations.removeAll { $0.id == location.id }
    }

    /// A fix taken in the last 30 s, or the next one to arrive. Throws after `fixTimeout` without one.
    private func freshFix() async throws -> CLLocation {
        guard isAuthorized else { throw PlacesError.noPermission }
        if let lastFix, lastFix.timestamp.timeIntervalSinceNow > -30 {
            return lastFix
        }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            fixWaiters[id] = continuation
            locationManager.requestLocation()
            Task { [weak self] in
                try? await Task.sleep(for: Self.fixTimeout)
                self?.fixWaiters.removeValue(forKey: id)?.resume(throwing: PlacesError.noFix)
            }
        }
    }

    // MARK: - Inputs

    private func handleAuthorizationChange() {
        authorization = locationManager.authorizationStatus
        Self.logger.info("Location authorization: \(self.authorization.rawValue, privacy: .public)")
        if isAuthorized, isTurnOnPending {
            completeTurnOn()
        }
        applyMonitoringState()
        refreshSSID()
        if !isAuthorized {
            failFixWaiters(PlacesError.noPermission)
        }
    }

    private func handleLocations(_ locations: [CLLocation]) {
        guard let newest = locations.max(by: { $0.timestamp < $1.timestamp }) else { return }
        for (_, waiter) in fixWaiters { waiter.resume(returning: newest) }
        fixWaiters.removeAll()
        // A fix from before the last wake may have been taken somewhere else.
        guard !isAsleep, newest.timestamp >= lastWakeAt else { return }
        lastFix = newest
        recompute()
    }

    private func handleLocationFailure(_ error: Error) {
        Self.logger.info("Location request failed: \(error.localizedDescription, privacy: .public)")
        // kCLErrorLocationUnknown is transient — Core Location keeps trying and will deliver a later fix.
        if (error as? CLError)?.code == .locationUnknown { return }
        failFixWaiters(PlacesError.noFix)
    }

    private func failFixWaiters(_ error: Error) {
        for (_, waiter) in fixWaiters { waiter.resume(throwing: error) }
        fixWaiters.removeAll()
    }

    private func refreshSSID() {
        // Without Location access macOS returns nil here anyway; don't touch CoreWLAN at all when Places is off.
        // Never while asleep: the screen lock that macOS fires on the way into sleep would otherwise re-read the
        // pre-sleep network and mark it trusted for the whole sleep — the network must be re-confirmed on wake.
        let ssid = !isAsleep && (GlanceSettings.shared.placesEnabled || isTurnOnPending) && isAuthorized
            ? CWWiFiClient.shared().interface()?.ssid()
            : nil
        if let wakeInstant, ssid != nil {
            let elapsedMs = Int((ContinuousClock.now - wakeInstant) / .milliseconds(1))
            Self.logger.info("Wake → network name available after \(elapsedMs, privacy: .public) ms")
            self.wakeInstant = nil
        }
        if ssid != currentSSID {
            currentSSID = ssid
            requestLocationIfNeeded()
        }
        recompute()
    }

    private func requestLocationIfNeeded() {
        guard hasActiveLocationRules, !isAsleep else { return }
        locationManager.requestLocation()
    }

    private var hasActiveLocationRules: Bool {
        GlanceSettings.shared.placesEnabled && isAuthorized && !GlanceSettings.shared.trustedLocations.isEmpty
    }

    private func observeSystemEvents() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillSleep() }
        })
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWake() }
            })
        }
        // Refreshing on lock means the cached answer is as current as possible right when it's about to be needed.
        distributedObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSSID()
                self?.requestLocationIfNeeded()
            }
        })
    }

    private func handleWillSleep() {
        isAsleep = true
        currentSSID = nil
        lastFix = nil
        recompute()
    }

    /// Display wake and system wake both land here within ~100 ms of each other; only the first after a sleep matters.
    private func handleWake() {
        guard isAsleep else {
            refreshSSID()
            return
        }
        isAsleep = false
        lastWakeAt = Date()
        wakeInstant = .now
        isSettlingAfterWake = true
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.wakeSettleDuration)
            guard !Task.isCancelled else { return }
            self?.isSettlingAfterWake = false
            self?.recompute()
        }
        refreshSSID()
        requestLocationIfNeeded()
    }

    /// Re-subscribes on every change — `withObservationTracking` only fires once per registration.
    private func observeSettings() {
        withObservationTracking {
            let settings = GlanceSettings.shared
            _ = settings.placesEnabled
            _ = settings.trustedNetworks
            _ = settings.trustedLocations
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeSettings()
                self?.applyMonitoringState()
                self?.refreshSSID()
                self?.requestLocationIfNeeded()
            }
        }
    }

    /// Wi-Fi events and significant-change location updates only run while there's something to check.
    private func applyMonitoringState() {
        let settings = GlanceSettings.shared
        let wantsWiFi = (settings.placesEnabled || isTurnOnPending) && isAuthorized
        if wantsWiFi != isMonitoringWiFi {
            let client = CWWiFiClient.shared()
            if wantsWiFi {
                client.delegate = wifiDelegate
                do {
                    try client.startMonitoringEvent(with: .ssidDidChange)
                    try client.startMonitoringEvent(with: .linkDidChange)
                } catch {
                    Self.logger.error("Wi-Fi event monitoring failed: \(error.localizedDescription, privacy: .public)")
                }
            } else {
                try? client.stopMonitoringAllEvents()
                client.delegate = nil
            }
            isMonitoringWiFi = wantsWiFi
        }

        let wantsLocation = hasActiveLocationRules
        if wantsLocation != isMonitoringSignificantChanges {
            if wantsLocation {
                locationManager.startMonitoringSignificantLocationChanges()
            } else {
                locationManager.stopMonitoringSignificantLocationChanges()
                lastFix = nil
            }
            isMonitoringSignificantChanges = wantsLocation
        }
    }

    // MARK: - Gate

    private func recompute() {
        let settings = GlanceSettings.shared
        let newGate: PlacesGate
        if !settings.placesEnabled {
            newGate = .notRequired
        } else if !isAuthorized {
            newGate = .noPermission
        } else if let ssid = currentSSID, settings.trustedNetworks.contains(where: { $0.ssid == ssid }) {
            newGate = .trusted(.network(ssid))
        } else if let fix = lastFix, let place = settings.trustedLocations.first(where: { Self.fix(fix, isInside: $0) }) {
            newGate = .trusted(.location(place.name))
        } else if isAsleep || isSettlingAfterWake {
            newGate = .pending
        } else {
            newGate = .untrusted
        }

        if newGate != .pending, newGate != .untrusted { isSettlingAfterWake = false }
        guard newGate != gate else { return }
        Self.logger.info("Places gate: \(String(describing: self.gate), privacy: .public) → \(String(describing: newGate), privacy: .public)")
        gate = newGate
        onGateChanged?()
    }

    /// A fix only counts when it's at least as precise as the circle it's being tested against.
    private static func fix(_ fix: CLLocation, isInside place: TrustedLocation) -> Bool {
        guard fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= place.radius.meters else { return false }
        let center = CLLocation(latitude: place.latitude, longitude: place.longitude)
        return fix.distance(from: center) <= place.radius.meters
    }
}

// MARK: - Delegate proxies

/// Core Location calls back on the thread the manager was created on — the main thread here (`PlacesMonitor` is
/// main-actor) — so handlers run synchronously via `assumeIsolated`.
private nonisolated final class LocationDelegateProxy: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    @MainActor var onAuthorizationChange: (() -> Void)?
    @MainActor var onLocations: (([CLLocation]) -> Void)?
    @MainActor var onFailure: ((Error) -> Void)?

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { onAuthorizationChange?() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated { onLocations?(locations) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated { onFailure?(error) }
    }
}

/// CoreWLAN delivers events on its own queue; they're only a "something changed" signal, so hop to main and re-read.
private nonisolated final class WiFiEventProxy: NSObject, CWEventDelegate, @unchecked Sendable {
    @MainActor var onChange: (() -> Void)?

    func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor in onChange?() }
    }

    func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor in onChange?() }
    }
}
