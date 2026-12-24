# AgentDeck v1.1 开发计划（极简低内存版）

> 制定时间：2026-12-25（基于 `master` @ `7ee2c9b`）
> 核心约束：保持 `desktop-ime` **零新 crate 依赖**、单文件约 700–900 KB、常驻内存压在低个位数 MB、兼容 `cargo test --offline`。
> 明确排除：
> - **不做**：屏蔽 `Win+V` 剪贴板历史与云同步（按用户要求剔除）
> - **暂不做**：更换 ASR 模型（保持现有 `whisper-server` 后端，`AsrEngine` trait 预留扩展）
> - **保持冻结**：[FROZEN_AGENT_INTEGRATION.md](file:///d:/workspace/agent/AgentDeck/docs/FROZEN_AGENT_INTEGRATION.md)

---

## Phase 1：上屏安全、排障体验与遗留收尾
- [x] **1.1 UIPI 管理员窗口检测**：`TokenIntegrityLevel` 对比前景窗口与本进程，提权窗口跳过并明确提示（`Handy` 模式）。
- [x] **1.2 `KEYEVENTF_UNICODE` 零剪贴板回退**：分批 UTF-16 `SendInput`（`\n` → `VK_RETURN`），检测丢键；不支持无损备份的剪贴板格式自动无损回退直输（`whisper-local` 模式）。
- [x] **1.3 单实例二次启动唤起主窗口**：`FindWindowW` + `ShowWindow(SW_RESTORE)` + `SetForegroundWindow` 替代阻塞 `MessageBoxW`。
- [x] **1.4 `last.wav` 留档 + 1 MB 日志轮转**：覆写 `last.wav` 供离线排查；`agentdeck-ime.log` 超过 1 MB 自动轮转为 `.log.1`。
- [x] **1.5 Review 遗留收尾**：`mic.rs` `read_volatile` 与空完成缓冲防自旋、`store.rs` `RecordSummary` 消除 `refresh_history()` 全量克隆 PCM、`MOD_LIST` 列宽按 DPI 缩放、`EngineState::log_tail()` 接入模型页诊断。

## Phase 2：VAD 升级（自适应双阈值 `SmoothedVad`）
- [x] 抽取 `VadDetector` trait + `SmoothedVad` 状态机（`prefill=450ms / onset=60ms / hangover=450ms`）。
- [x] 默认实现零依赖 `AdaptiveEnergyVad`（动态底噪估计 + 双阈值迟滞），兼容远场低音量与键盘声抑制；保留可扩展接口以便未来按需接入 `Earshot` / `Silero`。

## Phase 3：中文输入法体验与后处理
- [x] **3.1 规则文件热重载**：支持可选 `rules.txt`（`(path, mtime)` 签名缓存，自动重载），支持 `from => to` / `from:to` 与 `~~~` 黑名单语法。
- [x] **3.2 应用级输出策略表**：`paste_apps` / `direct_apps` / `enter_apps` / `trash_punc_thresh`（语义单元计数去短句尾标点）。
- [x] **3.3 轻量模糊纠错与可选拼音表**：英文驼峰/分隔符归一化 + 近音模糊 DP（0.5 代价）+ `~~~` 邻近黑名单 5 token 窗口；支持同目录可选 `pinyin.txt` 热加载扩展至全字库。

## Phase 4：极简原生 Win32 悬浮状态条
- [x] 原生分层置顶鼠标穿透不抢焦点窗口（`WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`），GDI 双缓冲绘制，零新依赖。
- [x] 定位光标所在显示器工作区底部居中：录音中波形 / 识别中 / 1.5s 红字错误条自动消失。

---

# AgentDeck v1.2 开发计划（iOS 6 移动端 + 远程按键协议）

> 记录时间：2026-12-25
> 明确排除（按用户真实使用反馈）：
> - **移除「回放录音」按钮**（不需要）
> - **不做「重发上一条」按钮**（不需要）

## Phase 5：修复真机阻断 Bug（短按 Home 开关直接回桌面 + 假录音中）
- [x] **5.1 根因确认与真机实锤（`ios6-tweak/Tweak.xm`）**：
  - `ADMenuUp` 在 `origMenuUp` 返回后立刻清零 `gSuppressQuitOnce` / `gSuppressQuitUntil`；同时真机日志确认 iOS 6.1.3 的 `-[SpringBoard quitTopApplication:]` 参数是 `GSEventRef`（`v12@0:4^{__GSEvent=}8`）而非 `SBApplication *`，且短按 Home 根本不调用 `quitTopApplication:`，实际走的是 **`-[SBUIController clickedMenuButton]`**（`c8@0:4`）。
  - 同时 `ADMenuUp` 未校验前台状态仍发出了 `toggle.flip`，使退到后台的 App 切入假「录音中」。
- [x] **5.2 修复与真机验证**：
  - `ADMenuUp` 保留尚未消费的抑制标志（窗口放宽至 `0.75s`），仅在下次 `ADMenuDown` / 超时 / 消费 / 击杀开关 / 设置变更时清理。
  - 新增 Hook `-[SBUIController clickedMenuButton]`（命中时返回 `YES` 消费该次单击），并保留 `quitTopApplication:` 兜底；统一使用进程内 `ADIsOurAppFront(sb) && !ADDeviceBusy(sb)` 校验，绝不向 `GSEventRef` 发 ObjC 消息。
  - `ADMenuUp` 与 App 侧 `handleToggleFlip` / `handlePTTStart` / `startRecordingFrom:` 均校验前台活跃态，监听 `UIApplicationDidEnterBackgroundNotification` 退后台自动停录。
  - 真机验证：`SpringBoard pid=6493` 日志确认 `SBUIController clickedMenuButton suppressed once` 连续 **14/14** 命中，短按开关、长按、双击多任务、电源锁屏、设置切模式及右上角「退出」均正常。

## Phase 6：远程按键功能、按钮交互与重连上限（替换「回放录音」）
- [x] **6.1 协议扩展（向后兼容）**：在 `proto/voice-device-v2.md`、`desktop-ime/src/protocol.rs`、`net.rs`、`win/inject.rs` 中新增 `0x09 KEY_ACTION`（`{"key":"backspace"|"enter","repeat":1..10}`，payload 上限 256 B；受 `toggles.auto_inject()` 与自身窗口/壳窗口/全屏/UIPI 安全守卫约束；补充单测与 `protocol_e2e`）。
- [x] **6.2 iOS 6 App 按钮重构（`ios6-app/src/ADRootViewController.m` / `ADSettingsViewController.m`）**：
  - 移除「回放录音」按钮、`AVAudioPlayer` 与设置页「保留最近一条录音」行，`recorderDidStop:` 立即 `discard` 释放内存。
  - 底部操作栏改为 **「⌫ 退格」|「↵ 回车」|「重连」**（退格支持按住 `0.40s` 后每 `0.12s` 连删，离线置灰提示 `[Key] 未连接 PC`，空闲点击带 `1104` 轻提示音）。
  - 录音态点击屏幕大按钮可停止**任意模式**（长按 Home / 短按开关 / 触屏）启动的录音，按钮文字切换为「点击停止录音」；删除按钮下方副标题行（`pttSubtitle`）并垂直居中主标题。
- [x] **6.3 自动重连次数上限（`ADNetClient.h/.m`）**：新增 `ADNetStateStopped = 3` 与 `maxAutoRetries`（默认 `10`，`0` 表示无限），连续失败达上限后休眠在 wake pipe（零轮询省电），点击「重连」/ 设置页重连 / 修改地址端口立即唤醒并清零计数恢复连接。

## Phase 7：iOS 6 App 状态真实性 & 听觉/触觉反馈（参考 `CoMic` / `QuicMic`）
- [x] **7.1 修掉假连接与假“等待识别”**：`ADNetClient` 仅在收到合法 `HELLO_ACK` 后才切换 `ADNetStateConnected`；`ADRootViewController` 引入 `ADUtteranceState` 状态机（`Idle / Recording / LocalOnly / Waiting / OK / Failed / Interrupted`），断连通过 `didInterruptUtterance:` 立刻通知 UI，离线录音与断线丢帧不再误显示“等待识别”。
- [x] **7.2 补全开始/停止/成功/失败反馈**：`AudioServicesPlaySystemSound` + 震动区分开始(`1113`)、结束(`1114`)、失败/中断(`1053`)、按键轻反馈(`1104`)。
- [x] **7.3 软件增益 + RMS 电平 + 削波红闪 1s**：`0 / +3 / +6 / +9 / +12 / +15 dB` 浮点增益 + `0.85` 膝点 `tanhf` 软限幅，电平表改用 RMS 驱动、限幅前削波红闪 `1.0s`；缓冲调整为 `4×1600B`（50ms）降低延迟。

## Phase 8：iOS 6 App 连接便利性、稳定性与省电（P1/P2）
- [x] **8.1 RTT 测速展示**：`PING` 携带 `mach_absolute_time()` 单调毫秒时间戳，`PONG` 做 EMA 平滑 RTT 并显示在连接状态行（`PC 已连接 · 12ms`）。
- [x] **8.2 LAN UDP 自动发现**：PC 端 `net.rs` 同端口 UDP `7801` 响应 `AGENTDECK_DISCOVER_V1`；iOS 端 `getifaddrs()` 广播探测 + 设置页「扫描局域网 PC」（保留手动填写兜底）。
- [x] **8.3 采集卡死 Watchdog & 可选 `AVAudioSessionMode`**：超过 `3.0s` 无回调自动停录并提示；设置页支持切换 `Default / Measurement / VoiceChat`。
- [x] **8.4 识别结果完整预览/复制 + 触屏滑出取消**：结果区支持滚动并新增「复制」按钮；触屏按钮滑出变琥珀色「松手取消」，松手后清空 PC 未提交缓冲不发送识别。
- [x] **8.5 按需刷新 UI、暗屏防误触遮罩、Wi-Fi 可达性感知与中断安全**：`uiTimer` 仅录音态运行；「常亮暗屏防误触」应用内遮罩不改系统亮度；`SCNetworkReachability` 断 Wi-Fi 暂停重连；来电中断结束仅提示不自动开麦。

## Desktop UI 打磨与独立安装打包
- [x] **专属图标**：超采样生成多分辨率 `desktop-ime/app.ico`（16–256px）并嵌入 EXE / 窗口 / 托盘 / 快捷方式。
- [x] **紧凑窗口 + 可折叠历史**：`windows_subsystem = "windows"` 去除黑色终端框；默认 `512×224` 单行粗体状态顶栏 + 白底标签页 + 原生进度条电平 + 默认折叠的历史记录抽屉（展开 `512×540`）。
- [x] **一键打包与安装器**：新增 `scripts/package-windows.ps1` 与 `scripts/installer/AgentDeckSetup.cs`，生成绿色版 `dist/AgentDeck/AgentDeck.exe` 与独立安装器 `dist/AgentDeck-Setup.exe`（桌面/开始菜单快捷方式、保留配置升级、支持 `/S` 与 `--uninstall`）。

## 双后端扩展：`llama-server`（Qwen3-ASR）
- [x] **`config.rs` / `asr.rs` / `engine.rs` / `pipeline.rs`**：新增 `AsrBackend`（`whisper` / `llama`）、`llama_exe` 配置项、`LlamaHttp`（`POST /v1/audio/transcriptions`）、`find_mmproj()` 自动配对 `mmproj*.gguf` 侧车文件并从列表隐藏。
- [x] **UI 切换**：模型管理页新增「后端: whisper / 后端: llama」按钮，选中 `.gguf` / `.bin` 启动或重启时自动匹配对应后端并持久化。
- [x] **实测验证**：下载官方 `ggml-org/Qwen3-ASR-0.6B-GGUF`（`Q8_0` + `mmproj-Q8_0`）并在 RTX 3070 Laptop CUDA 上跑通；详见 [MODEL_RECOMMENDATIONS.md](MODEL_RECOMMENDATIONS.md)。

