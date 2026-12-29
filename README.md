# AgentDeck

AgentDeck 是局域网多设备语音输入与遥控工具：任意局域网设备（现代 iPhone / iOS 15+、iPhone 4s / iOS 6、Android、Web/PWA、ESP32、桌面脚本等）可通过 **TCP `v2.1` 二进制协议（7801）**、**WebSocket（`ws://<pc>:7802/ws`）** 或 **HTTP REST API（`http://<pc>:7802/api/v1/*`）** 接入 Windows 桌面端；PC 端统一负责本地 **`whisper-server`（Whisper GGML）** / **`llama-server`（Qwen3-ASR GGUF + mmproj）** 双后端识别、文本后处理、安全注入、智能图片剪贴板/自动粘贴、单句草稿审改（`inject: false`）与状态同步。

## 三端架构全景

| 端 | 目录 | 技术栈 | 核心能力 |
| --- | --- | --- | --- |
| **Windows 桌面中枢** | [`desktop-ime/`](desktop-ime/) | Rust + 原生 Win32（零重型框架） | UDP/TCP `v2.1`（`7801`）、HTTP REST + WS 网关（`7802`）、Whisper/Qwen3 双后端 ASR、智能传图、`inject: false` 单句草稿覆盖、4 选项卡界面与迷你悬浮窗、开机自启 |
| **iOS 15+ 现代客户端** | [`ios-modern/`](ios-modern/) | Swift 5.9 + SwiftUI + UIKit 桥接（零第三方依赖） | Kumone 风格毛玻璃 / iOS 26 Liquid Glass 渐进增强、PC/iOS 双模语音识别与草稿审改、底部二合一悬浮胶囊、编辑台/符号板/短语板、可调节震动、离线 Vision OCR、URL Scheme 快捷指令、内置无 Mac 调试台、GitHub Actions 自动递增版本号无签名 `.ipa` 云构建 |
| **iOS 6 经典真机客户端** | [`ios6-app/`](ios6-app/) + [`ios6-tweak/`](ios6-tweak/) | Objective-C / armv7 + Theos | 兼容 iOS 6.1.3、5 套异构皮肤（含「经典增强」方向键/撤销/拍照传图）、上滑取消 HUD、精准脉冲震动与合成音效、SpringBoard Home 键插件 |

## 界面预览

| 双端总览（Windows 悬浮窗 + iOS 6 四套异构皮肤与上滑取消） | iOS 6 设置页（实时连接横幅 + 布局缩略选择器） |
| :---: | :---: |
| <img src="docs/images/latest-heterogeneous-and-desktop.png" alt="AgentDeck 双端总览" width="540" /> | <img src="docs/images/settings-upgraded.png" alt="AgentDeck iOS 6 设置页" width="460" /> |

## 核心特性

- **Windows 桌面端与多设备接入底座（`desktop-ime/`）**：
  - **开放多协议服务**：UDP 自动发现（`7801`）、TCP `v2.1`（`7801`，支持 `0x01..0x0E` 与 `IMA-ADPCM` 4:1 压缩）、HTTP/1.1 + RFC 6455 WebSocket 网关（`7802`，含可选 `auth_token` 鉴权与 CORS），全采样率/双声道自动重采样至 `16 kHz / 16-bit / mono`，并在 `AUDIO_START` / `audio_start` 支持可选 `inject: false` 跳过单句自动上屏以配合手机端草稿审改。
  - **4 选项卡界面与悬浮窗**：监控与记录 / 模型管理 / 参数微调 / **系统设置**（含按用户 `HKCU` 开机自启 `--minimized`、网关与鉴权、收图行为）；常驻置顶不抢焦点胶囊/悬浮球迷你窗。
  - **智能传图与安全守卫**：零依赖 `gdiplus.dll` 解码 JPEG/PNG/BMP 写 `CF_DIB` 剪贴板，结合 `GetGUIThreadInfo` + COM `IUIAutomation` 检测输入区自动 `Ctrl+V`（无光标则保留剪贴板并提示）；统一复用进程级互斥锁、5 重前台安全守卫与全格式剪贴板保护。详情见 [docs/DESKTOP_CLIENT_OVERVIEW.md](docs/DESKTOP_CLIENT_OVERVIEW.md)。
- **iOS 15+ 现代客户端（`ios-modern/`）**：
  - **Kumone 视觉与极速性能**：`#EC4949` 强调色、自适应浅/深色环境渐变与录音呼吸红光、iOS 26 `.glassEffect` / iOS 15–18 `Material` 渐进增强（真毛玻璃严格收敛于顶层 4 处，内层按键零模糊）、可拖拽毛玻璃药丸标签栏切换 **编辑台 / 符号板 / 短语板**。
  - **双模语音与草稿审改**：支持 `PC 本地 ASR` 与 `iOS SFSpeechRecognizer`（离线优先、自动回退在线、iOS 16+ 自动标点、开发术语词表）一键切换；底部二合一悬浮胶囊提供宽大按住说话热区、无跳变浮动声波卡（`.global` 坐标防误触、上滑取消、右滑锁定）以及光标感知多行草稿编辑。
  - **效率工具与免 Mac 排错**：智能递增序号符（带一键重置与原生菜单）、成对括号光标居中、离线 Vision OCR、剪贴板发射、可调节震动（4 种风格 + 20%–100% 强度 + 试震）、`agentdeck-ios://` 快捷指令、内置日志台/协议探针/遥测条/崩溃落盘。详情见 [ios-modern/README.md](ios-modern/README.md)。
- **iOS 6 客户端与 Tweak（`ios6-app/` + `ios6-tweak/`）**：兼容 iOS 6.1.3（320×480pt / 320×568pt），提供 **5 套异构布局皮肤**（经典拟物 / 经典增强 / 工业随身听 / 赛博战术台 / 极光光球），「经典增强」内置 3×2 方向/功能键、撤销与拍照/选图传电脑；SpringBoard Home 键插件支持长按说话、短按开关与仅触屏三种模式。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `desktop-ime/` | Rust + 原生 Win32 桌面端（正式实现） |
| `ios-modern/` | iOS 15.0+ 原生 SwiftUI 客户端（XcodeGen + GitHub Actions 自动版本云构建） |
| `ios6-app/` | iOS 6 App，`com.he2000.agentdeck` |
| `ios6-tweak/` | SpringBoard Home 键 Tweak，`com.he2000.agentdeck.tweak` |
| `.github/workflows/` | `ios-modern-ipa.yml`（macOS 云端自动递增版本号打包无签名 `.ipa`） |
| `AGENTS.md` | 仓库级协作规范（版本自动递增、iOS 15 红线、产物落位规则） |
| `proto/voice-device-v2.md` | 帧格式、状态转换、容量与超时约定 |
| `docs/PROTOCOL.md` | 开放接入协议规范（UDP / TCP `v2.1` / HTTP REST / WebSocket / `IMA-ADPCM` / `inject`） |
| `docs/AGENT_CLIENT_INTEGRATION.md` | 面向外部 AI Agent 的自包含客户端接入指南与参考代码 |
| `docs/DESKTOP_CLIENT_OVERVIEW.md` | 桌面端架构、界面、配置与工作流总览 |
| `docs/CHANGELOG.md` | v1.0–v1.4.x 合并变更记录 |
| `docs/MODEL_RECOMMENDATIONS.md` | 本地 ASR 模型对比与双后端指南 |
| `docs/FROZEN_AGENT_INTEGRATION.md` | 已冻结的未来 Agent 联动设计 |
| `legacy/` | 已归档、不参与构建的 VoiceMic PoC（切勿与 v1 Tweak 叠加安装） |
| `scripts/` | 打包辅助、部署与验证脚本 |
| `MANUAL-TEST.md` | 桌面端与真机验收清单 |

## 快速开始

### Windows 桌面端

需要 Windows 与 Rust 工具链（MSRV `1.80`）。

```powershell
cd desktop-ime
cargo test --offline
cargo clippy --offline --all-targets -- -D warnings
cargo build --offline --release
```

一键打包绿色版与单文件安装器（输出 `dist/AgentDeck/AgentDeck.exe` 与 `dist/AgentDeck-Setup.exe`，支持桌面/开始菜单快捷方式与 `/S` 静默安装）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\package-windows.ps1
```

首次启动会在 exe 同目录生成 `config.toml`；模型与后端程序默认放在同目录 `models\` 与 `runtime\`（模型需自行准备，详见 [docs/MODEL_RECOMMENDATIONS.md](docs/MODEL_RECOMMENDATIONS.md)）。

### iOS 15+ 现代客户端（云端构建无签名 `.ipa`）

无需本机 Mac / Xcode，推送至 `ios-modern/**` 或在 GitHub Actions 手动触发 **Build iOS Modern Unsigned IPA** 即可自动递增版本号（`v1.4.<run_number>`）并产出 `AgentDeckModern-v1.4.<run_number>-unsigned.ipa`（支持 TrollStore 等工具直接安装）。详情见 [ios-modern/README.md](ios-modern/README.md)。

### iOS 6 经典真机端

需要 WSL/Linux 上的 Theos 与 iOS 6.1 SDK，构建产物输出至 `packages/`：

```bash
cd ios6-app
make clean package FINALPACKAGE=1 THEOS=/path/to/theos

cd ../ios6-tweak
make clean package FINALPACKAGE=1 THEOS=/path/to/theos

cd ..
bash scripts/verify-step1.sh
```

部署默认严格校验主机密钥，不会卸载活跃 v1 Tweak；旧设备所需的 `ssh-rsa` / legacy Kex / `scp -O` 仅在 `DEVICE_PROFILE=ios6-legacy` 时启用。密码通过 `SSHPASS` 或 SSH key/agent 提供（本地开发可存入已忽略的 `.fixtures/device.local.env`），切勿写入代码或命令行：

```bash
DEVICE_IP=192.168.1.101 DEVICE_PROFILE=ios6-legacy \
  bash scripts/deploy-step1.sh [--clean-legacy-poc]
```

## 当前约束

- TCP 协议向后兼容 `v1`（无握手）与 `v2`（`0x01..0x09`），`v2.1` 扩展了 `0x0A..0x0E`（`AUDIO_CANCEL` / `TEXT_ACTION` / `SERVER_STATE` / `CONTROL` / `IMAGE_ACTION`）、`AUDIO_START.inject` 可选单句覆盖与 13 类安全按键（`repeat` `1..=10`）；服务端不会向未声明 `"state_sync"` 的旧客户端推送 `0x0C`。
- 默认端口：UDP 发现与 TCP 二进制 `7801`，HTTP REST / WebSocket 网关 `7802`；`auth_token` 为空时开放局域网，非空时受保护入口统一校验。
- 服务端限制并发连接数（32）、ASR 并发（2）、单句时长/音量（`60 s` / `16 MiB` PCM）与图片大小（`12 MiB`）；iOS 6 App 默认连续失败 10 次后暂停自动重连。
- 调试深链与自动截图仅在 iOS 6 Debug 构建存在；真机音频、麦克风、剪贴板、SpringBoard 按键与视觉验收步骤见 [MANUAL-TEST.md](MANUAL-TEST.md)。
