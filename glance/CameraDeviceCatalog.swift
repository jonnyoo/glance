//
//  CameraDeviceCatalog.swift
//  glance
//
//  Resolves the app's camera preference (flat default, or split by built-in vs. external display) into the device to open.
//

import AVFoundation
import AppKit

/// `nonisolated` so `loadAvailableDevices()` can build these off the main actor.
nonisolated struct CameraDevice: Identifiable, Hashable, Sendable {
    let id: String // AVCaptureDevice.uniqueID
    let name: String
    /// An iPhone used as a webcam — usable in Settings and Face Lab, but never on the lock screen (see `isUsable`).
    let isContinuityCamera: Bool
}

enum CameraDeviceCatalog {
    /// The last discovery's result, so the Camera settings page can show its
    /// pickers immediately instead of running a discovery on the main thread
    /// as the page slides in. Empty until the first discovery finishes.
    private(set) static var lastKnownDevices: [CameraDevice] = []

    /// Blocks while CoreMediaIO enumerates devices (Continuity Camera can make
    /// that take a noticeable moment) — prefer `loadAvailableDevices()` from UI.
    static func availableDevices() -> [CameraDevice] {
        let devices = discoverDevices()
        lastKnownDevices = devices
        return devices
    }

    /// Same as `availableDevices()`, but discovers off the main thread.
    static func loadAvailableDevices() async -> [CameraDevice] {
        let devices = await Task.detached(priority: .userInitiated) { discoverDevices() }.value
        lastKnownDevices = devices
        return devices
    }

    nonisolated private static func discoverDevices() -> [CameraDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.map {
            CameraDevice(id: $0.uniqueID, name: $0.localizedName, isContinuityCamera: $0.deviceType == .continuityCamera)
        }
    }

    /// True if the currently-active screen is the Mac's built-in display
    /// (vs. an external monitor) — used to pick between the built-in/
    /// external camera overrides.
    static func isUsingBuiltInDisplay() -> Bool {
        guard let screen = NSScreen.main,
              let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { return true }
        return CGDisplayIsBuiltin(screenNumber) != 0
    }

    /// Whether the device can actually deliver frames right now. A camera that's merely listed isn't enough: the built-in
    /// camera stays listed but is *suspended* while a MacBook's lid is closed (clamshell with an external monitor and
    /// webcam), and a Continuity Camera iPhone or unplugged webcam can linger as disconnected.
    ///
    /// Continuity Camera is also unusable while the Mac is locked: macOS's ContinuityCaptureAgent disables iPhone cameras
    /// on lock and defers any start until unlock, so opening one would only wake the iPhone briefly after the user has
    /// already unlocked some other way.
    nonisolated static func isUsable(_ device: AVCaptureDevice) -> Bool {
        guard device.isConnected, !device.isSuspended else { return false }
        if device.deviceType == .continuityCamera, LockMonitor.isScreenActuallyLocked() {
            return false
        }
        return true
    }

    /// The device to open for capture. Discovers off the main thread first so a camera plugged in since the last
    /// discovery (or one that re-enumerated after wake) is found, and `lastKnownDevices` stays current.
    static func resolveDeviceForCapture() async -> AVCaptureDevice? {
        let devices = await loadAvailableDevices()
        return resolvedDevice(among: devices.map(\.id))
    }

    /// Display-specific override, then flat default, then the best usable camera. A preference pointing at a camera that
    /// can't deliver frames right now (lid closed, iPhone out of range, webcam unplugged) falls through rather than
    /// opening a dead device.
    static func resolvedDevice(among discoveredIDs: [String]? = nil) -> AVCaptureDevice? {
        let settings = GlanceSettings.shared
        let onBuiltInDisplay = isUsingBuiltInDisplay()
        let preferredIDs = onBuiltInDisplay
            ? [settings.builtInDisplayCameraID, settings.defaultCameraID]
            : [settings.externalDisplayCameraID, settings.defaultCameraID]

        for case let id? in preferredIDs {
            if let device = AVCaptureDevice(uniqueID: id), isUsable(device) {
                return device
            }
        }
        return fallbackDevice(onBuiltInDisplay: onBuiltInDisplay, among: discoveredIDs)
    }

    /// The camera used when no preference applies. Prefers the one that sits with the display in use: the built-in
    /// camera on the built-in display, otherwise a webcam. Continuity Camera comes last since the iPhone can come and go.
    static func fallbackDevice(
        onBuiltInDisplay: Bool = isUsingBuiltInDisplay(),
        among discoveredIDs: [String]? = nil
    ) -> AVCaptureDevice? {
        let ids = discoveredIDs ?? lastKnownDevices.map(\.id)
        var candidates = ids.compactMap { AVCaptureDevice(uniqueID: $0) }.filter(isUsable)
        if candidates.isEmpty {
            // Nothing discovered yet (e.g. a synchronous caller before any discovery ran).
            candidates = [
                AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified),
                AVCaptureDevice.default(for: .video),
            ].compactMap { $0 }.filter(isUsable)
        }

        func first(_ type: AVCaptureDevice.DeviceType) -> AVCaptureDevice? {
            candidates.first { $0.deviceType == type }
        }
        let builtIn = first(.builtInWideAngleCamera)
        let external = first(.external)
        let continuity = first(.continuityCamera)
        let ordered = onBuiltInDisplay ? [builtIn, external, continuity] : [external, builtIn, continuity]
        return ordered.lazy.compactMap { $0 }.first ?? candidates.first
    }
}
