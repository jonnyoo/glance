//
//  PlacesSettingsPage.swift
//  glance
//
//  Off: an intro explaining Places with a "Turn on" button that asks for Location access. On: where Glance is allowed to
//  run right now, plus the trusted Wi-Fi networks and locations. The gate itself lives in `PlacesMonitor`. Like the other
//  gated pages, the whole page is behind the Glance session ("Glance is off" → Touch ID) — trusting a place loosens where
//  Face Unlock runs, so it shouldn't be editable by anyone who merely has the Mac unlocked.
//

import CoreLocation
import SwiftUI

struct PlacesSettingsPage: View {
    var placesMonitor: PlacesMonitor
    @Bindable var pocController: POCController
    @Bindable private var settings = GlanceSettings.shared

    @State private var isUnlocking = false
    @State private var sessionError: String?

    /// Read from `POCController`, not a local copy — the session can be auto-locked while this page is visible.
    private var isSessionUnlocked: Bool { pocController.isSessionUnlocked }

    @State private var isAddingLocation = false
    @State private var newLocationName = ""
    @State private var newLocationRadius: PlaceRadius = .small
    @State private var isFindingLocation = false
    @State private var locationError: String?

    private var isOn: Bool { settings.placesEnabled }

    var body: some View {
        ZStack(alignment: .top) {
            lockedState
                .opacity(isSessionUnlocked ? 0 : 1)
                .allowsHitTesting(!isSessionUnlocked)
                .accessibilityHidden(isSessionUnlocked)

            unlockedState
                .opacity(isSessionUnlocked ? 1 : 0)
                .allowsHitTesting(isSessionUnlocked)
                .accessibilityHidden(!isSessionUnlocked)
        }
        .animation(SettingsMetrics.stateTransitionAnimation, value: isSessionUnlocked)
        // Light ribbons rise behind the "Turn on" intro — not the locked
        // prompt, and not once Places is on. See SettingsLightSweep.
        .preference(key: SettingsLightSweepKey.self, value: isSessionUnlocked && !isOn)
        .onAppear { pocController.refreshCredentialStatus() }
        .onChange(of: isSessionUnlocked) { _, unlocked in
            guard !unlocked else { return }
            placesMonitor.cancelPendingTurnOn()
            cancelAddingLocation()
        }
        // Unlock flows can run in the notch, outside this view, so re-check once one closes.
        .onChange(of: NotchOverlayController.shared.phase) { _, newPhase in
            guard newPhase == .closed else { return }
            pocController.refreshCredentialStatus()
        }
        .onDisappear {
            placesMonitor.cancelPendingTurnOn()
            cancelAddingLocation()
        }
    }

    // MARK: - Locked

    private var lockedState: some View {
        GlanceOffStateView(isUnlocking: isUnlocking, error: sessionError, action: unlock)
    }

    private func unlock() {
        isUnlocking = true
        sessionError = nil
        Task {
            await pocController.unlockSession()
            sessionError = pocController.sessionError
            isUnlocking = false
        }
    }

    // MARK: - Unlocked

    private var unlockedState: some View {
        ZStack(alignment: .top) {
            introState
                .opacity(isOn ? 0 : 1)
                .allowsHitTesting(!isOn)
                .accessibilityHidden(isOn)

            enabledState
                .opacity(isOn ? 1 : 0)
                .allowsHitTesting(isOn)
                .accessibilityHidden(!isOn)
        }
        .animation(SettingsMetrics.stateTransitionAnimation, value: isOn)
        .animation(SettingsMetrics.stateTransitionAnimation, value: placesMonitor.isPermissionDenied)
    }

    // MARK: - Off

    private var introState: some View {
        SettingsIntroView(
            icon: "location.fill",
            title: "Places",
            subtitle: "Only use Glance at trusted\nplaces or on trusted networks.",
            buttonTitle: introButtonTitle,
            isButtonEnabled: !isWaitingForPermission,
            warning: placesMonitor.isPermissionDenied
                ? "Glance needs Location access to see which Wi-Fi network you're on and where your Mac is. Turn it on in System Settings → Privacy & Security → Location Services."
                : nil,
            action: placesMonitor.turnOn
        )
    }

    /// The system prompt is up; a second press would do nothing.
    private var isWaitingForPermission: Bool {
        placesMonitor.isTurnOnPending && placesMonitor.authorization == .notDetermined
    }

    private var introButtonTitle: String {
        if isWaitingForPermission { return "Waiting for permission…" }
        return placesMonitor.isPermissionDenied ? "Open System Settings" : "Turn on"
    }

    // MARK: - On

    private var enabledState: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            if !placesMonitor.isAuthorized {
                permissionBanner
            }

            SettingsGroup {
                statusRow
                SettingsGroupDivider()
                SettingsRowContent(title: "Only use Glance in trusted places") {
                    GlanceToggle(isOn: Binding(
                        get: { settings.placesEnabled },
                        set: { newValue in
                            if newValue { placesMonitor.turnOn() } else { placesMonitor.turnOff() }
                        }
                    ))
                }
                SettingsGroupDivider()
                SettingsRowContent(title: "Indicate on lock screen") {
                    GlanceToggle(isOn: $settings.placesShowsLockScreenNotice)
                }
            }

            sectionHeader("Wi-Fi networks")
            networksGroup

            sectionHeader(
                "Locations",
                info: "Mac locations are estimated from nearby Wi-Fi, so they're only accurate to tens of metres."
            )
            locationsGroup
            if let locationError {
                SettingsCaption(text: locationError)
                    .padding(.horizontal, SettingsMetrics.sectionTitleHorizontalInset)
            }
        }
    }

    /// Section title with its explanation behind an "i" button at the trailing edge.
    private func sectionHeader(_ title: String, info: String? = nil) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 0) {
            SettingsSectionTitle(text: title)
            if let info {
                SettingsInfoButton(text: info)
                    .padding(.trailing, SettingsMetrics.sectionTitleHorizontalInset)
            }
        }
        .padding(.bottom, -4)
    }

    private var permissionBanner: some View {
        SettingsGroup {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(GlanceTheme.statusDenied)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Location access is off")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    Text("Glance is paused everywhere until Location access is turned back on.")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                SettingsActionButton(title: "Open Settings", action: placesMonitor.openLocationSettings)
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 10)
        }
    }

    private var statusRow: some View {
        let (icon, color, text, detail) = statusPresentation
        return HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(text)
                .font(SettingsMetrics.rowFont)
                .foregroundStyle(SettingsMetrics.textPrimary)
            Spacer(minLength: 8)
            // The trusted network/location, right-aligned like a row's value.
            if let detail {
                Text(detail)
                    .font(SettingsMetrics.rowFont)
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .frame(minHeight: SettingsMetrics.rowHeight)
    }

    private var statusPresentation: (icon: String, color: Color, text: String, detail: String?) {
        switch placesMonitor.gate {
        case .trusted(.network(let ssid)):
            return ("checkmark.circle.fill", GlanceTheme.statusGranted, "Glance is active", ssid)
        case .trusted(.location(let name)):
            return ("checkmark.circle.fill", GlanceTheme.statusGranted, "Glance is active", name)
        case .pending:
            return ("ellipsis.circle.fill", SettingsMetrics.textTertiary, "Checking where this Mac is…", nil)
        case .untrusted:
            return ("pause.circle.fill", SettingsMetrics.textTertiary, "Paused", "Place not trusted")
        case .noPermission:
            return ("pause.circle.fill", GlanceTheme.statusDenied, "Paused", "Location access off")
        case .notRequired:
            return ("checkmark.circle.fill", GlanceTheme.statusGranted, "Glance is active everywhere", nil)
        }
    }

    // MARK: Wi-Fi networks

    private var networksGroup: some View {
        SettingsGroup {
            ForEach(settings.trustedNetworks) { network in
                SettingsRowContent(
                    title: network.ssid,
                    subtitle: network.ssid == placesMonitor.currentSSID ? "Connected" : nil
                ) {
                    removeButton { placesMonitor.removeNetwork(network) }
                }
                SettingsGroupDivider()
            }
            SettingsRowContent(
                title: "Add current network",
                subtitle: placesMonitor.currentSSID ?? "Not connected to Wi-Fi"
            ) {
                SettingsActionButton(
                    title: "Add",
                    isEnabled: placesMonitor.canAddCurrentNetwork,
                    action: placesMonitor.addCurrentNetwork
                )
            }
        }
    }

    // MARK: Locations

    private var locationsGroup: some View {
        SettingsGroup {
            ForEach(settings.trustedLocations) { location in
                SettingsRowContent(title: location.name, subtitle: "Within \(location.radius.title)") {
                    removeButton { placesMonitor.removeLocation(location) }
                }
                SettingsGroupDivider()
            }
            if isAddingLocation {
                addLocationForm
            } else {
                SettingsRowContent(title: "Add current location") {
                    SettingsActionButton(title: "Add", isEnabled: placesMonitor.isAuthorized) {
                        locationError = nil
                        isAddingLocation = true
                    }
                }
            }
        }
    }

    private var addLocationForm: some View {
        HStack(spacing: 8) {
            TextField(
                "",
                text: $newLocationName,
                prompt: Text("Location \(settings.trustedLocations.count + 1)")
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Capsule().fill(SettingsMetrics.pickerPillFill))
            .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth))
            .onSubmit(saveLocation)

            SettingsMenuPickerPill(label: newLocationRadius.title) {
                ForEach(PlaceRadius.allCases) { radius in
                    Button(radius.title) { newLocationRadius = radius }
                }
            }

            Button("Cancel", action: cancelAddingLocation)
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SettingsMetrics.textSecondary)
                .disabled(isFindingLocation)

            SettingsActionButton(
                title: isFindingLocation ? "Finding…" : "Save",
                isEnabled: !isFindingLocation,
                action: saveLocation
            )
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .frame(minHeight: SettingsMetrics.rowHeight)
    }

    private func saveLocation() {
        guard !isFindingLocation else { return }
        isFindingLocation = true
        locationError = nil
        Task {
            do {
                try await placesMonitor.addCurrentLocation(name: newLocationName, radius: newLocationRadius)
                isAddingLocation = false
                newLocationName = ""
                newLocationRadius = .small
            } catch {
                locationError = error.localizedDescription
            }
            isFindingLocation = false
        }
    }

    private func cancelAddingLocation() {
        isAddingLocation = false
        newLocationName = ""
        newLocationRadius = .small
        locationError = nil
    }

    private func removeButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(SettingsMetrics.textTertiary)
        }
        .buttonStyle(.plain)
        .help("Remove")
        .accessibilityLabel("Remove")
    }
}
