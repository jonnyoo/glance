//
//  EdgeLightController.swift
//  glance
//
//  Glance's own "edge light": a soft white glow around the screen's edges that lights the user's face when the room is too
//  dark for the camera.
//
//  HDR: on displays with EDR headroom (e.g. a MacBook Pro's XDR panel) the glow is drawn brighter than SDR white, so macOS
//  drives those pixels above normal brightness — even when the display itself is dimmed. Plain SDR white elsewhere.
//
//  Shown on the lock screen the same way the notch overlay is: SkyLight delegation while actually locked (see NotchSkyLight).
//

import Foundation
import AppKit
import QuartzCore
import os

@MainActor
final class EdgeLightController {
    static let shared = EdgeLightController()

    private var window: NSPanel?
    private let glowView = EdgeGlowView()
    private var isSkyLightDelegated = false
    /// Distinguishes "asked to show" from the window still fading out, so a hide's completion can't order out a re-show.
    private(set) var isShown = false

    private let fadeDuration: TimeInterval = 0.35

    static let log = Logger(subsystem: "com.jonathan.glance", category: "edgelight")

    private init() {}

    /// Settings' eye button: shows the light for a few seconds. HDR headroom still gets logged by `show()`.
    func preview() async {
        guard !isShown else { return }
        show()
        try? await Task.sleep(for: .seconds(4))
        hide()
    }

    func show() {
        guard !isShown, let screen = NotchGeometry.preferredScreen() else { return }
        isShown = true

        let window = windowIfNeeded()
        window.setFrame(screen.frame, display: false)
        glowView.render(for: screen)
        if !window.isVisible { window.alphaValue = 0 }
        window.orderFrontRegardless()

        if !isSkyLightDelegated, LockMonitor.isScreenActuallyLocked(), let skyLight = NotchSkyLight.shared {
            skyLight.delegate(window)
            isSkyLightDelegated = true
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = fadeDuration
            window.animator().alphaValue = 1
        }

        // Logged so a lock-screen run can be checked afterwards (`log show --predicate 'category == "edgelight"'`) — there's
        // no other way to tell whether HDR engages behind the lock screen.
        let locked = isSkyLightDelegated
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            Self.log.info("edge light shown (locked=\(locked, privacy: .public)); screen HDR headroom now \(screen.maximumExtendedDynamicRangeColorComponentValue, privacy: .public)x")
        }
    }

    func hide() {
        guard isShown, let window else { return }
        isShown = false
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = fadeDuration
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShown else { return }
                if self.isSkyLightDelegated, let skyLight = NotchSkyLight.shared {
                    skyLight.undelegate(window)
                    self.isSkyLightDelegated = false
                }
                window.orderOut(nil)
            }
        })
    }

    private func windowIfNeeded() -> NSPanel {
        if let window { return window }
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        // One below `NotchWindow`'s level, so the notch overlay always draws on top of the glow.
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = glowView
        window = panel
        return panel
    }

    // MARK: - Brightness

    /// Mean luma of `image`, 0 (black) to 1 (white). Averages a tiny downsample, so it's cheap enough to run per frame.
    nonisolated static func averageLuma(of image: CGImage) -> Double {
        let width = 32, height = 18
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return 1 } // Unmeasurable counts as bright: never light the screen on a guess.
        return Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count * 255)
    }
}

/// Decides, frame by frame within one scan cycle, whether it's dark enough to turn the edge light on.
///
/// Latches on: once lit, the glow itself brightens the camera image, so re-measuring would just switch it straight back off
/// and flicker. It stays on until the cycle ends and the coordinator hides it.
struct EdgeLightDecider {
    /// Camera auto-exposure starts dark and takes a moment to settle; judging those first frames would light up every room.
    private let warmUp: Duration = .milliseconds(800)
    private let sampleInterval: Duration = .milliseconds(250)
    /// Consecutive dark samples required, so one dark frame (a hand passing the lens) doesn't trigger it.
    private let requiredDarkSamples = 3

    private let startedAt = ContinuousClock.now
    private var lastSampleAt: ContinuousClock.Instant?
    private var darkSamples = 0
    private(set) var isLatchedOn: Bool

    /// `alreadyOn`: a cycle that supersedes one which lit the light keeps it — this cycle would measure a lit (bright) room.
    init(alreadyOn: Bool) {
        isLatchedOn = alreadyOn
    }

    /// Whether a new luma sample is wanted right now — sampling is throttled, and skipped entirely once decided.
    var wantsSample: Bool {
        guard !isLatchedOn, ContinuousClock.now - startedAt >= warmUp else { return false }
        guard let lastSampleAt else { return true }
        return ContinuousClock.now - lastSampleAt >= sampleInterval
    }

    /// Returns true exactly once: the moment the light should turn on.
    mutating func record(luma: Double, threshold: Double) -> Bool {
        lastSampleAt = .now
        darkSamples = luma < threshold ? darkSamples + 1 : 0
        guard darkSamples >= requiredDarkSamples else { return false }
        isLatchedOn = true
        return true
    }
}

/// Draws the glow as a layer bitmap rather than SwiftUI
private final class EdgeGlowView: NSView {
    /// Solid out to roughly `bandWidth - falloff`, then fades to nothing by `bandWidth + falloff` (points from the edge).
    private let bandWidth: CGFloat = 75
    private let falloff: CGFloat = 50
    /// Warm white (~4500K), in linear light. Straight white read as clinical next to a dark lock screen.
    private let warmth: (r: Float, g: Float, b: Float) = (1.0, 0.80, 0.60)
    /// Cap on how far past SDR white to go. Enough to light a face; the full headroom (up to 16x on XDR) is harsh up close
    /// and would also clip the fade into a hard edge once the panel runs out of brightness.
    private let maxHeadroom: CGFloat = 4
    /// Points per bitmap pixel. The glow is a smooth gradient, so a coarse bitmap stretched to fill the screen looks identical.
    private let pointsPerPixel: CGFloat = 4

    private var renderedKey: (size: CGSize, headroom: CGFloat)?

    init() {
        super.init(frame: .zero)
        // Layer-hosting (our own layer, set before `wantsLayer`), not AppKit layer-backed. Measured on an XDR panel: a
        // layer-backed view took ~2s to ramp up to full HDR headroom, a hosting one engaged instantly — and the light is only
        // up for the few seconds of a scan.
        layer = CALayer()
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.magnificationFilter = .linear
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func render(for screen: NSScreen) {
        let size = screen.frame.size
        let headroom = min(max(screen.maximumPotentialExtendedDynamicRangeColorComponentValue, 1), maxHeadroom)
        if let key = renderedKey, key.size == size, key.headroom == headroom { return }
        guard let layer, let image = makeImage(size: size, headroom: headroom) else { return }
        renderedKey = (size, headroom)

        layer.contents = image
        if headroom > 1 {
            if #available(macOS 26.0, *) {
                layer.preferredDynamicRange = .high
                layer.contentsHeadroom = headroom
            } else {
                layer.wantsExtendedDynamicRangeContent = true
            }
        }
    }

    /// Premultiplied RGBA floats in extended linear sRGB: colour channels reach `headroom` where the glow is solid.
    private func makeImage(size: CGSize, headroom: CGFloat) -> CGImage? {
        let width = max(Int((size.width / pointsPerPixel).rounded(.up)), 2)
        let height = max(Int((size.height / pointsPerPixel).rounded(.up)), 2)
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let context = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 32, bytesPerRow: width * 16, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      | CGBitmapInfo.floatComponents.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue
              ),
              let data = context.data
        else { return nil }

        let pixels = data.bindMemory(to: Float.self, capacity: width * height * 4)
        let gain = Float(headroom)
        let fadeStart = bandWidth - falloff, fadeEnd = bandWidth + falloff

        /// 1 at the edge, easing to 0 by `fadeEnd` points in.
        func coverage(_ distance: CGFloat) -> Float {
            let t = min(max((distance - fadeStart) / (fadeEnd - fadeStart), 0), 1)
            return Float(1 - t * t * (3 - 2 * t))
        }

        for y in 0..<height {
            let py = (CGFloat(y) + 0.5) * pointsPerPixel
            let cy = coverage(min(py, size.height - py))
            for x in 0..<width {
                let px = (CGFloat(x) + 0.5) * pointsPerPixel
                let cx = coverage(min(px, size.width - px))
                // Soft union of the two axes, so corners round off instead of meeting in a diagonal crease.
                let alpha = 1 - (1 - cx) * (1 - cy)
                let i = (y * width + x) * 4
                pixels[i] = warmth.r * gain * alpha
                pixels[i + 1] = warmth.g * gain * alpha
                pixels[i + 2] = warmth.b * gain * alpha
                pixels[i + 3] = alpha
            }
        }
        return context.makeImage()
    }
}

/// How dark it must be before the edge light turns on — named stops rather than a raw luma value.
enum EdgeLightSensitivity: Int, CaseIterable {
    case onlyVeryDark, standard, dimRooms

    var title: String {
        switch self {
        case .onlyVeryDark: return String(localized: "Very dark")
        case .standard: return String(localized: "Default")
        case .dimRooms: return String(localized: "Dim")
        }
    }

    /// Mean camera luma (0–1) below which it counts as dark.
    var lumaThreshold: Double {
        switch self {
        case .onlyVeryDark: return 0.07
        case .standard: return 0.13
        case .dimRooms: return 0.22
        }
    }

    var sliderIndex: Double { Double(Self.allCases.firstIndex(of: self) ?? 1) }

    static func from(sliderIndex: Double) -> Self {
        let clamped = Int(sliderIndex.rounded())
        return allCases.indices.contains(clamped) ? allCases[clamped] : .standard
    }
}
