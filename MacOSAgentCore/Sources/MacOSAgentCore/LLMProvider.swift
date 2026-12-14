import Foundation

public struct ToolSchema: Codable, Sendable, Equatable {
    public let name: String
    public let description: String
    public let parametersJSON: String

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
}

public enum LLMProviderError: Error, LocalizedError, Sendable {
    case invalidEndpoint(String)
    case httpError(statusCode: Int, body: String)
    case malformedStreamPayload(String)
    case encodingError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let url):
            return "Invalid LLM endpoint URL: \(url)"
        case .httpError(let code, let body):
            return "LLM HTTP \(code): \(body)"
        case .malformedStreamPayload(let detail):
            return "Malformed SSE payload: \(detail)"
        case .encodingError(let detail):
            return "Request encoding failed: \(detail)"
        }
    }
}

public protocol LLMProvider: Sendable {
    func streamChat(
        messages: [ChatMessage],
        tools: [ToolSchema]
    ) -> AsyncThrowingStream<StreamEvent, Error>
}
