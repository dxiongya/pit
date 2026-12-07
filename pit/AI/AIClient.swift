import Foundation

/// Errors surfaced by the AI client; `localizedDescription` is shown in Settings.
enum AIClientError: LocalizedError {
    case noAPIKey(providerName: String)
    case httpStatus(Int, String)
    case parseFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAPIKey(let name):
            return "\(name)：未配置 API Key"
        case .httpStatus(let code, let body):
            let trimmed = body.prefix(200)
            return "HTTP \(code)：\(trimmed)"
        case .parseFailed(let detail):
            return "响应解析失败：\(detail)"
        }
    }
}

/// One image payload for a vision-capable request (base64, no dataURL prefix).
struct AIImage: Sendable {
    let base64: String
    let mimeType: String  // e.g. "image/png"
}

/// Provider-agnostic chat request: a system prompt plus user content
/// (text and optional images), expecting a text reply.
struct AIChatRequest: Sendable {
    var system: String
    var userText: String
    var images: [AIImage] = []
    /// Ask the provider to guarantee JSON output where supported.
    var wantsJSON: Bool = true
}

/// Unified AI HTTP client. Feature callers see only `chat(...)`; per-kind
/// wire formats (OpenAI-compatible / Anthropic / Gemini) are adapted inside.
enum AIClient {
    static let timeout: TimeInterval = 60

    /// Resolved credentials + endpoint input for one call.
    struct Endpoint: Sendable {
        let provider: Provider
        let model: String
        let apiKey: String

        /// Base URL with any trailing slash stripped; defaults per kind.
        var baseURL: String {
            if let custom = provider.baseURL,
               !custom.trimmingCharacters(in: .whitespaces).isEmpty {
                var url = custom.trimmingCharacters(in: .whitespaces)
                while url.hasSuffix("/") { url.removeLast() }
                return url
            }
            switch provider.kind {
            case .openai, .openaiCompat: return "https://api.openai.com"
            case .anthropic: return "https://api.anthropic.com"
            case .gemini: return "https://generativelanguage.googleapis.com"
            }
        }
    }

    static func endpoint(provider: Provider, model: String) throws -> Endpoint {
        guard let key = KeychainKeys.key(for: provider.id), !key.isEmpty else {
            throw AIClientError.noAPIKey(providerName: provider.name)
        }
        return Endpoint(provider: provider, model: model, apiKey: key)
    }

    /// Sends a chat request and returns the assistant's text reply.
    static func chat(endpoint: Endpoint, request: AIChatRequest) async throws -> String {
        switch endpoint.provider.kind {
        case .openai, .openaiCompat:
            return try await chatOpenAI(endpoint: endpoint, request: request, jsonMode: request.wantsJSON)
        case .anthropic:
            return try await chatAnthropic(endpoint: endpoint, request: request)
        case .gemini:
            return try await chatGemini(endpoint: endpoint, request: request)
        }
    }

    /// Minimal connectivity test: "reply with: ok". Returns the reply text;
    /// the caller measures latency around this call.
    @discardableResult
    static func test(endpoint: Endpoint) async throws -> String {
        try await chat(endpoint: endpoint, request: AIChatRequest(
            system: "You are a connectivity probe.",
            userText: "reply with: ok",
            wantsJSON: false))
    }

    // MARK: - OpenAI / OpenAI-compatible

    /// POST {base}/v1/chat/completions. If the server rejects
    /// `response_format: json_object` (HTTP 400), retries once without it.
    private static func chatOpenAI(endpoint: Endpoint, request: AIChatRequest, jsonMode: Bool) async throws -> String {
        var userContent: [[String: Any]] = []
        if !request.userText.isEmpty {
            userContent.append(["type": "text", "text": request.userText])
        }
        for image in request.images {
            userContent.append([
                "type": "image_url",
                "image_url": ["url": "data:\(image.mimeType);base64,\(image.base64)"],
            ])
        }
        var body: [String: Any] = [
            "model": endpoint.model,
            "messages": [
                ["role": "system", "content": request.system],
                ["role": "user", "content": userContent],
            ],
        ]
        if jsonMode {
            body["response_format"] = ["type": "json_object"]
        }

        var httpRequest = URLRequest(url: URL(string: endpoint.baseURL + "/v1/chat/completions")!,
                                     timeoutInterval: timeout)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
        httpRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        do {
            let data = try await send(httpRequest)
            return try parseOpenAI(data)
        } catch AIClientError.httpStatus(let code, _) where jsonMode && code == 400 {
            // Provider likely doesn't support response_format; retry as plain text.
            return try await chatOpenAI(endpoint: endpoint, request: request, jsonMode: false)
        }
    }

    private static func parseOpenAI(_ data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AIClientError.parseFailed("OpenAI 响应缺少 choices[0].message.content")
        }
        return content
    }

    // MARK: - Anthropic

    /// POST {base}/v1/messages with x-api-key + anthropic-version headers.
    private static func chatAnthropic(endpoint: Endpoint, request: AIChatRequest) async throws -> String {
        var userContent: [[String: Any]] = []
        for image in request.images {
            userContent.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": image.mimeType,
                    "data": image.base64,
                ],
            ])
        }
        userContent.append(["type": "text", "text": request.userText])
        let body: [String: Any] = [
            "model": endpoint.model,
            "max_tokens": 1024,
            "system": request.system,
            "messages": [["role": "user", "content": userContent]],
        ]

        var httpRequest = URLRequest(url: URL(string: endpoint.baseURL + "/v1/messages")!,
                                     timeoutInterval: timeout)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.setValue(endpoint.apiKey, forHTTPHeaderField: "x-api-key")
        httpRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        httpRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await send(httpRequest)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let text = content.compactMap({ $0["text"] as? String }).first else {
            throw AIClientError.parseFailed("Anthropic 响应缺少 content[].text")
        }
        return text
    }

    // MARK: - Gemini

    /// POST {base}/v1beta/models/{model}:generateContent?key=...
    private static func chatGemini(endpoint: Endpoint, request: AIChatRequest) async throws -> String {
        var parts: [[String: Any]] = [["text": request.userText]]
        for image in request.images {
            parts.append(["inline_data": ["mime_type": image.mimeType, "data": image.base64]])
        }
        var body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "systemInstruction": ["parts": [["text": request.system]]],
        ]
        if request.wantsJSON {
            body["generationConfig"] = ["responseMimeType": "application/json"]
        }

        var components = URLComponents(string:
            endpoint.baseURL + "/v1beta/models/\(endpoint.model):generateContent")!
        components.queryItems = [URLQueryItem(name: "key", value: endpoint.apiKey)]
        var httpRequest = URLRequest(url: components.url!, timeoutInterval: timeout)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await send(httpRequest)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let responseParts = content["parts"] as? [[String: Any]],
              let text = responseParts.compactMap({ $0["text"] as? String }).first else {
            throw AIClientError.parseFailed("Gemini 响应缺少 candidates[0].content.parts[].text")
        }
        return text
    }

    // MARK: - Shared transport

    private static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let body = String(decoding: data, as: UTF8.self)
            throw AIClientError.httpStatus(http.statusCode, body)
        }
        return data
    }
}
