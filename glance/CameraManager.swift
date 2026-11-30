//
//  CameraManager.swift
//  glance
//
//  Owns the AVCaptureSession and publishes the newest camera frame as a CGImage. Runs entirely on-device.
//
//  Also keeps the session alive across sleep, runtime errors and device reconnects. After a deep sleep (mostly on Intel
//  Macs, where the FaceTime camera is a USB device that re-enumerates) the old `AVCaptureDeviceInput` is dead but keeps
//  the same `uniqueID`, and the session can still report `isRunning` while delivering nothing. See `recover(reason:)`.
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

/// `source` is a `CIImage` — a lazy recipe, not rendered pixels — so holding onto it costs nothing until `renderCrop` uses it.
struct CameraFrame {
    let id: UInt64
    let image: CGImage
    let source: CIImage
    let sourceSize: CGSize
}

@Observable
@MainActor
final class CameraManager: NSObject {
    private(set) var permission: CameraPermission = .notDetermined
    private(set) var isRunning: Bool = false
    private(set) var currentFrame: CameraFrame?
    private(set) var errorMessage: String?

    /// Exposed read-only so `CameraPreviewView` can attach a preview layer to the same session.
    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.jonathan.glance.camera.session")

    /// Handed to the delegate outside the actor; only ever touched via `Task { @MainActor ... }`.
    private let framePublisher = FramePublisher()

    private static let log = Logger(subsystem: "com.jonathan.glance", category: "camera")

    // MARK: Recovery state

    /// What the caller asked for, independent of what the hardware is doing. Recovery only ever restarts toward this.
    @ObservationIgnored private var wantsRunning = false
    /// Bumped by every `stop()`; async work started before a stop compares against it and bails.
    @ObservationIgnored private var runGeneration = 0
    /// The current input can't be trusted: the Mac slept, the session hit a runtime error, or the device disconnected.
    /// Forces a fresh `AVCaptureDeviceInput` even when the resolved device has the same `uniqueID`.
    @ObservationIgnored private var inputIsStale = false
    @ObservationIgnored private var lastFrameAt: ContinuousClock.Instant?
    /// When `startRunning()` last returned (it blocks for a while on some Intel cameras), so the watchdog only times the
    /// sensor's warm-up, never a start that is still in progress. nil while a start is pending.
    @ObservationIgnored private var sessionStartedAt: ContinuousClock.Instant?
    /// Reset by a delivered frame, a new `start()`, a wake or a reconnect, so only back-to-back failures count.
    @ObservationIgnored private var recoveryAttempts = 0
    @ObservationIgnored private var isRecovering = false
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var observerTokens: [(NotificationCenter, NSObjectProtocol)] = []

    /// Covers the first frame, which takes ~1 s on Intel FaceTime cameras, and any later stall.
    private let frameTimeout: Duration = .seconds(3)
    private let maxRecoveryAttempts = 3
    /// Right after a deep-sleep wake the camera can still be re-enumerating, so "no device" is often only briefly true.
    private let deviceWaitAttempts = 4
    private let deviceWaitInterval: Duration = .milliseconds(500)

    override init() {
        super.init()
        framePublisher.owner = self
        observeSessionAndSystemEvents()
    }

    deinit {
        for (center, token) in observerTokens {
            center.removeObserver(token)
        }
    }

    func start() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            permission = .granted
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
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

        errorMessage = nil
        wantsRunning = true
        recoveryAttempts = 0
        let generation = runGeneration
        configureSessionIfNeeded()

        // A session left running on a dead input (e.g. across sleep) must really stop before the input is swapped —
        // otherwise `startRunning()` sees `isRunning` and does nothing, which is the "notch scans, light stays off" bug.
        if inputIsStale {
            await stopSessionOnQueue()
            guard generation == runGeneration else { return }
        }

        await attachDevice(generation: generation)
        guard generation == runGeneration, currentInput != nil else { return }

        startSessionOnQueue()
        isRunning = true
        startWatchdog()
    }

    func stop() {
        wantsRunning = false
        runGeneration &+= 1
        watchdogTask?.cancel()
        watchdogTask = nil
        sessionQueue.async { [session] in
            if session.isRunning {
                session.stopRunning()
            }
        }
        isRunning = false
        currentFrame = nil
        lastFrameAt = nil
        sessionStartedAt = nil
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

    private var isConfigured = false
    private var currentInput: AVCaptureDeviceInput?

    private func configureSessionIfNeeded() {
        guard !isConfigured else { return }
        isConfigured = true

        session.beginConfiguration()
        // `.high` doesn't guarantee the sensor's max resolution; macOS (unlike iOS) doesn't fight an explicitly-set
        // `activeFormat`, so leaving this at `.high` and locking the format separately below is sufficient.
        session.sessionPreset = .high

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(framePublisher, queue: sessionQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        session.commitConfiguration()
    }

    /// Retries a missing device only when the input went stale, since that's when the camera may still be reappearing.
    /// A Mac that simply has no camera gets its error right away.
    private func attachDevice(generation: Int) async {
        var attempt = 1
        while !reconcileDeviceIfNeeded() {
            guard inputIsStale, attempt < deviceWaitAttempts else {
                errorMessage = "No camera device found."
                return
            }
            attempt += 1
            try? await Task.sleep(for: deviceWaitInterval)
            guard generation == runGeneration else { return }
        }
    }

    /// Called on every `start()` so a camera preference change in Settings takes effect without an app restart, and on
    /// every recovery. Returns whether a usable input is attached.
    @discardableResult
    private func reconcileDeviceIfNeeded() -> Bool {
        guard let device = CameraDeviceCatalog.resolvedDevice(), device.isConnected else { return false }
        if let currentInput, !inputIsStale, currentInput.device.isConnected,
           currentInput.device.uniqueID == device.uniqueID {
            return true
        }

        session.beginConfiguration()
        if let currentInput {
            session.removeInput(currentInput)
        }
        currentInput = nil
        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) {
                session.addInput(input)
                currentInput = input
                selectHighestResolutionFormat(for: device)
            } else {
                Self.log.error("Session refused input for \(device.localizedName, privacy: .public)")
            }
        } catch {
            Self.log.error("Couldn't open \(device.localizedName, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        session.commitConfiguration()

        guard currentInput != nil else { return false }
        inputIsStale = false
        // Anything captured on the old input predates whatever made it stale (often a sleep), so it mustn't be scanned.
        currentFrame = nil
        return true
    }

    /// Highest resolution regardless of fps — Vision still works from the downscaled frame; this only affects
    /// what `CameraFrame.source` (and therefore `renderCrop`) has to work with.
    private func selectHighestResolutionFormat(for device: AVCaptureDevice) {
        let best = device.formats.max { lhs, rhs in
            let l = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let r = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return Int(l.width) * Int(l.height) < Int(r.width) * Int(r.height)
        }
        guard let best else { return }
        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            device.unlockForConfiguration()
        } catch {
            errorMessage = "Couldn't select the camera's highest-resolution format: \(error.localizedDescription)"
        }
    }

    // MARK: Session lifecycle

    private func startSessionOnQueue() {
        sessionStartedAt = nil
        lastFrameAt = nil
        let generation = runGeneration
        sessionQueue.async { [weak self, session] in
            if !session.isRunning {
                session.startRunning()
            }
            Task { @MainActor [weak self] in
                guard let self, generation == self.runGeneration else { return }
                self.sessionStartedAt = .now
            }
        }
    }

    /// Awaitable so a rebuild can be sure the session has actually stopped before swapping its input.
    private func stopSessionOnQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [session] in
                if session.isRunning {
                    session.stopRunning()
                }
                continuation.resume()
            }
        }
    }

    /// A session can look healthy and still deliver nothing (a dead input after wake, a stall the system never reports),
    /// so frame arrival is the only signal trusted here.
    private func startWatchdog() {
        watchdogTask?.cancel()
        let generation = runGeneration
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.wantsRunning, generation == self.runGeneration else { return }
                guard !self.isRecovering, let reference = self.lastFrameAt ?? self.sessionStartedAt else { continue }
                if ContinuousClock.now - reference >= self.frameTimeout {
                    self.recover(reason: self.lastFrameAt == nil ? "no frames since start" : "frames stopped arriving")
                }
            }
        }
    }

    /// Tears the session down to a fresh input and restarts it — the in-process equivalent of relaunching the app.
    private func recover(reason: String) {
        inputIsStale = true
        guard wantsRunning, !isRecovering else { return }
        guard recoveryAttempts < maxRecoveryAttempts else {
            guard watchdogTask != nil else { return }
            Self.log.error("Camera still not delivering frames after \(self.maxRecoveryAttempts) restarts (\(reason, privacy: .public)); giving up until the next start")
            errorMessage = "The camera stopped responding. Try again, or quit and reopen glance."
            watchdogTask?.cancel()
            watchdogTask = nil
            return
        }
        recoveryAttempts += 1
        isRecovering = true
        Self.log.notice("Restarting camera session (\(reason, privacy: .public)), attempt \(self.recoveryAttempts)")

        let generation = runGeneration
        Task { [weak self] in
            guard let self else { return }
            defer { self.isRecovering = false }
            await self.stopSessionOnQueue()
            guard self.wantsRunning, generation == self.runGeneration else { return }
            await self.attachDevice(generation: generation)
            guard self.wantsRunning, generation == self.runGeneration else { return }
            guard self.currentInput != nil else {
                // No device came back yet: the next attempt waits a full timeout rather than firing on the next tick.
                self.sessionStartedAt = .now
                return
            }
            self.errorMessage = nil
            self.startSessionOnQueue()
        }
    }

    // MARK: Events

    private func observeSessionAndSystemEvents() {
        let center = NotificationCenter.default
        observe(center, AVCaptureSession.runtimeErrorNotification, object: session) { manager, note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Self.log.error("Session runtime error: \(error?.localizedDescription ?? "unknown", privacy: .public) (\(error?.code ?? 0))")
            manager.recover(reason: "runtime error")
        }
        observe(center, AVCaptureSession.wasInterruptedNotification, object: session) { _, _ in
            // Usually followed by `interruptionEnded`; if not, the watchdog notices the missing frames.
            Self.log.notice("Session interrupted")
        }
        observe(center, AVCaptureSession.interruptionEndedNotification, object: session) { manager, _ in
            Self.log.notice("Session interruption ended")
            guard manager.wantsRunning, !manager.isRecovering else { return }
            manager.startSessionOnQueue()
        }
        observe(center, AVCaptureDevice.wasDisconnectedNotification, object: nil) { manager, note in
            guard let device = note.object as? AVCaptureDevice,
                  device.uniqueID == manager.currentInput?.device.uniqueID else { return }
            Self.log.notice("Camera disconnected: \(device.localizedName, privacy: .public)")
            manager.recover(reason: "device disconnected")
        }
        observe(center, AVCaptureDevice.wasConnectedNotification, object: nil) { manager, _ in
            guard manager.wantsRunning else { return }
            let inputIsDead = manager.currentInput.map { !$0.device.isConnected } ?? true
            guard manager.inputIsStale || inputIsDead else { return }
            // A reconnect is new information, so it earns a fresh set of attempts.
            manager.recoveryAttempts = 0
            manager.recover(reason: "device reconnected")
        }

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification, object: nil) { manager, _ in
            // Stop the hardware now so nothing comes back from sleep claiming to be running, and drop the last frame so
            // a pre-sleep image can't be scanned after wake.
            manager.inputIsStale = true
            manager.currentFrame = nil
            manager.lastFrameAt = nil
            manager.sessionQueue.async { [session = manager.session] in
                if session.isRunning {
                    session.stopRunning()
                }
            }
        }
        observe(workspace, NSWorkspace.didWakeNotification, object: nil) { manager, _ in
            manager.inputIsStale = true
            guard manager.wantsRunning else { return }
            manager.recoveryAttempts = 0
            manager.recover(reason: "system wake")
        }
    }

    private func observe(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        object: AnyObject?,
        handler: @escaping @MainActor (CameraManager, Notification) -> Void
    ) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self, note)
            }
        }
        observerTokens.append((center, token))
    }

    fileprivate func publish(frame: CameraFrame) {
        // A frame already in flight when `stop()` ran would otherwise reappear after it.
        guard wantsRunning else { return }
        currentFrame = frame
        lastFrameAt = .now
        if recoveryAttempts > 0 {
            Self.log.notice("Camera recovered after \(self.recoveryAttempts) restart(s)")
            recoveryAttempts = 0
            errorMessage = nil
        }
    }

    /// Renders a native-resolution crop of `imageRect` from `frame.source`, for spoof-cue extraction which
    /// needs pixel detail (screen texture, moiré, gloss) the downscaled working frame throws away.
    nonisolated static func renderCrop(from frame: CameraFrame, imageRect: CGRect, maxEdge: CGFloat = 448) -> CGImage? {
        let workingWidth = CGFloat(frame.image.width)
        let workingHeight = CGFloat(frame.image.height)
        guard workingWidth > 0, workingHeight > 0 else { return nil }
        let scaleX = frame.sourceSize.width / workingWidth
        let scaleY = frame.sourceSize.height / workingHeight

        // Expand ~1.3x so device edges/bezels are captured for texture/moiré cues.
        let expanded = imageRect.insetBy(dx: -imageRect.width * 0.15, dy: -imageRect.height * 0.15)

        // Flip from `imageRect`'s top-left/y-down space to Core Image's bottom-left/y-up (reverse of FaceDetector.convertToImageSpace).
        let nativeX = expanded.origin.x * scaleX
        let nativeWidth = expanded.width * scaleX
        let nativeHeight = expanded.height * scaleY
        let nativeY = frame.sourceSize.height - (expanded.origin.y + expanded.height) * scaleY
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

        return cropRenderContext.createCGImage(cropped, from: cropped.extent)
    }

    /// `CIContext` is expensive to create and safe to reuse concurrently. Explicitly `nonisolated` since a `static let`
    /// on this `@MainActor` class would otherwise be main-actor-isolated, which the `nonisolated renderCrop` can't touch.
    private nonisolated static let cropRenderContext = CIContext()

    /// Sample-buffer callbacks arrive on `sessionQueue`, off the main actor; this delegate converts there, then hops back.
    private final class FramePublisher: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
        weak var owner: CameraManager?
        private let ciContext = CIContext()
        /// Detection only needs a modest resolution; the live preview renders from the capture session directly and
        /// is unaffected. The undownscaled `source` is kept alongside for callers needing native pixels (`renderCrop`).
        private let maxLongEdge: CGFloat = 640
        private var nextFrameID: UInt64 = 0

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput sampleBuffer: CMSampleBuffer,
            from connection: AVCaptureConnection
        ) {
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
                image: cgImage,
                source: sourceImage,
                sourceSize: sourceExtent.size
            )

            Task { @MainActor [weak owner] in
                owner?.publish(frame: frame)
            }
        }
    }
}
