import AppKit
import Foundation
import MacOSAgentCore
import Observation
import SwiftUI

@MainActor
@Observable
final class AgentPanelViewModel {
    enum PanelState: Equatable {
        case idle
        case ready
        case streaming
        case awaitingApproval(ToolCallRequest)
        case completed
        case failed(String)
    }

    var state: PanelState = .idle
    var context: SelectionContext?
    var outputText: String = ""
    var userInput: String = ""
    var isPinned: Bool = false
    var statusBanner: String?
    var sessionMessages: [ChatMessage] = []
    var activeSkills: [AgentSkill] = AgentPanelViewModel.defaultSkills
    var activeSkillID: UUID?
    var relatedSessions: [SessionDigest] = []
    var useRelatedSessions: Bool = true
    var showLinkedDrawer: Bool = false
    var justCopied: Bool = false

    private var currentTask: Task<Void, Never>?
    private var copyFeedbackTask: Task<Void, Never>?
    private let approvalGate = ToolApprovalGate()
    private let writeBack = WriteBackCoordinator()
    private let registry: ToolRegistry
    private let memoryStore: SessionMemoryStore
    private let providerFactory: @Sendable () -> (any LLMProvider)?
    var onClosePanel: (() -> Void)?

    static let defaultSkills: [AgentSkill] = [
        AgentSkill(
            name: "解释",
            systemPrompt: "你是极简高效的语义与技术解释专家。直奔本质，1 句话说清核心含义，最多补充 2 条关键点，不写废话和开场白。",
            userPromptTemplate: "精炼解释以下内容",
            enabledToolNames: ["read_file_lines", "fetch_webpage"]
        ),
        AgentSkill(
            name: "翻译润色",
            systemPrompt: "你是专业双语编辑。英文译为地道自然中文，中文译为精炼英文或润色，直接输出最终译文，不要额外解释。",
            userPromptTemplate: "请翻译并润色"
        ),
        AgentSkill(
            name: "总结要点",
            systemPrompt: "提炼最核心信息，输出 3~5 条极简 Markdown 短句列表（每条 ≤20 字，加粗关键词开头），不写过渡句。",
            userPromptTemplate: "请凝练总结要点"
        )
    ]

    init(
        registry: ToolRegistry,
        memoryStore: SessionMemoryStore = SessionMemoryStore(storageURL: SessionMemoryStore.defaultStorageURL()),
        providerFactory: @escaping @Sendable () -> (any LLMProvider)?
    ) {
        self.registry = registry
        self.memoryStore = memoryStore
        self.providerFactory = providerFactory
    }

    var currentModelLabel: String {
        AppSettingsStore.shared.modelName
    }

    var isAccessibilityGranted: Bool {
        PermissionManager.shared.isAccessibilityGranted
    }

    func present(with newContext: SelectionContext) {
        cancelCurrentStream()
        self.context = newContext
        self.outputText = ""
        self.userInput = ""
        self.statusBanner = nil
        self.sessionMessages = []
        self.activeSkillID = nil
        self.relatedSessions = []
        self.showLinkedDrawer = false
        self.justCopied = false
        self.useRelatedSessions = AppSettingsStore.shared.enableSessionMemory
        self.state = .ready

        if AppSettingsStore.shared.enableSessionMemory {
            Task { [weak self] in
                guard let self else { return }
                let related = await self.memoryStore.retrieveRelated(for: newContext, limit: 3)
                if self.context?.id == newContext.id {
                    self.relatedSessions = related
                }
            }
        }
    }

    func runSkill(_ skill: AgentSkill) {
        guard let context else { return }
        activeSkillID = skill.id
        startTurn(context: context, request: skill.userPromptTemplate, skill: skill, isFollowUp: false)
    }

    func submitUserInput() {
        let trimmed = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let context else { return }
        userInput = ""
        let isFollowUp = !sessionMessages.isEmpty
        if isFollowUp {
            isPinned = true
        } else {
            activeSkillID = nil
        }
        startTurn(context: context, request: trimmed, skill: nil, isFollowUp: isFollowUp)
    }

    func resolveApproval(callID: String, approved: Bool) {
        Task {
            await approvalGate.resolve(
                callID: callID,
                decision: approved ? .approved : .rejected(reason: "用户在浮窗中拒绝执行")
            )
            if state != .idle {
                state = .streaming
            }
        }
    }

    func copyOutput() {
        guard !outputText.isEmpty else { return }
        writeBack.copyToPasteboard(outputText)
        copyFeedbackTask?.cancel()
        justCopied = true
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.justCopied = false
        }
    }

    func cancelCurrentStream() {
        currentTask?.cancel()
        currentTask = nil
        Task { await approvalGate.cancelAll(reason: "用户取消") }
    }

    private func startTurn(
        context: SelectionContext,
        request: String,
        skill: AgentSkill?,
        isFollowUp: Bool
    ) {
        guard let provider = providerFactory() else {
            state = .failed("请先在菜单栏「设置」中配置 API Key 或本地模型地址。")
            return
        }

        cancelCurrentStream()
        state = .streaming
        statusBanner = nil
        showLinkedDrawer = false

        if isFollowUp {
            if !outputText.isEmpty {
                outputText.append("\n\n---\n\n")
            }
            sessionMessages.append(.user(request))
        } else {
            outputText = ""
            sessionMessages = []
        }

        let settings = AppSettingsStore.shared
        let style = settings.responseStyle
        let customPrompt = settings.customSystemPrompt
        let shouldAttachRelated = useRelatedSessions && !isFollowUp

        let loop = AgentLoop(
            provider: provider,
            registry: registry,
            approvalGate: approvalGate
        )

        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let related: [SessionDigest]
                if shouldAttachRelated {
                    let fetched = await self.memoryStore.retrieveRelated(for: context, userRequest: request, limit: 3)
                    self.relatedSessions = fetched
                    related = fetched
                } else {
                    related = []
                }

                let stream: AsyncThrowingStream<AgentUIEvent, Error> = if isFollowUp {
                    loop.run(messages: self.sessionMessages)
                } else {
                    loop.runSelectionTurn(
                        context: context,
                        userRequest: request,
                        skill: skill,
                        relatedSessions: related,
                        responseStyle: style,
                        customSystemPrompt: customPrompt
                    )
                }

                for try await event in stream {
                    switch event {
                    case .textDelta(let chunk):
                        self.outputText.append(chunk)
                    case .toolApprovalRequired(let call):
                        self.state = .awaitingApproval(call)
                    case .toolStarted(let call):
                        self.statusBanner = "正在调用工具：\(call.name)..."
                    case .toolCompleted(_, let name, _, let isError):
                        self.statusBanner = isError ? "工具 \(name) 执行失败" : nil
                    case .completed(let finalText, let messages):
                        self.sessionMessages = messages
                        self.statusBanner = nil
                        self.state = .completed
                        if AppSettingsStore.shared.enableSessionMemory {
                            await self.memoryStore.record(
                                context: context,
                                userRequest: request,
                                answer: finalText
                            )
                        }
                    default:
                        break
                    }
                }
            } catch {
                self.state = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: - Redesigned Blip Floating Panel Content

struct AgentFloatingView: View {
    @Bindable var viewModel: AgentPanelViewModel
    @State private var isAutoScrollPaused: Bool = false
    @State private var scrollToBottomNonce: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            if viewModel.showLinkedDrawer && !viewModel.relatedSessions.isEmpty {
                linkedSessionsDrawer
            }

            selectionOrPermissionStrip

            skillBar

            Divider()
                .opacity(0.6)

            contentArea

            if case .awaitingApproval(let call) = viewModel.state {
                approvalBanner(for: call)
            }

            footerComposerBar
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 380, idealHeight: 450)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.98))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
    }

    // MARK: - 1. Clean Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            BlipMiniEmblem()

            Text(viewModel.context?.sourceAppName ?? "Blip")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            if !viewModel.currentModelLabel.isEmpty {
                Text("· \(viewModel.currentModelLabel)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if !viewModel.relatedSessions.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        viewModel.showLinkedDrawer.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "link")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(viewModel.useRelatedSessions ? "\(viewModel.relatedSessions.count)" : "关")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        viewModel.useRelatedSessions
                            ? Color.accentColor.opacity(0.12)
                            : Color.secondary.opacity(0.10)
                    )
                    .foregroundStyle(viewModel.useRelatedSessions ? Color.accentColor : Color.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("查看或切换关联的历史划词")
            }

            HeaderIconButton(
                systemName: viewModel.isPinned ? "pin.fill" : "pin",
                isActive: viewModel.isPinned,
                helpText: viewModel.isPinned ? "取消固定" : "固定浮窗"
            ) {
                viewModel.isPinned.toggle()
            }

            HeaderIconButton(systemName: "xmark", isActive: false, helpText: "关闭 (ESC)") {
                viewModel.cancelCurrentStream()
                viewModel.onClosePanel?()
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    // MARK: - Expandable Linked Sessions Strip

    private var linkedSessionsDrawer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("已自动关联的历史划词")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("启用", isOn: $viewModel.useRelatedSessions)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11.5))
            }
            ForEach(viewModel.relatedSessions) { digest in
                Divider().opacity(0.5)
                HStack(spacing: 6) {
                    Text(digest.selectedSnippet)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Text("— \(digest.answerSummary)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    // MARK: - 2. Selection Quote OR Actionable Permission Bar

    @ViewBuilder
    private var selectionOrPermissionStrip: some View {
        let selected = viewModel.context?.selectedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !selected.isEmpty {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor)
                    .frame(width: 2.5)
                Text(selected.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.secondary.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        } else if !viewModel.isAccessibilityGranted {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
                Text("未开启辅助功能权限，无法自动抓取选区")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                Spacer()
                Button("前往开启") {
                    PermissionManager.shared.openAccessibilitySettings()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
            )
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    // MARK: - 3. Skill Pill Bar (with ⌘1 / ⌘2 / ⌘3)

    private var skillBar: some View {
        HStack(spacing: 6) {
            ForEach(Array(viewModel.activeSkills.enumerated()), id: \.element.id) { index, skill in
                let isSelected = viewModel.activeSkillID == skill.id
                let shortcutDigit = index < 9 ? "\(index + 1)" : nil
                FloatingSkillPill(
                    title: skill.name,
                    shortcutHint: shortcutDigit.map { "⌘\($0)" },
                    isSelected: isSelected,
                    isDisabled: viewModel.state == .streaming
                ) {
                    viewModel.runSkill(skill)
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    // MARK: - 4. Clean Fixed-Height Answer Canvas

    private var contentArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let banner = viewModel.statusBanner {
                    Text(banner)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                if case .failed(let message) = viewModel.state {
                    Text(message)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if !viewModel.outputText.isEmpty {
                    Text(LocalizedStringKey(viewModel.outputText))
                        .font(.system(size: 13.5))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if viewModel.state == .streaming {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("思考中…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                StreamingScrollBridge(
                    isStreaming: viewModel.state == .streaming,
                    contentVersion: viewModel.outputText.utf8.count,
                    scrollToBottomNonce: scrollToBottomNonce,
                    isAutoScrollPaused: $isAutoScrollPaused
                )
            )
        }
        .overlay(alignment: .bottomTrailing) {
            if isAutoScrollPaused && viewModel.state == .streaming {
                Button {
                    scrollToBottomNonce &+= 1
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                        .frame(width: 26, height: 26)
                        .background(.regularMaterial, in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                }
                .buttonStyle(.plain)
                .help("滚动到底部")
                .padding(.trailing, 14)
                .padding(.bottom, 10)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Tool Approval Banner

    private func approvalBanner(for call: ToolCallRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("请求执行敏感工具：\(call.name)")
                .font(.system(size: 12, weight: .semibold))
            Text(call.argumentsJSON)
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(3)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("允许") {
                    viewModel.resolveApproval(callID: call.id, approved: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("拒绝") {
                    viewModel.resolveApproval(callID: call.id, approved: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
    }

    // MARK: - 5. Capsule Composer Footer

    private var footerComposerBar: some View {
        HStack(spacing: 8) {
            TextField("输入问题或继续追问…", text: $viewModel.userInput)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .onSubmit {
                    viewModel.submitUserInput()
                }

            if viewModel.state == .streaming {
                FloatingFooterButton(title: "停止") {
                    viewModel.cancelCurrentStream()
                    viewModel.state = .completed
                }
            } else if !viewModel.outputText.isEmpty {
                FloatingFooterButton(
                    title: viewModel.justCopied ? "已复制 ✓" : "复制",
                    isHighlighted: viewModel.justCopied
                ) {
                    viewModel.copyOutput()
                }
            } else {
                Button {
                    viewModel.submitUserInput()
                } label: {
                    Text("↩")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.05))
        .overlay(alignment: .top) {
            Divider().opacity(0.6)
        }
    }
}

// MARK: - Native NSScrollView Auto-Scroll Bridge

private struct StreamingScrollBridge: NSViewRepresentable {
    let isStreaming: Bool
    let contentVersion: Int
    let scrollToBottomNonce: Int
    @Binding var isAutoScrollPaused: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isAutoScrollPaused: $isAutoScrollPaused)
    }

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView()
        let coordinator = context.coordinator
        view.onAttach = { [weak coordinator] scrollView in
            coordinator?.attach(to: scrollView)
        }
        return view
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        context.coordinator.update(
            isStreaming: isStreaming,
            contentVersion: contentVersion,
            nonce: scrollToBottomNonce,
            from: nsView
        )
    }

    static func dismantleNSView(_ nsView: BridgeView, coordinator: Coordinator) {
        coordinator.tearDownObservers()
    }

    final class BridgeView: NSView {
        var onAttach: ((NSScrollView) -> Void)?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            if let sv = enclosingScrollView {
                onAttach?(sv)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let sv = enclosingScrollView {
                onAttach?(sv)
            }
        }
    }

    @MainActor
    final class Coordinator {
        private var isAutoScrollPausedBinding: Binding<Bool>
        private weak var scrollView: NSScrollView?
        private weak var observedDocumentView: NSView?
        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?
        private var wheelMonitor: Any?

        private var isStreaming: Bool = false
        private var shouldAutoScroll: Bool = true
        private var isProgrammaticScroll: Bool = false
        private var lastTopOffset: CGFloat = 0
        private var lastDocumentHeight: CGFloat = 0
        private var lastNonce: Int = 0
        private var lastContentVersion: Int = 0

        init(isAutoScrollPaused: Binding<Bool>) {
            self.isAutoScrollPausedBinding = isAutoScrollPaused
        }

        func attach(to scrollView: NSScrollView) {
            if self.scrollView === scrollView {
                attachDocumentObserverIfNeeded(in: scrollView)
                return
            }

            tearDownObservers()
            self.scrollView = scrollView

            let clipView = scrollView.contentView
            clipView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleBoundsDidChange()
                }
            }

            attachDocumentObserverIfNeeded(in: scrollView)

            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.handleWheelEvent(event)
                return event
            }

            lastTopOffset = topOffset(in: scrollView)
            lastDocumentHeight = scrollView.documentView?.bounds.height ?? 0
        }

        func update(isStreaming: Bool, contentVersion: Int, nonce: Int, from view: BridgeView) {
            if let sv = view.enclosingScrollView {
                attach(to: sv)
            }

            let wasStreaming = self.isStreaming
            self.isStreaming = isStreaming

            if nonce != lastNonce {
                lastNonce = nonce
                setAutoScroll(true)
                if let sv = scrollView {
                    scrollToBottom(in: sv, animated: true)
                }
                return
            }

            if isStreaming && !wasStreaming {
                setAutoScroll(true)
                scheduleScrollToBottomIfNeeded()
                lastContentVersion = contentVersion
                return
            }

            let contentChanged = contentVersion != lastContentVersion
            lastContentVersion = contentVersion

            if shouldAutoScroll && (isStreaming || (wasStreaming && !isStreaming)) && (contentChanged || !isStreaming) {
                scheduleScrollToBottomIfNeeded()
            }
        }

        private func attachDocumentObserverIfNeeded(in scrollView: NSScrollView) {
            guard let docView = scrollView.documentView else { return }
            if observedDocumentView === docView { return }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
                self.frameObserver = nil
            }
            observedDocumentView = docView
            docView.postsFrameChangedNotifications = true
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: docView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDocumentFrameDidChange()
                }
            }
        }

        func tearDownObservers() {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
                self.frameObserver = nil
            }
            if let wheelMonitor {
                NSEvent.removeMonitor(wheelMonitor)
                self.wheelMonitor = nil
            }
            observedDocumentView = nil
        }

        private func setAutoScroll(_ enabled: Bool) {
            guard shouldAutoScroll != enabled else { return }
            shouldAutoScroll = enabled
            let paused = !enabled
            DispatchQueue.main.async { [binding = isAutoScrollPausedBinding] in
                if binding.wrappedValue != paused {
                    binding.wrappedValue = paused
                }
            }
        }

        private func handleWheelEvent(_ event: NSEvent) {
            guard let scrollView,
                  let window = scrollView.window,
                  event.window === window else { return }
            let loc = scrollView.convert(event.locationInWindow, from: nil)
            guard scrollView.bounds.contains(loc) else { return }
            guard let doc = scrollView.documentView,
                  doc.bounds.height > scrollView.contentView.bounds.height + 1 else { return }

            if event.scrollingDeltaY > 0 {
                // User scrolled upward — pause auto-scroll immediately.
                setAutoScroll(false)
            } else if event.scrollingDeltaY < 0, !shouldAutoScroll {
                if distanceFromBottom(in: scrollView) <= 16 {
                    setAutoScroll(true)
                }
            }
        }

        private func handleBoundsDidChange() {
            guard let scrollView, !isProgrammaticScroll else { return }
            guard let doc = scrollView.documentView else { return }

            let isScrollable = doc.bounds.height > scrollView.contentView.bounds.height + 1
            let newTop = topOffset(in: scrollView)
            let distBottom = distanceFromBottom(in: scrollView)
            defer { lastTopOffset = newTop }

            guard isScrollable else {
                setAutoScroll(true)
                return
            }

            if newTop < lastTopOffset - 0.5 && distBottom > 1 {
                setAutoScroll(false)
            } else if !shouldAutoScroll && newTop > lastTopOffset + 0.5 && distBottom <= 16 {
                setAutoScroll(true)
            }
        }

        private func handleDocumentFrameDidChange() {
            guard let scrollView, let doc = scrollView.documentView else { return }
            let newHeight = doc.bounds.height
            let grew = newHeight > lastDocumentHeight + 0.5
            lastDocumentHeight = newHeight

            if shouldAutoScroll && isStreaming && grew {
                scrollToBottom(in: scrollView, animated: false)
            }
        }

        private func scheduleScrollToBottomIfNeeded() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shouldAutoScroll, let sv = self.scrollView else { return }
                if self.distanceFromBottom(in: sv) > 0.5 {
                    self.scrollToBottom(in: sv, animated: false)
                }
            }
        }

        private func topOffset(in scrollView: NSScrollView) -> CGFloat {
            guard let doc = scrollView.documentView else { return 0 }
            let visible = scrollView.contentView.documentVisibleRect
            return doc.isFlipped
                ? (visible.minY - doc.bounds.minY)
                : (doc.bounds.maxY - visible.maxY)
        }

        private func distanceFromBottom(in scrollView: NSScrollView) -> CGFloat {
            guard let doc = scrollView.documentView else { return 0 }
            let visible = scrollView.contentView.documentVisibleRect
            guard doc.bounds.height > visible.height else { return 0 }
            return doc.isFlipped
                ? max(0, doc.bounds.maxY - visible.maxY)
                : max(0, visible.minY - doc.bounds.minY)
        }

        private func scrollToBottom(in scrollView: NSScrollView, animated: Bool) {
            guard let doc = scrollView.documentView else { return }
            let clipView = scrollView.contentView
            let docBounds = doc.bounds
            let visibleHeight = clipView.bounds.height
            guard docBounds.height > visibleHeight else { return }

            let targetY: CGFloat = doc.isFlipped
                ? max(docBounds.minY, docBounds.maxY - visibleHeight)
                : docBounds.minY
            let targetPoint = NSPoint(x: clipView.bounds.origin.x, y: targetY)

            isProgrammaticScroll = true
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.allowsImplicitAnimation = true
                    clipView.animator().setBoundsOrigin(targetPoint)
                    scrollView.reflectScrolledClipView(clipView)
                } completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.lastTopOffset = self.topOffset(in: scrollView)
                        self.isProgrammaticScroll = false
                    }
                }
            } else {
                clipView.setBoundsOrigin(targetPoint)
                scrollView.reflectScrolledClipView(clipView)
                lastTopOffset = topOffset(in: scrollView)
                isProgrammaticScroll = false
            }
        }
    }
}

// MARK: - Floating Panel Subcomponents

private struct BlipMiniEmblem: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .frame(width: 20, height: 20)
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
            Canvas { context, size in
                let muted = Color.primary.opacity(0.35)
                let accent = Color.accentColor
                let ink = Color.primary.opacity(0.85)

                var top = Path()
                top.move(to: CGPoint(x: 4, y: 6.2))
                top.addLine(to: CGPoint(x: 9.5, y: 6.2))
                context.stroke(top, with: .color(muted), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                var mid = Path()
                mid.move(to: CGPoint(x: 4, y: 10))
                mid.addLine(to: CGPoint(x: 11.2, y: 10))
                context.stroke(mid, with: .color(accent), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

                var bot = Path()
                bot.move(to: CGPoint(x: 4, y: 13.8))
                bot.addLine(to: CGPoint(x: 8.2, y: 13.8))
                context.stroke(bot, with: .color(muted), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                var slash = Path()
                slash.move(to: CGPoint(x: 15.6, y: 4.6))
                slash.addLine(to: CGPoint(x: 13.0, y: 15.4))
                context.stroke(slash, with: .color(ink), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
            }
            .frame(width: 20, height: 20)
        }
    }
}

private struct HeaderIconButton: View {
    let systemName: String
    let isActive: Bool
    let helpText: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isActive ? Color.accentColor : (isHovering ? Color.primary : Color.secondary))
                .frame(width: 24, height: 24)
                .background(
                    isActive
                        ? Color.accentColor.opacity(0.12)
                        : (isHovering ? Color.primary.opacity(0.06) : Color.clear)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onHover { isHovering = $0 }
    }
}

private struct FloatingSkillPill: View {
    let title: String
    let shortcutHint: String?
    let isSelected: Bool
    let isDisabled: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                if let shortcutHint {
                    Text(shortcutHint)
                        .font(.system(size: 10.5, design: .monospaced))
                        .opacity(0.5)
                }
            }
            .foregroundStyle(isSelected ? Color.accentColor : (isHovering ? Color.primary : Color.primary.opacity(0.8)))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.12)
                    : (isHovering ? Color.primary.opacity(0.07) : Color.secondary.opacity(0.08))
            )
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.10),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovering = $0 }
    }
}

private struct FloatingFooterButton: View {
    let title: String
    var isHighlighted: Bool = false
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHighlighted ? Color.green : Color.primary.opacity(0.85))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    isHovering ? Color.primary.opacity(0.07) : Color(nsColor: .controlBackgroundColor)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.13), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}
