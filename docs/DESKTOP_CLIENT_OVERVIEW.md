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
├── protocol.rs        voice-device-v2.1 5 字节帧头编解码、带总墙钟预算的可取消读取、0x01..0x0E 解析与常量时间鉴权
├── net.rs             TCP 监听（默认 7801）、UDP 自动发现、每连接独立收发线程、有界队列、2 路 ASR 线程池、STATE 广播与 LAN IP 枚举
├── gateway.rs         零依赖 HTTP/1.1 REST + RFC 6455 WebSocket 通用接入网关（默认 7802，内置 SHA-1/Base64、CORS、分片合并与鉴权）
├── audio.rs           WAV 读写/校验、全采样率/双声道重采样（to_mono_16k）、IMA-ADPCM 编解码、AdaptiveEnergyVad + SmoothedVad、远场归一化
├── asr.rs             AsrEngine trait；WhisperHttp（/inference）与 LlamaHttp（/v1/audio/transcriptions）
├── correct.rs         确定性术语替换、rules.txt 上下文黑名单热加载、pinyin.txt 模糊近音修正、短句去句末标点
├── pipeline.rs        统一转写流水线：预处理 → ASR → 修正 → 入历史 → 上屏/调试提示（net/mic/import 复用）
├── engine.rs          ASR 子进程生命周期管理：扫描模型、自动配对 mmproj、端口占用检测、启停重启、显存查询、模型导入
├── state.rs           AppState 共享状态：Config、Store、EngineManager、设备会话表、LevelState、开关、阶段校准与通知合并
├── store.rs           内存历史（最多 60 条，含预处理后 PCM）与微调样本导出（WAV + JSONL + TSV）
├── config.rs          TOML 读写（原子临时文件替换 + 并发写串行锁 + NaN/越界清洗）
├── ui/
│   ├── layout.rs      全部控件 ID、DPI 无关 Rect、历史列宽、参数网格自适应列数与 4 个 Tab 标题
│   ├── main_window.rs 主窗口 WndProc、4 选项卡布局、Tab 底色采样与 BS_GROUPBOX 子类重绘、异步探针/完成队列、托盘联动、定时器（700 ms）
│   ├── mini_window.rs 常驻置顶不抢焦点的胶囊/悬浮球迷你窗（32-bit ARGB DIB + UpdateLayeredWindow，含麦克风标与贴边吸附）
│   └── overlay.rs     鼠标所在显示器底部的置顶穿透式状态胶囊悬浮窗（启用迷你窗时默认自动抑制）
└── win/
    ├── mod.rs         UTF-16 转换与 PostMessageW 封装
    ├── inject.rs      5 重前台安全守卫、全格式剪贴板备份/还原、Ctrl+V/Ctrl+Shift+V/Unicode 直输、扩展远程按键与智能图片粘贴（GetGUIThreadInfo + UIA）
    ├── image.rs       动态加载系统 gdiplus.dll，零依赖解码 JPEG/PNG/BMP 为 24-bit BGR bottom-up CF_DIB（12 MiB 上限，RAII 防泄漏）
    ├── autostart.rs   按用户开机自启（advapi32.dll 读写 HKCU\...\Run\AgentDeckIME = "<exe>" --minimized，无需管理员权限）
    ├── tray.rs        系统托盘图标、右键菜单与 NIF_INFO 气泡通知
    ├── mic.rs         WinMM waveIn/waveOut（16 kHz 单声道 16-bit PCM 本机测试麦与回放）
    ├── dialog.rs      文件选择对话框（导入 WAV / 导入模型）
    ├── job.rs         Job Object（KILL_ON_JOB_CLOSE），防止主进程异常退出后 ASR 占显存残留
    ├── log.rs         滚动日志
    └── mem.rs         每 30 s 裁剪一次工作集内存
```

---

## 3. 核心功能

### 3.1 局域网多设备接入与网关（`protocol.rs` / `net.rs` / `gateway.rs`）

- **帧协议（`voice-device-v2.1`）**：`[type:1B][payload_len:4B 大端][payload]`，常规单帧上限 `4 MiB`（`0x0E IMAGE_ACTION` 专属上限 **`12 MiB`**），详见 [PROTOCOL.md](PROTOCOL.md)。
  - `0x01 AUDIO_START`：JSON `{rate, ch, codec, adpcm_frame_header, inject?}`，支持 `8000..=48000 Hz` / `1..=2 ch`（服务端自动下混重采样为 `16 kHz / 16-bit / mono`），以及 `pcm_s16le` 与零依赖 `ima_adpcm`（连续流或 4B 分帧头模式）；可选 `inject: false` 跳过本句 PC 自动上屏（不影响全局 `auto_inject` 开关）。
  - `0x02 AUDIO_PCM` / `0x03 AUDIO_STOP` / `0x04 RESULT` / `0x05 PING` / `0x06 PONG`。
  - `0x07 HELLO` / `0x08 HELLO_ACK`：整帧上限 `4 KiB`，支持 `device_type`、`client_version`、`capabilities`、`token` 协商；返回 `proto: 2, proto_minor: 1, ws_port, auth_required, capabilities, state`。
  - `0x09 KEY_ACTION`（≤ `256 B`，`repeat` `1..=10`）：支持 `backspace` / `enter` / `comma`（`，`）/ `period`（`。`）/ `undo`（`Ctrl+Z`）/ `space` / `tab` / `esc` / `delete` / `up` / `down` / `left` / `right`。
  - `0x0A AUDIO_CANCEL`（≤ `256 B`）：立即清空缓冲、复位录音状态并调用 `reconcile_phase()`，不发错误 `RESULT`。
  - `0x0B TEXT_ACTION`（≤ `8 KiB`）：绕过 ASR 直接安全注入文本，可选附加回车，记入历史并回 `0x04 RESULT`。
  - `0x0C SERVER_STATE`：仅推给在 `HELLO.capabilities` 中声明 `"state_sync"` 的客户端，在开关/引擎/阶段/设备变化时去重广播。
  - `0x0D CONTROL`（≤ `512 B`）：远程切换 `set_auto_inject` / `set_auto_enter` 或 `get_state`，立即持久化到 `config.toml` 并同步主窗口/托盘/迷你窗。
  - `0x0E IMAGE_ACTION`（≤ `12 MiB`）：`[meta_len: 2B BE][meta_json][image_bytes]`，解码 JPEG/PNG/BMP 写入 `CF_DIB` 剪贴板并按策略智能粘贴，回带 `"action": "image"` 的 `0x04 RESULT`。
- **HTTP/1.1 + WebSocket 通用接入网关（默认端口 `7802`）**：纯 `std::net` 实现，自带 CORS 响应头、RFC 6455 握手（纯 Rust SHA-1 + Base64）与分片合并，与 TCP 共享连接上限、ASR 线程池、状态机与安全守卫。
  - REST 接口：`GET /api/v1/health`、`GET /api/v1/status`、`POST /api/v1/text`、`POST /api/v1/key`、`POST /api/v1/control`、`POST /api/v1/audio`（`audio/wav` 或原始 PCM/IMA-ADPCM，≤ `16 MiB`）、`POST /api/v1/image`（JPEG/PNG/BMP，≤ `12 MiB`）。
  - WebSocket 接口：`GET /ws`（文本 JSON + 二进制音频分片，支持 `state_sync` 推送）。
- **鉴权（`auth_token`）**：为空时开放局域网；非空时 TCP `HELLO.token`、HTTP `Authorization: Bearer <token>` 与 WS `?token=`（兼容 Bearer 头）均使用常量时间比较校验（`/api/v1/health` 免鉴权）。
- **向后兼容**：未发 `HELLO` 或首帧直接发 `AUDIO_PCM` 的 v1 客户端（无鉴权时）与仅识别 `0x01..0x09` 的 v2 客户端（含 iPhone 4s / iOS 6 App）零改动兼容，且绝不会向未声明 `"state_sync"` 的旧客户端推送 `0x0C`。
- **UDP 局域网发现**：同端口监听 `AGENTDECK_DISCOVER_V1`，回复含 `proto` / `proto_minor` / `port` / `gateway_port`（启用时）/ `auth_required` / `capabilities` 的 JSON。
- **会话与安全边界**：
  - `DeviceSession` 记录 `device_type`、`capabilities`、`transport`（`"tcp"` / `"ws"` / `"http"`）；同 `device_id` 重连自动接管槽位并踢掉旧连接，所有清理校验 `ConnectionId` 归属。
  - 容量上限：最多 `32` 个并发连接（TCP + WS + HTTP 共享）、`2` 个 ASR 并发工作线程、`64` 个排队任务、单句 `60 s` 或解码后 `16 MiB` PCM、每连接同时仅允许 `1` 个在途 ASR 任务。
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

### 3.3 音频归一化、预处理与 VAD（`audio.rs`）

- **异构硬件统一归一化**：`to_mono_16k()` 在进入 VAD 与 ASR 前将 `8000..=48000 Hz` / `1..=2 ch` 音频统一转为 `16 kHz / 16-bit LE / 单声道`（立体声平均下混、上采样线性插值、下采样三角低通滤波抑混叠）；同时提供零依赖 4-bit `ImaAdpcmDecoder` / `ImaAdpcmEncoder`（4:1 压缩，支持连续流与 4B 分帧头）。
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

### 3.5 安全文本注入、远程按键与智能收图（`win/inject.rs` / `win/image.rs`）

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
- **智能图片接收与自动粘贴（`inject_image`）**：
  - 动态加载系统 `gdiplus.dll`（限制分辨率 `≤ 16384`、像素 `≤ 64M` 防炸弹），将 JPEG/PNG/BMP 解码为 24-bit BGR bottom-up `CF_DIB`（4 字节行对齐），复用进程级剪贴板互斥锁写入且**不还原旧剪贴板**。
  - `image_paste_mode == "clipboard_only"` 或 `auto_inject == false` 时仅存剪贴板；否则经 5 重前台安全守卫后，在 `"auto"` 模式下先通过 `GetGUIThreadInfo` 检查光标，再通过原生 COM `IUIAutomation` 检查焦点控件（`Edit` / `Document` / `ComboBox` 或可写 `ValuePattern` / `TextPattern`，受限时安全降级）。
  - 检测到可编辑输入区（或 `"always_paste"`）时等待 `paste_delay_ms` 并二次校验前台句柄后发送 `Ctrl+V`；否则保留剪贴板，迷你窗闪显 `3500 ms` 提示 `图片已存入剪贴板`（迷你窗隐藏时改用托盘 `NIF_INFO` 气泡）。

### 3.6 历史记录、本机调试与微调导出（`store.rs` / `mic.rs`）

- 内存保存最近 `60` 条记录（含预处理后 PCM、原始 ASR 输出 `raw`、修正后 `text`、来源 `net/mic/import/rerun`、设备名、模型名、音频时长、识别耗时、错误信息）。
- 支持**本机测试麦**（`waveIn` 16 kHz 单声道 16-bit）、**导入 WAV**（读取上限 `32 MiB`）、**回放原声**（`waveOut`）、**重跑转写**（用当前模型/参数生成新记录做 A/B 对比）、**手工修正保存**。
- **导出微调样本**：过滤非空文本且非空音频的记录，写入 `finetune/wav/NNNN.wav`、`metadata.jsonl` 与 `metadata.tsv`（兼容 Whisper / Qwen3-ASR 微调格式）。

---

## 4. 用户界面（UI）

### 4.1 主窗口（`AgentDeckIMEWindow`，Per-Monitor-V2 DPI 自适应）

- 默认宽度 `512`（96 DPI 基准，最小 `460`）：
  - 「监控与记录」折叠历史（默认启动形态）：高度 `232`
  - 「监控与记录」展开历史：高度 `548`
  - 「模型管理」/「参数微调」/「系统设置」页：高度 `554`
- **背景一致性与防残影**：动态加载 `uxtheme.dll` 采样 `TABP_BODY` 底色统一 `WM_CTLCOLORSTATIC` / `WM_CTLCOLORBTN` 背景；Tab 4 的 4 个 `BS_GROUPBOX` 子类化 `groupbox_wndproc` 填充底色并在切页时调用 `RedrawWindow`，杜绝白底补丁与分组框残影。
- **启动参数**：支持 `--minimized` 静默启动到系统托盘（迷你悬浮窗按配置正常显示）。
- **顶部常驻栏**：
  - 左侧粗体状态标签：`●就绪`（绿）/ `○停止`（灰）/ 配置错误（红） + 当前阶段 + 简化模型名（去除 `ggml-` 前缀和 `.bin` 后缀）。
  - 右侧两个快捷开关按钮：`自动上屏: 开/关`、`回车: 开/关`（即时持久化到 `config.toml` 并与托盘菜单同步）。
- **四个选项卡**：
  1. **`监控与记录`**（紧凑卡片 + 可折叠历史抽屉）
     - 设备状态行（空闲时展示 `未连接 · TCP 7801 / HTTP 7802`）
     - 音量电平进度条（0–100）
     - 最近结果行
     - 主操作按钮行：`本机测试麦`（录音中显示 `停止录音`） | `导入 WAV` | `展开历史 (N)` / `收起历史 (N)`
     - 展开后的历史抽屉（底部锚定）：
       - 5 列 ListView：`时间` | `设备` | `时长` | `耗时` | `文本`（精确贴合客户区宽，无多余横向滚动条；选中行自动回填到下方编辑框）
       - 多行文本编辑框（用于审阅与修正）
       - 操作行：`复制文本` | `回放原声` | `重跑转写` | `保存修正`
       - 工具行：`导出微调样本` | `清空历史`
  2. **`模型管理`**
     - 3 列模型列表：`模型` | `大小` | `备注`（无多余横向滚动条；备注保存在 `config.toml` 的 `presets` 中，键名为 `note:<model_name>`）
     - 4 行状态摘要（`status_h = 88pt`，完整呈现服务状态、端口/模型、GPU 显存与最新日志）
     - 控制按钮行：`启动服务` | `停止服务` | `重启服务` | `导入模型…`（点击启动/重启会按模型扩展名自动选择后端并记住该模型）
     - 底部行：`后端: whisper` / `后端: llama` 切换按钮 | 备注输入框 | `保存备注`
  3. **`参数微调`**
     - 顶部参数网格（按实测中文标签宽度与 DPI 自动降为 3/2/1 列，避免重叠）：
       - `语种`（下拉：`zh` / `en` / `auto`）、`温度`、`best_of`、`beam_size`、`线程`、`静音 RMS`、`最短语音(s)`、`最大增益`
     - 3 个复选框（宽屏单行排布）：`远场归一化`、`禁温度回退 -nf`、`应用术语修正`
     - 预设行：预设下拉框（过滤掉 `note:` 条目） | `保存预设` | `恢复默认`
     - 两个带清晰标签的多行编辑框：`热词提示（initial_prompt）`、`术语修正规则（每行：错词 => 正词）`
     - 右下角：`应用参数`（立即写入 `config.toml`；启动期参数需「重启服务」后生效）
  4. **`系统设置`**（4 个分组框 + 底部操作行）
     - **启动与运行**：`开机自动启动（静默到托盘）`（打开该页时与 `HKCU\...\Run\AgentDeckIME` 注册表实时同步）、`启动时自动运行 ASR 引擎`、`保存最后一段音频 (last.wav)`。
     - **悬浮窗设置**：`启用常驻迷你悬浮窗`、`默认形态`（`胶囊` / `悬浮球`）、`不透明度 (100-255)`。
     - **局域网与接入网关**：`TCP 端口`、`启用 HTTP/WS 网关`、`网关端口`、`访问鉴权 Token`（留空为局域网开放；端口/网关开关变更提示重启生效）。
     - **图片与文本注入**：`收图行为`（`智能检测输入区自动粘贴` / `仅存入剪贴板` / `总是直接粘贴`）、`短句去标点阈值`。
     - **底部操作行**：`打开配置目录` | `打开 config.toml` | `保存设置`（立即应用注册表、悬浮窗与热生效项）。

### 4.2 常驻置顶迷你悬浮窗（`src/ui/mini_window.rs`）

- **渲染与形态**：32-bit 预乘 ARGB DIB + `UpdateLayeredWindow`，零 WebView / GDI+ / GPU 开销。支持两种形态（96 DPI 基准，随显示器 DPI 缩放）：
  - **胶囊（`pill`）**：`164×34`，显示状态指示与短文案（含 `图片已存入剪贴板` 等提示）。
  - **悬浮球（`ball`）**：`44×44`，内置极简矢量麦克风图标与高对比状态外环。
- **不抢焦点规则**：样式为 `WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST` 并响应 `WM_MOUSEACTIVATE -> MA_NOACTIVATE`。拖动与右键菜单均不调用 `SetForegroundWindow`；菜单弹出期间通过 `75 ms` 定时器检测 `#32768` 菜单外部点击并调用 `EndMenu()` 自动收起。
- **拖动与吸附**：在当前显示器工作区内夹紧；距左右边缘 `14 px`（按 DPI 缩放）以内时自动吸附并留 `8 px` 边距，松手后通过 `MSG_MINI_POS` 持久化 `mini_window_x` / `mini_window_y`（首次默认停靠主屏工作区右下角，距边 `24 px`）。
- **状态视图与反馈**：支持 `Stopped` / `Disconnected` / `Idle` / `Recording { level }` / `Processing` / `Delivered { preview }`（默认 `1500 ms` 闪显，支持自定义时长如图片存入剪贴板 `3500 ms`）/ `Error { message }`（`2000 ms` 闪显）；悬停 Tooltip 展示完整状态摘要。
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
| `listen_port` | `7801` | TCP 二进制协议监听与 UDP 自动发现端口 |
| `launch_at_startup` | `false` | 开机自动启动并静默到系统托盘（`HKCU\...\Run\AgentDeckIME`） |
| `image_paste_mode` | `"auto"` | 收图行为：`"auto"`（智能检测输入区自动粘贴）/ `"clipboard_only"` / `"always_paste"` |
| `gateway_enabled` / `gateway_port` | `true` / `7802` | 是否启用 HTTP/1.1 + WebSocket 通用接入网关及端口 |
| `auth_token` | `""` | 可选局域网共享 Token（留空开放局域网；非空时 TCP/HTTP/WS 均需校验） |
| `asr_backend` | `"whisper"` | `"whisper"` 或 `"llama"` |
| `whisper_port` | `8181` | 本地 ASR HTTP 服务端口 |
| `autostart_engine` | `true` | 启动时自动拉起 ASR 子进程 |
| `auto_inject` / `auto_enter` | `true` / `false` | 自动上屏 / 上屏后自动回车 |
| `restore_delay_ms` / `paste_delay_ms` | `120` / `60` | 粘贴后还原延迟 / 写剪贴板后粘贴延迟（ms，钳制 `20..=2000` / `10..=2000`） |
| `ctrl_shift_v_apps` / `direct_apps` / `paste_apps` / `enter_apps` | 见 3.5 | 按进程名定制投递方式与自动回车 |
| `trash_punc_thresh` | `8` | 短句去句末标点阈值（`0` 关闭） |
| `rules_file` | `"rules.txt"` | 热加载外部修正规则文件路径 |
| `save_last_wav` | `true` | 覆盖写 `last.wav` 便于排查音频 |
| `overlay_enabled` | `true` | 启用置顶穿透状态悬浮窗（迷你窗启用时自动抑制） |
| `mini_window_enabled` / `mini_window_mode` / `mini_window_opacity` | `true` / `"pill"` / `235` | 常驻置顶迷你窗开关、形态（`"pill"` / `"ball"`）与不透明度（钳制 `100..=255`） |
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

测试覆盖：`gateway_e2e.rs`（7 个端到端测试：v2.1 握手/状态同步/旧客户端隔离、取消/直输/扩展按键、重采样/IMA-ADPCM、HTTP REST 全接口/CORS、WebSocket 分片与二进制音频、`auth_token` 鉴权、TCP/HTTP 图片接收）、`protocol_e2e.rs`（31 个真实 TCP/UDP 端到端测试）、`inject_e2e.rs`（5 个剪贴板/焦点/全屏/Shell/Shift 集成测试）、232 个库单元测试（含 `inject: false` 单句跳过上屏校验；另 2 个需真实剪贴板交互的测试默认 ignored）。
