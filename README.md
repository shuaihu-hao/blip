<p align="center">
  <img src="MacOSAgentCore/assets/AppIcon.png?v=2" width="112" height="112" alt="Blip Icon" />
</p>

<h1 align="center">Blip</h1>

<p align="center">
  <strong>选中文字，闪现一下，秒答即收。</strong><br/>
  专为 macOS 打造的极速划词 AI 助手 · 原生 Swift · 轻量常驻菜单栏
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14.0%2B-111827?style=flat-square&logo=apple" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/Swift-Native-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift Native" />
  <a href="https://github.com/shuaihu-hao/blip/releases/tag/v1.1.0">
    <img src="https://img.shields.io/badge/Release-v1.1.0-3B82F6?style=flat-square" alt="Release v1.1.0" />
  </a>
</p>

<p align="center">
  <img src="MacOSAgentCore/assets/preview-floating.png" width="880" alt="Blip 划词浮窗实战预览" />
</p>

不用复制粘贴、不用切换浏览器标签、不打断当前专注流。无论你在读英文论文、看技术文档、写代码还是聊消息，划一下词、按一下快捷键，语义解释、地道翻译、要点提炼与多轮追问一气呵成。

---

## 核心特性

### ⚡ 闪现即答，零切换成本
* 在任意应用中选中文字，按下快捷键 **`⌥⇧Space`**，极简悬浮窗直接在光标旁闪现，看完按 **`ESC`** 瞬间收起。
* 内置三大高频快捷技能，支持键盘一键触发：
  * **`⌘1` 解释**：看不懂的专业术语、复杂长难句、陌生代码片段，默认**极简凝练模式**直奔本质。
  * **`⌘2` 翻译润色**：中英互译更贴合语境，改写润色后一键复制。
  * **`⌘3` 总结要点**：长段信息快速提炼 3~5 条核心短句，省去反复扫读。
* 点击顶栏图钉可**固定浮窗**，在底部输入框直接续问，从单次查询无缝切换为多轮深度对话。

### 🔗 多会话智能关联
本地混合召回近期相关的历史划词摘要（情景近邻 + 词法 + 本地语义）。连续阅读同一篇论文或同一主题文档时，上下文自动衔接，无需重复解释背景；点击浮窗顶部的关联徽标即可展开查看或随时一键开关。

<p align="center">
  <img src="MacOSAgentCore/assets/preview-memory.png" width="760" alt="Blip 多会话智能关联抽屉预览" />
</p>

### 🔒 隐私可控，模型自由
* **多服务商独立配置**：原生支持 **DeepSeek**、**OpenAI**、**本地 Ollama** 以及任意 **OpenAI 兼容自定义接口**，各服务商模型名称与 API Key 相互隔离、自动保存，支持一键测试连通性。
* **高度可定制体验**：零滚动三栏设置页，支持自由录制全局快捷键、切换回答风格（极简 / 均衡 / 详尽）、编写多行自定义系统提示词。
* **本地安全与脱敏**：API Key 仅保存在本机 `0600` 权限私有文件中；自动屏蔽密码管理器窗口并对敏感内容本地脱敏。

---

## 快捷键一览

| 快捷键 | 说明 |
| :--- | :--- |
| `⌥⇧Space` | 全局划词呼出 Blip 浮窗（可在设置页自由录制修改） |
| `⌘1` / `⌘2` / `⌘3` | 在浮窗中一键触发「解释 / 翻译润色 / 总结要点」 |
| `ESC` | 瞬间收起浮窗（未固定时点击外部也会自动收起） |
| `⌘W` / `⌘Q` | 关闭设置窗口 / 退出 Blip |

---

## 快速安装（macOS 14.0+）

### 方式一：终端一键安装并启动（推荐）
```bash
curl -fsSL https://raw.githubusercontent.com/shuaihu-hao/blip/main/MacOSAgentCore/scripts/install-remote.sh | bash
```

### 方式二：下载 DMG 安装包
点击直接下载 [Blip-1.1.0.dmg](https://github.com/shuaihu-hao/blip/releases/download/v1.1.0/Blip-1.1.0.dmg)，双击后将 `Blip.app` 拖入 `Applications` 即可。

---

## 3 步上手

1. **配置模型**：点击顶部菜单栏 **Blip** 图标 → **设置模型与 API Key...**，选择 DeepSeek / OpenAI / 本地 Ollama 或自定义接口并填入 Key（可点击「测试连通性」验证）。
2. **开启辅助功能权限**：在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 **`Blip`**，即可自动抓取跨应用选中文本与光标坐标。
3. **开始划词提问**：在任意应用中选中一段文字，按下 **`⌥⇧Space`**，立即体验。
