import Foundation
import MacOSAgentCore
import os

/// Stores API credentials in a user-only (0600) Application Support file so ad-hoc signed builds
/// never trigger repeated macOS Login Keychain password prompts across upgrades.
enum CredentialStore {
    private static var fileURL: URL {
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
        guard let data = try? Data(contentsOf: fileURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data),
              let key = dict["llm_api_key"],
              !key.isEmpty else {
            return nil
        }
        return key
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
            syncSnapshot()
        }
    }
    var saveFeedback: String?
    var hotkeyCombo: HotkeyCombo {
        didSet {
            if let data = try? JSONEncoder().encode(hotkeyCombo) {
                UserDefaults.standard.set(data, forKey: "agent.hotkeyCombo")
            }
            onHotkeyChanged?(hotkeyCombo)
        }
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
        self.apiKey = CredentialStore.loadAPIKey()
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
            ?? ""
        syncSnapshot()
    }

    func saveAPIKey() {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        apiKey = trimmed
        CredentialStore.save(apiKey: trimmed)
        syncSnapshot()
        saveFeedback = "已安全保存 ✓"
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
