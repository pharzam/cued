import Foundation

struct ExplainResult: Decodable, Equatable {
    let providerUsed: String
    let definition: String
    let followUpTerms: [String]

    enum CodingKeys: String, CodingKey {
        case providerUsed = "provider_used"
        case definition
        case followUpTerms = "follow_up_terms"
    }
}

struct TranslateResult: Decodable, Equatable {
    let translation: String
}

/// Answer to `"detail": true`: a longer definition, no translations.
struct DetailResult: Decodable, Equatable {
    let definition: String
    let followUpTerms: [String]

    enum CodingKeys: String, CodingKey {
        case definition
        case followUpTerms = "follow_up_terms"
    }
}

private struct Ignored: Decodable {
    init(from decoder: Decoder) throws {}
}

struct CuedConfig: Decodable {
    let activeProvider: String
    private let providerMap: [String: Ignored]
    var providerNames: [String] { Array(providerMap.keys) }

    enum CodingKeys: String, CodingKey {
        case activeProvider = "active_provider"
        case providerMap = "providers"
    }
}

struct CuedError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Talks to `cued`. All calls throw `CuedError` with a text fit for the tooltip.
final class CuedClient {
    let base: URL
    private let session: URLSession

    init(base: URL = URL(string: "http://127.0.0.1:47321")!) {
        self.base = base
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 70       // `devin_cli` can need ~45 s
        cfg.connectionProxyDictionary = [:]      // never send localhost through a system proxy
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    func config() async throws -> CuedConfig {
        try await send("GET", "config", body: Optional<[String: String]>.none)
    }

    /// `persist: true` also writes the choice to `~/.config/cue/config.json`.
    func setProvider(_ name: String, persist: Bool = false) async throws {
        let _: Ignored2 = try await send("POST", "config/provider", body: ["provider": AnyEncodable(name), "persist": AnyEncodable(persist)])
    }

    func explain(term: String, window: String, sourceApp: String, provider: String?) async throws -> ExplainResult {
        var body: [String: AnyEncodable] = [
            "target_term": .init(term), "local_window": .init(window), "source_app": .init(sourceApp),
        ]
        if let provider { body["provider_override"] = .init(provider) }
        return try await send("POST", "explain", body: body)
    }

    /// Translate the description text. `lang` is "fa" or "tr".
    func translate(text: String, lang: String, term: String, provider: String?) async throws -> String {
        var body: [String: AnyEncodable] = ["text": .init(text), "lang": .init(lang), "target_term": .init(term)]
        if let provider { body["provider_override"] = .init(provider) }
        let r: TranslateResult = try await send("POST", "translate", body: body)
        return r.translation
    }

    func detail(term: String, window: String, sourceApp: String, provider: String?) async throws -> DetailResult {
        var body: [String: AnyEncodable] = [
            "target_term": .init(term), "local_window": .init(window), "source_app": .init(sourceApp),
            "detail": .init(true),
        ]
        if let provider { body["provider_override"] = .init(provider) }
        return try await send("POST", "explain", body: body)
    }

    private struct Ignored2: Decodable {}
    private struct ErrorBody: Decodable { let error: String }

    private func send<T: Decodable, B: Encodable>(_ method: String, _ path: String, body: B?) async throws -> T {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch let e as URLError {
            switch e.code {
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost:
                throw CuedError(message: "cued is not running. Start it with: cued")
            case .timedOut:
                throw CuedError(message: "cued did not answer in time.")
            case .cancelled:
                throw CancellationError()
            default:
                throw CuedError(message: e.localizedDescription)
            }
        }
        guard let http = resp as? HTTPURLResponse else { throw CuedError(message: "Bad response from cued.") }
        guard (200..<300).contains(http.statusCode) else {
            let msg = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error ?? "cued returned HTTP \(http.statusCode)"
            throw CuedError(message: msg)
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw CuedError(message: "Unexpected reply from cued.") }
    }
}

/// Small type eraser so a request body can mix strings and bools.
struct AnyEncodable: Encodable, ExpressibleByBooleanLiteral, ExpressibleByStringLiteral {
    private let encodeFn: (Encoder) throws -> Void
    init<T: Encodable>(_ v: T) { encodeFn = v.encode }
    init(booleanLiteral value: Bool) { self.init(value) }
    init(stringLiteral value: String) { self.init(value) }
    func encode(to encoder: Encoder) throws { try encodeFn(encoder) }
}
