import Foundation
import MacOSAgentCore
import os

// MARK: - Per-Provider Profiles

enum ModelProviderID: String, Codable, CaseIterable, Identifiable, Sendable {
    case openai
    case deepseek
    case ollama
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openai: return "OpenAI"
        case .deepseek: return "DeepSeek"
        case .ollama: return "本地 Ollama"
        case .custom: return "自定义"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openai: return "https://api.openai.com/v1"
        case .deepseek: return "https://api.deepseek.com/v1"
        case .ollama: return "http://127.0.0.1:11434/v1"
        case .custom: return "https://api.openai.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .openai: return "gpt-4o-mini"
        case .deepseek: return "deepseek-chat"
        case .ollama: return "qwen2.5:7b"
        case .custom: return "gpt-4o-mini"
        }
    }

    var requiresAPIKey: Bool {
        self != .ollama
    }
}

struct ProviderProfile: Codable, Equatable, Sendable {
    var baseURL: String
    var modelName: String
}

// MARK: - User-Only (0600) Credential Store (Per Provider)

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

    static func loadAllKeys() -> [String: String] {
        for url in [fileURL, legacyFileURL] {
            if let data = try? Data(contentsOf: url),
               let dict = try? JSONDecoder().decode([String: String].self, from: data) {
                return dict
            }
        }
        return [:]
    }

    static func save(apiKey: String, for provider: ModelProviderID) {
        var all = loadAllKeys()
        if apiKey.isEmpty {
            all.removeValue(forKey: provider.rawValue)
        } else {
            all[provider.rawValue] = apiKey
        }
        persist(all)
    }

    private static func persist(_ dict: [String: String]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

// MARK: - App Settings Store

@MainActor
@Observable
final class AppSettingsStore {
    static let shared = AppSettingsStore()

    private struct Snapshot: Sendable {
        var provider: ModelProviderID
        var baseURL: String
        var model: String
        var apiKey: String
    }

    private nonisolated let snapshotLock = OSAllocatedUnfairLock(initialState: Snapshot(
        provider: .openai,
        baseURL: ModelProviderID.openai.defaultBaseURL,
        model: ModelProviderID.openai.defaultModel,
        apiKey: ""
    ))

    private var profiles: [ModelProviderID: ProviderProfile] = [:]
    private var savedAPIKeys: [ModelProviderID: String] = [:]
    private var draftAPIKeys: [ModelProviderID: String] = [:]
    private var saveFeedbackTask: Task<Void, Never>?
    private var autoSaveTask: Task<Void, Never>?

    var activeProvider: ModelProviderID {
        didSet {
            UserDefaults.standard.set(activeProvider.rawValue, forKey: "agent.activeProvider")
            saveFeedbackTask?.cancel()
            saveFeedback = nil
            loadActiveProviderFields()
            syncSnapshot()
        }
    }

    var baseURLString: String = "" {
        didSet {
            guard !isLoadingFields else { return }
            profiles[activeProvider, default: ProviderProfile(
                baseURL: activeProvider.defaultBaseURL,
                modelName: activeProvider.defaultModel
            )].baseURL = baseURLString
            persistProfiles()
            syncSnapshot()
            showTemporarySaveFeedback("已自动保存 ✓")
        }
    }

    var modelName: String = "" {
        didSet {
            guard !isLoadingFields else { return }
            profiles[activeProvider, default: ProviderProfile(
                baseURL: activeProvider.defaultBaseURL,
                modelName: activeProvider.defaultModel
            )].modelName = modelName
            persistProfiles()
            syncSnapshot()
            showTemporarySaveFeedback("已自动保存 ✓")
        }
    }

    var apiKey: String = "" {
        didSet {
            guard !isLoadingFields else { return }
            draftAPIKeys[activeProvider] = apiKey
            syncSnapshot()
            scheduleAutoSaveAPIKey(for: activeProvider, value: apiKey)
        }
    }

    private var isLoadingFields = false
    var saveFeedback: String?

    var hasUnsavedAPIKey: Bool {
        guard activeProvider.requiresAPIKey else { return false }
        let current = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = savedAPIKeys[activeProvider] ?? ""
        return current != saved
    }

    func hasSavedKey(for provider: ModelProviderID) -> Bool {
        if !provider.requiresAPIKey { return true }
        return !(savedAPIKeys[provider] ?? "").isEmpty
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
        // 1. Load saved provider profiles into local dict first (required by @Observable init)
        var loadedProfiles: [ModelProviderID: ProviderProfile] = [:]
        if let data = UserDefaults.standard.data(forKey: "agent.providerProfiles"),
           let decoded = try? JSONDecoder().decode([String: ProviderProfile].self, from: data) {
            for (k, v) in decoded {
                if let id = ModelProviderID(rawValue: k) {
                    loadedProfiles[id] = v
                }
            }
        }
        for id in ModelProviderID.allCases where loadedProfiles[id] == nil {
            loadedProfiles[id] = ProviderProfile(baseURL: id.defaultBaseURL, modelName: id.defaultModel)
        }

        // 2. Determine initial active provider
        let savedProviderRaw = UserDefaults.standard.string(forKey: "agent.activeProvider")
        let legacyBaseURL = UserDefaults.standard.string(forKey: "agent.baseURL")
        let legacyModel = UserDefaults.standard.string(forKey: "agent.modelName")

        let initialProvider: ModelProviderID
        if let savedProviderRaw, let parsed = ModelProviderID(rawValue: savedProviderRaw) {
            initialProvider = parsed
        } else if let legacyBaseURL {
            if legacyBaseURL.contains("deepseek") {
                initialProvider = .deepseek
            } else if legacyBaseURL.contains("11434") || legacyBaseURL.contains("localhost") || legacyBaseURL.contains("127.0.0.1") {
                initialProvider = .ollama
            } else if legacyBaseURL.contains("openai.com") {
                initialProvider = .openai
            } else {
                initialProvider = .custom
            }
            loadedProfiles[initialProvider] = ProviderProfile(
                baseURL: legacyBaseURL,
                modelName: legacyModel ?? initialProvider.defaultModel
            )
        } else {
            initialProvider = .openai
        }

        // 3. Load per-provider API keys into local dict
        var loadedKeys: [ModelProviderID: String] = [:]
        let rawKeys = CredentialStore.loadAllKeys()
        for id in ModelProviderID.allCases {
            if let key = rawKeys[id.rawValue], !key.isEmpty {
                loadedKeys[id] = key
            }
        }
        if loadedKeys[initialProvider] == nil,
           let legacyKey = rawKeys["llm_api_key"],
           !legacyKey.isEmpty,
           initialProvider.requiresAPIKey {
            loadedKeys[initialProvider] = legacyKey
            CredentialStore.save(apiKey: legacyKey, for: initialProvider)
        }

        // 4. Initialize all stored properties
        self.profiles = loadedProfiles
        self.savedAPIKeys = loadedKeys
        self.draftAPIKeys = loadedKeys
        self.activeProvider = initialProvider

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

        loadActiveProviderFields()
        syncSnapshot()
    }

    func selectProvider(_ provider: ModelProviderID) {
        guard activeProvider != provider else { return }
        activeProvider = provider
    }

    func saveAPIKey() {
        autoSaveTask?.cancel()
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        savedAPIKeys[activeProvider] = trimmed
        draftAPIKeys[activeProvider] = trimmed
        isLoadingFields = true
        apiKey = trimmed
        isLoadingFields = false
        CredentialStore.save(apiKey: trimmed, for: activeProvider)
        syncSnapshot()
        showTemporarySaveFeedback("已自动保存 ✓")
    }

    private func scheduleAutoSaveAPIKey(for provider: ModelProviderID, value: String) {
        autoSaveTask?.cancel()
        autoSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            self.savedAPIKeys[provider] = trimmed
            CredentialStore.save(apiKey: trimmed, for: provider)
            self.syncSnapshot()
            self.showTemporarySaveFeedback("已自动保存 ✓")
        }
    }

    /// Lightweight connectivity check against /models (or /chat/completions fallback) returning latency in ms.
    func testConnection() async -> Result<Int, Error> {
        let snap = snapshotLock.withLock { $0 }
        guard let baseURL = URL(string: snap.baseURL) else {
            return .failure(NSError(domain: "Blip", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 Base URL"]))
        }
        let isLocal = !snap.provider.requiresAPIKey || baseURL.host == "localhost" || baseURL.host == "127.0.0.1"
        if !isLocal && snap.apiKey.isEmpty {
            return .failure(NSError(domain: "Blip", code: -2, userInfo: [NSLocalizedDescriptionKey: "请先填写 API Key"]))
        }

        let start = Date()
        var request = URLRequest(url: baseURL.appendingPathComponent("models"))
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        if !snap.apiKey.isEmpty {
            request.setValue("Bearer \(snap.apiKey)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if (200..<300).contains(code) {
                return .success(ms)
            }
            return .failure(NSError(domain: "Blip", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"]))
        } catch {
            return .failure(error)
        }
    }

    func clearTransientFeedback() {
        saveFeedbackTask?.cancel()
        saveFeedback = nil
    }

    private func loadActiveProviderFields() {
        isLoadingFields = true
        let profile = profiles[activeProvider] ?? ProviderProfile(
            baseURL: activeProvider.defaultBaseURL,
            modelName: activeProvider.defaultModel
        )
        baseURLString = profile.baseURL
        modelName = profile.modelName
        apiKey = draftAPIKeys[activeProvider] ?? savedAPIKeys[activeProvider] ?? ""
        isLoadingFields = false
    }

    private func persistProfiles() {
        var raw: [String: ProviderProfile] = [:]
        for (id, profile) in profiles {
            raw[id.rawValue] = profile
        }
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: "agent.providerProfiles")
        }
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
        let snap = Snapshot(
            provider: activeProvider,
            baseURL: baseURLString,
            model: modelName,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        snapshotLock.withLock { $0 = snap }
    }

    nonisolated func buildProvider() -> (any LLMProvider)? {
        let snap = snapshotLock.withLock { $0 }
        guard let url = URL(string: snap.baseURL), !snap.model.isEmpty else { return nil }
        let isLocal = !snap.provider.requiresAPIKey || url.host == "localhost" || url.host == "127.0.0.1"
        guard isLocal || !snap.apiKey.isEmpty else { return nil }

        return OpenAICompatibleProvider(configuration: .init(
            baseURL: url,
            apiKey: snap.apiKey,
            model: snap.model
        ))
    }
}
