# AgentDeck Modern（iOS 15.0+ 原生客户端）

面向现代 iPhone 的纯原生零第三方依赖 SwiftUI 客户端，完整对齐 [`docs/AGENT_CLIENT_INTEGRATION.md`](../docs/AGENT_CLIENT_INTEGRATION.md) 与 [`docs/PROTOCOL.md`](../docs/PROTOCOL.md)（`voice-device-v2.1` WebSocket + HTTP REST 网关）。

## 特性总览

- **最低系统与构建方式**：iOS 15.0+（Swift 5.9 + SwiftUI + UIKit 桥接 + `AVAudioEngine` + `URLSessionWebSocketTask` + `Vision` + `PhotosUI` + `Speech`，零 CocoaPods / 零外部 SPM 依赖）。通过 `XcodeGen`（[`project.yml`](project.yml)）在 GitHub Actions `macos-latest` 动态生成 `.xcodeproj` 并产出无签名 `.ipa`。
- **Kumone 视觉系统与流畅性能**：
  - 强调红 `#EC4949`、自适应浅/深色环境渐变背景与录音底部呼吸红光；
  - 4 档玻璃材质：Swift 6.2+ / iOS 26 自动升级原生 `.glassEffect`，iOS 15–18 回退 `Material` + 细高光描边；真毛玻璃严格收敛于顶层 4 处，内层按键/符号格/短语卡使用轻量纯色半透明 `adKeySurface` / `adChipSurface`（零模糊过绘）；
  - 独立 `AudioMeterStore` 隔离 25–30 Hz 声波/计时/遥测刷新；三个操控面板常驻 `ZStack` 切换，保留滚动位置且不锁死手势。
- **双模语音识别与二合一悬浮胶囊**：
  - 一键切换 **`PC 本地 ASR`**（Whisper / Qwen3）与 **`iOS 语音识别`**（`SFSpeechRecognizer("zh-CN")`，支持离线优先开关与自动在线回退、iOS 16+ 自动标点、内置及自定义开发术语 `contextualStrings`）。
  - 支持 **草稿审改模式（默认开）** 与 **极速直发模式**：PC 引擎自动携带 `inject: false` 回传草稿不抢先上屏；iOS 引擎实时流式出字至底部输入框。
  - 底部悬浮胶囊（仿 `PlayerBar`）：空且未聚焦态合并左红圆与中部区域为宽大按住说话热区（右侧独立键盘按钮切换打字）；录音状态卡悬浮于胶囊上方（零布局跳变），`.global` 坐标防误触（`28pt` 死区、`1.2×` 主轴锁、`-40..-95pt` 进度提示、`-95pt` 上滑取消 + `-65pt` 滞回、`+80pt` 右滑锁定长录）；统一非线性 RMS 映射驱动 `28` 柱动态声波。
- **编辑台 / 符号板 / 短语板**（可拖拽毛玻璃药丸标签栏切换）：
  - **编辑台**：3×2 标点/方向键（按住连发）、退格（按住连删）、渐变红回车、高频符号横向货架、4 枚快捷胶囊（**拍照/相册**、**扫字 OCR**、**发剪贴板**、**撤销**）。
  - **符号板**：**序号符**（智能递增 `1.→2.→3.`，带一键 **`↺ 重置`** 按钮与原生长按菜单）、**成对括号与引号**（可选输入后光标自动左移居中）、**中文标点**、**编程与效率符号**；自动判断「写入草稿光标处 / 直发电脑光标」。
  - **短语板**：快捷键横向货架（`Tab` / `Esc` / `Space`）+ 2 列自定义指令卡片网格，支持新增/原生菜单编辑与删除。
- **可调节震动反馈（`ADHapticManager`）**：设置页支持开关、`轻柔 / 清脆 / 标准 / 强劲` 4 档风格、`20%–100%` 连续强度滑块与 **`点击试震`**。
- **高对比度精简 Toast**：灵动岛式不透明深色悬浮胶囊（不透字重影、固定 `.allowsHitTesting(false)`），自动提炼 PC 端长诊断串为清爽短提示（完整原文保留于历史详情与调试日志）。
- **协议对齐**：
  - UDP 局域网自动发现（`7801`，`AGENTDECK_DISCOVER_V1`）。
  - WebSocket `v2.1`（`ws://<host>:7802/ws` + 可选 `?token=`）：持久化 `device_id`、`hello` / `hello_ack`、10s `ping`/`pong` RTT、`server_state` 实时同步、`control` 双向开关、`audio_start`（含可选 `inject`）/ PCM / `audio_stop` / `audio_cancel`、`key_action`、`text_action`。
  - HTTP REST 图片上传：`POST /api/v1/image`（`Bearer <token>`、`image/jpeg`），后台修正 EXIF 并缩放至长边 `≤ 1920px`、JPEG `0.84`（严格 `≤ 12 MiB`）。
- **内置无 Mac/Xcode 调试工具**（设置 → 开发者与调试）：
  - 500 条环形日志控制台（分类筛选、关键词搜索、复制、导出 `.txt`、直发到电脑输入区）。
  - 9 项手动协议探针（UDP 扫描、`/health`、`/status`、文本、`KEY_ACTION`、1×1 测试图、440Hz 合成音频、`inject: false` 草稿模式、iOS 语音识别）。
  - 顶部实时遥测浮标（`内存MB | WS状态 | RTT | RMS | 分片数`）与崩溃日志落盘。

## 云端自动递增版本号规则

[`.github/workflows/ios-modern-ipa.yml`](../.github/workflows/ios-modern-ipa.yml) 每次构建时会自动读取 [`project.yml`](project.yml) 中的 `MARKETING_VERSION`（当前基准 `1.4.0`），并计算：

- `CFBundleShortVersionString` = `<MAJOR>.<MINOR>.<GITHUB_RUN_NUMBER>`（例如 `1.4.12`）
- `CFBundleVersion` = `<GITHUB_RUN_NUMBER>`（例如 `12`）
- 产物文件名与 Artifact 名：`AgentDeckModern-v1.4.<run_number>-unsigned.ipa`
- App 内「设置 → 关于」与握手字段 `hello.client_version` 均从 `Bundle.main.infoDictionary` 动态读取并显示为 `v1.4.xx (build xx)`。

详见仓库根目录 [`AGENTS.md`](../AGENTS.md)。

## 下载与 TrollStore / 手动安装

1. 打开本仓库 GitHub **Actions** → 选择 **Build iOS Modern Unsigned IPA** 工作流。
2. 进入最新绿色运行记录，在 **Artifacts** 区域下载 `AgentDeckModern-v1.4.<run>-unsigned-ipa`，解压得到 `AgentDeckModern-v1.4.<run>-unsigned.ipa`。
3. 通过 **TrollStore**（免签直装，推荐）或 AltStore / Sideloadly / SideStore 覆盖安装到 iPhone。
   - 本包未启用 iCloud / App Groups / Push 等任何受限 Entitlements。
4. 首次打开时请允许 **局域网访问**、**麦克风**、**语音识别**（使用 iOS 引擎时）、**相机/相册** 权限。

> 若需重新生成 AppIcon 图标，可在本机运行：
> ```bash
> python ios-modern/generate_icons.py
> ```

## 快捷指令 / 背面轻点 URL Scheme

App 已注册 `agentdeck-ios://`，可直接配合 iOS「快捷指令」与「辅助功能 → 触控 → 轻点背面」使用：

| URL | 作用 |
| --- | --- |
| `agentdeck-ios://send-clipboard` | 读取 iPhone 当前剪贴板（文本或图片）直接发往 PC |
| `agentdeck-ios://ocr` | 打开拍照/相册选择并运行本地离线 Vision OCR |
| `agentdeck-ios://record` | 进入 App 并立即开启锁定长录 |
| `agentdeck-ios://text?content=继续&enter=1` | 直接向 PC 光标注入指定文本（`enter=1` 附带回车） |

## 电脑端连接说明

- 电脑端默认 TCP / UDP 发现端口：`7801`
- 电脑端默认 HTTP / WebSocket 网关端口：`7802`
- 若电脑端 `config.toml` 配置了 `auth_token`，请在 App「设置 → 电脑端主机」中填入相同的 Auth Token。
- 若使用 `PC` 引擎的「识别结果先入输入框（草稿审改）」模式，请确保 Windows 桌面端已升级到包含 commit `6c0827e` 及之后的构建。
