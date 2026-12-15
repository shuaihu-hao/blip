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
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 690),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.minSize = NSSize(width: 520, height: 620)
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

private struct SettingsView: View {
    @Bindable var settings: AppSettingsStore
    let memoryStore: SessionMemoryStore
    @State private var showPlainKey = false
    @State private var isAccessibilityGranted = PermissionManager.shared.isAccessibilityGranted
    @State private var memoryCount: Int = 0

    var body: some View {
        Form {
            Section("模型服务商（各自独立保存配置与 API Key）") {
                HStack(spacing: 8) {
                    ForEach(ModelProviderID.allCases) { provider in
                        ProviderPillButton(
                            title: provider.displayName,
                            isSelected: settings.activeProvider == provider,
                            isConfigured: settings.hasSavedKey(for: provider)
                        ) {
                            settings.selectProvider(provider)
                        }
                    }
                }
                .padding(.vertical, 2)

                TextField("Base URL", text: $settings.baseURLString, prompt: Text(settings.activeProvider.defaultBaseURL))
                TextField("Model 名称", text: $settings.modelName, prompt: Text(settings.activeProvider.defaultModel))

                if settings.activeProvider.requiresAPIKey {
                    HStack(spacing: 8) {
                        if showPlainKey {
                            TextField("API Key", text: $settings.apiKey, prompt: Text("sk-..."))
                        } else {
                            SecureField("API Key", text: $settings.apiKey, prompt: Text("sk-..."))
                        }

                        Button {
                            showPlainKey.toggle()
                        } label: {
                            Image(systemName: showPlainKey ? "eye.slash" : "eye")
                                .frame(width: 24, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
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

                    HStack {
                        if let feedback = settings.saveFeedback {
                            Label(feedback, systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else if settings.hasUnsavedAPIKey {
                            Label("有未保存的修改", systemImage: "exclamationmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else if settings.hasSavedKey(for: settings.activeProvider) {
                            Text("当前使用 \(settings.activeProvider.displayName) 独立凭证")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("保存 API Key") {
                            settings.saveAPIKey()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!settings.hasUnsavedAPIKey && settings.hasSavedKey(for: settings.activeProvider))
                    }
                } else {
                    Label("本地 Ollama 无需 API Key，确保本机 Ollama 服务已启动即可", systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("触发快捷键") {
                HotkeyRecorderRow(
                    combo: $settings.hotkeyCombo,
                    onRecordingChanged: { recording in
                        settings.onRecordingStateChanged?(recording)
                    }
                )
            }

            Section("输出风格与多会话关联") {
                Picker("回答风格", selection: $settings.responseStyle) {
                    ForEach(ResponseStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("自定义系统提示词（可选，支持多行）")
                        Spacer()
                        if !settings.customSystemPrompt.isEmpty {
                            Text("\(settings.customSystemPrompt.count) 字")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("清空") {
                                settings.customSystemPrompt = ""
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }

                    ZStack(alignment: .topLeading) {
                        if settings.customSystemPrompt.isEmpty {
                            Text("例如：\n1. 始终用中文回答，保留英文专业术语\n2. 遇到代码优先给出时间复杂度和边界风险")
                                .font(.callout)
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
                    .frame(minHeight: 76, maxHeight: 110)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                }

                HStack {
                    Toggle("自动关联相似历史会话（已存 \(memoryCount) 条）", isOn: $settings.enableSessionMemory)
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

            Section("系统权限") {
                HStack(spacing: 8) {
                    Label(
                        isAccessibilityGranted ? "辅助功能：已授权" : "辅助功能：未授权",
                        systemImage: isAccessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(isAccessibilityGranted ? .green : .orange)
                    Spacer()
                    Button("刷新状态") {
                        isAccessibilityGranted = PermissionManager.shared.isAccessibilityGranted
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("打开系统设置") {
                        PermissionManager.shared.openAccessibilitySettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 540, minHeight: 640)
        .onAppear {
            settings.clearTransientFeedback()
            isAccessibilityGranted = PermissionManager.shared.isAccessibilityGranted
            Task {
                memoryCount = await memoryStore.count()
            }
        }
    }
}

private struct ProviderPillButton: View {
    let title: String
    let isSelected: Bool
    let isConfigured: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(isConfigured ? Color.green : Color.secondary.opacity(0.35))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.16)
                    : (isHovering ? Color.primary.opacity(0.06) : Color.secondary.opacity(0.08))
            )
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.10),
                        lineWidth: isSelected ? 1.2 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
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
