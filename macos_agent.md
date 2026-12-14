# macOS 右键划词 Agent 组件架构与数据模型设计

在 macOS 上实现“选中文字 → 右键调起 Agent 提问”的核心难点在于**跨应用上下文捕获**与**无焦点抢占的悬浮交互**。本文档定义了该组件的五层系统功能架构、核心运行链路、Swift 数据模型及平台关键技术决策。

---

## 一、 系统功能架构

### 1. 系统接入与捕获层（System Integration Layer）
负责在任意第三方应用中接收用户的右键触发信号，并安全提取文本与环境信息。
* **原生右键服务（`NSServices`）**：在 `Info.plist` 中注册 `NSServices` 声明接收 `NSStringPboardType`，使组件出现在系统及第三方应用的右键菜单（或“服务”子菜单）中，直接接收系统传入的选中文本。
* **辅助功能探针（Accessibility / `AXUIElement`）**：通过 `AXUIElementCopyAttributeValue` 读取当前焦点元素的上下文（如选区前后的完整段落 `kAXSelectedTextRangeAttribute`、窗口标题 `kAXTitleAttribute`）。
* **宿主应用识别（`NSWorkspace`）**：获取前台应用的 `bundleIdentifier`、进程名，若是浏览器（Safari/Chrome/Arc）或 IDE，通过 AppleScript 或 AX 树进一步提取当前网页 URL 或文件路径。
* **剪贴板兜底机制（`NSPasteboard`）**：针对 Electron、游戏或自绘 UI 等不支持标准 `NSServices` 的应用，提供快捷键（如 `Option + Space`）触发模拟 `Cmd + C` 并备份/还原原剪贴板内容。

### 2. 上下文预处理引擎（Context Preprocessing Engine）
将原始捕获的碎片数据清洗、结构化并控制 Token 成本。
* **内容类型识别**：自动判断选中文本属于自然语言、代码片段、报错堆栈、URL 还是 JSON/SQL 数据，用于动态匹配默认 Prompt。
* **隐私与安全过滤**：匹配全局隐私规则（如密码管理器 `1Password` 黑名单），使用正则对 API Key、银行卡号等敏感字段进行本地脱敏替换。
* **Token 预算裁剪**：按优先级截断背景上下文（优先保留选中文本，其次保留前后各 500 字符，最后保留文档标题/URL）。

### 3. 悬浮交互层（Floating UI Layer）
提供轻量、不打断当前工作流的交互界面。
* **非激活悬浮窗（`NSPanel`）**：配置 `.nonactivatingPanel` 与 `.floating` 层级，弹出在鼠标光标或选区附近（通过 `NSEvent.mouseLocation` 计算屏幕边界防溢出），输入时可按需获取焦点，ESC 键一键销毁。
* **快捷指令栏（Quick Actions）**：右键菜单可直接挂载一级预设动作（如“解释这段代码”、“翻译并润色”、“总结要点”），也可点击“Ask Agent...”打开自由输入框。
* **富文本流式渲染器**：支持 Markdown 实时流式排版、代码语法高亮、一键复制，以及将 Agent 生成的改写结果**直接回填/替换**到原应用选区中。

### 4. Agent 编排与执行层（Agent Orchestration Layer）
负责意图分发、上下文注入与工具调用。
* **动态 Prompt 组装器**：将 `System Prompt` + `宿主上下文（App/URL/前后文）` + `选中文本` + `用户提问` 拼装为标准消息体。
* **上下文路由（Context Router）**：根据来源应用自动挂载对应能力（例如：来自 Xcode/VS Code 时激活代码分析人格；来自 Safari 时允许引用当前页面 URL）。
* **工具调用（Tool Calling / MCP）**：支持 Agent 主动调用本地工具（如读取本地知识库、执行终端只读命令、检索网页）以回答涉及外部知识的问题。
* **多模型网关**：统一封装云端模型 API（SSE 流式解析）与本地推理引擎（如 Apple MLX / Ollama），支持按任务复杂度自动路由。

### 5. 持久化与安全配置层（Storage & Security Layer）
* **凭证安全**：API Key 与第三方服务 Token 统一存入 macOS `Keychain`。
* **本地状态存储**：使用 `SwiftData` 或 `SQLite` 存储会话历史、自定义 Prompt 技能模板、应用黑名单及窗口位置偏好。

---

## 二、 核心运行链路

```mermaid
sequenceDiagram
    autonumber
    actor User as 用户
    participant HostApp as 宿主应用 (Chrome/Xcode等)
    participant SystemLayer as 捕获与上下文引擎
    participant FloatingUI as 悬浮交互面板 (NSPanel)
    participant AgentCore as Agent 编排与模型网关

    User->>HostApp: 选中文字并点击右键 Agent 选项
    HostApp->>SystemLayer: 触发 NSServices 回调 / 全局快捷键
    SystemLayer->>HostApp: 通过 AXUIElement 抓取窗口标题/URL/前后文
    SystemLayer->>SystemLayer: 隐私黑名单校验与敏感信息脱敏
    SystemLayer->>FloatingUI: 传递 SelectionContext 与屏幕坐标
    FloatingUI-->>User: 在选区附近弹出无焦点抢占浮窗
    alt 预设快捷技能 (autoExecute = true)
        FloatingUI->>AgentCore: 直接发送组装后的 Prompt
    else 自由提问 (Ask Agent)
        User->>FloatingUI: 输入追问内容并回车
        FloatingUI->>AgentCore: 发送上下文 + 用户问题
    end
    AgentCore->>AgentCore: 动态注入上下文 / 触发本地 Tool Call
    AgentCore-->>FloatingUI: SSE 流式返回 Markdown 回答
    User->>FloatingUI: 点击“替换原文本”或复制结果
    FloatingUI->>HostApp: 通过 AX 写入或剪贴板回填结果
```

---

## 三、 核心数据模型设计

以下采用 Swift 领域模型结构定义核心实体，可直接映射至 `SwiftData` 或 JSON 序列化协议：

### 1. 捕获上下文模型（`SelectionContext`）
记录单次右键触发时的完整环境快照，确保 Agent 具备“情景感知”能力。

```swift
import Foundation
import CoreGraphics

struct SelectionContext: Codable, Identifiable {
    let id: UUID
    let capturedAt: Date
    
    // 核心文本数据
    let selectedText: String              // 用户选中的原始文本
    let surroundingText: String?          // 通过 AX API 获取的前后文段落（可选）
    let detectedType: ContentType         // 文本类型：.plainText, .code, .errorLog, .url
    
    // 宿主环境元数据
    let sourceAppBundleID: String         // 如 "com.apple.Safari" 或 "com.microsoft.VSCode"
    let sourceAppName: String             // 应用显示名称
    let windowTitle: String?              // 当前窗口/文档标题
    let sourceURL: String?                // 浏览器场景下的当前页面 URL
    
    // UI 定位锚点
    let anchorRect: CGRect                // 选区或鼠标在屏幕坐标系中的位置
}

enum ContentType: String, Codable {
    case plainText, code, errorLog, url, structuredData
}
```

### 2. Agent 技能与右键菜单配置（`AgentSkill`）
决定右键菜单中暴露哪些快捷选项，以及每个选项背后的 Prompt 与工具权限。

```swift
struct AgentSkill: Codable, Identifiable {
    let id: UUID
    var name: String                      // 右键菜单显示名称，如 "解释代码"、"学术翻译"
    var iconSystemName: String            // SF Symbols 图标名
    var isPinnedToContextMenu: Bool       // 是否直接暴露在右键一级菜单
    var shortcutKey: String?              // 可选全局快捷键
    
    // 触发与适配规则
    var targetAppFilter: [String]?        // 限定仅在特定 BundleID 下显示（nil 表示全局）
    var targetContentTypes: [ContentType]?// 仅针对特定内容类型推荐
    
    // Agent 行为定义
    var systemPrompt: String              // 角色设定与输出规范
    var userPromptTemplate: String        // 支持变量占位符，如 "{{selected_text}}"、"{{window_title}}"
    var modelPreference: String           // 指定模型（如 "fast" 轻量模型或 "reasoning" 深度模型）
    var enabledTools: [String]            // 允许调用的 MCP/本地工具白名单
    var autoExecute: Bool                 // true: 点击右键立即发送请求；false: 填入输入框等待补充提问
}
```

### 3. 会话与消息流模型（`AgentSession` & `AgentMessage`）
支持从悬浮窗的单次问答无缝升级为多轮深度对话，并追踪工具调用过程。

```swift
struct AgentSession: Codable, Identifiable {
    let id: UUID
    let createdAt: Date
    var updatedAt: Date
    var title: String                     // 自动生成的会话摘要标题
    
    let initialContext: SelectionContext  // 触发该会话的初始选区快照
    let triggeredSkillID: UUID?           // 触发使用的技能 ID（自由提问则为 nil）
    var messages: [AgentMessage]          // 按时间排序的消息流
    var isArchived: Bool                  // 是否已归档至历史记录
}

struct AgentMessage: Codable, Identifiable {
    let id: UUID
    let role: MessageRole                 // .system, .user, .assistant, .tool
    let content: String                   // Markdown 格式文本内容
    let timestamp: Date
    
    // Agent 执行追踪元数据
    var toolCalls: [ToolCallRecord]?      // 记录本轮触发的工具调用及入参
    var tokenUsage: TokenUsage?           // 消耗统计，用于成本控制
    var status: MessageStatus             // .streaming, .completed, .failed, .cancelled
}

struct ToolCallRecord: Codable, Identifiable {
    let id: String
    let toolName: String
    let argumentsJSON: String
    let outputSummary: String?
    let durationMs: Int
}

struct TokenUsage: Codable {
    let promptTokens: Int
    let completionTokens: Int
}

enum MessageRole: String, Codable {
    case system, user, assistant, tool
}

enum MessageStatus: String, Codable {
    case streaming, completed, failed, cancelled
}
```

### 4. 应用隐私与权限策略（`PrivacyRule`）
防止在敏感应用（如密码库、终端私密会话）中意外抓取前后文或上传数据。

```swift
struct PrivacyRule: Codable, Identifiable {
    let id: UUID
    let bundleID: String                  // 目标应用 Bundle ID
    var accessLevel: ContextAccessLevel   // 权限级别
    var enablePIIRedaction: Bool          // 是否强制开启正则脱敏
}

enum ContextAccessLevel: String, Codable {
    case blocked                          // 完全禁用 Agent 触发与任何文本读取
    case selectionOnly                    // 仅允许读取用户显式选中的文本，禁止 AX 抓取前后文
    case fullContext                      // 允许读取选区 + 窗口标题 + URL + 前后文
}
```

---

## 四、 macOS 平台关键设计决策

| 维度 | 方案选型 | 设计考量 |
| :--- | :--- | :--- |
| **右键菜单挂载** | `NSServices` + 快捷键双通道 | macOS 不允许普通第三方 App 随意向其他 App 的原生 `NSMenu` 注入动态一级项；`NSServices` 是系统官方支持的跨进程机制，当启用服务项较少时会自动提升至右键菜单外层。 |
| **结果回填体验** | `AXUIElement` 写入优先，剪贴板粘贴兜底 | 若目标输入框支持 `kAXSelectedTextAttribute` 写入，可直接无感替换选中内容；对不支持的富文本编辑器，则暂存剪贴板、写入结果、模拟 `Cmd + V` 后恢复原剪贴板。 |
| **多轮对话衔接** | 悬浮窗固定（Pin）机制 | 默认点击浮窗外部自动收起；一旦用户进行追问或点击图钉按钮，窗口转为常驻置顶状态，避免查阅资料时浮窗意外消失。 |