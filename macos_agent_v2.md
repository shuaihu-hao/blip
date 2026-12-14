# macOS 原生划词 Agent 应用工程架构设计（v2）

本文档面向 **macOS 独占原生实现（Swift + AppKit + SwiftUI + SwiftData）**，在初版架构基础上修正了 macOS 底层系统限制（`NSServices` 静态化、全屏切屏、焦点丢失回填、无损剪贴板、SwiftData 建模与 MCP 安全边界），可直接作为工程落地的技术蓝图。

---

## 一、 技术选型与平台约束

| 维度 | 选型决策 | 原因与约束 |
| :--- | :--- | :--- |
| **应用形态** | 菜单栏常驻 Accessory App（`LSUIElement = true`） | 不占 Dock、低常驻内存（目标 30~50 MB），配合 `NSPanel` 可在全屏应用上方弹出且不触发切屏 |
| **最低系统** | macOS 14.0 (Sonoma) + | 原生支持 `SwiftData`、`@Observable`、现代 SwiftUI 渲染 |
| **UI 框架** | **AppKit（窗口/系统层）+ SwiftUI（内容层）** | `NSPanel` 控制非激活与多屏定位，内部流式 Markdown/输入框用 `NSHostingView` 承载 SwiftUI |
| **分发方式** | **独立分发**（Developer ID 签名 + Notarization 公证 + Sparkle 更新） | 依赖 `AXUIElement`、`CGEvent`、本地 MCP 子进程，**必须关闭 App Sandbox**，不支持上架 Mac App Store |
| **核心入口策略** | **全局快捷键（主）+ 划词悬浮条（可选）+ 单一 `NSServices`（兜底）** | 规避 `NSServices` 无法动态增删、易被折叠、Electron/终端不兼容的硬限制 |

---

## 二、 五层系统架构

```mermaid
flowchart TB
    subgraph L1["1. 系统接入与捕获层 (AppKit / Accessibility / CGEvent)"]
        Trigger["多通道触发器\n全局快捷键 / 划词监听 / 单一 NSServices"]
        Capture["上下文采集器\nAXUIElement 优先 → 无损剪贴板兜底"]
        Host["宿主快照器\nNSRunningApplication / 窗口句柄 / 浏览器 URL"]
    end

    subgraph L2["2. 上下文预处理与隐私层"]
        Privacy["隐私守卫\n应用黑名单 / 剪贴板敏感标记 / 本地 PII 脱敏"]
        Classifier["极速类型识别 (< 5ms)\n纯规则识别代码/报错/URL/JSON/自然语言"]
        Budget["Token 预算裁剪器\n选中文本 > 前后文 > 标题/URL"]
    end

    subgraph L3["3. 悬浮交互层 (NSPanel + SwiftUI)"]
        QuickBar["动态快捷指令条\n按宿主 App & 内容类型动态排序 Skill"]
        Panel["非激活悬浮窗\n流式 Markdown / 追问输入 / Pin 固定 / 安全回填"]
    end

    subgraph L4["4. Agent 编排与执行层"]
        Router["Skill & Prompt 组装器"]
        Gateway["多模型网关\nCloud SSE (OpenAI/Claude/Gemini) + Local (Ollama/MLX)"]
        MCP["MCP 工具运行时\nLogin Shell PATH 注入 / 审批拦截 / 超时取消"]
    end

    subgraph L5["5. 持久化与安全层"]
        Keychain["macOS Keychain\nAPI Key / OAuth Token"]
        DB["SwiftData (SQLite)\n会话历史 / 自定义 Skill / 隐私规则"]
    end

    L1 --> L2 --> L3 <--> L4 <--> L5
```

---

## 三、 核心模块详细设计

### 1. 系统接入与捕获层（`SystemIntegration`）

#### (1) 三通道触发器
* **主通道 — 全局快捷键**：默认 `Option + Space`（支持用户自定义），使用 Carbon `RegisterEventHotKey` 或 `CGEventTap` 监听，100% 跨应用可用。
* **增强通道 — 划词迷你条（PopClip 模式，默认可选）**：监听全局 `leftMouseUp`（且拖拽位移 > 8pt 或双击选中），延时 80ms 探测当前是否存在非空选区；命中后在光标附近弹出极简触发图标，鼠标移开自动消失。
* **兜底通道 — 单一 `NSServices`**：在 `Info.plist` 中**仅注册 1 个静态服务项**（`Ask Agent...`），避免触发 macOS 折叠进二级「服务」菜单的阈值。

#### (2) 分层上下文捕获与无损剪贴板
采集顺序（总耗时预算 < 120ms）：
1. **记录宿主快照**：立即保存 `NSWorkspace.shared.frontmostApplication`（`bundleIdentifier`、`processIdentifier`、`localizedName`）及当前焦点窗口标题。
2. **隐私拦截前置**：若命中 `PrivacyRule.blocked`，立即中止并静默忽略。
3. **AXUIElement 探测**：
   * 对 Chromium/Electron 进程（Chrome、VS Code、Notion、Slack 等）尝试设置 `AXManualAccessibility = true` 以激活 AX 树。
   * 读取 `kAXSelectedTextAttribute`、`kAXSelectedTextRangeAttribute`（截取前后各 500 字符）、`kAXBoundsForRangeParameterizedAttribute`（选区屏幕坐标）。
   * 若为浏览器，优先从 AX 地址栏提取 URL；若配置允许，再降级用 AppleScript。
4. **无损剪贴板兜底**（当 AX 返回为空时触发）：
   * 检查当前剪贴板是否包含 `org.nspasteboard.ConcealedType` / `org.nspasteboard.TransientType`（1Password 等敏感标记），存在则不读取。
   * **全量备份**当前 `NSPasteboard.general.pasteboardItems` 的所有 `types` 与原始 `Data`（保留图片、RTF、文件 URL）。
   * 记录 `beforeCount = pasteboard.changeCount`，通过 `CGEvent` 发送 `Cmd + C`。
   * 每 15ms 轮询 `changeCount` 变化，最长等待 **200ms**；读取纯文本后，立即异步恢复原剪贴板内容。

---

### 2. 悬浮交互层与全屏兼容（`FloatingUI`）

#### (1) `NSPanel` 关键配置（解决全屏切屏与焦点抢占）
```swift
final class AgentFloatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        self.isMovableByWindowBackground = true
    }

    // 允许在用户点击输入框时按需成为 Key Window，但不激活整个 App
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
```

#### (2) 多屏坐标转换与防溢出
* `AXUIElement` 与 `CGEvent` 使用**主屏左上角为原点**的坐标系；`NSWindow` 使用**主屏左下角为原点**的坐标系。
* 转换公式：`cocoaY = primaryScreenHeight - axY - axHeight`。
* 定位锚点优先级：`AX 选区矩形` → `NSEvent.mouseLocation`；随后根据目标所在 `NSScreen.visibleFrame` 进行四边 Clamp 裁剪，避免弹窗超出刘海、Dock 或副屏边界。

---

### 3. 核心状态机与安全回填设计

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Capturing: 快捷键 / 划词 / NSServices
    Capturing --> Idle: 命中黑名单 或 无选中文本
    Capturing --> QuickBar: 展示动态 Skill 列表
    Capturing --> Streaming: 命中 autoExecute Skill

    QuickBar --> Asking: 点击"Ask Agent..."或需要补充输入
    QuickBar --> Streaming: 点击快捷 Skill
    QuickBar --> Idle: ESC / 点击外部

    Asking --> Streaming: 回车提交
    Asking --> Idle: ESC / 点击外部

    Streaming --> Completed: SSE 结束
    Streaming --> ToolApproval: 模型请求调用高风险工具
    ToolApproval --> Streaming: 用户批准 / 拒绝
    Streaming --> Idle: 用户取消并关闭

    Completed --> Pinned: 点击图钉 或 发起追问
    Pinned --> Streaming: 继续多轮追问
    Pinned --> Idle: 主动点击关闭

    Completed --> WriteBack: 点击"替换原文本"
    WriteBack --> Idle: 回填成功 或 降级复制
```

#### (1) 安全回填（Write-Back）校验流程
用户点击「替换原文本」时，执行严格校验，防止覆盖错误窗口：
1. **宿主一致性校验**：检查 `initialContext.sourceAppPID` 对应进程是否仍存活；若用户已手动切去其他 App，**禁止直接粘贴**，自动降级为「复制到剪贴板 + Toast 提示“目标窗口已变更，结果已复制”」。
2. **原生写入优先**：若仍持有原 `AXUIElement` 且支持写入 `kAXSelectedTextAttribute`，直接无感替换。
3. **剪贴板切回兜底**：
   * 全量备份当前剪贴板 → 写入 Agent 输出文本。
   * 隐藏浮窗并调用 `sourceApp.activate(options: [])` 归还焦点。
   * 延时 **60ms** 等待宿主窗口重获 Key 状态 → 发送 `Cmd + V`。
   * 延时 **150ms** 恢复原剪贴板内容。

#### (2) 并发重入策略
当上一轮回答仍在 `Streaming` 时，用户再次划词触发新请求：
* 若当前浮窗处于 **未 Pin（临时态）**：立即 `cancel()` 旧的网络任务，用新上下文刷新当前浮窗。
* 若当前浮窗处于 **Pinned（固定态）**：保留旧窗口继续输出，新开一个独立临时浮窗承载新请求。

---

### 4. 权限引导与优雅降级矩阵

| 系统权限 | 必须程度 | 缺失时的功能降级策略 | 引导方式 |
| :--- | :--- | :--- | :--- |
| **辅助功能（Accessibility）** | **核心推荐** | 无法使用 `AXUIElement` 抓前后文/选区坐标、无法模拟 `Cmd+C/V`；降级为仅支持 `NSServices` 触发 + 手动复制结果 | 首次启动 Onboarding 一键跳转 `x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility`，定时轮询 `AXIsProcessTrusted()` 自动点亮 |
| **自动化（Automation）** | **完全可选** | 无法通过 AppleScript 读取 Safari/Chrome URL，仅影响网页场景上下文丰富度 | 仅在用户开启“增强浏览器 URL 识别”开关时按需触发，不阻塞首次使用 |

---

### 5. Agent 编排与 MCP 运行时安全

* **Login Shell 环境补全**：macOS GUI 应用默认不加载用户的 `~/.zshrc`，启动本地 stdio MCP Server（如 `npx`、`uvx`、`python3`）前，需在后台执行一次 `/bin/zsh -ilc 'env'` 缓存用户的 `PATH` 与环境变量。
* **工具调用分级审批（Human-in-the-Loop）**：
  * **只读安全工具**（如检索本地知识库、查文档）：支持配置“自动放行”。
  * **副作用工具**（如写文件、执行 Shell 命令、发网络请求）：强制挂起进入 `ToolApproval` 状态，在浮窗内展示工具名与完整参数 JSON，等待用户点击「允许」或「拒绝」。
* **超时与取消**：单次 Tool Call 默认 30s 超时；用户点击停止或关闭未 Pin 浮窗时，级联取消 `URLSession` SSE 任务与运行中的 MCP 子进程。

---

## 四、 可直接落地的 Swift / SwiftData 数据模型

将**瞬态快照（`struct`）**与**持久化模型（`@Model final class`）**解耦，避免 SwiftData 对 `CGRect`、复杂嵌套类型的迁移陷阱。

### 1. 瞬态上下文快照（内存流转 + JSON 归档）

```swift
import Foundation
import CoreGraphics

struct SelectionContext: Codable, Sendable, Identifiable {
    let id: UUID
    let capturedAt: Date

    // 核心文本
    let selectedText: String
    let surroundingText: String?          // AX 捕获的前后文（尽力而为）
    let detectedType: ContentType

    // 宿主环境元数据
    let sourceAppBundleID: String
    let sourceAppName: String
    let sourceAppPID: Int32               // 用于安全回填时校验宿主进程
    let windowTitle: String?
    let sourceURL: String?                // 浏览器当前 URL
    let sourceFilePath: String?           // IDE 当前文件路径（可选）

    // 定位锚点（已转换为 AppKit 屏幕坐标系）
    let anchorRect: CGRect
    let captureMethod: CaptureMethod
}

enum ContentType: String, Codable, Sendable {
    case plainText, code, errorLog, url, structuredData
}

enum CaptureMethod: String, Codable, Sendable {
    case accessibility, pasteboardFallback, nsServices
}
```

### 2. SwiftData 持久化实体

```swift
import Foundation
import SwiftData

@Model
final class AgentSkillRecord {
    @Attribute(.unique) var id: UUID
    var name: String
    var iconSystemName: String            // SF Symbols
    var sortOrder: Int
    var isPinnedToQuickBar: Bool          // 是否固定在悬浮快捷条
    var shortcutKeyCombo: String?         // 可选专属全局快捷键

    // 动态适配规则
    var targetAppBundleIDs: [String]      // 空数组表示全局生效
    var targetContentTypesRaw: [String]   // 对应 ContentType.rawValue

    // Agent 行为配置
    var systemPrompt: String
    var userPromptTemplate: String        // 支持 {{selected_text}}, {{window_title}}, {{url}}
    var modelProfileID: String            // 如 "fast" / "reasoning" / "local"
    var enabledToolNames: [String]
    var autoExecute: Bool

    init(
        id: UUID = UUID(),
        name: String,
        iconSystemName: String = "sparkles",
        sortOrder: Int = 0,
        isPinnedToQuickBar: Bool = true,
        shortcutKeyCombo: String? = nil,
        targetAppBundleIDs: [String] = [],
        targetContentTypesRaw: [String] = [],
        systemPrompt: String,
        userPromptTemplate: String = "{{selected_text}}",
        modelProfileID: String = "fast",
        enabledToolNames: [String] = [],
        autoExecute: Bool = true
    ) {
        self.id = id
        self.name = name
        self.iconSystemName = iconSystemName
        self.sortOrder = sortOrder
        self.isPinnedToQuickBar = isPinnedToQuickBar
        self.shortcutKeyCombo = shortcutKeyCombo
        self.targetAppBundleIDs = targetAppBundleIDs
        self.targetContentTypesRaw = targetContentTypesRaw
        self.systemPrompt = systemPrompt
        self.userPromptTemplate = userPromptTemplate
        self.modelProfileID = modelProfileID
        self.enabledToolNames = enabledToolNames
        self.autoExecute = autoExecute
    }
}

@Model
final class AgentSessionRecord {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    var updatedAt: Date
    var title: String
    var isArchived: Bool
    var triggeredSkillID: UUID?

    // SelectionContext 序列化为 JSON Data 存储，避免嵌套 struct 迁移问题
    var initialContextJSON: Data

    @Relationship(deleteRule: .cascade, inverse: \AgentMessageRecord.session)
    var messages: [AgentMessageRecord] = []

    init(
        id: UUID = UUID(),
        title: String,
        triggeredSkillID: UUID? = nil,
        initialContextJSON: Data
    ) {
        self.id = id
        self.createdAt = Date()
        self.updatedAt = Date()
        self.title = title
        self.isArchived = false
        self.triggeredSkillID = triggeredSkillID
        self.initialContextJSON = initialContextJSON
    }
}

@Model
final class AgentMessageRecord {
    @Attribute(.unique) var id: UUID
    var roleRaw: String                   // system / user / assistant / tool
    var content: String
    var timestamp: Date
    var statusRaw: String                 // streaming / completed / failed / cancelled
    var promptTokens: Int?
    var completionTokens: Int?
    var toolCallsJSON: Data?              // 序列化 [ToolCallRecord]

    var session: AgentSessionRecord?

    init(
        id: UUID = UUID(),
        roleRaw: String,
        content: String,
        statusRaw: String = "completed"
    ) {
        self.id = id
        self.roleRaw = roleRaw
        self.content = content
        self.timestamp = Date()
        self.statusRaw = statusRaw
    }
}

struct ToolCallRecord: Codable, Sendable, Identifiable {
    let id: String
    let toolName: String
    let argumentsJSON: String
    var approvalState: ToolApprovalState
    var outputSummary: String?
    var durationMs: Int?
}

enum ToolApprovalState: String, Codable, Sendable {
    case autoApproved, pendingApproval, userApproved, userRejected, executed, failed
}

@Model
final class PrivacyRuleRecord {
    @Attribute(.unique) var id: UUID
    @Attribute(.unique) var bundleID: String
    var accessLevelRaw: String            // blocked / selectionOnly / fullContext
    var enablePIIRedaction: Bool

    init(
        id: UUID = UUID(),
        bundleID: String,
        accessLevelRaw: String = "fullContext",
        enablePIIRedaction: Bool = true
    ) {
        self.id = id
        self.bundleID = bundleID
        self.accessLevelRaw = accessLevelRaw
        self.enablePIIRedaction = enablePIIRedaction
    }
}
```

---

## 五、 建议的 Xcode 工程结构

```text
MacOSAgent/
├── App/
│   ├── MacOSAgentApp.swift           # MenuBarExtra + AppDelegate (LSUIElement)
│   ├── ServiceProvider.swift         # 单一 NSServices 回调入口
│   └── PermissionManager.swift       # AX / Automation 权限检测与引导
├── SystemIntegration/
│   ├── HotkeyManager.swift           # 全局快捷键注册
│   ├── SelectionMonitor.swift        # 划词鼠标监听（可选）
│   ├── AXContextCapture.swift        # AXUIElement 选区/前后文/坐标提取
│   ├── PasteboardBridge.swift        # 无损剪贴板备份/还原 + Cmd+C/V 模拟
│   └── WriteBackCoordinator.swift    # 宿主校验 + AX/粘贴安全回填
├── ContextEngine/
│   ├── ContentClassifier.swift       # 正则/启发式极速类型识别
│   ├── PIIRedactor.swift             # 本地敏感信息脱敏
│   └── TokenBudgeter.swift           # 上下文优先级裁剪
├── FloatingUI/
│   ├── AgentFloatingPanel.swift      # 非激活全屏兼容 NSPanel
│   ├── ScreenPositioner.swift        # 多屏坐标转换与防溢出
│   ├── QuickBarView.swift            # 悬浮快捷指令条
│   └── AgentPopoverView.swift        # 流式 Markdown / 追问 / 工具审批 UI
├── AgentCore/
│   ├── AgentOrchestrator.swift       # 状态机协调与并发控制
│   ├── PromptAssembler.swift         # 模板变量渲染
│   ├── ModelGateway/                 # OpenAI / Anthropic / Gemini / Ollama
│   └── MCP/                          # Shell PATH 加载 + stdio/SSE MCP Client
└── Storage/
    ├── KeychainStore.swift           # API Key 安全存储
    └── SwiftDataModels.swift         # 持久化模型定义与预置 Skill 种子数据
```

---

## 六、 分阶段落地路线图

| 阶段 | 目标与范围 | 验收标准 |
| :--- | :--- | :--- |
| **Phase 1 — MVP（1~2 周）** | 菜单栏常驻 App + 全局快捷键 + 无损剪贴板捕获 + 全屏兼容 `NSPanel` + 预置 Skill + 云端 LLM SSE 流式输出 + 复制/安全粘贴回填 | 在 Chrome、VS Code、微信、备忘录的全屏与窗口模式下，按下快捷键 < 150ms 弹出浮窗，流式回答并可无损回填 |
| **Phase 2 — 体验增强（1~2 周）** | `AXUIElement` 选区前后文与精确坐标 + 划词迷你条 + 单一 `NSServices` + `PrivacyRule` 黑名单 & 本地 PII 脱敏 + 浏览器 URL | 密码管理器自动屏蔽；选中代码自动推荐“解释代码/查错”；无需快捷键即可轻量划词触发 |
| **Phase 3 — Agent 化（2~3 周）** | Pin 固定多轮对话 + SwiftData 会话历史 + MCP 客户端（含 Shell `PATH` 注入与工具审批 UI）+ Ollama/MLX 本地模型路由 | 可安全调用本地 MCP 工具回答跨文件/知识库问题，离线场景可自动切换本地模型 |
