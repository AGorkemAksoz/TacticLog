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
        parse(
            url: Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
            key: Bundle.main.object(forInfoDictionaryKey: "SUPABASE_PUBLISHABLE_KEY") as? String
        )
    }

    /// Pure parser (the test host's bundle carries the same Info.plist keys,
    /// so `fromBundle` itself cannot be asserted against both states).
    /// Unquoted xcconfig values may still carry surrounding quotes or stray
    /// whitespace; both are tolerated.
    static func parse(url: String?, key: String?) -> SupabaseConfig? {
        func cleaned(_ raw: String?) -> String? {
            raw?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let url = cleaned(url), !url.isEmpty,
              let key = cleaned(key), !key.isEmpty,
              url.hasPrefix("https://"),
              let baseURL = URL(string: url)
        else {
            return nil
        }
        return SupabaseConfig(url: baseURL, publishableKey: key)
    }
}
