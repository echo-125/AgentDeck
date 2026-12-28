# AgentDeck Modern（iOS 15.0+ 原生客户端）

面向现代 iPhone 的纯原生零第三方依赖 SwiftUI 客户端，完整对齐 `docs/AGENT_CLIENT_INTEGRATION.md` 与 `docs/PROTOCOL.md`（`voice-device-v2.1` WebSocket + HTTP REST 网关）。

## 特性总览

- **最低系统**：iOS 15.0+（纯原生 Swift 5.9 + SwiftUI + UIKit 桥接 + `AVAudioEngine` + `URLSessionWebSocketTask` + `Vision` + `PhotosUI`，无 CocoaPods / 无外部 SPM 依赖）。
- **零工程文件污染**：通过 `XcodeGen`（[`project.yml`](project.yml)）在 GitHub Actions `macos-latest` 动态生成 `.xcodeproj` 并产出无签名 `.ipa`。
- **协议对齐**：
  - UDP 局域网自动发现（端口 `7801`，探测魔术字节 `AGENTDECK_DISCOVER_V1`）。
  - WebSocket `v2.1`（`ws://<host>:7802/ws` + 可选 `?token=`）：持久化 `device_id`、`hello` / `hello_ack` 握手、10s `ping`/`pong` RTT 计算、退后台断连与回前台重连、`server_state` 实时同步、`control` 双向开关控制、`audio_start` / PCM 二进制流 / `audio_stop` / `audio_cancel`、`key_action`、`text_action`。
  - HTTP REST 图片上传：`POST /api/v1/image`（带 `Authorization: Bearer <token>` 与 `Content-Type: image/jpeg`），后台线程修正 EXIF 朝向并缩放至长边 `≤ 1920px`、JPEG `0.84` 压缩（严格 `≤ 12 MiB`）。
- **现代极简操控台**：
  - 顶部状态栏：连接脉冲点 + 主机切换/重连 + 模型/RTT + **`自动回车` / `自动上屏`** 一键胶囊 + 设置入口（开启调试模式时额外显示橙色 **`DBG`** 按钮）。
  - 精简最近记录卡：默认显示最新 2 条（点击复制），支持 `.sheet` 展开全部 50 条（搜索、复制、重发到 PC）。
  - 双模式操控区：
    - **编辑台**：左侧 3×2 标点/方向键（按住连发），右侧退格（按住连删）与回车；下方 4 枚快捷胶囊（**拍照/相册**、**扫字 OCR**、**发剪贴板**、**撤销**）。
    - **短语板**（Mini Stream Deck）：2 列自定义指令卡片网格，支持新增/长按编辑/删除与附带回车开关，持久化于 `UserDefaults`。
  - 底部 **按住说话** 触控台：`Canvas` 实时波形、录音时长、Taptic Engine 触觉反馈、**上滑取消**（发 `audio_cancel`）、**右滑锁定长录**、60s 上限保护。
- **内置无 Mac/Xcode 调试工具**（设置 → 开发者与调试）：
  - 500 条环形日志控制台（分类筛选、关键词搜索、复制、导出 `.txt`、直发到电脑输入区）。
  - 手动协议探针（UDP 扫描、`/health`、`/status`、文本、`KEY_ACTION`、1×1 测试图片、1 秒 440Hz 合成测试音频全链路）。
  - 顶部实时遥测浮标（`内存MB | WS状态 | RTT | RMS | 分片数`）。
  - 崩溃日志落盘（`NSSetUncaughtExceptionHandler` + POSIX 信号）。

## 下载与安装无签名 `.ipa`

1. 打开本仓库 GitHub **Actions** → 选择 **Build iOS Modern Unsigned IPA** 工作流。
2. 进入最新绿色运行记录，在 **Artifacts** 区域下载 `AgentDeckModern-iOS15-unsigned-ipa`，解压得到 `AgentDeckModern-iOS15-unsigned.ipa`。
3. 使用您常用的手动签装工具（如 AltStore / Sideloadly / SideStore / TrollStore 等）安装到 iPhone。
   - 本包未启用 iCloud / App Groups / Push 等任何受限 Entitlements，兼容绝大多数免签与自签工具。
4. 首次打开时请允许 **局域网访问**、**麦克风**、**相机/相册** 权限。

> 若需要重新生成 AppIcon 图标，可在本机运行：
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
