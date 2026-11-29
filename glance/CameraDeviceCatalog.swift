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
        return discovery.devices.map { CameraDevice(id: $0.uniqueID, name: $0.localizedName) }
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

    /// Display-specific override, then flat default, then the system default camera.
    static func resolvedDevice() -> AVCaptureDevice? {
        let settings = GlanceSettings.shared
        let preferredID = isUsingBuiltInDisplay()
            ? (settings.builtInDisplayCameraID ?? settings.defaultCameraID)
            : (settings.externalDisplayCameraID ?? settings.defaultCameraID)

        if let preferredID, let device = AVCaptureDevice(uniqueID: preferredID) {
            return device
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(for: .video)
    }
}
