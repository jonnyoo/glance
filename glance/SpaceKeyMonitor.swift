//
//  SpaceKeyMonitor.swift
//  glance
//
//  Detects the space key on the lock screen via raw IOKit HID reads — Secure Event Input suppresses every other keyboard tap there.
//
//  FALLBACK — newer macOS no longer delivers keyboard HID values to apps while the lock screen is up (confirmed Nov 2026:
//  `IOHIDManagerOpen` succeeds but the callback never fires while locked; `CGEventSource.keyState` for space stays false too).
//  What still updates there is WindowServer's "seconds since last keyDown" counter, which ignores mouse movement but can't say
//  *which* key. So when the HID stream is silent, a fresh key press (after `freshPressIdleGap` with no keys) stands in for space.
//  Where HID still works, its space-only callback wins and the fallback stays quiet — see `handlePossibleFallbackPress()`.
//  Callers MUST `stop()` before synthesizing keystrokes (password injection uses the same HID keyDown counter); otherwise
//  the fallback treats those as a space press and restarts a scan on top of the unlock animation.
//
//  glance never appears under Input Monitoring: TCC resolves that gate against Accessibility first, and glance already requires
//  Accessibility to type the password, so `IOHIDCheckAccess` grants without ever registering it there.
//
//  Graceful degradation: if access isn't granted or `IOHIDManagerOpen` fails, `start()` no-ops rather than crashing.
//
//  Not a keylogger: only runs while locked + opted into "On space", the HID callback checks only whether the key is the spacebar,
//  and the fallback only ever learns *that* a key went down, never which one.
//

import Foundation
import IOKit.hid
import CoreGraphics
import OSLog

@MainActor
final class SpaceKeyMonitor {
    /// Traces the Input Monitoring handshake, otherwise invisible since TCC decisions happen out of process.
    static let log = Logger(subsystem: "com.jonathan.glance", category: "inputmonitoring")

    /// Fires on key-down only, not release or auto-repeat.
    var onSpaceKeyDown: (() -> Void)?

    private var manager: IOHIDManager?

    /// Polls the keyDown counter while running — see the FALLBACK note in the file header.
    private var fallbackTimer: Timer?
    /// In-flight "wait to see if HID also heard this press" wait; cancelled by `stop()`.
    private var fallbackConfirmationTask: Task<Void, Never>?
    /// The counter's previous reading. A drop means a key went down since; its old value is how long the keyboard had been idle.
    private var lastKeyDownAge: CFTimeInterval = 0
    /// Last time the HID stream delivered *any* keyboard value (identity not recorded) — proof the space-only path is alive.
    private var lastHIDKeyboardActivity: ContinuousClock.Instant?

    private static let fallbackPollInterval: TimeInterval = 0.05
    /// Only a press after this much keyboard silence counts, so typing the password doesn't restart a scan on every key.
    private static let freshPressIdleGap: CFTimeInterval = 1.0
    /// How long to wait for the HID callback to report the same press before assuming HID is blocked.
    private static let hidConfirmationDelay: Duration = .milliseconds(150)
    /// HID activity this recent means the space-only path saw the press, so the fallback must not also fire.
    private static let hidActivityWindow: Duration = .milliseconds(500)

    // MARK: - Input Monitoring permission (static — callable without an instance)

    /// `denied` matters on its own: once set, no API can re-prompt — only System Settings can undo it.
    enum InputMonitoringAccess {
        case granted
        case denied
        case notDetermined
    }

    static var inputMonitoringAccess: InputMonitoringAccess {
        let raw = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        let state: InputMonitoringAccess
        switch raw {
        case kIOHIDAccessTypeGranted: state = .granted
        case kIOHIDAccessTypeDenied: state = .denied
        default: state = .notDetermined
        }
        log.info("checkAccess -> \(String(describing: state), privacy: .public) (raw \(raw.rawValue)), xcodeLaunched=\(isLaunchedByXcode, privacy: .public)")
        return state
    }

    /// Never prompts. True whenever Accessibility is granted (see file header), so it tracks `KeystrokeInjector.isAccessibilityTrusted()`.
    static func hasInputMonitoringAccess() -> Bool {
        inputMonitoringAccess == .granted
    }

    /// True when launched by Xcode's Run button, which makes TCC decisions attribute to Xcode, not glance — test permission
    /// behavior from an independently launched copy instead (`open /path/to/glance.app`, or a build in /Applications).
    static var isLaunchedByXcode: Bool {
        ProcessInfo.processInfo.environment["__XCODE_BUILT_PRODUCTS_DIR_PATHS"] != nil
    }

    /// Near-always a no-op: already satisfied through Accessibility. Skipped under Xcode, where it would attribute to Xcode instead.
    @discardableResult
    static func requestInputMonitoringAccess() -> Bool {
        guard !isLaunchedByXcode else {
            log.error("requestAccess SKIPPED — launched by Xcode, request would be attributed to Xcode")
            return hasInputMonitoringAccess()
        }
        let granted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        log.info("requestAccess -> \(granted, privacy: .public)")
        return granted
    }

    // MARK: - Lifecycle

    /// Idempotent; fails closed if access was revoked between the caller's check and here.
    func start() {
        startFallback()
        guard manager == nil else { return }

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Match physical keyboards only, not every HID device.
        let match: [String: Int] = [
            kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard,
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)

        // Capture-less C callback; `self` threaded through the context pointer. `passUnretained` is safe since this object
        // always `stop()`s (unregistering) before deallocation.
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(mgr, { context, _, _, value in
            guard let context else { return }
            let element = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(element) == UInt32(kHIDPage_KeyboardOrKeypad) else { return }
            let isSpaceDown = IOHIDElementGetUsage(element) == UInt32(kHIDUsage_KeyboardSpacebar)
                && IOHIDValueGetIntegerValue(value) == 1 // key-down only
            let monitor = Unmanaged<SpaceKeyMonitor>.fromOpaque(context).takeUnretainedValue()
            // Already on the main thread (scheduled on the main run loop); hop onto the main actor to satisfy isolation.
            Task { @MainActor in
                monitor.lastHIDKeyboardActivity = .now
                if isSpaceDown { monitor.onSpaceKeyDown?() }
            }
        }, context)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        // Ground truth about HID access (unlike IOHIDCheckAccess); logged since a failure here is a silent no-op on the lock screen.
        let result = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            Self.log.error("IOHIDManagerOpen FAILED (0x\(String(result, radix: 16), privacy: .public)) — relying on the key-press fallback")
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            return
        }
        Self.log.info("listening for space on the lock screen")
        manager = mgr
    }

    /// Stops listening. Idempotent. Callers must stop before synthesizing keystrokes
    /// (password injection): the fallback can't tell those apart from a real press.
    func stop() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        fallbackConfirmationTask?.cancel()
        fallbackConfirmationTask = nil
        lastHIDKeyboardActivity = nil
        guard let mgr = manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
    }

    // MARK: - Key-press fallback

    private func startFallback() {
        guard fallbackTimer == nil else { return }
        lastKeyDownAge = Self.secondsSinceLastKeyDown()
        let timer = Timer(timeInterval: Self.fallbackPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollKeyDownCounter() }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    private static func secondsSinceLastKeyDown() -> CFTimeInterval {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    }

    private func pollKeyDownCounter() {
        let age = Self.secondsSinceLastKeyDown()
        defer { lastKeyDownAge = age }
        // The counter only goes down when a key is pressed; `lastKeyDownAge` is how long the keyboard was quiet before it.
        guard age < lastKeyDownAge, lastKeyDownAge >= Self.freshPressIdleGap else { return }
        fallbackConfirmationTask?.cancel()
        fallbackConfirmationTask = Task { [weak self] in
            try? await Task.sleep(for: Self.hidConfirmationDelay)
            guard !Task.isCancelled else { return }
            self?.handlePossibleFallbackPress()
        }
    }

    /// HID heard this press → it already handled it (and knew whether it was space), so stay out of the way.
    private func handlePossibleFallbackPress() {
        guard fallbackTimer != nil else { return } // stopped meanwhile (e.g. unlocked)
        if let lastHIDKeyboardActivity, ContinuousClock.now - lastHIDKeyboardActivity < Self.hidActivityWindow {
            return
        }
        Self.log.info("key press seen via fallback (HID silent) — treating as space")
        onSpaceKeyDown?()
    }

    deinit {
        // Always stopped before teardown (on unlock/disable), so nothing to unwind here.
    }
}
