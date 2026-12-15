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
    var relatedSessions: [SessionDigest] = []
    var useRelatedSessions: Bool = true

    private var currentTask: Task<Void, Never>?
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

    func present(with newContext: SelectionContext) {
        cancelCurrentStream()
        self.context = newContext
        self.outputText = ""
        self.userInput = ""
        self.sessionMessages = []
        self.relatedSessions = []
        self.useRelatedSessions = AppSettingsStore.shared.enableSessionMemory
        self.state = .ready

        if newContext.selectedText.isEmpty {
            if !PermissionManager.shared.isAccessibilityGranted {
                self.statusBanner = "未授予辅助功能权限，无法自动抓取选中文本（可在菜单栏开启权限，或直接下方提问）"
            } else {
                self.statusBanner = "未检测到选中文本，可直接在下方输入提问"
            }
        } else {
            self.statusBanner = nil
        }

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
        startTurn(context: context, request: skill.userPromptTemplate, skill: skill, isFollowUp: false)
    }

    func submitUserInput() {
        let trimmed = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let context else { return }
        userInput = ""
        let isFollowUp = !sessionMessages.isEmpty
        if isFollowUp {
            isPinned = true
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
        statusBanner = "已复制到剪贴板"
    }

    func replaceSelectionWithOutput() {
        guard let context, !outputText.isEmpty else { return }
        let text = outputText
        Task {
            onClosePanel?()
            let outcome = await writeBack.replaceSelection(with: text, targetContext: context)
            switch outcome {
            case .replacedViaAX, .pastedIntoHostApp:
                statusBanner = nil
            case .copiedFallback(let reason):
                statusBanner = reason
            }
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
                        self.statusBanner = isError ? "工具 \(name) 执行失败" : "工具 \(name) 完成"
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

// MARK: - SwiftUI Floating Panel Content

struct AgentFloatingView: View {
    @Bindable var viewModel: AgentPanelViewModel

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            quickSkillBar
            Divider()
            contentArea
            if case .awaitingApproval(let call) = viewModel.state {
                approvalBanner(for: call)
            }
            Divider()
            footerInputBar
        }
        .frame(minWidth: 420, idealWidth: 480, minHeight: 260, idealHeight: 380)
        .background(
            ZStack {
                Color(nsColor: .windowBackgroundColor).opacity(0.97)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
        )
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.1))
                    .frame(width: 18, height: 18)
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            if let ctx = viewModel.context {
                Text(ctx.sourceAppName)
                    .font(.caption.weight(.semibold))
                Text(ctx.selectedText.replacingOccurrences(of: "\n", with: " "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("macOS Agent")
                    .font(.caption.weight(.semibold))
            }
            Spacer()
            if !viewModel.relatedSessions.isEmpty {
                Button {
                    viewModel.useRelatedSessions.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "link")
                        Text("\(viewModel.relatedSessions.count)")
                    }
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(viewModel.useRelatedSessions ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                    .foregroundStyle(viewModel.useRelatedSessions ? Color.accentColor : Color.secondary)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(viewModel.useRelatedSessions ? "已关联 \(viewModel.relatedSessions.count) 条相关历史会话（点击关闭）" : "已暂停关联历史会话（点击开启）")
            }
            Button {
                viewModel.isPinned.toggle()
            } label: {
                Image(systemName: viewModel.isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(viewModel.isPinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(viewModel.isPinned ? "取消固定" : "固定浮窗")

            Button {
                viewModel.cancelCurrentStream()
                viewModel.onClosePanel?()
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var quickSkillBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(viewModel.activeSkills) { skill in
                    Button(skill.name) {
                        viewModel.runSkill(skill)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.state == .streaming)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private var contentArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let banner = viewModel.statusBanner {
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if case .failed(let message) = viewModel.state {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.red)
                } else if viewModel.outputText.isEmpty {
                    Text(viewModel.state == .streaming ? "思考中..." : "点击上方快捷指令，或在下方输入问题并回车")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(LocalizedStringKey(viewModel.outputText))
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func approvalBanner(for call: ToolCallRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("请求执行敏感工具：\(call.name)")
                .font(.caption.weight(.semibold))
            Text(call.argumentsJSON)
                .font(.caption.monospaced())
                .lineLimit(3)
                .foregroundStyle(.secondary)
            HStack {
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
        .background(Color.orange.opacity(0.12))
    }

    private var footerInputBar: some View {
        HStack(spacing: 8) {
            TextField("继续追问或输入指令...", text: $viewModel.userInput)
                .textFieldStyle(.plain)
                .onSubmit {
                    viewModel.submitUserInput()
                }

            if viewModel.state == .streaming {
                Button("停止") {
                    viewModel.cancelCurrentStream()
                    viewModel.state = .completed
                }
                .controlSize(.small)
            } else if !viewModel.outputText.isEmpty {
                Button("复制") {
                    viewModel.copyOutput()
                }
                .controlSize(.small)

                Button("替换原文本") {
                    viewModel.replaceSelectionWithOutput()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
