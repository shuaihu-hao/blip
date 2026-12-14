import Foundation
import CoreGraphics

// MARK: - Selection & Host Context

public enum ContentType: String, Codable, Sendable {
    case plainText
    case code
    case errorLog
    case url
    case structuredData
}

public enum CaptureMethod: String, Codable, Sendable {
    case accessibility
    case pasteboardFallback
    case nsServices
}

public struct SelectionContext: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let capturedAt: Date
    public let selectedText: String
    public let surroundingText: String?
    public let detectedType: ContentType
    public let sourceAppBundleID: String
    public let sourceAppName: String
    public let sourceAppPID: Int32
    public let windowTitle: String?
    public let sourceURL: String?
    public let sourceFilePath: String?
    public let anchorRect: CGRect
    public let captureMethod: CaptureMethod

    public init(
        id: UUID = UUID(),
        capturedAt: Date = Date(),
        selectedText: String,
        surroundingText: String? = nil,
        detectedType: ContentType? = nil,
        sourceAppBundleID: String,
        sourceAppName: String,
        sourceAppPID: Int32 = 0,
        windowTitle: String? = nil,
        sourceURL: String? = nil,
        sourceFilePath: String? = nil,
        anchorRect: CGRect = .zero,
        captureMethod: CaptureMethod = .accessibility
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.selectedText = selectedText
        self.surroundingText = surroundingText
        self.detectedType = detectedType ?? ContentClassifier.classify(selectedText)
        self.sourceAppBundleID = sourceAppBundleID
        self.sourceAppName = sourceAppName
        self.sourceAppPID = sourceAppPID
        self.windowTitle = windowTitle
        self.sourceURL = sourceURL
        self.sourceFilePath = sourceFilePath
        self.anchorRect = anchorRect
        self.captureMethod = captureMethod
    }
}

// MARK: - Chat Messages & Tool Calls

public enum MessageRole: String, Codable, Sendable {
    case system
    case user
    case assistant
    case tool
}

public struct ToolCallRequest: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

public struct ChatMessage: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let role: MessageRole
    public var content: String
    public var toolCalls: [ToolCallRequest]?
    public var toolCallID: String?
    public var toolName: String?

    public init(
        id: UUID = UUID(),
        role: MessageRole,
        content: String,
        toolCalls: [ToolCallRequest]? = nil,
        toolCallID: String? = nil,
        toolName: String? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
    }

    public static func system(_ content: String) -> ChatMessage {
        ChatMessage(role: .system, content: content)
    }

    public static func user(_ content: String) -> ChatMessage {
        ChatMessage(role: .user, content: content)
    }

    public static func assistant(_ content: String, toolCalls: [ToolCallRequest]? = nil) -> ChatMessage {
        ChatMessage(role: .assistant, content: content, toolCalls: toolCalls)
    }

    public static func toolResult(callID: String, name: String, content: String) -> ChatMessage {
        ChatMessage(role: .tool, content: content, toolCallID: callID, toolName: name)
    }
}

// MARK: - Usage & Events

public struct TokenUsage: Codable, Sendable, Equatable {
    public let promptTokens: Int
    public let completionTokens: Int

    public var totalTokens: Int { promptTokens + completionTokens }

    public init(promptTokens: Int, completionTokens: Int) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }
}

public enum FinishReason: String, Codable, Sendable {
    case stop
    case toolCalls = "tool_calls"
    case length
    case contentFilter = "content_filter"
    case unknown
}

public enum StreamEvent: Sendable, Equatable {
    case textDelta(String)
    case toolCall(ToolCallRequest)
    case usage(TokenUsage)
    case finished(FinishReason)
}

public enum AgentUIEvent: Sendable, Equatable {
    case stepStarted(Int)
    case textDelta(String)
    case toolApprovalRequired(ToolCallRequest)
    case toolStarted(ToolCallRequest)
    case toolCompleted(callID: String, name: String, output: String, isError: Bool)
    case usageUpdated(TokenUsage)
    case completed(finalText: String, messages: [ChatMessage])
}

// MARK: - Skill Definition

public struct AgentSkill: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var systemPrompt: String
    public var userPromptTemplate: String
    public var enabledToolNames: [String]
    public var autoExecute: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        systemPrompt: String,
        userPromptTemplate: String = "{{user_request}}",
        enabledToolNames: [String] = [],
        autoExecute: Bool = true
    ) {
        self.id = id
        self.name = name
        self.systemPrompt = systemPrompt
        self.userPromptTemplate = userPromptTemplate
        self.enabledToolNames = enabledToolNames
        self.autoExecute = autoExecute
    }
}
