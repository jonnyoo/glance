//
//  GlanceSettings.swift
//  glance
//
//  Backed directly by `UserDefaults.standard` — each property's `didSet`
//  writes through immediately, so there's no explicit "save" step.
//

import Foundation
import Observation

/// How long the Touch-ID-unlocked session may sit idle before it re-locks.
enum AutoLockInterval: Int, CaseIterable, Identifiable {
    case sevenDays = 7
    case fourteenDays = 14
    case thirtyDays = 30
    case never = 0

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .never: return "Never"
        case .sevenDays: return "7 days"
        case .fourteenDays: return "14 days"
        case .thirtyDays: return "30 days"
        }
    }

    /// `nil` means the session stays open until the app exits or the user
    /// explicitly locks it; the session key itself is never persisted in memory.
    var duration: TimeInterval? {
        self == .never ? nil : TimeInterval(rawValue) * 24 * 60 * 60
    }

    /// Position in `allCases`, used to drive the discrete 4-stop slider.
    var sliderIndex: Double {
        Double(Self.allCases.firstIndex(of: self) ?? 0)
    }

    static func from(sliderIndex: Double) -> AutoLockInterval {
        let clamped = Int(sliderIndex.rounded())
        return allCases.indices.contains(clamped) ? allCases[clamped] : .thirtyDays
    }
}

/// Unlock success/failure animation style shown in the notch overlay.
enum UnlockAnimationStyle: String, CaseIterable, Identifiable {
    case none
    case minimal
    case original

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "None"
        case .minimal: return "Minimal"
        case .original: return "Original"
        }
    }

    /// The styles the picker offers; `.none` is still a valid stored value but is now produced by the "Show animation" toggle, not a tile.
    static let selectableCases: [UnlockAnimationStyle] = [.minimal, .original]
}

/// What can prompt Face Unlock. Multi-select; at least one is always kept
/// selected, since a Mac with none armed would never show the notch.
enum UnlockTrigger: String, CaseIterable, Identifiable {
    /// The display turned back on (see `LockEventKind.wake`).
    case onWake
    /// The screen just became locked, no wake involved.
    case onLock
    /// Pressing space on the lock screen starts a scan. The lock screen's
    /// Secure Event Input blocks normal event taps, so this is detected via
    /// IOKit HID instead (see `SpaceKeyMonitor`), requiring Input Monitoring.
    case onSpace

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onWake: return "On wake"
        case .onLock: return "On lock"
        case .onSpace: return "On space"
        }
    }

    var iconName: String {
        switch self {
        case .onWake: return "moon.fill"
        case .onLock: return "lock.laptopcomputer"
        case .onSpace: return "space"
        }
    }
}

@Observable
@MainActor
final class GlanceSettings {
    static let shared = GlanceSettings()

    private enum Key {
        static let isFaceUnlockEnabled = "GlanceSettings.isFaceUnlockEnabled"
        static let requireInfrared = "GlanceSettings.requireInfrared"
        static let infraredThreshold = "GlanceSettings.infraredThreshold"
        static let matchThreshold = "GlanceSettings.matchThreshold"
        static let livenessChecksEnabled = "GlanceSettings.livenessChecksEnabled"
        static let livenessMode = "GlanceSettings.livenessMode"
        static let unlockAnimationStyle = "GlanceSettings.unlockAnimationStyle"
        static let showUnlockAnimation = "GlanceSettings.showUnlockAnimation"
        /// Legacy bool key — read once during migration, then ignored.
        static let playUnlockAnimation = "GlanceSettings.playUnlockAnimation"
        static let unlockTriggers = "GlanceSettings.unlockTriggers"
        static let retryOnHover = "GlanceSettings.retryOnHover"
        static let faceDetectionSeconds = "GlanceSettings.faceDetectionSeconds"
        static let autoRetryOnce = "GlanceSettings.autoRetryOnce"
        static let hapticFeedbackEnabled = "GlanceSettings.hapticFeedbackEnabled"
        static let playUnlockSound = "GlanceSettings.playUnlockSound"
        static let edgeLightEnabled = "GlanceSettings.edgeLightEnabled"
        static let edgeLightSensitivity = "GlanceSettings.edgeLightSensitivity"
        static let showsInMenuBar = "GlanceSettings.showsInMenuBar"
        static let preferredDisplayID = "GlanceSettings.preferredDisplayID"
        static let preferredDisplayName = "GlanceSettings.preferredDisplayName"
        static let autoLockIntervalDays = "GlanceSettings.autoLockIntervalDays"
        static let allowContinuityCamera = "GlanceSettings.allowContinuityCamera"
        static let defaultCameraID = "GlanceSettings.defaultCameraID"
        static let builtInDisplayCameraID = "GlanceSettings.builtInDisplayCameraID"
        static let externalDisplayCameraID = "GlanceSettings.externalDisplayCameraID"
        static let hasCompletedOnboarding = "GlanceSettings.hasCompletedOnboarding"
        static let onboardingResumeStep = "GlanceSettings.onboardingResumeStep"
        static let onboardingSavedFaceID = "GlanceSettings.onboardingSavedFaceID"
        static let hasAcknowledgedSecurityNotice = "GlanceSettings.hasAcknowledgedSecurityNotice"
        static let placesEnabled = "GlanceSettings.placesEnabled"
        static let trustedNetworks = "GlanceSettings.trustedNetworks"
        static let trustedLocations = "GlanceSettings.trustedLocations"
        static let placesShowsLockScreenNotice = "GlanceSettings.placesShowsLockScreenNotice"
    }

    @ObservationIgnored private let defaults = UserDefaults.standard
    /// AppKit owns the actual status item. This callback keeps the persisted
    /// preference independent from that UI lifecycle.
    @ObservationIgnored private var menuBarVisibilityDidChange: ((Bool) -> Void)?

    var isFaceUnlockEnabled: Bool {
        didSet { defaults.set(isFaceUnlockEnabled, forKey: Key.isFaceUnlockEnabled) }
    }
    /// Additional check, never an RGB/liveness replacement. Opt-in on upgrade.
    var requireInfrared: Bool {
        didSet { defaults.set(requireInfrared, forKey: Key.requireInfrared) }
    }
    var infraredThreshold: Double {
        didSet { defaults.set(infraredThreshold, forKey: Key.infraredThreshold) }
    }
    var matchThreshold: Float {
        didSet { defaults.set(matchThreshold, forKey: Key.matchThreshold) }
    }
    /// Master switch for liveness checking. Off means face recognition
    /// alone decides an unlock — a photo of the enrolled user would pass.
    var livenessChecksEnabled: Bool {
        didSet { defaults.set(livenessChecksEnabled, forKey: Key.livenessChecksEnabled) }
    }
    /// Light (deny-only) vs Heavy (deny plus a required proof of life) —
    /// see `LivenessMode`.
    var livenessMode: LivenessMode {
        didSet { defaults.set(livenessMode.rawValue, forKey: Key.livenessMode) }
    }
    /// The remembered choice (`.minimal`/`.original` only); `showUnlockAnimation`
    /// tracks on/off separately so toggling back on restores the prior pick.
    /// Read `effectiveUnlockAnimationStyle`, not this, to decide what to show.
    var unlockAnimationStyle: UnlockAnimationStyle {
        didSet { defaults.set(unlockAnimationStyle.rawValue, forKey: Key.unlockAnimationStyle) }
    }
    var showUnlockAnimation: Bool {
        didSet { defaults.set(showUnlockAnimation, forKey: Key.showUnlockAnimation) }
    }

    /// What the overlay should actually render — the pick, or `.none` when
    /// animations are switched off entirely.
    var effectiveUnlockAnimationStyle: UnlockAnimationStyle {
        showUnlockAnimation ? unlockAnimationStyle : .none
    }

    /// Which signals arm Face Unlock. Persisted as raw-value strings; the
    /// setter refuses to store an empty set (see `UnlockTrigger`).
    var unlockTriggers: Set<UnlockTrigger> {
        didSet {
            // Belt-and-braces behind the picker's own min-one rule. This
            // reassignment re-enters didSet once, then terminates since the
            // corrected value is never itself empty.
            if unlockTriggers.isEmpty {
                unlockTriggers = oldValue.isEmpty ? Set(UnlockTrigger.allCases) : oldValue
            }
            defaults.set(unlockTriggers.map(\.rawValue), forKey: Key.unlockTriggers)
        }
    }
    var retryOnHover: Bool {
        didSet { defaults.set(retryOnHover, forKey: Key.retryOnHover) }
    }
    /// How long each scan cycle looks for a face before giving up. Must stay
    /// equal to `FaceUnlockCoordinator.scanWindowDuration` and
    /// `NotchOverlayController.scanTimeoutDuration`.
    var faceDetectionSeconds: Int {
        didSet {
            // Only reassign when clamping actually changes the value —
            // unconditional reassignment would recurse infinitely, since the
            // slider only ever produces already-in-range values.
            let clamped = min(max(faceDetectionSeconds, Self.faceDetectionRange.lowerBound),
                               Self.faceDetectionRange.upperBound)
            guard clamped == faceDetectionSeconds else {
                faceDetectionSeconds = clamped
                return
            }
            defaults.set(faceDetectionSeconds, forKey: Key.faceDetectionSeconds)
        }
    }
    var autoRetryOnce: Bool {
        didSet { defaults.set(autoRetryOnce, forKey: Key.autoRetryOnce) }
    }
    /// Trackpad haptic on hovering the notch/pill and on a successful unlock —
    /// see `NotchOverlayView`'s hover handler and `.onChange(of: controller.phase)`.
    var hapticFeedbackEnabled: Bool {
        didSet { defaults.set(hapticFeedbackEnabled, forKey: Key.hapticFeedbackEnabled) }
    }
    /// Chime on a successful face unlock — see `UnlockSound`.
    var playUnlockSound: Bool {
        didSet { defaults.set(playUnlockSound, forKey: Key.playUnlockSound) }
    }
    /// Lights the screen edges during a scan when the camera image is too dark — see `EdgeLightController`.
    var edgeLightEnabled: Bool {
        didSet { defaults.set(edgeLightEnabled, forKey: Key.edgeLightEnabled) }
    }
    var edgeLightSensitivity: EdgeLightSensitivity {
        didSet { defaults.set(edgeLightSensitivity.rawValue, forKey: Key.edgeLightSensitivity) }
    }
    /// Hiding the status item does not quit Glance; a relaunch still routes
    /// through `AppDelegate.applicationShouldHandleReopen` to show Settings.
    var showsInMenuBar: Bool {
        didSet {
            defaults.set(showsInMenuBar, forKey: Key.showsInMenuBar)
            menuBarVisibilityDidChange?(showsInMenuBar)
        }
    }

    /// Bound once by `AppDelegate` after AppKit has finished launching. The
    /// initial call applies the stored preference as well as subsequent edits.
    func bindMenuBarVisibility(_ handler: @escaping (Bool) -> Void) {
        menuBarVisibilityDidChange = handler
        handler(showsInMenuBar)
    }

    static let faceDetectionRange = 3...10

    /// Which display Face Unlock shows on. `nil` means `NotchGeometry.preferredScreen()`'s
    /// default, re-evaluated live; a pinned display has deliberately no
    /// fallback if disconnected (see `FaceUnlockCoordinator.evaluateTrigger()`).
    var preferredDisplayID: String? {
        didSet { defaults.set(preferredDisplayID, forKey: Key.preferredDisplayID) }
    }
    /// The chosen display's name at pick time — cosmetic only, so the row can
    /// show something recognizable when that display is disconnected.
    var preferredDisplayName: String? {
        didSet { defaults.set(preferredDisplayName, forKey: Key.preferredDisplayName) }
    }
    /// Enforced by `SessionAutoLocker`, not here — this is only the stored
    /// preference.
    var autoLockInterval: AutoLockInterval {
        didSet { defaults.set(autoLockInterval.rawValue, forKey: Key.autoLockIntervalDays) }
    }
    /// Device `uniqueID`s, not device objects — devices can disconnect/
    /// reconnect between launches, but their unique ID is stable.
    var allowContinuityCamera: Bool {
        didSet { defaults.set(allowContinuityCamera, forKey: Key.allowContinuityCamera) }
    }
    var defaultCameraID: String? {
        didSet { defaults.set(defaultCameraID, forKey: Key.defaultCameraID) }
    }
    var builtInDisplayCameraID: String? {
        didSet { defaults.set(builtInDisplayCameraID, forKey: Key.builtInDisplayCameraID) }
    }
    var externalDisplayCameraID: String? {
        didSet { defaults.set(externalDisplayCameraID, forKey: Key.externalDisplayCameraID) }
    }

    /// Gates first-run onboarding — `AppDelegate` shows it instead of the
    /// Settings window until this is `true`. Set once, by `OnboardingController`
    /// on the true first-run flow reaching `.complete`.
    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }
    /// Where to resume first-run onboarding if the app quit mid-flow; `nil`
    /// starts fresh at `.intro`. Steps depending on in-memory capture state
    /// collapse to `.preSetup` before storing, since that state doesn't
    /// survive a relaunch — see `OnboardingStep.resumeTarget`.
    var onboardingResumeStep: OnboardingStep? {
        didSet { defaults.set(onboardingResumeStep?.rawValue, forKey: Key.onboardingResumeStep) }
    }
    /// The face an unfinished first-run onboarding already saved (it's committed at the
    /// password step, before liveness). A relaunched flow that re-enrolls overwrites this
    /// identity instead of adding a second one. Cleared when onboarding completes.
    var onboardingSavedFaceID: UUID? {
        didSet { defaults.set(onboardingSavedFaceID?.uuidString, forKey: Key.onboardingSavedFaceID) }
    }
    /// Gates the one-time post-update notice for users who completed onboarding before the
    /// security-disclaimer step existed. Set alongside `hasCompletedOnboarding` for anyone
    /// finishing normal onboarding (which now includes that step), and separately by
    /// `OnboardingController.startPostUpdateNotice()` once the standalone catch-up notice is
    /// acknowledged. Defaults `false`, so an upgrading 1.0 install (where this key has never
    /// been written) correctly triggers the catch-up flow once.
    var hasAcknowledgedSecurityNotice: Bool {
        didSet { defaults.set(hasAcknowledgedSecurityNotice, forKey: Key.hasAcknowledgedSecurityNotice) }
    }

    /// Places: when on, Face Unlock only runs on a trusted network or at a trusted location — see `PlacesMonitor`.
    var placesEnabled: Bool {
        didSet { defaults.set(placesEnabled, forKey: Key.placesEnabled) }
    }
    var trustedNetworks: [TrustedNetwork] {
        didSet { Self.store(trustedNetworks, forKey: Key.trustedNetworks, in: defaults) }
    }
    var trustedLocations: [TrustedLocation] {
        didSet { Self.store(trustedLocations, forKey: Key.trustedLocations, in: defaults) }
    }
    /// While Places has Glance paused, the lock screen still shows the notch — minimal style, Glance mark on the left and
    /// a location arrow that crosses itself out on the right — instead of nothing. See `NotchOverlayController.armPlacesNotice()`.
    var placesShowsLockScreenNotice: Bool {
        didSet { defaults.set(placesShowsLockScreenNotice, forKey: Key.placesShowsLockScreenNotice) }
    }

    private static func store<T: Encodable>(_ value: T, forKey key: String, in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    private static func load<T: Decodable>(_ type: T.Type, forKey key: String, in defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private init() {
        // Enabled by default — onboarding already enrolled a face and set a
        // password specifically to use Face Unlock.
        requireInfrared = defaults.object(forKey: Key.requireInfrared) as? Bool ?? false
        infraredThreshold = defaults.object(forKey: Key.infraredThreshold) as? Double ?? InfraredUnlockPolicy.defaultThreshold
        isFaceUnlockEnabled = defaults.object(forKey: Key.isFaceUnlockEnabled) as? Bool ?? true
        // Matches `MatchConfidenceLevel.standard` — see RecognitionSettingsPage.swift.
        matchThreshold = defaults.object(forKey: Key.matchThreshold) as? Float ?? 0.63
        livenessChecksEnabled = defaults.object(forKey: Key.livenessChecksEnabled) as? Bool ?? true
        // Light by default — Heavy requires a blink/pose/depth signal a
        // still, non-blinking user may never produce, while Light still
        // catches the main attack (a photo on a phone screen).
        livenessMode = defaults.string(forKey: Key.livenessMode)
            .flatMap(LivenessMode.init(rawValue:)) ?? .light

        // Resolve the stored style first, `.none` included, then split it
        // into the pick + the on/off flag the UI now works in.
        let storedStyle: UnlockAnimationStyle
        if let raw = defaults.string(forKey: Key.unlockAnimationStyle),
           let style = UnlockAnimationStyle(rawValue: raw) {
            storedStyle = style
        } else if let legacy = defaults.object(forKey: Key.playUnlockAnimation) as? Bool {
            // Migrate the oldest on/off toggle: off → none, on → original.
            storedStyle = legacy ? .original : .none
        } else {
            storedStyle = .original
        }
        // A stored `.none` becomes "off, remembering .original" so
        // switching back on has something to restore.
        unlockAnimationStyle = storedStyle == .none ? .original : storedStyle
        showUnlockAnimation = defaults.object(forKey: Key.showUnlockAnimation) as? Bool
            ?? (storedStyle != .none)

        // On wake/lock by default, not on space — `.onSpace` needs Input
        // Monitoring, which a fresh install shouldn't request unprompted.
        let storedTriggers = (defaults.array(forKey: Key.unlockTriggers) as? [String])?
            .compactMap { raw -> UnlockTrigger? in
                // "onActivity" was merged into "onWake"; keep old installs working.
                if raw == "onActivity" { return .onWake }
                return UnlockTrigger(rawValue: raw)
            }
        unlockTriggers = storedTriggers.map(Set.init).flatMap { $0.isEmpty ? nil : $0 }
            ?? [.onWake, .onLock]
        retryOnHover = defaults.object(forKey: Key.retryOnHover) as? Bool ?? true
        faceDetectionSeconds = (defaults.object(forKey: Key.faceDetectionSeconds) as? Int)
            .map { min(max($0, Self.faceDetectionRange.lowerBound), Self.faceDetectionRange.upperBound) }
            ?? 5
        autoRetryOnce = defaults.object(forKey: Key.autoRetryOnce) as? Bool ?? false
        hapticFeedbackEnabled = defaults.object(forKey: Key.hapticFeedbackEnabled) as? Bool ?? true
        // Off by default: an audible chime on the lock screen is opt-in.
        playUnlockSound = defaults.object(forKey: Key.playUnlockSound) as? Bool ?? false
        // On by default: it only ever appears mid-scan in a room too dark to recognise a face anyway.
        edgeLightEnabled = defaults.object(forKey: Key.edgeLightEnabled) as? Bool ?? true
        edgeLightSensitivity = (defaults.object(forKey: Key.edgeLightSensitivity) as? Int)
            .flatMap(EdgeLightSensitivity.init(rawValue:)) ?? .standard
        // Keep the icon available for existing and new installs unless the
        // user explicitly opts into the background-only mode.
        showsInMenuBar = defaults.object(forKey: Key.showsInMenuBar) as? Bool ?? true
        preferredDisplayID = defaults.string(forKey: Key.preferredDisplayID)
        preferredDisplayName = defaults.string(forKey: Key.preferredDisplayName)

        // Defaults to 30 days
        autoLockInterval = (defaults.object(forKey: Key.autoLockIntervalDays) as? Int)
            .flatMap(AutoLockInterval.init(rawValue:)) ?? .thirtyDays
        allowContinuityCamera = defaults.object(forKey: Key.allowContinuityCamera) as? Bool ?? true
        defaultCameraID = defaults.string(forKey: Key.defaultCameraID)
        builtInDisplayCameraID = defaults.string(forKey: Key.builtInDisplayCameraID)
        externalDisplayCameraID = defaults.string(forKey: Key.externalDisplayCameraID)

        hasCompletedOnboarding = defaults.object(forKey: Key.hasCompletedOnboarding) as? Bool ?? false
        onboardingResumeStep = defaults.string(forKey: Key.onboardingResumeStep)
            .flatMap(OnboardingStep.init(rawValue:))
        onboardingSavedFaceID = defaults.string(forKey: Key.onboardingSavedFaceID)
            .flatMap(UUID.init(uuidString:))
        hasAcknowledgedSecurityNotice = defaults.object(forKey: Key.hasAcknowledgedSecurityNotice) as? Bool ?? false

        // Off by default: Places only ever narrows where Glance runs, and needs Location access the user grants from its page.
        placesEnabled = defaults.object(forKey: Key.placesEnabled) as? Bool ?? false
        trustedNetworks = Self.load([TrustedNetwork].self, forKey: Key.trustedNetworks, in: defaults) ?? []
        trustedLocations = Self.load([TrustedLocation].self, forKey: Key.trustedLocations, in: defaults) ?? []
        // Off by default: opt-in from the Places page.
        placesShowsLockScreenNotice = defaults.object(forKey: Key.placesShowsLockScreenNotice) as? Bool ?? false
    }
}
