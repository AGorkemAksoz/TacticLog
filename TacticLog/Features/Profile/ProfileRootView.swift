import SwiftUI

/// Profile tab (design 10), guest-mode variant: a sign-in prompt replaces
/// the account card until authentication lands with the Supabase milestone.
struct ProfileRootView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var notificationsEnabled = true
    @State private var favoriteCompetitions = ["Premier League", "Champions League"]
    @State private var favoriteTeams = ["Arsenal", "Galatasaray"]

    private var sessionPhase: SessionStore.Phase { environment.sessionStore.phase }

    private var accountRowValue: String {
        switch sessionPhase {
        case .email: "Saved"
        case .anonymous: "Guest"
        case .missingConfig: "Offline"
        case .signedOut, .unavailable: "Not connected"
        }
    }

    private var accountSubtitle: String {
        switch sessionPhase {
        case .email: "Signed in · journal synced"
        case .anonymous: "Signed in as guest · journal syncing to cloud"
        case .missingConfig: "Analyses are stored on this device"
        case .signedOut: "Connecting…"
        case .unavailable: "Offline · analyses stored on this device"
        }
    }

    var body: some View {
        NavigationStack {            ScrollView {
                VStack(alignment: .leading, spacing: TLSpacing.md) {
                    accountCard
                    footballPreferences
                    appPreferences
                    accountSection
                }
                .padding(.horizontal, TLSpacing.md)
                .padding(.bottom, TLSpacing.lg)
            }
            .background(TLColor.background)
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.large)
        }
    }

    private var accountCard: some View {
        TLCard {
            HStack(spacing: TLSpacing.sm) {
                ZStack {
                    Circle()
                        .fill(TLColor.secondarySurface)
                    Image(systemName: "person.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(TLColor.textSecondary)
                }
                .frame(width: 48, height: 48)
                .overlay(Circle().strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth))

                VStack(alignment: .leading, spacing: 2) {
                    Text(sessionPhase == .email ? "Account" : "Guest")
                        .font(TLFont.headline)
                        .foregroundStyle(TLColor.textPrimary)
                    Text(accountSubtitle)
                        .font(TLFont.caption)
                        .foregroundStyle(TLColor.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(TLColor.textSecondary)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Circle()
                .fill(TLColor.tertiary)
                .frame(width: 10, height: 10)
                .padding(TLSpacing.sm)
        }
    }

    private var footballPreferences: some View {
        VStack(alignment: .leading, spacing: TLSpacing.sm) {
            TLGroupLabel(text: "Football Preferences")
            Text("Favorite Competitions")
                .font(TLFont.captionMedium)
                .foregroundStyle(TLColor.textSecondary)
            chipRow(favoriteCompetitions)
            Text("Favorite Teams")
                .font(TLFont.captionMedium)
                .foregroundStyle(TLColor.textSecondary)
            chipRow(favoriteTeams)
        }
    }

    private func chipRow(_ names: [String]) -> some View {
        HStack(spacing: TLSpacing.xs) {
            ForEach(names, id: \.self) { name in
                TLTagChip(
                    title: name,
                    color: TLColor.primary,
                    background: TLColor.primarySubtle
                )
                .padding(.vertical, 5)
                .padding(.horizontal, TLSpacing.sm)
                .overlay(Capsule().strokeBorder(TLColor.primary, lineWidth: TLShape.borderWidth))
            }
            TLFilterChip(title: "+ Add", isSelected: false) {}
        }
    }

    private var appPreferences: some View {
        VStack(alignment: .leading, spacing: TLSpacing.sm) {
            TLGroupLabel(text: "App Preferences")
            TLCard(padding: 0) {
                preferenceRow(title: "Language", value: "English", isLast: false)
                preferenceRow(title: "Appearance", value: "Always Dark", isLast: false)
                HStack {
                    Text("Notifications")
                        .font(TLFont.bodyMedium)
                        .foregroundStyle(TLColor.textPrimary)
                    Spacer()
                    Toggle("", isOn: $notificationsEnabled)
                        .labelsHidden()
                        .tint(TLColor.primary)
                }
                .padding(.horizontal, TLSpacing.md)
                .padding(.vertical, TLSpacing.sm)
            }
        }
    }

    private func preferenceRow(title: String, value: String, isLast: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(TLFont.bodyMedium)
                    .foregroundStyle(TLColor.textPrimary)
                Spacer()
                Text(value)
                    .font(TLFont.captionMedium)
                    .foregroundStyle(TLColor.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TLColor.textSecondary)
            }
            .padding(.horizontal, TLSpacing.md)
            .padding(.vertical, TLSpacing.sm)
            if !isLast {
                Divider().overlay(TLColor.divider).padding(.leading, TLSpacing.md)
            }
        }
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: TLSpacing.sm) {
            TLGroupLabel(text: "Account")
            TLCard(padding: 0) {
                NavigationLink {
                    AccountUpgradeView()
                } label: {
                    HStack {
                        Text("Save Your Account")
                            .font(TLFont.bodyMedium)
                            .foregroundStyle(TLColor.textPrimary)
                        Spacer()
                        Text(accountRowValue)
                            .font(TLFont.captionMedium)
                            .foregroundStyle(sessionPhase == .email ? TLColor.primary : TLColor.textSecondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(TLColor.textSecondary)
                    }
                    .padding(.horizontal, TLSpacing.md)
                    .padding(.vertical, TLSpacing.sm)
                }
                .disabled(sessionPhase == .email)
                Divider().overlay(TLColor.divider).padding(.leading, TLSpacing.md)
                HStack {
                    Text("Data Management")
                        .font(TLFont.bodyMedium)
                        .foregroundStyle(TLColor.textPrimary)
                    Spacer()
                    Text("Export Journal Data")
                        .font(TLFont.captionMedium)
                        .foregroundStyle(TLColor.textSecondary)
                }
                .padding(.horizontal, TLSpacing.md)
                .padding(.vertical, TLSpacing.sm)
            }
        }
    }
}
