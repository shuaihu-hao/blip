import Foundation

public struct AgentLoopConfiguration: Sendable {
    public let maxSteps: Int
    public let toolTimeoutSeconds: TimeInterval
    public let requireApprovalForMutatingTools: Bool

    public init(
        maxSteps: Int = 8,
        toolTimeoutSeconds: TimeInterval = 30,
        requireApprovalForMutatingTools: Bool = true
    ) {
        self.maxSteps = maxSteps
        self.toolTimeoutSeconds = toolTimeoutSeconds
        self.requireApprovalForMutatingTools = requireApprovalForMutatingTools
    }
}

public enum AgentLoopError: Error, LocalizedError, Sendable {
    case maxStepsExceeded(Int)

    public var errorDescription: String? {
        switch self {
        case .maxStepsExceeded(let limit):
            return "Agent reached maximum reasoning steps (\(limit))."
        }
    }
}

/// Executes a bounded ReAct loop with streaming text deltas, tool execution, approval gating, and cancellation.
public final class AgentLoop: Sendable {
    private let provider: any LLMProvider
    private let registry: ToolRegistry
    private let approvalGate: ToolApprovalGate
    private let promptAssembler: PromptAssembler
    private let config: AgentLoopConfiguration

    public init(
        provider: any LLMProvider,
        registry: ToolRegistry,
        approvalGate: ToolApprovalGate = ToolApprovalGate(),
        promptAssembler: PromptAssembler = PromptAssembler(),
        configuration: AgentLoopConfiguration = AgentLoopConfiguration()
    ) {
        self.provider = provider
        self.registry = registry
        self.approvalGate = approvalGate
        self.promptAssembler = promptAssembler
        self.config = configuration
    }

    /// Convenience entry point for a brand-new selection turn.
    public func runSelectionTurn(
        context: SelectionContext,
        userRequest: String,
        skill: AgentSkill? = nil,
        relatedSessions: [SessionDigest] = [],
        responseStyle: ResponseStyle = .concise,
        customSystemPrompt: String = ""
    ) -> AsyncThrowingStream<AgentUIEvent, Error> {
        let initialMessages = promptAssembler.buildInitialMessages(
            context: context,
            userRequest: userRequest,
            skill: skill,
            relatedSessions: relatedSessions,
            responseStyle: responseStyle,
            customSystemPrompt: customSystemPrompt
        )
        let allowedTools = skill?.enabledToolNames.isEmpty == false ? skill?.enabledToolNames : nil
        return run(messages: initialMessages, allowedToolNames: allowedTools)
    }

    /// Runs or continues a multi-turn conversation with existing message history.
    public func run(
        messages initialMessages: [ChatMessage],
        allowedToolNames: [String]? = nil
    ) -> AsyncThrowingStream<AgentUIEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var history = initialMessages
                    let schemas = await registry.schemas(allowing: allowedToolNames)
                    var finalAssistantText = ""

                    for step in 1...max(1, config.maxSteps) {
                        try Task.checkCancellation()
                        continuation.yield(.stepStarted(step))

                        var stepText = ""
                        var requestedTools: [ToolCallRequest] = []

                        for try await event in provider.streamChat(messages: history, tools: schemas) {
                            try Task.checkCancellation()
                            switch event {
                            case .textDelta(let chunk):
                                stepText.append(chunk)
                                continuation.yield(.textDelta(chunk))
                            case .toolCall(let call):
                                requestedTools.append(call)
                            case .usage(let usage):
                                continuation.yield(.usageUpdated(usage))
                            case .finished:
                                break
                            }
                        }

                        history.append(.assistant(
                            stepText,
                            toolCalls: requestedTools.isEmpty ? nil : requestedTools
                        ))

                        if requestedTools.isEmpty {
                            finalAssistantText = stepText
                            continuation.yield(.completed(finalText: finalAssistantText, messages: history))
                            continuation.finish()
                            return
                        }

                        for call in requestedTools {
                            try Task.checkCancellation()
                            let (output, isError) = await executeToolCall(
                                call,
                                allowedToolNames: allowedToolNames,
                                continuation: continuation
                            )
                            history.append(.toolResult(callID: call.id, name: call.name, content: output))
                            continuation.yield(.toolCompleted(
                                callID: call.id,
                                name: call.name,
                                output: output,
                                isError: isError
                            ))
                        }
                    }

                    throw AgentLoopError.maxStepsExceeded(config.maxSteps)
                } catch is CancellationError {
                    await approvalGate.cancelAll(reason: "Agent turn cancelled")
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

    // MARK: - Tool Execution & Approval

    private func executeToolCall(
        _ call: ToolCallRequest,
        allowedToolNames: [String]?,
        continuation: AsyncThrowingStream<AgentUIEvent, Error>.Continuation
    ) async -> (output: String, isError: Bool) {
        if let allowed = allowedToolNames, !allowed.contains(call.name) {
            return ("Error: Tool '\(call.name)' is not permitted for this skill.", true)
        }

        guard let tool = await registry.tool(named: call.name) else {
            return ("Error: Tool '\(call.name)' is not registered.", true)
        }

        if config.requireApprovalForMutatingTools && tool.riskLevel == .mutating {
            continuation.yield(.toolApprovalRequired(call))
            let decision = await approvalGate.waitForDecision(callID: call.id)
            switch decision {
            case .approved:
                break
            case .rejected(let reason):
                let detail = reason ?? "User denied tool execution."
                return ("Tool execution rejected: \(detail)", true)
            }
        }

        continuation.yield(.toolStarted(call))

        do {
            let output = try await withToolTimeout(seconds: config.toolTimeoutSeconds, toolName: call.name) {
                try await tool.execute(argumentsJSON: call.argumentsJSON)
            }
            return (output, false)
        } catch is CancellationError {
            return ("Tool execution cancelled.", true)
        } catch {
            return ("Error executing '\(call.name)': \(error.localizedDescription)", true)
        }
    }
}

private func withToolTimeout<T: Sendable>(
    seconds: TimeInterval,
    toolName: String,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try await operation()
        }
        group.addTask {
            let nanos = UInt64(max(0.05, seconds) * 1_000_000_000)
            try await Task.sleep(nanoseconds: nanos)
            throw AgentToolError.executionTimeout(toolName: toolName, seconds: seconds)
        }

        guard let result = try await group.next() else {
            throw AgentToolError.executionFailed("No result produced by '\(toolName)'")
        }
        group.cancelAll()
        return result
    }
}
