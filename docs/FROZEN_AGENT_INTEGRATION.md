# Agent 交互联动 —— 需求冻结档（FROZEN）

> **状态：`FROZEN`（2026-12-21 冻结）**
>
> 本文档是第三步「Agent 交互」的**唯一权威记录**。v1 正式版（`feat/v1-voice-ime`）
> **不实现任何 Agent 专属功能**：桌面端只做「通用语音输入法」，移动端只做「语音采集 +
> 上屏」，不感知 DSH / Codex / Claude Code 的存在。
>
> 冻结的含义：本期内**不新增、不修改、不回归测试**任何 Agent 相关代码路径；但本文档
> 记录的设计与调研结论必须足以在未来某次「解冻」时**直接据此恢复实现**，无需重新调研。
>
> 解冻前置条件见文末「解冻清单」。

---

## 1. 已调研的既有实现（证据位置）

第三步在 v0 单体版里已经跑通过一次，代码随 tag `archive/v0-monolith` 归档。下列文件是
本期调研的事实来源，全部**只读查阅**，未做任何修改：

| 归档路径 | 内容 |
| --- | --- |
| `adapters/dsh-deck-bridge/lib/protocol.js` | 双半端共享词汇：帧字段、状态枚举、审批卡裁剪 |
| `adapters/dsh-deck-bridge/lib/client.js` | Client 半端：读 `uiSession` store、调 `interaction.answer()` |
| `adapters/dsh-deck-bridge/lib/host.js` | Host 半端：TCP 出站、`sessionController.cancel` / `.prompt` |
| `adapters/dsh-deck-bridge/cordis.patch.yml` | profile patch：`bridgePort` / `bridgeToken` / `enabled` |
| `adapters/dsh-deck-bridge/smoke/bridge-test.mjs` | 假 cordis context 下的半端单测 |
| `adapters/dsh-deck-bridge/smoke/e2e-test.mjs` | 真实 Rust `DSHAdapter` ↔ 真实插件的联调 |
| `pc-hub/src/adapter/mod.rs` | `AgentAdapter` trait（唯一的后端接缝） |
| `pc-hub/src/adapter/dsh.rs` | `DSHAdapter`：NDJSON 帧编解码 + `hello` token 校验 |
| `pc-hub/src/adapter/mock.rs` | `MockAdapter`：无真实 Agent 时驱动审批卡 |
| `pc-hub/src/injector.rs` | 剪贴板上屏（`cursor` / `dsh_draft` 两条路由） |
| `pc-hub/src/protocol.rs` | `AgentState` / `RouteMode` / `ApprovalCard` 的线格式 |
| `scripts/install-dsh-bridge.ps1` / `uninstall-dsh-bridge.ps1` | 插件安装与回滚 |

恢复查看方式（只读，不切分支、不改工作区）：

```powershell
git show archive/v0-monolith:pc-hub/src/adapter/mod.rs
git show archive/v0-monolith:adapters/dsh-deck-bridge/lib/client.js
```

---

## 2. DSH Cordis 双半端桥接机制

### 2.1 为什么必须是两个半端

DSH 桌面端的运行面被切成两半，**各自独占对方拿不到的能力**，任何一半都无法单独完成联动：

```
浏览器 renderer（Client 半端）  ──HTTP──▶  Host 半端（Node）  ──NDJSON/TCP──▶  控制台
   ├ uiSession.sessionStatus                  ├ sessionController.cancel
   ├ 待审批 interaction 对象                   ├ sessionController.prompt
   └ interaction.answer(...)                  └ 出站 socket / 重连
```

- **Client 半端**持有渲染进程里的 `uiSession.sessionStatus` store 与 `interaction` 对象。
  只有它能真正裁决一次审批——它调用的 `answer('allowed-once' | 'rejected')` 与用户在
  对话里点按钮走的是**同一条**代码路径，因此 DSH 原生权限策略始终权威，桥接层没有
  任何「绕过审批」的能力。
- **Host 半端**持有 Node 侧才存在的 `sessionController`（取消回合、准入 prompt）与到
  控制台的 TCP 连接。渲染进程拿不到 `sessionController`，Node 侧拿不到 `interaction`。

两半之间用两条 loopback HTTP 路由通信，**只监听 `127.0.0.1`**：

| 路由 | 方向 | 作用 |
| --- | --- | --- |
| `POST /__agentdeck-deck-bridge/state` | 页面 → Host | 上报 `{sessionId, state, approval}` 快照（≤16 KiB） |
| `POST /__agentdeck-deck-bridge/commands` | 页面 ← Host | 拉取待执行命令批（≤32 条） |

路由同时校验 `x-agentdeck-deck-bridge: page` intent 头与 loopback 源地址，非本机一律 403。
intent 头是**标记而非安全边界**，真正的边界是「只服务 loopback」。

### 2.2 状态投影：`SessionEventMap` → 四态

DSH 侧的事件/状态投影是联动的入口。归档实现消费的是 `uiSession` 暴露的**可观察 store**
（`getSnapshot()` + `subscribe()`），并把每条记录投影成控制台能懂的**四态之一**：

```js
// protocol.js
export const AGENT_STATES = ['idle', 'thinking', 'waiting_approval', 'error'];

export function stateOf(status) {
  if (!status || typeof status !== 'object') return 'idle';
  if (status.running === true) return 'thinking';        // 运行态优先
  if (status.pendingInteraction) return 'waiting_approval';
  if (status.error === true) return 'error';
  return 'idle';
}
```

设计约束（当时刻意定死，解冻后不要改）：

1. **四态是控制台协议的一部分**，加第五态就要改控制台固件，因此不允许扩展。
2. `running` **优先于** `pendingInteraction`：模型正在流式输出时，用户盯的是流，即使还
   挂着一个更早的审批，也应该显示「生成中」。
3. 页面侧的 store 名称跨 DSH 版本发生过迁移（`pendingInteractions` → `sessionStatus`），
   归档实现**两种都试**而不是钉死一个版本。解冻时必须重新确认当前版本的 store 名称与
   `pendingInteraction` 字段位置。

### 2.3 审批裁决：双端竞态

审批是整条链路里唯一有**副作用**的动作，也是最容易出竞态的地方。归档实现的处理是：

- 控制台只回传**它看到的那个 ask 的 key**（`key` / `id` / `callId` 依次取，取不到则用
  `kind:sessionId:tool` 合成一个稳定 key）。
- Client 半端**不缓存 interaction 对象**，每次裁决都重新从 live store 里按 key 查找。
  原因：ask 可能已经被替换或已经被用户手动处理，对着过期对象调 `answer()` 要么抛错，
  要么**替用户做了一个他已经做过的决定**。
- 找不到 key、或对象没有 `answer` 方法 → **静默 no-op**，不重试、不报错。
- 返回值是 Promise 时 `.catch(() => {})`，绝不让拒绝冒泡成未捕获异常。

```js
// client.js 的核心裁决路径（归档原文摘要）
const outcome = decision === 'approve' ? 'allowed-once' : 'rejected';
const result = target.answer(outcome);
if (result && typeof result.catch === 'function') result.catch(() => {});
```

**双端竞态的两种真实场景**（解冻后必须原样保留处理）：

| 场景 | 现象 | 归档处理 |
| --- | --- | --- |
| 用户在桌面上先点了「批准」，控制台的批准随后到达 | key 已失效 | 静默 no-op，控制台下一帧状态自动纠正为 `thinking` |
| 页面刷新/重载 | interaction 对象全部重建，key 变了 | 页面每次 store 变化都重新上报，靠心跳（3 s）自愈 |

控制台的命令队列也有对应的防重放设计：命令带 `at` 时间戳、TTL 8 s，过期即丢弃；
队列长度上限 64，页面不轮询也不会把宿主堆撑大。**一个决定绝不能在几分钟后被重放。**

### 2.4 取消与直发：`sessionController.cancel` / `.prompt`

Host 半端独占的两个接口（当前 DSH 版本已用 `cordis_inspect` 复核签名，见 2.5）：

```ts
cancel(request: { sessionId }): { accepted: true }
prompt(request: {
  requestId, sessionId,
  mode: 'queue' | 'steer',
  content: readonly PromptContentPart[],
  clientTimeZone?: string,
}): { accepted: true }
```

归档实现的三条经验（解冻后照抄）：

1. **`steer` 优先，失败降级 `queue`。** 语音直发的语义是「中途纠偏」——用户对着正在跑的
   回合说话，期望它立刻看到。但当回合在快照与调用之间刚好结束时，Host 会抛
   `session/steer-unavailable`；此时**排队才是正确的恢复**，不是错误。归档实现显式捕获
   这个 code 并重试一次 `queue`。
2. **子代理持有的会话拒绝 cancel。** 返回 `subagent-ownership` 是**正常结果**，不是故障：
   打 debug 日志 + 给控制台回一条明确失败回执，而不是静默超时或弹窗。
3. **`cancel` 是本地调用但仍设超时**（10 s），`prompt` 准入设 15 s。任何一侧挂住都不能
   把宿主进程拖死。

### 2.5 当前 DSH 版本的复核结果（2026-12-21，只读 `cordis_inspect`）

冻结前用 `cordis_inspect` 对运行中的 DSH 做了一次只读复核，避免把 v0 时代的假设直接
带进未来。结论：

- **Host `sessionController` 仍然存在且签名兼容**：`cancel(SessionCancelRequest)` 返回
  `SessionCancelValue { accepted: true }`；`prompt(SessionPromptRequest)` 的
  `mode: 'queue' | 'steer'` 与归档实现一致。
- **Host 侧另有更适合「订阅式」联动的接口**，解冻时优先考虑，能省掉页面轮询：
  `observeState(sessionId)`（`AsyncIterable<SessionState>`，含
  `active` / `running` / `queue` / `pendingInput: ('approval'|'question'|'other')[]`）、
  `observeEvent`、`follow`、`control`。
- **Host 事件目录**里有 `agent/status`、`approval/request`（waterfall）、
  `user-questions/request`（waterfall）、`api-session/status`。若要实现「不依赖页面
  打开」的审批联动，`approval/request` waterfall 是唯一正确入口——它和桌面点击共用
  同一个 composed answerer 链，仍然不绕过权限策略。
- **Client 事件目录**（`SessionEventMap` 的现役形态）暴露的是 `connection/reset`、
  `locale/change`、`slots/changed`、`theme/change`；**`sessionStatus` 不在事件目录里，
  它是 `uiSession` 服务上的可观察 store**。解冻时按 store 订阅，不要指望事件名。
- **Client 服务目录**确认存在 `sessions`（`retain` / `retainInfo` / `scope` /
  `binding`）、`uiWorkspace`、`layout` 等，可用于「跟随当前正在看的会话」。
- 归档实现用 `retainedBy.mainView > 0` 判断「哪个会话在屏幕上」，当前版本
  `sessions.retainInfo(id)` 直接给出了这个信息，解冻时应改用它。

> 复核只做了 `listService` / `listEvents` 读取，**未安装插件、未改 profile、未重启 DSH**。

---

## 3. 未来抽象：`AgentAdapter`

### 3.1 接口原样保留

`AgentAdapter` 是控制台协议与任意 Agent 后端之间的**唯一接缝**。扩展 Codex / Claude Code
时**只加一个实现文件 + 一行注册**，协议层零改动：

```rust
// pc-hub/src/adapter/mod.rs（归档原文）
#[async_trait]
pub trait AgentAdapter: Send + Sync {
    fn id(&self) -> &'static str;
    fn display_name(&self) -> &'static str;

    async fn snapshot(&self) -> AgentSnapshot;
    async fn approve(&self, ask_id: &str) -> Result<(), AdapterError>;
    async fn reject(&self, ask_id: &str) -> Result<(), AdapterError>;
    async fn stop_generation(&self) -> Result<(), AdapterError>;
    async fn focus(&self) -> Result<(), AdapterError>;
    async fn inject_text(&self, text: &str, mode: RouteMode, auto_enter: bool)
        -> Result<(), AdapterError>;

    fn subscribe(&self) -> broadcast::Receiver<AdapterEvent>;

    /// 仅 mock 实现；真实适配器一律拒绝。
    fn debug_ask(&self, _card: ApprovalCard) -> Result<(), AdapterError> { ... }
}
```

配套类型（同样在 `archive/v0-monolith`）：

```rust
pub enum AdapterEvent {
    StateChanged { state: AgentState, online: bool },
    ApprovalAsked(ApprovalCard),
    ApprovalDecided { ask_id: String, decision: String, by: String },
    Offline,
}
```

关键设计约束：

- `subscribe()` 返回 `broadcast::Receiver`，**适配器自己负责把后端事件翻译成
  `AdapterEvent`**，server 只负责把 `AdapterEvent` 编码成帧。控制台永远学不到任何
  后端专有概念。
- `debug_ask` 有默认实现且默认返回错误——合成审批卡的能力**只属于 mock**，真实适配器
  不可能被远程伪造一次审批。
- 适配器离线是**正常状态**（用户还没装插件），`snapshot()` 报 offline 而不是 `Err`；
  离线时控制台的语音与焦点功能必须照常工作。

### 3.2 三种后端的落地方式

| 后端 | 接法 | 关键差异 |
| --- | --- | --- |
| **DSH** | `dsh-deck-bridge` Cordis 插件（双半端），hub 起 `127.0.0.1` NDJSON 监听，插件出站拨入 | 审批只能由渲染进程 `interaction.answer()` 裁决；`hello` 必须带共享 token |
| **Codex** | 进程级：以子进程方式跑 `codex`，或读它的会话日志 | 无 Cordis；审批走它自己的确认协议，需在 `approve/reject` 里做键位/协议映射 |
| **Claude Code** | 同上，进程级 + 它自己的 hooks/确认流 | 同样无 Cordis；`inject_text` 可退化为纯剪贴板上屏 |

三种后端都必须映射到同一套四态 + `RouteMode`：

```rust
pub enum RouteMode { Cursor, DshDraft, DshDirect }
```

- `Cursor`：贴到当前焦点（与本期桌面端「无痕光标注入」完全同一套实现）。
- `DshDraft`：贴进 Agent 输入框作为草稿，不发送。
- `DshDirect`：不经剪贴板，直接作为 prompt 交给 Agent（`steer` 优先，降级 `queue`）。

> `RouteMode::is_clipboard_route()` 只对前两者为真。`DshDirect` 落到 injector 是**路由
> bug**，应显式报错而不是静默贴到光标处。

### 3.3 回溯位置

解冻时按下列顺序取回代码：

1. `git show archive/v0-monolith:pc-hub/src/adapter/mod.rs` → `AgentAdapter` + 事件类型。
2. `git show archive/v0-monolith:pc-hub/src/adapter/dsh.rs` → NDJSON 帧、token 校验、超时。
3. `git show archive/v0-monolith:adapters/dsh-deck-bridge/` → Cordis 插件全套（含 smoke）。
4. `git show archive/v0-monolith:pc-hub/src/injector.rs` → 剪贴板上屏（本期已用 Rust
   重写为 `desktop-ime/src/win/inject.rs`，解冻时可直接复用）。
5. `git show archive/v0-monolith:pc-hub/src/protocol.rs` → 线格式枚举与往返测试。

---

## 4. 本期（v1）明确不做的事

以下功能在 v1 中**一行都不实现**，以免把 Agent 概念泄进通用输入法：

- 任何 DSH / Codex / Claude Code 的进程探测、窗口查找、会话发现。
- 任何审批卡 UI、任何「批准 / 拒绝」按钮。
- 任何「语音直发 Agent」「中途纠偏」路由（`DshDirect`）。
- 任何 Cordis 插件、profile patch、`bridgeToken` 配置项。
- 桌面端托盘菜单里**不出现**「Agent」字样。

v1 的语音输出**只有一条去向**：Windows 当前光标位置（或仅调试转写）。

---

## 5. 解冻清单

未来要重启第三步时，按顺序完成：

1. 用 `cordis_inspect` 复核 2.5 节列出的接口是否仍然存在（**只读**，不装插件）。
2. 决定联动入口：页面 store 轮询（v0 方式）还是 Host `observeState` / `approval/request`
   waterfall（更省、且不依赖页面打开）。默认选后者。
3. 从 3.3 的回溯位置取回 `AgentAdapter` 与 `DSHAdapter`，在 `desktop-ime` 里新增
   `src/agent/` 模块，**不得**修改 `proto/` 与 `win/inject.rs`。
4. 控制台侧新增一个显式的「Agent 模式」开关，默认关闭；关闭时与 v1 行为完全一致。
5. 端到端验收：真机（或 `MockAdapter`）走一遍四态切换 + 一次批准 + 一次拒绝 +
   一次 steer + 一次降级 queue，并确认**桌面点击审批仍然生效**（权限策略未被绕过）。

---

## 6. 冻结声明

- 本文件状态：**`FROZEN`**。
- 冻结时间：2026-12-21。
- 冻结范围：第三步「Agent 交互」的全部需求、设计、调研结论与回溯路径。
- 本期约束：v1 正式版（桌面端 + iOS 6 移动端）**不实现任何 Agent 专属功能**。
- 变更方式：只能由用户明确要求「解冻」后，按第 5 节清单重新启用；在此之前本文档只读。
