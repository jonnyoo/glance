//
//  OnboardingController.swift
//  glance
//
//  State machine behind the notch-hosted guided onboarding flow: permissions, guided
//  nine-pose face enrollment, and password setup. Reuses the same camera/detection/
//  embedding/storage pieces as the Face Lab debug tab rather than reimplementing them.
//
//  Still not milestone G: finishing onboarding stores an encrypted password and a face
//  template, but nothing here triggers an unlock.
//

import Foundation
import os
import Observation
import AVFoundation
import AppKit
import SwiftUI

/// `String`-backed so `GlanceSettings.onboardingResumeStep` can persist it directly by name.
enum OnboardingStep: String, CaseIterable {
    case intro
    case permissions
    case securityNotice
    case preSetup
    case selectCamera
    case enroll
    case name
    case password
    case liveness
    case animationStyle
    case triggers
    case complete

    var previous: OnboardingStep? {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self), index > 0 else { return nil }
        return all[index - 1]
    }

    /// Whether this step shows the Back/primary button pair; enroll is close-control
    /// only, and complete/intro have just one side.
    var showsBackButton: Bool {
        switch self {
        case .securityNotice, .permissions, .preSetup, .selectCamera, .name, .password, .liveness,
             .animationStyle, .triggers:
            return true
        case .intro, .enroll, .complete: return false
        }
    }

    /// Where a first-run flow should resume if the app quit on this step. `.enroll`,
    /// `.name`, and `.password` all depend on in-memory state a fresh launch doesn't
    /// have, so they collapse back to `.preSetup` rather than resuming into a step
    /// whose prerequisites no longer exist. `.liveness`, `.animationStyle` and `.triggers`
    /// only edit `GlanceSettings`, so they resume in place.
    var resumeTarget: OnboardingStep {
        switch self {
        case .enroll, .name, .password: return .preSetup
        case .intro, .securityNotice, .permissions, .preSetup, .selectCamera, .liveness, .animationStyle,
             .triggers, .complete:
            return self
        }
    }
}

/// One enrollment bucket — center plus the 8 compass directions. Center is captured
/// first (it calibrates the user's neutral pose); the 8 directions then fill in any order.
enum EnrollmentPose: Int, CaseIterable {
    case center, left, topLeft, top, topRight, right, bottomRight, bottom, bottomLeft

    /// The 8 ring sectors, clockwise starting from left.
    static let directional: [EnrollmentPose] = allCases.filter { $0 != .center }

    /// Unit vector for this sector in the ring's frame (x right, y up). `nil` for center.
    var unitVector: SIMD2<Float>? {
        guard let compassAngle else { return nil }
        let radians = Float(compassAngle * .pi / 180)
        return SIMD2(sin(radians), cos(radians))
    }

    /// Compass angle (0 = up, clockwise) this pose's ring sector is centered
    /// on. `nil` for center, which pulses the whole ring instead of
    /// claiming a sector.
    var compassAngle: Double? {
        switch self {
        case .center: return nil
        case .left: return 270
        case .topLeft: return 315
        case .top: return 0
        case .topRight: return 45
        case .right: return 90
        case .bottomRight: return 135
        case .bottom: return 180
        case .bottomLeft: return 225
        }
    }

    /// Persisted alongside each sample so a saved identity records which
    /// pose each embedding came from.
    var name: String {
        switch self {
        case .center: return "center"
        case .left: return "left"
        case .topLeft: return "top_left"
        case .top: return "top"
        case .topRight: return "top_right"
        case .right: return "right"
        case .bottomRight: return "bottom_right"
        case .bottom: return "bottom"
        case .bottomLeft: return "bottom_left"
        }
    }
}

enum CameraPermissionState {
    case notDetermined
    case granted
    case denied
}

@Observable
@MainActor
final class OnboardingController {
    let camera = CameraManager()
    let pipeline = FaceRecognitionPipeline()
    private let store = FaceEnrollmentStore.shared
    private let sweepWindow = IntroSweepWindowController()

    /// Persists the resume point for a true first-run flow on every step change, so
    /// `AppDelegate` can drop a relaunched, mid-onboarding user back where they left off.
    /// Settings-triggered flows never touch this.
    private(set) var step: OnboardingStep = .intro {
        didSet {
            guard isFirstRunFlow else { return }
            if step == .complete {
                GlanceSettings.shared.hasCompletedOnboarding = true
                // Normal onboarding now passes through `.securityNotice` on its own —
                // completing it here means the standalone post-update notice never needs to.
                GlanceSettings.shared.hasAcknowledgedSecurityNotice = true
                GlanceSettings.shared.onboardingResumeStep = nil
                GlanceSettings.shared.onboardingSavedFaceID = nil
            } else {
                GlanceSettings.shared.onboardingResumeStep = step.resumeTarget
            }
        }
    }

    /// Fires exactly once, after the "You're all set" screen dismisses — either the true
    /// first-run flow (so `AppDelegate` can open Settings only once onboarding UI is gone)
    /// or the standalone post-update notice (so it can resume startup). `nil` otherwise.
    var onFirstRunComplete: (() -> Void)?

    /// True when started by `startEnrollmentOnly()` — shows only the guided pose-capture
    /// step and saves samples directly instead of continuing to the password step.
    private let isEnrollmentOnly: Bool

    /// True when started by `startPasswordOnly()` — jumps straight to `.password` and
    /// treats Back as "cancel" rather than a setup flow that isn't running.
    private let isPasswordOnly: Bool

    /// True when started by `startPostUpdateNotice()` — a standalone replay of just the
    /// security-notice step for users who completed onboarding before it existed. Skips
    /// straight to `.complete` on acknowledgment; every other step is unreachable. Read by
    /// `SecurityNoticeStepView` to swap its Back button for "No thanks."
    let isPostUpdateNotice: Bool

    /// True only for the genuine first-run flow (also true when replayed via Face Lab's
    /// "Start Onboarding" debug button). Gates whether `step`'s `didSet` persists a resume point.
    private var isFirstRunFlow: Bool { !isEnrollmentOnly && !isPasswordOnly && !isPostUpdateNotice }

    /// Whether the intro's one-time light sweep already played this session. Lives here
    /// rather than as `@State` on `IntroStepView` because that view is torn down and
    /// recreated whenever navigation leaves and returns to `.intro`.
    private var hasPlayedIntroSweep = false

    /// Plays the intro screen's one-time light sweep — ribbons pouring out of the notch
    /// (`IntroNotchSweep`) — full-screen in its own click-through panel. No-op after the first call this session.
    func playIntroSweepIfNeeded() {
        guard !hasPlayedIntroSweep else { return }
        hasPlayedIntroSweep = true
        sweepWindow.presentIntroSweep()
    }

    /// Who this run is enrolling. Recapture is keyed by `id` rather than name so the
    /// naming step can rename an identity without orphaning it under its old name.
    enum EnrollmentTarget: Equatable {
        case newIdentity
        case replacing(UUID)

        var identityID: UUID? {
            if case .replacing(let id) = self { return id }
            return nil
        }
    }

    private let enrollmentTarget: EnrollmentTarget

    /// The identity this flow has already saved, if any. First-run setup commits the face
    /// at the password step, but the liveness step after it can still go Back — so a
    /// second Confirm (or a rename on the name step) must update that identity in place
    /// rather than save a duplicate, or trip over its own name in `nameIsTaken`.
    ///
    /// Persisted for the first-run flow, so a user who quits after going Back and restarts
    /// enrollment from `.preSetup` still overwrites that face (see `startFlow`).
    private var committedIdentityID: UUID? {
        didSet {
            guard isFirstRunFlow else { return }
            GlanceSettings.shared.onboardingSavedFaceID = committedIdentityID
        }
    }

    /// What a commit should overwrite, and what name checks should ignore.
    private var replacementIdentityID: UUID? { committedIdentityID ?? enrollmentTarget.identityID }

    enum NavDirection { case forward, backward }
    /// Which way the step just changed — read by OnboardingNotchView to
    /// pick the scroll direction for the blur transition.
    private(set) var navDirection: NavDirection = .forward

    /// Entry point used by Face Lab's "Start Onboarding" button, and by `AppDelegate` at
    /// first launch and whenever the user tries to reach Settings before onboarding is done.
    ///
    /// - Parameter resumingAt: where a previously-quit first-run flow left off, or `nil`
    ///   to start fresh at `.intro`. `.permissions` is the one resumable step with a side
    ///   effect (live polling) that jumping straight past `advance()` would otherwise skip.
    /// - Parameter onFirstRunComplete: see the property of the same name.
    static func startFlow(resumingAt step: OnboardingStep? = nil, onFirstRunComplete: (() -> Void)? = nil) {
        let controller = OnboardingController()
        controller.pendingName = defaultName
        controller.onFirstRunComplete = onFirstRunComplete
        // A previous launch may have saved a face before quitting — re-enrolling replaces it.
        controller.committedIdentityID = GlanceSettings.shared.onboardingSavedFaceID
        if let step, step != .intro {
            controller.step = step
            if step == .permissions {
                controller.startPermissionsPolling()
            }
        }
        NotchOverlayController.shared.presentOnboarding(controller)
    }

    /// Entry point used by Settings' "Set up Face Unlock" / "Redo Face Enrollment" — presents
    /// the guided pose-capture plus naming step and saves directly once done.
    ///
    /// The Your Face page is still single-identity, so this keeps targeting
    /// `identities.first`: "redo" replaces it in place, or enrolls someone new.
    static func startEnrollmentOnly() {
        Task { @MainActor in
            guard await unlockForEnrollment(reason: "Authenticate to re-enroll your face") else { return }
            let store = FaceEnrollmentStore.shared
            store.reloadIfUnlocked()
            let existing = store.identities.first
            present(
                target: existing.map { .replacing($0.id) } ?? .newIdentity,
                prefillName: existing?.name ?? defaultName
            )
        }
    }

    /// Entry point used by Face Lab's "Add Identity" — always enrolls a *new* person
    /// alongside whoever is already enrolled; name starts empty rather than `defaultName`.
    static func startAddIdentity() {
        Task { @MainActor in
            guard await unlockForEnrollment(reason: "Authenticate to enroll another face") else { return }
            FaceEnrollmentStore.shared.reloadIfUnlocked()
            present(target: .newIdentity, prefillName: "")
        }
    }

    /// Entry point used by Face Lab's per-identity "Recapture" — replaces that identity's
    /// samples wholesale, keeping its id and enrollment date.
    static func startRecapture(of identity: FaceIdentity) {
        Task { @MainActor in
            guard await unlockForEnrollment(reason: "Authenticate to re-enroll this face") else { return }
            FaceEnrollmentStore.shared.reloadIfUnlocked()
            present(target: .replacing(identity.id), prefillName: identity.name)
        }
    }

    /// Enrollment-only flows persist as soon as naming is confirmed, so Touch ID has to
    /// happen up front — there's no later password step to unlock the session.
    private static func unlockForEnrollment(reason: String) async -> Bool {
        guard !SecureCredentialManager.isSessionUnlocked else { return true }
        do {
            try await Task.detached(priority: .userInitiated) {
                try await SecureCredentialManager.unlockSession(reason: reason)
            }.value
            return true
        } catch {
            return false
        }
    }

    private static func present(target: EnrollmentTarget, prefillName: String) {
        let controller = OnboardingController(isEnrollmentOnly: true, enrollmentTarget: target)
        controller.pendingName = prefillName
        NotchOverlayController.shared.presentOnboarding(controller)
    }

    /// Entry point used by Settings' "Change password" — presents only the password step,
    /// reusing the same field, validation and save path as first-run setup.
    ///
    /// No Touch ID prompt here: the only caller already has a live session, and
    /// `finish(password:)` re-asserts that anyway.
    static func startPasswordOnly() {
        Task { @MainActor in
            let controller = OnboardingController(isPasswordOnly: true)
            NotchOverlayController.shared.presentOnboarding(controller)
        }
    }

    /// Entry point used by `AppDelegate` at launch for users who completed onboarding
    /// before the security-notice step existed — a standalone replay of just that step, so
    /// they still see it once. Everything else is already done, so acknowledging it jumps
    /// straight to `.complete` (see `advance()`) rather than resuming the full flow.
    static func startPostUpdateNotice(onComplete: (() -> Void)? = nil) {
        let controller = OnboardingController(isPostUpdateNotice: true)
        controller.onFirstRunComplete = onComplete
        NotchOverlayController.shared.presentOnboarding(controller)
    }

    // MARK: - Panel sizing (read by NotchOverlayView)

    /// Read fresh off the preferred screen each time rather than cached, so it stays
    /// correct across a display change mid-flow.
    private var currentPanelStyle: NotchPanelStyle {
        NotchGeometry.preferredScreen().map(NotchGeometry.forScreen)?.style ?? .notch
    }

    var panelSize: CGSize { OnboardingMetrics.panelSize(for: step, style: currentPanelStyle) }
    var panelBottomRadius: CGFloat { OnboardingMetrics.panelBottomRadius(for: step) }

    // MARK: - Permissions

    private(set) var accessibilityGranted = false
    private(set) var cameraPermission: CameraPermissionState = .notDetermined
    var bothPermissionsGranted: Bool { accessibilityGranted && cameraPermission == .granted }

    private var permissionsPollTask: Task<Void, Never>?

    // MARK: - Enrollment

    /// 9 buckets x 2 samples = 18 total — the same composition the match threshold was
    /// calibrated against, so the averaged template keeps the same shape.
    private let samplesPerPose = 2
    /// Pose and quality numbers only, for calibrating the per-pose quality grading. Never names or embeddings.
    nonisolated private static let enrollmentLog = Logger(subsystem: "com.jonathan.glance", category: "enrollment")
    /// Permissive floor for Vision's capture-quality score (no fixed universal cutoff) —
    /// better to accept a mediocre sample than stall the whole flow. Vision's score
    /// already penalises motion blur, which is what lets steadiness replace a hold timer.
    private let qualityFloor: Float = 0.2
    /// Once the camera fades in, wait this long before capturing anything, so people get a
    /// moment to see themselves and settle. Detection (and its prompts) still run meanwhile.
    private let initialCaptureDelay: Duration = .seconds(2)
    /// The opening "Look Center" title stays alone on screen at least this long, while the
    /// camera spins up behind it.
    private let titleHoldDuration: Duration = .milliseconds(1200)
    /// If the camera still hasn't produced a frame by then, reveal anyway rather than strand
    /// the user on the title.
    private let cameraRevealTimeout: Duration = .seconds(5)
    /// Shown alone at the start, then as the center instruction once the camera is up.
    static let centerInstruction = "Look Center"

    // Enrollment distance — fixed, so people can enroll from where they actually sit. ~0.14
    // of frame width is ~90px on the 640px detection frame; samples are then embedded from
    // the camera's native resolution, where that face comfortably fills ArcFace's 112px crop.
    // Two thresholds (hysteresis) so the box shrinking slightly mid-turn can't flicker
    // the "move closer" prompt.
    private let tooFarEnterWidth: Float = 0.14
    private let tooFarExitWidth: Float = 0.155

    // Head-pose geometry, in radians, as Vision reports it: +yaw is a left turn (matching
    // the mirrored preview), +pitch is looking down.
    /// Center is accepted anywhere in this generous window — it isn't "camera-perfect",
    /// it's the user's natural pose, which every direction is then measured from.
    private let centerYawWindow: Float = 0.35
    private let centerPitchWindow: Float = 0.3
    /// How far from neutral a turn has to go to count toward a sector. Diagonals need the
    /// same distance along the diagonal, so each axis only needs ~70% of this.
    private let yawFillDistance: Float = 0.28
    private let pitchFillDistance: Float = 0.2
    /// Upward tilts count a little sooner than downward ones. Chin-up is a bigger, less
    /// controlled motion that people tend to overshoot, so the top sectors fill before
    /// the head has swung as far.
    private let pitchUpFillDistance: Float = 0.17
    /// Absolute caps — past these Vision's landmarks and ArcFace's embedding degrade, and an
    /// extreme sample would drag the averaged template away from the near-frontal faces
    /// unlock actually sees. The one limit that stays strict.
    private let yawOuterCap: Float = 0.7
    /// Pitch caps are per side: looking up gets more room (~38.5°) than looking down
    /// (~31.5°), for the same overshoot reason as `pitchUpFillDistance`.
    private let pitchUpCap: Float = 0.67
    private let pitchDownCap: Float = 0.55
    /// Neutral is clamped this many fill distances inside the caps, so every sector stays
    /// reachable with room to overshoot before "Too far" kicks in.
    private let neutralClampMargin: Float = 1.25
    /// A turn counts toward any still-empty sector within this angle of it (cosine of 35°),
    /// so "roughly top-left" is enough — sector centres are 45° apart.
    private let sectorCosineThreshold: Float = 0.82
    /// Head angular speed (rad/s) above which a frame is treated as mid-motion.
    private let maxSteadySpeed: Float = 0.8
    /// Frames further apart than this can't measure speed reliably.
    private let maxSpeedSampleGap: Duration = .milliseconds(300)
    /// Best-of window: while a sector keeps producing good frames, wait this long and keep
    /// the sharpest one, rather than taking the first frame that qualifies.
    private let bestOfWindow: Duration = .milliseconds(250)
    /// A window must see at least this many qualifying frames over at least `minimumDwell`
    /// before it can become a sample — one noisy frame (common when the face is small and
    /// far away) is never enough on its own.
    private let minimumDwellFrames = 3
    private let minimumDwell: Duration = .milliseconds(150)
    /// Head angles are the median of this many recent frames, which removes single-frame
    /// spikes from Vision's pose estimate without adding noticeable lag.
    private let poseSmoothingFrames = 5
    /// Minimum spacing between two samples in the same bucket, so the pair isn't two
    /// near-identical consecutive frames.
    private let sameBucketSpacing: Duration = .milliseconds(200)
    /// Embedding sanity check: every sample after the first must be at least this similar
    /// to the center samples. Rejects junk frames or someone else leaning into view; well
    /// below same-person scores even across a turn.
    private let minimumConsistency: Float = 0.4
    /// If nothing has been captured for this long, required turn distance relaxes by
    /// `stallRelaxFactor` so an unusual setup can't permanently strand the user.
    private let stallTimeout: Duration = .seconds(12)
    private let stallRelaxFactor: Float = 0.85

    private(set) var faceDetected = false
    private(set) var currentYaw: Float?
    private(set) var currentPitch: Float?
    /// Whether the last-seen face read as too small to enroll reliably — swaps the pose
    /// instruction for a "move closer" prompt while true.
    private(set) var isTooFar = false
    /// An extreme head turn is not useful enrollment data. Keep this separate from
    /// `isTooFar`, which describes face distance rather than pose.
    private(set) var excessiveTurn: ExcessiveTurn?
    /// While center is uncaptured and the head is outside the center window, which way to
    /// correct — the only feedback center has, since it has no ring sector to point at.
    private(set) var centerCorrection: CenterCorrection?
    private(set) var enrollmentComplete = false

    enum ExcessiveTurn: Equatable {
        case left, topLeft, up, topRight, right, bottomRight, down, bottomLeft

        var instruction: String {
            switch self {
            case .left: return "Too far left"
            case .topLeft: return "Too far toward the top left"
            case .up: return "Too far up"
            case .topRight: return "Too far toward the top right"
            case .right: return "Too far right"
            case .bottomRight: return "Too far toward the bottom right"
            case .down: return "Too far down"
            case .bottomLeft: return "Too far toward the bottom left"
            }
        }
    }

    enum CenterCorrection: Equatable {
        case turnRight, turnLeft, chinUp, chinDown

        var instruction: String {
            switch self {
            case .turnRight: return "Turn your head a little to the right"
            case .turnLeft: return "Turn your head a little to the left"
            case .chinUp: return "Raise your chin a little"
            case .chinDown: return "Lower your chin a little"
            }
        }
    }

    /// Sectors already captured — read by EnrollmentRingView to decide which
    /// ticks are lit.
    private(set) var capturedPoses: Set<EnrollmentPose> = []
    /// False during the opening title — text alone, centered — while the camera starts in
    /// the background. Flipping it slides the text down and fades the camera in.
    private(set) var cameraRevealed = false
    private var revealTask: Task<Void, Never>?

    /// Whether pose instructions should be visible in the enroll panel —
    /// false once enrollment completes, ahead of the checkmark sequence.
    private(set) var guideVisible = false
    /// Whether the camera preview should be visible — faded out as part of
    /// the camera-complete sequence.
    private(set) var cameraPreviewVisible = true
    /// Turns on a beat after `enrollmentComplete` — drives the ticks merging into a ring.
    private(set) var completionRingVisible = false
    /// Whether the completion checkmark should be drawing/shown.
    private(set) var showCheckmark = false

    private struct CollectedSample {
        let embedding: [Float]
        let pose: EnrollmentPose
        /// Carried through so an enrolled identity can report how good its samples were.
        let quality: Float?
        /// Stamped at capture, not at save — samples sit in memory across the naming
        /// (and, on first run, password) step, so a save-time stamp would be wrong.
        let capturedAt: Date
        /// Head pose at capture — center samples' angles become the neutral pose.
        let yaw: Float
        let pitch: Float
    }
    /// Held in memory (not persisted) until the identity has a name; in first-run setup
    /// saving additionally requires the session `finish(password:)` unlocks.
    private var collectedSamples: [CollectedSample] = []
    private var sampleCounts: [EnrollmentPose: Int] = [:]
    /// The user's natural head pose, averaged from the center samples — `nil` until center
    /// is captured. Already clamped so every direction stays reachable inside the caps.
    private var neutralPose: (yaw: Float, pitch: Float)?
    /// The best frame seen so far in the current best-of window.
    private struct PendingCandidate {
        var sample: CollectedSample
        let openedAt: ContinuousClock.Instant
        var frames: Int
    }
    private var pendingCandidate: PendingCandidate?
    private var lastCommitAt: [EnrollmentPose: ContinuousClock.Instant] = [:]
    private var isProcessingFrame = false
    /// Reset on every committed sample; drives the stall relaxation.
    private var lastProgressAt: ContinuousClock.Instant = .now
    /// Set once in `beginEnrollment()` so only the very start is held back.
    private var captureReadyAt: ContinuousClock.Instant = .now

    private var centerCaptured: Bool { neutralPose != nil }

    /// The tick ring only appears once center is captured — before that there's nothing
    /// for it to show.
    var ticksRevealed: Bool { centerCaptured }

    /// Copy shown under the camera: pose guidance, a closer-up prompt, or the
    /// completion line.
    var enrollmentInstruction: String {
        if enrollmentComplete { return "Face captured" }
        guard cameraRevealed else { return Self.centerInstruction }
        if let excessiveTurn { return excessiveTurn.instruction }
        if isTooFar { return "Bring your face closer" }
        guard centerCaptured else {
            return centerCorrection?.instruction ?? Self.centerInstruction
        }
        return "Slowly move your head\nto fill the circle"
    }

    /// Where the head is currently turned, for the ring's live indicator.
    struct HeadTurn: Equatable {
        /// Compass angle (0 = up, clockwise) — same frame as `EnrollmentPose.compassAngle`.
        let angle: Double
        /// How far the turn has gone relative to the fill distance: 1 is exactly far
        /// enough, larger keeps growing (up to `maxProgress`) so a big turn reads as big.
        let progress: Double
        /// Past the "Too far" limit — the ring keeps pointing but tips the band red.
        let isExcessive: Bool

        static let maxProgress: Double = 1.8
    }

    /// Below this fraction of the fill distance the direction is mostly sensor noise.
    private let headTurnDeadzone: Double = 0.15

    /// Live head direction relative to the neutral pose, or `nil` when there's nothing to
    /// point at. `progress` hits 1 at the distance a sector needs. Stays on while the turn
    /// is too far (flagged, and pinned to full length) so the ring can show it in red.
    var headTurn: HeadTurn? {
        guard step == .enroll, !enrollmentComplete, faceDetected, !isTooFar,
              let yaw = currentYaw, let pitch = currentPitch,
              let turn = turnVector(yaw: yaw, pitch: pitch) else { return nil }

        let magnitude = Double((turn * turn).sum().squareRoot())
        guard magnitude > headTurnDeadzone else { return nil }

        let degrees = atan2(Double(turn.x), Double(turn.y)) * 180 / .pi
        let isExcessive = excessiveTurn != nil
        return HeadTurn(
            angle: degrees < 0 ? degrees + 360 : degrees,
            progress: isExcessive ? HeadTurn.maxProgress : min(magnitude, HeadTurn.maxProgress),
            isExcessive: isExcessive
        )
    }

    /// Head turn away from neutral in the ring's frame (x right, y up), scaled so length 1
    /// is exactly the distance a sector needs. `nil` before center has set neutral.
    private func turnVector(yaw: Float, pitch: Float) -> SIMD2<Float>? {
        guard let neutralPose else { return nil }
        let relax = ContinuousClock.now - lastProgressAt > stallTimeout ? stallRelaxFactor : 1
        // Vision inverts both axes vs. the screen: +yaw turns left, +pitch looks down.
        let pitchDelta = pitch - neutralPose.pitch
        let pitchScale = pitchDelta < 0 ? pitchUpFillDistance : pitchFillDistance
        return SIMD2(
            -(yaw - neutralPose.yaw) / (yawFillDistance * relax),
            -pitchDelta / (pitchScale * relax)
        )
    }

    private enum EnrollFrameOutcome: Sendable {
        case noFace
        case tooFar
        case ready(FaceRecognitionResult)
    }

    var overallEnrollmentProgress: Double {
        let total = Double(EnrollmentPose.allCases.count * samplesPerPose)
        let done = Double(collectedSamples.count)
        return min(done / total, 1.0)
    }

    // MARK: - Naming

    /// Bound directly by `NameStepView`; pre-filled by whichever entry point started the flow.
    var pendingName: String = ""
    private(set) var nameError: String?

    /// Naming is the last input in an add/recapture flow, but only the
    /// halfway point of first-run setup, where the password still follows.
    var nameStepPrimaryTitle: String { isEnrollmentOnly ? "Save" : "Continue" }

    // MARK: - Password

    private(set) var passwordError: String?
    private(set) var isSavingPassword = false

    init(
        isEnrollmentOnly: Bool = false,
        isPasswordOnly: Bool = false,
        isPostUpdateNotice: Bool = false,
        enrollmentTarget: EnrollmentTarget = .newIdentity
    ) {
        self.isEnrollmentOnly = isEnrollmentOnly
        self.isPasswordOnly = isPasswordOnly
        self.isPostUpdateNotice = isPostUpdateNotice
        self.enrollmentTarget = enrollmentTarget
        observeFrames()
        if isEnrollmentOnly {
            step = .enroll
            // Deferred a tick for the same reason `advance()` defers it — see comment there.
            Task { @MainActor [weak self] in self?.beginEnrollment() }
        } else if isPasswordOnly {
            // No deferral needed: the password step starts nothing heavy.
            step = .password
        } else if isPostUpdateNotice {
            step = .securityNotice
        }
    }

    // MARK: - Navigation

    func advance() {
        navDirection = .forward
        let leavingStep = step
        withAnimation(OnboardingMetrics.stepAnimation) {
            if isPostUpdateNotice {
                // The only transition this flow has: notice seen, done.
                step = .complete
            } else {
                switch step {
                case .intro: step = .permissions
                case .permissions: step = .securityNotice
                case .securityNotice: step = .preSetup
                case .preSetup: step = .selectCamera
                case .selectCamera: step = .enroll
                case .enroll: break // advances automatically on completion
                case .name: break // handled by confirmName()
                case .password: break // handled by finish(password:)
                case .liveness: step = .animationStyle
                case .animationStyle: step = .triggers
                case .triggers: step = .complete
                case .complete: break
                }
            }
        }
        if leavingStep == .permissions { stopPermissionsPolling() }
        switch step {
        case .permissions: startPermissionsPolling()
        case .enroll:
            // Deferred a tick so the heavy camera start doesn't land in the same runloop
            // turn as the panel-resize transition, stealing frames from the spring animation.
            Task { @MainActor [weak self] in self?.beginEnrollment() }
        case .complete where isPostUpdateNotice:
            GlanceSettings.shared.hasAcknowledgedSecurityNotice = true
            scheduleCompletionDismiss()
        case .complete where leavingStep == .triggers:
            scheduleCompletionDismiss()
        default: break
        }
    }

    /// "No thanks" on the post-update notice. Declining isn't a real option — the app
    /// requires acknowledgment before it'll run — so this quits rather than dismissing back
    /// into use.
    func declinePostUpdateNotice() {
        NSApp.terminate(nil)
    }

    /// Steps backward. The enroll close control also lands here: a retreat to pre-setup
    /// in the full setup flow, a cancel in add/recapture.
    func back() {
        navDirection = .backward
        // No earlier step to return to in the password-only flow — Back is a plain cancel.
        if isPasswordOnly {
            teardown()
            NotchOverlayController.shared.dismissOnboarding()
            return
        }
        switch step {
        case .enroll where isEnrollmentOnly:
            // Nothing precedes enrollment in add/recapture flows — Close is a cancel.
            teardown()
            NotchOverlayController.shared.dismissOnboarding()
        case .enroll:
            // Camera has to stop here; `.enroll` is the only step that owns it.
            resetEnrollmentState()
            camera.stop()
            withAnimation(OnboardingMetrics.stepAnimation) { step = .selectCamera }
        case .liveness:
            // Password and face are already saved; confirming again updates them in
            // place (see `committedIdentityID`).
            isSavingPassword = false
            passwordError = nil
            withAnimation(OnboardingMetrics.stepAnimation) { step = .password }
        case .password:
            // Deliberately *without* resetting: samples and typed name survive so a typo
            // fix doesn't mean re-doing nine poses.
            nameError = nil
            withAnimation(OnboardingMetrics.stepAnimation) { step = .name }
        case .name where isEnrollmentOnly:
            // Nothing precedes naming in add/recapture flows — Back is a cancel.
            teardown()
            NotchOverlayController.shared.dismissOnboarding()
        case .name:
            // `.enroll` can't be resumed halfway, so backing past it discards the capture.
            resetEnrollmentState()
            withAnimation(OnboardingMetrics.stepAnimation) { step = .selectCamera }
        default:
            guard let previous = step.previous else { return }
            withAnimation(OnboardingMetrics.stepAnimation) { step = previous }
            if step == .permissions {
                startPermissionsPolling()
            }
        }
    }

    /// Note `pendingName` deliberately survives — no reason to make the user retype it.
    private func resetEnrollmentState() {
        collectedSamples = []
        nameError = nil
        sampleCounts = [:]
        capturedPoses = []
        neutralPose = nil
        pendingCandidate = nil
        lastCommitAt = [:]
        poseHistory = []
        recentPoses = []
        isTooFar = false
        excessiveTurn = nil
        centerCorrection = nil
        enrollmentComplete = false
        completionRingVisible = false
        revealTask?.cancel()
        revealTask = nil
        cameraRevealed = false
        guideVisible = false
        cameraPreviewVisible = true
        showCheckmark = false
        passwordError = nil
    }

    private func beginEnrollment() {
        guard step == .enroll else { return }
        guideVisible = true
        cameraPreviewVisible = true
        showCheckmark = false
        lastProgressAt = .now
        pendingCandidate = nil
        poseHistory = []
        recentPoses = []
        excessiveTurn = nil
        centerCorrection = nil
        cameraRevealed = false
        Task { await camera.start() }

        // Title first, camera behind it; reveal once both the title has had its moment and
        // the camera is actually delivering frames (so it fades in live, not black).
        revealTask?.cancel()
        revealTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = ContinuousClock.now
            try? await Task.sleep(for: titleHoldDuration)
            while !Task.isCancelled, camera.currentFrame == nil,
                  ContinuousClock.now - startedAt < cameraRevealTimeout {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, step == .enroll, !enrollmentComplete else { return }
            cameraRevealed = true
            captureReadyAt = .now + initialCaptureDelay
            lastProgressAt = .now
            revealTask = nil
        }
    }

    /// Tears down everything onboarding spun up: camera, sweep overlay,
    /// and permissions polling. Idempotent.
    func teardown() {
        // Onboarding's display override ends with onboarding; Face Unlock goes back to the "Display on" setting.
        NotchGeometry.onboardingScreenOverrideID = nil
        stopPermissionsPolling()
        revealTask?.cancel()
        revealTask = nil
        camera.stop()
        sweepWindow.dismiss()
    }

    // MARK: - Permissions

    private func startPermissionsPolling() {
        refreshPermissions()
        permissionsPollTask?.cancel()
        permissionsPollTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self.refreshPermissions()
            }
        }
    }

    private func stopPermissionsPolling() {
        permissionsPollTask?.cancel()
        permissionsPollTask = nil
    }

    private func refreshPermissions() {
        accessibilityGranted = KeystrokeInjector.isAccessibilityTrusted()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: cameraPermission = .granted
        case .notDetermined: cameraPermission = .notDetermined
        default: cameraPermission = .denied
        }
    }

    private var hasPromptedAccessibility = false

    func grantAccessibility() {
        guard !hasPromptedAccessibility else {
            openSystemSettings(pane: "Privacy_Accessibility")
            return
        }
        hasPromptedAccessibility = true
        KeystrokeInjector.promptForAccessibility()
        refreshPermissions()
    }

    func grantCamera() {
        Task {
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                refreshPermissions()
            } else {
                openSystemSettings(pane: "Privacy_Camera")
            }
        }
    }

    private func openSystemSettings(pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Camera selection

    /// Devices offered by the picker — refreshed when the step appears, since a camera
    /// can be plugged in after the app launched.
    private(set) var cameraDevices: [CameraDevice] = []

    func refreshCameraDevices() {
        cameraDevices = CameraDeviceCatalog.availableDevices()
    }

    /// Text shown inside the pill: the explicitly chosen device's name, or the resolved
    /// system default's name suffixed "(Default)" when nothing's been picked yet.
    var cameraSelectionLabel: String {
        if let id = GlanceSettings.shared.defaultCameraID,
           let device = cameraDevices.first(where: { $0.id == id }) {
            return device.name
        }
        guard let name = resolveDefaultCameraDevice()?.localizedName else { return "System default" }
        return "\(name) (Default)"
    }

    /// Writes the pick straight into Settings — the same `defaultCameraID` the Camera
    /// settings page and `CameraDeviceCatalog.resolvedDevice()` read — then re-checks
    /// whether the panel should follow the built-in display.
    func selectCamera(id: String?) {
        GlanceSettings.shared.defaultCameraID = id
        applyDisplayPinForCameraSelection()
    }

    /// Keeps the onboarding panel on the MacBook's own screen while the built-in camera
    /// is selected (auto-resolved or explicitly chosen), and releases that otherwise. Only
    /// for the length of onboarding (`NotchGeometry.onboardingScreenOverrideID`, cleared in
    /// `teardown()`) — it never writes the user's "Display on" setting, so Face Unlock keeps
    /// using the main display (or whatever they pick) afterwards. Only meaningful with more
    /// than one screen connected — nothing to move on just one.
    /// Called whenever the pick changes and again when the step first appears, so an
    /// untouched system-default choice that happens to resolve to the built-in camera
    /// still moves the panel.
    func applyDisplayPinForCameraSelection() {
        guard NSScreen.screens.count > 1 else { return }
        let isBuiltIn = resolveSelectedCameraDevice()?.deviceType == .builtInWideAngleCamera
        if isBuiltIn {
            guard let builtInScreen = NSScreen.screens.first(where: { $0.isBuiltIn }) else { return }
            NotchGeometry.onboardingScreenOverrideID = builtInScreen.stableDisplayID
        } else {
            NotchGeometry.onboardingScreenOverrideID = nil
        }
    }

    private func resolveSelectedCameraDevice() -> AVCaptureDevice? {
        CameraDeviceCatalog.device(preferredID: GlanceSettings.shared.defaultCameraID)
    }

    /// Same fallback `CameraDeviceCatalog.resolvedDevice()` uses once no override applies.
    private func resolveDefaultCameraDevice() -> AVCaptureDevice? {
        CameraDeviceCatalog.device(preferredID: nil)
    }

    // MARK: - Guided enrollment

    private func observeFrames() {
        withObservationTracking {
            _ = camera.currentFrame
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeFrames()
                await self?.processEnrollFrame()
            }
        }
    }

    private func processEnrollFrame() async {
        guard step == .enroll, !enrollmentComplete, !isProcessingFrame,
              let cameraFrame = camera.currentFrame else { return }
        isProcessingFrame = true
        defer { isProcessingFrame = false }

        let pipeline = self.pipeline
        let minimumWidth = isTooFar ? tooFarExitWidth : tooFarEnterWidth
        let outcome = await Task.detached(priority: .userInitiated) {
            do {
                // Quality is scored on the native-resolution crop inside `recognize`, not on this small frame.
                let faces = try FaceDetector.detectFaces(in: cameraFrame.image, includeQuality: false)
                guard let face = FaceRecognitionPipeline.largestFace(in: faces) else {
                    return EnrollFrameOutcome.noFace
                }
                if Float(face.normalizedBoundingBox.width) < minimumWidth {
                    return EnrollFrameOutcome.tooFar
                }
                return EnrollFrameOutcome.ready(try pipeline.recognize(face, in: cameraFrame))
            } catch {
                return EnrollFrameOutcome.noFace
            }
        }.value
        guard step == .enroll, !enrollmentComplete else { return }

        switch outcome {
        case .noFace:
            clearLivePose()
            faceDetected = false
            isTooFar = false
            // A frame that already qualified is still a good sample.
            await closeWindow()
        case .tooFar:
            clearLivePose()
            faceDetected = true
            isTooFar = true
            await closeWindow()
        case .ready(let result):
            faceDetected = true
            isTooFar = false
            guard let rawYaw = result.face.yaw, let rawPitch = result.face.pitch else {
                clearLivePose()
                await closeWindow()
                return
            }
            let now = ContinuousClock.now
            let speed = headSpeed(yaw: rawYaw, pitch: rawPitch, at: now)
            let (yaw, pitch) = smoothedPose(yaw: rawYaw, pitch: rawPitch)
            currentYaw = yaw
            currentPitch = pitch
            excessiveTurn = excessiveTurnDirection(yaw: yaw, pitch: pitch)
            centerCorrection = centerCaptured ? nil : centerCorrectionDirection(yaw: yaw, pitch: pitch)
            await considerCandidate(result, yaw: yaw, pitch: pitch, speed: speed, at: now)
        }
    }

    private func clearLivePose() {
        currentYaw = nil
        currentPitch = nil
        excessiveTurn = nil
        centerCorrection = nil
        poseHistory = []
        recentPoses = []
    }

    private var recentPoses: [(yaw: Float, pitch: Float)] = []

    /// Per-axis median of the last few frames' angles.
    private func smoothedPose(yaw: Float, pitch: Float) -> (Float, Float) {
        recentPoses.append((yaw, pitch))
        if recentPoses.count > poseSmoothingFrames {
            recentPoses.removeFirst(recentPoses.count - poseSmoothingFrames)
        }
        func median(_ values: [Float]) -> Float {
            let sorted = values.sorted()
            let mid = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
        }
        return (median(recentPoses.map(\.yaw)), median(recentPoses.map(\.pitch)))
    }

    /// Recent head poses, for measuring speed over a short baseline rather than frame to
    /// frame — Vision's per-frame angle jitter would otherwise read as motion.
    private var poseHistory: [(yaw: Float, pitch: Float, at: ContinuousClock.Instant)] = []
    private let speedWindow: Duration = .milliseconds(250)
    private let minimumSpeedBaseline: Duration = .milliseconds(80)

    /// Head angular speed in rad/s, or `nil` until there's enough history to tell.
    private func headSpeed(yaw: Float, pitch: Float, at now: ContinuousClock.Instant) -> Float? {
        if let last = poseHistory.last, now - last.at > maxSpeedSampleGap {
            poseHistory = []
        }
        poseHistory.removeAll { now - $0.at > speedWindow }
        poseHistory.append((yaw, pitch, now))
        guard let oldest = poseHistory.first else { return nil }
        let elapsed = now - oldest.at
        guard elapsed >= minimumSpeedBaseline else { return nil }
        return hypot(yaw - oldest.yaw, pitch - oldest.pitch) / Float(elapsed / .seconds(1))
    }

    /// Feeds one analysed frame into the best-of window. Replaces the old hold timer: a
    /// frame is usable the moment the head is momentarily steady, and among a sector's
    /// usable frames the highest-quality one wins.
    private func considerCandidate(
        _ result: FaceRecognitionResult,
        yaw: Float,
        pitch: Float,
        speed: Float?,
        at now: ContinuousClock.Instant
    ) async {
        // Detection above still ran; only capture is held back — during the title, and for
        // a moment after the camera appears.
        guard cameraRevealed, now >= captureReadyAt else {
            pendingCandidate = nil
            return
        }

        let qualityOK = result.quality.map { $0 >= qualityFloor } ?? true
        let steady = speed.map { $0 <= maxSteadySpeed } ?? false
        // Only a 5-point alignment is reliably canonical; a 2-point/padded-crop fallback
        // isn't accepted toward enrollment.
        guard qualityOK, steady, result.alignmentTier == .fivePoint, excessiveTurn == nil,
              let bucket = bucket(yaw: yaw, pitch: pitch),
              isConsistentWithCenter(result.embedding) else {
            // Leaving the sector (or blurring) closes the window — kept only if it dwelled.
            await closeWindow()
            return
        }

        if let pending = pendingCandidate, pending.sample.pose != bucket {
            await closeWindow()
            guard !enrollmentComplete else { return }
        }
        if let last = lastCommitAt[bucket], now - last < sameBucketSpacing { return }

        let candidate = CollectedSample(
            embedding: result.embedding,
            pose: bucket,
            quality: result.quality,
            capturedAt: Date(),
            yaw: yaw,
            pitch: pitch
        )
        if var pending = pendingCandidate {
            pending.frames += 1
            if (candidate.quality ?? 0) > (pending.sample.quality ?? 0) {
                pending.sample = candidate
            }
            pendingCandidate = pending
        } else {
            pendingCandidate = PendingCandidate(sample: candidate, openedAt: now, frames: 1)
        }

        if let pending = pendingCandidate, now - pending.openedAt >= bestOfWindow,
           pending.frames >= minimumDwellFrames {
            await commitPendingCandidate()
        }
    }

    /// Ends the current window: its best frame becomes a sample only if the head actually
    /// stayed there (enough frames, long enough); a brief pass-through is discarded.
    private func closeWindow() async {
        guard let pending = pendingCandidate else { return }
        let dwelled = pending.frames >= minimumDwellFrames
            && ContinuousClock.now - pending.openedAt >= minimumDwell
        guard dwelled else {
            pendingCandidate = nil
            return
        }
        await commitPendingCandidate()
    }

    /// Which bucket this head pose would fill, if any. Before center is captured that's
    /// center (inside its generous window); after, it's the closest still-empty sector the
    /// turn points within ~35° of and reaches far enough toward — the cosine check is what
    /// lets "roughly that way" count.
    private func bucket(yaw: Float, pitch: Float) -> EnrollmentPose? {
        guard centerCaptured else {
            return abs(yaw) <= centerYawWindow && abs(pitch) <= centerPitchWindow ? .center : nil
        }
        guard let turn = turnVector(yaw: yaw, pitch: pitch) else { return nil }
        let length = (turn * turn).sum().squareRoot()
        guard length > 0 else { return nil }
        let direction = turn / length

        var best: (pose: EnrollmentPose, cosine: Float)?
        for pose in EnrollmentPose.directional where (sampleCounts[pose] ?? 0) < samplesPerPose {
            guard let axis = pose.unitVector else { continue }
            let cosine = (direction * axis).sum()
            let reach = (turn * axis).sum()
            guard cosine >= sectorCosineThreshold, reach >= 1 else { continue }
            if cosine > (best?.cosine ?? -1) { best = (pose, cosine) }
        }
        return best?.pose
    }

    /// Embedding sanity check against the center samples captured so far. Always passes
    /// for the very first sample, which has nothing to compare to.
    private func isConsistentWithCenter(_ embedding: [Float]) -> Bool {
        let centers = collectedSamples.filter { $0.pose == .center }.map(\.embedding)
        guard let reference = FaceEmbedding.average(centers) else { return true }
        return FaceEmbedding.cosineSimilarity(embedding, reference) >= minimumConsistency
    }

    /// Closes the best-of window, keeping its best frame as a sample.
    private func commitPendingCandidate() async {
        guard let pending = pendingCandidate else { return }
        pendingCandidate = nil
        let sample = pending.sample
        let pose = sample.pose
        let count = (sampleCounts[pose] ?? 0) + 1
        guard count <= samplesPerPose else { return }

        collectedSamples.append(sample)
        sampleCounts[pose] = count
        Self.enrollmentLog.notice("enrolment sample: pose=\(pose.name, privacy: .public) quality=\(sample.quality ?? -1, format: .fixed(precision: 3), privacy: .public) frames=\(pending.frames, privacy: .public)")
        let now = ContinuousClock.now
        lastCommitAt[pose] = now
        lastProgressAt = now
        guard count == samplesPerPose else { return }

        if pose == .center {
            let centers = collectedSamples.filter { $0.pose == .center }
            let n = Float(centers.count)
            let yaw = centers.map(\.yaw).reduce(0, +) / n
            let pitch = centers.map(\.pitch).reduce(0, +) / n
            // Clamped so a strongly off-axis neutral can't push a direction past the caps.
            let yawLimit = yawOuterCap - yawFillDistance * neutralClampMargin
            // Per side: how far up neutral may sit still leaves room to tilt up, and vice versa.
            let pitchUpLimit = pitchUpCap - pitchUpFillDistance * neutralClampMargin
            let pitchDownLimit = pitchDownCap - pitchFillDistance * neutralClampMargin
            neutralPose = (
                yaw: min(max(yaw, -yawLimit), yawLimit),
                pitch: min(max(pitch, -pitchUpLimit), pitchDownLimit)
            )
            centerCorrection = nil
        } else {
            capturedPoses.insert(pose)
        }

        let allFilled = EnrollmentPose.allCases.allSatisfy { (sampleCounts[$0] ?? 0) >= samplesPerPose }
        if allFilled {
            await finishEnrollment()
        }
    }

    /// Which way to nudge the head back into the center window, by the larger overshoot.
    private func centerCorrectionDirection(yaw: Float, pitch: Float) -> CenterCorrection? {
        let yawOvershoot = abs(yaw) / centerYawWindow
        let pitchOvershoot = abs(pitch) / centerPitchWindow
        guard max(yawOvershoot, pitchOvershoot) > 1 else { return nil }
        if yawOvershoot >= pitchOvershoot {
            return yaw > 0 ? .turnRight : .turnLeft
        }
        return pitch > 0 ? .chinUp : .chinDown
    }

    /// Reports the dominant axis when a user has gone beyond enrollment's safe pose
    /// envelope. At these angles, Vision's embedding is unlikely to be a useful,
    /// repeatable sample, so such frames are never taken as samples.
    private func excessiveTurnDirection(yaw: Float, pitch: Float) -> ExcessiveTurn? {
        let yawOvershoot = abs(yaw) / yawOuterCap
        // Negative pitch is up.
        let pitchOvershoot = pitch < 0 ? -pitch / pitchUpCap : pitch / pitchDownCap
        guard max(yawOvershoot, pitchOvershoot) >= 1 else { return nil }

        let yawExceeded = yawOvershoot >= 1
        let pitchExceeded = pitchOvershoot >= 1
        if yawExceeded, pitchExceeded {
            // Vision uses positive yaw for a left turn and negative pitch for an upward turn.
            switch (yaw > 0, pitch < 0) {
            case (true, true): return .topLeft
            case (false, true): return .topRight
            case (false, false): return .bottomRight
            case (true, false): return .bottomLeft
            }
        }

        if yawOvershoot >= pitchOvershoot {
            return yaw > 0 ? .left : .right
        }
        return pitch < 0 ? .up : .down
    }

    /// Runs the camera-complete sequence (instructions fade, preview fades, checkmark
    /// draws) then auto-advances to naming. Samples stay in memory here.
    private func finishEnrollment() async {
        // Capture and the live indicator stop now; the finish animation waits a beat so the
        // last pose registers before everything changes.
        enrollmentComplete = true
        try? await Task.sleep(for: .seconds(OnboardingMetrics.completionBuffer))
        completionRingVisible = true
        try? await Task.sleep(for: .seconds(OnboardingMetrics.guideOverlayFadeOut))

        cameraPreviewVisible = false
        try? await Task.sleep(for: .seconds(OnboardingMetrics.previewFadeOut))

        try? await Task.sleep(for: .seconds(OnboardingMetrics.checkmarkDelay))
        showCheckmark = true

        let elapsed = OnboardingMetrics.completionBuffer + OnboardingMetrics.guideOverlayFadeOut
            + OnboardingMetrics.previewFadeOut + OnboardingMetrics.checkmarkDelay
        let remaining = max(OnboardingMetrics.cameraCompleteToNameDelay - elapsed, 0)
        try? await Task.sleep(for: .seconds(remaining))

        camera.stop()

        navDirection = .forward
        withAnimation(OnboardingMetrics.stepAnimation) { step = .name }
    }

    // MARK: - Naming

    /// Confirms the naming step. In an enrollment-only flow the session is already
    /// unlocked, so this is also the commit point. In the full setup flow nothing can be
    /// written yet — see `finish(password:)`.
    func confirmName() {
        let trimmed = pendingName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            nameError = "Enter a name."
            return
        }
        // Skipped silently in the full setup flow, where the store is still locked and
        // `identities` is unreadable, not empty. `finish(password:)` re-checks once open.
        guard !store.nameIsTaken(trimmed, excluding: replacementIdentityID) else {
            nameError = "A face named \"\(trimmed)\" is already enrolled."
            return
        }
        nameError = nil

        guard isEnrollmentOnly else {
            navDirection = .forward
            withAnimation(OnboardingMetrics.stepAnimation) { step = .password }
            return
        }

        store.reloadIfUnlocked()
        do {
            try commitEnrollment(name: trimmed)
        } catch {
            // Realistically a session that lapsed between the entry point's Touch ID
            // prompt and now. Stay on this step rather than showing "You're all set"
            // over a save that didn't happen.
            nameError = error.localizedDescription
            return
        }
        navDirection = .forward
        withAnimation(OnboardingMetrics.stepAnimation) { step = .complete }
        scheduleCompletionDismiss()
    }

    /// The single place guided-enrollment samples are persisted. Requires an
    /// unlocked session; in the full setup flow that only exists once
    /// `finish(password:)` has called `SecureCredentialManager.unlockSession`.
    private func commitEnrollment(name: String) throws {
        let samples = collectedSamples.map {
            FaceSample(embedding: $0.embedding, pose: $0.pose.name, capturedAt: $0.capturedAt, quality: $0.quality)
        }
        let committed = try store.commitEnrollment(
            replacing: replacementIdentityID,
            name: name,
            samples: samples,
            embedder: pipeline.embedder
        )
        if let committed { committedIdentityID = committed.id }
    }

    /// Only a pre-fill for the first-run flow's naming step — never the
    /// stored name, which the user now always chooses themselves.
    static let defaultName: String = {
        let name = NSFullUserName()
        return name.isEmpty ? "Owner" : name
    }()

    // MARK: - Password

    func finish(password: String) async -> Bool {
        // The default Confirm button and the SecureField's Return handler can
        // arrive back-to-back. Keep password replacement and any enrollment
        // commit single-flight even before SwiftUI has redrawn the disabled UI.
        guard !isSavingPassword else { return false }
        let trimmed = password
        guard !trimmed.isEmpty else {
            passwordError = "Enter a password."
            return false
        }
        isSavingPassword = true
        // On success the flag stays set until the password step is shown again (see
        // `back()`): clearing it here would flip the outgoing button from "Saving…" back
        // to an enabled "Confirm" while it is still sliding out.
        var didSucceed = false
        defer { if !didSucceed { isSavingPassword = false } }

        do {
            try await Task.detached(priority: .userInitiated) {
                try await SecureCredentialManager.unlockSession(reason: "Set up Glance")
            }.value

            // Only now that the session key exists can samples be encrypted and saved.
            // Empty in the password-only flow, which shares this method.
            store.reloadIfUnlocked()
            if !collectedSamples.isEmpty {
                let name = pendingName.trimmingCharacters(in: .whitespacesAndNewlines)
                // The naming step couldn't run this check while the store was locked.
                guard !store.nameIsTaken(name, excluding: replacementIdentityID) else {
                    nameError = "A face named \"\(name)\" is already enrolled."
                    navDirection = .backward
                    withAnimation(OnboardingMetrics.stepAnimation) { step = .name }
                    return false
                }
                try commitEnrollment(name: name)
            }

            try await Task.detached(priority: .userInitiated) {
                guard var bytes = trimmed.data(using: .utf8) else {
                    throw SecureCredentialError.emptyPassword
                }
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try SecureCredentialManager.savePassword(bytes)
            }.value
            passwordError = nil
            didSucceed = true
            navDirection = .forward
            // First-run setup still has the liveness choice to make; "Change password"
            // from Settings is done here.
            if isFirstRunFlow {
                withAnimation(OnboardingMetrics.stepAnimation) { step = .liveness }
            } else {
                withAnimation(OnboardingMetrics.stepAnimation) { step = .complete }
                scheduleCompletionDismiss()
            }
            return true
        } catch {
            passwordError = error.localizedDescription
            return false
        }
    }

    /// The "You're all set" screen has no controls — it dismisses itself, then hands off
    /// to `onFirstRunComplete` once the notch is gone, for first-run and the post-update
    /// notice alike.
    private func scheduleCompletionDismiss() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(OnboardingMetrics.completeScreenDismissDelay))
            guard let self else { return }
            let shouldFireCompletion = self.isFirstRunFlow || self.isPostUpdateNotice
            let onComplete = self.onFirstRunComplete
            self.teardown()
            NotchOverlayController.shared.dismissOnboarding()
            if shouldFireCompletion {
                onComplete?()
            }
        }
    }
}
