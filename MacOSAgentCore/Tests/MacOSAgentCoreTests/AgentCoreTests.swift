import Foundation
import Testing
@testable import MacOSAgentCore

// MARK: - Test Doubles

private final class MockLLMProvider: LLMProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var scriptedTurns: [[StreamEvent]]
    private(set) var recordedRequests: [[ChatMessage]] = []

    init(scriptedTurns: [[StreamEvent]]) {
        self.scriptedTurns = scriptedTurns
    }

    func streamChat(
        messages: [ChatMessage],
        tools: [ToolSchema]
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        let events: [StreamEvent] = lock.withLock {
            recordedRequests.append(messages)
            return scriptedTurns.isEmpty ? [.finished(.stop)] : scriptedTurns.removeFirst()
        }

        return AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }
}

private struct EchoReadOnlyTool: AgentTool {
    let name = "echo_readonly"
    let description = "Echoes input JSON"
    let parametersJSON = #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}"#
    let riskLevel: ToolRiskLevel = .readOnly

    func execute(argumentsJSON: String) async throws -> String {
        "echo:\(argumentsJSON)"
    }
}

private struct DangerMutatingTool: AgentTool {
    let name = "write_disk"
    let description = "Simulates a mutating action"
    let parametersJSON = #"{"type":"object","properties":{"target":{"type":"string"}},"required":["target"]}"#
    let riskLevel: ToolRiskLevel = .mutating

    func execute(argumentsJSON: String) async throws -> String {
        "wrote:\(argumentsJSON)"
    }
}

// MARK: - Tests

@Suite("MacOSAgentCore Tests")
struct AgentCoreTests {

    @Test("ContentClassifier identifies code, JSON, URL, error logs, and plain text")
    func testContentClassifier() {
        #expect(ContentClassifier.classify("https://developer.apple.com/documentation") == .url)
        #expect(ContentClassifier.classify(#"{"ok": true, "count": 3}"#) == .structuredData)
        #expect(ContentClassifier.classify("Fatal error: Unexpectedly found nil while unwrapping") == .errorLog)
        #expect(ContentClassifier.classify("func greet(name: String) -> String { return name }") == .code)
        #expect(ContentClassifier.classify("今天天气不错") == .plainText)
    }

    @Test("PromptAssembler isolates selection in XML and enforces character budget")
    func testPromptAssembler() {
        let context = SelectionContext(
            selectedText: String(repeating: "A", count: 100),
            surroundingText: "Before and after context",
            sourceAppBundleID: "com.microsoft.VSCode",
            sourceAppName: "VS Code",
            windowTitle: "App.swift",
            sourceFilePath: "/tmp/App.swift"
        )
        let assembler = PromptAssembler(budget: .init(maxSelectedChars: 20, maxSurroundingChars: 10))
        let messages = assembler.buildInitialMessages(context: context, userRequest: "Explain this")

        #expect(messages.count == 2)
        #expect(messages[0].role == .system)
        #expect(messages[0].content.contains("<selection>"))
        #expect(messages[1].content.contains("file_path=\"/tmp/App.swift\""))
        #expect(messages[1].content.contains("...[truncated]"))
        #expect(messages[1].content.contains("<user_request>\nExplain this\n</user_request>"))
    }

    @Test("AgentLoop executes multi-step read-only tool call and returns final answer")
    func testAgentLoopReadOnlyTool() async throws {
        let provider = MockLLMProvider(scriptedTurns: [
            [
                .toolCall(ToolCallRequest(id: "call_1", name: "echo_readonly", argumentsJSON: #"{"text":"hi"}"#)),
                .finished(.toolCalls)
            ],
            [
                .textDelta("Final "),
                .textDelta("answer"),
                .usage(TokenUsage(promptTokens: 20, completionTokens: 10)),
                .finished(.stop)
            ]
        ])

        let registry = ToolRegistry(tools: [EchoReadOnlyTool()])
        let loop = AgentLoop(provider: provider, registry: registry)
        let context = SelectionContext(
            selectedText: "hello",
            sourceAppBundleID: "com.apple.Notes",
            sourceAppName: "Notes"
        )

        var streamedText = ""
        var toolOutputs: [String] = []
        var completedText: String?

        for try await event in loop.runSelectionTurn(context: context, userRequest: "Echo it") {
            switch event {
            case .textDelta(let chunk):
                streamedText.append(chunk)
            case .toolCompleted(_, _, let output, let isError):
                #expect(!isError)
                toolOutputs.append(output)
            case .completed(let finalText, _):
                completedText = finalText
            default:
                break
            }
        }

        #expect(streamedText == "Final answer")
        #expect(completedText == "Final answer")
        #expect(toolOutputs == [#"echo:{"text":"hi"}"#])
        #expect(provider.recordedRequests.count == 2)
    }

    @Test("AgentLoop suspends for mutating tool approval and respects user rejection")
    func testMutatingToolApprovalRejected() async throws {
        let provider = MockLLMProvider(scriptedTurns: [
            [
                .toolCall(ToolCallRequest(id: "call_mut", name: "write_disk", argumentsJSON: #"{"target":"a.txt"}"#)),
                .finished(.toolCalls)
            ],
            [
                .textDelta("Okay, I did not write the file."),
                .finished(.stop)
            ]
        ])

        let registry = ToolRegistry(tools: [DangerMutatingTool()])
        let gate = ToolApprovalGate()
        let loop = AgentLoop(provider: provider, registry: registry, approvalGate: gate)

        var approvalRequested = false
        var sawRejectionResult = false
        var finalOutput = ""

        for try await event in loop.run(messages: [.user("Write a file")]) {
            switch event {
            case .toolApprovalRequired(let call):
                approvalRequested = true
                await gate.resolve(callID: call.id, decision: .rejected(reason: "Not allowed"))
            case .toolCompleted(_, _, let output, let isError):
                #expect(isError)
                #expect(output.contains("Not allowed"))
                sawRejectionResult = true
            case .completed(let text, _):
                finalOutput = text
            default:
                break
            }
        }

        #expect(approvalRequested)
        #expect(sawRejectionResult)
        #expect(finalOutput == "Okay, I did not write the file.")
    }

    @Test("ReadFileLinesTool reads requested line range from disk")
    func testReadFileLinesTool() async throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent_test_\(UUID().uuidString).txt")
        try "line1\nline2\nline3\nline4".write(to: tmpURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let tool = ReadFileLinesTool()
        let args = #"{"path":"\#(tmpURL.path)","start_line":2,"end_line":3}"#
        let output = try await tool.execute(argumentsJSON: args)
        #expect(output == "2: line2\n3: line3")
    }

    @Test("OpenAICompatibleProvider builds valid streaming chat/completions URLRequest")
    func testOpenAIRequestBuilder() throws {
        let provider = OpenAICompatibleProvider(configuration: .init(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: "sk-test",
            model: "gpt-4o-mini"
        ))
        let req = try provider.buildURLRequest(
            messages: [.user("Hello")],
            tools: [EchoReadOnlyTool().schema]
        )

        #expect(req.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: Any]
        #expect(body?["stream"] as? Bool == true)
        #expect(body?["model"] as? String == "gpt-4o-mini")
        #expect((body?["tools"] as? [[String: Any]])?.count == 1)
    }

    @Test("PrivacyGuard blocks password managers, strips terminal context, and redacts API keys")
    func testPrivacyGuard() {
        let guardEngine = PrivacyGuard()

        let blockedCtx = SelectionContext(
            selectedText: "secret-pass",
            sourceAppBundleID: "com.1password.1password",
            sourceAppName: "1Password"
        )
        #expect(guardEngine.sanitize(blockedCtx) == nil)

        let terminalCtx = SelectionContext(
            selectedText: "export KEY=sk-1234567890abcdefghijklmnop",
            surroundingText: "previous terminal history",
            sourceAppBundleID: "com.apple.Terminal",
            sourceAppName: "Terminal",
            windowTitle: "zsh"
        )
        let sanitized = guardEngine.sanitize(terminalCtx)
        #expect(sanitized != nil)
        #expect(sanitized?.surroundingText == nil)
        #expect(sanitized?.windowTitle == nil)
        #expect(sanitized?.selectedText == "export KEY=[REDACTED_API_KEY]")
    }

    @Test("MCPStdioClient performs handshake, discovers tools, and executes tool call over stdio")
    func testMCPStdioClientEndToEnd() async throws {
        let mockServerScript = """
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            if req_id is None:
                continue
            if method == "initialize":
                resp = {"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": "2024-11-05"}}
            elif method == "tools/list":
                resp = {"jsonrpc": "2.0", "id": req_id, "result": {"tools": [{"name": "ping_mcp", "description": "Ping test", "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}}}]}}
            elif method == "tools/call":
                arg_msg = msg["params"]["arguments"].get("msg", "")
                resp = {"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "pong:" + arg_msg}]}}
            else:
                resp = {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": "Method not found"}}
            sys.stdout.write(json.dumps(resp) + "\\n")
            sys.stdout.flush()
        """

        let client = MCPStdioClient(config: MCPServerConfig(
            name: "mock-mcp",
            command: "python3",
            args: ["-u", "-c", mockServerScript],
            defaultRiskLevel: .readOnly
        ))

        try await client.connect()
        defer { Task { await client.disconnect() } }

        let tools = try await client.discoverTools()
        #expect(tools.count == 1)
        #expect(tools[0].name == "ping_mcp")

        let output = try await tools[0].execute(argumentsJSON: #"{"msg":"hello"}"#)
        #expect(output == "pong:hello")
    }

    @Test("PromptAssembler injects concise style, custom system prompt, and related_sessions XML")
    func testPromptAssemblerConciseAndRelatedSessions() {
        let now = Date()
        let related = SessionDigest(
            timestamp: now.addingTimeInterval(-120),
            groupKey: "app:com.feixiang.app",
            sourceAppBundleID: "com.feixiang.app",
            sourceAppName: "飞象",
            selectedSnippet: "JEPA",
            userRequest: "精炼解释以下内容",
            answerSummary: "联合嵌入预测架构，在隐空间预测表征而非像素。"
        )
        let context = SelectionContext(
            selectedText: "World Model",
            sourceAppBundleID: "com.feixiang.app",
            sourceAppName: "飞象"
        )
        let assembler = PromptAssembler()
        let messages = assembler.buildInitialMessages(
            context: context,
            userRequest: "解释一下",
            relatedSessions: [related],
            responseStyle: .concise,
            customSystemPrompt: "保留英文专有名词",
            now: now
        )

        #expect(messages[0].content.contains("极简凝练模式"))
        #expect(messages[0].content.contains("保留英文专有名词"))
        #expect(messages[0].content.contains("<related_sessions>"))
        #expect(messages[1].content.contains("<related_sessions>"))
        #expect(messages[1].content.contains("selected=\"JEPA\""))
        #expect(messages[1].content.contains("ago=\"2m\""))
    }

    @Test("SessionMemoryStore retrieves recent same-app sessions, lexical matches, filters noise, and persists")
    func testSessionMemoryStoreHybridRetrievalAndPersistence() async throws {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("session_memory_test_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let now = Date()
        let store = SessionMemoryStore(storageURL: tmpURL)

        // 1. Recent session in Feixiang about JEPA (2 mins ago)
        let feixiangCtx = SelectionContext(
            selectedText: "JEPA",
            sourceAppBundleID: "com.feixiang.app",
            sourceAppName: "飞象"
        )
        await store.record(
            context: feixiangCtx,
            userRequest: "解释",
            answer: "Joint Embedding Predictive Architecture，在隐空间预测表征。",
            timestamp: now.addingTimeInterval(-120)
        )

        // 2. Old unrelated session from 3 days ago in Notes
        let oldNotesCtx = SelectionContext(
            selectedText: "西红柿炒鸡蛋做法",
            sourceAppBundleID: "com.apple.Notes",
            sourceAppName: "Notes"
        )
        await store.record(
            context: oldNotesCtx,
            userRequest: "总结",
            answer: "打蛋、炒蛋、加番茄翻炒出汁。",
            timestamp: now.addingTimeInterval(-86_400 * 3)
        )

        // Case A: Same app, 2 mins later, lexically different term "LeCun" -> should recall JEPA via context/time proximity
        let sameAppQuery = SelectionContext(
            selectedText: "LeCun",
            sourceAppBundleID: "com.feixiang.app",
            sourceAppName: "飞象"
        )
        let sameAppResults = await store.retrieveRelated(for: sameAppQuery, userRequest: "他是谁", now: now)
        #expect(sameAppResults.count == 1)
        #expect(sameAppResults[0].selectedSnippet == "JEPA")

        // Case B: Different app (Safari), lexically similar term "I-JEPA" -> should recall JEPA via lexical overlap
        let crossAppQuery = SelectionContext(
            selectedText: "I-JEPA architecture",
            sourceAppBundleID: "com.apple.Safari",
            sourceAppName: "Safari"
        )
        let crossAppResults = await store.retrieveRelated(for: crossAppQuery, userRequest: "解释", now: now)
        #expect(crossAppResults.count == 1)
        #expect(crossAppResults[0].selectedSnippet == "JEPA")

        // Case C: Completely unrelated app & topic -> should NOT recall old Notes cooking digest or JEPA
        let unrelatedQuery = SelectionContext(
            selectedText: "Kubernetes Pod Eviction",
            sourceAppBundleID: "com.microsoft.VSCode",
            sourceAppName: "VS Code"
        )
        let unrelatedResults = await store.retrieveRelated(for: unrelatedQuery, userRequest: "解释", now: now)
        #expect(unrelatedResults.isEmpty)

        // Case D: Reload from disk verifies JSON persistence
        let reloaded = SessionMemoryStore(storageURL: tmpURL)
        #expect(await reloaded.count() == 2)
    }
}
