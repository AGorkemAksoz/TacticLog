import SwiftUI

/// "Save Your Account" — converts the guest (anonymous Supabase) account
/// into an email + password account in place. The user id never changes,
/// so every journal entry stays owned by the same account; nothing is
/// exported or migrated.
struct AccountUpgradeView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    @State private var email = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var outcome: SessionStore.LinkOutcome?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case email, password, confirm }

    private var session: SessionStore { environment.sessionStore }

    private var isValid: Bool {
        email.contains("@") && email.count >= 6 && password.count >= 8 && password == confirmPassword
    }

    var body: some View {
        Form {
            Section {
                warningCard
            }
            .listRowBackground(Color.clear)

            Section("Your details") {
                TextField("Email", text: $email)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focusedField, equals: .email)
                SecureField("Password (min 8 characters)", text: $password)
                    .textContentType(.newPassword)
                    .focused($focusedField, equals: .password)
                SecureField("Confirm password", text: $confirmPassword)
                    .textContentType(.newPassword)
                    .focused($focusedField, equals: .confirm)
            }

            if let outcome {
                Section {
                    outcomeView(outcome)
                }
                .listRowBackground(Color.clear)
            } else if let message = session.lastErrorMessage {
                Section {
                    Text(message)
                        .font(TLFont.caption)
                        .foregroundStyle(TLColor.tertiary)
                }
                .listRowBackground(Color.clear)
            }

            Section {
                TLPrimaryButton(
                    title: session.pendingUpgradeEmail == nil ? "Save My Account" : "Retry",
                    systemImage: "arrow.up.circle"
                ) {
                    Task {
                        outcome = await session.upgrade(email: email, password: password)
                    }
                }
                .disabled(!isValid || session.isBusy)

                if session.isBusy {
                    HStack(spacing: TLSpacing.xs) {
                        ProgressView()
                        Text("Working…")
                            .font(TLFont.caption)
                            .foregroundStyle(TLColor.textSecondary)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(TLColor.background)
        .navigationTitle("Save Your Account")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: outcome) { _, new in
            if new == .connected {
                // Leave a beat so the success state is visible.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    dismiss()
                }
            }
        }
    }

    private var warningCard: some View {
        TLHighlightCard {
            VStack(alignment: .leading, spacing: TLSpacing.xs) {
                Label("Your analyses are safe on this device", systemImage: "ipad.and.phone")
                    .font(TLFont.bodyMedium)
                    .foregroundStyle(TLColor.textPrimary)
                Text("Guest analyses sync to the cloud but can only be recovered on this device. Save an email and password to keep your journal across devices and app reinstalls. Your existing analyses stay attached to your account automatically.")
                    .font(TLFont.caption)
                    .foregroundStyle(TLColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func outcomeView(_ outcome: SessionStore.LinkOutcome) -> some View {
        switch outcome {
        case .connected:
            Label("Account saved. Your journal is now tied to \(email).", systemImage: "checkmark.circle.fill")
                .font(TLFont.bodyMedium)
                .foregroundStyle(TLColor.primary)
        case .confirmationRequired(let email):
            VStack(alignment: .leading, spacing: TLSpacing.xs) {
                Label("Confirm your email", systemImage: "envelope")
                    .font(TLFont.bodyMedium)
                    .foregroundStyle(TLColor.tertiary)
                Text("We sent a confirmation link to \(email). Open it to finish; your analyses stay attached to this account. You can close this screen and return after confirming.")
                    .font(TLFont.caption)
                    .foregroundStyle(TLColor.textSecondary)
                TLSecondaryButton(title: "Resend Email") {
                    Task { await session.resendConfirmation() }
                }
            }
        case .emailTaken:
            VStack(alignment: .leading, spacing: TLSpacing.xs) {
                Label("Email already in use", systemImage: "exclamationmark.triangle.fill")
                    .font(TLFont.bodyMedium)
                    .foregroundStyle(TLColor.tertiary)
                Text("That email belongs to another account, so nothing was changed and your guest analyses are untouched. Use a different email; merging two accounts is not available yet.")
                    .font(TLFont.caption)
                    .foregroundStyle(TLColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
