import Testing
import Foundation
@testable import TacticLog

struct SupabaseConfigTests {
    @Test("Missing, empty or truncated bundle values produce no config")
    func emptyBundleValues() {
        // A `//`-commented xcconfig truncates the URL at `https:`; anything
        // non-https must count as "no credentials" so the app falls back to
        // the mock provider instead of failing every request.
        #expect(SupabaseConfig.parse(url: nil, key: nil) == nil)
        #expect(SupabaseConfig.parse(url: "", key: "") == nil)
        #expect(SupabaseConfig.parse(url: "  ", key: "sb_publishable_x") == nil)
        #expect(SupabaseConfig.parse(url: "\"https:", key: "sb_publishable_x") == nil)
        #expect(SupabaseConfig.parse(url: "https://x.supabase.co", key: nil) == nil)
        #expect(SupabaseConfig.parse(url: "http://x.supabase.co", key: "sb_publishable_x") == nil)
    }

    @Test("Valid values parse, tolerating quotes and whitespace")
    func validValuesParse() {
        let config = SupabaseConfig.parse(
            url: " \"https://xyz.supabase.co\" \n",
            key: "sb_publishable_abc"
        )
        #expect(config?.url == URL(string: "https://xyz.supabase.co"))
        #expect(config?.publishableKey == "sb_publishable_abc")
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
