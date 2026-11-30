//
//  ScanAnimationView.swift
//  glance
//
//  Plays a scan animation once and holds its final frame — deliberately not
//  looping, since each video ends on a meaningful resolved state.
//

import SwiftUI
import AVFoundation
import AppKit

/// Which media the overlay is showing. `.idle` is a still image (the first
/// frame of the success video) so the transition into a playing video is
/// seamless.
enum ScanMedia: Equatable {
    case idle
    case success
    case failure

    var videoResourceName: String? {
        switch self {
        case .idle: return nil
        case .success: return "unlockanimation"
        case .failure: return "unsuccessfulunlockanimation"
        }
    }
}

/// `ScanAnimationView` with an animatable depth tilt. SwiftUI interpolates
/// `depthProgress` here (springs included) and re-renders every frame, which hands
/// each in-between value to the representable's `updateNSView`. A representable
/// conforming to `Animatable` itself only ever received the end value.
struct DepthScanAnimationView: View, Animatable {
    let media: ScanMedia
    var depthProgress: CGFloat

    var animatableData: CGFloat {
        get { depthProgress }
        set { depthProgress = newValue }
    }

    var body: some View {
        ScanAnimationView(media: media, depthProgress: depthProgress)
    }
}

struct ScanAnimationView: NSViewRepresentable {
    let media: ScanMedia
    /// 0 is flat; 1 is fully tilted back — bottom edge pushed away in depth, faded and
    /// blurred — around a hinge along the top edge. See `NotchGeometry.scanDepth*`.
    /// Applied in Core Animation since SwiftUI's own 3D/blur effects don't reach into
    /// an NSView-backed video. Animate it through `DepthScanAnimationView`.
    var depthProgress: CGFloat = 0

    func makeNSView(context: Context) -> ScanAnimationHostView {
        let view = ScanAnimationHostView()
        view.apply(media: media)
        view.applyDepth(progress: depthProgress)
        return view
    }

    func updateNSView(_ nsView: ScanAnimationHostView, context: Context) {
        nsView.apply(media: media)
        nsView.applyDepth(progress: depthProgress)
    }
}

final class ScanAnimationHostView: NSView {
    /// A video loaded ahead of time, paused on its first frame on its own (hidden) layer.
    ///
    /// The success video used to be created at the moment a scan resolved, which is also when macOS starts dismissing
    /// the lock screen. Loading the file and spinning up a decoder then made the first frame late, and since `AVPlayer`
    /// keeps real time, the frames it missed were skipped: the animation visibly jumped at its start.
    private final class PreparedVideo {
        let media: ScanMedia
        let player: AVPlayer
        let layer = AVPlayerLayer()

        init(media: ScanMedia, url: URL) {
            self.media = media
            player = AVPlayer(url: url)
            // This can play at the lock screen — never make noise.
            player.isMuted = true
            // Leaves the player paused on its final frame rather than rewinding.
            player.actionAtItemEnd = .none
            layer.videoGravity = .resizeAspect
            layer.isHidden = true
            layer.player = player
        }

        /// A media-services reset (e.g. across sleep) can fail an item for good; it's rebuilt rather than reused.
        var hasFailed: Bool {
            player.status == .failed || player.currentItem?.status == .failed
        }
    }

    private var videos: [ScanMedia: PreparedVideo] = [:]
    private let stillImageLayer = CALayer()
    private var currentMedia: ScanMedia?
    private var readyObservation: NSKeyValueObservation?
    private var fallbackStartWorkItem: DispatchWorkItem?
    /// Holds both media layers so the depth tilt, fade and blur apply to whichever is showing.
    private let contentLayer = CALayer()
    /// Black gradient over the media, on top of it inside `contentLayer` so it tilts along.
    /// Fades the far (bottom) edge into the panel's black background — deliberately an
    /// overlay rather than a `mask`, since a mask forces an offscreen pass whose
    /// pixel rounding made the video hop ~1px when it was removed at the end of the swing.
    private let depthShadeLayer = CAGradientLayer()
    private var depthProgress: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        // Needed for the CIFilter blur on `contentLayer`.
        layerUsesCoreImageFilters = true

        layer?.addSublayer(contentLayer)

        stillImageLayer.contentsGravity = .resizeAspect
        if let still = Self.loadStillFromBundle() {
            stillImageLayer.contents = still
        }
        contentLayer.addSublayer(stillImageLayer)

        depthShadeLayer.isHidden = true
        contentLayer.addSublayer(depthShadeLayer)

        // Loaded now, while the overlay sits closed, so resolving a scan only has to unhide a layer and press play.
        for media in [ScanMedia.success, .failure] {
            _ = preparedVideo(for: media)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = bounds
        for video in videos.values {
            video.layer.frame = contentLayer.bounds
        }
        stillImageLayer.frame = contentLayer.bounds
        depthShadeLayer.frame = contentLayer.bounds
        CATransaction.commit()
        applyDepth(progress: depthProgress, force: true)
    }

    /// Tilts the content back around its top edge so the bottom recedes in depth, and
    /// fades (bottom-weighted) and blurs it in proportion — see `ScanAnimationView.depthProgress`.
    func applyDepth(progress rawProgress: CGFloat, force: Bool = false) {
        // A spring can overshoot past 0/1; tilting forward past flat would look wrong.
        let progress = min(max(rawProgress, 0), 1)
        guard force || progress != depthProgress else { return }
        depthProgress = progress

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // Which edge is "top" depends on whether this layer tree is flipped.
        let flipped = contentLayer.contentsAreFlipped()
        let height = contentLayer.bounds.height

        guard progress > 0, height > 0 else {
            contentLayer.transform = CATransform3DIdentity
            depthShadeLayer.isHidden = true
            contentLayer.filters = nil
            return
        }

        // Rotate around the top edge rather than the center: shift the hinge to the
        // anchor, rotate, shift back. In an unflipped (y-up) tree a positive x-rotation
        // sends the lower half away from the viewer; a flipped tree needs the opposite sign.
        let hingeOffset = flipped ? -height / 2 : height / 2
        let angle = NotchGeometry.scanDepthMaxTiltDegrees * .pi / 180 * progress * (flipped ? -1 : 1)
        var transform = CATransform3DMakeTranslation(0, -hingeOffset, 0)
        transform = CATransform3DConcat(transform, CATransform3DMakeRotation(angle, 1, 0, 0))
        transform = CATransform3DConcat(transform, CATransform3DMakeTranslation(0, hingeOffset, 0))
        // Perspective goes on this layer, applied last, so its vanishing point is the
        // content's own center (its anchor). On the host layer it projected from AppKit's
        // bottom-left anchor instead, skewing the tilt sideways and shifting it left.
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / NotchGeometry.scanDepthPerspectiveDistance
        contentLayer.transform = CATransform3DConcat(transform, perspective)

        // Farther back reads as more translucent: the top stays clear, the bottom sinks
        // toward the panel's black.
        let bottomShade = NotchGeometry.scanDepthBottomFade * progress
        depthShadeLayer.colors = [NSColor.black.withAlphaComponent(0).cgColor, NSColor.black.withAlphaComponent(bottomShade).cgColor]
        depthShadeLayer.startPoint = CGPoint(x: 0.5, y: flipped ? 0 : 1)
        depthShadeLayer.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
        depthShadeLayer.isHidden = false

        // A CIFilter renders the layer offscreen, and dropping it shifts the video by a
        // sub-pixel rounding step. So the blur ramps to zero at `scanDepthBlurCutoff` —
        // while the video is still visibly swinging, where that step can't be seen — rather
        // than at the very end, when the video has settled and the hop is obvious.
        let cutoff = NotchGeometry.scanDepthBlurCutoff
        let blurAmount = cutoff < 1 ? max(0, (progress - cutoff) / (1 - cutoff)) : 0
        let blurRadius = NotchGeometry.scanDepthMaxBlur * blurAmount
        if blurRadius > 0.01, let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(blurRadius, forKey: kCIInputRadiusKey)
            contentLayer.filters = [blur]
        } else {
            contentLayer.filters = nil
        }
    }

    func apply(media: ScanMedia) {
        guard media != currentMedia else { return }
        currentMedia = media
        cancelPendingStart()

        let target = media.videoResourceName == nil ? nil : preparedVideo(for: media)
        for video in videos.values where video !== target {
            rewind(video)
        }
        guard let target else {
            stillImageLayer.isHidden = false
            return
        }
        start(target)
    }

    /// Reveals and plays `video` once its layer has a frame to show — never before, or playback would run ahead of what's
    /// on screen and skip frames. The still (the success video's first frame) stays up meanwhile, so the wait is invisible.
    /// Preloading makes it normally zero.
    private func start(_ video: PreparedVideo) {
        let begin: () -> Void = { [weak self, weak video] in
            guard let self, let video, self.currentMedia == video.media else { return }
            self.cancelPendingStart()
            // Without disabling implicit actions, toggling `isHidden` cross-fades both
            // layers over CALayer's default duration instead of swapping instantly.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.layer.isHidden = false
            self.stillImageLayer.isHidden = true
            CATransaction.commit()
            video.player.play()
        }

        if video.layer.isReadyForDisplay {
            begin()
            return
        }
        readyObservation = video.layer.observe(\.isReadyForDisplay, options: [.new]) { _, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async { begin() }
        }
        // Safety net only — if isReadyForDisplay never fires for some reason, play anyway rather than stick on the still.
        let fallback = DispatchWorkItem { begin() }
        fallbackStartWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: fallback)
    }

    private func cancelPendingStart() {
        readyObservation = nil
        fallbackStartWorkItem?.cancel()
        fallbackStartWorkItem = nil
    }

    /// Hidden, paused and back on its first frame, ready for the next resolve.
    private func rewind(_ video: PreparedVideo) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.layer.isHidden = true
        CATransaction.commit()
        video.player.pause()
        if video.player.currentTime() != .zero {
            video.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    /// The preloaded video for `media`, rebuilt if its item failed. Inserted below `depthShadeLayer` so the tilt's shade
    /// still covers it.
    private func preparedVideo(for media: ScanMedia) -> PreparedVideo? {
        if let video = videos[media], !video.hasFailed {
            return video
        }
        videos[media]?.layer.removeFromSuperlayer()
        videos[media] = nil

        guard let resource = media.videoResourceName,
              let url = Bundle.main.url(forResource: resource, withExtension: "mp4") else {
            assertionFailure("\(media) video missing from bundle — check glance/Resources/")
            return nil
        }
        let video = PreparedVideo(media: media, url: url)
        video.layer.frame = contentLayer.bounds
        contentLayer.insertSublayer(video.layer, below: depthShadeLayer)
        videos[media] = video
        return video
    }

    /// The asset lives in Resources/ rather than an asset catalog, so
    /// `NSImage(named:)` won't find it — load by URL instead.
    private static func loadStillFromBundle() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "unlockstatic", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }
}
