import Foundation

/// Outcome of an HTTP request: parsed JSON body plus the response headers
/// (lower-cased keys) and status code.
struct HTTPResult {
    let json: JSON
    /// Raw body — used for non-JSON responses such as SSE streams.
    let data: Data
    let headers: [String: String]
    let status: Int

    func header(_ name: String) -> String? { headers[name.lowercased()] }
    var text: String { String(data: data, encoding: .utf8) ?? "" }
}

/// Minimal async HTTP helper. Returns parsed JSON (as `Any`) so providers can
/// navigate response shapes defensively without brittle Codable models.
enum HTTPClient {
    /// In-memory only: requests never read the cache anyway, and the shared
    /// session's on-disk stores (URL cache, cookies, alt-svc SQLite) stalled the
    /// first request of a launch for seconds while CFNetwork opened them.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// General request returning the body, headers, and status.
    /// - Parameter failOnError: When true (default), throws `ProviderError.http`
    ///   on non-2xx responses. Pass `false` to inspect headers / body of a
    ///   failed response (used by Codex, whose `x-codex-*` rate-limit headers
    ///   are emitted even on 4xx).
    static func send(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        failOnError: Bool = true
    ) async throws -> HTTPResult {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = body
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.invalidResponse
        }

        var headerMap: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                headerMap[key.lowercased()] = value
            }
        }

        if failOnError, !(200..<300).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8).map { String($0.prefix(280)) } ?? ""
            throw ProviderError.http(status: http.statusCode, body: text)
        }

        let parsed: Any? = data.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: data))
        return HTTPResult(json: JSON(parsed), data: data, headers: headerMap, status: http.statusCode)
    }

    /// Encodes key-value pairs as `application/x-www-form-urlencoded`.
    static func formURLEncoded(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encode: (String) -> String = { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
        let body = fields
            .sorted { $0.key < $1.key }
            .map { "\(encode($0.key))=\(encode($0.value))" }
            .joined(separator: "&")
        return Data(body.utf8)
    }

    /// Decodes a JWT's payload claims without signature verification.
    static func decodeJWT(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload.append(String(repeating: "=", count: (4 - payload.count % 4) % 4))
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }
}

// MARK: - JSON navigation helpers

/// Convenience subscripting for `[String: Any]` / `[Any]` trees decoded from JSON.
/// Coercion is defensive: numeric strings parse as numbers and vice-versa.
struct JSON {
    let value: Any?

    init(_ value: Any?) { self.value = value }

    subscript(key: String) -> JSON {
        JSON((value as? [String: Any])?[key])
    }

    var array: [JSON] {
        (value as? [Any])?.map(JSON.init) ?? []
    }

    var double: Double? {
        let number: Double?
        switch value {
        case let v as Double: number = v
        case let v as Int: number = Double(v)
        case let v as NSNumber: number = v.doubleValue
        case let v as String: number = Double(v)
        default: number = nil
        }
        return number.flatMap { $0.isFinite ? $0 : nil }
    }

    var bool: Bool? {
        value as? Bool
    }

    var string: String? {
        switch value {
        case let v as String: return v
        case let v as NSNumber: return v.stringValue
        default: return nil
        }
    }
}
