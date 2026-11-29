//
//  PasswordPromptMonitor.swift
//  glance
//
//  Detects unlocked-screen password prompts that Glance can satisfy with Face Unlock:
//  1. Terminal `sudo` prompts (via sysctl process/tty state + ECHO-off + AX verification).
//  2. macOS system authorization/keychain dialogs (SecurityAgent, coreautha, System Settings, etc.).
//
//  Browser webpage password inputs are deliberately excluded so the stored Mac password
//  is never typed into a website.
//

import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Observation
import OSLog

nonisolated enum PasswordPromptKind: Equatable, Sendable {
    case terminalSudo(pid: pid_t, ttyPath: String, hostAppPID: pid_t, hostBundleID: String)
    case systemDialog(pid: pid_t, bundleID: String, windowNumber: CGWindowID?, requiresUsePasswordButton: Bool)
}

nonisolated struct ActivePasswordPrompt: Equatable, Sendable {
    let key: String
    let kind: PasswordPromptKind
    let displaySummary: String
}

@Observable
@MainActor
final class PasswordPromptMonitor {
    private(set) var activePrompt: ActivePasswordPrompt?

    var isMonitoringEnabled = false {
        didSet {
            guard isMonitoringEnabled != oldValue else { return }
            reconcileLifecycle()
        }
    }

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var workspaceObserver: NSObjectProtocol?
    @ObservationIgnored private let detectionQueue = DispatchQueue(label: "com.jonathan.glance.prompt-monitor", qos: .utility)
    @ObservationIgnored private var isDetecting = false

    private let pollInterval: Duration = .milliseconds(350)

    init() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerImmediateCheck()
            }
        }
    }

    deinit {
        pollTask?.cancel()
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
    }

    func refreshConfiguration() {
        reconcileLifecycle()
    }

    func triggerImmediateCheck() {
        guard isMonitoringEnabled else { return }
        runDetectionPass()
    }

    private func reconcileLifecycle() {
        if isMonitoringEnabled {
            startPollingIfNeeded()
            runDetectionPass()
        } else {
            stopPolling()
            activePrompt = nil
        }
    }

    private func startPollingIfNeeded() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: self.pollInterval)
                guard !Task.isCancelled, self.isMonitoringEnabled else { break }
                self.runDetectionPass()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func runDetectionPass() {
        guard !isDetecting else { return }
        guard !LockMonitor.isScreenActuallyLocked(),
              SecureCredentialManager.hasStoredPassword(),
              KeystrokeInjector.isAccessibilityTrusted()
        else {
            if activePrompt != nil { activePrompt = nil }
            return
        }

        let checkSudo = GlanceSettings.shared.unlockTerminalSudo
        let checkDialogs = GlanceSettings.shared.unlockSystemPasswordPrompts
        guard checkSudo || checkDialogs else {
            if activePrompt != nil { activePrompt = nil }
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPID = frontApp?.processIdentifier ?? 0
        let frontBundleID = frontApp?.bundleIdentifier ?? ""

        isDetecting = true
        detectionQueue.async { [weak self] in
            let detected = PasswordPromptDetector.detect(
                checkSudo: checkSudo,
                checkSystemDialogs: checkDialogs,
                frontmostPID: frontPID,
                frontmostBundleID: frontBundleID
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isDetecting = false
                guard self.isMonitoringEnabled else {
                    self.activePrompt = nil
                    return
                }
                if self.activePrompt != detected {
                    self.activePrompt = detected
                }
            }
        }
    }

    /// Synchronous validation callable from background tasks inside `FaceUnlockCoordinator`
    /// and right before password injection.
    nonisolated static func isPromptStillValid(_ prompt: ActivePasswordPrompt) -> Bool {
        guard !LockMonitor.isScreenActuallyLocked(),
              KeystrokeInjector.isAccessibilityTrusted() else {
            return false
        }

        switch prompt.kind {
        case .terminalSudo(let pid, let ttyPath, let hostAppPID, let hostBundleID):
            let currentFrontPID: pid_t
            if Thread.isMainThread {
                currentFrontPID = MainActor.assumeIsolated {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                }
            } else {
                currentFrontPID = DispatchQueue.main.sync {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                }
            }
            guard currentFrontPID == hostAppPID else { return false }
            return SudoPromptDetector.isSudoPromptActive(
                pid: pid,
                ttyPath: ttyPath,
                hostAppPID: hostAppPID,
                hostBundleID: hostBundleID
            )

        case .systemDialog(let pid, let bundleID, let windowNumber, _):
            return SystemPasswordDialogDetector.isDialogStillActive(
                pid: pid,
                bundleID: bundleID,
                windowNumber: windowNumber
            )
        }
    }
}

// MARK: - Top-level detector

nonisolated enum PasswordPromptDetector {
    static func detect(
        checkSudo: Bool,
        checkSystemDialogs: Bool,
        frontmostPID: pid_t,
        frontmostBundleID: String
    ) -> ActivePasswordPrompt? {
        // System auth dialogs (e.g., SecurityAgent / coreautha) sit modally on top
        // of whatever app triggered them, so check them first.
        if checkSystemDialogs,
           let dialog = SystemPasswordDialogDetector.detect(
               frontmostPID: frontmostPID,
               frontmostBundleID: frontmostBundleID
           ) {
            return dialog
        }

        if checkSudo, frontmostPID > 0,
           let sudoPrompt = SudoPromptDetector.detect(
               frontmostPID: frontmostPID,
               frontmostBundleID: frontmostBundleID
           ) {
            return sudoPrompt
        }

        return nil
    }
}

// MARK: - Terminal sudo detector

nonisolated enum SudoPromptDetector {
    private static let log = Logger(subsystem: "com.jonathan.glance", category: "promptmonitor")

    private static let dedicatedTerminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
    ]

    private static let axBufferTerminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
    ]

    private static let ideBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "com.apple.dt.Xcode",
    ]

    static func detect(frontmostPID: pid_t, frontmostBundleID: String) -> ActivePasswordPrompt? {
        let procs = allProcesses()
        guard !procs.isEmpty else { return nil }

        let uid = getuid()
        let sudoProcs = procs.filter { proc in
            proc.kp_eproc.e_pcred.p_ruid == uid && processName(proc) == "sudo"
        }
        guard !sudoProcs.isEmpty else { return nil }

        var byPID: [pid_t: kinfo_proc] = [:]
        var parentsWithChildren: Set<pid_t> = []
        byPID.reserveCapacity(procs.count)
        for proc in procs {
            let pid = proc.kp_proc.p_pid
            byPID[pid] = proc
            parentsWithChildren.insert(proc.kp_eproc.e_ppid)
        }

        for sudo in sudoProcs {
            let pid = sudo.kp_proc.p_pid
            // Once `sudo` starts executing the elevated command, it spawns a child.
            guard !parentsWithChildren.contains(pid) else { continue }
            guard let ttyPath = activePromptTTYPath(for: sudo) else { continue }

            let isDescendant = isAncestor(pid: frontmostPID, of: pid, byPID: byPID)
            let isTmuxInKnownTerminal = !isDescendant
                && (dedicatedTerminalBundleIDs.contains(frontmostBundleID) || ideBundleIDs.contains(frontmostBundleID))
                && hasTmuxClient(under: frontmostPID, procs: procs, byPID: byPID)

            guard isDescendant || isTmuxInKnownTerminal else { continue }
            guard isFocusedSurfaceSafeForSudo(
                frontmostPID: frontmostPID,
                frontmostBundleID: frontmostBundleID
            ) else {
                log.debug("sudo pid=\(pid) tty=\(ttyPath, privacy: .public) skipped: focused surface in \(frontmostBundleID, privacy: .public) is not terminal")
                continue
            }

            return ActivePasswordPrompt(
                key: "sudo:\(pid):\(ttyPath)",
                kind: .terminalSudo(
                    pid: pid,
                    ttyPath: ttyPath,
                    hostAppPID: frontmostPID,
                    hostBundleID: frontmostBundleID
                ),
                displaySummary: "sudo (\(ttyPath))"
            )
        }

        return nil
    }

    static func isSudoPromptActive(
        pid: pid_t,
        ttyPath: String,
        hostAppPID: pid_t,
        hostBundleID: String
    ) -> Bool {
        let procs = allProcesses()
        var byPID: [pid_t: kinfo_proc] = [:]
        var parentsWithChildren: Set<pid_t> = []
        for proc in procs {
            byPID[proc.kp_proc.p_pid] = proc
            parentsWithChildren.insert(proc.kp_eproc.e_ppid)
        }

        guard let sudo = byPID[pid],
              sudo.kp_eproc.e_pcred.p_ruid == getuid(),
              processName(sudo) == "sudo",
              !parentsWithChildren.contains(pid),
              activePromptTTYPath(for: sudo) == ttyPath
        else { return false }

        return isFocusedSurfaceSafeForSudo(
            frontmostPID: hostAppPID,
            frontmostBundleID: hostBundleID
        )
    }

    private static func activePromptTTYPath(for proc: kinfo_proc) -> String? {
        let tdev = proc.kp_eproc.e_tdev
        // NODEV on macOS is -1 (0xFFFF_FFFF)
        guard tdev != -1 else { return nil }
        let pgid = proc.kp_eproc.e_pgid
        let tpgid = proc.kp_eproc.e_tpgid
        guard tpgid > 0, pgid == tpgid else { return nil }

        guard let devCString = devname(tdev, S_IFCHR) else { return nil }
        let devShort = String(cString: devCString)
        guard devShort.hasPrefix("tty") else { return nil }
        let ttyPath = "/dev/\(devShort)"

        guard isTTYWaitingForPassword(ttyPath) else { return nil }
        return ttyPath
    }

    /// `sudo` prompts in canonical mode with ECHO disabled (`!(c_lflag & ECHO) && (c_lflag & ICANON)`).
    private static func isTTYWaitingForPassword(_ ttyPath: String) -> Bool {
        let fd = open(ttyPath, O_RDONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var term = termios()
        guard tcgetattr(fd, &term) == 0 else { return false }
        let echoEnabled = (term.c_lflag & tcflag_t(ECHO)) != 0
        let canonicalEnabled = (term.c_lflag & tcflag_t(ICANON)) != 0
        return !echoEnabled && canonicalEnabled
    }

    private static func isFocusedSurfaceSafeForSudo(
        frontmostPID: pid_t,
        frontmostBundleID: String
    ) -> Bool {
        let appElement = AXUIElementCreateApplication(frontmostPID)
        guard let focused = AXHelpers.elementAttribute(appElement, kAXFocusedUIElementAttribute) else {
            // GPU terminals (e.g., Ghostty/Alacritty/Kitty) often have no AX focused element.
            return dedicatedTerminalBundleIDs.contains(frontmostBundleID) || ideBundleIDs.contains(frontmostBundleID)
        }

        let role = AXHelpers.stringAttribute(focused, kAXRoleAttribute) ?? ""

        // For Terminal.app / iTerm2, inspect the active tab's trailing buffer so a background
        // tab running `sudo` never triggers while the user is looking at another tab.
        if axBufferTerminalBundleIDs.contains(frontmostBundleID) {
            guard role == (kAXTextAreaRole as String) else { return false }
            if let tail = AXHelpers.textTail(of: focused, maxChars: 350) {
                return looksLikeSudoPasswordPrompt(tail)
            }
            return true
        }

        if dedicatedTerminalBundleIDs.contains(frontmostBundleID) {
            return true
        }

        // For IDEs (VS Code, Cursor, Zed, Xcode), distinguish the integrated terminal from
        // source editors and single-line inputs (Command Palette, Find, Search).
        let descriptor = [
            AXHelpers.stringAttribute(focused, kAXDescriptionAttribute),
            AXHelpers.stringAttribute(focused, kAXTitleAttribute),
            AXHelpers.stringAttribute(focused, kAXRoleDescriptionAttribute),
            AXHelpers.stringAttribute(focused, kAXIdentifierAttribute),
            AXHelpers.stringAttribute(focused, kAXHelpAttribute),
        ]
        .compactMap { $0?.lowercased() }
        .joined(separator: " ")

        // Check for "terminal" before role filtering: VS Code's xterm-helper-textarea sets
        // `aria-multiline="false"`, which Chromium exposes to macOS Accessibility as `AXTextField`.
        if descriptor.contains("terminal") {
            return true
        }

        if role == (kAXTextFieldRole as String) {
            return false
        }

        if role == (kAXTextAreaRole as String),
           descriptor.contains("editor") || descriptor.contains("source code") || descriptor.contains("find") || descriptor.contains("search") {
            return false
        }
        return true
    }

    private static func looksLikeSudoPasswordPrompt(_ tail: String) -> Bool {
        let lines = tail
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let lastLine = lines.last?.lowercased() else { return false }
        return lastLine.contains("password") || lastLine.contains("passphrase") || lastLine.contains("🔑")
    }

    private static func isAncestor(pid ancestorPID: pid_t, of childPID: pid_t, byPID: [pid_t: kinfo_proc]) -> Bool {
        var current = childPID
        for _ in 0..<32 {
            if current == ancestorPID { return true }
            guard current > 1, let proc = byPID[current] else { return false }
            let next = proc.kp_eproc.e_ppid
            if next == current { return false }
            current = next
        }
        return false
    }

    private static func hasTmuxClient(under hostPID: pid_t, procs: [kinfo_proc], byPID: [pid_t: kinfo_proc]) -> Bool {
        for proc in procs where processName(proc).hasPrefix("tmux") {
            if isAncestor(pid: hostPID, of: proc.kp_proc.p_pid, byPID: byPID) {
                return true
            }
        }
        return false
    }

    private static func allProcesses() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size: size_t = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        // Over-allocate slightly in case processes spawn between the two sysctl calls.
        let capacity = (size / stride) + 32
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        var actualSize = capacity * stride
        guard sysctl(&mib, u_int(mib.count), &procs, &actualSize, nil, 0) == 0 else { return [] }
        let count = actualSize / stride
        return Array(procs.prefix(count))
    }

    private static func processName(_ proc: kinfo_proc) -> String {
        var comm = proc.kp_proc.p_comm
        return withUnsafePointer(to: &comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) {
                String(cString: $0)
            }
        }
    }
}

// MARK: - System / app authorization dialog detector

nonisolated enum SystemPasswordDialogDetector {
    private static let authAgentBundleIDs: Set<String> = [
        "com.apple.SecurityAgent",
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.coreservices.uiagent",
        "com.apple.UserNotificationCenter",
        "com.apple.AuthenticationServicesAgent",
    ]

    private static let authAgentProcessNames: Set<String> = [
        "SecurityAgent",
        "coreautha",
        "CoreServicesUIAgent",
        "UserNotificationCenter",
        "AuthenticationServicesAgent",
    ]

    private static let systemUtilityBundleIDs: Set<String> = [
        "com.apple.systempreferences",
        "com.apple.installer",
        "com.apple.keychainaccess",
        "com.apple.DiskUtility",
    ]

    private static let usePasswordButtonTitles: Set<String> = [
        "use password…",
        "use password...",
        "use password",
        "enter password…",
        "enter password...",
        "enter password",
    ]

    struct DialogInspection {
        let secureField: AXUIElement?
        let usePasswordButton: AXUIElement?
        let isSelfPrompt: Bool
        let summary: String
    }

    static func detect(frontmostPID: pid_t, frontmostBundleID: String) -> ActivePasswordPrompt? {
        let candidates = candidateProcesses(frontmostPID: frontmostPID, frontmostBundleID: frontmostBundleID)
        for candidate in candidates {
            guard let inspection = inspectApplication(pid: candidate.pid), !inspection.isSelfPrompt else {
                continue
            }
            if inspection.secureField != nil || inspection.usePasswordButton != nil {
                let requiresButton = inspection.secureField == nil && inspection.usePasswordButton != nil
                let windowPart = candidate.windowNumber.map(String.init) ?? "0"
                return ActivePasswordPrompt(
                    key: "sys:\(candidate.pid):\(windowPart)",
                    kind: .systemDialog(
                        pid: candidate.pid,
                        bundleID: candidate.bundleID,
                        windowNumber: candidate.windowNumber,
                        requiresUsePasswordButton: requiresButton
                    ),
                    displaySummary: inspection.summary
                )
            }
        }
        return nil
    }

    static func isDialogStillActive(pid: pid_t, bundleID: String, windowNumber: CGWindowID?) -> Bool {
        if let windowNumber {
            let windows = onScreenWindows()
            if !windows.contains(where: { $0.pid == pid && $0.windowNumber == windowNumber }) {
                return false
            }
        }
        guard let inspection = inspectApplication(pid: pid), !inspection.isSelfPrompt else {
            return false
        }
        return inspection.secureField != nil || inspection.usePasswordButton != nil
    }

    /// Focuses the dialog's secure field (clicking `Use Password…` first if needed for `coreautha`),
    /// returning `true` only once an `AXSecureTextField` owned by `pid` has keyboard focus.
    static func prepareAndFocusDialog(
        pid: pid_t,
        bundleID: String,
        requiresUsePasswordButton: Bool
    ) -> Bool {
        if requiresUsePasswordButton {
            if let inspection = inspectApplication(pid: pid),
               inspection.secureField == nil,
               let button = inspection.usePasswordButton {
                AXUIElementPerformAction(button, kAXPressAction as CFString)
                let deadline = Date().addingTimeInterval(0.75)
                while Date() < deadline {
                    if let updated = inspectApplication(pid: pid), updated.secureField != nil {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.03)
                }
            }
        }

        guard let inspection = inspectApplication(pid: pid),
              !inspection.isSelfPrompt,
              let secureField = inspection.secureField else {
            return false
        }

        if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
            app.activate(options: [])
            Thread.sleep(forTimeInterval: 0.04)
        }

        AXUIElementSetAttributeValue(secureField, kAXFocusedAttribute as CFString, kCFBooleanTrue)

        // Confirm keyboard focus actually landed on an AXSecureTextField owned by `pid`.
        let systemWide = AXUIElementCreateSystemWide()
        for _ in 0..<6 {
            if let focused = AXHelpers.elementAttribute(systemWide, kAXFocusedUIElementAttribute) {
                var focusedPID: pid_t = 0
                AXUIElementGetPid(focused, &focusedPID)
                let subrole = AXHelpers.stringAttribute(focused, kAXSubroleAttribute)
                if focusedPID == pid && subrole == (kAXSecureTextFieldSubrole as String) {
                    return true
                }
            }
            AXUIElementSetAttributeValue(secureField, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.025)
        }
        return false
    }

    private struct CandidateProcess {
        let pid: pid_t
        let bundleID: String
        let windowNumber: CGWindowID?
    }

    private struct WindowInfo {
        let pid: pid_t
        let ownerName: String
        let windowNumber: CGWindowID
    }

    private static func candidateProcesses(frontmostPID: pid_t, frontmostBundleID: String) -> [CandidateProcess] {
        var result: [CandidateProcess] = []
        var seenPIDs: Set<pid_t> = []

        // 1. Check the AX focused application first (SecurityAgent often holds AX focus
        // even when NSWorkspace reports the underlying app as frontmost).
        let systemWide = AXUIElementCreateSystemWide()
        if let focusedApp = AXHelpers.elementAttribute(systemWide, kAXFocusedApplicationAttribute) {
            var focusedPID: pid_t = 0
            AXUIElementGetPid(focusedApp, &focusedPID)
            if focusedPID > 0 {
                let running = NSRunningApplication(processIdentifier: focusedPID)
                let bundleID = running?.bundleIdentifier ?? ""
                let name = running?.localizedName ?? ""
                if isEligibleDialogApp(bundleID: bundleID, ownerName: name, isFocused: true) {
                    seenPIDs.insert(focusedPID)
                    result.append(CandidateProcess(pid: focusedPID, bundleID: bundleID, windowNumber: nil))
                }
            }
        }

        // 2. Scan visible on-screen windows for auth agent windows (front-to-back order).
        for win in onScreenWindows() {
            guard !seenPIDs.contains(win.pid) else { continue }
            let running = NSRunningApplication(processIdentifier: win.pid)
            let bundleID = running?.bundleIdentifier ?? ""
            let isFrontmost = (win.pid == frontmostPID)
            if isEligibleDialogApp(bundleID: bundleID, ownerName: win.ownerName, isFocused: isFrontmost) {
                seenPIDs.insert(win.pid)
                result.append(CandidateProcess(
                    pid: win.pid,
                    bundleID: bundleID.isEmpty ? win.ownerName : bundleID,
                    windowNumber: win.windowNumber
                ))
            }
        }

        // 3. Fallback: frontmost system utility app (e.g., System Settings sheet).
        if frontmostPID > 0, !seenPIDs.contains(frontmostPID),
           systemUtilityBundleIDs.contains(frontmostBundleID) {
            result.append(CandidateProcess(pid: frontmostPID, bundleID: frontmostBundleID, windowNumber: nil))
        }

        return result
    }

    private static func isEligibleDialogApp(bundleID: String, ownerName: String, isFocused: Bool) -> Bool {
        if authAgentBundleIDs.contains(bundleID) || authAgentProcessNames.contains(ownerName) {
            return true
        }
        if isFocused && systemUtilityBundleIDs.contains(bundleID) {
            return true
        }
        return false
    }

    private static func onScreenWindows() -> [WindowInfo] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        return rawList.compactMap { entry in
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let number = entry[kCGWindowNumber as String] as? CGWindowID else { return nil }
            let ownerName = entry[kCGWindowOwnerName as String] as? String ?? ""
            let bounds = entry[kCGWindowBounds as String] as? [String: Any]
            let width = bounds?["Width"] as? Double ?? 0
            let height = bounds?["Height"] as? Double ?? 0
            guard width >= 120, height >= 60 else { return nil }
            return WindowInfo(pid: pid, ownerName: ownerName, windowNumber: number)
        }
    }

    static func inspectApplication(pid: pid_t) -> DialogInspection? {
        let app = AXUIElementCreateApplication(pid)
        var roots: [AXUIElement] = []

        if let focusedWindow = AXHelpers.elementAttribute(app, kAXFocusedWindowAttribute) {
            roots.append(focusedWindow)
        }
        if let windows = AXHelpers.elementArrayAttribute(app, kAXWindowsAttribute) {
            for w in windows where !roots.contains(where: { CFEqual($0, w) }) {
                roots.append(w)
            }
        }
        if roots.isEmpty, let focused = AXHelpers.elementAttribute(app, kAXFocusedUIElementAttribute) {
            roots.append(focused)
        }
        guard !roots.isEmpty else { return nil }

        for root in roots {
            let inspection = inspectSubtree(root)
            if inspection.isSelfPrompt { return inspection }
            if inspection.secureField != nil || inspection.usePasswordButton != nil {
                return inspection
            }
        }
        return nil
    }

    private static func inspectSubtree(_ root: AXUIElement) -> DialogInspection {
        var secureFields: [AXUIElement] = []
        var usePasswordButton: AXUIElement?
        var staticTexts: [String] = []

        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        let maxNodes = 220

        while let (node, depth) = stack.popLast(), visited < maxNodes {
            visited += 1
            let role = AXHelpers.stringAttribute(node, kAXRoleAttribute) ?? ""
            let subrole = AXHelpers.stringAttribute(node, kAXSubroleAttribute) ?? ""

            if subrole == (kAXSecureTextFieldSubrole as String) {
                secureFields.append(node)
            } else if role == (kAXButtonRole as String), usePasswordButton == nil {
                if let title = AXHelpers.stringAttribute(node, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   usePasswordButtonTitles.contains(title) {
                    usePasswordButton = node
                }
            } else if role == (kAXStaticTextRole as String) {
                if let text = AXHelpers.stringAttribute(node, kAXValueAttribute), !text.isEmpty {
                    staticTexts.append(text)
                }
            }

            // Follow sheets (e.g., System Settings modal sheets) and regular children.
            if depth < 12 {
                if let sheets = AXHelpers.elementArrayAttribute(node, "AXSheets") {
                    for sheet in sheets.reversed() {
                        stack.append((sheet, depth + 1))
                    }
                }
                if let children = AXHelpers.elementArrayAttribute(node, kAXChildrenAttribute) {
                    for child in children.reversed() {
                        stack.append((child, depth + 1))
                    }
                }
            }
        }

        let joinedText = staticTexts.joined(separator: " ").lowercased()
        let isSelfPrompt = joinedText.contains("set up or use glance")
            || joinedText.contains("authenticate to use face lab")
            || joinedText.contains("re-enroll your face")
            || joinedText.contains("re-enroll this face")
            || joinedText.contains("enroll another face")
            || joinedText.contains("view your enrolled face")

        // Require exactly 1 secure field so "New Password + Verify" forms are skipped.
        let singleField = secureFields.count == 1 ? secureFields.first : nil
        let summary = staticTexts.first ?? "System password prompt"
        return DialogInspection(
            secureField: singleField,
            usePasswordButton: usePasswordButton,
            isSelfPrompt: isSelfPrompt,
            summary: summary
        )
    }
}

// MARK: - Accessibility attribute helpers

nonisolated private enum AXHelpers {
    static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    static func elementArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let array = value as? [AXUIElement] else {
            return nil
        }
        return array
    }

    static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    static func intAttribute(_ element: AXUIElement, _ attribute: String) -> Int? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value as? Int
    }

    /// Reads just the trailing `maxChars` of a text area when `AXNumberOfCharacters` +
    /// `AXStringForRange` is supported, falling back to `AXValue` otherwise.
    static func textTail(of element: AXUIElement, maxChars: Int) -> String? {
        if let total = intAttribute(element, kAXNumberOfCharactersAttribute), total > 0 {
            let start = max(0, total - maxChars)
            let length = total - start
            var range = CFRange(location: start, length: length)
            if let axRange = AXValueCreate(.cfRange, &range) {
                var value: CFTypeRef?
                let err = AXUIElementCopyParameterizedAttributeValue(
                    element,
                    kAXStringForRangeParameterizedAttribute as CFString,
                    axRange,
                    &value
                )
                if err == .success, let str = value as? String {
                    return str
                }
            }
        }
        if let full = stringAttribute(element, kAXValueAttribute) {
            return String(full.suffix(maxChars))
        }
        return nil
    }
}
