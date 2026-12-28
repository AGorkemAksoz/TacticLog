import Testing
import Foundation
@testable import TacticLog

struct SupabaseConfigTests {
    @Test("Missing or empty bundle values produce no config")
    func emptyBundleValues() {
        // The test host builds with an empty Config/Local.xcconfig, so the
        // Info.plist placeholders resolve to empty strings.
        #expect(SupabaseConfig.fromBundle == nil)
    }

    @Test("Config equality compares both fields")
    func equality() {
        let url = URL(string: "https://example.supabase.co")!
        let a = SupabaseConfig(url: url, publishableKey: "sb_publishable_a")
        let b = SupabaseConfig(url: url, publishableKey: "sb_publishable_b")
        #expect(a != b)
        #expect(a == SupabaseConfig(url: url, publishableKey: "sb_publishable_a"))
    }
}

struct AuthErrorClassifierTests {
    @Test("Recognises the email-already-taken responses")
    func takenVariants() {
        #expect(AuthErrorClassifier.isEmailAlreadyRegistered("Email already registered to another user"))
        #expect(AuthErrorClassifier.isEmailAlreadyRegistered("Email has already been taken"))
        #expect(AuthErrorClassifier.isEmailAlreadyRegistered("Email is already associated with another account"))
    }

    @Test("Other auth errors are not misclassified")
    func otherErrors() {
        #expect(!AuthErrorClassifier.isEmailAlreadyRegistered("Password should be at least 6 characters"))
        #expect(!AuthErrorClassifier.isEmailAlreadyRegistered("Network request failed"))
        #expect(!AuthErrorClassifier.isEmailAlreadyRegistered(""))
    }
}

@MainActor
struct SessionStoreOfflineTests {
    @Test("Without credentials the store stays in missingConfig and never blocks")
    func missingConfigDegrades() async {
        let store = SessionStore(config: nil)
        #expect(store.phase == .missingConfig)
        #expect(!store.hasCloudAccess)

        await store.restore()
        #expect(store.phase == .missingConfig)

        await store.ensureAnonymousSession()
        #expect(store.phase == .missingConfig)

        let outcome = await store.upgrade(email: "a@b.co", password: "password123")
        #expect(outcome == .confirmationRequired("a@b.co"))
        #expect(store.userID == nil)
    }
}
