//
//  RecognitionSettingsPage.swift
//  glance
//

import SwiftUI

struct RecognitionSettingsPage: View {
    @Bindable var coordinator: FaceUnlockCoordinator
    @Bindable var pocController: POCController
    @Bindable private var settings = GlanceSettings.shared

    @State private var isUnlocking = false
    @State private var isPreviewingEdgeLight = false
    @State private var sessionError: String?

    /// Read from `POCController`, not a local copy — same reasoning as
    /// `PasswordSettingsPage`.
    private var isSessionUnlocked: Bool { pocController.isSessionUnlocked }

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
        .onAppear { pocController.refreshCredentialStatus() }
        // Password/name/enrollment flows run in the notch, outside this
        // window, so nothing else prompts a re-check once one closes.
        .onChange(of: NotchOverlayController.shared.phase) { _, newPhase in
            guard newPhase == .closed else { return }
            pocController.refreshCredentialStatus()
        }
    }

    // MARK: - Locked

    private var lockedState: some View {
        GlanceOffStateView(isUnlocking: isUnlocking, error: sessionError, action: unlock)
    }

    // MARK: - Unlocked

    private var unlockedState: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsGroup {
                SettingsOptionSliderRowContent(
                    title: String(localized: "Match confidence"),
                    stepLabels: MatchConfidenceLevel.allCases.map(\.title),
                    index: matchConfidenceIndex,
                    stopCount: MatchConfidenceLevel.allCases.count
                )

                SettingsGroupDivider()

                SettingsOptionSliderRowContent(
                    title: String(localized: "Detection distance"),
                    stepLabels: DetectionDistanceLevel.allCases.map(\.title),
                    index: detectionDistanceIndex,
                    stopCount: DetectionDistanceLevel.allCases.count
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionTitle(text: String(localized: "Liveness"))
                SettingsGroup {
                    SettingsRowContent(
                        title: String(localized: "Liveness detection"),
                        subtitle: String(localized: "Checks that you're a live person, not a photo. May increase unlock time."),
                        subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                    ) {
                        GlanceToggle(isOn: $settings.livenessChecksEnabled)
                    }
                    SettingsGroupDivider()
                    LivenessModePicker(
                        selection: $settings.livenessMode,
                        isEnabled: settings.livenessChecksEnabled
                    )
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    SettingsSectionTitle(text: String(localized: "Low light"))
                    edgeLightPreviewButton
                        .padding(.top, SettingsMetrics.sectionTitleVerticalPadding)
                        .padding(.trailing, SettingsMetrics.sectionTitleHorizontalInset)
                }
                SettingsGroup {
                    SettingsRowContent(
                        title: String(localized: "Edge light"),
                        subtitle: String(localized: "Glows around the screen edges when it's too dark to see your face."),
                        subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                    ) {
                        GlanceToggle(isOn: $settings.edgeLightEnabled)
                    }
                    SettingsGroupDivider()
                    SettingsOptionSliderRowContent(
                        title: String(localized: "Turn on when"),
                        stepLabels: EdgeLightSensitivity.allCases.map(\.title),
                        index: edgeLightSensitivityIndex,
                        stopCount: EdgeLightSensitivity.allCases.count
                    )
                    .opacity(settings.edgeLightEnabled ? 1 : 0.4)
                    .allowsHitTesting(settings.edgeLightEnabled)
                }
            }
        }
    }

    // MARK: - Match confidence

    /// Nearest of the three snap points to whatever's stored, in case the
    /// value doesn't land exactly on one of the stops.
    private var matchConfidenceLevel: MatchConfidenceLevel {
        .nearest(to: coordinator.matchThreshold)
    }

    private var matchConfidenceIndex: Binding<Double> {
        Binding(
            get: { matchConfidenceLevel.sliderIndex },
            set: { coordinator.matchThreshold = MatchConfidenceLevel.from(sliderIndex: $0).threshold }
        )
    }

    // MARK: - Detection distance

    private var detectionDistanceLevel: DetectionDistanceLevel {
        .nearest(to: settings.minimumFaceWidth)
    }

    private var detectionDistanceIndex: Binding<Double> {
        Binding(
            get: { detectionDistanceLevel.sliderIndex },
            set: { settings.minimumFaceWidth = DetectionDistanceLevel.from(sliderIndex: $0).minimumFaceWidth }
        )
    }

    // MARK: - Edge light

    private var edgeLightSensitivityIndex: Binding<Double> {
        Binding(
            get: { settings.edgeLightSensitivity.sliderIndex },
            set: { settings.edgeLightSensitivity = EdgeLightSensitivity.from(sliderIndex: $0) }
        )
    }

    /// Shows the edge light for a few seconds; filled and accent-tinted while it's up.
    private var edgeLightPreviewButton: some View {
        Button(action: previewEdgeLight) {
            Image(systemName: isPreviewingEdgeLight ? "eye.fill" : "eye")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(isPreviewingEdgeLight ? GlanceTheme.accent : SettingsMetrics.textTertiary)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .disabled(isPreviewingEdgeLight)
        .help("Preview edge light")
        .accessibilityLabel("Preview edge light")
    }

    private func previewEdgeLight() {
        isPreviewingEdgeLight = true
        Task {
            await EdgeLightController.shared.preview()
            isPreviewingEdgeLight = false
        }
    }

    // MARK: - Actions

    private func unlock() {
        isUnlocking = true
        sessionError = nil
        Task {
            await pocController.unlockSession()
            sessionError = pocController.sessionError
            isUnlocking = false
        }
    }
}

/// The three selectable points on the "Match confidence" slider — named
/// rather than exposing the raw cosine-similarity threshold directly.
private enum MatchConfidenceLevel: Int, CaseIterable {
    case lessStrict, standard, moreStrict

    var title: String {
        switch self {
        case .lessStrict: return String(localized: "Less strict")
        case .standard: return String(localized: "Default")
        case .moreStrict: return String(localized: "More strict")
        }
    }

    var threshold: Float {
        switch self {
        case .lessStrict: return 0.58
        case .standard: return 0.63
        case .moreStrict: return 0.68
        }
    }

    /// Position in `allCases` — same role as `AutoLockInterval.sliderIndex`.
    var sliderIndex: Double {
        Double(Self.allCases.firstIndex(of: self) ?? 0)
    }

    static func from(sliderIndex: Double) -> Self {
        let clamped = Int(sliderIndex.rounded())
        return allCases.indices.contains(clamped) ? allCases[clamped] : .standard
    }

    static func nearest(to threshold: Float) -> Self {
        allCases.min { abs($0.threshold - threshold) < abs($1.threshold - threshold) } ?? .standard
    }
}

/// The four selectable points on the "Detection distance" slider. Each
/// step out lowers the smallest face (as a fraction of frame width) that
/// counts as someone sitting at the Mac.
private enum DetectionDistanceLevel: Int, CaseIterable {
    case close, standard, far, farther

    var title: String {
        switch self {
        case .close: return String(localized: "Close")
        case .standard: return String(localized: "Default")
        case .far: return "Far"
        case .farther: return String(localized: "Farther")
        }
    }

    var minimumFaceWidth: Float {
        switch self {
        case .close: return 0.23
        case .standard: return 0.19
        case .far: return 0.15
        case .farther: return 0.11
        }
    }

    var sliderIndex: Double {
        Double(Self.allCases.firstIndex(of: self) ?? 0)
    }

    static func from(sliderIndex: Double) -> Self {
        let clamped = Int(sliderIndex.rounded())
        return allCases.indices.contains(clamped) ? allCases[clamped] : .standard
    }

    static func nearest(to width: Float) -> Self {
        allCases.min { abs($0.minimumFaceWidth - width) < abs($1.minimumFaceWidth - width) } ?? .standard
    }
}
