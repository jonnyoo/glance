//
//  GlareCue.swift
//  glance
//
//  Pixel-domain half of the gloss/glare cue (see `LivenessCues.glossGlare`);
//  no Vision/CoreImage import, so it stays usable from `tools/liveness_selftest.swift`.
//  Populated by `GlareCueExtractor.extract(faceCrop:mask:)`.
//

import CoreGraphics
import Foundation

/// Where a `GlareFaceMask` came from — shown in Face Lab so a fallback frame is recognizable.
nonisolated enum GlareMaskSource: String, Equatable {
    /// Fitted to Vision's jawline, brows and eyes — the normal case.
    case landmarks
    /// No usable landmarks: a conservative oval inside the face bounding box.
    case faceBox
    /// No face geometry at all (offline probe on a hand-cropped image).
    case wholeCrop
}

/// Face-shaped oval in crop-pixel space (top-left origin, y down) that the glare cue measures inside.
///
/// Background lights, a white collar, and white earbuds all read as one tight bright blob — exactly
/// the glass-glare signature — so anything off the face has to be excluded, not just discounted.
/// Inside the oval, weight is full across the inner core and eases to zero at the rim, where the
/// "face" pixels are really hair edges, ears and background bleed.
nonisolated struct GlareFaceMask: Equatable {
    let center: CGPoint
    /// Half-width along the eye line.
    let semiAxisX: CGFloat
    /// Half-height along the brow-to-chin direction.
    let semiAxisY: CGFloat
    /// Head roll in radians: the angle of the eye line from the crop's x-axis.
    let angle: CGFloat
    let source: GlareMaskSource
    /// Zero-weight holes inside the oval: the eyes and the open mouth. Eye whites and teeth are bright,
    /// colorless, and sharply bounded — every property the glare and sheen tests look for — on every live face.
    let exclusions: [Exclusion]

    /// Axis-aligned elliptical hole; generous enough that eyelids and lashes around the eye fall inside it.
    struct Exclusion: Equatable {
        let center: CGPoint
        let semiAxisX: CGFloat
        let semiAxisY: CGFloat

        func contains(x: CGFloat, y: CGFloat) -> Bool {
            guard semiAxisX > 0, semiAxisY > 0 else { return false }
            let u = (x - center.x) / semiAxisX, v = (y - center.y) / semiAxisY
            return u * u + v * v < 1
        }

        /// Hole around a landmark outline: its bounds scaled up, with a floor on height so a nearly-closed
        /// outline (squinting, lips together) still covers what it should.
        static func around(_ outline: [CGPoint], widthScale: CGFloat, heightScale: CGFloat, minHeightToWidth: CGFloat) -> Exclusion? {
            guard let minX = outline.map(\.x).min(), let maxX = outline.map(\.x).max(),
                  let minY = outline.map(\.y).min(), let maxY = outline.map(\.y).max()
            else { return nil }
            let halfWidth = (maxX - minX) / 2 * widthScale
            let halfHeight = max((maxY - minY) / 2 * heightScale, halfWidth * minHeightToWidth)
            guard halfWidth > 0 else { return nil }
            return Exclusion(center: CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2), semiAxisX: halfWidth, semiAxisY: halfHeight)
        }
    }

    /// Cached once here because `weight(x:y:)` runs per pixel, up to ~200k times a frame.
    private let cosAngle: CGFloat
    private let sinAngle: CGFloat

    init(
        center: CGPoint, semiAxisX: CGFloat, semiAxisY: CGFloat, angle: CGFloat,
        source: GlareMaskSource, exclusions: [Exclusion] = []
    ) {
        self.center = center
        self.semiAxisX = semiAxisX
        self.semiAxisY = semiAxisY
        self.angle = angle
        self.source = source
        self.exclusions = exclusions
        self.cosAngle = cos(angle)
        self.sinAngle = sin(angle)
    }

    /// Normalized oval radius inside which every pixel counts fully; weight smoothsteps to 0 between here and 1.
    static let innerCoreRadius: Float = 0.7

    /// Forehead height above the brows as a fraction of brow-to-chin. Vision has no hairline points, so this is
    /// an estimate — kept short so the oval's top stays on skin rather than reaching into hair or background.
    static let foreheadFraction: CGFloat = 0.35

    /// Pulls the sides in from the jawline's widest points so ears (and anything worn in them) fall outside.
    static let widthInset: CGFloat = 0.95

    /// 0...1 contribution of the pixel centered at (`x`, `y`).
    func weight(x: CGFloat, y: CGFloat) -> Float {
        guard semiAxisX > 0, semiAxisY > 0 else { return 0 }
        let dx = x - center.x, dy = y - center.y
        let c = cosAngle, s = sinAngle
        let u = (dx * c + dy * s) / semiAxisX
        let v = (-dx * s + dy * c) / semiAxisY
        let r2 = Float(u * u + v * v)
        guard r2 < 1 else { return 0 }
        for exclusion in exclusions where exclusion.contains(x: x, y: y) { return 0 }
        let r = r2.squareRoot()
        let inner = Self.innerCoreRadius
        guard r > inner else { return 1 }
        let t = (1 - r) / (1 - inner)
        return t * t * (3 - 2 * t)
    }

    /// Axis-aligned bounds of the (possibly rolled) oval.
    var boundingRect: CGRect {
        let c = cosAngle, s = sinAngle
        let halfWidth = ((semiAxisX * c) * (semiAxisX * c) + (semiAxisY * s) * (semiAxisY * s)).squareRoot()
        let halfHeight = ((semiAxisX * s) * (semiAxisX * s) + (semiAxisY * c) * (semiAxisY * c)).squareRoot()
        return CGRect(x: center.x - halfWidth, y: center.y - halfHeight, width: halfWidth * 2, height: halfHeight * 2)
    }

    /// Fits the oval to landmarks already mapped into crop space. Returns `nil` when the geometry is too
    /// degenerate to trust (e.g. a jawline only a few pixels wide), so the caller falls back to `faceBox`.
    ///
    /// - Parameters:
    ///   - contour: Vision's `faceContour` — the jawline from temple to temple via the chin.
    ///   - brows: both eyebrows' points; used for where the forehead starts.
    ///   - eyes: the two eye centers, in either order; they fix the roll and the face's vertical axis.
    ///   - eyeOutlines: each eye's outline, cut out as an `Exclusion`.
    ///   - innerMouth: the inner-lip outline, cut out so teeth never count.
    static func fit(
        contour: [CGPoint], brows: [CGPoint], eyes: (CGPoint, CGPoint),
        eyeOutlines: [[CGPoint]] = [], innerMouth: [CGPoint] = []
    ) -> GlareFaceMask? {
        guard contour.count >= 3 else { return nil }
        let (a, b) = eyes.0.x <= eyes.1.x ? eyes : (eyes.1, eyes.0)
        let angle = atan2(b.y - a.y, b.x - a.x)
        let c = cos(angle), s = sin(angle)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)

        // Face frame: u along the eye line, v down toward the chin, origin between the eyes.
        func toFace(_ p: CGPoint) -> (u: CGFloat, v: CGFloat) {
            let dx = p.x - mid.x, dy = p.y - mid.y
            return (dx * c + dy * s, -dx * s + dy * c)
        }

        let contourFace = contour.map(toFace)
        guard let uMin = contourFace.map(\.u).min(),
              let uMax = contourFace.map(\.u).max(),
              let chin = contourFace.map(\.v).max()
        else { return nil }
        guard uMax - uMin > 8, chin > 4 else { return nil }

        // No brows: put them a fifth of the eyes-to-chin distance above the eyes, typical facial proportions.
        let browTop = brows.map { toFace($0).v }.min() ?? -0.2 * chin
        let browToChin = chin - browTop
        guard browToChin > 0 else { return nil }

        let top = browTop - foreheadFraction * browToChin
        let centerU = (uMin + uMax) / 2
        let centerV = (top + chin) / 2

        return GlareFaceMask(
            center: CGPoint(x: mid.x + centerU * c - centerV * s, y: mid.y + centerU * s + centerV * c),
            semiAxisX: (uMax - uMin) / 2 * widthInset,
            semiAxisY: (chin - top) / 2,
            angle: angle,
            source: .landmarks,
            exclusions: eyeOutlines.compactMap {
                Exclusion.around($0, widthScale: 1.4, heightScale: 1.8, minHeightToWidth: 0.7)
            } + [Exclusion.around(innerMouth, widthScale: 1.2, heightScale: 1.6, minHeightToWidth: 0.25)].compactMap { $0 }
        )
    }

    /// Fallback with no landmarks: Vision's box runs roughly cheek-to-cheek and brow-to-chin, so an oval
    /// inset from it stays on the face even though it can't follow the head's actual shape.
    static func faceBox(_ box: CGRect) -> GlareFaceMask {
        GlareFaceMask(
            center: CGPoint(x: box.midX, y: box.midY),
            semiAxisX: box.width * 0.34,
            semiAxisY: box.height * 0.44,
            angle: 0,
            source: .faceBox
        )
    }

    /// Offline probe only: an image already cropped to `CameraManager.renderFaceCrop`'s ~1.3x margin, with the face
    /// assumed centered — the oval fills the inner ~1/1.3 of it, matching where the face box would have been.
    static func wholeCrop(width: Int, height: Int) -> GlareFaceMask {
        let box = CGRect(x: 0, y: 0, width: width, height: height)
            .insetBy(dx: CGFloat(width) * 0.115, dy: CGFloat(height) * 0.115)
        let mask = faceBox(box)
        return GlareFaceMask(
            center: mask.center, semiAxisX: mask.semiAxisX, semiAxisY: mask.semiAxisY,
            angle: 0, source: .wholeCrop
        )
    }
}

struct GlareSample: Equatable {
    /// Native pixel width of the measured crop; `renderFaceCrop` only ever downsamples, so this
    /// is an honest detail measure — the cue confidence-weights down as it shrinks.
    let cropPixelWidth: CGFloat

    /// Mask-weighted fraction of face pixels that are near-saturated and low-chroma — direct
    /// specular reflection. The denominator is the mask's total weight, not the crop's area.
    let specularFraction: Float

    /// How concentrated the specular pixels are into one region (densest cell of an 8x8 grid
    /// laid over the face oval, by weight) vs. scattered — distinguishes glass glare from a shiny forehead.
    let specularClusterRatio: Float

    var maskSource: GlareMaskSource = .wholeCrop

    /// Mask's total weight as a fraction of the crop's pixel count — how much of the crop the cue actually read.
    var maskCoverage: Float = 1

    /// Mask-weighted fraction of face pixels that are sheen: lit by something other than the skin's own
    /// color — cooler or grayer than this face's median skin tone and brighter than the skin around them.
    /// A screen reflected in a phone's glass is a tinted, semi-transparent veil that never clips to white,
    /// so the specular test above can't see it; this can. Display-only — the cue reads `sheenBlobFraction`.
    var sheenFraction: Float = 0

    /// The largest single connected sheen region, as a fraction of the face. Skin's own shine is a few small
    /// spots; a reflection on glass is one sizeable sheet, so this — not the total — is what the cue thresholds.
    var sheenBlobFraction: Float = 0

    /// The specular reading taken over the full facial outline instead of the oval — see
    /// `GlareCueExtractor.extract(faceCrop:faceRegion:)`. The cue uses whichever of the two looks worse.
    var outlineSpecularFraction: Float = 0
    var outlineClusterRatio: Float = 0
}
