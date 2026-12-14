import Foundation
import MacOSAgentCore
import Security

enum KeychainStore {
    private static let service = "com.macosagent.credentials"

    static func save(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        guard !value.isEmpty else { return }
        var insert = query
        insert[kSecValueData as String] = data
        SecItemAdd(insert as CFDictionary, nil)
    }

    static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

@MainActor
@Observable
final class AppSettingsStore {
    static let shared = AppSettingsStore()

    var baseURLString: String {
        didSet { UserDefaults.standard.set(baseURLString, forKey: "agent.baseURL") }
    }
    var modelName: String {
        didSet { UserDefaults.standard.set(modelName, forKey: "agent.modelName") }
    }
    var apiKey: String = ""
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
        self.apiKey = KeychainStore.load(account: "llm_api_key")
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
            ?? ""
    }

    func saveAPIKey() {
        KeychainStore.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: "llm_api_key")
        saveFeedback = "已保存至 Keychain ✓"
    }

    nonisolated func makeProviderSnapshot() -> (baseURL: String, model: String, apiKey: String) {
        let baseURL = UserDefaults.standard.string(forKey: "agent.baseURL") ?? "https://api.openai.com/v1"
        let model = UserDefaults.standard.string(forKey: "agent.modelName") ?? "gpt-4o-mini"
        let key = KeychainStore.load(account: "llm_api_key")
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
            ?? ""
        return (baseURL, model, key)
    }

    nonisolated func buildProvider() -> (any LLMProvider)? {
        let snap = makeProviderSnapshot()
        guard let url = URL(string: snap.baseURL), !snap.model.isEmpty else { return nil }
        // Local Ollama/MLX endpoints do not require an API key; cloud endpoints do.
        let isLocal = url.host == "localhost" || url.host == "127.0.0.1"
        guard isLocal || !snap.apiKey.isEmpty else { return nil }

        return OpenAICompatibleProvider(configuration: .init(
            baseURL: url,
            apiKey: snap.apiKey,
            model: snap.model
        ))
    }
}
