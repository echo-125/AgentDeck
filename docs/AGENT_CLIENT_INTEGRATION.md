# AgentDeck 客户端接入指南（面向 AI Agent / 外部开发窗口）

## 1. 如何使用本文档（给 AI Agent 的阅读指令）

> **致 AI Agent**：请将本文档视为唯一事实来源，直接基于下列在线契约为目标平台实现 AgentDeck 局域网客户端。你**不需要**读取或理解 AgentDeck 源码，也**无需**在客户端集成任何 ASR 模型、标点修正或剪贴板逻辑——Windows 电脑端负责全部本地语音识别、文本后处理、5 重前台安全守卫、剪贴板保护与图片解码/自动粘贴。客户端只需严格实现对应传输层的协议、状态机与防踩坑规则即可稳定接入。

---

## 2. 服务端总览与接入入口速查

### 默认端口与鉴权方式

| 入口 | 默认地址 / 端口 | 配置项（`config.toml`） | `auth_token` 鉴权方式 | 说明 |
| --- | --- | --- | --- | --- |
| **UDP 局域网发现** | `0.0.0.0:7801` | `listen_port` | 无需鉴权（响应中回传 `auth_required`） | 探测魔术字节 `AGENTDECK_DISCOVER_V1` |
| **TCP 二进制 `v2.1`** | `0.0.0.0:7801` | `listen_port` | `HELLO` JSON 中 `"token": "<token>"` | 5 字节大端帧头，支持 `0x01..0x0E` 与 `IMA-ADPCM` |
| **HTTP/1.1 REST** | `http://<pc>:7802` | `gateway_enabled` / `gateway_port` | 请求头 `Authorization: Bearer <token>`（`GET /api/v1/health` 免鉴权） | 自带 CORS（`*`），单次请求即用即走 |
| **WebSocket** | `ws://<pc>:7802/ws` | `gateway_enabled` / `gateway_port` | Upgrade URL 参数 `/ws?token=<token>`（也兼容 `Authorization: Bearer <token>`） | RFC 6455，文本 JSON + 二进制音频分片 |

> **鉴权开关**：`config.toml` 中 `auth_token = ""`（默认）表示开放局域网；非空时所有受保护入口均采用常量时间比较（`constant_time_eq`）校验。TCP 端开启鉴权后，未发 `HELLO` 直接发送 `AUDIO_*` 会收到 `HELLO_ACK {ok:false, err:"unauthorized", auth_required:true}` 并被断连。

### 服务端核心能力列表

当前服务端在 `HELLO_ACK.capabilities`、UDP 发现与 `GET /api/v1/status` 中固定宣告以下 10 项能力：

```json
[
  "audio_pcm",
  "audio_ima_adpcm",
  "audio_cancel",
  "key_action",
  "text_action",
  "image_action",
  "control",
  "state_sync",
  "ws",
  "http"
]
```

涵盖：流式/整段语音转写、13 类安全按键遥控、绕过 ASR 的文本直输、图片传剪贴板与智能光标 `Ctrl+V` 自动粘贴、双向状态同步与远程开关控制。

### 服务端共享资源与硬性上限

| 资源 / 限制项 | 数值 | 说明 |
| --- | --- | --- |
| 最大并发连接数 | `32` | TCP + WebSocket + HTTP 共享 |
| 最大并发 ASR 任务 | `2`（排队上限 `64`） | 队列满时返回错误 / HTTP `503` |
| 单连接在途 ASR 任务 | `1` | 收到上句 `RESULT` 前再次 `AUDIO_STOP` 会报忙 |
| 单句音频上限 | `60 s` 或解码后 `16 MiB` PCM | 先到先触发，超出后本句作废 |
| TCP 常规单帧 payload 上限 | `4 MiB`（`4,194,304 B`） | `0x0E IMAGE_ACTION` 例外 |
| TCP `0x0E IMAGE_ACTION` 上限 | `12 MiB`（`12,582,912 B`） | 含 2B `meta_len` 与可选 JSON 元数据 |
| `HELLO` 整帧上限 | `4 KiB`（含 5B 帧头） | 字段长度超长会被服务端按 UTF-8 边界裁剪 |
| TCP/WS 出站有界队列 | `64` 帧 / `4 MiB + 64 KiB` | 慢客户端队列满会被服务端主动断开 |
| 超时预算（总墙钟） | 首帧 `3 s` / 单帧 `15 s` / 空闲 `120 s` | 慢速逐字节发送无法续期 |
| HTTP 专用超时 | 读头 `5 s` / 读体 `30 s` / 等 ASR `120 s` | HTTP 请求头上限 `16 KiB` |

---

## 3. 传输协议选型指南

| 目标设备 / 场景 | 推荐协议 | 理由与注意事项 |
| --- | --- | --- |
| **现代手机 App**（Android / iOS / Flutter / Capacitor / React Native） | **WebSocket (`ws://<pc>:7802/ws`)**（或 TCP `v2.1`） | 实时流式录音 + 双向 `server_state` 同步 + JSON 易调试；一次性短语/拍照传图/快捷指令可辅用 HTTP REST |
| **浏览器页面 / PWA / 桌面扩展** | **HTTP + WebSocket** | 原生支持 CORS 与 `OPTIONS` 预检。**坑点**：局域网明文 `http://` 下现代浏览器通常会禁用 `getUserMedia` 麦克风采集，仅按键 / 短语 / 传图 / 控制 / 状态展示不受限（需要网页麦采集需 HTTPS 或浏览器安全源例外） |
| **嵌入式硬件 / MCU**（ESP32、蓝牙麦转发器、低带宽设备） | **TCP `v2.1` + `ima_adpcm`** | 仅 5 字节帧头，零 HTTP/WS 握手开销；16 kHz 单声道下 `IMA-ADPCM` 带宽仅 **8 KB/s**（4:1 压缩，对比 PCM 的 32 KB/s） |
| **系统快捷指令 / 手表桥接脚本 / CLI 自动化** | **HTTP REST**（`POST /api/v1/*`） | 无需维护长连接与心跳，直接调用 `/text`、`/key`、`/audio`、`/image`、`/control` 即可 |

> **重要**：WebSocket `/ws` 当前**不承载图片帧**；所有平台上传图片统一使用 **HTTP `POST /api/v1/image`** 或 **TCP `0x0E IMAGE_ACTION`**。

---

## 4. 完整在线契约（100% 对齐当前源码）

### 4.1 UDP 局域网发现

向局域网广播地址或目标 PC IP 的 `listen_port`（默认 `7801`）发送纯 ASCII 魔术字节：

```text
AGENTDECK_DISCOVER_V1
```

服务端原路回复 UTF-8 JSON（`gateway_enabled = false` 时不含 `gateway_port`）：

```json
{
  "proto": 2,
  "proto_minor": 1,
  "server": "AgentDeck IME",
  "server_version": "1.0.0",
  "port": 7801,
  "gateway_port": 7802,
  "auth_required": false,
  "capabilities": [
    "audio_pcm", "audio_ima_adpcm", "audio_cancel",
    "key_action", "text_action", "image_action",
    "control", "state_sync", "ws", "http"
  ]
}
```

### 4.2 HTTP REST API（默认 `http://<pc>:7802`）

所有响应为 `application/json; charset=utf-8`，附带 CORS 头（`Access-Control-Allow-Origin: *`、`Access-Control-Allow-Methods: GET, POST, OPTIONS`、`Access-Control-Allow-Headers: Content-Type, Authorization`）。`OPTIONS` 预检返回 `204 No Content`。

| 方法与路径 | 鉴权 | Header / Query / Body | 体积上限 | 成功响应（`200 OK`） |
| --- | --- | --- | --- | --- |
| `GET /api/v1/health` | **免** | 无 | — | `{"ok":true,"server":"AgentDeck IME","version":"1.0.0","proto":"2.1","proto_major":2,"proto_minor":1,"engine_ready":true,"auth_required":false}` |
| `GET /api/v1/status` | 是 | 无 | — | `{"ok":true,"server":"...","version":"...","proto":"2.1","engine_ready":true,"model":"...","phase":"空闲","auto_inject":true,"auto_enter":false,"active_devices":1,"devices":[...],"listen_port":7801,"gateway_port":7802,"auth_required":false,"capabilities":[...],"lan_ips":["192.168.1.100"]}` |
| `POST /api/v1/text` | 是 | `Content-Type: application/json`<br>`{"text":"你好","enter":false}` | `8 KiB` | `{"ok":true,"summary":"...","err":""}` |
| `POST /api/v1/key` | 是 | `Content-Type: application/json`<br>`{"key":"enter","repeat":1}` | `256 B` | `{"ok":true,"summary":"...","err":""}` |
| `POST /api/v1/control` | 是 | `Content-Type: application/json`<br>`{"op":"set_auto_inject","value":true}` | `512 B` | `{"ok":true,"state":{"engine_ready":true,"model":"...","phase":"空闲","auto_inject":true,"auto_enter":false,"active_devices":0},"err":""}` |
| `POST /api/v1/audio` | 是 | 模式 A：`Content-Type: audio/wav`（或 `audio/x-wav`/`audio/wave`），Body 为 16-bit PCM WAV<br>模式 B：原始流 + Query `?rate=16000&ch=1&codec=pcm_s16le`（可选 `adpcm_frame_header=true`、`device_name=...` 或 `origin=...`） | 请求体 `16 MiB`（`ima_adpcm` 解码估算 `len*4` ≤ `16 MiB + 4`） | `{"ok":true,"text":"...","raw":"...","ms":420,"injected":true,"summary":"...","err":""}` |
| `POST /api/v1/image` | 是 | `Content-Type` 为空或 `image/jpeg` / `image/jpg` / `image/png` / `image/bmp` / `image/x-ms-bmp`；可选 Query `?filename=photo.jpg&device_name=...`（或 `origin=...`） | `12 MiB` | `{"ok":true,"pasted":false,"clipboard":true,"width":1080,"height":1920,"target_app":"...","summary":"图片已存入剪贴板","err":""}` |

**HTTP 失败状态码速查**：
- `200 OK` + `"ok": false`：业务级结果（如 `auto_inject` 关闭、前台安全守卫拦截、静音跳过、识别结果为空）。
- `400 Bad Request`：JSON/参数非法、空文本、未知按键、WAV 非 16-bit PCM、未知音频编码、不支持的图片 MIME 或损坏图片。
- `401 Unauthorized`：开启 `auth_token` 后缺失或错误的 Bearer Token。
- `404 Not Found` / `405 Method Not Allowed`：路径不存在或 HTTP 方法不匹配。
- `408 Request Timeout` / `431 Request Header Fields Too Large`：读体超时或请求头超过 `16 KiB`。
- `413 Payload Too Large`：请求体超限或音频超过 `60 s` / `16 MiB`。
- `503 Service Unavailable`：连接数或 ASR 排队任务已满。
- `504 Gateway Timeout`：等待 ASR 识别超时（`120 s`）。

> **`POST /api/v1/image` 失败响应**：解码/MIME/空体/超限错误均返回完整结构 `{"ok":false,"pasted":false,"clipboard":false,"width":0,"height":0,"target_app":"","summary":"","err":"..."}`。

### 4.3 WebSocket（`ws://<pc>:7802/ws`）

遵循 RFC 6455：客户端发出的每一帧**必须带 mask**；服务端支持分片重组（`OP_CONT`）与原生 Ping/Pong/Close 控制帧。
- **文本帧上限**：`64 KiB`（UTF-8 JSON 信封，以 `"type"` 字段路由）。
- **二进制帧上限**：`4 MiB`（当前录音的音频分片，仅在 `audio_start` 之后有效）。

**客户端 → 服务端（文本 JSON）**：

| `type` | 完整字段示例 | 行为与回包 |
| --- | --- | --- |
| `hello` | `{"type":"hello","device_id":"app-1","device_name":"Android","device_type":"android","platform":"android","trigger_mode":"hold","sample_rate":16000,"channels":1,"proto":2,"client_version":"1.0.0","capabilities":["state_sync"],"token":""}` | 回 `hello_ack`；若声明 `"state_sync"` 立即补发 `server_state` |
| `audio_start` | `{"type":"audio_start","rate":16000,"ch":1,"codec":"pcm_s16le","adpcm_frame_header":false}` | 清空缓冲并进入录音态（重复发送会丢弃未提交旧缓冲）；可选 `"inject":false` 仅回传文本不自动上屏（草稿审改模式，不影响全局 `auto_inject`） |
| `audio_stop` | `{"type":"audio_stop"}` | 提交 ASR，完成后回 `result` |
| `audio_cancel` | `{"type":"audio_cancel"}`（≤ `256 B`） | 清空缓冲并复位桌面悬浮窗，**不回 `result`** |
| `key_action` | `{"type":"key_action","key":"backspace","repeat":2}`（≤ `256 B`） | **成功无回包**；非法/拦截/关闭上屏时回 `error`（含 `"op":"key_action"`） |
| `text_action` | `{"type":"text_action","text":"直接上屏","enter":false}`（≤ `8 KiB`） | 绕过 ASR 直接注入，回 `result` |
| `control` | `{"type":"control","op":"set_auto_enter","value":true}`（≤ `512 B`） | 成功回扁平 `server_state`（无嵌套 `state` 键），失败回 `error` |
| `ping` | `{"type":"ping","payload":"t1"}` | 回 `pong` 并带回 `payload`（若请求携带） |

**服务端 → 客户端（文本 JSON）**：

| `type` | 字段 |
| --- | --- |
| `hello_ack` | `type`, `ok`, `session`, `proto`, `proto_minor`, `server`, `server_version`, `capabilities`, `ws_port`, `auth_required`, `state`（失败时含 `ok:false`, `err`, `auth_required`） |
| `result` | `type`, `ok`, `text`, `raw`, `ms`, `injected`, `summary`, `err` |
| `server_state` | `type`, `engine_ready`, `model`, `phase`, `auto_inject`, `auto_enter`, `active_devices` |
| `pong` | `type`, `payload`（可选） |
| `error` | `type`, `err`, `op`（可选） |

### 4.4 TCP 二进制协议（`voice-device-v2.1`，默认端口 `7801`）

**帧头（固定 5 字节）**：

```text
+--------+--------------------+------------------+
| 1 B    | 4 B big-endian u32 | N B payload      |
| kind   | payload_len (N)    | payload          |
+--------+--------------------+------------------+
```

**全量帧类型表（`0x01`–`0x0E`）**：

| `kind` | 名称 | 方向 | Payload 上限 | 格式与回包说明 |
| --- | --- | --- | --- | --- |
| `0x01` | `AUDIO_START` | C → S | `4 MiB` | JSON `{rate, ch, codec, adpcm_frame_header, inject?}`（空/损坏 JSON 回退 16 kHz 单声道 PCM；`inject:false` 跳过本句自动上屏） |
| `0x02` | `AUDIO_PCM` | C → S | `4 MiB` | 原始音频分片（`pcm_s16le` 或 `ima_adpcm`） |
| `0x03` | `AUDIO_STOP` | C → S | `0` | 提交识别，回 `0x04 RESULT` |
| `0x04` | `RESULT` | S → C | — | 语音/直输：`{ok, text, ms, err}`<br>图片：`{ok, action:"image", pasted, clipboard, width, height, text, ms, err}` |
| `0x05` | `PING` | 双向 | `4 MiB` | 任意 payload |
| `0x06` | `PONG` | 双向 | — | 原样回显 `PING` payload |
| `0x07` | `HELLO` | C → S | 整帧 `4 KiB` | JSON 身份、能力与可选 `token` |
| `0x08` | `HELLO_ACK` | S → C | — | JSON `{ok, session, proto, proto_minor, server, server_version, capabilities, ws_port, auth_required, state}` |
| `0x09` | `KEY_ACTION` | C → S | `256 B` | JSON `{"key":"...","repeat":1}`；**不回 `RESULT`**，非法帧静默忽略不断连 |
| `0x0A` | `AUDIO_CANCEL` | C → S | `256 B` | 取消当前句录音并归零桌面悬浮窗，**不回 `RESULT`** |
| `0x0B` | `TEXT_ACTION` | C → S | `8 KiB` | JSON `{"text":"...","enter":false}`；回 `0x04 RESULT` |
| `0x0C` | `SERVER_STATE` | S → C | — | 仅推给在 `HELLO.capabilities` 中声明 `"state_sync"` 的客户端（JSON `{engine_ready, model, phase, auto_inject, auto_enter, active_devices}`） |
| `0x0D` | `CONTROL` | C → S | `512 B` | JSON `{"op":"...","value":true}`；成功回 `0x0C SERVER_STATE`，失败回 `0x04 RESULT` 错误 |
| `0x0E` | `IMAGE_ACTION` | C → S | **`12 MiB`** | `[meta_len: 2B BE][meta_json][image_bytes]`；回带 `"action":"image"` 的 `0x04 RESULT` |

**`HELLO` 字段裁剪上限**（所有字段均可选）：`device_id` / `device_name` / `platform` / `trigger_mode` / `app_version` ≤ `128 B`；`device_type` / `client_version` ≤ `64 B`；`token` ≤ `256 B`；`capabilities` 最多 `32` 项（每项 ≤ `64 B`）。

**`0x0E IMAGE_ACTION` 二进制布局**：

```text
+------------------+----------------------+------------------------+
| 2 B big-endian   | M B (UTF-8 JSON)     | remaining bytes        |
| meta_len (M)     | meta_json (可为空)   | JPEG / PNG / BMP 原图  |
+------------------+----------------------+------------------------+
```

- `M == 0` 时允许直接跟裸图片字节。
- `M` 上限为 **`4 KiB`**（`4096`）。
- `meta_json` 示例：`{"mime":"image/jpeg","filename":"photo.jpg"}`。

**`IMA-ADPCM`（4-bit Intel/DVI/IMA ADPCM）两种传输模式**：

每个字节打包 2 个 4-bit nibble：**低半字节（`byte & 0x0F`）在前，高半字节（`byte >> 4`）在后**，使用标准 89 级 `step_table` 与 16 项 `index_table`。`codec` 设为 `"ima_adpcm"`（也兼容 `"ima-adpcm"` / `"adpcm"`），服务端强制按单声道处理。

1. **连续流模式**（`adpcm_frame_header: false`，默认）：句首解码器重置为 `predictor = 0, step_index = 0`，后续每个 `AUDIO_PCM` / WS Binary 分片均为纯 nibble 字节流，状态跨分片连续维持。
2. **分帧头模式**（`adpcm_frame_header: true`）：每个分片前 4 字节固定为：
   ```text
   byte 0..1: predictor  (i16 little-endian，首个解码输出样本)
   byte 2:    step_index (u8，范围 0..=88)
   byte 3:    flags      (u8，bit 0 == 1 表示最后一个字节的高 4-bit 为填充 nibble，解码后丢弃末尾 1 个样本)
   byte 4..:  压缩 nibble 流（低半字节在前）
   ```

---

## 5. 动作白名单与音频 / 图片规范

### `KEY_ACTION` 安全白名单（`repeat` 钳制 `1..=10`，默认 `1`，大小写不敏感）

| `key`（含别名） | 动作 | PC 端投递方式 |
| --- | --- | --- |
| `backspace` | 退格 | `VK_BACK` |
| `enter` | 回车 | `VK_RETURN` |
| `comma` | 中文逗号 `，` | `KEYEVENTF_UNICODE`（零剪贴板） |
| `period` | 中文句号 `。` | `KEYEVENTF_UNICODE`（零剪贴板） |
| `undo` | 撤销 `Ctrl+Z` | 修饰键序列（任一步失败逆序释放防卡键） |
| `space` | 空格 | `VK_SPACE` |
| `tab` | Tab | `VK_TAB` |
| `esc` / `escape` | Esc | `VK_ESCAPE` |
| `delete` / `del` | Delete | `VK_DELETE` |
| `up` / `down` / `left` / `right` | 方向键 | `VK_UP` / `VK_DOWN` / `VK_LEFT` / `VK_RIGHT` |

### `CONTROL` 操作白名单

| `op` | `value` | 效果 |
| --- | --- | --- |
| `"set_auto_inject"` | 必填布尔值 | 切换全局自动上屏开关，持久化到 `config.toml`，同步桌面 UI/托盘/迷你窗并广播 `SERVER_STATE` |
| `"set_auto_enter"` | 必填布尔值 | 切换自动回车开关，持久化到 `config.toml`，同步桌面 UI/托盘/迷你窗并广播 `SERVER_STATE` |
| `"get_state"` | 忽略 | 立即返回最新 `SERVER_STATE` |

### 音频规范

- **输入格式**：`pcm_s16le`（16-bit signed little-endian）或 `ima_adpcm`；`rate` 支持 **`8000..=48000 Hz`**（越界回退 `16000`）；`ch` 支持 **`1` 或 `2`**（其他回退 `1`；`ima_adpcm` 固定 `1`）。
- **服务端自动归一化**：客户端无需自行重采样。服务端在进 VAD 与 ASR 前会自动将立体声平均下混为单声道，并把非 16 kHz 音频重采样为 **`16 kHz / 16-bit LE / mono`**（上采样线性插值，下采样三角低通滤波）。
- **容量限制**：单句最长 **`60 s`** 或解码后最大 **`16 MiB`** PCM。

### 图片规范

- **格式与限制**：支持 **JPEG / PNG / BMP**，单张上限 **`12 MiB`**；服务端防炸弹限制单边 ≤ `16384 px`、总像素 ≤ `64,000,000`。
- **客户端建议**：上传前先根据 EXIF 修正旋转朝向（Windows `gdiplus.dll` 默认按原始像素方向解码，不会自动旋转部分手机 JPEG），并将长边适度压缩至 `≤ 1600 px` 以降低局域网传输与剪贴板写入延迟。
- **剪贴板语义**：图片会以 24-bit BGR bottom-up `CF_DIB` 写入系统剪贴板并**刻意保留（不还原旧剪贴板）**。

---

## 6. 客户端必守状态机与防踩坑清单

1. **连接成功判定**：TCP 建立连接 ≠ 已连接。**必须收到 `HELLO_ACK` 且 `ok == true`（WS 为 `type == "hello_ack" && ok == true`）** 后才可向用户显示「已连接」。
2. **单句并发限制**：每条连接同时仅允许 **`1` 个在途 ASR 任务**。发送 `AUDIO_STOP` 后，应等待对应 `RESULT` 返回后再发起下一句（否则会被拒绝并返回 `"上一段音频仍在识别中，请稍后重试"`）。
3. **取消录音规范**：用户上滑取消或中止录音时，**必须发送 `AUDIO_CANCEL`（`0x0A` / `{"type":"audio_cancel"}`）**，**不要**发送空 `AUDIO_STOP`。前者立即清空缓冲并让 PC 悬浮窗归零且不误报错；后者会被当作空音频返回 `ok: false`。
4. **`RESULT` 返回差异（极易踩坑）**：
   - `KEY_ACTION`：**TCP 不回 `RESULT`；WS 成功不回包、失败回 `error`**。
   - `AUDIO_CANCEL`：TCP 与 WS 均**不回 `RESULT`**。
   - `CONTROL`：TCP 与 WS 均回 `SERVER_STATE`（不混入 `RESULT` 队列）。
   - `IMAGE_ACTION`（TCP `0x0E`）：会回 `0x04 RESULT`，但 JSON 中携带 **`"action": "image"`** 以及 `pasted` / `clipboard` / `width` / `height` 字段。**客户端解析 `RESULT` 时必须先按 `action` 分流**，切勿让传图回包干扰语音识别的在途结果计数或超时定时器！
5. **稳定 `device_id` 与踢旧连接**：服务端按 `device_id` 建槽位，**相同 `device_id` 重连会自动踢掉旧连接**。请客户端生成并持久化稳定的 `device_id`（避免每次重连随机变化导致PC列表堆积，也避免多台设备共用硬编码 ID 互相踢下线）。
6. **心跳与断线重连**：空闲 **`120 s`** 会被服务端断开；建议每 **`8–15 s`** 发送一次 `PING`，并设置本地读超时（如 `22–30 s`）。断线重连时务必**先清空旧连接残留的待发送音频缓冲**，重发 `HELLO` 并等待 `HELLO_ACK` 后再恢复发包。
7. **安全守卫预期**：PC 端遇到管理员权限窗口（UIPI）、无边框全屏应用、桌面/任务栏、本工具自身窗口、或 `auto_inject = false` 时会合法拒绝盲贴（图片则安全保留在剪贴板，返回 `ok: true, pasted: false, clipboard: true`）。客户端应将 `summary` / `err` 作为温和提示展示，**绝不能将其视为网络故障触发断线重连**。
8. **仅订阅需要的内容**：只有具备 UI 状态同步需求的客户端才在 `HELLO.capabilities` 中声明 `"state_sync"`。
9. **慢消费者保护**：若客户端长期不读取 socket（出站队列超过 `64` 帧或 `4 MiB + 64 KiB`），服务端会主动断开连接。

---

## 7. 开箱即用的最小接入参考代码

### 7.1 curl 与 PowerShell 快捷命令

```bash
# 健康检查（免鉴权）
curl http://192.168.1.100:7802/api/v1/health

# 发送文本直输并回车（若开启 auth_token，添加 -H "Authorization: Bearer YOUR_TOKEN"）
curl -X POST http://192.168.1.100:7802/api/v1/text \
  -H "Content-Type: application/json" \
  -d '{"text":"你好，AgentDeck","enter":true}'

# 发送远程按键（撤销 Ctrl+Z）
curl -X POST http://192.168.1.100:7802/api/v1/key \
  -H "Content-Type: application/json" \
  -d '{"key":"undo","repeat":1}'

# 上传图片到 PC 剪贴板并按策略自动粘贴
curl -X POST "http://192.168.1.100:7802/api/v1/image?filename=photo.jpg" \
  -H "Content-Type: image/jpeg" \
  --data-binary @photo.jpg

# 上传 WAV 文件识别并上屏
curl -X POST http://192.168.1.100:7802/api/v1/audio \
  -H "Content-Type: audio/wav" \
  --data-binary @speech.wav
```

```powershell
# PowerShell 传图与发文本示例
Invoke-RestMethod -Method Post -Uri "http://192.168.1.100:7802/api/v1/text" `
  -ContentType "application/json" -Body '{"text":"测试文本","enter":false}'

Invoke-RestMethod -Method Post -Uri "http://192.168.1.100:7802/api/v1/image?filename=shot.png" `
  -ContentType "image/png" -InFile ".\shot.png"
```

### 7.2 Python 最小 WebSocket 客户端（需 `pip install websockets`）

```python
import asyncio, json, websockets

async def main():
    uri = "ws://192.168.1.100:7802/ws"  # 若启用鉴权改为 ?token=YOUR_TOKEN
    async with websockets.connect(uri) as ws:
        # 1. 握手并订阅状态同步
        await ws.send(json.dumps({
            "type": "hello",
            "device_id": "py-ws-01",
            "device_name": "Python WS",
            "device_type": "bridge",
            "capabilities": ["state_sync"],
        }))
        print("ACK:", await ws.recv())
        print("STATE:", await ws.recv())

        # 2. 发送按键（成功无回包）
        await ws.send(json.dumps({"type": "key_action", "key": "space", "repeat": 1}))

        # 3. 发起 1 秒 16kHz 单声道静音/音频流示例（替换为真实 PCM bytes）
        await ws.send(json.dumps({"type": "audio_start", "rate": 16000, "ch": 1, "codec": "pcm_s16le"}))
        await ws.send(b"\x00\x00" * 16000)  # 二进制帧：PCM 分片
        await ws.send(json.dumps({"type": "audio_stop"}))

        # 4. 等待识别结果（期间可能穿插 server_state 推送）
        while True:
            msg = json.loads(await ws.recv())
            print("RECV:", msg)
            if msg.get("type") == "result":
                break

asyncio.run(main())
```

### 7.3 JavaScript / TypeScript 最小 WebSocket + HTTP 客户端骨架

```ts
export class AgentDeckClient {
  private ws?: WebSocket;
  constructor(private host: string, private gwPort = 7802, private token = "") {}

  private authHeaders(): Record<string, string> {
    return this.token ? { Authorization: `Bearer ${this.token}` } : {};
  }

  connect(deviceId: string, onEvent: (msg: any) => void) {
    const q = this.token ? `?token=${encodeURIComponent(this.token)}` : "";
    const ws = new WebSocket(`ws://${this.host}:${this.gwPort}/ws${q}`);
    ws.binaryType = "arraybuffer";
    ws.onopen = () => {
      ws.send(JSON.stringify({
        type: "hello",
        device_id: deviceId,
        device_type: "web",
        capabilities: ["state_sync"],
      }));
    };
    ws.onmessage = (ev) => onEvent(JSON.parse(String(ev.data)));
    this.ws = ws;
  }

  startAudio(rate = 16000, ch = 1, codec: "pcm_s16le" | "ima_adpcm" = "pcm_s16le") {
    this.ws?.send(JSON.stringify({ type: "audio_start", rate, ch, codec }));
  }
  sendAudioChunk(chunk: ArrayBuffer | Uint8Array) { this.ws?.send(chunk); }
  stopAudio()   { this.ws?.send(JSON.stringify({ type: "audio_stop" })); }
  cancelAudio() { this.ws?.send(JSON.stringify({ type: "audio_cancel" })); }
  sendKey(key: string, repeat = 1) {
    this.ws?.send(JSON.stringify({ type: "key_action", key, repeat }));
  }

  async sendImage(blob: Blob, filename = "photo.jpg") {
    const url = `http://${this.host}:${this.gwPort}/api/v1/image?filename=${encodeURIComponent(filename)}`;
    const res = await fetch(url, {
      method: "POST",
      headers: { "Content-Type": blob.type || "image/jpeg", ...this.authHeaders() },
      body: blob,
    });
    return res.json();
  }
}
```

### 7.4 C 最小 TCP 帧打包示例（适合 ESP32 / 嵌入式 MCU）

```c
#include <stdint.h>
#include <string.h>

#define AD_AUDIO_START  0x01
#define AD_AUDIO_PCM    0x02
#define AD_AUDIO_STOP   0x03
#define AD_PING         0x05
#define AD_HELLO        0x07
#define AD_KEY_ACTION   0x09
#define AD_AUDIO_CANCEL 0x0A

/* 固定 5 字节大端帧头发送函数；send_all 需自行循环处理部分写 */
int ad_send_frame(int fd, uint8_t kind, const void *payload, uint32_t len,
                  int (*send_all)(int, const void *, size_t)) {
    uint8_t hdr[5];
    hdr[0] = kind;
    hdr[1] = (uint8_t)(len >> 24);
    hdr[2] = (uint8_t)(len >> 16);
    hdr[3] = (uint8_t)(len >> 8);
    hdr[4] = (uint8_t)(len);
    if (send_all(fd, hdr, 5) != 0) return -1;
    if (len > 0 && send_all(fd, payload, len) != 0) return -1;
    return 0;
}

/* 使用 IMA-ADPCM 分帧头模式发送一个音频包（4:1 压缩，丢包友好） */
int ad_send_adpcm_framed(int fd, int16_t predictor, uint8_t step_idx,
                         uint8_t has_pad_nibble,
                         const uint8_t *nibbles, size_t n_bytes,
                         int (*send_all)(int, const void *, size_t)) {
    uint8_t fhdr[4] = {
        (uint8_t)(predictor & 0xFF),
        (uint8_t)((predictor >> 8) & 0xFF),
        step_idx,
        has_pad_nibble ? 1 : 0,
    };
    uint32_t total = (uint32_t)(4 + n_bytes);
    uint8_t hdr[5] = {
        AD_AUDIO_PCM,
        (uint8_t)(total >> 24), (uint8_t)(total >> 16),
        (uint8_t)(total >> 8),  (uint8_t)(total),
    };
    if (send_all(fd, hdr, 5) != 0) return -1;
    if (send_all(fd, fhdr, 4) != 0) return -1;
    return n_bytes ? send_all(fd, nibbles, n_bytes) : 0;
}

/* 开始录音时声明编码: {"rate":16000,"ch":1,"codec":"ima_adpcm","adpcm_frame_header":true} */
```

---

## 8. 新客户端联调自检清单

开发完成后，请按顺序逐条验收：

- [ ] **1. UDP 自动发现**：向广播地址 `7801` 发 `AGENTDECK_DISCOVER_V1`，能解析出 `port`、`gateway_port`、`auth_required`、`capabilities`。
- [ ] **2. 握手与鉴权**：未开 Token 时收到 `HELLO_ACK {ok:true}`；PC 设置 `auth_token` 后无 Token / 错 Token 被正确拒绝（TCP `ok:false`, HTTP/WS `401`），正确 Token 正常放行。
- [ ] **3. 心跳与重连**：每 `8–15 s` `PING` 正常回 `PONG`；模拟重启 PC 端或断开 Wi-Fi 后，客户端使用同一个稳定 `device_id` 重连并重新完成 `HELLO_ACK`，旧缓冲不会串入新句。
- [ ] **4. 短句录音上屏**：说一句 2–5 秒中文，PC 悬浮窗从「录音中」秒切「识别中…」再上屏并归零，客户端收到 `ok: true` 的 `RESULT`。
- [ ] **5. 取消录音归零**：开始录音后发 `AUDIO_CANCEL`，确认 PC 悬浮窗立刻回到空闲且客户端**未收到**错误 `RESULT`。
- [ ] **6. 采样率 / 编码兼容**：若客户端输出 `44.1/48 kHz` 双声道或 `ima_adpcm`，确认服务端自动重采样/解码后识别结果正常。
- [ ] **7. 扩展按键与文本直输**：验证 `backspace`、`enter`、`comma`、`period`、`undo`、`tab`、`up/down/left/right` 生效，以及 `TEXT_ACTION` / `POST /api/v1/text` 绕过 ASR 直接上屏且记入历史。
- [ ] **8. 有 / 无光标传图验证**：
  - 光标停在记事本/微信输入框时传图 → 返回 `ok:true, pasted:true, clipboard:true` 且图片自动粘贴；
  - 切到桌面或非输入窗口时传图 → 返回 `ok:true, pasted:false, clipboard:true`，图片保留在剪贴板且 PC 弹出提示（客户端不报断线错）。
- [ ] **9. 双向状态同步与开关遥控**：声明 `"state_sync"` 后在 PC 切换「自动上屏」/「回车」，客户端即时收到 `SERVER_STATE` 更新 UI；从客户端发 `CONTROL` 切换开关，PC 主窗口、托盘与迷你窗同步更新且重启后保留。
