import Foundation
import Supabase

/// One Edge-Function answer: the provider `response` payload plus the
/// upstream that produced it, so callers can tag derived data (journals,
/// follow-up lookups) with the correct provider-id space.
struct ProxyResponse {
    let data: Data
    let provider: MatchDataProviderID
    /// The proxy could not refresh every competition for this answer (stale
    /// or missing league data) — show the list with a notice, not as full
    /// coverage.
    let partial: Bool

    init(data: Data, provider: MatchDataProviderID, partial: Bool = false) {
        self.data = data
        self.provider = provider
        self.partial = partial
    }
}

/// Football proxy transport boundary.
///
/// `fetch` performs one Edge-Function round trip for a validated operation
/// and returns the raw provider `response` payload as JSON `Data`, ready to
/// decode into DTOs. All provider/user errors surface as `MatchProviderError`
/// so callers (and previews/tests) never parse wire formats themselves.
protocol FootballProxyTransport: Sendable {
    func fetch(operation: String, params: [String: String]) async throws -> ProxyResponse
}

/// Success envelope produced by the `football` Edge Function.
struct ProxyEnvelope: Decodable {
    let operation: String
    let cached: Bool
    let freshness: String
    let data: JSONValue
    let paging: JSONValue?
    /// Absent on envelopes written before the Highlightly fallback existed.
    let provider: String?
    /// Absent (nil) on complete answers; true when a competition in the
    /// answer could not be refreshed (season-cache degradation).
    let partial: Bool?
}

/// Normalized error envelope: `{ "error": { "code": … } }`.
struct ProxyErrorEnvelope: Decodable {
    struct ProxyError: Decodable {
        let code: String
        let message: String?
        let retryable: Bool?
        let retryAfterSeconds: Int?
    }
    let error: ProxyError
}

enum ProxyErrorMapper {
    /// Maps the Edge Function's documented error codes onto the app-level
    /// provider error surface. UI branches only need "back off" vs.
    /// "unavailable", so details stay in the log.
    static func map(code: String, message: String?) -> MatchProviderError {
        switch code {
        case "rate_limited":
            return .rateLimited
        case "quota_exhausted":
            // The upstream's daily quota is spent with nothing cached to
            // serve: its own state, not the generic failure and not a
            // date-window problem (the date IS answerable tomorrow).
            return .quotaExhausted
        case "provider_error":
            // The free plan answers out-of-window date queries with
            // "try from <d1> to <d2>" — a deterministic plan restriction,
            // surfaced as its own case so the UI explains it precisely.
            if let message, message.contains("try from ") {
                return .dateOutsideProviderWindow(detail: message)
            }
            return .unavailable
        default:
            // unauthorized / provider_* / internal all mean "no data right
            // now"; the offline mock keeps the UI useful.
            return .unavailable
        }
    }
}

/// Production transport: Supabase Edge Functions with the caller's session
/// JWT (anonymous sessions included). The API-Football key never appears on
/// this side of the wire.
struct SupabaseFootballProxyTransport: FootballProxyTransport {
    let client: SupabaseClient
    var functionName: String = "football"

    private struct RequestBody: Encodable {
        let operation: String
        let params: [String: String]
    }

    func fetch(operation: String, params: [String: String]) async throws -> ProxyResponse {
        do {
            let envelope: ProxyEnvelope = try await client.functions.invoke(
                functionName,
                options: FunctionInvokeOptions(
                    method: .post,
                    body: RequestBody(operation: operation, params: params)
                )
            )
            return ProxyResponse(
                data: try envelope.data.encodedData(),
                provider: MatchDataProviderID(rawValue: envelope.provider ?? "") ?? .apiFootball,
                partial: envelope.partial == true
            )
        } catch {
            throw Self.classify(error)
        }
    }

    /// Turns any transport failure into `MatchProviderError`, reading the
    /// function's normalized error body when the request reached us.
    static func classify(_ error: Error) -> MatchProviderError {
        if let providerError = error as? MatchProviderError { return providerError }
        if let functionsError = error as? FunctionsError,
           case let FunctionsError.httpError(_, data) = functionsError,
           let envelope = try? JSONDecoder().decode(ProxyErrorEnvelope.self, from: data) {
            return ProxyErrorMapper.map(code: envelope.error.code, message: envelope.error.message)
        }
        return .unavailable
    }
}
