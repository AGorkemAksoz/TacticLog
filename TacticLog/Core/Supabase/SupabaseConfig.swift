import Foundation

/// Reads Supabase client configuration injected from `Config/Local.xcconfig`
/// through Info.plist. Only the publishable (client-safe) key is ever
/// compiled into the app; the API-Football key lives server-side.
struct SupabaseConfig: Equatable {
    let url: URL
    let publishableKey: String

    /// `nil` when the app was built without credentials; the app then runs
    /// fully offline against mock data and local-only storage.
    static var fromBundle: SupabaseConfig? {
        let url = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_PUBLISHABLE_KEY") as? String
        guard let url, !url.isEmpty, let key, !key.isEmpty, let baseURL = URL(string: url) else {
            return nil
        }
        return SupabaseConfig(url: baseURL, publishableKey: key)
    }
}
