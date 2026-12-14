import Foundation

/// Supports OpenAI, DeepSeek, OpenRouter, Ollama (/v1), and local MLX servers.
public struct OpenAICompatibleProvider: LLMProvider {
    public struct Configuration: Sendable {
        public let baseURL: URL
        public let apiKey: String
        public let model: String
        public let temperature: Double?
        public let extraHeaders: [String: String]
        public let requestTimeoutSeconds: TimeInterval

        public init(
            baseURL: URL,
            apiKey: String,
            model: String,
            temperature: Double? = 0.2,
            extraHeaders: [String: String] = [:],
            requestTimeoutSeconds: TimeInterval = 60
        ) {
            self.baseURL = baseURL
            self.apiKey = apiKey
            self.model = model
            self.temperature = temperature
            self.extraHeaders = extraHeaders
            self.requestTimeoutSeconds = requestTimeoutSeconds
        }
    }

    private let config: Configuration
    private let session: URLSession

    public init(configuration: Configuration, session: URLSession = .shared) {
        self.config = configuration
        self.session = session
    }

    public func streamChat(
        messages: [ChatMessage],
        tools: [ToolSchema]
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try buildURLRequest(messages: messages, tools: tools)
                    let (bytes, response) = try await session.bytes(for: request)

                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw LLMProviderError.httpError(statusCode: -1, body: "Non-HTTP response")
                    }

                    guard (200..<300).contains(httpResponse.statusCode) else {
                        var errorBody = ""
                        for try await line in bytes.lines {
                            errorBody.append(line)
                            errorBody.append("\n")
                            if errorBody.count > 4_000 { break }
                        }
                        throw LLMProviderError.httpError(
                            statusCode: httpResponse.statusCode,
                            body: errorBody.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }

                    var toolAccumulator: [Int: PartialToolCall] = [:]
                    var emittedToolCalls = false
                    var lastFinishReason: FinishReason = .stop

                    for try await rawLine in bytes.lines {
                        try Task.checkCancellation()
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard line.hasPrefix("data:") else { continue }

                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" {
                            break
                        }

                        guard let data = payload.data(using: .utf8) else { continue }
                        let chunk = try JSONDecoder().decode(OpenAIStreamChunk.self, from: data)

                        if let usage = chunk.usage {
                            continuation.yield(.usage(TokenUsage(
                                promptTokens: usage.prompt_tokens,
                                completionTokens: usage.completion_tokens
                            )))
                        }

                        guard let choice = chunk.choices.first else { continue }

                        if let deltaText = choice.delta.content, !deltaText.isEmpty {
                            continuation.yield(.textDelta(deltaText))
                        }

                        if let deltaTools = choice.delta.tool_calls {
                            for deltaTool in deltaTools {
                                let idx = deltaTool.index
                                var entry = toolAccumulator[idx] ?? PartialToolCall()
                                if let id = deltaTool.id, !id.isEmpty { entry.id = id }
                                if let name = deltaTool.function?.name, !name.isEmpty { entry.name.append(name) }
                                if let args = deltaTool.function?.arguments, !args.isEmpty { entry.arguments.append(args) }
                                toolAccumulator[idx] = entry
                            }
                        }

                        if let reasonRaw = choice.finish_reason {
                            lastFinishReason = FinishReason(rawValue: reasonRaw) ?? .unknown
                            if !emittedToolCalls && !toolAccumulator.isEmpty {
                                emittedToolCalls = true
                                for key in toolAccumulator.keys.sorted() {
                                    if let call = toolAccumulator[key]?.finalize() {
                                        continuation.yield(.toolCall(call))
                                    }
                                }
                            }
                        }
                    }

                    if !emittedToolCalls && !toolAccumulator.isEmpty {
                        for key in toolAccumulator.keys.sorted() {
                            if let call = toolAccumulator[key]?.finalize() {
                                continuation.yield(.toolCall(call))
                            }
                        }
                    }

                    continuation.yield(.finished(lastFinishReason))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Request Builder

    internal func buildURLRequest(messages: [ChatMessage], tools: [ToolSchema]) throws -> URLRequest {
        let endpoint = config.baseURL.appendingPathComponent("chat/completions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = config.requestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !config.apiKey.isEmpty {
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }
        for (header, value) in config.extraHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }

        var body: [String: Any] = [
            "model": config.model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": messages.map(encodeMessage)
        ]

        if let temperature = config.temperature {
            body["temperature"] = temperature
        }

        if !tools.isEmpty {
            body["tools"] = try tools.map(encodeTool)
        }

        guard JSONSerialization.isValidJSONObject(body) else {
            throw LLMProviderError.encodingError("Invalid JSON request payload")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func encodeMessage(_ message: ChatMessage) -> [String: Any] {
        var dict: [String: Any] = [
            "role": message.role.rawValue,
            "content": message.content
        ]
        if let toolCalls = message.toolCalls, !toolCalls.isEmpty {
            dict["tool_calls"] = toolCalls.map { call in
                [
                    "id": call.id,
                    "type": "function",
                    "function": [
                        "name": call.name,
                        "arguments": call.argumentsJSON
                    ]
                ]
            }
        }
        if message.role == .tool, let callID = message.toolCallID {
            dict["tool_call_id"] = callID
        }
        return dict
    }

    private func encodeTool(_ tool: ToolSchema) throws -> [String: Any] {
        guard let data = tool.parametersJSON.data(using: .utf8),
              let paramsObj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMProviderError.encodingError("Tool '\(tool.name)' has invalid JSON schema")
        }
        return [
            "type": "function",
            "function": [
                "name": tool.name,
                "description": tool.description,
                "parameters": paramsObj
            ]
        ]
    }
}

// MARK: - SSE Decodable Models

private struct PartialToolCall {
    var id: String = UUID().uuidString
    var name: String = ""
    var arguments: String = ""

    func finalize() -> ToolCallRequest? {
        guard !name.isEmpty else { return nil }
        return ToolCallRequest(
            id: id,
            name: name,
            argumentsJSON: arguments.isEmpty ? "{}" : arguments
        )
    }
}

private struct OpenAIStreamChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            struct ToolCallDelta: Decodable {
                struct FunctionDelta: Decodable {
                    let name: String?
                    let arguments: String?
                }
                let index: Int
                let id: String?
                let function: FunctionDelta?
            }
            let content: String?
            let tool_calls: [ToolCallDelta]?
        }
        let delta: Delta
        let finish_reason: String?
    }

    struct Usage: Decodable {
        let prompt_tokens: Int
        let completion_tokens: Int
    }

    let choices: [Choice]
    let usage: Usage?
}
