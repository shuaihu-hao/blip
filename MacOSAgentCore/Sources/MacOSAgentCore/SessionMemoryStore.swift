import Foundation
import NaturalLanguage

/// Compact summary of a completed selection turn used for cross-session recall.
public struct SessionDigest: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let groupKey: String
    public let sourceAppBundleID: String
    public let sourceAppName: String
    public let windowTitle: String?
    public let sourceURL: String?
    public let selectedSnippet: String
    public let userRequest: String
    public let answerSummary: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        groupKey: String,
        sourceAppBundleID: String,
        sourceAppName: String,
        windowTitle: String? = nil,
        sourceURL: String? = nil,
        selectedSnippet: String,
        userRequest: String,
        answerSummary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.groupKey = groupKey
        self.sourceAppBundleID = sourceAppBundleID
        self.sourceAppName = sourceAppName
        self.windowTitle = windowTitle
        self.sourceURL = sourceURL
        self.selectedSnippet = Self.compact(selectedSnippet, maxChars: 80)
        self.userRequest = Self.compact(userRequest, maxChars: 60)
        self.answerSummary = Self.compact(answerSummary, maxChars: 140)
    }

    public static func makeGroupKey(for context: SelectionContext) -> String {
        if let rawURL = context.sourceURL,
           let url = URL(string: rawURL),
           let host = url.host {
            return "url:\(host)\(url.path)"
        }
        if let title = context.windowTitle, !title.isEmpty {
            return "win:\(context.sourceAppBundleID.lowercased())|\(title)"
        }
        return "app:\(context.sourceAppBundleID.lowercased())"
    }

    private static func compact(_ text: String, maxChars: Int) -> String {
        let singleLine = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > maxChars else { return singleLine }
        return String(singleLine.prefix(maxChars)) + "…"
    }
}

/// Hybrid cross-session memory combining context/time proximity, NLTokenizer lexical overlap,
/// and best-effort local NLEmbedding semantic similarity.
public actor SessionMemoryStore {
    private var digests: [SessionDigest] = []
    private let storageURL: URL?
    private let maxStoredDigests: Int

    public init(storageURL: URL? = nil, maxStoredDigests: Int = 200) {
        self.storageURL = storageURL
        self.maxStoredDigests = maxStoredDigests
        if let storageURL,
           let data = try? Data(contentsOf: storageURL),
           let loaded = try? JSONDecoder().decode([SessionDigest].self, from: data) {
            self.digests = loaded
        }
    }

    public static func defaultStorageURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("MacOSAgent", isDirectory: true)
            .appendingPathComponent("sessions.json")
    }

    public func record(
        context: SelectionContext,
        userRequest: String,
        answer: String,
        timestamp: Date = Date()
    ) {
        let trimmedAnswer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAnswer.isEmpty else { return }

        let digest = SessionDigest(
            timestamp: timestamp,
            groupKey: SessionDigest.makeGroupKey(for: context),
            sourceAppBundleID: context.sourceAppBundleID,
            sourceAppName: context.sourceAppName,
            windowTitle: context.windowTitle,
            sourceURL: context.sourceURL,
            selectedSnippet: context.selectedText,
            userRequest: userRequest,
            answerSummary: trimmedAnswer
        )
        record(digest)
    }

    public func record(_ digest: SessionDigest) {
        digests.append(digest)
        if digests.count > maxStoredDigests {
            digests.removeFirst(digests.count - maxStoredDigests)
        }
        persist()
    }

    public func clearAll() {
        digests.removeAll()
        persist()
    }

    public func count() -> Int {
        digests.count
    }

    /// Retrieves top related past sessions using hybrid scoring with an anti-pollution threshold.
    public func retrieveRelated(
        for context: SelectionContext,
        userRequest: String = "",
        limit: Int = 3,
        now: Date = Date()
    ) -> [SessionDigest] {
        guard !digests.isEmpty, limit > 0 else { return [] }

        let currentGroupKey = SessionDigest.makeGroupKey(for: context)
        // Prefer selectedText as the matching subject so generic actions like "解释"/"总结" don't cause false matches.
        let trimmedSelection = context.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryText = trimmedSelection.isEmpty ? userRequest.trimmingCharacters(in: .whitespacesAndNewlines) : trimmedSelection
        let queryTokens = Self.extractTokens(from: queryText)

        var scored: [(digest: SessionDigest, score: Double)] = []

        for digest in digests {
            let ageSeconds = max(0, now.timeIntervalSince(digest.timestamp))

            // 1. Context match (same window/URL = 1.0, same app = 0.6, different = 0.0)
            let contextScore: Double
            if digest.groupKey == currentGroupKey {
                contextScore = 1.0
            } else if digest.sourceAppBundleID.lowercased() == context.sourceAppBundleID.lowercased() {
                contextScore = 0.6
            } else {
                contextScore = 0.0
            }

            // 2. Time decay (strong within 5 min, decays over ~30 min)
            let timeScore = exp(-ageSeconds / 1800.0)

            // 3. Content similarity (lexical overlap + high-confidence local NLEmbedding)
            let candidateText = "\(digest.selectedSnippet) \(digest.answerSummary)"
            let lexicalSim = Self.lexicalSimilarity(queryTokens: queryTokens, candidateText: candidateText)
            let semanticSim = Self.localSemanticSimilarity(queryText, candidateText)
            let contentSim = max(lexicalSim, semanticSim)

            // Hard anti-pollution gate:
            // Must either have meaningful content similarity OR be recent (< 15 min) in the same app/window.
            let isRecentSameContext = contextScore >= 0.6 && ageSeconds <= 900
            guard contentSim >= 0.25 || isRecentSameContext else { continue }

            let totalScore = 0.45 * contentSim + 0.35 * timeScore + 0.20 * contextScore
            if totalScore >= 0.30 {
                scored.append((digest, totalScore))
            }
        }

        return scored
            .sorted { lhs, rhs in
                if abs(lhs.score - rhs.score) > 0.001 {
                    return lhs.score > rhs.score
                }
                return lhs.digest.timestamp > rhs.digest.timestamp
            }
            .prefix(limit)
            .map(\.digest)
    }

    // MARK: - Persistence

    private func persist() {
        guard let storageURL else { return }
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(digests) else { return }
        try? data.write(to: storageURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }

    // MARK: - Lexical & Local Semantic Similarity

    internal static func extractTokens(from text: String) -> Set<String> {
        let lower = text.lowercased()
        var tokens = Set<String>()

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = lower
        tokenizer.enumerateTokens(in: lower.startIndex..<lower.endIndex) { range, _ in
            let word = String(lower[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if word.count >= 2 {
                tokens.insert(word)
            }
            return true
        }

        // Add character bigrams for CJK or compound terms (e.g. "I-JEPA" <-> "JEPA")
        let scalars = Array(lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        if scalars.count >= 2 {
            for i in 0..<(scalars.count - 1) {
                let s1 = scalars[i]
                let s2 = scalars[i + 1]
                // Only add bigrams when at least one char is non-ASCII (CJK) to avoid noisy English bigrams
                if !s1.isASCII || !s2.isASCII {
                    tokens.insert(String(s1) + String(s2))
                }
            }
        }
        return tokens
    }

    private static func lexicalSimilarity(queryTokens: Set<String>, candidateText: String) -> Double {
        guard !queryTokens.isEmpty else { return 0 }
        let candidateTokens = extractTokens(from: candidateText)
        guard !candidateTokens.isEmpty else { return 0 }

        var matchCount = 0.0
        for q in queryTokens {
            if candidateTokens.contains(q) {
                matchCount += 1.0
            } else if q.count >= 3 && candidateTokens.contains(where: { $0.contains(q) || q.contains($0) }) {
                matchCount += 0.75
            }
        }
        // Recall-weighted overlap (short query matching inside a longer summary)
        return min(1.0, matchCount / Double(queryTokens.count))
    }

    private static func localSemanticSimilarity(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(a)
        let lang = recognizer.dominantLanguage ?? .english

        guard let embedding = NLEmbedding.sentenceEmbedding(for: lang) else { return 0 }
        let distance = embedding.distance(between: a, and: b, distanceType: .cosine)
        guard distance.isFinite else { return 0 }
        // Cosine distance in NLEmbedding is [0, 2]; require high semantic similarity (>= 0.72) to avoid noise.
        let similarity = max(0, min(1.0, 1.0 - (distance / 2.0)))
        return similarity >= 0.72 ? similarity : 0
    }
}
