# MacOSAgent

原生 macOS 划词上下文感知 AI Agent（Swift 6 + AppKit + SwiftUI）。

选中任意应用中的文本，按下全局快捷键即可在光标旁唤起无焦点抢占的悬浮窗，支持流式 Markdown 回答、多轮追问、高风险工具审批、MCP 工具扩展与安全文本回填。

## 一键安装（macOS 14.0+）

### 方式一：命令行一键安装并启动
```bash
curl -fsSL https://raw.githubusercontent.com/shuaihu-hao/macos-agent/main/MacOSAgentCore/scripts/install-remote.sh | bash
```

### 方式二：下载 DMG 安装包
前往 [Releases](https://github.com/shuaihu-hao/macos-agent/releases/latest) 下载 `MacOSAgent-1.0.0.dmg`，双击后将 `MacOSAgent.app` 拖入 `Applications`。

> **首次使用提示**：
> 1. 点击顶部菜单栏 `✨` 图标 → **设置模型与 API Key...**，配置 OpenAI / DeepSeek / 本地 Ollama。
> 2. 在系统设置「隐私与安全性 → 辅助功能」中勾选 **`MacOSAgent`**，即可自动抓取跨应用选区并支持一键替换回填。
> 3. 默认全局快捷键为 **`⌥⇧Space`**，可在设置页自定义录制任意组合键。

## 从源码构建与运行

```bash
cd MacOSAgentCore
swift test                  # 运行单元测试
swift run MacOSAgentApp     # 开发模式启动
./scripts/build_app.sh      # 打包 Release .app 与 .dmg
./scripts/install.sh        # 安装到 /Applications 并启动
```

## 项目结构

* `MacOSAgentCore/Sources/MacOSAgentCore/`：纯 Swift Agent 核心库（`AgentLoop`、`OpenAICompatibleProvider`、`PromptAssembler`、`PrivacyGuard`、`ToolApprovalGate`、`MCPStdioClient`）。
* `MacOSAgentCore/Sources/MacOSAgentApp/`：macOS 菜单栏常驻 App（全局热键录制与监听、`AXUIElement` 捕获、无损剪贴板回填、全屏兼容 `NSPanel`、Keychain 配置）。
* `macos_agent_v2.md`：macOS 原生工程架构设计文档。
