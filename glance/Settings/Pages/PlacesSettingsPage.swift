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
        // "Add current location" opens as a card over the whole window.
        .settingsPopup(isPresented: $isAddingLocation) {
            AddLocationPopup(
                name: $newLocationName,
                radius: $newLocationRadius,
                placeholder: String(localized: "Location \(settings.trustedLocations.count + 1)"),
                isFinding: isFindingLocation,
                error: locationError,
                onConfirm: saveLocation
            )
        }
        // However it closes (Confirm, Cancel, Esc, clicking outside), start
        // fresh next time.
        .onChange(of: isAddingLocation) { _, adding in
            guard !adding else { return }
            newLocationName = ""
            newLocationRadius = .small
            locationError = nil
        }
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
            title: String(localized: "Places"),
            subtitle: String(localized: "Only use Glance in trusted\nplaces or on trusted networks."),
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
        if isWaitingForPermission { return String(localized: "Waiting for permission…") }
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
                SettingsRowContent(title: String(localized: "Only use Glance in trusted places")) {
                    GlanceToggle(isOn: Binding(
                        get: { settings.placesEnabled },
                        set: { newValue in
                            if newValue { placesMonitor.turnOn() } else { placesMonitor.turnOff() }
                        }
                    ))
                }
                SettingsGroupDivider()
                SettingsRowContent(title: String(localized: "Indicate on lock screen")) {
                    GlanceToggle(isOn: $settings.placesShowsLockScreenNotice)
                }
            }

            sectionHeader("Wi-Fi networks")
            networksGroup

            sectionHeader(
                String(localized: "Locations"),
                info: "Mac locations are estimated from nearby Wi-Fi, so they're only accurate to tens of metres."
            )
            locationsGroup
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
                SettingsActionButton(title: String(localized: "Open Settings"), action: placesMonitor.openLocationSettings)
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
                // Row and its divider leave together, closing the gap.
                VStack(spacing: 0) {
                    SettingsRowContent(
                        title: network.ssid,
                        subtitle: network.ssid == placesMonitor.currentSSID ? "Connected" : nil
                    ) {
                        removeButton { placesMonitor.removeNetwork(network) }
                    }
                    SettingsGroupDivider()
                }
                .transition(.collapseBlur)
            }
            SettingsRowContent(
                title: String(localized: "Add current network"),
                subtitle: placesMonitor.currentSSID ?? "Not connected to Wi-Fi"
            ) {
                SettingsActionButton(
                    title: String(localized: "Add"),
                    isEnabled: placesMonitor.canAddCurrentNetwork,
                    action: {
                        withAnimation(SettingsMetrics.rowTransitionAnimation) {
                            placesMonitor.addCurrentNetwork()
                        }
                    }
                )
            }
        }
    }

    // MARK: Locations

    private var locationsGroup: some View {
        SettingsGroup {
            ForEach(settings.trustedLocations) { location in
                VStack(spacing: 0) {
                    SettingsRowContent(title: location.name, subtitle: String(localized: "Within \(location.radius.title)")) {
                        removeButton { placesMonitor.removeLocation(location) }
                    }
                    SettingsGroupDivider()
                }
                .transition(.collapseBlur)
            }
            SettingsRowContent(title: String(localized: "Add current location")) {
                SettingsActionButton(title: String(localized: "Add"), isEnabled: placesMonitor.isAuthorized) {
                    locationError = nil
                    withAnimation(SettingsMetrics.popupAnimation) { isAddingLocation = true }
                }
            }
        }
    }

    private func saveLocation() {
        guard !isFindingLocation else { return }
        isFindingLocation = true
        locationError = nil
        Task {
            do {
                let location = try await placesMonitor.locateCurrentPlace(name: newLocationName, radius: newLocationRadius)
                // Closed while the fix was coming in — treat that as a cancel.
                guard isAddingLocation else {
                    isFindingLocation = false
                    return
                }
                withAnimation(SettingsMetrics.popupAnimation) { isAddingLocation = false }
                // The page is faded out behind the popup; let it come back
                // first so the new row is seen opening up.
                try? await Task.sleep(for: SettingsMetrics.rowAddAfterPopupDelay)
                withAnimation(SettingsMetrics.rowTransitionAnimation) {
                    placesMonitor.addLocation(location)
                }
            } catch {
                locationError = error.localizedDescription
            }
            isFindingLocation = false
        }
    }

    /// Closing the popup resets its fields (see the `onChange` in `body`).
    private func cancelAddingLocation() {
        isAddingLocation = false
    }

    private func removeButton(action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(SettingsMetrics.rowTransitionAnimation, action)
        } label: {
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(SettingsMetrics.textTertiary)
        }
        .buttonStyle(.plain)
        .help("Remove")
        .accessibilityLabel("Remove")
    }
}

// MARK: - Add location popup

/// The card behind "Add current location": a pulsing location dot over a
/// decorative map, the title, name and radius, any error, and a full-width
/// Confirm that takes the fix and saves it.
private struct AddLocationPopup: View {
    @Binding var name: String
    @Binding var radius: PlaceRadius
    let placeholder: String
    let isFinding: Bool
    let error: String?
    let onConfirm: () -> Void

    @FocusState private var isNameFocused: Bool

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 20) {
                CurrentLocationDot()
                Text("Add current location")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textPrimary)
            }
            .padding(.top, 6)
            // Out to the card's top, left and right edges, behind the dot,
            // fading away by the title.
            .background(alignment: .top) {
                PopupMapBackdrop()
                    .frame(
                        width: SettingsMetrics.popupWidth + SettingsMetrics.popupPadding * 2,
                        height: PopupMapBackdrop.height
                    )
                    .clipShape(
                        UnevenRoundedRectangle(
                            topLeadingRadius: SettingsMetrics.popupCornerRadius,
                            topTrailingRadius: SettingsMetrics.popupCornerRadius,
                            style: .continuous
                        )
                    )
                    // The background already spans the top padding above, so
                    // only the card's own padding lies between it and the edge.
                    .offset(y: -SettingsMetrics.popupPadding)
                    .allowsHitTesting(false)
            }

            SettingsGroup {
                SettingsRowContent(title: String(localized: "Name")) {
                    TextField("", text: $name, prompt: Text(placeholder))
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .font(SettingsMetrics.rowFont)
                        .frame(maxWidth: 150)
                        .focused($isNameFocused)
                        .onSubmit(onConfirm)
                }
                SettingsGroupDivider()
                SettingsRowContent(title: String(localized: "Within")) {
                    SettingsMenuPickerPill(label: radius.title) {
                        ForEach(PlaceRadius.allCases) { option in
                            Button(option.title) { radius = option }
                        }
                    }
                }
            }
            .disabled(isFinding)

            if let error {
                // Its own row, apart from Name/Within: row text on a
                // red-tinted fill and border.
                let shape = RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius)
                Text(error)
                    .font(SettingsMetrics.rowFont)
                    .foregroundStyle(SettingsMetrics.textPrimary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
                    .padding(.vertical, 12)
                    .background {
                        shape.fill(SettingsMetrics.rowColor)
                        shape.fill(GlanceTheme.statusDenied.opacity(0.16))
                    }
                    .overlay(
                        shape.strokeBorder(
                            GlanceTheme.statusDenied.opacity(0.35),
                            lineWidth: SettingsMetrics.rowBorderWidth
                        )
                    )
            }

            Button(action: onConfirm) {
                HStack(spacing: 7) {
                    if isFinding {
                        ProgressView()
                            .controlSize(.small)
                            // A light spinner, to sit on the blue.
                            .environment(\.colorScheme, .dark)
                    }
                    Text(isFinding ? "Finding location…" : "Confirm")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(Capsule().fill(GlanceTheme.accent))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .disabled(isFinding)
            .opacity(isFinding ? 0.75 : 1)
        }
        .defaultFocus($isNameFocused, true)
        // Setting focus in `onAppear` lands before AppKit has put the field in
        // the window (the card arrives via an overlay), so it's silently
        // dropped. Ask again once it's on screen, and once more as the
        // scale-up settles, so typing goes straight into Name.
        .task {
            for delay in [30, 250] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                if !isNameFocused { isNameFocused = true }
            }
        }
    }
}

/// A Maps-style "you are here" dot — blue centre, white ring, soft shadow —
/// with a blue halo that pulses out from the middle: once as the popup
/// appears, then every `pulseInterval` seconds while it stays up.
private struct CurrentLocationDot: View {
    /// Full size of the halo at the end of a pulse.
    private let haloSize: CGFloat = 62
    private let ringSize: CGFloat = 26
    private let dotSize: CGFloat = 18
    private let pulseInterval: Duration = .seconds(5)

    @State private var pulseCount = 0

    private struct Pulse {
        var scale: CGFloat = 0.3
        var opacity: Double = 0
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(GlanceTheme.accent.opacity(0.34))
                .frame(width: haloSize, height: haloSize)
                .keyframeAnimator(initialValue: Pulse(), trigger: pulseCount) { halo, pulse in
                    halo
                        .scaleEffect(pulse.scale)
                        .opacity(pulse.opacity)
                } keyframes: { _ in
                    // Each pulse restarts from the dot's centre: it blooms in
                    // quickly, then keeps spreading as it fades away.
                    KeyframeTrack(\.scale) {
                        MoveKeyframe(0.3)
                        CubicKeyframe(1, duration: 1.6)
                    }
                    KeyframeTrack(\.opacity) {
                        MoveKeyframe(0)
                        LinearKeyframe(1, duration: 0.25)
                        CubicKeyframe(0, duration: 1.35)
                    }
                }

            Circle()
                .fill(.white)
                .frame(width: ringSize, height: ringSize)
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            Circle()
                .fill(GlanceTheme.accent)
                .frame(width: dotSize, height: dotSize)
        }
        .frame(width: haloSize, height: haloSize)
        // Cancelled with the view, so nothing keeps ticking after it closes.
        .task {
            // Let the card start scaling in before the first pulse.
            try? await Task.sleep(for: .milliseconds(150))
            while !Task.isCancelled {
                pulseCount += 1
                try? await Task.sleep(for: pulseInterval)
            }
        }
    }
}

/// A made-up street map, drawn as faint outlines, behind the popup's location
/// dot — decoration only, not where the Mac actually is. Hollow roads and a
/// river over a slightly turned grid of side streets, with two dashed parks.
private struct PopupMapBackdrop: View {
    /// From the card's top edge to just past the title.
    static let height: CGFloat = 138
    /// How strongly the outlines show.
    private let strength: Double = 0.2

    var body: some View {
        map
            .opacity(strength)
            // Solid down to the dot, gone by the bottom of the title.
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.4),
                        .init(color: .clear, location: 0.95),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
    }

    private var map: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * w, y: y * h) }
            let ink = SettingsMetrics.textPrimary
            let shade = GraphicsContext.Shading.color(ink)

            // Side streets: a slightly turned grid, long one way, broken into
            // blocks the other.
            var streets = Path()
            let spacing: CGFloat = 30
            for i in -8...8 {
                let x = CGFloat(i) * spacing
                streets.move(to: CGPoint(x: x, y: -200))
                streets.addLine(to: CGPoint(x: x, y: 200))
            }
            for j in -5...5 {
                let y = CGFloat(j) * spacing * 0.75 + 6
                for i in -8...7 where ((i + j * 3) % 4 + 4) % 4 != 0 {
                    streets.move(to: CGPoint(x: CGFloat(i) * spacing, y: y))
                    streets.addLine(to: CGPoint(x: CGFloat(i + 1) * spacing, y: y))
                }
            }
            let turn = CGAffineTransform(translationX: w / 2, y: h / 2).rotated(by: -0.21)
            context.stroke(streets.applying(turn), with: shade, lineWidth: 0.75)

            // Parks: dashed outlines with a faint fill.
            for rect in [
                CGRect(x: 0.71 * w, y: 0.12 * h, width: 0.17 * w, height: 0.26 * h),
                CGRect(x: 0.06 * w, y: 0.5 * h, width: 0.13 * w, height: 0.2 * h),
            ] {
                let park = Path(roundedRect: rect, cornerRadius: 5).applying(
                    CGAffineTransform(translationX: rect.midX, y: rect.midY).rotated(by: -0.21)
                        .translatedBy(x: -rect.midX, y: -rect.midY))
                var eraser = context
                eraser.blendMode = .destinationOut
                eraser.fill(park, with: .color(.black))
                context.fill(park, with: .color(ink.opacity(0.12)))
                context.stroke(park, with: shade, style: StrokeStyle(lineWidth: 0.75, dash: [2.5, 2.5]))
            }

            // Roads and the river are hollow: an outline with the middle
            // cleared, which also cuts the side streets where they meet.
            func outlined(_ path: Path, width: CGFloat, fill: Double = 0) {
                context.stroke(path, with: shade, style: StrokeStyle(lineWidth: width + 2, lineCap: .round, lineJoin: .round))
                var eraser = context
                eraser.blendMode = .destinationOut
                eraser.stroke(path, with: .color(.black), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                if fill > 0 {
                    context.stroke(path, with: .color(ink.opacity(fill)), style: StrokeStyle(lineWidth: width, lineCap: .round))
                }
            }

            var river = Path()
            river.move(to: p(-0.05, 0.3))
            river.addQuadCurve(to: p(0.36, -0.08), control: p(0.2, 0.22))
            outlined(river, width: 13, fill: 0.14)

            var avenue = Path()
            avenue.move(to: p(-0.05, 0.86))
            avenue.addQuadCurve(to: p(1.05, 0.2), control: p(0.55, 0.72))
            outlined(avenue, width: 6)

            var crossing = Path()
            crossing.move(to: p(0.43, -0.1))
            crossing.addQuadCurve(to: p(0.6, 1.1), control: p(0.46, 0.55))
            outlined(crossing, width: 6)

            var lane = Path()
            lane.move(to: p(0.6, -0.1))
            lane.addLine(to: p(1.05, 0.62))
            outlined(lane, width: 3.5)
        }
    }
}
