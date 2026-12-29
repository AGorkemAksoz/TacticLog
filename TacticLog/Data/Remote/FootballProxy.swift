import Foundation
import Supabase

/// Football proxy transport boundary.
///
/// `fetch` performs one Edge-Function round trip for a validated operation
/// and returns the raw provider `response` payload as JSON `Data`, ready to
/// decode into DTOs. All provider/user errors surface as `MatchProviderError`
/// so callers (and previews/tests) never parse wire formats themselves.
protocol FootballProxyTransport: Sendable {
    func fetch(operation: String, params: [String: String]) async throws -> Data
}

/// Success envelope produced by the `football` Edge Function.
struct ProxyEnvelope: Decodable {
    let operation: String
    let cached: Bool
    let freshness: String
    let data: JSONValue
    let paging: JSONValue?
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
        case "provider_error":
            // The free plan answers out-of-window date queries with
            // "try from <d1> to <d2>" — a deterministic plan restriction,
            // surfaced as its own case so the UI explains it precisely.
            if let message, message.contains("try from ") {
                return .dateOutsideProviderWindow(detail: message)
            }
            return .unavailable
        default:
            // unauthorized / quota_exhausted / provider_* / internal all mean
            // "no data right now"; the offline mock keeps the UI useful.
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

    func fetch(operation: String, params: [String: String]) async throws -> Data {
        do {
            let envelope: ProxyEnvelope = try await client.functions.invoke(
                functionName,
                options: FunctionInvokeOptions(
                    method: .post,
                    body: RequestBody(operation: operation, params: params)
                )
            )
            return try envelope.data.encodedData()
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
