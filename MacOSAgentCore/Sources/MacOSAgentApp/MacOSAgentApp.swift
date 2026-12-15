import AppKit
import Foundation
import MacOSAgentCore
import SwiftUI

@main
struct MacOSAgentMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // Menu-bar only, no Dock icon, full-screen safe
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var triggerMenuItem: NSMenuItem?
    private let hotkeyManager = HotkeyManager()
    private let capture = AXContextCapture()
    private let registry = ToolRegistry(tools: [ReadFileLinesTool(), FetchWebpageTool()])
    private let memoryStore = SessionMemoryStore(storageURL: SessionMemoryStore.defaultStorageURL())
    private var floatingPanel: AgentFloatingPanel?
    private var panelViewModel: AgentPanelViewModel?
    private var settingsWindow: NSWindow?
    private var outsideClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupMenuBar()
        setupFloatingPanel()
        setupGlobalHotkey()
    }

    /// Registers standard macOS Edit menu shortcuts (Cmd+C/V/X/A/Z) required for TextField/SecureField.
    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager.unregister()
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.makeCustomMenuBarIcon()
        item.button?.image?.accessibilityDescription = "Blip"

        let menu = NSMenu()
        let triggerItem = NSMenuItem(
            title: "划词触发 (\(AppSettingsStore.shared.hotkeyCombo.displayLabel))",
            action: #selector(handleHotkeyTriggered),
            keyEquivalent: ""
        )
        self.triggerMenuItem = triggerItem
        menu.addItem(triggerItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "设置模型与 API Key...", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "检查辅助功能权限", action: #selector(checkAccessibilityPermission), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    /// Draws a crisp 18x18 template menu bar icon echoing the 3-bar + optical prism AppIcon silhouette.
    private static func makeCustomMenuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.setFill()

            // Top short reading bar
            NSBezierPath(roundedRect: NSRect(x: 1.5, y: 12.2, width: 8.0, height: 2.2), xRadius: 1.1, yRadius: 1.1).fill()

            // Middle highlighted long bar (slightly thicker & bold)
            NSBezierPath(roundedRect: NSRect(x: 1.5, y: 7.7, width: 14.5, height: 2.6), xRadius: 1.3, yRadius: 1.3).fill()

            // Bottom short reading bar
            NSBezierPath(roundedRect: NSRect(x: 1.5, y: 3.4, width: 6.2, height: 2.2), xRadius: 1.1, yRadius: 1.1).fill()

            // Crisp diagonal prism / cursor blade intersecting on the right
            let prism = NSBezierPath()
            prism.move(to: NSPoint(x: 14.2, y: 15.8))
            prism.line(to: NSPoint(x: 16.4, y: 15.8))
            prism.line(to: NSPoint(x: 12.1, y: 2.2))
            prism.line(to: NSPoint(x: 9.8, y: 2.2))
            prism.close()

            // Cut a clean subtle gap around the prism so it reads sharply at 18pt
            NSGraphicsContext.current?.compositingOperation = .clear
            prism.lineWidth = 1.6
            prism.stroke()

            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.labelColor.setFill()
            prism.fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Floating Panel & Hotkey

    private func setupFloatingPanel() {
        let settings = AppSettingsStore.shared
        let vm = AgentPanelViewModel(registry: registry, memoryStore: memoryStore) {
            settings.buildProvider()
        }
        let panel = AgentFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 340))
        panel.contentView = NSHostingView(rootView: AgentFloatingView(viewModel: vm))
        panel.onEscape = { [weak self] in
            self?.hideFloatingPanel()
        }
        vm.onClosePanel = { [weak self] in
            self?.hideFloatingPanel()
        }

        self.panelViewModel = vm
        self.floatingPanel = panel

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      let panel = self.floatingPanel,
                      panel.isVisible,
                      self.panelViewModel?.isPinned == false else { return }
                self.hideFloatingPanel()
            }
        }
    }

    private func setupGlobalHotkey() {
        let settings = AppSettingsStore.shared
        hotkeyManager.register(combo: settings.hotkeyCombo) { [weak self] in
            self?.handleHotkeyTriggered()
        }
        settings.onHotkeyChanged = { [weak self] newCombo in
            guard let self else { return }
            self.triggerMenuItem?.title = "划词触发 (\(newCombo.displayLabel))"
            self.hotkeyManager.register(combo: newCombo) { [weak self] in
                self?.handleHotkeyTriggered()
            }
        }
        settings.onRecordingStateChanged = { [weak self] isRecording in
            self?.hotkeyManager.isSuspended = isRecording
        }
    }

    @objc private func handleHotkeyTriggered() {
        print("[MacOSAgent] Hotkey triggered")
        fflush(stdout)
        Task {
            guard let context = await capture.captureCurrentSelection() else {
                print("[MacOSAgent] Capture skipped (blocked app or no frontmost app)")
                return
            }
            guard let panel = floatingPanel, let vm = panelViewModel else { return }
            vm.present(with: context)
            panel.positionNear(anchorRect: context.anchorRect)
            panel.orderFrontRegardless()
            panel.makeKey()
        }
    }

    private func hideFloatingPanel() {
        panelViewModel?.cancelCurrentStream()
        floatingPanel?.orderOut(nil)
    }

    // MARK: - Settings & Permissions

    @objc private func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 495),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Blip 设置"
            window.center()
            window.contentView = NSHostingView(rootView: SettingsView(
                settings: AppSettingsStore.shared,
                memoryStore: memoryStore
            ))
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        AppSettingsStore.shared.clearTransientFeedback()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func checkAccessibilityPermission() {
        if PermissionManager.shared.isAccessibilityGranted {
            let alert = NSAlert()
            alert.messageText = "辅助功能权限已开启"
            alert.informativeText = "支持跨应用上下文抓取、精准定位和自动回填。"
            alert.runModal()
        } else {
            PermissionManager.shared.requestAccessibilityPrompt()
            PermissionManager.shared.openAccessibilitySettings()
        }
    }
}

// MARK: - Settings View

// MARK: - 3-Tab Zero-Scroll Settings View

private enum SettingsTab: String, CaseIterable, Identifiable {
    case model
    case prefs
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .model: return "模型"
        case .prefs: return "偏好与提示词"
        case .system: return "权限"
        }
    }

    var iconName: String {
        switch self {
        case .model: return "sparkles"
        case .prefs: return "slider.horizontal.3"
        case .system: return "shield"
        }
    }
}

private struct SettingsView: View {
    @Bindable var settings: AppSettingsStore
    let memoryStore: SessionMemoryStore

    @State private var selectedTab: SettingsTab = .model
    @State private var showPlainKey = false
    @State private var showAdvancedURL = false
    @State private var isTestingConnection = false
    @State private var connectionMessage: String?
    @State private var connectionSucceeded = false
    @State private var isAccessibilityGranted = PermissionManager.shared.isAccessibilityGranted
    @State private var memoryCount: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            // Top 3-Tab Segmented Navigation
            HStack(spacing: 4) {
                ForEach(SettingsTab.allCases) { tab in
                    SettingsTabButton(
                        title: tab.title,
                        iconName: tab.iconName,
                        isSelected: selectedTab == tab
                    ) {
                        selectedTab = tab
                    }
                }
            }
            .padding(4)
            .background(Color.secondary.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()

            // Active Tab Content (Zero-Scroll Fixed Canvas)
            Group {
                switch selectedTab {
                case .model:
                    modelTabView
                case .prefs:
                    prefsTabView
                case .system:
                    systemTabView
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 560, height: 495)
        .onAppear {
            settings.clearTransientFeedback()
            showAdvancedURL = (settings.activeProvider == .custom)
            refreshSystemState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSystemState()
        }
    }

    // MARK: - Tab 1: Model

    private var modelTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("选择服务商（配置与 Key 各自独立）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if let feedback = settings.saveFeedback {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }
            }

            // 4 Provider Cards
            HStack(spacing: 8) {
                ForEach(ModelProviderID.allCases) { provider in
                    ProviderCardButton(
                        title: provider.displayName,
                        statusText: statusLabel(for: provider),
                        isReady: settings.hasSavedKey(for: provider) && provider.requiresAPIKey,
                        isSelected: settings.activeProvider == provider
                    ) {
                        settings.selectProvider(provider)
                        showAdvancedURL = (provider == .custom)
                        connectionMessage = nil
                    }
                }
            }

            // Unified Left-Aligned Inputs Card
            VStack(alignment: .leading, spacing: 12) {
                if settings.activeProvider.requiresAPIKey {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("API Key")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text("仅存于本机 0600 私有文件")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 6) {
                            Group {
                                if showPlainKey {
                                    TextField("sk-...", text: $settings.apiKey)
                                } else {
                                    SecureField("sk-...", text: $settings.apiKey)
                                }
                            }
                            .textFieldStyle(.plain)
                            .font(.system(.callout, design: .monospaced))

                            Button {
                                showPlainKey.toggle()
                            } label: {
                                Image(systemName: showPlainKey ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(showPlainKey ? "隐藏" : "显示明文")

                            Button("粘贴") {
                                if let text = NSPasteboard.general.string(forType: .string) {
                                    settings.apiKey = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                    settings.saveAPIKey()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.shield")
                            .foregroundStyle(.secondary)
                        Text("本地 Ollama 无需 API Key，确保本机 ollama serve 正在运行即可。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Model 名称")
                        .font(.caption.weight(.medium))
                    TextField(settings.activeProvider.defaultModel, text: $settings.modelName)
                        .textFieldStyle(.plain)
                        .font(.system(.callout, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                }

                // Collapsible Advanced Base URL
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showAdvancedURL.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showAdvancedURL ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold))
                            Text("高级：自定义接口地址（Base URL）")
                                .font(.caption)
                        }
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showAdvancedURL {
                        TextField(settings.activeProvider.defaultBaseURL, text: $settings.baseURLString)
                            .textFieldStyle(.plain)
                            .font(.system(.callout, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                            )
                    }
                }
            }
            .padding(14)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            Spacer(minLength: 0)

            // Footer: Auto-save status + Connectivity Test
            HStack {
                if let msg = connectionMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(connectionSucceeded ? .green : .red)
                } else {
                    Text("修改后自动保存，切换服务商互不覆盖")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(isTestingConnection ? "测试中..." : "测试连通性") {
                    runConnectionTest()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTestingConnection)
            }
        }
    }

    // MARK: - Tab 2: Preferences & System Prompt

    private var prefsTabView: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Card 1: Hotkey
            HotkeyRecorderRow(
                combo: $settings.hotkeyCombo,
                onRecordingChanged: { recording in
                    settings.onRecordingStateChanged?(recording)
                }
            )
            .padding(13)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            // Card 2: Response Style + Spacious Multi-line Prompt
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("回答风格")
                            .font(.callout.weight(.medium))
                        Text(styleSubtitle(settings.responseStyle))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $settings.responseStyle) {
                        ForEach(ResponseStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 200)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("自定义系统提示词（可选）")
                            .font(.caption.weight(.medium))
                        Spacer()
                        if !settings.customSystemPrompt.isEmpty {
                            Text("\(settings.customSystemPrompt.count) 字")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Button("清空") {
                                settings.customSystemPrompt = ""
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        } else {
                            Text("支持多行规则，追加在全局指令之后")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    ZStack(alignment: .topLeading) {
                        if settings.customSystemPrompt.isEmpty {
                            Text("例如：\n1. 始终用中文回答，保留英文专业术语\n2. 代码片段优先给出复杂度和边界风险")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 7)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $settings.customSystemPrompt)
                            .font(.callout)
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 4)
                    }
                    .frame(height: 82)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                }
            }
            .padding(13)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            // Card 3: Multi-session Memory (Two unambiguous rows)
            VStack(spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("多会话智能关联")
                            .font(.callout.weight(.medium))
                        Text("划词时自动结合近期相似的历史摘要")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.enableSessionMemory)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                Divider()

                HStack {
                    Text("本地已存 \(memoryCount) 条历史记忆")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清空记忆") {
                        Task {
                            await memoryStore.clearAll()
                            memoryCount = 0
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(memoryCount == 0)
                }
            }
            .padding(13)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    // MARK: - Tab 3: Permissions & About

    private var systemTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isAccessibilityGranted ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(isAccessibilityGranted ? "辅助功能权限：已授权" : "辅助功能权限：未授权")
                            .font(.callout.weight(.semibold))
                    }
                    Text("用于跨应用读取选中文本与选区坐标。切回设置窗口时自动检测，无需手动刷新。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("打开系统设置") {
                    PermissionManager.shared.openAccessibilitySettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(14)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .frame(width: 40, height: 40)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                        )
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Blip v1.1.0")
                        .font(.callout.weight(.semibold))
                    Text("选中文字，闪现一下，秒答即收")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("GitHub 主页") {
                    if let url = URL(string: "https://github.com/shuaihu-hao/blip") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(14)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            Spacer(minLength: 0)
        }
    }

    // MARK: - Helpers

    private func statusLabel(for provider: ModelProviderID) -> String {
        if !provider.requiresAPIKey { return "免 Key" }
        return settings.hasSavedKey(for: provider) ? "已配置" : "未配置"
    }

    private func styleSubtitle(_ style: ResponseStyle) -> String {
        switch style {
        case .concise: return "直奔核心、无客套，解释 ≤120 字"
        case .balanced: return "结构清晰、重点突出、篇幅适中"
        case .detailed: return "详尽系统讲解，必要时附带示例"
        }
    }

    private func refreshSystemState() {
        isAccessibilityGranted = PermissionManager.shared.isAccessibilityGranted
        Task {
            memoryCount = await memoryStore.count()
        }
    }

    private func runConnectionTest() {
        isTestingConnection = true
        connectionMessage = "正在测试连通性..."
        connectionSucceeded = false
        Task {
            let result = await settings.testConnection()
            isTestingConnection = false
            switch result {
            case .success(let ms):
                connectionSucceeded = true
                connectionMessage = "✓ 连接成功（延迟 \(ms)ms）"
            case .failure(let error):
                connectionSucceeded = false
                connectionMessage = "连接失败：\(error.localizedDescription)"
            }
        }
    }
}

private struct SettingsTabButton: View {
    let title: String
    let iconName: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: iconName)
                    .font(.caption.weight(.medium))
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                isSelected
                    ? Color(nsColor: .controlBackgroundColor)
                    : (isHovering ? Color.primary.opacity(0.05) : Color.clear)
            )
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .shadow(color: isSelected ? Color.black.opacity(0.08) : .clear, radius: 2, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct ProviderCardButton: View {
    let title: String
    let statusText: String
    let isReady: Bool
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(isReady ? Color.green : Color.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.14)
                    : (isHovering ? Color.primary.opacity(0.05) : Color.secondary.opacity(0.06))
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.10),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Custom Hotkey Recorder Control

private struct HotkeyRecorderRow: View {
    @Binding var combo: HotkeyCombo
    var onRecordingChanged: (Bool) -> Void

    @State private var isRecording = false
    @State private var hintText: String?
    @State private var isHintError = false
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("当前快捷键")
                Spacer()
                Text(combo.displayLabel)
                    .font(.system(.body, design: .monospaced).weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    )
            }

            HStack(spacing: 8) {
                if isRecording {
                    HStack(spacing: 5) {
                        Image(systemName: "record.circle.fill")
                            .foregroundStyle(.red)
                        Text("请直接按下新组合键（需含 ⌘/⌥/⌃，按 ESC 取消）")
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    Spacer()
                    Button("取消") {
                        stopRecording()
                    }
                    .controlSize(.small)
                } else {
                    Text(hintText ?? "支持自定义任意包含 ⌘ / ⌥ / ⌃ 的组合键")
                        .font(.caption)
                        .foregroundStyle(hintText == nil ? Color.secondary : (isHintError ? Color.orange : Color.green))
                    Spacer()
                    Button("重新录制") {
                        startRecording()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("恢复默认") {
                        stopRecording()
                        combo = .defaultCombo
                        isHintError = false
                        hintText = "已恢复默认 \(HotkeyCombo.defaultCombo.displayLabel)"
                    }
                    .controlSize(.small)
                }
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        isRecording = true
        hintText = nil
        isHintError = false
        onRecordingChanged(true)

        let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let requiredBaseMask: NSEvent.ModifierFlags = [.command, .option, .control]

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Escape cancels recording
            if event.keyCode == 53 {
                stopRecording()
                return nil
            }

            let flags = event.modifierFlags.intersection(relevantMask)
            // Require at least one of Command / Option / Control so normal typing (e.g. Shift+A) isn't captured
            guard !flags.intersection(requiredBaseMask).isEmpty else {
                isHintError = true
                hintText = "请至少包含 ⌘ / ⌥ / ⌃ 中的一个修饰键"
                return nil
            }

            let recorded = HotkeyCombo(keyCode: event.keyCode, cocoaModifiers: flags)
            combo = recorded
            isHintError = false
            hintText = "已更新为 \(recorded.displayLabel) ✓"
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        onRecordingChanged(false)
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}
