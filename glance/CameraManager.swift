//
//  CameraManager.swift
//  glance
//
//  Owns the AVCaptureSession and publishes the newest camera frame as a CGImage. Runs entirely on-device.
//

@preconcurrency import AVFoundation
import AppKit
import CoreImage
import Observation
import OSLog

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
    private static let log = Logger(subsystem: "com.jonathan.glance", category: "camera")

    private(set) var permission: CameraPermission = .notDetermined
    private(set) var isRunning: Bool = false
    private(set) var currentFrame: CameraFrame?
    private(set) var errorMessage: String?

    /// Exposed read-only so `CameraPreviewView` can attach a preview layer to the same session.
    nonisolated let session = AVCaptureSession()
    @ObservationIgnored nonisolated private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored nonisolated private let sessionQueue = DispatchQueue(label: "com.jonathan.glance.camera.session")

    /// Only mutated on `sessionQueue`.
    @ObservationIgnored nonisolated(unsafe) private var isConfigured = false
    @ObservationIgnored nonisolated(unsafe) private var currentInput: AVCaptureDeviceInput?

    /// Set across system sleep/wake or AVCapture runtime errors so the next `start()` tears down
    /// and reopens the capture input instead of reusing a stale pre-sleep camera stream.
    @ObservationIgnored private var needsInputRebuild = false
    @ObservationIgnored private var startGeneration: UInt64 = 0
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var captureObservers: [NSObjectProtocol] = []

    /// Handed to the delegate outside the actor; only ever touched via `Task { @MainActor ... }`.
    private let framePublisher = FramePublisher()

    override init() {
        super.init()
        framePublisher.owner = self
        installLifecycleObservers()
    }

    deinit {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        let defaultCenter = NotificationCenter.default
        for observer in captureObservers {
            defaultCenter.removeObserver(observer)
        }
    }

    private func installLifecycleObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.needsInputRebuild = true
                if self.isRunning {
                    self.stop()
                }
            }
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.needsInputRebuild = true
            }
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.needsInputRebuild = true
            }
        })

        let defaultCenter = NotificationCenter.default
        captureObservers.append(defaultCenter.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let err = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown error"
            Task { @MainActor [weak self] in
                Self.log.error("AVCaptureSession runtime error: \(err, privacy: .public)")
                self?.needsInputRebuild = true
            }
        })
        captureObservers.append(defaultCenter.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.needsInputRebuild = true
            }
        })
    }

    func start() async {
        startGeneration &+= 1
        let generation = startGeneration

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

        guard generation == startGeneration else { return }

        guard permission == .granted else {
            errorMessage = "Camera access not granted (status: \(describe(status))). " +
                (status == .restricted
                    ? "macOS reports this as *restricted* — not a simple user denial. This usually means Screen Time content restrictions or an MDM/profile policy is blocking camera access for this app; toggling it in System Settings > Privacy & Security > Camera won't help until that restriction is lifted."
                    : "Enable it in System Settings > Privacy & Security > Camera. If glance isn't listed there, quit the app, run `tccutil reset Camera com.jonathan.glance` in Terminal, then relaunch so macOS asks again.")
            return
        }

        errorMessage = nil
        currentFrame = nil
        isRunning = true

        // After wake from sleep, VDCAssistant / camera hardware can need up to ~1.5s to become
        // ready and start delivering frames. Retry rebuilding the capture input if no frames arrive.
        let maxAttempts = needsInputRebuild ? 3 : 2
        for attempt in 1...maxAttempts {
            guard generation == startGeneration, isRunning else { return }

            let device = CameraDeviceCatalog.resolvedDevice()
            let forceRebuild = needsInputRebuild || attempt > 1
            let startError = await startSessionOnQueue(device: device, forceRebuild: forceRebuild)
            guard generation == startGeneration, isRunning else { return }

            if let startError {
                if attempt < maxAttempts {
                    Self.log.warning("Camera start attempt \(attempt) failed (\(startError, privacy: .public)); retrying after wake delay")
                    try? await Task.sleep(for: .milliseconds(450))
                    continue
                }
                errorMessage = startError
                stop()
                return
            }

            // Wait briefly for the first live frame so a slow post-wake camera initialization
            // doesn't silently burn the face-recognition timeout window.
            let frameWaitDeadline = ContinuousClock.now + (attempt == 1 && !forceRebuild ? .milliseconds(600) : .milliseconds(1_100))
            while currentFrame == nil && ContinuousClock.now < frameWaitDeadline {
                guard generation == startGeneration, isRunning else { return }
                try? await Task.sleep(for: .milliseconds(40))
            }

            if currentFrame != nil {
                needsInputRebuild = false
                return
            }

            if attempt < maxAttempts {
                Self.log.warning("No camera frames arrived on attempt \(attempt); rebuilding capture input")
                needsInputRebuild = true
            }
        }

        // If `session.isRunning` succeeded but frames are still warming up, let the caller proceed
        // so the scan loop can continue catching frames as soon as they arrive.
        needsInputRebuild = false
    }

    func stop() {
        startGeneration &+= 1
        isRunning = false
        currentFrame = nil
        sessionQueue.async { [session] in
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func startSessionOnQueue(device: AVCaptureDevice?, forceRebuild: Bool) async -> String? {
        let publisher = framePublisher
        return await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                if forceRebuild && session.isRunning {
                    session.stopRunning()
                }
                configureSessionIfNeeded(publisher: publisher)
                if let err = reconcileDeviceIfNeeded(device: device, forceRebuild: forceRebuild) {
                    continuation.resume(returning: err)
                    return
                }
                if !session.isRunning {
                    session.startRunning()
                }
                if !session.isRunning {
                    continuation.resume(returning: "Camera failed to start running.")
                    return
                }
                continuation.resume(returning: nil)
            }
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

    nonisolated private func configureSessionIfNeeded(publisher: FramePublisher) {
        guard !isConfigured else { return }
        isConfigured = true

        session.beginConfiguration()
        // `.high` doesn't guarantee the sensor's max resolution; macOS (unlike iOS) doesn't fight an explicitly-set
        // `activeFormat`, so leaving this at `.high` and locking the format separately below is sufficient.
        session.sessionPreset = .high

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(publisher, queue: sessionQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        session.commitConfiguration()
    }

    /// Called on every `start()` on `sessionQueue` so device preference changes and post-sleep
    /// camera reconnections take effect without an app restart.
    nonisolated private func reconcileDeviceIfNeeded(device: AVCaptureDevice?, forceRebuild: Bool) -> String? {
        guard let device else {
            return "No camera device found."
        }
        guard forceRebuild || device.uniqueID != currentInput?.device.uniqueID else {
            return nil
        }

        session.beginConfiguration()
        if let existing = currentInput {
            session.removeInput(existing)
            currentInput = nil
        }

        var errorOut: String?
        if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
            session.addInput(input)
            currentInput = input
            errorOut = selectHighestResolutionFormat(for: device)
        } else {
            errorOut = "No camera device found."
        }
        session.commitConfiguration()
        return errorOut
    }

    /// Highest resolution regardless of fps — Vision still works from the downscaled frame; this only affects
    /// what `CameraFrame.source` (and therefore `renderCrop`) has to work with.
    nonisolated private func selectHighestResolutionFormat(for device: AVCaptureDevice) -> String? {
        let best = device.formats.max { lhs, rhs in
            let l = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let r = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return Int(l.width) * Int(l.height) < Int(r.width) * Int(r.height)
        }
        guard let best else { return nil }
        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            device.unlockForConfiguration()
            return nil
        } catch {
            return "Couldn't select the camera's highest-resolution format: \(error.localizedDescription)"
        }
    }

    fileprivate func publish(frame: CameraFrame) {
        guard isRunning else { return }
        currentFrame = frame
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
