//
//  CameraManager.swift
//  glance
//
//  Owns the AVCaptureSession and publishes the newest camera frame as a CGImage. Runs entirely on-device.
//
//  Every start builds a fresh session. After a deep sleep (mostly on Intel Macs, where the FaceTime camera is a USB device
//  that re-enumerates) or a USB infrared capture, the old `AVCaptureDeviceInput` is dead but keeps the same `uniqueID`, and
//  a session can still report `isRunning` while delivering nothing. A running camera is also rebuilt after sleep, runtime
//  errors, stalls and reconnects. See `recover(reason:)`.
//

@preconcurrency import AVFoundation
import AppKit
import CoreImage
import Observation
import os

enum CameraPermission {
    case notDetermined
    case granted
    case denied
}

/// `source` is a `CIImage` — a lazy recipe, not rendered pixels — so holding onto it costs nothing until a crop is rendered.
struct CameraFrame {
    let id: UInt64
    let capturedAt: ContinuousClock.Instant
    let image: CGImage
    let source: CIImage
    let sourceSize: CGSize

    /// Which capture session produced this frame. A change mid-scan means the camera was restarted, so whatever was seen
    /// before it isn't continuous with what comes after.
    var sessionID: UInt64 { id >> Self.sessionIDShift }
    nonisolated fileprivate static let sessionIDShift: UInt64 = 32
}

/// A native-resolution crop plus the region of the working frame (`CameraFrame.image`, top-left origin) it covers,
/// so points measured on the working frame — face landmarks — can be placed on the crop's pixels.
nonisolated struct RenderedCrop {
    let image: CGImage
    let workingRect: CGRect

    func cropPoint(fromWorking point: CGPoint) -> CGPoint {
        guard workingRect.width > 0, workingRect.height > 0 else { return .zero }
        return CGPoint(
            x: (point.x - workingRect.minX) * CGFloat(image.width) / workingRect.width,
            y: (point.y - workingRect.minY) * CGFloat(image.height) / workingRect.height
        )
    }

    func cropRect(fromWorking rect: CGRect) -> CGRect {
        let origin = cropPoint(fromWorking: rect.origin)
        let far = cropPoint(fromWorking: CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(x: origin.x, y: origin.y, width: far.x - origin.x, height: far.y - origin.y)
    }
}

@Observable
@MainActor
final class CameraManager: NSObject {
    private(set) var permission: CameraPermission = .notDetermined
    private(set) var isRunning: Bool = false
    private(set) var currentFrame: CameraFrame?
    private(set) var errorMessage: String?

    /// Exposed read-only so `CameraPreviewView` can attach a preview layer to the same session. Replaced on every start and
    /// recovery, so the preview has to follow it.
    private(set) var session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.jonathan.glance.camera.session")

    /// `nonisolated` so work running on `sessionQueue` can log too.
    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "camera")

    /// Bumped by every `start()` and `stop()`; async work belonging to an earlier run compares against it and bails.
    @ObservationIgnored private var runGeneration: UInt64 = 0
    /// Bumped whenever the session is replaced or retired. Frames carry it, so one from an earlier session is never published.
    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    // AVCaptureVideoDataOutput does not retain its delegate.
    @ObservationIgnored private var framePublisher: FramePublisher?

    // MARK: Recovery state

    /// The run has a session (or is recovering one). Recovery only ever restarts toward this.
    @ObservationIgnored private var wantsRunning = false
    /// `start()` finished opening the camera. Until then it handles problems itself.
    @ObservationIgnored private var hasStarted = false
    /// The camera this run opened. Recovery reopens exactly this one, never a substitute.
    @ObservationIgnored private var openedDevice: (id: String, type: AVCaptureDevice.DeviceType)?
    @ObservationIgnored private var lastFrameAt: ContinuousClock.Instant?
    /// When the session last finished starting (it blocks for a while on some Intel cameras), so the watchdog only times the
    /// sensor's warm-up, never a start that is still in progress.
    @ObservationIgnored private var sessionStartedAt: ContinuousClock.Instant?
    /// Retired for sleep; nothing restarts until the Mac wakes or someone calls `start()`.
    @ObservationIgnored private var isRetiredForSleep = false
    /// Reset by a delivered frame, a new `start()`, a wake or a reconnect, so only back-to-back failures count.
    @ObservationIgnored private var recoveryAttempts = 0
    /// The run whose recovery is in flight, if any.
    @ObservationIgnored private var recoveringRun: UInt64?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var observerTokens: [(NotificationCenter, NSObjectProtocol)] = []

    /// Covers the first frame, which takes ~1.3 s on a BRIO and ~1 s on Intel FaceTime cameras, and any later stall.
    private let frameTimeout: Duration = .seconds(3)
    private let maxRecoveryAttempts = 3
    /// Right after a deep-sleep wake the camera can still be re-enumerating, so "no device" is often only briefly true.
    private let deviceWaitAttempts = 4
    private let deviceWaitInterval: Duration = .milliseconds(500)
    /// Formats that can't sustain this are stills-oriented (e.g. a Logitech C920's 2304×1536 tops out at 2 fps).
    private let minimumFormatFrameRate: Float64 = 15
    /// Cameras whose highest-resolution format produced no frames — they get a conservative ≤1080p format from then on.
    /// Some webcams list formats they can't stream over the current link (a 4K mode behind a USB 2 hub). Set explicitly
    /// rather than left to the preset, since the device would otherwise keep the format that failed.
    @ObservationIgnored private var formatOverrideFailedDeviceIDs: Set<String> = []
    @ObservationIgnored private var currentInputUsesCustomFormat = false

    override init() {
        super.init()
        observeSessionAndSystemEvents()
    }

    deinit {
        for (center, token) in observerTokens {
            center.removeObserver(token)
        }
    }

    func start() async {
        // Retires the old session before any suspension. A concurrent stop/start
        // cannot let this request's old session stop a newer request's camera.
        endRun()
        isRetiredForSleep = false
        let run = runGeneration
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            permission = .granted
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard run == runGeneration, !Task.isCancelled else { return }
            permission = granted ? .granted : .denied
        default:
            permission = .denied
        }

        guard permission == .granted else {
            errorMessage = "Camera access not granted (status: \(describe(status))). " +
                (status == .restricted
                    ? "macOS reports this as *restricted* — not a simple user denial. This usually means Screen Time content restrictions or an MDM/profile policy is blocking camera access for this app; toggling it in System Settings > Privacy & Security > Camera won't help until that restriction is lifted."
                    : "Enable it in System Settings > Privacy & Security > Camera. If glance isn't listed there, quit the app, run `tccutil reset Camera com.jonathan.glance` in Terminal, then relaunch so macOS asks again.")
            return
        }

        guard run == runGeneration, !Task.isCancelled else { return }
        errorMessage = nil
        // Reattaching the USB driver completes before AVFoundation necessarily
        // republishes the BRIO. Wait briefly for the selected device; never
        // substitute another camera while it is absent.
        let deviceDeadline = ContinuousClock.now + .seconds(5)
        var selectedDevice = await CameraDeviceCatalog.resolveDeviceForCapture()
        while selectedDevice == nil && ContinuousClock.now < deviceDeadline {
            guard run == runGeneration, !Task.isCancelled else { return }
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return }
            guard run == runGeneration, !Task.isCancelled else { return }
            selectedDevice = await CameraDeviceCatalog.resolveDeviceForCapture()
        }
        guard run == runGeneration, !Task.isCancelled else { return }
        guard let device = selectedDevice else {
            errorMessage = "The selected camera is unavailable. Reconnect it or choose a camera in Settings."
            return
        }

        wantsRunning = true
        let error = await openSession(on: device)
        guard run == runGeneration else { return }
        if Task.isCancelled || error != nil {
            stop()
            errorMessage = error
            return
        }
        hasStarted = true
        startWatchdog()
    }

    func stop() {
        endRun()
        framePublisher = nil
    }

    /// Drain and release AVFoundation's USB objects before the helper takes
    /// the BRIO. A queued stop alone does not complete the handoff.
    func stopAndWait() async {
        stop()
        await withCheckedContinuation { continuation in
            sessionQueue.async { continuation.resume() }
        }
    }

    /// Everything `stop()` and a new `start()` share: no earlier run, recovery or frame can have any effect after this.
    private func endRun() {
        runGeneration &+= 1
        wantsRunning = false
        hasStarted = false
        openedDevice = nil
        recoveryAttempts = 0
        recoveringRun = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        isRunning = false
        retireCurrentSession()
    }

    /// Drops the current session and its last frame. Callbacks it already queued are ignored from here on.
    private func retireCurrentSession() {
        sessionGeneration &+= 1
        currentFrame = nil
        lastFrameAt = nil
        sessionStartedAt = nil
        retire(session)
    }

    private func retire(_ retired: AVCaptureSession) {
        sessionQueue.async {
            if retired.isRunning { retired.stopRunning() }
            retired.beginConfiguration()
            for output in retired.outputs {
                (output as? AVCaptureVideoDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
                retired.removeOutput(output)
            }
            for input in retired.inputs { retired.removeInput(input) }
            retired.commitConfiguration()
        }
    }

    private func describe(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    /// Replaces the session with a new one on `device` and starts it. USB IR capture detaches and reattaches the BRIO's
    /// drivers; its uniqueID survives, but the old CMIO input/connection does not, so the stopped pipeline is never reused.
    /// Returns an error message, or nil on success and when something newer already replaced this session.
    private func openSession(on device: AVCaptureDevice) async -> String? {
        retireCurrentSession()
        let token = sessionGeneration
        let replacement = AVCaptureSession()
        let publisher = FramePublisher(owner: self, generation: token)
        session = replacement
        framePublisher = publisher
        openedDevice = (device.uniqueID, device.deviceType)
        currentInputUsesCustomFormat = false
        isRunning = true
        Self.log.notice("Opening camera \(device.localizedName, privacy: .public) (\(device.deviceType.rawValue, privacy: .public))")

        let conservativeFormat = formatOverrideFailedDeviceIDs.contains(device.uniqueID)
        let minimumFrameRate = minimumFormatFrameRate
        let result: (error: String?, usesCustomFormat: Bool) = await withCheckedContinuation { continuation in
            sessionQueue.async { [sessionQueue] in
                continuation.resume(returning: Self.configureAndStart(
                    replacement, device: device, publisher: publisher, queue: sessionQueue,
                    conservativeFormat: conservativeFormat, minimumFrameRate: minimumFrameRate))
            }
        }
        guard token == sessionGeneration else { return nil }
        currentInputUsesCustomFormat = result.usesCustomFormat
        sessionStartedAt = .now
        return result.error
    }

    /// Configuration, start, stop and teardown all run on sessionQueue, never the main thread: opening a device can block for
    /// tens to hundreds of ms, right as the notch animates in.
    private nonisolated static func configureAndStart(
        _ session: AVCaptureSession, device: AVCaptureDevice,
        publisher: FramePublisher, queue: DispatchQueue,
        conservativeFormat: Bool, minimumFrameRate: Float64
    ) -> (error: String?, usesCustomFormat: Bool) {
        session.beginConfiguration()
        session.sessionPreset = .high
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(publisher, queue: queue)
        let usesCustomFormat: Bool
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration()
                return ("Could not connect to the selected camera.", false)
            }
            session.addInput(input)
            session.addOutput(output)
            usesCustomFormat = selectCaptureFormat(for: device, conservative: conservativeFormat, minimumFrameRate: minimumFrameRate)
        } catch {
            session.commitConfiguration()
            return ("Could not start the selected camera: " + error.localizedDescription, false)
        }
        session.commitConfiguration()
        session.startRunning()
        return (session.isRunning ? nil : "The selected camera could not start. Try again.", usesCustomFormat)
    }

    /// Highest resolution among formats that can actually stream — Vision still works from the downscaled frame; this
    /// only affects what `CameraFrame.source` (and therefore `renderRegion`) has to work with. Returns whether the
    /// high-resolution choice was applied (as opposed to the conservative fallback or the preset's own choice).
    /// `conservative` is for cameras whose highest-resolution format produced no frames (see `formatOverrideFailedDeviceIDs`).
    private nonisolated static func selectCaptureFormat(
        for device: AVCaptureDevice, conservative: Bool, minimumFrameRate: Float64
    ) -> Bool {
        let minimumFrameRate = conservative ? 24 : minimumFrameRate
        let streamable = device.formats.filter { format in
            if conservative {
                let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                guard max(dimensions.width, dimensions.height) <= 1920 else { return false }
            }
            return format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= minimumFrameRate }
        }
        let best = streamable.max { lhs, rhs in
            let l = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let r = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return Int(l.width) * Int(l.height) < Int(r.width) * Int(r.height)
        }
        guard let best else { return false }
        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            device.unlockForConfiguration()
            return !conservative
        } catch {
            // Not fatal: the preset's default format still works, just at a lower resolution for spoof-cue crops.
            log.error("Couldn't select a high-resolution format: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: Recovery

    /// A session can look healthy and still deliver nothing (a dead input after wake, a stall the system never reports),
    /// so frame arrival is the only signal trusted here.
    private func startWatchdog() {
        watchdogTask?.cancel()
        let run = runGeneration
        let watchdogStartedAt = ContinuousClock.now
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.wantsRunning, run == self.runGeneration else { return }
                guard self.recoveringRun == nil, !self.isRetiredForSleep else { continue }
                let reference = self.lastFrameAt ?? self.sessionStartedAt ?? watchdogStartedAt
                if ContinuousClock.now - reference >= self.frameTimeout {
                    let neverDelivered = self.lastFrameAt == nil
                    if neverDelivered { self.distrustCustomFormatIfExternal() }
                    self.recover(reason: neverDelivered ? "no frames since start" : "frames stopped arriving")
                }
            }
        }
    }

    /// A webcam that never delivers a frame on its custom format may not be able to stream it; built-in cameras always can,
    /// and they're the ones a dead input after wake affects, so they keep their high-resolution format.
    private func distrustCustomFormatIfExternal() {
        guard currentInputUsesCustomFormat, let openedDevice, openedDevice.type != .builtInWideAngleCamera else { return }
        formatOverrideFailedDeviceIDs.insert(openedDevice.id)
        Self.log.notice("No frames on the camera's custom format; using a conservative format from now on")
    }

    /// Replaces the session with a fresh one on the same camera — the in-process equivalent of relaunching the app. Never
    /// moves to another camera: a run keeps the one it started with, or reports that it's gone.
    private func recover(reason: String) {
        guard wantsRunning, hasStarted, !isRetiredForSleep, recoveringRun == nil, let openedDevice else { return }
        guard recoveryAttempts < maxRecoveryAttempts else {
            guard watchdogTask != nil else { return }
            Self.log.error("Camera still not delivering frames after \(self.maxRecoveryAttempts) restarts (\(reason, privacy: .public)); giving up until it reconnects or the next start")
            errorMessage = "The camera stopped responding. Try again, or quit and reopen glance."
            watchdogTask?.cancel()
            watchdogTask = nil
            retireCurrentSession()
            return
        }
        recoveryAttempts += 1
        let run = runGeneration
        recoveringRun = run
        Self.log.notice("Restarting camera session (\(reason, privacy: .public)), attempt \(self.recoveryAttempts)")
        retireCurrentSession()

        Task { [weak self] in
            guard let self else { return }
            // A newer run may have its own recovery by now; only clear this one's.
            defer { if self.recoveringRun == run { self.recoveringRun = nil } }
            var device: AVCaptureDevice?
            for attempt in 1...self.deviceWaitAttempts {
                device = await CameraDeviceCatalog.reopenableDevice(id: openedDevice.id)
                guard run == self.runGeneration, !self.isRetiredForSleep else { return }
                if device != nil || attempt == self.deviceWaitAttempts { break }
                try? await Task.sleep(for: self.deviceWaitInterval)
                guard run == self.runGeneration, !self.isRetiredForSleep else { return }
            }
            guard let device else {
                // It didn't come back yet: the next attempt waits a full timeout rather than firing on the next tick.
                self.sessionStartedAt = .now
                return
            }
            if let error = await self.openSession(on: device) {
                // The watchdog tries again, up to the limit.
                Self.log.error("Camera restart failed: \(error, privacy: .public)")
            }
        }
    }

    // MARK: Events

    private func observeSessionAndSystemEvents() {
        let center = NotificationCenter.default
        observe(center, AVCaptureSession.runtimeErrorNotification) { manager, note in
            guard manager.isCurrentSession(note) else { return }
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Self.log.error("Session runtime error: \(error?.localizedDescription ?? "unknown", privacy: .public) (\(error?.code ?? 0))")
            manager.recover(reason: "runtime error")
        }
        observe(center, AVCaptureSession.wasInterruptedNotification) { manager, note in
            guard manager.isCurrentSession(note) else { return }
            // Usually followed by `interruptionEnded`; if not, the watchdog notices the missing frames.
            Self.log.notice("Session interrupted")
        }
        observe(center, AVCaptureSession.interruptionEndedNotification) { manager, note in
            guard manager.isCurrentSession(note), manager.wantsRunning, manager.recoveringRun == nil else { return }
            Self.log.notice("Session interruption ended")
            manager.sessionQueue.async { [session = manager.session] in
                // A session retired meanwhile has no inputs left; leave it stopped.
                if !session.isRunning, !session.inputs.isEmpty { session.startRunning() }
            }
        }
        observe(center, AVCaptureDevice.wasDisconnectedNotification) { manager, note in
            guard let device = note.object as? AVCaptureDevice, device.uniqueID == manager.openedDevice?.id else { return }
            Self.log.notice("Camera disconnected: \(device.localizedName, privacy: .public)")
            manager.recover(reason: "device disconnected")
        }
        observe(center, AVCaptureDevice.wasConnectedNotification) { manager, note in
            guard manager.wantsRunning, manager.hasStarted, manager.lastFrameAt == nil,
                  let device = note.object as? AVCaptureDevice, device.uniqueID == manager.openedDevice?.id else { return }
            // A reconnect is new information, so it earns a fresh set of attempts.
            manager.recoveryAttempts = 0
            manager.recover(reason: "device reconnected")
            if manager.watchdogTask == nil { manager.startWatchdog() }
        }

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { manager, _ in
            guard manager.wantsRunning else { return }
            // Stop the hardware now so nothing comes back from sleep claiming to be running, and drop the last frame so
            // a pre-sleep image can't be scanned after wake.
            manager.isRetiredForSleep = true
            manager.retireCurrentSession()
        }
        observe(workspace, NSWorkspace.didWakeNotification) { manager, _ in
            // A `start()` since the sleep already opened a fresh session; leave that one alone.
            guard manager.isRetiredForSleep else { return }
            manager.isRetiredForSleep = false
            manager.recoveryAttempts = 0
            manager.recover(reason: "system wake")
        }
    }

    private func isCurrentSession(_ note: Notification) -> Bool {
        (note.object as? AVCaptureSession) === session
    }

    private func observe(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        handler: @escaping @MainActor (CameraManager, Notification) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self, note)
            }
        }
        observerTokens.append((center, token))
    }

    fileprivate func publish(frame: CameraFrame, generation: UInt64) {
        // A callback queued before stop must never become a new scan's proof.
        guard isRunning, sessionGeneration == generation else { return }
        currentFrame = frame
        lastFrameAt = .now
        if recoveryAttempts > 0 {
            Self.log.notice("Camera recovered after \(self.recoveryAttempts) restart(s)")
            recoveryAttempts = 0
            errorMessage = nil
        }
    }

    // MARK: Crops

    /// Renders exactly `imageRect` at native resolution, for recognition detail the downscaled working frame throws away.
    nonisolated static func renderCrop(from frame: CameraFrame, imageRect: CGRect, maxEdge: CGFloat = 448) -> CGImage? {
        renderRegion(from: frame, imageRect: imageRect, maxEdge: maxEdge)?.image
    }

    /// The detected face at native resolution plus a ~1.3x margin, so the jawline and forehead aren't clipped where Vision's
    /// box runs tight. For the glare cue only, which masks back down to the face: background outside it must never count as
    /// a facial reflection. DeviceBezelDetector independently examines the full camera frame.
    nonisolated static func renderFaceCrop(from frame: CameraFrame, imageRect: CGRect) -> RenderedCrop? {
        renderRegion(from: frame, imageRect: imageRect.insetBy(dx: -imageRect.width * 0.15, dy: -imageRect.height * 0.15), maxEdge: 448)
    }

    private nonisolated static func renderRegion(from frame: CameraFrame, imageRect: CGRect, maxEdge: CGFloat) -> RenderedCrop? {
        let workingWidth = CGFloat(frame.image.width)
        let workingHeight = CGFloat(frame.image.height)
        guard workingWidth > 0, workingHeight > 0 else { return nil }
        let scaleX = frame.sourceSize.width / workingWidth
        let scaleY = frame.sourceSize.height / workingHeight

        // Flip from `imageRect`'s top-left/y-down space to Core Image's bottom-left/y-up (reverse of FaceDetector.convertToImageSpace).
        let nativeX = imageRect.origin.x * scaleX
        let nativeWidth = imageRect.width * scaleX
        let nativeHeight = imageRect.height * scaleY
        let nativeY = frame.sourceSize.height - (imageRect.origin.y + imageRect.height) * scaleY
        var nativeRect = CGRect(x: nativeX, y: nativeY, width: nativeWidth, height: nativeHeight)

        let sourceExtent = CGRect(origin: .zero, size: frame.sourceSize)
        nativeRect = nativeRect.intersection(sourceExtent)
        guard !nativeRect.isEmpty else { return nil }

        var cropped = frame.source.cropped(to: nativeRect)
            .transformed(by: CGAffineTransform(translationX: -nativeRect.minX, y: -nativeRect.minY))
        let longEdge = max(nativeRect.width, nativeRect.height)
        if longEdge > maxEdge {
            let scale = maxEdge / longEdge
            cropped = cropped.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        guard let image = cropRenderContext.createCGImage(cropped, from: cropped.extent) else { return nil }

        // Back to working-frame space, after clipping to the frame edge, so landmarks map onto the crop exactly.
        let workingRect = CGRect(
            x: nativeRect.minX / scaleX,
            y: (frame.sourceSize.height - nativeRect.maxY) / scaleY,
            width: nativeRect.width / scaleX,
            height: nativeRect.height / scaleY
        )
        return RenderedCrop(image: image, workingRect: workingRect)
    }

    /// `CIContext` is expensive to create and safe to reuse concurrently. Explicitly `nonisolated` since a `static let`
    /// on this `@MainActor` class would otherwise be main-actor-isolated, which the `nonisolated renderRegion` can't touch.
    private nonisolated static let cropRenderContext = CameraManager.makeBackgroundCIContext()

    /// Frame work runs while the notch is animating, so its GPU passes yield to the window server's instead of competing
    /// with them for the same frame deadline.
    nonisolated static func makeBackgroundCIContext() -> CIContext {
        CIContext(options: [.priorityRequestLow: true])
    }

    /// Sample-buffer callbacks arrive on `sessionQueue`, off the main actor; this delegate converts there, then hops back.
    /// Explicitly `nonisolated` (the project defaults to the main actor) since it's handed to the output on `sessionQueue`
    /// and called there. `@unchecked Sendable`: its mutable state is only touched on `sessionQueue`.
    private nonisolated final class FramePublisher: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private weak var owner: CameraManager?
        private let generation: UInt64

        init(owner: CameraManager, generation: UInt64) {
            self.owner = owner
            self.generation = generation
            // Unique across restarts, so a scan never mistakes a new session's frame for one it already processed.
            self.nextFrameID = generation << CameraFrame.sessionIDShift
            super.init()
        }
        private let ciContext = CameraManager.makeBackgroundCIContext()
        /// Detection only needs a modest resolution; the live preview renders from the capture session directly and
        /// is unaffected. The undownscaled `source` is kept alongside for callers needing native pixels (`renderCrop`, `renderFaceCrop`).
        private let maxLongEdge: CGFloat = 640
        private var nextFrameID: UInt64

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput sampleBuffer: CMSampleBuffer,
            from connection: AVCaptureConnection
        ) {
            let capturedAt = ContinuousClock.now
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let sourceImage = CIImage(cvPixelBuffer: pixelBuffer)
            let sourceExtent = sourceImage.extent
            var ciImage = sourceImage
            let longEdge = max(ciImage.extent.width, ciImage.extent.height)
            if longEdge > maxLongEdge {
                let scale = maxLongEdge / longEdge
                ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }

            nextFrameID &+= 1
            let frame = CameraFrame(
                id: nextFrameID,
                capturedAt: capturedAt,
                image: cgImage,
                source: sourceImage,
                sourceSize: sourceExtent.size
            )

            Task { @MainActor [weak owner, generation] in
                owner?.publish(frame: frame, generation: generation)
            }
        }
    }
}
