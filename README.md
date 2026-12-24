# AgentDeck v1

AgentDeck 是局域网语音输入工具：iPhone 4s / iOS 6 负责录音并通过 TCP 发送 PCM，
Windows 桌面端支持本地 **`whisper-server`（Whisper GGML）** 与 **`llama-server`（Qwen3-ASR GGUF + mmproj）** 双后端识别，再把文本粘贴到当前光标位置。

## 界面预览

| Windows 桌面端（紧凑模式，历史记录可折叠） | iPhone 4s / iOS 6 客户端 |
| :---: | :---: |
| <img src="docs/images/desktop.png" alt="AgentDeck Windows 桌面端" width="460" /> | <img src="docs/images/ios6.png" alt="AgentDeck iOS 6 客户端" width="240" /> |

| 路径 | 内容 |
| --- | --- |
| `desktop-ime/` | Rust + 原生 Win32 桌面端（正式实现） |
| `ios6-app/` | iOS 6 App，`com.he2000.agentdeck` |
| `ios6-tweak/` | SpringBoard Home 键 Tweak，`com.he2000.agentdeck.tweak` |
| `proto/voice-device-v2.md` | 帧格式、状态转换、容量与超时约定 |
| `legacy/` | 已归档、不参与构建的 VoiceMic PoC |
| `scripts/` | 打包辅助、部署与验证脚本 |
| `MANUAL-TEST.md` | 桌面端与真机验收步骤 |

早期根 README 描述的是 VoiceMic PoC；该实现现在仅在 `legacy/` 存档。PoC 和 v1
Tweak 会同时 hook SpringBoard 且共用默认端口，不能叠加安装。v1 Tweak 包已声明与
`com.he2000.voicemic.tweak` 冲突；需要清理旧 PoC 时显式传入 `--clean-legacy-poc`。

## 桌面端

需要 Windows 与 Rust 工具链。

```powershell
cd desktop-ime
cargo build --release
.\target\release\agentdeck-ime.exe
```

一键打包绿色版与单文件 Windows 安装器（生成 `dist/AgentDeck/AgentDeck.exe` 与 `dist/AgentDeck-Setup.exe`，支持桌面/开始菜单快捷方式与 `/S` 静默安装）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\package-windows.ps1
```

首次启动会在可执行文件旁写 `config.toml`。默认支持两个本地 ASR 后端（可在「模型管理」页自由切换，详情与实测对比见 [docs/MODEL_RECOMMENDATIONS.md](docs/MODEL_RECOMMENDATIONS.md)）：
- `whisper-server`（默认）：加载 `ggml-*.bin` Whisper 模型（调用 `POST /inference`）。
- `llama-server`（可选）：加载 `*.gguf` 多模态语音模型并自动配对同目录 `mmproj*.gguf`（如 `Qwen3-ASR-0.6B-Q8_0.gguf`，调用 `POST /v1/audio/transcriptions`）。

默认模型和 ASR 程序位于 exe 同目录的 `models\` 与 `runtime\`；已有配置里的自定义路径不会被覆盖。ASR 模型本身仍需用户自行准备，放入模型目录并在界面选择。

快速检查：

```powershell
cargo test --offline
cargo clippy --offline --all-targets -- -D warnings
cargo build --offline --release
```

真实模型测试默认 ignored，需要本机 CUDA 模型；交互式剪贴板测试也需要桌面会话。

## iOS 6 端

需要 WSL/Linux 上的 Theos 与 iOS 6.1 SDK。构建产物落在 `packages/`：

```bash
cd ios6-app
make clean package FINALPACKAGE=1 THEOS=/path/to/theos

cd ../ios6-tweak
make clean package FINALPACKAGE=1 THEOS=/path/to/theos

cd ..
bash scripts/verify-step1.sh
```

部署脚本默认不运行 `dpkg -r`，升级不会卸载正在使用的 v1 Tweak。它默认严格校验主机
密钥；旧设备所需的旧 Kex、`ssh-rsa` 和 `scp -O` 仅在
`DEVICE_PROFILE=ios6-legacy` 时启用。密码通过 `SSHPASS` 或 SSH key/agent 提供，
不要写进命令行。

```bash
DEVICE_IP=192.168.1.101 DEVICE_PROFILE=ios6-legacy \
  bash scripts/deploy-step1.sh [--clean-legacy-poc]
```

发布构建默认关闭 `capture` 等调试深链，所以部署后的自动截图可能只给出非致命警告。
完整功能、异常与真机场景见 [MANUAL-TEST.md](MANUAL-TEST.md)。

## 当前约束

- 协议在 v2 基础上向后兼容地扩展了 `0x09 KEY_ACTION`（远程 `backspace`/`enter`，受自动上屏开关与前景安全守卫约束），旧服务端会安全忽略未知帧。
- 服务端限制连接数、ASR 并发、单次录音时长与 PCM 总量，慢客户端会被断开。
- iOS 6 App 默认最多连续自动重连 10 次，达到上限后休眠等待用户手动点「重连」或修改地址端口。
- 调试深链、自动截图只在 Debug 构建存在；正式包只保留普通打开与设置入口。
- 桌面与 iOS 的关键并发路径有单元/集成测试；AudioQueue、麦克风、剪贴板格式、
  SpringBoard 按键和真机音频中断仍需按 `MANUAL-TEST.md` 在真实设备上验收。
