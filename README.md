<p align="center">
  <img src="MacOSAgentCore/assets/AppIcon.png" width="112" height="112" alt="MacOSAgent Icon" />
</p>

<h1 align="center">MacOSAgent</h1>

**选中文字，按一下快捷键，AI 就在光标旁回答你。**

专为 macOS 打造的极速划词 AI 助手——不用复制粘贴、不用切换浏览器标签、不打断当前专注流。无论你在读英文论文、看技术文档、写代码还是聊消息，划一下词，语义解释、地道翻译、内容提炼与深度追问一气呵成。

---

## 为什么好用？

* **⚡ 划词即问，零切换成本**：在任意应用中选中文字，按下快捷键，悬浮窗直接在光标旁弹出，看完按 `ESC` 瞬间收起。
* **🎯 覆盖高频快捷场景**：
  * **语义解释**：看不懂的专业术语、复杂长难句、陌生代码片段，默认**极简凝练模式**直奔核心。
  * **翻译与润色**：中英互译更贴合语境，改写润色后可直接**一键替换原文本**。
  * **要点总结**：长段信息快速提炼 3~5 条核心短句，省去反复扫读。
  * **多会话智能关联**：本地混合召回近期相关划词摘要（情景近邻 + 词法 + 本地语义），连续查同一主题概念时上下文无缝衔接，浮窗顶部可随时一键开关。
  * **随时追问**：点击图钉固定浮窗，从单次查询无缝切换为多轮深度对话。
* **🔒 隐私可控，模型自由**：支持 OpenAI、DeepSeek 及本地 Ollama，凭证保存在仅当前用户可读写的本地受保护文件；支持自定义系统提示词与输出风格，自动屏蔽密码管理器并本地脱敏。
* **🪶 原生轻量**：纯 Swift 原生菜单栏常驻应用，低内存占用，支持在设置页**自定义录制任意全局快捷键**。

---

## 快速安装（macOS 14.0+）

### 方式一：终端一键安装并启动（推荐）
```bash
curl -fsSL https://raw.githubusercontent.com/shuaihu-hao/macos-agent/main/MacOSAgentCore/scripts/install-remote.sh | bash
```

### 方式二：下载 DMG 安装包
前往 [Releases](https://github.com/shuaihu-hao/macos-agent/releases/latest) 下载最新版 `MacOSAgent-1.1.0.dmg`，双击后将 `MacOSAgent.app` 拖入 `Applications` 即可。

---

## 3 步上手

1. **配置模型**：点击顶部菜单栏 **MacOSAgent** 图标 → **设置模型与 API Key...**，选择 OpenAI / DeepSeek / 本地 Ollama 并填入 Key。
2. **开启辅助功能权限**：在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 **`MacOSAgent`**，即可自动抓取选区并支持一键回填。
3. **开始划词提问**：在任意应用中选中一段文字，按下默认快捷键 **`⌥⇧Space`**（可在设置页自由录制修改），立即体验。
