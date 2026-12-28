import Foundation
import Supabase
import Auth

/// Owns the Supabase client and auth session for the whole app.
///
/// Model (per approved M2 design):
/// - The app signs in **anonymously** on first launch, so every journal row
///   is owned by a real `auth.uid()` from the first write — cloud-first
///   persistence with a guest UX.
/// - "Save Your Account" converts the anonymous user in place via
///   `auth.update(user: UserAttributes(email:))` +
///   `auth.update(user: UserAttributes(password:))`. The user id never
///   changes, so no data is migrated or abandoned, and `signUp()` is never
///   called (it would create a second account). OAuth identity linking is
///   reserved for `linkIdentity` later.
/// - Anonymous accounts are only recoverable on this device until an
///   identity is linked; the upgrade UI must state this.
@MainActor
@Observable
final class SessionStore {
    /// Coarse auth state used by the environment to wire repositories and by
    /// the UI to decide whether "Save Your Account" applies.
    enum Phase: Equatable {
        case missingConfig       // built without Supabase credentials
        case signedOut           // configured, session not yet established
        case anonymous           // signed in as anonymous user
        case email               // signed in with a confirmed email identity
        case unavailable(String) // transient failure; operations retry later
    }

    enum LinkOutcome: Equatable {        case connected                     // email + password attached, identity upgraded
        case confirmationRequired(String)  // email moved; user must confirm it
        case emailTaken                    // email belongs to another account; data intact
    }

    enum UpgradeStep {
        case setEmail(String)
        case setPassword(String)
    }

    private(set) var phase: Phase = .missingConfig
    private(set) var userID: UUID?

    /// Posted whenever the auth phase or user identity changes (restore,
    /// anonymous sign-in, recovery, email upgrade). The sync coordinator
    /// listens to start or re-arm synchronization after auth becomes ready.
    static let didChangeNotification = Notification.Name("TacticLog.session.didChange")

    private(set) var isBusy = false
    /// Email moved onto the anonymous account while confirmation is pending.
    private(set) var pendingUpgradeEmail: String?
    var lastErrorMessage: String?

    let config: SupabaseConfig?
    /// Single client for auth, PostgREST and Edge Functions so all services
    /// share one session. `nil` when built without credentials.
    let supabase: SupabaseClient?

    /// - Parameter authStorageKey: Isolates persisted auth state between
    ///   clients that share one project URL. supabase-swift keys its session
    ///   storage by URL, so two concurrently signed-in identities in one
    ///   process (live test suites) would overwrite each other's session
    ///   without this. The app has a single store and passes `nil`.
    init(config: SupabaseConfig?, authStorageKey: String? = nil) {
        self.config = config
        if let config {
            self.supabase = SupabaseClient(
                supabaseURL: config.url,
                supabaseKey: config.publishableKey,
                options: SupabaseClientOptions(
                    db: .init(),
                    auth: .init(storageKey: authStorageKey),
                    global: .init(),
                    functions: .init(),
                    realtime: .init(),
                    storage: .init()
                )
            )
        } else {
            self.supabase = nil
            self.phase = .missingConfig
        }
    }

    private var auth: AuthClient? { supabase?.auth }

    var hasCloudAccess: Bool { config != nil }
    var isAnonymous: Bool { phase == .anonymous || pendingUpgradeEmail != nil }

    // MARK: - Session lifecycle

    /// Restores a stored session (Keychain), otherwise creates an anonymous
    /// one. Safe to call repeatedly; failures degrade to `.unavailable`
    /// without blocking the UI.
    func restore() async {
        guard let auth else {
            phase = .missingConfig
            return
        }
        do {
            apply(try await auth.session)
        } catch {
            await ensureAnonymousSession()
        }
    }

    /// Creates an anonymous session unless already signed in.
    func ensureAnonymousSession() async {
        guard let auth, phase != .anonymous, phase != .email else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            apply(try await auth.signInAnonymously())
        } catch {
            phase = .unavailable(Self.describe(error))
            postDidChange()
        }
    }

    // MARK: - Account upgrade ("Save Your Account")

    /// Upgrades the anonymous account in place: moves the email onto the
    /// same user id, then attaches a password. Never calls `signUp()`, so a
    /// second account is never created and journal ownership is preserved.
    func upgrade(email: String, password: String) async -> LinkOutcome {
        guard let auth else { return .confirmationRequired(email) }
        isBusy = true
        defer { isBusy = false }
        lastErrorMessage = nil

        switch await applyUpgrade(.setEmail(email), with: auth) {
        case .ok:
            pendingUpgradeEmail = email
        case .taken:
            pendingUpgradeEmail = nil
            return .emailTaken
        case .failure(let message):
            // The email may still have been accepted; surface the reason and
            // let the user confirm/retry without losing their anonymous data.
            pendingUpgradeEmail = email
            lastErrorMessage = message
            return .confirmationRequired(email)
        }

        switch await applyUpgrade(.setPassword(password), with: auth) {
        case .ok:
            break
        case .failure(let message):
            // Email is already attached to this user; data is safe. Most
            // commonly the confirmation mail must be accepted first.
            lastErrorMessage = message
            return .confirmationRequired(email)
        case .taken:
            return .emailTaken
        }

        await refresh(auth)
        if phase == .email {
            pendingUpgradeEmail = nil
            return .connected
        }
        return .confirmationRequired(email)
    }

    /// Resends the confirmation mail for a pending email change.
    func resendConfirmation() async {
        guard let auth, let email = pendingUpgradeEmail else { return }
        do {
            try await auth.resend(email: email, type: .emailChange)
        } catch {
            lastErrorMessage = Self.describe(error)
        }
    }

    func refresh() async {
        guard let auth else { return }
        await refresh(auth)
    }

    // MARK: - Private

    private enum UpdateResult {
        case ok
        case taken
        case failure(String)
    }

    private func applyUpgrade(_ step: UpgradeStep, with auth: AuthClient) async -> UpdateResult {
        let attributes: UserAttributes
        switch step {
        case .setEmail(let email):
            attributes = UserAttributes(email: email)
        case .setPassword(let password):
            attributes = UserAttributes(password: password)
        }
        do {
            _ = try await auth.update(user: attributes)
            return .ok
        } catch {
            let message = Self.describe(error)
            if AuthErrorClassifier.isEmailAlreadyRegistered(message) {
                return .taken
            }
            return .failure(message)
        }
    }

    private func refresh(_ auth: AuthClient) async {
        if let session = try? await auth.session {
            apply(session)
        }
    }

    private func apply(_ session: Session) {
        userID = session.user.id
        if session.user.isAnonymous {
            phase = .anonymous
        } else {
            phase = .email
            pendingUpgradeEmail = nil
        }
        postDidChange()
    }

    private func postDidChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case let authError as AuthError: return authError.message
        default: return error.localizedDescription
        }
    }
}

/// Classifies auth error messages for the upgrade flow. Kept as a pure
/// function so the tricky branch (email belongs to another account) is
/// unit-testable without a live auth server.
enum AuthErrorClassifier {
    static func isEmailAlreadyRegistered(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("already registered")
            || lowered.contains("already been registered")
            || lowered.contains("already been taken")
            || lowered.contains("already associated")
            || lowered.contains("already taken")
    }
}
