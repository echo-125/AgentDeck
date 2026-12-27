# AgentDeck

AgentDeck 是局域网语音输入工具：iPhone 4s / iOS 6 负责录音并通过 TCP 发送 PCM，Windows 桌面端支持本地 **`whisper-server`（Whisper GGML）** 与 **`llama-server`（Qwen3-ASR GGUF + mmproj）** 双后端识别，再把文本安全投递到当前光标位置，并支持从手机端直输退格、回车与中文逗号/句号。

## 界面预览

| 双端总览（Windows 悬浮窗 + iOS 6 四套异构皮肤与上滑取消） | iOS 6 设置页（实时连接横幅 + 布局缩略选择器） |
| :---: | :---: |
| <img src="docs/images/latest-heterogeneous-and-desktop.png" alt="AgentDeck 双端总览" width="540" /> | <img src="docs/images/settings-upgraded.png" alt="AgentDeck iOS 6 设置页" width="460" /> |

## 核心特性

- **Windows 桌面端（`desktop-ime/`，Rust + 原生 Win32）**：零重型框架、低内存、Per-Monitor-V2 DPI 自适应；双本地 ASR 后端、确定性术语/拼音修正、5 重前台安全守卫与全格式剪贴板保护、常驻置顶不抢焦点的胶囊/悬浮球迷你窗（悬浮球带极简麦克风标）。详情见 [docs/DESKTOP_CLIENT_OVERVIEW.md](docs/DESKTOP_CLIENT_OVERVIEW.md)。
- **iOS 6 客户端（`ios6-app/`，Objective-C / armv7）**：兼容 iOS 6.1.3（320×480pt / 320×568pt），提供 **4 套异构布局皮肤**（经典拟物 / 工业随身听 / 赛博战术台 / 极光光球）、矢量居中标点微键、2 行可展开最近识别浮层、跟手上滑取消动效 HUD、精准短脉冲震动与合成 PCM 音效、以及含实时状态横幅与诊断工具的完整设置页。
- **SpringBoard Home 键插件（`ios6-tweak/`）**：支持长按说话、短按开关与仅触屏三种模式，内置锁屏/通话守卫与 `/var/mobile/agentdeck_tweak.off` 紧急关闭开关。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `desktop-ime/` | Rust + 原生 Win32 桌面端（正式实现） |
| `ios6-app/` | iOS 6 App，`com.he2000.agentdeck` |
| `ios6-tweak/` | SpringBoard Home 键 Tweak，`com.he2000.agentdeck.tweak` |
| `proto/voice-device-v2.md` | 帧格式、状态转换、容量与超时约定 |
| `docs/CHANGELOG.md` | v1.0–v1.3 合并变更记录 |
| `docs/DESKTOP_CLIENT_OVERVIEW.md` | 桌面端架构、界面与工作流总览 |
| `docs/MODEL_RECOMMENDATIONS.md` | 本地 ASR 模型对比与双后端指南 |
| `docs/FROZEN_AGENT_INTEGRATION.md` | 已冻结的未来 Agent 联动设计 |
| `legacy/` | 已归档、不参与构建的 VoiceMic PoC（切勿与 v1 Tweak 叠加安装） |
| `scripts/` | 打包辅助、部署与验证脚本 |
| `MANUAL-TEST.md` | 桌面端与真机验收清单 |

## 桌面端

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

## iOS 6 端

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

- 协议在 v2 基础上向后兼容扩展了 `0x09 KEY_ACTION`（`backspace` / `enter` / `comma` / `period`，`repeat` `1..=10`，payload ≤ `256 B`），受自动上屏开关与前台安全守卫约束。
- 服务端限制并发连接数、ASR 并发、单句时长与 PCM 总量；iOS 6 App 默认连续失败 10 次后暂停自动重连。
- 调试深链与自动截图仅在 Debug 构建存在；正式包只保留普通打开与 `settings` 入口。
- 真机音频、麦克风、剪贴板、SpringBoard 按键与视觉验收步骤见 [MANUAL-TEST.md](MANUAL-TEST.md)。
