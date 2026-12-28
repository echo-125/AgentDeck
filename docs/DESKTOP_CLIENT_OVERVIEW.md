# AgentDeck Windows 桌面端（`desktop-ime`）功能、界面与工作流总览

> 本文档面向需要快速理解本项目的 AI 或开发者，汇总 `desktop-ime/` 的定位、模块结构、核心功能、用户界面、配置项与端到端工作流。所有行为与默认值均以当前代码为准。

---

## 1. 项目定位与技术栈

- **定位**：AgentDeck 是局域网语音输入工具。手机端（iPhone 4s / iOS 6 App + SpringBoard Tweak）负责录音并经 TCP 流式发送 PCM，Windows 桌面端（`agentdeck-ime`）接收音频、调用本地独立进程 ASR 服务转写、经确定性术语修正后将文本注入到当前光标所在窗口。
- **技术栈**：Rust 2021（MSRV `1.80`）+ 原生 Win32 GUI，零重型框架、无 WebView、无 GPU 上下文。
- **核心依赖**（[`desktop-ime/Cargo.toml`](../desktop-ime/Cargo.toml)）：`windows 0.58`、`serde`、`serde_json`、`toml`。
- **架构特点**：桌面端本体与 ASR 模型解耦，ASR 以子进程（`whisper-server` 或 `llama-server`）运行并绑定 Job Object；桌面端常驻内存极低。Release 构建启用 `windows_subsystem = "windows"`、`opt-level = "s"`、`lto = true`、`panic = "abort"`、`strip = true`。
- **便携式目录约定**（均相对于 `exe` 所在目录）：
  - `config.toml`：全部持久化配置（首次启动自动生成）。
  - `models/`：ASR 模型目录（`.bin` / `.gguf` / `.onnx`，自动忽略文件名包含 `instruct` 或 `mmproj` 的文件）。
  - `runtime/whisper-cuda/Release/whisper-server.exe`、`runtime/llama-cuda/llama-server.exe`：默认后端可执行文件。
  - `last.wav`：每次非静音识别时覆盖保存的预处理后音频（`save_last_wav = true`）。
  - `rules.txt` / `pinyin.txt`：可选外部热加载修正规则与拼音表。
  - `finetune/`：导出的微调样本目录。
  - `agentdeck-ime.log`：滚动日志（满 1 MiB 轮转为 `.log.1`）。

---

## 2. 模块地图

```text
desktop-ime/src/
├── main.rs            入口：DPI/通用控件初始化、日志、单实例互斥、自动启引擎、建窗、启动网络服务、定时裁剪工作集
├── lib.rs             库导出（供 tests/ 集成测试复用）
├── protocol.rs        voice-device-v2 5 字节帧头编解码、带总墙钟预算的可取消读取、AUDIO_START / KEY_ACTION 解析
├── net.rs             TCP 监听（默认 7801）、UDP 自动发现、每连接独立收发线程、有界队列、2 路 ASR 线程池、LAN IP 枚举
├── audio.rs           WAV 读写/校验、AdaptiveEnergyVad + SmoothedVad、静音裁剪与远场归一化
├── asr.rs             AsrEngine trait；WhisperHttp（/inference）与 LlamaHttp（/v1/audio/transcriptions）
├── correct.rs         确定性术语替换、rules.txt 上下文黑名单热加载、pinyin.txt 模糊近音修正、短句去句末标点
├── pipeline.rs        统一转写流水线：预处理 → ASR → 修正 → 入历史 → 上屏/调试提示（net/mic/import 复用）
├── engine.rs          ASR 子进程生命周期管理：扫描模型、自动配对 mmproj、端口占用检测、启停重启、显存查询、模型导入
├── state.rs           AppState 共享状态：Config、Store、EngineManager、设备会话表、LevelState、开关、阶段校准与通知合并
├── store.rs           内存历史（最多 60 条，含预处理后 PCM）与微调样本导出（WAV + JSONL + TSV）
├── config.rs          TOML 读写（原子临时文件替换 + 并发写串行锁 + NaN/越界清洗）
├── ui/
│   ├── layout.rs      全部控件 ID、DPI 无关 Rect、历史列宽与参数网格自适应列数计算
│   ├── main_window.rs 主窗口 WndProc、三选项卡布局、去噪状态行、异步探针/完成队列、托盘联动、定时器（700 ms）
│   ├── mini_window.rs 常驻置顶不抢焦点的胶囊/悬浮球迷你窗（32-bit ARGB DIB + UpdateLayeredWindow，含麦克风标与贴边吸附）
│   └── overlay.rs     鼠标所在显示器底部的置顶穿透式状态胶囊悬浮窗（启用迷你窗时默认自动抑制）
└── win/
    ├── mod.rs         UTF-16 转换与 PostMessageW 封装
    ├── inject.rs      前台安全守卫、全格式剪贴板备份/序列号校验还原、Ctrl+V/Ctrl+Shift+V/Unicode 直输、远程按键
    ├── tray.rs        系统托盘图标与右键菜单
    ├── mic.rs         WinMM waveIn/waveOut（16 kHz 单声道 16-bit PCM 本机测试麦与回放）
    ├── dialog.rs      文件选择对话框（导入 WAV / 导入模型）
    ├── job.rs         Job Object（KILL_ON_JOB_CLOSE），防止主进程异常退出后 ASR 占显存残留
    ├── log.rs         滚动日志
    └── mem.rs         每 30 s 裁剪一次工作集内存
```

---

## 3. 核心功能

### 3.1 局域网音频接入与设备管理（`protocol.rs` / `net.rs`）

- **帧协议（`voice-device-v2`）**：`[type:1B][payload_len:4B 大端][payload]`，单帧上限 `4 MiB`。
  - `0x01 AUDIO_START`：JSON `{rate, ch}`，支持 8–48 kHz / 1–2 ch，异常时回退 16 kHz 单声道。
  - `0x02 AUDIO_PCM`：16-bit 小端 PCM 音频分片。
  - `0x03 AUDIO_STOP`：提交本句识别。
  - `0x04 RESULT`：JSON `{ok, text, ms, err}`。
  - `0x05 PING` / `0x06 PONG`：心跳保活与 RTT 估算。
  - `0x07 HELLO` / `0x08 HELLO_ACK`：v2 握手与身份注册，整帧上限 `4 KiB`。
  - `0x09 KEY_ACTION`：协议扩展，支持远程 `backspace` / `enter` / `comma`（`，`）/ `period`（`。`）（payload ≤ `256 B`，`repeat` 钳制 `1..=10`），标点直输走 `KEYEVENTF_UNICODE` 零剪贴板通道，均受自动上屏开关与前台安全守卫约束。
- **向后兼容**：未发 `HELLO` 或首帧直接发 `AUDIO_PCM` 的 v1 客户端自动进入兼容模式。
- **UDP 局域网发现**：同端口监听 `AGENTDECK_DISCOVER_V1`，回复 `{"proto": 2, "server": "AgentDeck IME", "port": <tcp_port>}`。
- **会话与安全边界**：
  - 同 `device_id` 重连自动接管槽位并踢掉旧连接；所有会话更新与清理均校验 `ConnectionId` 归属。
  - 容量上限：最多 `32` 个并发连接、`2` 个 ASR 并发工作线程、`64` 个排队任务、单句 `60 s` 或 `16 MiB` PCM、每连接同时仅允许 `1` 个在途 ASR 任务。
  - 墙钟超时：首帧 `3 s`、单帧总时长 `15 s`、空闲 `120 s`；出站采用有界队列（`64` 帧 / `4 MiB + 64 KiB`），慢客户端会被主动断开。
  - 局域网地址枚举：排除回环、链路本地及 VPN/Clash fake-IP 段（`198.18.0.0/15`），优先排序物理以太网/Wi-Fi 的 `192.168.*` 地址。

### 3.2 本地双后端 ASR 管理（`engine.rs` / `asr.rs`）

- **`whisper-server`（默认）**：匹配 `.bin` 模型，调用 `POST /inference`（multipart 表单：`file`、`language`、`temperature`、`best_of`、`beam_size`、`prompt`、`response_format=json`）。
- **`llama-server`（可选）**：匹配 `.gguf` 模型（如 `Qwen3-ASR-0.6B-Q8_0.gguf`），自动在同目录按文件名主干与量化等级配对 `mmproj*.gguf` 音频投影文件，调用 OpenAI 兼容接口 `POST /v1/audio/transcriptions`。
- **启动参数**：
  - Whisper：`-m` / `--host 127.0.0.1` / `--port` / `-l` / `-t` / `-bo` / 可选 `-nf` / 可选 `-bs`。
  - Llama：`-m` / `--mmproj` / `--host 127.0.0.1` / `--port` / `-ngl 99` / `-c 4096` / `-t`。
- **可靠性**：
  - 启动前检测目标端口占用，并报告具体进程名与 PID（不会盲杀无关进程）。
  - 导入模型使用同盘临时文件 + `fsync` + 原子重命名。
  - `nvidia-smi` 显存查询（仅在「模型管理」页每 `5 s` 触发）与局域网 IP 探测（每 `15 s` 触发）均在后台线程异步完成，通过完成队列回传主线程。

### 3.3 音频预处理与 VAD（`audio.rs`）

- 按 `20 ms` 分帧计算 RMS。
- **`AdaptiveEnergyVad`**：取低 20% 帧能量估计噪底（若整段均匀响亮则视为未知噪底），双阈值滞回：`enter = max(noise * 3, base_rms)`、`keep = min(enter, max(noise * 2, base_rms * 0.65))`。
- **`SmoothedVad`**：默认 `prefill = 450 ms`、`onset = 60 ms`（过滤短促敲击）、`hangover = 450 ms`（保留尾音）；基线门限 `silence_rms = 0.0045`（适配桌面平放手机远场）、最短有效语音 `0.40 s`、裁剪前后留白 `150 ms`。
- **远场峰值归一化**：峰值低于 `0.40` 时放大至目标 `0.75`，增益上限默认 `8.0`（可开关）。
- 判定为静音或过短时直接跳过 ASR，不产生错误记录。

### 3.4 确定性文本后处理（`correct.rs`）

- **内置/GUI 术语规则**：不区分大小写、按 ASCII 词边界匹配（中文紧贴英文术语也可命中），规则集幂等。
- **外部 `rules.txt` 热加载**（按文件 mtime 自动重载）：
  - `错词 => 正词` 或 `错词:正词`。
  - `目标词|别名1|别名2 ~~~ 禁词1|禁词2`（上下文黑名单，检查命中位置左右 12 个字符）。
- **可选 `pinyin.txt` 模糊拼音修正**：同目录存在 `<汉字> <拼音>` 映射表时自动启用；近音对（`z/zh`、`c/ch`、`s/sh`、`l/n`、`f/h`、`an/ang`、`en/eng`、`in/ing` 等）替换代价计 `0.5`。
- **短句去句末标点**：语义单元（汉字计 1，连续英文/数字词计 1）≤ `trash_punc_thresh`（默认 `8`，`0` 禁用）时移除末尾 `。，、.,;；`，保留问号/感叹号。

### 3.5 安全文本注入与远程按键（`win/inject.rs`）

- **进程级互斥锁**包裹整个注入事务（与 `write_text()` / `read_text()` 共用），避免并发剪贴板竞争。
- **单次采样前台窗口**并执行 5 重安全守卫：无窗口、本工具主窗口/`#32770` 对话框、桌面/任务栏等 Shell 类、无边框全屏应用（非最大化但覆盖整个显示器）、更高完整性级别（UIPI 管理员窗口）均会拒绝盲投并在状态栏说明原因。
- **每应用投递策略**（大小写不敏感匹配进程名）：
  - `paste_apps`（默认微信 / Telegram / QQ）：强制剪贴板粘贴，优先级高于 `direct_apps`。
  - `direct_apps`：直接使用 `KEYEVENTF_UNICODE` 逐批输入（换行转为 `VK_RETURN`），不碰剪贴板。
  - `ctrl_shift_v_apps`（默认 Windows Terminal、mintty、Alacritty、WezTerm、VS Code、Cursor、JetBrains 系列、Notepad++ 等）：使用 `Ctrl+Shift+V`，其余程序用 `Ctrl+V`。
  - `enter_apps`：投递后自动追加回车（叠加全局 `auto_enter`）。
- **剪贴板事务与回退**：
  - 枚举并深拷贝全部原有格式（HGLOBAL、`CF_BITMAP`、`CF_ENHMETAFILE`）；若遇到不支持无损备份的格式或无法打开剪贴板，自动回退 `KEYEVENTF_UNICODE` 直输。
  - 写入后等待 `paste_delay_ms`（默认 `60 ms`），发送按键前再次校验前台句柄未变；粘贴后等待 `restore_delay_ms`（默认 `120 ms`），仅当剪贴板序列号仍等于本工具写入值时才还原原剪贴板。
- **按键保底**：逐事件调用 `SendInput`，任一步被拒绝时按逆序释放已按下的修饰键，防止 `Ctrl` / `Shift` 卡死。

### 3.6 历史记录、本机调试与微调导出（`store.rs` / `mic.rs`）

- 内存保存最近 `60` 条记录（含预处理后 PCM、原始 ASR 输出 `raw`、修正后 `text`、来源 `net/mic/import/rerun`、设备名、模型名、音频时长、识别耗时、错误信息）。
- 支持**本机测试麦**（`waveIn` 16 kHz 单声道 16-bit）、**导入 WAV**（读取上限 `32 MiB`）、**回放原声**（`waveOut`）、**重跑转写**（用当前模型/参数生成新记录做 A/B 对比）、**手工修正保存**。
- **导出微调样本**：过滤非空文本且非空音频的记录，写入 `finetune/wav/NNNN.wav`、`metadata.jsonl` 与 `metadata.tsv`（兼容 Whisper / Qwen3-ASR 微调格式）。

---

## 4. 用户界面（UI）

### 4.1 主窗口（`AgentDeckIMEWindow`，Per-Monitor-V2 DPI 自适应）

- 默认宽度 `512`（96 DPI 基准，最小 `460`）：
  - 「监控与记录」折叠历史（默认启动形态）：高度 `224`
  - 「监控与记录」展开历史：高度 `540`
  - 「模型管理」/「参数微调」页：高度 `492`
- **顶部常驻栏**：
  - 左侧粗体状态标签：`●就绪`（绿）/ `○停止`（灰）/ 配置错误（红） + 当前阶段 + 简化模型名（去除 `ggml-` 前缀和 `.bin` 后缀）。
  - 右侧两个快捷开关按钮：`自动上屏: 开/关`、`回车: 开/关`（即时持久化到 `config.toml` 并与托盘菜单同步）。
- **三个选项卡**：
  1. **`监控与记录`**（紧凑卡片 + 可折叠历史抽屉）
     - 设备状态行（活跃数/总数、协议版本、采样率、录音状态）
     - 音量电平进度条（0–100）
     - 最近结果行（`最近: ... · 监听 <LAN_IP>:<port> · 端口/错误`）
     - 主操作按钮行：`本机测试麦`（录音中显示 `停止录音`） | `导入 WAV` | `展开历史 (N)` / `收起历史 (N)`
     - 展开后的历史抽屉（底部锚定）：
       - 5 列 ListView：`时间` | `设备` | `时长` | `耗时` | `文本`（选中行自动回填到下方编辑框）
       - 多行文本编辑框（用于审阅与修正）
       - 操作行：`复制文本` | `回放原声` | `重跑转写` | `保存修正`
       - 工具行：`导出微调样本` | `清空历史`
  2. **`模型管理`**
     - 3 列模型列表：`模型` | `大小` | `备注`（备注保存在 `config.toml` 的 `presets` 中，键名为 `note:<model_name>`）
     - 多行状态摘要（运行状态、当前后端、端口、当前模型、显存占用、最新一条日志）
     - 控制按钮行：`启动服务` | `停止服务` | `重启服务` | `导入模型…`（点击启动/重启会按模型扩展名自动选择后端并记住该模型）
     - 底部行：`后端: whisper` / `后端: llama` 切换按钮 | 备注输入框 | `保存备注`
  3. **`参数微调`**
     - 顶部参数网格（按实测中文标签宽度与 DPI 自动降为 3/2/1 列，避免重叠）：
       - `语种`（下拉：`zh` / `en` / `auto`）、`温度`、`best_of`、`beam_size`、`线程`、`静音 RMS`、`最短语音(s)`、`最大增益`
     - 3 个复选框：`远场归一化`、`禁温度回退 -nf`、`应用术语修正`
     - 预设行：预设下拉框（过滤掉 `note:` 条目） | `保存预设` | `恢复默认`
     - 两个多行编辑框：`initial_prompt` 热词提示框、术语修正规则框（每行一条）
     - 右下角：`应用参数`（立即写入 `config.toml`；启动期参数需「重启服务」后生效）

### 4.2 常驻置顶迷你悬浮窗（`src/ui/mini_window.rs`）

- **渲染与形态**：32-bit 预乘 ARGB DIB + `UpdateLayeredWindow`，零 WebView / GDI+ / GPU 开销。支持两种形态（96 DPI 基准，随显示器 DPI 缩放）：
  - **胶囊（`pill`）**：`148×34`，显示状态指示与短文案。
  - **悬浮球（`ball`）**：`44×44`，内置极简矢量麦克风图标与高对比状态外环。
- **不抢焦点规则**：样式为 `WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST` 并响应 `WM_MOUSEACTIVATE -> MA_NOACTIVATE`。拖动与右键菜单均不调用 `SetForegroundWindow`；菜单弹出期间通过 `75 ms` 定时器检测 `#32768` 菜单外部点击并调用 `EndMenu()` 自动收起。
- **拖动与吸附**：在当前显示器工作区内夹紧；距左右边缘 `14 px`（按 DPI 缩放）以内时自动吸附并留 `8 px` 边距，松手后通过 `MSG_MINI_POS` 持久化 `mini_window_x` / `mini_window_y`（首次默认停靠主屏工作区右下角，距边 `24 px`）。
- **状态视图与反馈**：支持 `Stopped` / `Disconnected` / `Idle` / `Recording { level }` / `Processing` / `Delivered { preview }`（`1500 ms` 闪显）/ `Error { message }`（`2000 ms` 闪显）；悬停 Tooltip 展示完整状态摘要。
- **交互与右键菜单**：左键双击切换主窗口显隐（`MINI_TOGGLE_MAIN`）。右键菜单依次为：`打开主窗口`、`切换为悬浮球` / `切换为胶囊`、`自动上屏`（勾选）、`上屏回车`（勾选）、`隐藏迷你窗`、`退出`。

### 4.3 穿透式状态胶囊（`src/ui/overlay.rs`）

- 尺寸 `220×38`（随 DPI 缩放），透明度 `232`，定位在**鼠标当前所在显示器**的工作区底部居中（距底 `72 px`）。
- 样式：`WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`（不抢焦点、鼠标可穿透、不占任务栏）。
- 仅在 `overlay_enabled = true && mini_window_enabled = false` 时启用，避免与常驻迷你悬浮窗重叠。
- 4 种视图：
  - `Hidden`：空闲或禁用时 `SW_HIDE`。
  - `Recording { level }`：深色圆角胶囊 + `"录音中"` + 绿色动态音量条（平方根映射）。
  - `Processing`：`"识别中…"` 暖色提示。
  - `Error(msg)`：红底截断提示（最多 18 字符加省略号），持续 `1500 ms` 后由主窗口 `700 ms` 定时器自动隐藏。

### 4.4 系统托盘（`src/win/tray.rs`）

- 点击主窗口关闭按钮（`WM_CLOSE`）只是隐藏到托盘；只有托盘菜单（或迷你窗菜单）点「退出」才会彻底停止网络服务与 ASR 子进程并退出。
- 左键单击/双击：恢复并置前主窗口；鼠标悬停忽略。
- 右键菜单：`打开主窗口` / `自动上屏`（勾选切换）/ `显示迷你悬浮窗`（勾选切换）/ `启动 ASR 服务` 或 `停止 ASR 服务` / `退出`。

---

## 5. 端到端工作流程

```mermaid
flowchart LR
    Phone["iOS 6 客户端 / 本机麦 / 导入 WAV"] -->|"TCP v2 帧 (7801) / PCM"| Net["net.rs 连接线程 + 有界队列"]
    Net -->|"AUDIO_START / PCM (50ms节流+UI合并)"| State["AppState (devices / pending_asr / LevelState)"]
    Net -->|"AUDIO_STOP"| Queue["ASR 有界队列 (cap 64, workers 2)"]
    Queue --> Pipe["pipeline.rs"]
    Pipe --> Pre["audio.rs: AdaptiveEnergyVad + SmoothedVad + 归一化"]
    Pre -->|"静音/过短"| Skip["跳过并置空闲"]
    Pre -->|"WAV"| Asr["asr.rs: whisper-server 或 llama-server (8181)"]
    Asr --> Corr["correct.rs: 词表/rules.txt/拼音/去标点"]
    Corr --> Store["store.rs: 历史(max 60)"]
    Corr --> Inject["inject.rs: 安全守卫 + 剪贴板事务或Unicode直输"]
    Queue -->|"RESULT JSON"| Net
    State -->|"MSG_NOTIFY"| UI["主窗口 + 悬浮窗"]
```

### 5.1 启动流程

1. 设置 Per-Monitor-V2 DPI 感知，初始化 Common Controls v6 与滚动日志。
2. 申请单实例互斥量 `Local\AgentDeckIME.SingleInstance`；若已运行则唤醒现有窗口并退出。
3. 加载或首次生成 `config.toml`（解析失败时回退默认值并在状态栏告警）。
4. 若 `autostart_engine = true`，在后台线程扫描模型、按配置或后端默认选模型并启动子进程（`wait_ready` 最长 `120 s`）。
5. 创建主窗口、悬浮窗与托盘；启动 `AudioServer`（TCP + UDP 发现监听 `listen_port`）；开启每 `30 s` 裁剪工作集的后台线程，进入 Win32 消息循环。

### 5.2 单次语音输入与状态机（含防卡死机制）

1. **开始**：收到 `AUDIO_START`（或 v1 首帧 `AUDIO_PCM`）→ 标记该连接 `device.recording = true`、`level = (0, "录音中")` → `Notify::Devices` → 悬浮窗弹出 `"录音中"`。
2. **流式录音**：收到 `AUDIO_PCM` → 校验 `60 s` / `16 MiB` 上限并追加缓冲；每 `50 ms` 最多计算一次电平并触发合并后的 `Notify::Level`（UI 消息队列中最多保留 1 条待处理）。
3. **停止**：收到 `AUDIO_STOP`：
   - **空音频（含手机端取消）、超限、上一段在途、队列已满**：清除该连接 `recording` 标记，立即调用 `reconcile_phase()`（无其他设备录音时立刻切回 `"空闲"` 或 `"推理中"`），通知 UI 隐藏悬浮窗，并回 `RESULT{ok:false}`。
   - **正常入队**：创建 RAII `AsrPendingGuard` 使 `pending_asr + 1` → 清除 `recording` 标记 → 调用 `reconcile_phase()` 使 `level.phase` 立即从 `"录音中"` 切为 `"推理中"`（悬浮窗秒切 `"识别中…"`）→ 通知 UI。
4. **识别与上屏**：`asr_worker` 执行 `Pipeline::run()`（带 `catch_unwind` 兜底）。
   - 跳过（静音）/ 成功：更新历史与 `last_inject`，释放 `AsrPendingGuard`（`pending_asr - 1`）并执行 `reconcile_phase()`（若无其他设备录音且无其他任务则立即置 `"空闲"`，悬浮窗隐藏）。
   - 失败 / panic：若无设备在录音则置 `"出错"` 并写入错误摘要，悬浮窗提示 `1.5 s` 后自动隐藏。
   - 在发送 `RESULT` 前清除 `in_flight`，确保客户端收到结果即可立刻发起下一句。
5. **异常断线 / 重连踢线**：连接线程退出时执行归属校验的 `remove_device_if_owned()` + `reconcile_phase()` + `Notify::Devices`，确保中断录音不会把悬浮窗永远留在 `"录音中"`。
6. **UI 兜底不变量**：主窗口 `refresh_status()` 在本机麦未占用时会再次执行 `reconcile_phase()`，保证展示层与真实设备/任务计数始终一致。

### 5.3 退出流程

用户从托盘点击「退出」→ `DestroyWindow` 停定时器、清托盘与录音资源、注销完成队列 → `server.stop()` 踢掉全部连接并 join 所有网络与 ASR 工作线程 → `engine.stop()` 终止 ASR 子进程（若进程被强杀，则由 Job Object 的 `KILL_ON_JOB_CLOSE` 由操作系统兜底清理）。

---

## 6. 关键配置字段速查（`config.toml`）

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| `listen_port` | `7801` | TCP 音频监听与 UDP 自动发现端口 |
| `asr_backend` | `"whisper"` | `"whisper"` 或 `"llama"` |
| `whisper_port` | `8181` | 本地 ASR HTTP 服务端口 |
| `autostart_engine` | `true` | 启动时自动拉起 ASR 子进程 |
| `auto_inject` / `auto_enter` | `true` / `false` | 自动上屏 / 上屏后自动回车 |
| `restore_delay_ms` / `paste_delay_ms` | `120` / `60` | 粘贴后还原延迟 / 写剪贴板后粘贴延迟（ms） |
| `ctrl_shift_v_apps` / `direct_apps` / `paste_apps` / `enter_apps` | 见 3.5 | 按进程名定制投递方式与自动回车 |
| `trash_punc_thresh` | `8` | 短句去句末标点阈值（`0` 关闭） |
| `rules_file` | `"rules.txt"` | 热加载外部修正规则文件路径 |
| `save_last_wav` | `true` | 覆盖写 `last.wav` 便于排查音频 |
| `overlay_enabled` | `true` | 启用置顶穿透状态悬浮窗（迷你窗启用时自动抑制） |
| `mini_window_enabled` / `mini_window_mode` / `mini_window_opacity` | `true` / `"pill"` / `235` | 常驻置顶迷你窗开关、形态（`"pill"` / `"ball"`）与透明度 |
| `mini_window_x` / `mini_window_y` | `None` | 迷你窗位置记忆（首次停靠主屏工作区右下角） |
| `asr.silence_rms` / `min_voice_seconds` / `normalize` / `max_gain` | `0.0045` / `0.40` / `true` / `8.0` | VAD 门限与远场归一化参数 |
| `asr.language` / `temperature` / `best_of` / `beam_size` / `no_fallback` / `threads` | `"zh"` / `0.0` / `2` / `-1` / `true` / `6` | 解码与线程参数 |

---

## 7. 构建、验证与打包

```powershell
# 开发与验证（在 desktop-ime/ 下）
cargo test --offline
cargo clippy --offline --all-targets -- -D warnings
cargo build --offline --release

# 打包绿色版 dist/AgentDeck/AgentDeck.exe 与安装器 dist/AgentDeck-Setup.exe（在仓库根）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\package-windows.ps1
```

测试覆盖：`protocol_e2e.rs`（31 个真实 TCP/UDP 端到端测试）、`inject_e2e.rs`（5 个剪贴板/焦点/全屏/Shell/Shift 集成测试）、213 个库单元测试（另 2 个需真实模型的集成测试默认 ignored）。
