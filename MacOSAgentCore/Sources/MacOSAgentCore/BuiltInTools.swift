import Foundation

// MARK: - Read Local File Lines (Read-Only)

public struct ReadFileLinesTool: AgentTool {
    public let name = "read_file_lines"
    public let description = "Reads a specific line range from a local UTF-8 text file."
    public let riskLevel: ToolRiskLevel = .readOnly
    public let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "path": { "type": "string", "description": "Absolute path to the local file" },
        "start_line": { "type": "integer", "description": "1-based starting line number" },
        "end_line": { "type": "integer", "description": "1-based inclusive ending line number" }
      },
      "required": ["path"]
    }
    """

    private let maxLinesPerRead: Int

    public init(maxLinesPerRead: Int = 200) {
        self.maxLinesPerRead = maxLinesPerRead
    }

    private struct Args: Decodable {
        let path: String
        let start_line: Int?
        let end_line: Int?
    }

    public func execute(argumentsJSON: String) async throws -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONDecoder().decode(Args.self, from: data) else {
            throw AgentToolError.invalidArguments("Expected JSON with 'path'.")
        }

        let expandedPath = (args.path as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expandedPath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw AgentToolError.executionFailed("File not found at \(fileURL.path)")
        }

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines)
        guard !lines.isEmpty else { return "(empty file)" }

        let start = max(1, args.start_line ?? 1)
        let requestedEnd = args.end_line ?? (start + maxLinesPerRead - 1)
        let end = min(lines.count, min(requestedEnd, start + maxLinesPerRead - 1))
        guard start <= end else {
            return "(line range \(start)-\(end) out of bounds; file has \(lines.count) lines)"
        }

        let slice = (start...end).map { idx in
            "\(idx): \(lines[idx - 1])"
        }
        return slice.joined(separator: "\n")
    }
}

// MARK: - Fetch Webpage Text (Read-Only)

public struct FetchWebpageTool: AgentTool {
    public let name = "fetch_webpage"
    public let description = "Fetches plain text content from an HTTP or HTTPS URL."
    public let riskLevel: ToolRiskLevel = .readOnly
    public let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "url": { "type": "string", "description": "HTTP or HTTPS URL to fetch" }
      },
      "required": ["url"]
    }
    """

    private let maxChars: Int
    private let session: URLSession

    public init(maxChars: Int = 8_000, session: URLSession = .shared) {
        self.maxChars = maxChars
        self.session = session
    }

    private struct Args: Decodable {
        let url: String
    }

    public func execute(argumentsJSON: String) async throws -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let args = try? JSONDecoder().decode(Args.self, from: data),
              let url = URL(string: args.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw AgentToolError.invalidArguments("Expected a valid http/https URL.")
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("MacOSAgent/1.0", forHTTPHeaderField: "User-Agent")

        let (bodyData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AgentToolError.executionFailed("HTTP \(code) fetching \(args.url)")
        }

        let raw = String(decoding: bodyData, as: UTF8.self)
        let stripped = stripHTMLTags(raw)
        if stripped.count > maxChars {
            return String(stripped.prefix(maxChars)) + "\n...[truncated]"
        }
        return stripped
    }

    private func stripHTMLTags(_ html: String) -> String {
        let withoutScripts = html.replacingOccurrences(
            of: #"<(script|style)[^>]*>[\s\S]*?</\1>"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
        let withoutTags = withoutScripts.replacingOccurrences(
            of: #"<[^>]+>"#,
            with: " ",
            options: .regularExpression
        )
        return withoutTags
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
