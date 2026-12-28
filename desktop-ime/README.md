# AgentDeck v1 — 正式版桌面语音输入法

Rust + 原生 Win32 GUI（`windows-rs`）+ 常驻不抢焦点迷你悬浮窗 + 系统托盘。单可执行文件，不依赖 Web 后台。
ASR 模型跑在独立的 `whisper-server.exe`（默认）或 `llama-server.exe`（可选，Qwen3-ASR GGUF + `mmproj*.gguf`）进程里，所以本体的常驻内存保持在个位数 MB。完整架构与配置说明见 [docs/DESKTOP_CLIENT_OVERVIEW.md](../docs/DESKTOP_CLIENT_OVERVIEW.md)。

## 快速开始

```powershell
cd desktop-ime
cargo build --release
.\target\release\agentdeck-ime.exe
```

首次启动会在 exe 同目录生成 `config.toml`（所有参数都在里面，可直接编辑）。
模型和推理二进制的默认路径分别是 exe 同目录的 `models\` 和
`runtime\whisper-cuda\Release\whisper-server.exe`，可在「模型管理」页改；已有配置里的
自定义路径保持不变。

## 上手测试步骤

1. **确认服务就绪**：窗口顶部状态栏出现 `●就绪 · ggml-large-v3-turbo-q5_0.bin`。
   首次启动要加载 547 MB 模型，约 10–20 秒。
2. **没有手机也能测**：「监控与记录」页点 **导入 WAV**，选
   `tests/fixtures/zh-test.wav`。
   识别结果会出现在历史列表，并自动上屏到当前焦点窗口。
3. **验证光标上屏**：先点开记事本 / 浏览器输入框 / 终端，再点「导入 WAV」。
   状态栏会显示 `已上屏 → notepad.exe (Ctrl+V)，剪贴板已还原`。
4. **验证剪贴板无痕**：上屏前先复制一段文字，上屏后按 `Ctrl+V`，应粘回原来那段。
5. **切换上屏模式**：点右上角 `自动上屏: 开` 变 `关`，此后只转写不投递。
6. **托盘与迷你悬浮窗**：点窗口右上角 `×` 只是隐藏到托盘；右键托盘图标可打开主窗口 / 切换自动上屏 / 显示迷你悬浮窗 / 启停 ASR 服务 / 退出。常驻置顶迷你窗（胶囊 `148×34` / 悬浮球 `44×44`）不抢焦点，支持拖动吸附、双击显隐主窗口与右键快捷切换。
7. **手机接入**：在「监控与记录」页看到 `监听 192.168.1.100:7801`，把该地址和端口填进
   iOS App。手机一连接，设备列表会出现 `iPhone 4s [ios6] ... v2`。

命令行验证（不需要 GUI 交互）：

```powershell
pwsh -File scripts/send-wav.ps1 -Wav desktop-ime/tests/fixtures/zh-test.wav
```

## 协议

`proto/voice-device-v2.md`。v2 在 v1 的 5 字节帧上增加了可选的 `HELLO` / `HELLO_ACK`
（`0x07` / `0x08`）以及远程按键扩展 `KEY_ACTION`（`0x09`：`backspace` / `enter` / `comma` / `period`，
标点走 `KEYEVENTF_UNICODE` 零剪贴板直输）。**v1 客户端不握手也能照常推流**。

## 实测数据（本机 RTX 3070 Laptop）

| 指标 | 数值 |
| --- | --- |
| 可执行文件 | 670 KB（单文件，无运行时依赖） |
| 空闲工作集 | **1.9 MB**（30 s 后由空闲修剪生效） |
| 空闲私有内存 | 0.5 MB |
| 转写后工作集 | 5.2 MB |
| 4.15 s 中文语音识别 | 485–790 ms |
| `whisper-server` 显存 | 约 7.7 GB / 8 GB（模型本身，独立进程） |

## 已修掉的坑

- **子进程变孤儿**：用 Job Object（`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`）绑定
  `whisper-server`，主进程被强杀 / 控制台关闭 / panic 时子进程一起退出。端口上的
  其他进程只做诊断、不再按命令行子串查杀。**这一条必须保留**，否则反复重启会累积
  多个 server 把显存吃光。
- **标签页不切换**：`TCM_GETCURSEL` 要发给 tab control，发给 frame 窗口只会拿到 -1。
- **控件幽灵残影**：`WM_ERASEBKGND` 必须真的擦背景；`WM_CTLCOLORSTATIC` 不能返回
  `HOLLOW_BRUSH`，否则静态控件移动后旧文字会留在屏幕上。
- **参数页标签重叠**：三列布局每列要有自己的 x 起点，标签宽度要用
  `GetTextExtentPoint32W` 实测而不是猜。
- **规则编辑器挤成一行**：Win32 多行 EDIT 只认 CRLF，`format_rules` 必须用 `\r\n`。
- **IP 显示成 198.18.0.1**：那是 Clash/VPN 的 fake-IP 段，手机连不上。改用
  `GetAdaptersAddresses` 枚举适配器，优先物理以太网/Wi-Fi，排除 198.18/15 与链路本地。

## 安全边界

- 焦点在**桌面 / 任务栏**（`Progman` / `WorkerW` 等）→ 拒绝投递并提示，不盲投。
- 焦点在**本工具自己的窗口** → 跳过投递（避免覆盖正在校对的文本）。
- 焦点在**全屏应用**（游戏 / 视频 / 演示）→ 跳过投递，避免 `Ctrl+V` 触发游戏内动作。
- 剪贴板是**非文本**内容（图片 / 文件）时先保存可复制格式，再在事务结束后还原；
  遇到无法无损保存的格式就在覆写前中止，并如实报告未上屏或未还原。

## 目录

| 路径 | 内容 |
| --- | --- |
| `src/protocol.rs` | v2 帧编解码 |
| `src/net.rs` | TCP 接入、设备会话表、适配器枚举 |
| `src/audio.rs` | WAV 封装 + 能量门限 / 裁剪 / 归一化 |
| `src/asr.rs` | `AsrEngine` trait + `whisper-server` / `llama-server` 双后端 |
| `src/correct.rs` | 术语替换、`rules.txt` 热加载、`pinyin.txt` 模糊拼音修正、短句去尾标点 |
| `src/engine.rs` | 模型发现、`mmproj` 自动配对、启停、导入、显存查询 |
| `src/pipeline.rs` | 预处理 → ASR → 术语修正 → 上屏 |
| `src/win/inject.rs` | 5 重安全守卫、全格式剪贴板保护、Unicode 直输与远程按键 |
| `src/win/job.rs` | 子进程生命周期绑定 |
| `src/win/log.rs` / `mem.rs` | 1 MiB 滚动日志与 30 s 工作集裁剪 |
| `src/ui/` | 主窗口（三 Tab）、迷你悬浮窗（`mini_window.rs`）、穿透胶囊（`overlay.rs`） |
| `tests/` | 注入 e2e、协议 e2e、真实模型链路 |

## 测试

```powershell
cargo test --offline                     # 全量离线单测与集成测试
cargo test --release --test pipeline_live -- --ignored --nocapture   # 真实模型
cargo clippy --offline --all-targets     # 零警告
```
