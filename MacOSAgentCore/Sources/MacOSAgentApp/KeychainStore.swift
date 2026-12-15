import Foundation
import MacOSAgentCore
import os

/// Stores API credentials in a user-only (0600) Application Support file so ad-hoc signed builds
/// never trigger repeated macOS Login Keychain password prompts across upgrades.
enum CredentialStore {
    private static var fileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("Blip", isDirectory: true)
            .appendingPathComponent("credentials.json")
    }

    private static var legacyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("MacOSAgent", isDirectory: true)
            .appendingPathComponent("credentials.json")
    }

    static func save(apiKey: String) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = ["llm_api_key": apiKey]
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    static func loadAPIKey() -> String? {
        for url in [fileURL, legacyFileURL] {
            if let data = try? Data(contentsOf: url),
               let dict = try? JSONDecoder().decode([String: String].self, from: data),
               let key = dict["llm_api_key"],
               !key.isEmpty {
                return key
            }
        }
        return nil
    }
}

@MainActor
@Observable
final class AppSettingsStore {
    static let shared = AppSettingsStore()

    private struct Snapshot: Sendable {
        var baseURL: String
        var model: String
        var apiKey: String
    }

    private nonisolated let snapshotLock = OSAllocatedUnfairLock(initialState: Snapshot(
        baseURL: "https://api.openai.com/v1",
        model: "gpt-4o-mini",
        apiKey: ""
    ))

    var baseURLString: String {
        didSet {
            UserDefaults.standard.set(baseURLString, forKey: "agent.baseURL")
            syncSnapshot()
        }
    }
    var modelName: String {
        didSet {
            UserDefaults.standard.set(modelName, forKey: "agent.modelName")
            syncSnapshot()
        }
    }
    var apiKey: String = "" {
        didSet {
            if apiKey != savedAPIKey {
                saveFeedbackTask?.cancel()
                saveFeedback = nil
            }
            syncSnapshot()
        }
    }
    private var savedAPIKey: String = ""
    private var saveFeedbackTask: Task<Void, Never>?
    var saveFeedback: String?

    var hasUnsavedAPIKey: Bool {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines) != savedAPIKey
    }
    var hotkeyCombo: HotkeyCombo {
        didSet {
            if let data = try? JSONEncoder().encode(hotkeyCombo) {
                UserDefaults.standard.set(data, forKey: "agent.hotkeyCombo")
            }
            onHotkeyChanged?(hotkeyCombo)
        }
    }
    var responseStyle: ResponseStyle {
        didSet { UserDefaults.standard.set(responseStyle.rawValue, forKey: "agent.responseStyle") }
    }
    var customSystemPrompt: String {
        didSet { UserDefaults.standard.set(customSystemPrompt, forKey: "agent.customSystemPrompt") }
    }
    var enableSessionMemory: Bool {
        didSet { UserDefaults.standard.set(enableSessionMemory, forKey: "agent.enableSessionMemory") }
    }
    var onHotkeyChanged: ((HotkeyCombo) -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?

    private init() {
        self.baseURLString = UserDefaults.standard.string(forKey: "agent.baseURL") ?? "https://api.openai.com/v1"
        self.modelName = UserDefaults.standard.string(forKey: "agent.modelName") ?? "gpt-4o-mini"
        if let data = UserDefaults.standard.data(forKey: "agent.hotkeyCombo"),
           let decoded = try? JSONDecoder().decode(HotkeyCombo.self, from: data) {
            self.hotkeyCombo = decoded
        } else {
            self.hotkeyCombo = .defaultCombo
        }
        let savedStyle = UserDefaults.standard.string(forKey: "agent.responseStyle")
        self.responseStyle = savedStyle.flatMap(ResponseStyle.init(rawValue:)) ?? .concise
        self.customSystemPrompt = UserDefaults.standard.string(forKey: "agent.customSystemPrompt") ?? ""
        if UserDefaults.standard.object(forKey: "agent.enableSessionMemory") == nil {
            self.enableSessionMemory = true
        } else {
            self.enableSessionMemory = UserDefaults.standard.bool(forKey: "agent.enableSessionMemory")
        }
        let loadedKey = CredentialStore.loadAPIKey()
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
            ?? ""
        self.savedAPIKey = loadedKey
        self.apiKey = loadedKey
        syncSnapshot()
    }

    func saveAPIKey() {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        savedAPIKey = trimmed
        apiKey = trimmed
        CredentialStore.save(apiKey: trimmed)
        syncSnapshot()
        showTemporarySaveFeedback("已安全保存 ✓")
    }

    func clearTransientFeedback() {
        saveFeedbackTask?.cancel()
        saveFeedback = nil
    }

    private func showTemporarySaveFeedback(_ message: String) {
        saveFeedbackTask?.cancel()
        saveFeedback = message
        saveFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.saveFeedback = nil
        }
    }

    private func syncSnapshot() {
        let snap = Snapshot(baseURL: baseURLString, model: modelName, apiKey: apiKey)
        snapshotLock.withLock { $0 = snap }
    }

    nonisolated func buildProvider() -> (any LLMProvider)? {
        let snap = snapshotLock.withLock { $0 }
        guard let url = URL(string: snap.baseURL), !snap.model.isEmpty else { return nil }
        let isLocal = url.host == "localhost" || url.host == "127.0.0.1"
        guard isLocal || !snap.apiKey.isEmpty else { return nil }

        return OpenAICompatibleProvider(configuration: .init(
            baseURL: url,
            apiKey: snap.apiKey,
            model: snap.model
        ))
    }
}
