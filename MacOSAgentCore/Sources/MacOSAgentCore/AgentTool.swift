import Foundation

public enum ToolRiskLevel: String, Codable, Sendable {
    case readOnly
    case mutating
}

public enum AgentToolError: Error, LocalizedError, Sendable {
    case toolNotFound(String)
    case invalidArguments(String)
    case executionTimeout(toolName: String, seconds: TimeInterval)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .toolNotFound(let name):
            return "Tool '\(name)' is not registered."
        case .invalidArguments(let detail):
            return "Invalid tool arguments: \(detail)"
        case .executionTimeout(let name, let seconds):
            return "Tool '\(name)' timed out after \(Int(seconds))s."
        case .executionFailed(let detail):
            return "Tool execution failed: \(detail)"
        }
    }
}

public protocol AgentTool: Sendable {
    var name: String { get }
    var description: String { get }
    var parametersJSON: String { get }
    var riskLevel: ToolRiskLevel { get }

    func execute(argumentsJSON: String) async throws -> String
}

public extension AgentTool {
    var schema: ToolSchema {
        ToolSchema(name: name, description: description, parametersJSON: parametersJSON)
    }
}

/// Thread-safe registry holding both built-in Swift tools and dynamically loaded MCP tools.
public actor ToolRegistry {
    private var tools: [String: any AgentTool] = [:]

    public init(tools: [any AgentTool] = []) {
        for tool in tools {
            self.tools[tool.name] = tool
        }
    }

    public func register(_ tool: any AgentTool) {
        tools[tool.name] = tool
    }

    public func unregister(named name: String) {
        tools.removeValue(forKey: name)
    }

    public func tool(named name: String) -> (any AgentTool)? {
        tools[name]
    }

    public func schemas(allowing names: [String]? = nil) -> [ToolSchema] {
        let filtered: [any AgentTool]
        if let names, !names.isEmpty {
            let allowSet = Set(names)
            filtered = tools.values.filter { allowSet.contains($0.name) }
        } else {
            filtered = Array(tools.values)
        }
        return filtered
            .sorted { $0.name < $1.name }
            .map(\.schema)
    }
}
