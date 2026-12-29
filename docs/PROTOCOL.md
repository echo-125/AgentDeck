# AgentDeck 开放接入协议规范（`voice-device-v2.1` + HTTP/WS 网关）

本文档定义了 AgentDeck Windows 桌面端（`desktop-ime`）对局域网多设备开放的全部接入协议，适用于 iOS/Android 客户端、浏览器工具、桌面扩展、ESP32 / 蓝牙麦克风等异构硬件。

- **TCP 二进制协议端口**：默认 `7801`（`config.toml` 的 `listen_port`）
- **UDP 自动发现端口**：与 `listen_port` 相同（默认 `7801`）
- **HTTP REST + WebSocket 网关端口**：默认 `7802`（`config.toml` 的 `gateway_enabled` / `gateway_port`）
- **鉴权开关**：`config.toml` 的 `auth_token` 为空字符串 `""` 时开放局域网；非空时所有受保护入口要求一致的 token。

> **向后兼容承诺**：`v1`（无握手直推 `AUDIO_START` / `AUDIO_PCM`）与 `v2`（仅认识 `0x01..0x09` 帧）的旧客户端（包括现有 iPhone 4s / iOS 6 App）无需修改即可继续工作。服务端**绝不会**向未在 `HELLO.capabilities` 中声明 `"state_sync"` 的客户端主动下发 `0x0C SERVER_STATE` 帧。

---

## 1. UDP 局域网自动发现

向局域网广播地址或目标 IP 的 `listen_port`（默认 `7801`）发送固定探测包：

```text
AGENTDECK_DISCOVER_V1
```

服务端回复 JSON：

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
}
```

当 `gateway_enabled = false` 时，回复中不包含 `gateway_port` 字段。

---

## 2. 鉴权规则

| 传输方式 | 携带方式 | 失败响应 |
| --- | --- | --- |
| TCP `v2.1` | `HELLO` JSON 中 `"token": "<token>"` | 返回 `HELLO_ACK {ok:false, err:"unauthorized", auth_required:true}` 并关闭连接；未握手直接发 `AUDIO_*` 也会被拒绝 |
| HTTP REST | 请求头 `Authorization: Bearer <token>` | `401 Unauthorized` `{"ok":false,"err":"unauthorized"}`（`GET /api/v1/health` 保持免鉴权） |
| WebSocket | Upgrade URL 查询参数 `/ws?token=<token>`（也兼容 `Authorization: Bearer <token>`） | `401 Unauthorized` |

服务端内部使用常量时间比较（`constant_time_eq`）。

---

## 3. TCP 二进制协议（`voice-device-v2.1`）

### 3.1 帧格式

```text
+--------+------------------+-------------------+
| 1 B    | 4 B big-endian   | N B payload       |
| type   | payload length N | payload           |
+--------+------------------+-------------------+
```

- 常规单帧 payload 上限：**`4 MiB`**（`0x00400000`）；`0x0E IMAGE_ACTION` 专属上限：**`12 MiB`**（`12_582_912` 字节，由 `max_payload_for(kind)` 区分）。
- `HELLO` 整帧（含 5 字节头）上限：**`4 KiB`**。
- 超时预算：首帧 `3 s`、单帧总时长 `15 s`、空闲 `120 s`（总墙钟预算，慢速逐字节发送无法续期）。
- 并发上限：最多 `32` 条连接（TCP + WS + HTTP 共享），`2` 路并发 ASR 工作线程，`64` 个排队任务，单句音频上限 `60 s` 或解码后 `16 MiB`。
- 未知帧类型会被安全忽略，不破坏连接。

### 3.2 帧类型表

| type | 名称 | 方向 | 上限 | 说明 |
| --- | --- | --- | --- | --- |
| `0x01` | `AUDIO_START` | C → S | — | JSON `{rate, ch, codec, adpcm_frame_header, inject?}`，见 §4 |
| `0x02` | `AUDIO_PCM` | C → S | `4 MiB` | 原始音频分片（`pcm_s16le` 或 `ima_adpcm`） |
| `0x03` | `AUDIO_STOP` | C → S | `0` | 提交本句识别，等待 `0x04 RESULT` |
| `0x04` | `RESULT` | S → C | — | JSON `{ok, text, ms, err}`（`IMAGE_ACTION` 另含 `action:"image"`, `pasted`, `clipboard`, `width`, `height`） |
| `0x05` | `PING` | 双向 | — | 任意 payload |
| `0x06` | `PONG` | 双向 | — | 原样回显 `PING` payload |
| `0x07` | `HELLO` | C → S | 整帧 `4 KiB` | JSON 设备信息、能力协商与可选鉴权 |
| `0x08` | `HELLO_ACK` | S → C | — | JSON 握手确认、能力列表与当前状态摘要 |
| `0x09` | `KEY_ACTION` | C → S | `256 B` | JSON `{key, repeat}`，受前台守卫与 `auto_inject` 约束（**不回 `RESULT`**，非法帧静默忽略） |
| `0x0A` | `AUDIO_CANCEL` | C → S | `256 B` | **v2.1 新增**：取消当前录音，清空缓冲并复位状态（**不回 `RESULT`**） |
| `0x0B` | `TEXT_ACTION` | C → S | `8 KiB` | **v2.1 新增**：JSON `{text, enter}`，绕过 ASR 直接安全注入文本，回 `0x04 RESULT`（`{ok, text, ms:0, err}`） |
| `0x0C` | `SERVER_STATE` | S → C | — | **v2.1 新增**：仅推给声明 `"state_sync"` 能力的客户端 |
| `0x0D` | `CONTROL` | C → S | `512 B` | **v2.1 新增**：远程切换 `auto_inject` / `auto_enter` 或查询状态，成功回 `0x0C SERVER_STATE`，失败回 `0x04 RESULT` 错误 |
| `0x0E` | `IMAGE_ACTION` | C → S | **`12 MiB`** | **v2.2 扩展**：`[meta_len: 2B BE][meta_json][image_bytes]`，解码写入 `CF_DIB` 剪贴板并按策略智能粘贴，回 `0x04 RESULT` |

### 3.3 `HELLO` 与 `HELLO_ACK`

`HELLO`（所有字段均可选，未知字段忽略）：

```json
{
  "device_id": "esp32-desk-01",
  "device_name": "桌面麦克风",
  "device_type": "mcu",
  "platform": "esp32",
  "trigger_mode": "hold",
  "sample_rate": 16000,
  "channels": 1,
  "proto": 2,
  "app_version": "1.0.0",
  "client_version": "0.1.0",
  "capabilities": ["audio_ima_adpcm", "audio_cancel", "state_sync"],
  "token": ""
}
```

`HELLO_ACK`：

```json
{
  "ok": true,
  "session": "esp32-desk-01",
  "proto": 2,
  "proto_minor": 1,
  "server": "AgentDeck IME",
  "server_version": "1.0.0",
  "capabilities": [
    "audio_pcm", "audio_ima_adpcm", "audio_cancel",
    "key_action", "text_action", "image_action",
    "control", "state_sync", "ws", "http"
  ],
  "ws_port": 7802,
  "auth_required": false,
  "state": {
    "engine_ready": true,
    "model": "ggml-large-v3-turbo-q5_0.bin",
    "phase": "空闲",
    "auto_inject": true,
    "auto_enter": false,
    "active_devices": 1
  }
}
```

字段长度裁剪：`device_id` / `device_name` / `platform` / `trigger_mode` / `app_version` 上限 `128 B`；`device_type` / `client_version` 上限 `64 B`；`token` 上限 `256 B`；`capabilities` 最多保留 `32` 项（每项 ≤ `64 B`）。

当 `capabilities` 包含 `"state_sync"` 时，服务端会在 `HELLO_ACK` 之后立刻推送首包 `0x0C SERVER_STATE`，并在引擎/阶段/开关/活跃设备变化时去重广播。

### 3.4 `KEY_ACTION`（`0x09`）安全白名单

```json
{ "key": "undo", "repeat": 1 }
```

- `repeat` 钳制范围：`1..=10`（默认 `1`）。
- 大小写不敏感；非法/未知按键在 TCP 上静默忽略不破连，在 HTTP 上返回 `400`，在 WS 上返回 `type: "error"`。
- 全部按键共用进程级互斥锁、5 重前台安全守卫（无窗口/本工具窗口/桌面壳/全屏/UIPI 提权）与 `auto_inject` 开关。

| `key` 值 | 动作 | 投递方式 |
| --- | --- | --- |
| `backspace` | 退格 | `VK_BACK` |
| `enter` | 回车 | `VK_RETURN` |
| `comma` | 中文逗号 `，` | `KEYEVENTF_UNICODE`（零剪贴板） |
| `period` | 中文句号 `。` | `KEYEVENTF_UNICODE`（零剪贴板） |
| `undo` | 撤销 `Ctrl+Z` | 修饰键序列（失败逆序释放防卡死） |
| `space` | 空格 | `VK_SPACE` |
| `tab` | Tab | `VK_TAB` |
| `esc` / `escape` | Esc | `VK_ESCAPE` |
| `delete` / `del` | Delete | `VK_DELETE` |
| `up` / `down` / `left` / `right` | 方向键 | `VK_UP` / `VK_DOWN` / `VK_LEFT` / `VK_RIGHT` |

### 3.5 `TEXT_ACTION`（`0x0B`）与 `CONTROL`（`0x0D`）

- `TEXT_ACTION`：
  ```json
  { "text": "你好，AgentDeck", "enter": false }
  ```
  空文本（或纯空白）或超过 `8 KiB` 会被拒绝；成功后直接注入到当前光标（不经过 ASR）并记入桌面端历史记录。
- `CONTROL`：
  ```json
  { "op": "set_auto_inject", "value": false }
  ```
  支持 `op`：`"set_auto_inject"`（需布尔 `value`）、`"set_auto_enter"`（需布尔 `value`）、`"get_state"`（无需 `value`）。切换开关会立即持久化到 `config.toml`、刷新主窗口/托盘/迷你窗，并广播 `SERVER_STATE`。

### 3.6 `IMAGE_ACTION`（`0x0E`，上限 `12 MiB`）

Payload 二进制布局：

```text
+--------------------+--------------------+----------------------+
| 2 B big-endian     | M B (optional)     | remaining bytes      |
| meta_len M         | meta_json (UTF-8)  | JPEG / PNG / BMP     |
+--------------------+--------------------+----------------------+
```

- `meta_len == 0` 时可直接跟裸图片字节。
- `meta_json` 示例：`{"mime":"image/jpeg","filename":"photo.jpg"}`（上限 `4 KiB`）。
- 服务端通过系统 `gdiplus.dll` 解码（防炸弹限制：单边 ≤ `16384`、总像素 ≤ `64_000_000`）为 24-bit BGR bottom-up `CF_DIB` 写入系统剪贴板（**不还原旧剪贴板**），再按 `image_paste_mode`（`auto` / `clipboard_only` / `always_paste`）、`auto_inject` 开关与 5 重前台安全守卫决定是否自动 `Ctrl+V`。
  - 当 `image_paste_mode == "clipboard_only"` 或 `auto_inject == false` 时仅存入剪贴板（`pasted: false, clipboard: true`）。
  - `"auto"` 模式下先通过 `GetGUIThreadInfo` 检查光标，再通过 COM `IUIAutomation` 检查焦点控件是否为可编辑输入元素（`Edit` / `Document` / `ComboBox` 或可写 `ValuePattern` / `TextPattern`，不可用时安全降级）。
- 完成后回传 `0x04 RESULT` JSON：
  ```json
  {"ok":true,"action":"image","pasted":false,"clipboard":true,"width":1080,"height":1920,"text":"图片已存入剪贴板","ms":24,"err":""}
  ```

---

## 4. 音频格式、重采样与 `IMA-ADPCM` 规范

`AUDIO_START` JSON 示例：

```json
{
  "rate": 16000,
  "ch": 1,
  "codec": "pcm_s16le",
  "adpcm_frame_header": false,
  "inject": false
}
```

- **采样率**：支持 `8000..=48000 Hz`（越界回退 `16000`）。
- **声道数**：支持 `1`（单声道）或 `2`（立体声，默认 `1`；`ima_adpcm` 强制按单声道处理）。
- **单句注入覆盖（`inject`，可选）**：省略或为 `null` 时跟随服务端全局 `auto_inject` 开关（100% 向后兼容）；显式传入 `false` 时，该句仍正常执行 VAD、ASR、术语修正与历史记录并回传 `RESULT`（`injected: false`），但**跳过本句 PC 自动上屏**，不影响全局开关与其他设备（用于手机端草稿审改模式）。
- **统一归一化**：服务端在进入 VAD 与 ASR 之前，会自动将立体声平均下混为单声道，并将非 `16 kHz` 音频重采样为 **`16 kHz / 16-bit LE / 单声道`**（上采样线性插值，下采样三角低通滤波防混叠）。

### `ima_adpcm`（4-bit Intel/DVI/IMA ADPCM，4:1 压缩）

每个字节打包 2 个 4-bit 采样：**低半字节（`byte & 0x0F`）在前，高半字节（`byte >> 4`）在后**。使用标准 89 级 `step_table` 与 16 项 `index_table`。

支持两种分包方式：

1. **连续流模式（默认，`adpcm_frame_header: false`）**：
   - 一句录音开始时解码器初始化为 `predictor = 0, step_index = 0`；
   - 后续每个 `AUDIO_PCM` 分片（或 WS 二进制帧、HTTP 请求体）均为纯压缩 nibble 字节流，解码器跨分片维持状态。
   - 16 kHz 单声道带宽仅 **8 KB/s**（对比原始 PCM 的 32 KB/s）。
2. **自包含分帧模式（`adpcm_frame_header: true`）**：
   - 每个音频分片（或单次 HTTP 请求体）前 4 字节固定为：
     ```text
     [predictor: i16 LE (2 B)][step_index: u8 (0..=88)][flags: u8 (bit 0 = 末尾含 1 个填充 nibble)]
     ```
   - 紧跟其后为压缩 nibble 字节流；解码器每包使用包头状态重置，先输出 `predictor` 作为首个采样，再依次展开 nibble。适合丢包恢复或 ESP32 独立采包。

---

## 5. HTTP REST API（默认 `http://<pc-ip>:7802`）

所有响应均为 JSON 且附带标准局域网 CORS 头（`Access-Control-Allow-Origin: *`），支持 `OPTIONS` 预检（返回 `204 No Content`）。

| 方法与路径 | 鉴权 | 请求体 / 参数 | 成功响应 |
| --- | --- | --- | --- |
| `GET /api/v1/health` | 免 | 无 | `{ok, server, version, proto, proto_major, proto_minor, engine_ready, auth_required}` |
| `GET /api/v1/status` | 是 | 无 | `{ok, server, version, proto, engine_ready, model, phase, auto_inject, auto_enter, active_devices, devices[], listen_port, gateway_port, auth_required, capabilities[], lan_ips[]}` |
| `POST /api/v1/text` | 是 | JSON `{"text":"...","enter":false}` | `{ok, summary, err}` |
| `POST /api/v1/key` | 是 | JSON `{"key":"enter","repeat":1}` | `{ok, summary, err}` |
| `POST /api/v1/control` | 是 | JSON `{"op":"set_auto_inject","value":true}` | `{ok, state, err}` |
| `POST /api/v1/audio` | 是 | `Content-Type: audio/wav` / `audio/x-wav` / `audio/wave`（16-bit PCM WAV）；或原始流 + `?rate=16000&ch=1&codec=pcm_s16le`（可选 `adpcm_frame_header=true`、`device_name=...`/`origin=...`），请求体上限 `16 MiB`（`ima_adpcm` 解码估算 `body.len()*4` ≤ `16 MiB + 4`） | `{ok, text, raw, ms, injected, summary, err}` |
| `POST /api/v1/image` | 是 | `Content-Type` 为空或 `image/jpeg` / `image/jpg` / `image/png` / `image/bmp` / `image/x-ms-bmp`（可选 `?filename=...&device_name=...`/`origin=...`），上限 `12 MiB` | `200`: `{ok, pasted, clipboard, width, height, target_app, summary, err}`（解码/MIME/空图失败回 `400`） |

### 常见 HTTP 状态码

- `200 OK`：请求已处理（业务拦截/静音/识别失败通过 `ok: false` 与 `err` 表达）。
- `204 No Content`：CORS `OPTIONS` 预检成功。
- `400 Bad Request`：JSON/参数非法、文本为空、WAV 格式不支持或编码未知。
- `401 Unauthorized`：开启 `auth_token` 后缺失或错误的 Token。
- `404 Not Found` / `405 Method Not Allowed`：未知路由或 HTTP 方法不匹配。
- `413 Payload Too Large`：请求体或音频时长/解码后体积超过 `16 MiB` / `60 s`。
- `503 Service Unavailable`：连接数或 ASR 队列已满。
- `504 Gateway Timeout`：等待 ASR 识别结果超时（`120 s`）。

---

## 6. WebSocket 协议（`ws://<pc-ip>:7802/ws`）

遵循 RFC 6455（客户端帧必须携带 mask，支持分片与标准 Ping/Pong/Close 控制帧）。

- **文本帧**：UTF-8 JSON 信封，以 `"type"` 字段区分消息类型（上限 `64 KiB`）。
- **二进制帧**：当前录音的音频分片（`pcm_s16le` 或 `ima_adpcm`，上限 `4 MiB`）。

### 客户端 → 服务端

| `type` | 示例 |
| --- | --- |
| `hello` | `{"type":"hello","device_id":"web-1","device_name":"Browser","device_type":"web","capabilities":["state_sync"],"token":""}` |
| `audio_start` | `{"type":"audio_start","rate":16000,"ch":1,"codec":"pcm_s16le","adpcm_frame_header":false}`（可选 `"inject":false` 跳过单句自动上屏） |
| `audio_stop` | `{"type":"audio_stop"}` |
| `audio_cancel` | `{"type":"audio_cancel"}`（payload ≤ `256 B`，不回 `result`） |
| `key_action` | `{"type":"key_action","key":"backspace","repeat":2}`（payload ≤ `256 B`，成功无回包，失败回 `error`） |
| `text_action` | `{"type":"text_action","text":"直接上屏","enter":true}`（payload ≤ `8 KiB`，回 `result`） |
| `control` | `{"type":"control","op":"set_auto_enter","value":true}`（payload ≤ `512 B`，回扁平 `server_state`） |
| `ping` | `{"type":"ping","payload":"t1"}` |

### 服务端 → 客户端

| `type` | 字段 |
| --- | --- |
| `hello_ack` | `ok`, `session`, `proto`, `proto_minor`, `server`, `server_version`, `capabilities`, `ws_port`, `auth_required`, `state` |
| `result` | `ok`, `text`, `raw`, `ms`, `injected`, `summary`, `err` |
| `server_state` | `engine_ready`, `model`, `phase`, `auto_inject`, `auto_enter`, `active_devices` |
| `pong` | `payload`（若请求携带） |
| `error` | `err`, `op`（可选） |

---

## 7. 快速调用示例

### curl 示例

```bash
# 1. 健康检查（免鉴权）
curl http://192.168.1.100:7802/api/v1/health

# 2. 查询状态（若设置了 auth_token，加上 Authorization 头）
curl -H "Authorization: Bearer YOUR_TOKEN" \
  http://192.168.1.100:7802/api/v1/status

# 3. 直接安全上屏一段文字并回车
curl -X POST http://192.168.1.100:7802/api/v1/text \
  -H "Content-Type: application/json" \
  -d '{"text":"你好，世界","enter":true}'

# 4. 触发远程按键（撤销 Ctrl+Z）
curl -X POST http://192.168.1.100:7802/api/v1/key \
  -H "Content-Type: application/json" \
  -d '{"key":"undo","repeat":1}'

# 5. 上传 WAV 文件识别并上屏
curl -X POST http://192.168.1.100:7802/api/v1/audio \
  -H "Content-Type: audio/wav" \
  --data-binary @desktop-ime/tests/fixtures/zh-test.wav
```

> 注：`POST /api/v1/key` 与 `/api/v1/text` 仅在 `auto_inject = true` 且通过前台守卫时返回 `ok: true`；`POST /api/v1/image` 为单帧上传，WebSocket 当前不承载图片帧（传图请用 HTTP `POST /api/v1/image` 或 TCP `0x0E IMAGE_ACTION`）。

### 最小 Python 客户端示例（~30 行，零第三方依赖，TCP `v2.1`）

```python
import json, socket, struct

def send_frame(sock, kind, payload=b""):
    sock.sendall(struct.pack(">BI", kind, len(payload)) + payload)

def recv_frame(sock):
    hdr = b""
    while len(hdr) < 5:
        chunk = sock.recv(5 - len(hdr))
        if not chunk:
            return None, b""
        hdr += chunk
    kind, length = struct.unpack(">BI", hdr)
    data = b""
    while len(data) < length:
        chunk = sock.recv(length - len(data))
        if not chunk:
            raise EOFError("truncated frame")
        data += chunk
    return kind, data

with socket.create_connection(("192.168.1.100", 7801), timeout=5) as s:
    hello = {"device_id": "py-demo", "device_type": "bridge", "capabilities": ["state_sync"]}
    send_frame(s, 0x07, json.dumps(hello).encode())
    print("ACK:", json.loads(recv_frame(s)[1]))
    print("STATE:", json.loads(recv_frame(s)[1]))

    # 直接安全注入文本（不经过 ASR）
    send_frame(s, 0x0B, json.dumps({"text": "来自 Python 的测试", "enter": False}).encode())
    print("RESULT:", json.loads(recv_frame(s)[1]))

    # 或发起一次录音（此处演示主动取消）
    send_frame(s, 0x01, json.dumps({"rate": 16000, "ch": 1, "codec": "pcm_s16le"}).encode())
    send_frame(s, 0x0A, b"")  # AUDIO_CANCEL：立即复位，不触发错误 RESULT
```
