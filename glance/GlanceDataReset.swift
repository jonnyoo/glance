//
//  GlanceDataReset.swift
//  glance
//
//  "Clear all data" on the About page: wipes every face, the password and its session key, and every preference, then
//  relaunches so Glance comes back exactly as a fresh install would — straight into onboarding.
//

import AppKit

enum GlanceDataReset {
    /// Relaunching rather than resetting in place: settings, the coordinator, Places, the status item and the updater all
    /// read their state once at launch, so a new process is the only way to be sure nothing keeps an old value around.
    static func clearAllDataAndRelaunch() {
        // Faces first — same order as removing the password, which drops the session key the store is encrypted under.
        FaceEnrollmentStore.shared.deleteAll()
        // Ignored on failure: the domain wipe below still sends the relaunch into onboarding, which saves a new password
        // over whatever is left.
        try? SecureCredentialManager.deletePassword()

        // The whole defaults domain, not just `GlanceSettings`' keys — onboarding progress and Sparkle's own preferences
        // (e.g. "Automatically check for updates") go too.
        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }

        relaunch()
    }

    /// Hands the relaunch to a shell that waits for this process to fully exit first, so two copies never run at once
    /// (two status items, two lock-screen monitors).
    private static func relaunch() {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        waiter.arguments = [
            "-c",
            #"while /bin/kill -0 "$0" 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open "$1""#,
            String(ProcessInfo.processInfo.processIdentifier),
            Bundle.main.bundlePath,
        ]
        try? waiter.run()
        NSApp.terminate(nil)
    }
}
