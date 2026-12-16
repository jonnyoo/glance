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
        let devices = cameraDevices(discoverDevices(allowContinuity: GlanceSettings.shared.allowContinuityCamera))
        lastKnownDevices = devices
        return devices
    }

    /// Same as `availableDevices()`, but discovers off the main thread.
    static func loadAvailableDevices() async -> [CameraDevice] {
        let allowContinuity = GlanceSettings.shared.allowContinuityCamera
        let devices = await Task.detached(priority: .userInitiated) {
            cameraDevices(discoverDevices(allowContinuity: allowContinuity))
        }.value
        lastKnownDevices = devices
        return devices
    }

    nonisolated private static func cameraDevices(_ devices: [AVCaptureDevice]) -> [CameraDevice] {
        devices.map { CameraDevice(id: $0.uniqueID, name: $0.localizedName, isContinuityCamera: isContinuity($0)) }
    }

    /// Both signals: `isContinuityCamera` also covers an iPhone reported under another device type.
    nonisolated private static func isContinuity(_ device: AVCaptureDevice) -> Bool {
        device.deviceType == .continuityCamera || device.isContinuityCamera
    }

    nonisolated private static func discoverDevices(allowContinuity: Bool) -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if allowContinuity { types.append(.continuityCamera) }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        return discovery.devices.filter { allowContinuity || !isContinuity($0) }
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
        if isContinuity(device), LockMonitor.isScreenActuallyLocked() {
            return false
        }
        return true
    }

    /// The camera the user picked: display-specific override, then flat default. Nil means "System default".
    private static var preferredID: String? {
        let settings = GlanceSettings.shared
        return isUsingBuiltInDisplay()
            ? (settings.builtInDisplayCameraID ?? settings.defaultCameraID)
            : (settings.externalDisplayCameraID ?? settings.defaultCameraID)
    }

    /// The device to open for capture. Discovers off the main thread first so a camera plugged in since the last
    /// discovery (or one that re-enumerated after wake or a USB infrared capture) is found, and `lastKnownDevices` stays
    /// current. Nil when the picked camera is absent — never a different one.
    static func resolveDeviceForCapture() async -> AVCaptureDevice? {
        device(preferredID: preferredID, among: await loadAvailableDevices().map(\.id))
    }

    /// The same camera again, once it's back and can deliver frames — for restarting a capture that stalled.
    static func reopenableDevice(id: String) async -> AVCaptureDevice? {
        device(preferredID: id, among: await loadAvailableDevices().map(\.id))
    }

    /// A saved choice must not silently fall back to a different camera while USB IR capture temporarily removes the
    /// selected BRIO from macOS, or because it is unplugged or suspended: absent means unavailable. Only "System default"
    /// (nil) picks a camera on its own.
    static func device(preferredID: String?, among discoveredIDs: [String]? = nil) -> AVCaptureDevice? {
        let ids = discoveredIDs ?? availableDevices().map(\.id)
        guard let preferredID else { return fallbackDevice(among: ids) }
        guard ids.contains(preferredID), let device = AVCaptureDevice(uniqueID: preferredID), isUsable(device) else { return nil }
        return device
    }

    /// The camera used when no preference applies. Prefers the one that sits with the display in use: the built-in
    /// camera on the built-in display, otherwise a webcam. Continuity Camera comes last since the iPhone can come and go.
    private static func fallbackDevice(among ids: [String]) -> AVCaptureDevice? {
        let candidates = ids.compactMap { AVCaptureDevice(uniqueID: $0) }.filter(isUsable)
        let continuity = candidates.first(where: isContinuity)
        let fixed = candidates.filter { !isContinuity($0) }
        let builtIn = fixed.first { $0.deviceType == .builtInWideAngleCamera }
        let external = fixed.first { $0.deviceType == .external }
        let ordered = isUsingBuiltInDisplay() ? [builtIn, external, continuity] : [external, builtIn, continuity]
        return ordered.lazy.compactMap { $0 }.first ?? candidates.first
    }
}
