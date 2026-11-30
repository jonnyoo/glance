//
//  PasswordSettingsPage.swift
//  glance
//
//  Manages the encrypted Mac password (add, change, remove) without any session-lock gate.
//

import SwiftUI

struct PasswordSettingsPage: View {
    @Bindable var pocController: POCController

    @State private var statusMessage: String?

    var body: some View {
        ZStack(alignment: .top) {
            noPasswordState
                .opacity(pocController.hasStoredPassword ? 0 : 1)
                .allowsHitTesting(!pocController.hasStoredPassword)
                .accessibilityHidden(pocController.hasStoredPassword)

            storedPasswordState
                .opacity(pocController.hasStoredPassword ? 1 : 0)
                .allowsHitTesting(pocController.hasStoredPassword)
                .accessibilityHidden(!pocController.hasStoredPassword)
        }
        .animation(SettingsMetrics.stateTransitionAnimation, value: pocController.hasStoredPassword)
        .onAppear { pocController.refreshCredentialStatus() }
        // The onboarding password step runs in the notch, outside this
        // view's hierarchy, so nothing else prompts a re-check once it closes.
        .onChange(of: NotchOverlayController.shared.phase) { _, newPhase in
            guard newPhase == .closed else { return }
            pocController.refreshCredentialStatus()
            FaceEnrollmentStore.shared.reload()
        }
    }

    // MARK: - No password stored

    private var noPasswordState: some View {
        VStack(spacing: 12) {
            SettingsEmptyStateView(
                icon: "lock.fill",
                message: "Set up a password",
                buttonTitle: "Set password",
                caption: statusMessage,
                action: { OnboardingController.startPasswordOnly() }
            )
            if SecureCredentialManager.hasOrphanedEncryptedFaceStore {
                VStack(spacing: 6) {
                    SettingsCaption(text: "Encrypted face data from a different build signature is present and cannot be unlocked by this build.")
                        .multilineTextAlignment(.center)
                    HoldToConfirmButton(title: "Reset old face data") {
                        FaceEnrollmentStore.shared.deleteAll()
                        statusMessage = "Cleared old encrypted face data. You can now set a password and re-enroll."
                    }
                }
            }
        }
    }

    // MARK: - Stored

    private var storedPasswordState: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            SettingsGroup {
                SettingsRowContent(title: "Password encrypted") {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                }

                SettingsGroupDivider()

                SettingsRowContent(title: "Change password") {
                    SettingsPrimaryButton(title: "Change", compact: true) {
                        OnboardingController.startPasswordOnly()
                    }
                }

                SettingsGroupDivider()

                SettingsRowContent(title: "Remove password") {
                    HoldToConfirmButton(title: "Remove", action: removePassword)
                }
            }

            if let statusMessage {
                SettingsCaption(text: statusMessage)
            }
        }
    }

    // MARK: - Actions

    private func removePassword() {
        do {
            FaceEnrollmentStore.shared.deleteAll()
            try SecureCredentialManager.deletePassword()
            pocController.refreshCredentialStatus()
            statusMessage = "Password and face enrollment removed."
        } catch {
            statusMessage = "Couldn't remove: \(error.localizedDescription)"
        }
    }
}
