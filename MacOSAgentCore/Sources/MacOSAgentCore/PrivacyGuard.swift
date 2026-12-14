import Foundation

public enum ContextAccessLevel: String, Codable, Sendable {
    case blocked
    case selectionOnly
    case fullContext
}

public struct PrivacyRule: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let bundleID: String
    public var accessLevel: ContextAccessLevel
    public var enablePIIRedaction: Bool

    public init(
        id: UUID = UUID(),
        bundleID: String,
        accessLevel: ContextAccessLevel,
        enablePIIRedaction: Bool = true
    ) {
        self.id = id
        self.bundleID = bundleID
        self.accessLevel = accessLevel
        self.enablePIIRedaction = enablePIIRedaction
    }
}

/// Enforces per-app privacy rules and redacts sensitive secrets locally before sending to any LLM.
public struct PrivacyGuard: Sendable {
    public static let defaultRules: [PrivacyRule] = [
        PrivacyRule(bundleID: "com.1password.1password", accessLevel: .blocked),
        PrivacyRule(bundleID: "com.agilebits.onepassword7", accessLevel: .blocked),
        PrivacyRule(bundleID: "com.bitwarden.desktop", accessLevel: .blocked),
        PrivacyRule(bundleID: "com.apple.keychainaccess", accessLevel: .blocked),
        PrivacyRule(bundleID: "com.apple.Passwords", accessLevel: .blocked),
        PrivacyRule(bundleID: "com.apple.Terminal", accessLevel: .selectionOnly),
        PrivacyRule(bundleID: "com.googlecode.iterm2", accessLevel: .selectionOnly)
    ]

    private let rulesByBundleID: [String: PrivacyRule]
    private let defaultPIIRedaction: Bool

    public init(rules: [PrivacyRule] = PrivacyGuard.defaultRules, defaultPIIRedaction: Bool = true) {
        var map: [String: PrivacyRule] = [:]
        for rule in rules {
            map[rule.bundleID.lowercased()] = rule
        }
        self.rulesByBundleID = map
        self.defaultPIIRedaction = defaultPIIRedaction
    }

    public func accessLevel(for bundleID: String) -> ContextAccessLevel {
        rulesByBundleID[bundleID.lowercased()]?.accessLevel ?? .fullContext
    }

    public func sanitize(_ context: SelectionContext) -> SelectionContext? {
        let rule = rulesByBundleID[context.sourceAppBundleID.lowercased()]
        let level = rule?.accessLevel ?? .fullContext
        guard level != .blocked else { return nil }

        let shouldRedact = rule?.enablePIIRedaction ?? defaultPIIRedaction
        let cleanSelected = shouldRedact ? redactPII(context.selectedText) : context.selectedText
        let cleanSurrounding: String? = switch level {
        case .fullContext:
            context.surroundingText.map { shouldRedact ? redactPII($0) : $0 }
        case .selectionOnly, .blocked:
            nil
        }

        return SelectionContext(
            id: context.id,
            capturedAt: context.capturedAt,
            selectedText: cleanSelected,
            surroundingText: cleanSurrounding,
            detectedType: context.detectedType,
            sourceAppBundleID: context.sourceAppBundleID,
            sourceAppName: context.sourceAppName,
            sourceAppPID: context.sourceAppPID,
            windowTitle: level == .fullContext ? context.windowTitle : nil,
            sourceURL: level == .fullContext ? context.sourceURL : nil,
            sourceFilePath: level == .fullContext ? context.sourceFilePath : nil,
            anchorRect: context.anchorRect,
            captureMethod: context.captureMethod
        )
    }

    public func redactPII(_ text: String) -> String {
        let patterns: [(String, String)] = [
            // OpenAI / Anthropic / GitHub / AWS style keys
            (#"\b(sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})\b"#, "[REDACTED_API_KEY]"),
            // Bearer tokens
            (#"(?i)\bBearer\s+[A-Za-z0-9\-._~+/]+=*"#, "Bearer [REDACTED_TOKEN]"),
            // Private key blocks
            (#"-----BEGIN [A-Z ]+PRIVATE KEY-----[\s\S]*?-----END [A-Z ]+PRIVATE KEY-----"#, "[REDACTED_PRIVATE_KEY]")
        ]

        var result = text
        for (pattern, replacement) in patterns {
            result = result.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: .regularExpression
            )
        }
        return result
    }
}
