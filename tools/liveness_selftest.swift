//
//  liveness_selftest.swift
//  glance (tools)
//
//  Offline, camera-free test for the liveness cues and the fire/latch
//  decision model. This project has no test target, so this compiles as a
//  standalone script against the real files:
//
//      swiftc -O -o /tmp/liveness_selftest \
//        glance/Liveness/LandmarkGeometry.swift \
//        glance/Liveness/GeometryLiveness.swift \
//        glance/Liveness/GlareCue.swift \
//        glance/Liveness/GlareCueExtractor.swift \
//        glance/Liveness/LivenessCues.swift \
//        glance/Liveness/LivenessScoring.swift \
//        glance/Liveness/LivenessAnalyzer.swift \
//        tools/liveness_selftest.swift \
//      && /tmp/liveness_selftest
//
//  Pass `--benchmark-geometry` to also time full/fast geometry against the
//  same synthetic below-yaw-gate window. Timing is informational, not asserted.
//
//  `GlareCueExtractor.swift` is CoreGraphics-only, so it's included: the
//  glare-mask tests below run it on synthetic images (a light behind the
//  head, a white collar) to prove off-face glare never counts. The decision
//  model tests still supply `GlareSample`s by hand.
//
//  Deliberately NOT `LivenessFeatures.swift` — that file's extractor takes
//  a `FaceRecognitionResult`, which drags in `FaceRecognitionPipeline`,
//  CoreML, and the ArcFace model bundle. `LivenessFrame` (the type this
//  file constructs directly) lives in LivenessScoring.swift precisely so
//  this test doesn't need any of that.
//
//  Two halves:
//
//  1. The flat-vs-3D cue, against synthetic landmark sequences — a PLANAR
//     generator (everything a printed photo or phone screen can physically
//     do: rigid 2D rotation/scale/translation, plus a perspective/shear
//     "wobble" simulating someone tilting the phone to fake parallax, plus
//     per-point detector noise) versus a 3D one (nose protruding off the
//     eye plane, undergoing the same small head rotation). Asserts the 3D
//     sequence scores materially higher, and that a still 3D head
//     *abstains* rather than being called a photo.
//
//  2. The decision model itself — that deny cues fire and latch, that they
//     override a confirmation, that Light mode auto-confirms while Heavy
//     mode waits for real proof, and that every cue abstains rather than
//     guessing when it has no data.
//

import Foundation
import CoreGraphics

// MARK: - Face template

/// A crude but topologically faithful 2D face template — enough points per
/// region for `solveSimilarityTransform` (needs >= 2, anchor regions here
/// give 8-11) and for the flexible-region residual signals to have several
/// independent points to work with. Units are arbitrary; interocular
/// distance is ~140, in the same ballpark as a face filling a meaningful
/// fraction of a 640px-wide downscaled camera frame.
private func baseTemplate() -> [LandmarkRegion: [CGPoint]] {
    [
        .leftEye: [CGPoint(x: -80, y: -5), CGPoint(x: -75, y: 5), CGPoint(x: -65, y: 5), CGPoint(x: -60, y: -5)],
        .rightEye: [CGPoint(x: 60, y: -5), CGPoint(x: 65, y: 5), CGPoint(x: 75, y: 5), CGPoint(x: 80, y: -5)],
        .nose: [CGPoint(x: -5, y: -35), CGPoint(x: 0, y: -45), CGPoint(x: 5, y: -35)],
        .outerLips: [
            CGPoint(x: -25, y: -95), CGPoint(x: -12, y: -105), CGPoint(x: 0, y: -108),
            CGPoint(x: 12, y: -105), CGPoint(x: 25, y: -95), CGPoint(x: 0, y: -90),
        ],
        .leftEyebrow: [CGPoint(x: -85, y: 20), CGPoint(x: -72, y: 26), CGPoint(x: -58, y: 22)],
        .rightEyebrow: [CGPoint(x: 58, y: 22), CGPoint(x: 72, y: 26), CGPoint(x: 85, y: 20)],
        .noseCrest: [CGPoint(x: 0, y: -10), CGPoint(x: 0, y: -22), CGPoint(x: 0, y: -32)],
        .medianLine: [CGPoint(x: 0, y: -5), CGPoint(x: 0, y: -40), CGPoint(x: 0, y: -70)],
        .faceContour: (0..<8).map { i -> CGPoint in
            let angle = Double(i) / 8 * 2 * .pi
            return CGPoint(x: 150 * cos(angle), y: -30 + 170 * sin(angle))
        },
    ]
}

/// Per-point depth (z, toward the camera is positive) for the 3D generator.
/// Only the nose protrudes — the physical fact `poseDepthConsistency`
/// exploits. Everything else sits flush on the eye plane, same as a real
/// face's eyes/brow/jaw line does relative to the nose.
private func depthTemplate() -> [LandmarkRegion: CGFloat] {
    [.leftEye: 0, .rightEye: 0, .nose: 28, .noseCrest: 18, .medianLine: 12, .outerLips: 4, .leftEyebrow: 2, .rightEyebrow: 2, .faceContour: 0]
}

private let anchorRegions: Set<LandmarkRegion> = [.leftEye, .rightEye, .nose]
private let flexibleRegions: Set<LandmarkRegion> = [.outerLips, .innerLips, .leftEyebrow, .rightEyebrow, .faceContour, .noseCrest, .medianLine]

// MARK: - Random helpers

/// Seedable PRNG so the sweep and the load-bearing assertions see the
/// same sequences. `SystemRandomNumberGenerator` cannot be seeded, which
/// made the 0.20 live-vs-still margin flake from run to run.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9e3779b97f4a7c15 : seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
}

private func gaussian(std: CGFloat, using rng: inout SplitMix64) -> CGFloat {
    guard std > 0 else { return 0 }
    // Box-Muller.
    let u1 = Double.random(in: 0.0001...0.9999, using: &rng)
    let u2 = Double.random(in: 0...1, using: &rng)
    return CGFloat(sqrt(-2 * log(u1)) * cos(2 * .pi * u2)) * std
}

// MARK: - Sequence generators

/// A flat presentation: the WHOLE template moves as one rigid-ish 2D
/// transform (small rotation, small scale drift, translation) plus a slow
/// shear/perspective "wobble" term — the adversarial case of someone
/// deliberately tilting the phone to fake parallax, which a pure
/// similarity-transform fit can't perfectly absorb either. Every point,
/// anchor or flexible, gets the same transform plus independent noise —
/// there is no such thing as an independently-moving mouth on a photo.
private func generatePlanarSequence(frameCount: Int, noiseStd: CGFloat, seed: UInt64) -> [LivenessFrame] {
    var rng = SplitMix64(seed: seed)
    let template = baseTemplate()
    var frames: [LivenessFrame] = []

    for i in 0..<frameCount {
        let t = Double(i) / Double(max(frameCount - 1, 1))
        let rotation = CGFloat(0.05 * sin(t * 2 * .pi * 0.7))       // small rocking rotation
        let scale: CGFloat = 1 + 0.01 * CGFloat(sin(t * 2 * .pi * 0.5))
        let translation = CGPoint(x: 3 * CGFloat(sin(t * 2 * .pi * 0.3)), y: 2 * CGFloat(cos(t * 2 * .pi * 0.4)))
        // Perspective/shear wobble: grows and decays over the window,
        // shearing X proportional to Y — what a tilted phone does to a
        // flat image. Deliberately affects every region equally.
        let shear = CGFloat(0.018 * sin(t * 2 * .pi * 0.9))

        var landmarks: [LandmarkPoint] = []
        for region in LandmarkRegion.allCases {
            guard let points = template[region] else { continue }
            for (index, base) in points.enumerated() {
                let sheared = CGPoint(x: base.x + shear * base.y, y: base.y)
                let cosT = cos(rotation), sinT = sin(rotation)
                let rotated = CGPoint(
                    x: (sheared.x * cosT - sheared.y * sinT) * scale,
                    y: (sheared.x * sinT + sheared.y * cosT) * scale
                )
                let noisy = CGPoint(
                    x: rotated.x + translation.x + gaussian(std: noiseStd, using: &rng),
                    y: rotated.y + translation.y + gaussian(std: noiseStd, using: &rng)
                )
                landmarks.append(LandmarkPoint(point: noisy, region: region, indexInRegion: index))
            }
        }

        let interocular: CGFloat = 140 * scale
        frames.append(LivenessFrame(
            timestamp: Date(timeIntervalSince1970: t),
            landmarks: landmarks,
            interocularDistance: interocular,
            yaw: Float(rotation),
            leftEyeAspectRatio: 0.35, rightEyeAspectRatio: 0.35,
            noseOffsetRatio: 0,   // a plane's nose offset doesn't move with "yaw" — the whole point
            hasReliableLandmarks: true, deviceOverlapFraction: nil
        ))
    }
    return frames
}

/// A phone held still: the template never moves, only per-point detector
/// noise. This is the case that used to beat a live face on "Motion
/// smoothness" (zero jerk looked "perfectly smooth") and "Motion
/// structure" (a frozen fit-error map looked "highly structured").
private func generateStillPlanarSequence(frameCount: Int, noiseStd: CGFloat, seed: UInt64) -> [LivenessFrame] {
    var rng = SplitMix64(seed: seed)
    let template = baseTemplate()
    var frames: [LivenessFrame] = []

    for i in 0..<frameCount {
        let t = Double(i) / Double(max(frameCount - 1, 1))
        // Spatially correlated jitter: the whole face nudges together,
        // plus a much smaller independent term. Matches real Vision
        // noise; independent-per-point noise made Motion variation
        // think the leftover map was "changing" when it was just
        // uncorrelated detector hash.
        let shared = CGPoint(
            x: gaussian(std: noiseStd, using: &rng),
            y: gaussian(std: noiseStd, using: &rng)
        )
        var landmarks: [LandmarkPoint] = []
        for region in LandmarkRegion.allCases {
            guard let points = template[region] else { continue }
            for (index, base) in points.enumerated() {
                landmarks.append(LandmarkPoint(
                    point: CGPoint(
                        x: base.x + shared.x + gaussian(std: noiseStd * 0.25, using: &rng),
                        y: base.y + shared.y + gaussian(std: noiseStd * 0.25, using: &rng)
                    ),
                    region: region,
                    indexInRegion: index
                ))
            }
        }
        frames.append(LivenessFrame(
            timestamp: Date(timeIntervalSince1970: t),
            landmarks: landmarks,
            interocularDistance: 140,
            yaw: 0,
            leftEyeAspectRatio: 0.35, rightEyeAspectRatio: 0.35,
            noseOffsetRatio: 0,
            hasReliableLandmarks: true, deviceOverlapFraction: nil
        ))
    }
    return frames
}

/// A crude 3D face: small head rotation about the vertical axis (real
/// pose change, not a plane's fake one), applied via simple orthographic
/// projection so the protruding nose's projected X position genuinely
/// shifts with yaw — plus small independent non-rigid motion on the
/// flexible regions only (a live face's soft tissue moving on its own),
/// plus the same per-point noise the planar generator gets.
private func generateLiveSequence(frameCount: Int, noiseStd: CGFloat, seed: UInt64) -> [LivenessFrame] {
    var rng = SplitMix64(seed: seed)
    let template = baseTemplate()
    let depths = depthTemplate()
    var frames: [LivenessFrame] = []

    for i in 0..<frameCount {
        let t = Double(i) / Double(max(frameCount - 1, 1))
        // A few degrees of passive rotation — plausible for someone just
        // sitting normally, not deliberately posing.
        let yaw = CGFloat(0.18 * sin(t * 2 * .pi * 0.6))

        var landmarks: [LandmarkPoint] = []
        for region in LandmarkRegion.allCases {
            guard let points = template[region] else { continue }
            let z = depths[region] ?? 0
            for (index, base) in points.enumerated() {
                // Independent small non-rigid motion — only on soft tissue,
                // never on the anchor set (eyes/nose don't deform).
                var moved = base
                // Nose/crest/median stay rigid-with-depth: independent
                // dancing on the geometry probe set destroys residual
                // coherence, which is the opposite of real nose parallax.
                if flexibleRegions.contains(region), region != .noseCrest, region != .medianLine {
                    // Mouth deforms more than brows/contour — a real
                    // expression, not uniform soft-tissue noise. Equal
                    // amplitudes made Motion variation look the same on
                    // a still photo (even jitter) and a live face.
                    let amplitude: CGFloat
                    switch region {
                    case .outerLips, .innerLips: amplitude = 1.0
                    case .leftEyebrow, .rightEyebrow: amplitude = 0.3
                    default: amplitude = 0.25
                    }
                    let phase = Double(index) * 1.7 + Double(region.rawValue.count) * 0.6
                    moved.x += 8.0 * amplitude * CGFloat(sin(t * 2 * .pi * 1.3 + phase))
                    moved.y += 5.0 * amplitude * CGFloat(cos(t * 2 * .pi * 1.1 + phase))
                }

                // Rotate about Y: x' = x cosY + z sinY (orthographic — drop
                // the resulting z). This is what makes the protruding
                // nose's projected X track yaw and everything else barely
                // move relative to it.
                let cosY = cos(yaw), sinY = sin(yaw)
                let projectedX = moved.x * cosY + z * sinY

                let noisy = CGPoint(
                    x: projectedX + gaussian(std: noiseStd, using: &rng),
                    y: moved.y + gaussian(std: noiseStd, using: &rng)
                )
                landmarks.append(LandmarkPoint(point: noisy, region: region, indexInRegion: index))
            }
        }

        let noseOffset = (28 * sin(yaw)) / 140  // matches the analyzer's own normalization
        frames.append(LivenessFrame(
            timestamp: Date(timeIntervalSince1970: t),
            landmarks: landmarks,
            interocularDistance: 140,
            yaw: Float(yaw),
            leftEyeAspectRatio: 0.35, rightEyeAspectRatio: 0.35,
            noseOffsetRatio: noseOffset,
            hasReliableLandmarks: true, deviceOverlapFraction: nil
        ))
    }
    return frames
}

/// A phone tilted in 3D: every landmark lives on z=0 and is projected
/// with a real focal length, so frame-to-frame motion is a true
/// homography. This is the attack a 4-DOF similarity-transform fit
/// cannot reject, and the one geometry liveness is supposed to catch.
private func generateTiltedPhotoSequence(frameCount: Int, noiseStd: CGFloat, seed: UInt64) -> [LivenessFrame] {
    var rng = SplitMix64(seed: seed)
    let template = baseTemplate()
    let focal: CGFloat = 400
    var frames: [LivenessFrame] = []

    for i in 0..<frameCount {
        let t = Double(i) / Double(max(frameCount - 1, 1))
        let yaw = CGFloat(0.18 * sin(t * 2 * .pi * 0.55))
        let cosY = cos(yaw), sinY = sin(yaw)

        var landmarks: [LandmarkPoint] = []
        for region in LandmarkRegion.allCases {
            guard let points = template[region] else { continue }
            for (index, base) in points.enumerated() {
                let x2 = base.x * cosY
                let z2 = -base.x * sinY
                let denom = focal - z2
                let projected = CGPoint(
                    x: focal * x2 / denom + gaussian(std: noiseStd, using: &rng),
                    y: focal * base.y / denom + gaussian(std: noiseStd, using: &rng)
                )
                landmarks.append(LandmarkPoint(point: projected, region: region, indexInRegion: index))
            }
        }

        frames.append(LivenessFrame(
            timestamp: Date(timeIntervalSince1970: t),
            landmarks: landmarks,
            interocularDistance: 140,
            yaw: Float(yaw),
            leftEyeAspectRatio: 0.35, rightEyeAspectRatio: 0.35,
            noseOffsetRatio: 0,
            hasReliableLandmarks: true, deviceOverlapFraction: nil
        ))
    }
    return frames
}

/// A 3D head that isn't turning — depths are real, but without rotation
/// there is no parallax, so geometry liveness must abstain rather than
/// guess "photo."
private func generateStillLiveSequence(frameCount: Int, noiseStd: CGFloat, seed: UInt64) -> [LivenessFrame] {
    var rng = SplitMix64(seed: seed)
    let template = baseTemplate()
    let depths = depthTemplate()
    var frames: [LivenessFrame] = []

    for i in 0..<frameCount {
        let t = Double(i) / Double(max(frameCount - 1, 1))
        var landmarks: [LandmarkPoint] = []
        for region in LandmarkRegion.allCases {
            guard let points = template[region] else { continue }
            let z = depths[region] ?? 0
            for (index, base) in points.enumerated() {
                // Orthographic at yaw 0: x' = x + 0*z
                _ = z
                landmarks.append(LandmarkPoint(
                    point: CGPoint(
                        x: base.x + gaussian(std: noiseStd, using: &rng),
                        y: base.y + gaussian(std: noiseStd, using: &rng)
                    ),
                    region: region,
                    indexInRegion: index
                ))
            }
        }
        frames.append(LivenessFrame(
            timestamp: Date(timeIntervalSince1970: t),
            landmarks: landmarks,
            interocularDistance: 140,
            yaw: 0,
            leftEyeAspectRatio: 0.35, rightEyeAspectRatio: 0.35,
            noseOffsetRatio: 0,
            hasReliableLandmarks: true, deviceOverlapFraction: nil
        ))
    }
    return frames
}

// MARK: - Sweep
//
// Wrapped in `@main` rather than left as top-level statements: `swiftc`
// only allows top-level executable code in a file literally named
// `main.swift`, and this file keeps its descriptive name instead.

@main
struct LivenessSelfTest {
    @MainActor
    static func main() {
        runGeometryTests()
        runGeometryFastPathTests()
        runDecisionModelTests()
        runAbstentionTests()
        runGlareMaskTests()
        if CommandLine.arguments.contains("--benchmark-geometry") {
            runGeometryBenchmark()
        }
        print("\nAll liveness self-tests passed.")
    }

    // MARK: - Flat vs 3D (the one cue with real geometry behind it)

    private static let frameCount = 20 // ~1s at ~20fps

    private static func planarScore(_ window: [LivenessFrame]) -> CueReading {
        GeometryLiveness.evaluate(window).planarReading
    }

    private static func runGeometryTests() {
        let noiseLevels: [CGFloat] = [0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 4.0, 5.0]
        var breakingPoint: CGFloat?

        print("noise(px)   still-flat3D   wobble-flat3D   live-flat3D   live-wobble")
        for noise in noiseLevels {
            let still = planarScore(generateStillPlanarSequence(frameCount: frameCount, noiseStd: noise, seed: 0))
            let wobble = planarScore(generatePlanarSequence(frameCount: frameCount, noiseStd: noise, seed: 1))
            let live = planarScore(generateLiveSequence(frameCount: frameCount, noiseStd: noise, seed: 2))

            print(String(format: "%6.1f      %10.3f     %11.3f    %10.3f    %+.3f",
                         noise, still.level, wobble.level, live.level, live.level - wobble.level))

            if live.level - wobble.level <= 0.05, breakingPoint == nil {
                breakingPoint = noise
            }
        }

        print("")
        if let breakingPoint {
            print("Flat-vs-3D separation breaks down at noise >= \(breakingPoint)px — the honest sensitivity limit of this synthetic model. Verify against Face Lab's live readout.")
        } else {
            print("Flat-vs-3D separation held across the entire swept noise range (0...\(noiseLevels.last!)px).")
        }

        // A true-homography tilted photo must score below a 3D face, and a
        // still 3D face must abstain (confidence 0) rather than being
        // called a photo — the failure mode that makes a cue unusable as a
        // *confirm* signal is a false confirm, not a missed one.
        let live = planarScore(generateLiveSequence(frameCount: frameCount, noiseStd: 1.0, seed: 2))
        let tilted = planarScore(generateTiltedPhotoSequence(frameCount: frameCount, noiseStd: 1.0, seed: 4))
        let stillLive = planarScore(generateStillLiveSequence(frameCount: frameCount, noiseStd: 0.3, seed: 5))

        print("\nGeometry (1.0px noise):")
        print(String(format: "  live 3D       level %.2f  conf %.2f", live.level, live.confidence))
        print(String(format: "  tilted photo  level %.2f  conf %.2f", tilted.level, tilted.confidence))
        print(String(format: "  still 3D      level %.2f  conf %.2f", stillLive.level, stillLive.confidence))

        precondition(
            live.confidence > 0,
            "FAIL: live 3D face produced no geometry confidence — yaw should clear the motion gate."
        )
        precondition(
            live.level > tilted.level + 0.15,
            "FAIL: Flat vs 3D did not rank a 3D face (\(live.level)) above a tilted photo (\(tilted.level))."
        )
        precondition(
            stillLive.confidence < 0.05,
            "FAIL: a still 3D face should abstain from geometry (confidence 0), got \(stillLive.confidence)."
        )
        // Load-bearing for the whole confirm-cue design: a photo must never
        // be able to *fire* this cue, since one firing is enough to pass.
        precondition(
            tilted.confidence == 0 || tilted.level < LivenessTuning.default.flatVs3DLevel,
            "FAIL: a tilted photo reached the flat-vs-3D fire level (\(tilted.level)) — it could confirm liveness on its own."
        )
        print("PASS: flat-vs-3D separates a tilted photo from a 3D face, abstains on a still head, and never reaches its own fire level on a photo.")

        let yawRange = GeometryLiveness.evaluate(
            generateLiveSequence(frameCount: frameCount, noiseStd: 1.0, seed: 2)
        ).diagnosticRatios["yaw range (deg)"] ?? 0
        precondition(
            yawRange >= 12,
            "FAIL: live sequence's yaw range (\(yawRange)) should clear GeometryTuning.minYawRangeDegrees."
        )
        print("PASS: the live sequence's yaw range clears the minimum-rotation gate.")
    }

    // MARK: - Geometry fast path equivalence

    /// Change only supplied measurements: the same landmarks must yield the same
    /// authentication readings regardless of whether abstaining diagnostics run.
    private static func replacingYaw(_ frames: [LivenessFrame], with yaws: [Float?]) -> [LivenessFrame] {
        precondition(frames.count == yaws.count)
        return zip(frames, yaws).map { frame, yaw in
            LivenessFrame(
                timestamp: frame.timestamp, landmarks: frame.landmarks,
                interocularDistance: frame.interocularDistance, yaw: yaw,
                leftEyeAspectRatio: frame.leftEyeAspectRatio, rightEyeAspectRatio: frame.rightEyeAspectRatio,
                noseOffsetRatio: frame.noseOffsetRatio, hasReliableLandmarks: frame.hasReliableLandmarks,
                deviceOverlapFraction: frame.deviceOverlapFraction, glare: frame.glare
            )
        }
    }

    private static func yawRamp(degrees: CGFloat) -> [Float?] {
        (0..<frameCount).map { Float(degrees * .pi / 180 * CGFloat($0) / CGFloat(frameCount - 1)) }
    }

    @MainActor
    private static func runGeometryFastPathTests() {
        let live = generateLiveSequence(frameCount: frameCount, noiseStd: 0.2, seed: 2)
        let sequences: [(String, [LivenessFrame])] = [
            ("live", live),
            ("noisy live", generateLiveSequence(frameCount: frameCount, noiseStd: 4, seed: 3)),
            ("tilted photo", generateTiltedPhotoSequence(frameCount: frameCount, noiseStd: 1, seed: 4)),
            ("wobbling photo", generatePlanarSequence(frameCount: frameCount, noiseStd: 0.5, seed: 1)),
            ("still", generateStillLiveSequence(frameCount: frameCount, noiseStd: 0, seed: 5)),
            ("no landmarks", (0..<frameCount).map { makeCueFrame(at: Double($0) * 0.05) }),
        ]
        let aboveYaw = yawRamp(degrees: 12.1)
        let yawCases: [(String, [Float?])] = [
            ("below gate", yawRamp(degrees: 11.9)),
            ("nominal 12 degrees", yawRamp(degrees: 12)),
            ("above gate", aboveYaw),
            ("no yaw", Array(repeating: nil, count: frameCount)),
            ("only two yaws", (0..<frameCount).map { $0 == 0 || $0 == frameCount - 1 ? aboveYaw[$0] : nil }),
            ("three yaws", (0..<frameCount).map { [0, frameCount / 2, frameCount - 1].contains($0) ? aboveYaw[$0] : nil }),
        ]

        for (name, frames) in sequences {
            for (yawName, yaws) in yawCases {
                let window = replacingYaw(frames, with: yaws)
                let full = GeometryLiveness.evaluate(window)
                let fast = GeometryLiveness.evaluate(window, skipAbstainingPairs: true)
                precondition(full.planarReading == fast.planarReading, "FAIL: geometry reading changed for \(name), \(yawName).")
                precondition(
                    LivenessCues.readings(window: window, geometry: full) == LivenessCues.readings(window: window, geometry: fast),
                    "FAIL: cue readings changed for \(name), \(yawName)."
                )
                precondition(full.diagnosticRatios == fast.diagnosticRatios && full.validLandmarkCount == fast.validLandmarkCount)
                if (full.diagnosticRatios["yaw range (deg)"] ?? 0) >= GeometryTuning.default.minYawRangeDegrees {
                    precondition(full == fast, "FAIL: geometry was skipped above the yaw gate for \(name), \(yawName).")
                } else {
                    precondition(fast.planarReading == .none && fast.pairsAnalyzed == 0 && fast.rejectedPairCount == 0)
                    precondition(fast.medianFitResidual == nil && fast.medianProbeResidual == nil)
                    precondition(fast.excessRatio == nil && fast.coherence == nil && fast.motionMagnitude == nil)
                }
            }

            // Float yaw cannot express exactly 12 degrees. Place the tuning gate
            // at the measured range and its adjacent representable values to
            // prove the inclusive comparison is unchanged right at the boundary.
            let window = replacingYaw(frames, with: yawRamp(degrees: 12))
            let range = GeometryLiveness.evaluate(window).diagnosticRatios["yaw range (deg)"]!
            for threshold in [range.nextDown, range, range.nextUp] {
                var tuning = GeometryTuning.default
                tuning.minYawRangeDegrees = threshold
                let full = GeometryLiveness.evaluate(window, tuning: tuning)
                let fast = GeometryLiveness.evaluate(window, tuning: tuning, skipAbstainingPairs: true)
                precondition(full.planarReading == fast.planarReading, "FAIL: geometry changed at the exact yaw boundary for \(name).")
                if threshold <= range {
                    precondition(full == fast, "FAIL: fast path skipped the inclusive yaw boundary for \(name).")
                    if name == "live" {
                        precondition(fast.planarConfidence > 0, "FAIL: boundary test needs active geometry evidence.")
                    }
                } else {
                    precondition(fast.planarReading == .none && fast.pairsAnalyzed == 0)
                }
            }
        }

        for count in 0...2 {
            let window = Array(live.prefix(count))
            precondition(GeometryLiveness.evaluate(window) == GeometryLiveness.evaluate(window, skipAbstainingPairs: true))
        }

        let belowGate = replacingYaw(live, with: yawRamp(degrees: 11.9))
        let diagnosticResult = GeometryLiveness.evaluate(belowGate)
        precondition(diagnosticResult.planarReading == .none && diagnosticResult.pairsAnalyzed > 0)
        precondition(diagnosticResult.medianFitResidual != nil && diagnosticResult.excessRatio != nil)

        // Even unusual tuning retains the original fallback semantics: missing
        // yaw is treated as zero, and a zero yaw gate therefore permits geometry.
        var zeroYawGate = GeometryTuning.default
        zeroYawGate.minYawRangeDegrees = 0
        let missingYaw = replacingYaw(live, with: Array(repeating: nil, count: frameCount))
        precondition(
            GeometryLiveness.evaluate(missingYaw, tuning: zeroYawGate)
                == GeometryLiveness.evaluate(missingYaw, tuning: zeroYawGate, skipAbstainingPairs: true)
        )
        print("PASS: geometry fast path preserves every cue across yaw gates, missing yaw, motion/noise, and empty windows; full diagnostics remain the default.")

        var analyzerSequences = sequences + yawCases.map { ("live, \($0.0)", replacingYaw(live, with: $0.1)) }
        // A blink confirms before a deny cue arrives. Both paths must preserve
        // the confirmation, override, cumulative counts, and eventual latch.
        for denyCue in [LivenessCue.glossGlare, .deviceDetected] {
            let mixed = belowGate.enumerated().map { index, frame in
                LivenessFrame(
                    timestamp: frame.timestamp, landmarks: frame.landmarks,
                    interocularDistance: frame.interocularDistance, yaw: frame.yaw,
                    leftEyeAspectRatio: index == 2 ? 0.1 : 0.35,
                    rightEyeAspectRatio: index == 2 ? 0.1 : 0.35,
                    noseOffsetRatio: frame.noseOffsetRatio, hasReliableLandmarks: frame.hasReliableLandmarks,
                    deviceOverlapFraction: denyCue == .deviceDetected && (8...12).contains(index) ? 0.4 : nil,
                    glare: denyCue == .glossGlare && (8...12).contains(index) ? screenGlare : skinGlare
                )
            }
            analyzerSequences.append(("blink then \(denyCue.rawValue)", mixed))
        }
        // Cross the gate, then let all geometry evidence leave the rolling
        // window. Previously fired cues still retain their scan-wide state.
        let staleTime = live.last!.timestamp.timeIntervalSince1970 + 3
        analyzerSequences.append(("window expiry", live + (0..<8).map { makeCueFrame(at: staleTime + Double($0) * 0.05) }))

        for (name, frames) in analyzerSequences {
            for mode in LivenessMode.allCases {
                let full = LivenessAnalyzer()
                let fast = LivenessAnalyzer(skipAbstainingGeometry: true)
                full.modeProvider = { mode }
                fast.modeProvider = { mode }
                for (index, frame) in frames.enumerated() {
                    precondition(full.observe(frame) == fast.observe(frame), "FAIL: analyzer changed for \(name), \(mode.title), frame \(index).")
                    precondition(full.lastGeometry.planarReading == fast.lastGeometry.planarReading)
                    if name.hasPrefix("blink then"), index == 4 {
                        precondition(full.lastSnapshot.cueStates[.blink]?.hasFired == true)
                        precondition(full.lastSnapshot.decision.isConfirmed)
                    }
                }
                if name.hasPrefix("blink then") {
                    precondition(full.lastSnapshot.decision.isDenied, "FAIL: mixed sequence did not exercise a denial latch.")
                }
                if name == "live, below gate" {
                    precondition(full.lastGeometry.pairsAnalyzed > 0 && fast.lastGeometry.pairsAnalyzed == 0)
                }
                full.reset()
                fast.reset()
                precondition(full.lastSnapshot == .empty && fast.lastSnapshot == .empty)
                precondition(full.lastGeometry == .empty && fast.lastGeometry == .empty)
            }
        }
        print("PASS: fast/full analyzer snapshots match on every frame in Light and Heavy modes, including blink confirmation, deny overrides/latches, and window expiry.")
    }

    /// Optional timing of identical, already-constructed synthetic windows;
    /// never asserted because timings depend on the machine and other work.
    private static func runGeometryBenchmark() {
        let window = generatePlanarSequence(frameCount: frameCount, noiseStd: 0.5, seed: 1)
        let iterations = 300
        var checksum: Double = 0
        for skip in [false, true] {
            for _ in 0..<10 {
                checksum += Double(GeometryLiveness.evaluate(window, skipAbstainingPairs: skip).validLandmarkCount)
            }
            let start = Date.timeIntervalSinceReferenceDate
            for _ in 0..<iterations {
                let result = GeometryLiveness.evaluate(window, skipAbstainingPairs: skip)
                checksum += Double(result.validLandmarkCount + result.pairsAnalyzed) + Double(result.planarConfidence)
            }
            let elapsed = Date.timeIntervalSinceReferenceDate - start
            print(String(format: "Geometry benchmark (%@, %d frames, %d iterations): %.3f ms/evaluation",
                         skip ? "skip abstaining pairs" : "full diagnostics", frameCount, iterations, elapsed * 1000 / Double(iterations)))
        }
        precondition(checksum > 0)
    }

    // MARK: - Decision model

    /// A frame carrying only what the deny cues read — everything else is a
    /// harmless placeholder, since no geometry is under test here.
    private static func makeCueFrame(
        at t: TimeInterval, glare: GlareSample? = nil, deviceOverlap: CGFloat? = nil
    ) -> LivenessFrame {
        LivenessFrame(
            timestamp: Date(timeIntervalSince1970: t), landmarks: [], interocularDistance: nil,
            yaw: nil, leftEyeAspectRatio: nil, rightEyeAspectRatio: nil, noseOffsetRatio: nil,
            hasReliableLandmarks: true, deviceOverlapFraction: deviceOverlap, glare: glare
        )
    }

    /// Skin: a few small scattered highlights. Screen: a big concentrated
    /// glare blob. Plausible rather than measured — real-device readings
    /// were ~0% on a live face and 30-40% against a phone, which is the
    /// separation these stand in for.
    private static let skinGlare = GlareSample(cropPixelWidth: 140, specularFraction: 0.004, specularClusterRatio: 0.15)
    private static let screenGlare = GlareSample(cropPixelWidth: 140, specularFraction: 0.09, specularClusterRatio: 0.75)

    private static func evaluate(
        _ frames: [LivenessFrame], mode: LivenessMode, cues: Set<LivenessCue> = Set(LivenessCue.allCases)
    ) -> LivenessSnapshot {
        var evaluator = LivenessEvaluator(mode: mode, tuning: .default, enabledCues: cues)
        var window: [LivenessFrame] = []
        var snapshot = LivenessSnapshot.empty
        for frame in frames {
            window.append(frame)
            window.removeAll { frame.timestamp.timeIntervalSince($0.timestamp) > 2.0 }
            snapshot = evaluator.observe(LivenessCues.readings(window: window, geometry: GeometryLiveness.evaluate(window)))
        }
        return snapshot
    }

    private static func runDecisionModelTests() {
        print("")

        // Glare sustained across enough frames must deny, in either mode.
        let glareFrames = (0..<8).map { makeCueFrame(at: Double($0) * 0.05, glare: screenGlare) }
        for mode in LivenessMode.allCases {
            let result = evaluate(glareFrames, mode: mode)
            guard case .denied(.glossGlare) = result.decision else {
                fatalError("FAIL: sustained screen glare should deny in \(mode.title) mode, got \(result.decision).")
            }
        }
        print("PASS: sustained glare denies in both Light and Heavy mode.")

        // Device overlap above the fire level must deny, even well below
        // the old 0.55 bezel threshold — 20% for a few frames is the rule.
        let deviceFrames = (0..<8).map { makeCueFrame(at: Double($0) * 0.05, glare: skinGlare, deviceOverlap: 0.25) }
        let deviceResult = evaluate(deviceFrames, mode: .light)
        guard case .denied(.deviceDetected) = deviceResult.decision else {
            fatalError("FAIL: 25% device overlap over 8 frames should deny, got \(deviceResult.decision).")
        }
        print("PASS: modest but sustained device overlap denies.")

        // A single glare frame is not enough — the frame count is what
        // separates a real tell from one bright reflection.
        let blipFrames = [makeCueFrame(at: 0, glare: screenGlare)]
            + (1..<8).map { makeCueFrame(at: Double($0) * 0.05, glare: skinGlare) }
        let blipResult = evaluate(blipFrames, mode: .light)
        precondition(
            !blipResult.decision.isDenied,
            "FAIL: one glare frame should not deny on its own, got \(blipResult.decision)."
        )
        print("PASS: a single glare frame does not deny.")

        // Clean skin: Light auto-confirms, Heavy stays pending (nothing has
        // proven the face is real, but nothing has failed it either).
        let cleanFrames = (0..<8).map { makeCueFrame(at: Double($0) * 0.05, glare: skinGlare) }
        let cleanLight = evaluate(cleanFrames, mode: .light)
        guard case .confirmed(nil) = cleanLight.decision else {
            fatalError("FAIL: Light mode should auto-confirm a clean face, got \(cleanLight.decision).")
        }
        let cleanHeavy = evaluate(cleanFrames, mode: .heavy)
        precondition(
            cleanHeavy.decision == .pending,
            "FAIL: Heavy mode should stay pending with no confirm cue, got \(cleanHeavy.decision)."
        )
        print("PASS: Light auto-confirms a clean face; Heavy stays pending rather than failing it.")

        // Light mode must not confirm before the deny cues have had a
        // chance to run — otherwise "confirmed unless proven wrong" would
        // be hollow on a first-frame match.
        let oneFrame = evaluate([makeCueFrame(at: 0, glare: skinGlare)], mode: .light)
        precondition(
            oneFrame.decision == .pending,
            "FAIL: Light mode confirmed on frame 1, before the deny cues could fire — got \(oneFrame.decision)."
        )
        print("PASS: Light mode waits for its minimum observation window before auto-confirming.")

        // Deny overrides an existing confirmation: a real 3D face that
        // fires flat-vs-3D, then a device rectangle appears.
        var mixed = generateLiveSequence(frameCount: frameCount, noiseStd: 0.2, seed: 2)
        let lastTime = mixed.last!.timestamp.timeIntervalSince1970
        var confirmedFirst = LivenessEvaluator(mode: .heavy)
        var window: [LivenessFrame] = []
        for frame in mixed {
            window.append(frame)
            window.removeAll { frame.timestamp.timeIntervalSince($0.timestamp) > 2.0 }
            _ = confirmedFirst.observe(LivenessCues.readings(window: window, geometry: GeometryLiveness.evaluate(window)))
        }
        precondition(
            confirmedFirst.states[.flatVs3D]?.hasFired == true,
            "FAIL: the synthetic live sequence should fire flat-vs-3D so the override test is meaningful."
        )
        mixed += (1...6).map { makeCueFrame(at: lastTime + Double($0) * 0.05, glare: skinGlare, deviceOverlap: 0.4) }
        var overridden = LivenessEvaluator(mode: .heavy)
        window = []
        var finalDecision = LivenessDecision.pending
        for frame in mixed {
            window.append(frame)
            window.removeAll { frame.timestamp.timeIntervalSince($0.timestamp) > 2.0 }
            finalDecision = overridden.observe(
                LivenessCues.readings(window: window, geometry: GeometryLiveness.evaluate(window))
            ).decision
        }
        guard case .denied(.deviceDetected) = finalDecision else {
            fatalError("FAIL: a device rectangle appearing after a confirmation should override it, got \(finalDecision).")
        }
        print("PASS: a deny cue overrides a confirmation that already happened.")

        // Disabling a cue in Face Lab must actually take it out of the vote.
        let glareDisabled = evaluate(glareFrames, mode: .light, cues: [.deviceDetected, .flatVs3D, .depthPose, .blink])
        precondition(
            !glareDisabled.decision.isDenied,
            "FAIL: disabling the glare cue should stop it denying, got \(glareDisabled.decision)."
        )
        print("PASS: a disabled cue drops out of the decision.")

        // The depth/pose level is a remapped correlation, so r = 0 lands at
        // exactly 0.5. Guard the gate against ever being lowered to where
        // pure noise would read as proof of depth.
        precondition(
            LivenessTuning.default.depthPoseLevel > 0.5,
            "FAIL: depthPoseLevel (\(LivenessTuning.default.depthPoseLevel)) is at or below 0.5, which is zero correlation — noise alone would confirm liveness."
        )
        print("PASS: the depth/pose gate sits above the zero-correlation midpoint.")
    }

    // MARK: - Abstention

    private static func runAbstentionTests() {
        // No crop, no landmarks, no overlap: every cue must abstain rather
        // than read zero, so an absent measurement can neither convict nor
        // acquit.
        let blankWindow = (0..<8).map { makeCueFrame(at: Double($0) * 0.05) }
        let readings = LivenessCues.readings(window: blankWindow, geometry: GeometryLiveness.evaluate(blankWindow))
        for cue in LivenessCue.allCases {
            let reading = readings[cue] ?? .none
            precondition(
                reading.confidence == 0,
                "FAIL: \(cue.title) should abstain with no data, got confidence \(reading.confidence)."
            )
        }
        print("PASS: every cue abstains when it has no data to read.")
    }

    // MARK: - Glare mask

    /// A synthetic face in crop pixels (top-left origin, y down) on a 400x400 crop: eyes at y=160,
    /// brows at y=130, jawline from the temples (y=150) round to the chin at y=330.
    private static func syntheticFaceMask(rolledBy roll: CGFloat = 0, withEyesAndMouth: Bool = false) -> GlareFaceMask {
        let pivot = CGPoint(x: 200, y: 200)
        func rolled(_ p: CGPoint) -> CGPoint {
            let dx = p.x - pivot.x, dy = p.y - pivot.y
            return CGPoint(x: pivot.x + dx * cos(roll) - dy * sin(roll), y: pivot.y + dx * sin(roll) + dy * cos(roll))
        }
        let contour = (0...16).map { i -> CGPoint in
            let t = CGFloat(i) / 16 * .pi
            return rolled(CGPoint(x: 200 - 100 * cos(t), y: 150 + 180 * sin(t)))
        }
        let brows = [CGPoint(x: 130, y: 132), CGPoint(x: 160, y: 128), CGPoint(x: 240, y: 128), CGPoint(x: 270, y: 132)].map(rolled)
        let eyeOutlines = withEyesAndMouth ? [
            [CGPoint(x: 120, y: 160), CGPoint(x: 140, y: 153), CGPoint(x: 160, y: 160), CGPoint(x: 140, y: 166)].map(rolled),
            [CGPoint(x: 240, y: 160), CGPoint(x: 260, y: 153), CGPoint(x: 280, y: 160), CGPoint(x: 260, y: 166)].map(rolled),
        ] : []
        let innerMouth = withEyesAndMouth
            ? [CGPoint(x: 175, y: 280), CGPoint(x: 200, y: 274), CGPoint(x: 225, y: 280), CGPoint(x: 200, y: 290)].map(rolled)
            : []
        guard let mask = GlareFaceMask.fit(
            contour: contour, brows: brows, eyes: (rolled(CGPoint(x: 260, y: 160)), rolled(CGPoint(x: 140, y: 160))),
            eyeOutlines: eyeOutlines, innerMouth: innerMouth
        ) else {
            fatalError("FAIL: a well-formed synthetic face should fit a glare mask.")
        }
        return mask
    }

    /// Skin-toned 400x400 crop with white rectangles at `whiteRects` and colored `patches` (top-left-origin coordinates).
    private static func syntheticCrop(
        whiteRects: [CGRect] = [], patches: [(rect: CGRect, rgb: (CGFloat, CGFloat, CGFloat))] = []
    ) -> CGImage {
        let size = 400
        guard let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { fatalError("FAIL: couldn't create a synthetic crop context.") }
        context.setFillColor(red: 0.78, green: 0.6, blue: 0.48, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        for rect in whiteRects {
            // CGContext draws y-up; the mask and extractor read y-down.
            context.fill(CGRect(x: rect.minX, y: CGFloat(size) - rect.maxY, width: rect.width, height: rect.height))
        }
        for patch in patches {
            context.setFillColor(red: patch.rgb.0, green: patch.rgb.1, blue: patch.rgb.2, alpha: 1)
            let rect = patch.rect
            context.fill(CGRect(x: rect.minX, y: CGFloat(size) - rect.maxY, width: rect.width, height: rect.height))
        }
        guard let image = context.makeImage() else { fatalError("FAIL: couldn't render a synthetic crop.") }
        return image
    }

    private static func runGlareMaskTests() {
        print("")

        // Geometry: full weight on the nose, nothing below the chin, beside the head, or in the corner.
        for roll in [CGFloat(0), 0.35] {
            let mask = syntheticFaceMask(rolledBy: roll)
            let label = roll == 0 ? "upright" : "rolled"
            precondition(mask.weight(x: 200, y: 220) == 1, "FAIL (\(label)): the nose should carry full weight.")
            precondition(mask.weight(x: 200, y: 360) == 0, "FAIL (\(label)): below the chin (collar) must carry no weight.")
            precondition(mask.weight(x: 40, y: 170) == 0, "FAIL (\(label)): beside the head must carry no weight.")
            precondition(mask.weight(x: 380, y: 20) == 0, "FAIL (\(label)): the crop's corner must carry no weight.")
            let rim = mask.weight(x: mask.center.x + mask.semiAxisX * 0.9 * cos(roll), y: mask.center.y + mask.semiAxisX * 0.9 * sin(roll))
            precondition(rim > 0 && rim < 1, "FAIL (\(label)): the oval's rim should be partially weighted, got \(rim).")
        }
        print("PASS: the face oval weights the face's core fully, its rim partially, and the collar/background not at all.")

        // Eye whites and teeth: bright, colorless, sharply bounded, on every live face — cut out of the mask.
        let featured = syntheticFaceMask(withEyesAndMouth: true)
        let whites = syntheticCrop(patches: [
            (CGRect(x: 125, y: 155, width: 30, height: 9), (0.93, 0.92, 0.94)),
            (CGRect(x: 245, y: 155, width: 30, height: 9), (0.93, 0.92, 0.94)),
            (CGRect(x: 180, y: 276, width: 40, height: 10), (0.95, 0.94, 0.92)),
        ])
        guard let whitesSample = GlareCueExtractor.extract(faceCrop: whites, mask: featured) else {
            fatalError("FAIL: extractor failed on the eye-whites synthetic crop.")
        }
        precondition(featured.weight(x: 140, y: 160) == 0 && featured.weight(x: 200, y: 281) == 0,
                     "FAIL: eye and mouth centers should be cut out of the mask.")
        precondition(whitesSample.specularFraction == 0 && whitesSample.sheenFraction == 0,
                     "FAIL: eye whites/teeth leaked into the glare cue (specular \(whitesSample.specularFraction), sheen \(whitesSample.sheenFraction)).")
        print("PASS: eye whites and teeth are cut out of the measurement.")

        // Pixels: a ceiling light top-right, a white earbud beside the jaw, and a white collar must not count.
        let mask = syntheticFaceMask()
        let offFace = syntheticCrop(whiteRects: [
            CGRect(x: 320, y: 0, width: 80, height: 90),    // light behind the head
            CGRect(x: 70, y: 190, width: 18, height: 30),   // earbud
            CGRect(x: 0, y: 350, width: 400, height: 50),   // white shirt collar
        ])
        guard let offFaceSample = GlareCueExtractor.extract(faceCrop: offFace, mask: mask) else {
            fatalError("FAIL: extractor failed on the off-face synthetic crop.")
        }
        precondition(offFaceSample.specularFraction == 0, "FAIL: off-face glare leaked into the measurement (\(offFaceSample.specularFraction)).")
        let offFaceFrames = (0..<8).map { makeCueFrame(at: Double($0) * 0.05, glare: offFaceSample) }
        precondition(!evaluate(offFaceFrames, mode: .light).decision.isDenied, "FAIL: off-face glare should not deny.")
        print("PASS: a light behind the head, an earbud, and a white collar contribute nothing to the glare cue.")

        // Pixels: a screen-glare blob across the cheek and nose still counts, and still denies.
        let onFace = syntheticCrop(whiteRects: [CGRect(x: 170, y: 190, width: 70, height: 60)])
        guard let onFaceSample = GlareCueExtractor.extract(faceCrop: onFace, mask: mask) else {
            fatalError("FAIL: extractor failed on the on-face synthetic crop.")
        }
        let onFaceFrames = (0..<8).map { makeCueFrame(at: Double($0) * 0.05, glare: onFaceSample) }
        guard case .denied(.glossGlare) = evaluate(onFaceFrames, mode: .light).decision else {
            fatalError("FAIL: a glare blob on the face should still deny (fraction \(onFaceSample.specularFraction), cluster \(onFaceSample.specularClusterRatio)).")
        }
        print(String(format: "PASS: glare on the face itself still denies (fraction %.3f, cluster %.2f).", onFaceSample.specularFraction, onFaceSample.specularClusterRatio))

        runSheenTests(mask: mask)
    }

    /// Sheen: a screen reflected in a phone's glass is a tinted veil — never clipped white — so it must be caught
    /// by its color departing from the skin's, while normal lighting variation on a real face must not be.
    private static func runSheenTests(mask: GlareFaceMask) {
        func sample(_ name: String, _ image: CGImage) -> GlareSample {
            guard let sample = GlareCueExtractor.extract(faceCrop: image, mask: mask) else {
                fatalError("FAIL: extractor failed on the \(name) synthetic crop.")
            }
            return sample
        }
        func denies(_ sample: GlareSample) -> Bool {
            let frames = (0..<8).map { makeCueFrame(at: Double($0) * 0.05, glare: sample) }
            if case .denied(.glossGlare) = evaluate(frames, mode: .light).decision { return true }
            return false
        }

        // A lavender UI bar reflected across the nose (Face Lab's own measurement of this case: (187,172,207)
        // over warm skin) — no pixel is anywhere near white, so only sheen can see it.
        let reflection = sample("reflected bar", syntheticCrop(patches: [
            (CGRect(x: 145, y: 200, width: 110, height: 22), (0.78, 0.72, 0.86)),
        ]))
        precondition(reflection.specularFraction == 0, "FAIL: the reflected bar shouldn't register as specular.")
        precondition(denies(reflection), "FAIL: a reflected screen bar on the face should deny (sheen blob \(reflection.sheenBlobFraction)).")
        print(String(format: "PASS: a tinted screen reflection on the face denies via sheen (blob %.3f of the face).", reflection.sheenBlobFraction))

        // Brighter but still skin-colored: a cheek nearer the lamp. Not a reflection.
        let litCheek = sample("lit cheek", syntheticCrop(patches: [
            (CGRect(x: 120, y: 190, width: 70, height: 70), (0.92, 0.72, 0.58)),
        ]))
        precondition(litCheek.sheenFraction == 0 && !denies(litCheek), "FAIL: a brighter skin-colored cheek is not sheen (\(litCheek.sheenFraction)).")
        print("PASS: a brighter but skin-colored cheek is not sheen.")

        // One side lit evenly by a cool source (the Mac's screen in a dark room): cooler, but not brighter than its
        // surroundings — no reflection's added light, so it must not count.
        let coolSide = sample("cool-lit side", syntheticCrop(patches: [
            (CGRect(x: 100, y: 40, width: 90, height: 300), (0.68, 0.66, 0.76)),
        ]))
        precondition(!denies(coolSide), "FAIL: an evenly cool-lit side of the face should not deny (sheen blob \(coolSide.sheenBlobFraction)).")
        print(String(format: "PASS: an evenly cool-lit side of the face does not deny (sheen blob %.3f).", coolSide.sheenBlobFraction))

        // Skin's own shine: a dozen small grayish highlights. Sheen-colored, but scattered, so no single region is big.
        let shineSpots = (0..<12).map { i -> (rect: CGRect, rgb: (CGFloat, CGFloat, CGFloat)) in
            (CGRect(x: 135 + CGFloat(i % 4) * 38, y: 110 + CGFloat(i / 4) * 70, width: 6, height: 6), (0.92, 0.9, 0.88))
        }
        let shine = sample("skin shine", syntheticCrop(patches: shineSpots))
        precondition(shine.sheenFraction > 0, "FAIL: the shine spots should register as sheen pixels.")
        precondition(!denies(shine), "FAIL: scattered skin shine should not deny (sheen blob \(shine.sheenBlobFraction)).")
        print(String(format: "PASS: scattered skin shine registers (%.3f) but stays far below the blob gate (%.4f).", shine.sheenFraction, shine.sheenBlobFraction))
    }
}
