# AgentDeck 参考项目源码深度剖析与借鉴指南

> 记录时间：2026-12-24
> 源码位置：`.fixtures/ref-projects/`（已被 `.gitignore` 忽略，总计约 32.6 MB，全部 `--depth 1` 浅克隆）
> 范围说明：本文聚焦 **PC 桌面端语音输入法（`desktop-ime/`）、VAD/ASR 管线、剪贴板/按键注入、局域网音频协议与后处理**；刨除无直接参考价值的 iOS 8+/WebRTC 浏览器端与宏面板实现。

---

## 一、参考项目总览

| 项目 | 仓库 | 本地路径 | 体积 | 技术栈 | 最对标 AgentDeck 的模块 |
| --- | --- | --- | --- | --- | --- |
| **Handy** (v0.10.3) | `cjpais/Handy` | `.fixtures/ref-projects/Handy` *(sparse 排除 Windows 保留名 `sponsor-images/com2.png`)* | 9.5 MB | Rust + Tauri + `transcribe-cpp` | VAD（Silero GGUF / Earshot）、Windows 延迟渲染可靠粘贴、UIPI 检测、子进程隔离 |
| **CapsWriter-Offline** | `HaujetZhao/CapsWriter-Offline` | `.fixtures/ref-projects/CapsWriter-Offline` | 8.3 MB | Python + ONNX/GGUF（FunASR / SenseVoice / Qwen-ASR / Paraformer） | 中文热词（音素/拼音 + 英文驼峰两阶段检索）、中文 ITN、应用级策略表、多模型能力装配 |
| **whisper-local** | `pg0/whisper-local` | `.fixtures/ref-projects/whisper-local` | 1.5 MB | 纯 Rust + `eframe/egui` + `tray-icon` + `windows-rs` | **与 `desktop-ime` 架构最接近**：托盘、悬浮窗行协议、`KEYEVENTF_UNICODE`、热重载替换表、Job Object |
| **QuicMic** (v0.2.5) | `Fix3dll/QuicMic` | `.fixtures/ref-projects/QuicMic` | 1.0 MB | Rust + `wtransport` / `axum` + `cpal` | 无锁 SPSC RingBuffer、RAII `ConnectionGuard`、按 IP 限流配对、定长栈解码 |
| **CoMic** | `Vasicica/CoMic` | `.fixtures/ref-projects/CoMic` | 12.3 MB | Rust (PC) + Kotlin (Android) | TCP 控制协议（`poll_line`、静音超时、宽容上限 `MAX_CONFUSION`、控制字符清洗、RTT 回传） |

---

## 二、六大核心专题横向剖析

### 1. VAD 与静音门限（解决 iPhone 4s 远场低峰值误判静音）

**AgentDeck 现状**：固定 RMS 能量门限（`0.0045`），整段含静音求 RMS，易误判远场低音量语音或漏切首尾音素。

- **Handy — 双后端 `SmoothedVad` 状态机**（`Handy/src-tauri/src/audio_toolkit/vad/`）
  - 统一时间参数（`vad/mod.rs:5-17, 105-117`）：
    - `VAD_PREFILL_MS = 450`、`VAD_ONSET_MS = 60`
    - `VAD_OFFLINE_HANGOVER_MS = 450`、`VAD_STREAMING_HANGOVER_MS = 1650`
    - 用 `frames_for_duration_ms()`（`div_ceil`）换算帧数，避免切后端缩短缓冲。
  - **Silero v6.2**（`vad/silero.rs:11-110`）：**未引入 ONNX Runtime**！打包的是 `silero-vad-v6.2-F32.gguf`（仅 **1.18 MiB**），直接跑在 `transcribe-cpp` 单线程 CPU 后端，默认阈值 `0.3`。每次录音 `reset()` 清 LSTM 状态。
  - **Earshot**（`vad/earshot.rs:5-85`）：纯 Rust crate（`earshot = "1.2.2"`），零模型文件，堆状态约 **8 KiB**，16 ms 帧，阈值 `0.5`。亮点：推理输入 clamp 到 `[-1, 1]` 且拒绝 NaN/Inf，但原始音频不截断。
  - **`SmoothedVad`**（`vad/smoothed.rs:54-160`）：`VecDeque` 维护 `prefill` 缓冲；连续 `onset` 帧有声才进入 `Speech` 并吐出全部 prefill 帧；无声时靠 `hangover` 倒计时避免句尾切碎；`tail_report()` 用于诊断尾字截断。
  - **长音频迟滞切块**（`audio_toolkit/chunking.rs:34-66`）：`THRESHOLD = 0.5`、`NEG_THRESHOLD = 0.35`、`MIN_SPEECH = 250ms`、`MIN_SILENCE = 100ms`、`SPEECH_PAD = 30ms`；≤40s 音频不加载 VAD。
- **whisper-local**：无神经 VAD，使用 `silence_rms_threshold = 0.01`，在独立监控线程判定 `auto_stop = 5.0s` / `LOOP_SILENCE_SECS = 0.6s`（`whisper-local/src/main.rs:392, 413-444`）。
- **结论**：**优先借鉴 Handy 的 `SmoothedVad` 时间参数 + Earshot（零体积起步）或 Silero GGUF（精度优先，1.18 MiB）**。

---

### 2. Windows 文本上屏与剪贴板无痕保护

**AgentDeck 现状**：`inject.rs` 存在 `Backup::NonText` 仍调用 `EmptyClipboard()` 破坏图片/文件、漏检 `CF_HDROP`/`CF_DIB`、无剪贴板序列号校验、`GlobalAlloc` 失败泄漏、未检测 UIPI 管理员窗口、以及托盘误置灰。

- **Handy — 两条上屏路径 + UIPI 检测**
  - **UIPI 完整性检测**（`Handy/src-tauri/src/clipboard.rs:906-918`, `utils.rs:101-214`）：用 `GetForegroundWindow` → `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)` → `GetTokenInformation(TokenIntegrityLevel)` 对比前景与本进程完整性级别（`0x2000` vs `0x3000`），`E_ACCESSDENIED` 也视为拦截，提前返回 `PasteOutcome::Blocked` 给用户提示。
  - **键盘布局无关的虚拟键码**（`input.rs:166-278`）：使用 `VK_V (0x56)` / `VK_INSERT (0x2D)` 而非字符 `'v'`（兼容非美式布局），modifier 按下后固定 `hold_ms = 100ms` 再松开。
  - **可靠粘贴：延迟渲染（Delayed Rendering）**（`paste_tx/mod.rs`, `paste_tx/windows.rs`）：
    1. 全局 `PASTE_LOCK: Mutex<()>` 串行化；新事务前先 `flush_pending()` 结算旧事务。
    2. 独立线程运行隐藏 `HWND_MESSAGE` 消息泵，先**全格式快照剪贴板**（遍历 `EnumClipboardFormats`，单格式 ≤64 MiB；`CF_BITMAP` 用 `CopyImage` 克隆 GDI 句柄）。
    3. 写入 Windows 历史/云同步屏蔽标记：`ExcludeClipboardContentFromMonitorProcessing=1`、`CanIncludeInClipboardHistory=0`、`CanUploadToCloudClipboard=0`（避免语音内容污染 `Win+V` 历史）。
    4. 先 `SetLastError(ERROR_SUCCESS)` 再调用 `SetClipboardData(CF_UNICODETEXT, NULL)`，等目标应用真正读取时触发 `WM_RENDERFORMAT` 才写入 UTF-16 并记录回执时间戳。
    5. 仅在 `injected_at` 之后的回执有效；仅当未收到 `WM_DESTROYCLIPBOARD` 且 `GetClipboardSequenceNumber()` 未变化时才还原；`QUIET_PERIOD = 200ms`、`RESTORE_TIMEOUT = 8s`、`FAILED_INJECTION_TIMEOUT = 500ms`。
    6. `auto_submit` 仅在确实观察到回执后才发回车。
- **whisper-local — 零剪贴板 `KEYEVENTF_UNICODE` 注入**（`whisper-local/src/inject.rs:5-12, 34-51, 116-166`）
  - 听写上屏路径**完全不碰剪贴板**：剔除 `\r`，按 `\n` 切分，段间发送真实 `VK_RETURN`（解决部分应用把 `0x0A` 当普通字符）；每批 40 个 `INPUT`（20 个 UTF-16 单元）调 `SendInput`，检查 `n != batch.len()` 记 warn，批间 `sleep(1ms)`。
  - 组合键 `send_chord`：**正序按下、逆序抬起**（`ups.reverse()`）。
  - *非常适合作为 AgentDeck 在检测到 `NonText` 剪贴板时的零破坏回退路径。*
- **CapsWriter-Offline — 应用级策略表**（`CapsWriter-Offline/config_client.py:39-41`, `core/client/output/text_output.py:26-73`, `result_processor.py:259-269`）
  - `paste_apps`（如 `WeiXin.exe`、`Telegram.exe`）强制走粘贴模式；
  - `enter_apps`（如 `('happ.exe', 0.5)`）异步延迟自动补回车；
  - `trash_punc_thresh`（语义单元数 ≤8 去尾标点，中文单字=1、英文词=1、数字=1）与 `trash_punc_apps`。

---

### 3. ASR 引擎进程隔离与中文模型生态

- **Handy — `EngineSupervisor` 同二进制自举 Worker**（`Handy/src-tauri/src/engine_supervisor/`）
  - 用 `--transcribe-worker`（可选 `--cpu-only`）自举子进程，Windows 加 `CREATE_NO_WINDOW (0x0800_0000)`（`supervisor.rs:1203`）。
  - **防 stdout 污染**：Worker 启动立即 `dup(1)` 保存协议通道，再 `dup2(2, 1)` 将 C++/ggml 杂散输出全导到 stderr（`worker.rs:42-48, 480-518`）。
  - **二进制帧**：`[u32 json_len][json][u32 pcm_len][pcm f32 LE]`，`MAX_SECTION_BYTES = 1 GiB`（选 JSON 而非 bincode 是为了把 `NaN` 置信度序列化为 `null`）。
  - **字节级 stderr drain**：独立线程按 `b'\n'` 切分并用 `from_utf8_lossy`（防 ANSI 路径搞挂 `lines()`），留存最后 64 行进崩溃报告。
  - **单 owner 线程 + `cancel_epoch`**：取消绕过队列直接自增 epoch 并 `child.kill()`；Worker 的 stdin 线程遇 EOF 立即 `libc::_exit()`（跳过 C++ 析构防崩溃，交 OS 回收显存）。
  - **GPU 故障自动降级**：区分 `Error`（保留 worker）与 `BackendError`（重建 GPU worker 重试一次；再失败则置 `gpu_unavailable` 并 `--cpu-only` 启动）。
  - **超时按设备放缩**：GPU（floor 60s + 10×音频时长），CPU（floor 300s + 20×音频时长）。
- **whisper-local — 父进程自身入 Job Object**（`whisper-local/src/main.rs:644-680`）
  - 启动时将**父进程自己**加入 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` 的 Job Object 并刻意泄漏句柄，派生的所有子进程（设置窗、悬浮窗、助手等）自动继承，主进程崩溃或被强杀时 OS 一并清理。
- **CapsWriter-Offline — 能力驱动插件装配与中文后端**（`CapsWriter-Offline/core/server/`）
  - 四大中文强项后端（仓库不含 Whisper）：
    - `qwen_asr`（ONNX Split Encoder + GGUF LLM，默认）：`ASR` + `PUNC`
    - `fun_asr_nano`（ONNX Encoder/CTC + GGUF LLM）：`ASR` + `PUNC` + `HOTWORDS` + `TIMESTAMPS`
    - `sensevoice`（ONNX CPU/DML）：`ASR` + `PUNC` + `HOTWORDS` + `TIMESTAMPS` + 原生 ITN
    - `paraformer`（ONNX / `sherpa-onnx`）：`ASR` + `TIMESTAMPS`
  - **按能力装配**：缺标点挂 `CT-Transformer`；缺时间戳挂懒加载 `ManagedAlignerProxy`（空闲 10s 自动卸载），且**实时麦克风输入跳过对齐**以保低延迟（`worker/model_loader.py:50-65`, `pipeline.py:100-110`）。
  - **跨 socket 公平调度**（`worker/task_handler.py:21-54`）：按 `task_id` 分组，`pop()` 取最新会话，防止长文件转录饿死实时语音。
  - **DirectML 固定形状预热**（`dml_pad_to = 30s`）：初始化时跑全零 dummy 推理，避免动态 shape 反复编译图卡顿。
  - **GPU 显存锁频**（可选，`gpu_boost.py:27-69`）：首包 `nvidia-smi -lmc 9000`，空闲 1s 后 `-rmc` 恢复（需管理员权限）。

---

### 4. 局域网音频协议、缓冲与并发安全

**AgentDeck 现状**：`net.rs` 存在共享 `TcpStream` 无写锁、`AUDIO_PCM` 无上限、重复 `device_id` 未踢旧连接且误删新槽、`anon_id(ip, 0)` 碰撞、逐字节慢发绕过超时、`lan_candidates()` 溢出/对齐 UB 等问题。

- **CoMic — 极其稳健的 TCP 控制通道**（`CoMic/windows/src/control.rs`）
  - **`poll_line` 手动按 `\n` 切行**：避免 `BufRead::read_line` 超时丢半包（`control.rs:367-396`）。
  - **真正的整消息静音计时**：`read_timeout = 200ms` 仅用于响应 `stop` 标志，断连判定用 `last_word.elapsed() > SILENCE_LIMIT (10s)`，彻底免疫慢速逐字节保活（`control.rs:41-48, 224-228`）。
  - **防扫描器上限**：`MAX_LINE = 8 KiB`、`MAX_CONFUSION = 3`（宽容未知字段但拒绝连续 3 条垃圾消息，`control.rs:50-60, 240-250`）。
  - **控制字符清洗**：设备名入 UI 前 `filter(|c| !c.is_control()).take(40)`（`control.rs:171-180`）。
  - **RTT 测量**：手机发 `ping { seq, rtt }`，PC 回 `pong { seq }` 并展示手机测得的上一次 RTT。
- **QuicMic — 教科书级 Rust 资源/并发守卫**（`QuicMic/src/`）
  - **RAII `ConnectionGuard` + CAS 槽**（`server/state.rs:130-158`）：`Drop` 自动释放连接槽，无论正常结束/取消/panic 都不会残留僵死状态。
  - **按 IP 限流与自动过期 `PairingThrottle`**（`server/state.rs:56-109`）：每次检查顺手 `prune` 过期条目，保证 map 有界。
  - **定长栈数组解码**（`audio/processor.rs:11-30`）：`MAX_SAMPLES_PER_PACKET = 480`，畸形大包无法超额写入或触发大堆分配。
  - **无锁 SPSC `RingBuffer`**（`audio/ring_buffer.rs:16-127`）：`UnsafeCell<i16>` + `Acquire/Release` 原子索引，双段 `copy_nonoverlapping` 处理环绕，underrun 补静音。

---

### 5. 中文热词、后处理与 ITN

**AgentDeck 现状**：`correct.rs` 大写规则恒不匹配、非 ASCII 长度变化时退化/panic、无词边界中文纠错、规则硬编码进 `config.toml` 无热重载。

- **CapsWriter-Offline — 两阶段混合音素热词纠错**（`core/client/hotword/`）
  - **混合音素化**（`algo_phoneme.py:173-264`）：中文用 `pypinyin` 拆 `[声母, 韵母, 声调]` 三元音素并标 `is_word_start`/`is_word_end`；英文/数字做驼峰和边界拆分（`iPhone15Pro` → `iphone` + `15` + `pro`）。
  - **粗筛**（`rag_fast_batch.py:42-105`）：整数编码后用 `rapidfuzz.process.extract` 批量 `partial_ratio` 过滤 99%+ 无关词，原地 `-1` 掩码剥离支持同词多处出现。
  - **精筛**（`hot_phoneme.py:98-167`, `algo_calc.py:11-36`）：字边界约束的模糊音 DP，前后鼻音（`an/ang`、`in/ing`）、平翘舌（`z/zh`、`c/ch`、`s/sh`）、`l/n`、`f/h`、声调差异给 **0.5 代价**而非 1.0。
  - **双阈值 + 黑名单 + 逆序替换**：高阈值 `0.85` 强制替换，低阈值 `0.6` 送 LLM 上下文；支持 `热词|别名 ~~~ 黑名单词1|黑名单词2`（左右 5 token 窗口）；按 `(score, length)` 去重叠后**按 `start` 逆序替换**。
  - **中文 ITN 五大防误伤守卫**（`core/tools/chinese_itn/replacer.py:23-24, 244-293`）：成语白名单、模糊概数正则、费率术语（“万三/万一”）、纯单位字跳过、“点”开头动词跳过，且**中英空格调整放在 ITN 之后**。
- **Handy — 简繁按内容判定 + 无幻觉黑名单**
  - `chinese_script.rs:39-167`：按“含汉字、无假名、非 ja/ko”判定（不信任模型语言标签），用 `ferrous-opencc` **直转**（`S2tw`/`S2hk`/`Tw2sp`/`Hk2s`），避免中转误转换。
  - `audio_toolkit/chunking.rs:334-354`：`\p{Han}\p{Hiragana}\p{Katakana}` 正则无空格拼接 CJK 分块。
  - 文本兜底：`collapse_stutters()` 折叠 3+ 次连续重复词；丢弃不含 `is_alphanumeric()` 的纯标点输出；可选清理统一走 `fail_open_text_transform`（绝不丢转写）。
  - *注：Handy 源码没有内置 Whisper 幻觉短语黑名单，若继续用 Whisper 建议自行补充。*
- **whisper-local — `(filename, mtime)` 热重载 + 零 SDK 脚本管道**（`whisper-local/src/postprocess.rs:15-272`）
  - 支持 `plain` 精确匹配、regex 整句匹配（带捕获组）、regex 子串替换，以及 `!cmd` / `^keys` / `>>local:` / `>>exec:` / `>>cmd:` / `>>https://...` 前缀分派。
  - 内嵌 `_common.py` 与 7 套 `.py`/`.ps1` LLM 助手模板，主程序**零 LLM SDK**，完全靠 stdin/stdout 解耦。

---

### 6. UI 形态、托盘与运维细节

- **whisper-local**：
  - 托盘勾选态（`MF_CHECKED`/`MF_UNCHECKED`）与可用态（`set_enabled`）严格分离（`src/tray.rs:94-100, 222-232`）。
  - 独立进程透明无边框鼠标穿透悬浮窗（`src/overlay.rs:277-447`），stdin 行协议驱动，按光标所在显示器底部居中，红底白字错误条 **1.5 秒自动消失**；波形用 `peak = (peak * 0.97 + r * 0.03).max(0.05)` + `sqrt()` 平滑。
  - 每次录音覆写 `last.wav`（设环境变量留存 `debug/<ts>.wav`），日志 **1 MB 单备份轮转**（`main.rs:577-595, 1006-1031`）。
  - 重复启动时 `FindWindowW` + `ShowWindow(SW_RESTORE)` + `SetForegroundWindow` 聚焦已有窗口（`transcribe_ui.rs:144-157`），优于弹阻塞 `MessageBoxW`。
- **CapsWriter-Offline**：
  - 按下 `< 0.3s` 先暂存音频，短按不发包；**取消时强制 drain 队列残留**，防止上一句尾巴混进下一句（`recorder.py:113-135, 201-218`）。
  - 本地 WebSocket 显式传 `proxy=None`（防系统代理劫持 `127.0.0.1`），并设 `max_size=None`/`max_queue=None`。
  - `EmptyWorkingSet` 仅在冷启动/加载完成后调用，注意它只降 RSS 视觉占用、未真释放堆内存。

---

## 三、反面教材（明确不要照抄）

| 来源 | 坑点 | 原因 |
| --- | --- | --- |
| `whisper-local` | 主托盘进程无单实例 Mutex | AgentDeck 已有 `Local\AgentDeckIME.SingleInstance`，保留并改成唤起已有窗口 |
| `whisper-local` | `settings_ui.rs:65-79` 在 UI `update()` 里同步发 `reqwest::blocking` 健康检查 | 会短暂卡死 UI，探针必须在后台线程 |
| `whisper-local` | `audio.rs:106-127` 在 `cpal` 实时回调里加锁、分配 `Vec` 并 `drain` | 易引起实时音频卡顿/断音，建议像 Handy / QuicMic 移出回调线程 |
| `whisper-local` | 选区改写 `Ctrl+C` 后不备份/恢复剪贴板 | 会破坏用户原剪贴板 |
| `CapsWriter-Offline` | `text_output.py:129` 仅按 UTF-8 读剪贴板并在恢复时无条件覆写 | 原剪贴板为图片/文件/非 UTF-8 时会被清空 |
| `CapsWriter-Offline` | `data[::3]` 硬抽帧降采样（48kHz → 16kHz） | 无抗混叠滤波，易产生混叠噪声 |
| `CapsWriter-Offline` | 固定 `sleep(2)` 重连、无应用层心跳 | 应改为带上限指数退避 + 心跳（AgentDeck 现有退避方向正确） |
| `Handy` | `text.rs` 用 Levenshtein + Soundex 做自定义词匹配 | 仅适用 ASCII，Handy 自己也明确跳过了中文 |

---

## 四、AgentDeck 直接落地路线图（对接 `docs/CODE_REVIEW_ISSUES.md`）

### P0（立刻止血、大幅抬高可用度）
1. **协议与连接稳健性**：参照 `CoMic/windows/src/control.rs` + `QuicMic/src/server/state.rs` —— 为 `net.rs` 增加写锁与单一 writer 通道、整消息静音计时（替代单次 `read_timeout`）、连接代数 + RAII `ConnectionGuard`、音频缓冲上限、`MAX_CONFUSION` 防扫描、设备名控制字符清洗。
2. **Windows 上屏彻底修好**：
   - 先用 `whisper-local/src/inject.rs` 的 `KEYEVENTF_UNICODE`（`\n` → `VK_RETURN`）作为 `NonText` 剪贴板零破坏回退路径；
   - 长期直接借鉴 `Handy/src-tauri/src/paste_tx/windows.rs`（`WM_RENDERFORMAT` 延迟渲染 + 全格式快照 + `GetClipboardSequenceNumber()` + `CanIncludeInClipboardHistory=0`）和 `utils.rs`（UIPI 完整性级别检测）以及 `VK_V` 虚拟键码 + `100ms` hold；
   - 托盘分离勾选态与可用态（修 `MF_GRAYED`）。
3. **VAD 升级（解决 iPhone 4s 远场低峰值）**：抄 `Handy` 的 `SmoothedVad`（`prefill=450ms / onset=60ms / offline_hangover=450ms`），先试纯 Rust **Earshot**（零模型）或 **Silero v6.2 GGUF**（1.18 MiB）。

### P1（架构加固与中文体验飞跃）
4. **中文热词纠错升级**：替换当前有 Bug 的 `correct.rs`，参考 `CapsWriter-Offline` 做“拼音模糊音（0.5 代价）+ 英文驼峰拆分 + `~~~` 黑名单 + 逆序替换”，并保留 `(filename, mtime)` 文件热重载（`whisper-local`）。
5. **进程生命周期加固**：将 `desktop-ime` 父进程自身放入 `KILL_ON_JOB_CLOSE` Job Object（`whisper-local`），或参考 `Handy` 补齐字节级 stderr drain + 64 行崩溃尾部日志 + GPU 失败自动降级 CPU。
6. **应用级策略与运维工具**：参考 `CapsWriter-Offline` 引入 `paste_apps`/`enter_apps`/`trash_punc_thresh`；参考 `whisper-local` 加 `last.wav` 离线复现、1 MB 日志轮转、单实例唤醒已有窗口。

### P2（中期演进评估）
7. **评估中文更友好的离线 ASR 后端**：在保留 `AsrEngine` trait 的前提下，参考 `CapsWriter-Offline` 评估 **SenseVoice / Fun-ASR-Nano / Qwen-ASR**（中文准确率与显存/速度常优于 Whisper `large-v3-turbo`）。
8. **极简悬浮窗 UI**：如果原生 Win32 多标签窗口维护成本过高，可参考 `whisper-local/src/overlay.rs` 做独立的鼠标穿透悬浮胶囊（状态 + 波形 + 1.5s 错误提示）+ 托盘菜单。
