import Foundation

// MARK: - Login Shell Environment Loader

public actor ShellEnvironmentLoader {
    public static let shared = ShellEnvironmentLoader()
    private var cachedEnvironment: [String: String]?

    /// Loads the user's interactive login shell environment (fixing missing PATH in macOS GUI apps).
    public func loadEnvironment() async -> [String: String] {
        if let cachedEnvironment { return cachedEnvironment }

        let fallback = ProcessInfo.processInfo.environment
        let shell = fallback["SHELL"] ?? "/bin/zsh"

        let loaded: [String: String] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                let pipe = Pipe()
                proc.executableURL = URL(fileURLWithPath: shell)
                proc.arguments = ["-lc", "env"]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice

                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    let output = String(decoding: data, as: UTF8.self)
                    var env = fallback
                    for line in output.split(separator: "\n") {
                        if let eqIndex = line.firstIndex(of: "=") {
                            let key = String(line[..<eqIndex])
                            let val = String(line[line.index(after: eqIndex)...])
                            if !key.isEmpty {
                                env[key] = val
                            }
                        }
                    }
                    continuation.resume(returning: env)
                } catch {
                    continuation.resume(returning: fallback)
                }
            }
        }

        cachedEnvironment = loaded
        return loaded
    }
}

// MARK: - MCP Configuration & Errors

public struct MCPServerConfig: Codable, Sendable, Equatable {
    public let name: String
    public let command: String
    public let args: [String]
    public let env: [String: String]
    public let defaultRiskLevel: ToolRiskLevel

    public init(
        name: String,
        command: String,
        args: [String] = [],
        env: [String: String] = [:],
        defaultRiskLevel: ToolRiskLevel = .mutating
    ) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.defaultRiskLevel = defaultRiskLevel
    }
}

public enum MCPClientError: Error, LocalizedError, Sendable {
    case notConnected
    case processExited(Int32)
    case protocolError(String)
    case remoteError(code: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "MCP server is not connected."
        case .processExited(let status):
            return "MCP server process exited with status \(status)."
        case .protocolError(let detail):
            return "MCP protocol error: \(detail)"
        case .remoteError(let code, let message):
            return "MCP server error (\(code)): \(message)"
        }
    }
}

// MARK: - JSON-RPC 2.0 Stdio MCP Client

public actor MCPStdioClient {
    private let config: MCPServerConfig
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutTask: Task<Void, Never>?
    private var nextID: Int = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]

    public init(config: MCPServerConfig) {
        self.config = config
    }

    public func connect() async throws {
        guard process == nil else { return }

        var env = await ShellEnvironmentLoader.shared.loadEnvironment()
        for (k, v) in config.env {
            env[k] = v
        }

        let proc = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [config.command] + config.args
        proc.environment = env
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        try proc.run()
        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting

        let stdoutHandle = stdoutPipe.fileHandleForReading
        self.stdoutTask = Task.detached { [weak self] in
            var buffer = Data()
            while !Task.isCancelled {
                let chunk = stdoutHandle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)

                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: 0..<newlineIndex)
                    buffer.removeSubrange(0...newlineIndex)
                    if !lineData.isEmpty {
                        await self?.handleIncomingLine(lineData)
                    }
                }
            }
            await self?.failAllPending(MCPClientError.processExited(proc.isRunning ? -1 : proc.terminationStatus))
        }

        // MCP handshake: initialize -> notifications/initialized
        _ = try await sendRequest(
            method: "initialize",
            params: [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "MacOSAgent", "version": "1.0.0"]
            ]
        )
        try sendNotification(method: "notifications/initialized", params: [:])
    }

    public func disconnect() {
        stdoutTask?.cancel()
        stdoutTask = nil
        try? stdinHandle?.close()
        stdinHandle = nil
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
        failAllPending(MCPClientError.notConnected)
    }

    /// Discovers tools exposed by this MCP server and wraps them as AgentTool proxies.
    public func discoverTools() async throws -> [any AgentTool] {
        let result = try await sendRequest(method: "tools/list", params: [:])
        guard let rawTools = result["tools"] as? [[String: Any]] else {
            return []
        }

        return rawTools.compactMap { dict -> (any AgentTool)? in
            guard let name = dict["name"] as? String else { return nil }
            let description = (dict["description"] as? String) ?? "MCP tool from \(config.name)"
            let schemaObj = dict["inputSchema"] ?? ["type": "object", "properties": [:]]
            let schemaData = (try? JSONSerialization.data(withJSONObject: schemaObj)) ?? Data("{\"type\":\"object\"}".utf8)
            let schemaJSON = String(decoding: schemaData, as: UTF8.self)

            return MCPToolProxy(
                serverName: config.name,
                name: name,
                description: description,
                parametersJSON: schemaJSON,
                riskLevel: config.defaultRiskLevel,
                client: self
            )
        }
    }

    public func callTool(name: String, argumentsJSON: String) async throws -> String {
        let argsObj: Any
        if let data = argumentsJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            argsObj = parsed
        } else {
            argsObj = [String: Any]()
        }

        let result = try await sendRequest(
            method: "tools/call",
            params: [
                "name": name,
                "arguments": argsObj
            ]
        )

        if let contentBlocks = result["content"] as? [[String: Any]] {
            let texts = contentBlocks.compactMap { $0["text"] as? String }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }

        let data = try JSONSerialization.data(withJSONObject: result)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - JSON-RPC Framing

    private func sendRequest(method: String, params: [String: Any]) async throws -> [String: Any] {
        guard let stdinHandle else { throw MCPClientError.notConnected }
        let id = nextID
        nextID += 1

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)

        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try stdinHandle.write(contentsOf: data)
            } catch {
                pending.removeValue(forKey: id)
                continuation.resume(throwing: error)
            }
        }
    }

    private func sendNotification(method: String, params: [String: Any]) throws {
        guard let stdinHandle else { throw MCPClientError.notConnected }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ]
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)
        try stdinHandle.write(contentsOf: data)
    }

    private func handleIncomingLine(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? Int,
              let waiter = pending.removeValue(forKey: id) else {
            return
        }

        if let err = json["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? -1
            let msg = err["message"] as? String ?? "Unknown MCP error"
            waiter.resume(throwing: MCPClientError.remoteError(code: code, message: msg))
            return
        }

        if let result = json["result"] as? [String: Any] {
            waiter.resume(returning: result)
        } else {
            waiter.resume(returning: [:])
        }
    }

    private func failAllPending(_ error: Error) {
        let waiters = pending
        pending.removeAll()
        for (_, waiter) in waiters {
            waiter.resume(throwing: error)
        }
    }
}

/// Bridges a remote MCP tool into the unified AgentTool protocol.
public struct MCPToolProxy: AgentTool {
    public let serverName: String
    public let name: String
    public let description: String
    public let parametersJSON: String
    public let riskLevel: ToolRiskLevel
    private let client: MCPStdioClient

    public init(
        serverName: String,
        name: String,
        description: String,
        parametersJSON: String,
        riskLevel: ToolRiskLevel,
        client: MCPStdioClient
    ) {
        self.serverName = serverName
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
        self.riskLevel = riskLevel
        self.client = client
    }

    public func execute(argumentsJSON: String) async throws -> String {
        try await client.callTool(name: name, argumentsJSON: argumentsJSON)
    }
}
