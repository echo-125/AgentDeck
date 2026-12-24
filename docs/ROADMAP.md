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
