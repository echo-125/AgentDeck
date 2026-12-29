//! Zero-dependency HTTP/1.1 REST + RFC 6455 WebSocket universal access gateway.
//!
//! Runs on `config.gateway_port` (default `7802`) and shares the exact same
//! connection cap, ASR worker pool, device table, `SERVER_STATE` broadcast
//! registry, `auto_inject` toggles, and 5-layer foreground safety guards as
//! the binary TCP server in `crate::net`.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::audio;
use crate::net::{
    self, anon_id, check_auth_token, clip, execute_control, execute_image_action,
    execute_key_action, execute_text_action, hello_ack_error, hello_ack_value, level_of,
    pcm_limit_message, pcm_limit_violation, register_session, AsrJob, AsrPendingGuard, AsrResult,
    ConnEntry, Hello, ServerShared, Subscriber, LEVEL_NOTIFY_INTERVAL,
};
use crate::protocol::{
    self, AudioCodec, AudioStart, ControlOp, ImageMeta, KeyAction, TextActionRequest,
    MAX_AUDIO_CANCEL_BYTES, MAX_CONTROL_BYTES, MAX_KEY_ACTION_BYTES, MAX_PAYLOAD,
    MAX_TEXT_ACTION_BYTES, PROTO_MAJOR, PROTO_MINOR, SERVER_CAPABILITIES, SERVER_NAME,
    SERVER_VERSION,
};
use crate::state::{ConnectionId, Notify};

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const MAX_WS_TEXT_BYTES: usize = 64 * 1024;
const MAX_WS_BINARY_BYTES: usize = MAX_PAYLOAD;
const HTTP_HEADER_TIMEOUT: Duration = Duration::from_secs(5);
const HTTP_BODY_TIMEOUT: Duration = Duration::from_secs(30);
const HTTP_ASR_WAIT_TIMEOUT: Duration = Duration::from_secs(120);
const READ_POLL_SLICE: Duration = Duration::from_millis(50);

const CORS_HEADERS: &str = concat!(
    "Access-Control-Allow-Origin: *\r\n",
    "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n",
    "Access-Control-Allow-Headers: Content-Type, Authorization\r\n",
);

// ------------------------------------------------------------ SHA-1 & Base64

/// Minimal FIPS 180-4 SHA-1 used exclusively for RFC 6455 WebSocket handshakes.
pub fn sha1(input: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(input.len() + 72);
    msg.extend_from_slice(input);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    let mut w = [0u32; 80];
    for chunk in msg.chunks_exact(64) {
        for (i, slot) in w[..16].iter_mut().enumerate() {
            let o = i * 4;
            *slot = u32::from_be_bytes([chunk[o], chunk[o + 1], chunk[o + 2], chunk[o + 3]]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }

        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &word) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDCu32),
                _ => (b ^ c ^ d, 0xCA62_C1D6u32),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }

        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut digest = [0u8; 20];
    digest[0..4].copy_from_slice(&h0.to_be_bytes());
    digest[4..8].copy_from_slice(&h1.to_be_bytes());
    digest[8..12].copy_from_slice(&h2.to_be_bytes());
    digest[12..16].copy_from_slice(&h3.to_be_bytes());
    digest[16..20].copy_from_slice(&h4.to_be_bytes());
    digest
}

/// Minimal RFC 4648 Base64 encoder (with `=` padding).
pub fn base64_encode(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

pub fn ws_accept_key(client_key: &str) -> String {
    let mut combined = String::with_capacity(client_key.len() + WS_GUID.len());
    combined.push_str(client_key.trim());
    combined.push_str(WS_GUID);
    base64_encode(&sha1(combined.as_bytes()))
}

// ------------------------------------------------------------ GatewayHandle

pub struct GatewayHandle {
    pub port: u16,
    accept: Mutex<Option<JoinHandle<()>>>,
}

impl GatewayHandle {
    pub(crate) fn start(shared: Arc<ServerShared>, port: u16) -> Result<Self, String> {
        let listener = TcpListener::bind(("0.0.0.0", port))
            .map_err(|e| format!("网关监听端口 {port} 失败: {e}"))?;
        let actual_port = listener.local_addr().map(|a| a.port()).unwrap_or(port);
        shared.set_gateway_port(Some(actual_port));

        let accept_shared = shared.clone();
        let handle = thread::Builder::new()
            .name("agentdeck-gateway".into())
            .spawn(move || accept_loop(accept_shared, listener))
            .map_err(|e| format!("启动 HTTP/WS 网关线程失败: {e}"))?;

        Ok(GatewayHandle {
            port: actual_port,
            accept: Mutex::new(Some(handle)),
        })
    }

    pub(crate) fn stop(&self) {
        let _ = TcpStream::connect(("127.0.0.1", self.port));
        if let Some(handle) = self.accept.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = handle.join();
        }
    }
}

fn accept_loop(shared: Arc<ServerShared>, listener: TcpListener) {
    while shared.running.load(Ordering::Acquire) {
        match listener.accept() {
            Ok((stream, _)) => {
                if !shared.running.load(Ordering::Acquire) {
                    let _ = stream.shutdown(Shutdown::Both);
                    break;
                }
                let _ = stream.set_nodelay(true);
                let stream = Arc::new(stream);
                let cancel = Arc::new(AtomicBool::new(false));
                let conn_id = ConnectionId(shared.next_conn.fetch_add(1, Ordering::Relaxed));

                let accepted = {
                    let mut connections =
                        shared.connections.lock().unwrap_or_else(|e| e.into_inner());
                    if connections.len() >= shared.limits.max_connections {
                        false
                    } else {
                        connections.insert(
                            conn_id,
                            ConnEntry {
                                stream: stream.clone(),
                                cancel: cancel.clone(),
                            },
                        );
                        true
                    }
                };
                if !accepted {
                    let mut s = stream.as_ref();
                    let _ = write_http_json(
                        &mut s,
                        503,
                        "Service Unavailable",
                        &serde_json::json!({ "ok": false, "err": "连接数已达上限" }),
                    );
                    let _ = stream.shutdown(Shutdown::Both);
                    continue;
                }

                let thread_shared = shared.clone();
                let thread_stream = stream.clone();
                let thread_cancel = cancel.clone();
                let spawned = thread::Builder::new()
                    .name(format!("agentdeck-gw-{}", conn_id.0))
                    .spawn(move || {
                        handle_client(thread_shared.clone(), conn_id, thread_stream, thread_cancel);
                        thread_shared
                            .subscribers
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&conn_id);
                        thread_shared
                            .connections
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&conn_id);
                        thread_shared
                            .conn_threads
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&conn_id);
                    });
                match spawned {
                    Ok(handle) => {
                        let mut map = shared
                            .conn_threads
                            .lock()
                            .unwrap_or_else(|e| e.into_inner());
                        map.retain(|_, h| !h.is_finished());
                        map.insert(conn_id, handle);
                    }
                    Err(_) => {
                        shared
                            .connections
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&conn_id);
                        let _ = stream.shutdown(Shutdown::Both);
                    }
                }
            }
            Err(_) => {
                if !shared.running.load(Ordering::Acquire) {
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
    }
}

// ------------------------------------------------------------ HTTP parsing

struct HttpRequest {
    method: String,
    path: String,
    query: HashMap<String, String>,
    headers: HashMap<String, String>,
    leftover: Vec<u8>,
}

fn is_timeout(e: &io::Error) -> bool {
    matches!(e.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock)
}

fn read_some_cancellable(
    stream: &TcpStream,
    buf: &mut [u8],
    deadline: Instant,
    cancel: &AtomicBool,
) -> Result<usize, &'static str> {
    loop {
        if cancel.load(Ordering::Acquire) {
            return Err("cancelled");
        }
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            return Err("timeout");
        }
        let slice = rem.min(READ_POLL_SLICE).max(Duration::from_millis(1));
        let _ = stream.set_read_timeout(Some(slice));
        let mut r = stream;
        match r.read(buf) {
            Ok(n) => return Ok(n),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) if is_timeout(&e) => continue,
            Err(_) => return Err("io"),
        }
    }
}

fn read_exact_cancellable(
    stream: &TcpStream,
    buf: &mut [u8],
    deadline: Instant,
    cancel: &AtomicBool,
) -> Result<(), &'static str> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let n = read_some_cancellable(stream, &mut buf[filled..], deadline, cancel)?;
        if n == 0 {
            return Err("eof");
        }
        filled += n;
    }
    Ok(())
}

fn parse_query(q: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for pair in q.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = match pair.split_once('=') {
            Some((k, v)) => (k, v),
            None => (pair, ""),
        };
        out.insert(percent_decode(k), percent_decode(v));
    }
    out
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                    out.push((hi << 4) | lo);
                    i += 3;
                } else {
                    out.push(b'%');
                    i += 1;
                }
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn read_http_request(
    stream: &TcpStream,
    cancel: &AtomicBool,
) -> Result<Option<HttpRequest>, (u16, &'static str, &'static str)> {
    let deadline = Instant::now() + HTTP_HEADER_TIMEOUT;
    let mut buf = Vec::with_capacity(1024);
    let mut tmp = [0u8; 2048];
    let header_end = loop {
        match read_some_cancellable(stream, &mut tmp, deadline, cancel) {
            Ok(0) => return Ok(None),
            Ok(n) => {
                buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break pos;
                }
                if buf.len() > MAX_HTTP_HEADER_BYTES {
                    return Err((431, "Request Header Fields Too Large", "请求头过大"));
                }
            }
            Err(_) => return Ok(None),
        }
    };

    let head = std::str::from_utf8(&buf[..header_end])
        .map_err(|_| (400, "Bad Request", "请求头编码错误"))?;
    let mut lines = head.split("\r\n");
    let req_line = lines
        .next()
        .ok_or((400, "Bad Request", "缺少请求行"))?;
    let mut parts = req_line.split_whitespace();
    let method = parts
        .next()
        .ok_or((400, "Bad Request", "缺少请求方法"))?
        .to_ascii_uppercase();
    let target = parts.next().ok_or((400, "Bad Request", "缺少请求路径"))?;

    let (path, query) = match target.split_once('?') {
        Some((p, q)) => (p.to_string(), parse_query(q)),
        None => (target.to_string(), HashMap::new()),
    };

    let mut headers = HashMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_string());
        }
    }

    let leftover = buf[header_end + 4..].to_vec();
    Ok(Some(HttpRequest {
        method,
        path,
        query,
        headers,
        leftover,
    }))
}

fn read_http_body(
    stream: &TcpStream,
    req: &HttpRequest,
    max_bytes: usize,
    cancel: &AtomicBool,
) -> Result<Vec<u8>, (u16, &'static str, &'static str)> {
    if req
        .headers
        .get("expect")
        .is_some_and(|v| v.eq_ignore_ascii_case("100-continue"))
    {
        let mut s = stream;
        let _ = s.write_all(b"HTTP/1.1 100 Continue\r\n\r\n");
        let _ = s.flush();
    }

    if let Some(te) = req.headers.get("transfer-encoding") {
        if te.to_ascii_lowercase().contains("chunked") {
            return read_chunked_body(stream, &req.leftover, max_bytes, cancel);
        }
    }

    let content_len = req
        .headers
        .get("content-length")
        .map(|v| v.parse::<usize>())
        .transpose()
        .map_err(|_| (400, "Bad Request", "Content-Length 非法"))?
        .unwrap_or(0);

    if content_len > max_bytes {
        return Err((413, "Payload Too Large", "请求体超过上限"));
    }

    let mut body = Vec::with_capacity(content_len.min(64 * 1024));
    let take = req.leftover.len().min(content_len);
    body.extend_from_slice(&req.leftover[..take]);
    if body.len() < content_len {
        let deadline = Instant::now() + HTTP_BODY_TIMEOUT;
        let mut chunk = [0u8; 16 * 1024];
        while body.len() < content_len {
            let need = (content_len - body.len()).min(chunk.len());
            let n = read_some_cancellable(stream, &mut chunk[..need], deadline, cancel)
                .map_err(|_| (408, "Request Timeout", "读取请求体超时或连接中断"))?;
            if n == 0 {
                return Err((400, "Bad Request", "请求体提前结束"));
            }
            body.extend_from_slice(&chunk[..n]);
        }
    }
    Ok(body)
}

fn read_chunked_body(
    stream: &TcpStream,
    leftover: &[u8],
    max_bytes: usize,
    cancel: &AtomicBool,
) -> Result<Vec<u8>, (u16, &'static str, &'static str)> {
    let deadline = Instant::now() + HTTP_BODY_TIMEOUT;
    let mut raw = leftover.to_vec();
    let mut out = Vec::new();
    let mut pos = 0usize;
    let mut tmp = [0u8; 4096];

    loop {
        while raw[pos..].windows(2).position(|w| w == b"\r\n").is_none() {
            if raw.len() - pos > 256 {
                return Err((400, "Bad Request", "chunked 长度行异常"));
            }
            let n = read_some_cancellable(stream, &mut tmp, deadline, cancel)
                .map_err(|_| (408, "Request Timeout", "读取请求体超时"))?;
            if n == 0 {
                return Err((400, "Bad Request", "chunked 请求体提前结束"));
            }
            raw.extend_from_slice(&tmp[..n]);
        }
        let line_end = pos + raw[pos..].windows(2).position(|w| w == b"\r\n").unwrap();
        let line = std::str::from_utf8(&raw[pos..line_end])
            .map_err(|_| (400, "Bad Request", "chunked 长度行编码错误"))?;
        let hex = line.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(hex, 16)
            .map_err(|_| (400, "Bad Request", "chunked 长度非法"))?;
        pos = line_end + 2;
        if size == 0 {
            return Ok(out);
        }
        if out.len().saturating_add(size) > max_bytes {
            return Err((413, "Payload Too Large", "请求体超过上限"));
        }
        let need_total = pos.saturating_add(size).saturating_add(2);
        while raw.len() < need_total {
            let n = read_some_cancellable(stream, &mut tmp, deadline, cancel)
                .map_err(|_| (408, "Request Timeout", "读取请求体超时"))?;
            if n == 0 {
                return Err((400, "Bad Request", "chunked 数据提前结束"));
            }
            raw.extend_from_slice(&tmp[..n]);
        }
        out.extend_from_slice(&raw[pos..pos + size]);
        pos += size + 2;
    }
}

fn write_http_response(
    out: &mut impl Write,
    status: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
) -> io::Result<()> {
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\n{CORS_HEADERS}Connection: close\r\n\r\n",
        body.len()
    );
    out.write_all(head.as_bytes())?;
    if !body.is_empty() {
        out.write_all(body)?;
    }
    out.flush()
}

fn write_http_json(
    out: &mut impl Write,
    status: u16,
    reason: &str,
    value: &serde_json::Value,
) -> io::Result<()> {
    let body = value.to_string();
    write_http_response(
        out,
        status,
        reason,
        "application/json; charset=utf-8",
        body.as_bytes(),
    )
}

fn bearer_token(req: &HttpRequest) -> Option<&str> {
    let auth = req.headers.get("authorization")?;
    let mut parts = auth.splitn(2, ' ');
    let scheme = parts.next()?.trim();
    let token = parts.next()?.trim();
    if scheme.eq_ignore_ascii_case("bearer") && !token.is_empty() {
        Some(token)
    } else {
        None
    }
}

fn http_authorized(shared: &ServerShared, req: &HttpRequest, allow_query: bool) -> bool {
    let cfg = shared.state.config();
    if !cfg.auth_required() {
        return true;
    }
    if let Some(tok) = bearer_token(req) {
        if check_auth_token(&cfg.auth_token, tok) {
            return true;
        }
    }
    if allow_query {
        if let Some(tok) = req.query.get("token") {
            if check_auth_token(&cfg.auth_token, tok) {
                return true;
            }
        }
    }
    false
}

fn handle_client(
    shared: Arc<ServerShared>,
    conn: ConnectionId,
    stream: Arc<TcpStream>,
    cancel: Arc<AtomicBool>,
) {
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let req = match read_http_request(&stream, &cancel) {
        Ok(Some(req)) => req,
        Ok(None) => {
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
        Err((code, reason, msg)) => {
            let mut s = stream.as_ref();
            let _ = write_http_json(
                &mut s,
                code,
                reason,
                &serde_json::json!({ "ok": false, "err": msg }),
            );
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
    };

    if req.method == "OPTIONS" {
        let mut s = stream.as_ref();
        let _ = write_http_response(&mut s, 204, "No Content", "text/plain", b"");
        let _ = stream.shutdown(Shutdown::Both);
        return;
    }

    if req.path == "/ws" {
        if req.method != "GET" {
            let mut s = stream.as_ref();
            let _ = write_http_json(
                &mut s,
                405,
                "Method Not Allowed",
                &serde_json::json!({ "ok": false, "err": "仅支持 GET /ws" }),
            );
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
        handle_ws_upgrade(shared, conn, stream, cancel, req);
        return;
    }

    handle_http_api(shared, stream, cancel, req);
}

fn handle_http_api(
    shared: Arc<ServerShared>,
    stream: Arc<TcpStream>,
    cancel: Arc<AtomicBool>,
    req: HttpRequest,
) {
    let mut out = stream.as_ref();
    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/api/v1/health") => {
            let cfg = shared.state.config();
            let eng = shared.state.engine.status();
            let _ = write_http_json(
                &mut out,
                200,
                "OK",
                &serde_json::json!({
                    "ok": true,
                    "server": SERVER_NAME,
                    "version": SERVER_VERSION,
                    "proto": format!("{PROTO_MAJOR}.{PROTO_MINOR}"),
                    "proto_major": PROTO_MAJOR,
                    "proto_minor": PROTO_MINOR,
                    "engine_ready": eng.running,
                    "auth_required": cfg.auth_required(),
                }),
            );
        }
        ("GET", "/api/v1/status") => {
            if !http_authorized(&shared, &req, false) {
                let _ = write_http_json(
                    &mut out,
                    401,
                    "Unauthorized",
                    &serde_json::json!({ "ok": false, "err": "unauthorized" }),
                );
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            let cfg = shared.state.config();
            let snap = shared.state.server_state_snapshot();
            let dev_snap = shared.state.device_snapshot();
            let now = Instant::now();
            let devices: Vec<serde_json::Value> = dev_snap
                .sessions
                .iter()
                .map(|d| {
                    serde_json::json!({
                        "device_id": d.device_id,
                        "device_name": d.device_name,
                        "device_type": d.device_type,
                        "platform": d.platform,
                        "transport": d.transport,
                        "trigger_mode": d.trigger_mode,
                        "capabilities": d.capabilities,
                        "remote": d.remote,
                        "handshaked": d.handshaked,
                        "recording": d.recording,
                        "active": d.is_active(now),
                        "utterances": d.utterances,
                    })
                })
                .collect();
            let lan_ips: Vec<String> = net::lan_candidates()
                .into_iter()
                .map(|c| c.ip)
                .collect();
            let _ = write_http_json(
                &mut out,
                200,
                "OK",
                &serde_json::json!({
                    "ok": true,
                    "server": SERVER_NAME,
                    "version": SERVER_VERSION,
                    "proto": format!("{PROTO_MAJOR}.{PROTO_MINOR}"),
                    "engine_ready": snap.engine_ready,
                    "model": snap.model,
                    "phase": snap.phase,
                    "auto_inject": snap.auto_inject,
                    "auto_enter": snap.auto_enter,
                    "active_devices": snap.active_devices,
                    "devices": devices,
                    "listen_port": cfg.listen_port,
                    "gateway_port": shared.gateway_port(),
                    "auth_required": cfg.auth_required(),
                    "capabilities": SERVER_CAPABILITIES,
                    "lan_ips": lan_ips,
                }),
            );
        }
        ("POST", "/api/v1/text") => {
            if !http_authorized(&shared, &req, false) {
                let _ = write_http_json(
                    &mut out,
                    401,
                    "Unauthorized",
                    &serde_json::json!({ "ok": false, "err": "unauthorized" }),
                );
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            let body = match read_http_body(&stream, &req, MAX_TEXT_ACTION_BYTES, &cancel) {
                Ok(b) => b,
                Err((code, reason, msg)) => {
                    let _ = write_http_json(
                        &mut out,
                        code,
                        reason,
                        &serde_json::json!({ "ok": false, "summary": "", "err": msg }),
                    );
                    let _ = stream.shutdown(Shutdown::Both);
                    return;
                }
            };
            let parsed = match TextActionRequest::from_json(&body) {
                Ok(v) => v,
                Err(msg) => {
                    let _ = write_http_json(
                        &mut out,
                        400,
                        "Bad Request",
                        &serde_json::json!({ "ok": false, "summary": "", "err": msg }),
                    );
                    let _ = stream.shutdown(Shutdown::Both);
                    return;
                }
            };
            let origin = stream
                .peer_addr()
                .map(|a| format!("http-{}", a.ip()))
                .unwrap_or_else(|_| "http".into());
            let (ok, summary, err) =
                execute_text_action(&shared.state, &parsed.text, parsed.enter, "http", &origin);
            let _ = write_http_json(
                &mut out,
                200,
                "OK",
                &serde_json::json!({ "ok": ok, "summary": summary, "err": err }),
            );
        }
        ("POST", "/api/v1/key") => {
            if !http_authorized(&shared, &req, false) {
                let _ = write_http_json(
                    &mut out,
                    401,
                    "Unauthorized",
                    &serde_json::json!({ "ok": false, "err": "unauthorized" }),
                );
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            let body = match read_http_body(&stream, &req, MAX_KEY_ACTION_BYTES, &cancel) {
                Ok(b) => b,
                Err((code, reason, msg)) => {
                    let _ = write_http_json(
                        &mut out,
                        code,
                        reason,
                        &serde_json::json!({ "ok": false, "summary": "", "err": msg }),
                    );
                    let _ = stream.shutdown(Shutdown::Both);
                    return;
                }
            };
            let Some(parsed) = protocol::KeyActionRequest::from_json(&body) else {
                let _ = write_http_json(
                    &mut out,
                    400,
                    "Bad Request",
                    &serde_json::json!({ "ok": false, "summary": "", "err": "非法按键请求或未知 key" }),
                );
                let _ = stream.shutdown(Shutdown::Both);
                return;
            };
            match execute_key_action(&shared.state, parsed.key, parsed.repeat) {
                Ok(summary) => {
                    let _ = write_http_json(
                        &mut out,
                        200,
                        "OK",
                        &serde_json::json!({ "ok": true, "summary": summary, "err": "" }),
                    );
                }
                Err(err) => {
                    let _ = write_http_json(
                        &mut out,
                        200,
                        "OK",
                        &serde_json::json!({ "ok": false, "summary": "", "err": err }),
                    );
                }
            }
        }
        ("POST", "/api/v1/control") => {
            if !http_authorized(&shared, &req, false) {
                let _ = write_http_json(
                    &mut out,
                    401,
                    "Unauthorized",
                    &serde_json::json!({ "ok": false, "err": "unauthorized" }),
                );
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            let body = match read_http_body(&stream, &req, MAX_CONTROL_BYTES, &cancel) {
                Ok(b) => b,
                Err((code, reason, msg)) => {
                    let _ = write_http_json(
                        &mut out,
                        code,
                        reason,
                        &serde_json::json!({ "ok": false, "err": msg }),
                    );
                    let _ = stream.shutdown(Shutdown::Both);
                    return;
                }
            };
            let op = match ControlOp::parse_json(&body) {
                Ok(op) => op,
                Err(msg) => {
                    let _ = write_http_json(
                        &mut out,
                        400,
                        "Bad Request",
                        &serde_json::json!({ "ok": false, "err": msg }),
                    );
                    let _ = stream.shutdown(Shutdown::Both);
                    return;
                }
            };
            match execute_control(&shared.state, op) {
                Ok(state) => {
                    let _ = write_http_json(
                        &mut out,
                        200,
                        "OK",
                        &serde_json::json!({ "ok": true, "state": state, "err": "" }),
                    );
                }
                Err(err) => {
                    let _ = write_http_json(
                        &mut out,
                        500,
                        "Internal Server Error",
                        &serde_json::json!({ "ok": false, "err": err }),
                    );
                }
            }
        }
        ("POST", "/api/v1/audio") => {
            if !http_authorized(&shared, &req, false) {
                let _ = write_http_json(
                    &mut out,
                    401,
                    "Unauthorized",
                    &serde_json::json!({ "ok": false, "err": "unauthorized" }),
                );
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            handle_http_audio(shared, &stream, &cancel, &req);
        }
        ("POST", "/api/v1/image") => {
            if !http_authorized(&shared, &req, false) {
                let _ = write_http_json(
                    &mut out,
                    401,
                    "Unauthorized",
                    &serde_json::json!({ "ok": false, "err": "unauthorized" }),
                );
                let _ = stream.shutdown(Shutdown::Both);
                return;
            }
            handle_http_image(shared, &stream, &cancel, &req);
        }
        (_, path) if path.starts_with("/api/v1/") => {
            let known = matches!(
                path,
                "/api/v1/health"
                    | "/api/v1/status"
                    | "/api/v1/text"
                    | "/api/v1/key"
                    | "/api/v1/control"
                    | "/api/v1/audio"
                    | "/api/v1/image"
            );
            let (code, reason, msg) = if known {
                (405, "Method Not Allowed", "不支持的 HTTP 方法")
            } else {
                (404, "Not Found", "未知接口")
            };
            let _ = write_http_json(
                &mut out,
                code,
                reason,
                &serde_json::json!({ "ok": false, "err": msg }),
            );
        }
        _ => {
            let _ = write_http_json(
                &mut out,
                404,
                "Not Found",
                &serde_json::json!({ "ok": false, "err": "未知接口" }),
            );
        }
    }
    let _ = stream.shutdown(Shutdown::Both);
}

fn handle_http_image(
    shared: Arc<ServerShared>,
    stream: &TcpStream,
    cancel: &AtomicBool,
    req: &HttpRequest,
) {
    let mut out = stream;
    let content_type = req
        .headers
        .get("content-type")
        .map(|s| s.to_string())
        .unwrap_or_default();
    if !content_type.is_empty() && !crate::win::image::is_supported_image_mime(&content_type) {
        let _ = write_http_json(
            &mut out,
            400,
            "Bad Request",
            &serde_json::json!({
                "ok": false,
                "pasted": false,
                "clipboard": false,
                "width": 0,
                "height": 0,
                "target_app": "",
                "summary": "",
                "err": "仅支持 image/jpeg、image/png 或 image/bmp"
            }),
        );
        return;
    }

    let body = match read_http_body(stream, req, crate::win::image::MAX_IMAGE_BYTES, cancel) {
        Ok(b) => b,
        Err((code, reason, msg)) => {
            let _ = write_http_json(
                &mut out,
                code,
                reason,
                &serde_json::json!({
                    "ok": false,
                    "pasted": false,
                    "clipboard": false,
                    "width": 0,
                    "height": 0,
                    "target_app": "",
                    "summary": "",
                    "err": msg
                }),
            );
            return;
        }
    };
    if body.is_empty() {
        let _ = write_http_json(
            &mut out,
            400,
            "Bad Request",
            &serde_json::json!({
                "ok": false,
                "pasted": false,
                "clipboard": false,
                "width": 0,
                "height": 0,
                "target_app": "",
                "summary": "",
                "err": "图片数据为空"
            }),
        );
        return;
    }

    let filename = req
        .query
        .get("filename")
        .map(|s| clip(s, 128))
        .unwrap_or_default();
    let origin = req
        .query
        .get("device_name")
        .or_else(|| req.query.get("origin"))
        .map(|s| clip(s, 64))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            stream
                .peer_addr()
                .map(|a| format!("http-{}", a.ip()))
                .unwrap_or_else(|_| "http".into())
        });
    let meta = ImageMeta {
        mime: content_type,
        filename,
    };
    let (report, _) = execute_image_action(&shared.state, &body, &meta, "http", &origin);
    let status = if report.ok { 200 } else { 400 };
    let reason = if report.ok { "OK" } else { "Bad Request" };
    let _ = write_http_json(
        &mut out,
        status,
        reason,
        &serde_json::json!({
            "ok": report.ok,
            "pasted": report.pasted,
            "clipboard": report.clipboard,
            "width": report.width,
            "height": report.height,
            "target_app": report.target_app,
            "summary": report.summary,
            "err": report.err,
        }),
    );
}

fn handle_http_audio(
    shared: Arc<ServerShared>,
    stream: &TcpStream,
    cancel: &AtomicBool,
    req: &HttpRequest,
) {
    let mut out = stream;
    let body = match read_http_body(stream, req, shared.limits.max_pcm_bytes, cancel) {
        Ok(b) => b,
        Err((code, reason, msg)) => {
            let _ = write_http_json(
                &mut out,
                code,
                reason,
                &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": msg }),
            );
            return;
        }
    };
    if body.is_empty() {
        let _ = write_http_json(
            &mut out,
            400,
            "Bad Request",
            &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": "音频为空" }),
        );
        return;
    }

    let content_type = req
        .headers
        .get("content-type")
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();

    let (pcm, audio_start) = if content_type.contains("audio/wav")
        || content_type.contains("audio/x-wav")
        || content_type.contains("audio/wave")
    {
        let info = match audio::wav_info(&body) {
            Ok(i) => i,
            Err(_) => {
                let _ = write_http_json(
                    &mut out,
                    400,
                    "Bad Request",
                    &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": "无效的 WAV 文件" }),
                );
                return;
            }
        };
        if info.bits != 16 {
            let _ = write_http_json(
                &mut out,
                400,
                "Bad Request",
                &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": "仅支持 16-bit PCM WAV" }),
            );
            return;
        }
        let start = AudioStart {
            rate: if (protocol::MIN_RATE..=protocol::MAX_RATE).contains(&info.rate) {
                info.rate
            } else {
                16_000
            },
            channels: if info.channels == 2 { 2 } else { 1 },
            codec: AudioCodec::PcmS16Le,
            adpcm_frame_header: false,
            inject: None,
        };
        (info.data(&body).to_vec(), start)
    } else {
        let rate = req
            .query
            .get("rate")
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|r| (protocol::MIN_RATE..=protocol::MAX_RATE).contains(r))
            .unwrap_or(16_000);
        let codec = match req.query.get("codec") {
            Some(c) => match AudioCodec::parse_strict(c) {
                Ok(c) => c,
                Err(msg) => {
                    let _ = write_http_json(
                        &mut out,
                        400,
                        "Bad Request",
                        &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": msg }),
                    );
                    return;
                }
            },
            None => AudioCodec::PcmS16Le,
        };
        let adpcm_frame_header = req
            .query
            .get("adpcm_frame_header")
            .is_some_and(|v| v == "true" || v == "1");
        let ch = if codec == AudioCodec::ImaAdpcm {
            1
        } else {
            match req.query.get("ch").and_then(|v| v.parse::<u16>().ok()) {
                Some(2) => 2,
                _ => 1,
            }
        };
        let pcm = if codec == AudioCodec::ImaAdpcm {
            let max_decoded = shared.limits.max_pcm_bytes;
            let estimated = body.len().saturating_mul(4);
            if estimated > max_decoded.saturating_add(4) {
                let _ = write_http_json(
                    &mut out,
                    413,
                    "Payload Too Large",
                    &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": "IMA-ADPCM 解码后超过容量上限" }),
                );
                return;
            }
            let mut dec = audio::ImaAdpcmDecoder::default();
            let mut decoded = Vec::new();
            let result = if adpcm_frame_header {
                dec.decode_framed_packet(&body, &mut decoded)
            } else {
                dec.decode_stream_into(&body, &mut decoded);
                Ok(())
            };
            if let Err(err) = result {
                let _ = write_http_json(
                    &mut out,
                    400,
                    "Bad Request",
                    &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": err }),
                );
                return;
            }
            decoded
        } else {
            body
        };
        (
            pcm,
            AudioStart {
                rate,
                channels: ch,
                codec: AudioCodec::PcmS16Le,
                adpcm_frame_header: false,
                inject: None,
            },
        )
    };

    if let Some(limit) = pcm_limit_violation(pcm.len(), audio_start, &shared.limits) {
        let msg = pcm_limit_message(limit, &shared.limits);
        let _ = write_http_json(
            &mut out,
            413,
            "Payload Too Large",
            &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": msg }),
        );
        return;
    }

    let origin = req
        .query
        .get("device_name")
        .or_else(|| req.query.get("origin"))
        .map(|s| clip(s, 64))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            stream
                .peer_addr()
                .map(|a| format!("http-{}", a.ip()))
                .unwrap_or_else(|_| "http".into())
        });

    let (reply_tx, reply_rx) = mpsc::sync_channel::<AsrResult>(1);
    let in_flight = Arc::new(AtomicBool::new(true));
    let pending_guard = AsrPendingGuard::new(shared.state.clone());
    let job = AsrJob {
        state: shared.state.clone(),
        sink: net::JobSink::Oneshot(reply_tx),
        in_flight,
        pending_guard,
        pcm,
        rate: audio_start.rate,
        channels: audio_start.channels,
        source: "http".into(),
        origin,
        inject: None,
    };

    if shared.jobs.try_push(job).is_err() {
        let _ = write_http_json(
            &mut out,
            503,
            "Service Unavailable",
            &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": "识别队列已满，请稍后重试" }),
        );
        return;
    }

    match reply_rx.recv_timeout(HTTP_ASR_WAIT_TIMEOUT) {
        Ok(res) => {
            let _ = write_http_json(
                &mut out,
                200,
                "OK",
                &serde_json::json!({
                    "ok": res.ok,
                    "text": res.text,
                    "raw": res.raw,
                    "ms": res.ms,
                    "injected": res.injected,
                    "summary": res.summary,
                    "err": res.err,
                }),
            );
        }
        Err(_) => {
            let _ = write_http_json(
                &mut out,
                504,
                "Gateway Timeout",
                &serde_json::json!({ "ok": false, "text": "", "raw": "", "ms": 0, "injected": false, "summary": "", "err": "等待识别结果超时" }),
            );
        }
    }
}

// ------------------------------------------------------------ RFC 6455 WS

const WS_OP_CONT: u8 = 0x0;
const WS_OP_TEXT: u8 = 0x1;
const WS_OP_BINARY: u8 = 0x2;
const WS_OP_CLOSE: u8 = 0x8;
const WS_OP_PING: u8 = 0x9;
const WS_OP_PONG: u8 = 0xA;

pub fn encode_ws_frame(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() + 10);
    out.push(0x80 | (opcode & 0x0F));
    let len = payload.len();
    if len <= 125 {
        out.push(len as u8);
    } else if len <= u16::MAX as usize {
        out.push(126);
        out.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        out.push(127);
        out.extend_from_slice(&(len as u64).to_be_bytes());
    }
    out.extend_from_slice(payload);
    out
}

#[derive(Debug, PartialEq, Eq)]
struct RawWsFrame {
    fin: bool,
    opcode: u8,
    payload: Vec<u8>,
}

fn read_ws_frame(
    stream: &TcpStream,
    idle_timeout: Duration,
    frame_timeout: Duration,
    cancel: &AtomicBool,
) -> Result<Option<RawWsFrame>, &'static str> {
    let first_deadline = Instant::now() + idle_timeout;
    let mut h0 = [0u8; 1];
    match read_some_cancellable(stream, &mut h0, first_deadline, cancel) {
        Ok(0) => return Ok(None),
        Ok(_) => {}
        Err(e) => return Err(e),
    }
    let deadline = Instant::now() + frame_timeout;
    let mut h1 = [0u8; 1];
    read_exact_cancellable(stream, &mut h1, deadline, cancel)?;

    let fin = (h0[0] & 0x80) != 0;
    let opcode = h0[0] & 0x0F;
    let masked = (h1[0] & 0x80) != 0;
    // RFC 6455 §5.1: every frame from a client MUST be masked.
    if !masked {
        return Err("unmasked");
    }

    let len7 = (h1[0] & 0x7F) as u64;
    let len = match len7 {
        0..=125 => len7,
        126 => {
            let mut ext = [0u8; 2];
            read_exact_cancellable(stream, &mut ext, deadline, cancel)?;
            u16::from_be_bytes(ext) as u64
        }
        127 => {
            let mut ext = [0u8; 8];
            read_exact_cancellable(stream, &mut ext, deadline, cancel)?;
            let v = u64::from_be_bytes(ext);
            if v & (1u64 << 63) != 0 {
                return Err("bad_len");
            }
            v
        }
        _ => return Err("bad_len"),
    };

    let max_len = if opcode == WS_OP_BINARY || opcode == WS_OP_CONT {
        MAX_WS_BINARY_BYTES as u64
    } else if opcode == WS_OP_TEXT {
        MAX_WS_TEXT_BYTES as u64
    } else {
        125
    };
    if len > max_len {
        return Err("too_large");
    }

    let mut mask = [0u8; 4];
    read_exact_cancellable(stream, &mut mask, deadline, cancel)?;

    let total = len as usize;
    let mut payload = Vec::with_capacity(total.min(64 * 1024));
    let mut chunk = [0u8; 16 * 1024];
    let mut read_so_far = 0usize;
    while read_so_far < total {
        let n = (total - read_so_far).min(chunk.len());
        read_exact_cancellable(stream, &mut chunk[..n], deadline, cancel)?;
        for (i, b) in chunk[..n].iter_mut().enumerate() {
            *b ^= mask[(read_so_far + i) & 3];
        }
        payload.extend_from_slice(&chunk[..n]);
        read_so_far += n;
    }

    Ok(Some(RawWsFrame {
        fin,
        opcode,
        payload,
    }))
}

#[derive(Clone)]
pub(crate) struct WsOutbound {
    tx: SyncSender<Vec<u8>>,
    closed: Arc<AtomicBool>,
    queued_bytes: Arc<AtomicUsize>,
    max_queued_bytes: usize,
    cancel: Arc<AtomicBool>,
    stream: Arc<TcpStream>,
}

impl WsOutbound {
    fn fail(&self) {
        self.closed.store(true, Ordering::Release);
        self.cancel.store(true, Ordering::Release);
        let _ = self.stream.shutdown(Shutdown::Both);
    }

    pub(crate) fn send_frame(&self, opcode: u8, payload: &[u8]) -> bool {
        if self.closed.load(Ordering::Acquire) {
            return false;
        }
        let frame = encode_ws_frame(opcode, payload);
        let len = frame.len();
        let mut current = self.queued_bytes.load(Ordering::Acquire);
        loop {
            let next = current.saturating_add(len);
            if next > self.max_queued_bytes {
                self.fail();
                return false;
            }
            match self.queued_bytes.compare_exchange_weak(
                current,
                next,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(actual) => current = actual,
            }
        }
        match self.tx.try_send(frame) {
            Ok(()) => true,
            Err(TrySendError::Full(_)) | Err(TrySendError::Disconnected(_)) => {
                self.queued_bytes.fetch_sub(len, Ordering::AcqRel);
                self.fail();
                false
            }
        }
    }

    pub(crate) fn send_json(&self, value: &serde_json::Value) -> bool {
        self.send_frame(WS_OP_TEXT, value.to_string().as_bytes())
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
    }
}

fn ws_writer_loop(
    stream: Arc<TcpStream>,
    rx: Receiver<Vec<u8>>,
    closed: Arc<AtomicBool>,
    queued_bytes: Arc<AtomicUsize>,
    cancel: Arc<AtomicBool>,
) {
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let mut out = stream.as_ref();
    loop {
        match rx.recv_timeout(Duration::from_millis(25)) {
            Ok(frame) => {
                let len = frame.len();
                let res = out.write_all(&frame);
                queued_bytes.fetch_sub(len, Ordering::AcqRel);
                if res.is_err() {
                    break;
                }
            }
            Err(RecvTimeoutError::Timeout) => {
                if closed.load(Ordering::Acquire) {
                    break;
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }
    cancel.store(true, Ordering::Release);
    let _ = stream.shutdown(Shutdown::Both);
}

fn handle_ws_upgrade(
    shared: Arc<ServerShared>,
    conn: ConnectionId,
    stream: Arc<TcpStream>,
    cancel: Arc<AtomicBool>,
    req: HttpRequest,
) {
    let upgrade_ok = req
        .headers
        .get("upgrade")
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"));
    let Some(ws_key) = req.headers.get("sec-websocket-key").filter(|k| !k.is_empty()) else {
        let mut s = stream.as_ref();
        let _ = write_http_json(
            &mut s,
            400,
            "Bad Request",
            &serde_json::json!({ "ok": false, "err": "缺少 Sec-WebSocket-Key" }),
        );
        let _ = stream.shutdown(Shutdown::Both);
        return;
    };
    if !upgrade_ok {
        let mut s = stream.as_ref();
        let _ = write_http_json(
            &mut s,
            400,
            "Bad Request",
            &serde_json::json!({ "ok": false, "err": "缺少 Upgrade: websocket" }),
        );
        let _ = stream.shutdown(Shutdown::Both);
        return;
    }

    if !http_authorized(&shared, &req, true) {
        let mut s = stream.as_ref();
        let _ = write_http_json(
            &mut s,
            401,
            "Unauthorized",
            &serde_json::json!({ "ok": false, "err": "unauthorized" }),
        );
        let _ = stream.shutdown(Shutdown::Both);
        return;
    }

    let accept = ws_accept_key(ws_key);
    let response = format!(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n{CORS_HEADERS}\r\n"
    );
    {
        let mut s = stream.as_ref();
        if s.write_all(response.as_bytes()).is_err() || s.flush().is_err() {
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
    }

    let limits = &shared.limits;
    let (tx, rx) = mpsc::sync_channel::<Vec<u8>>(limits.write_queue_frames);
    let closed = Arc::new(AtomicBool::new(false));
    let queued_bytes = Arc::new(AtomicUsize::new(0));
    let w_stream = stream.clone();
    let w_closed = closed.clone();
    let w_queued = queued_bytes.clone();
    let w_cancel = cancel.clone();
    let writer = match thread::Builder::new()
        .name(format!("agentdeck-ws-tx-{}", conn.0))
        .spawn(move || ws_writer_loop(w_stream, rx, w_closed, w_queued, w_cancel))
    {
        Ok(h) => h,
        Err(_) => {
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
    };
    let outbound = WsOutbound {
        tx,
        closed: closed.clone(),
        queued_bytes,
        max_queued_bytes: limits.write_queue_bytes,
        cancel: cancel.clone(),
        stream: stream.clone(),
    };

    let ip = stream
        .peer_addr()
        .map(|a| a.ip().to_string())
        .unwrap_or_else(|_| "unknown".into());
    let mut hello = Hello::default();
    let mut session_id = anon_id(&ip, conn);
    register_session(
        &shared.state,
        conn,
        &session_id,
        &hello,
        &ip,
        "ws",
        false,
        false,
    );

    let in_flight = Arc::new(AtomicBool::new(false));
    let mut pcm: Vec<u8> = Vec::new();
    let mut audio = AudioStart::default();
    let mut adpcm = audio::ImaAdpcmDecoder::default();
    let mut recording = false;
    let mut pcm_overflow: Option<String> = None;
    let mut last_level_update: Option<Instant> = None;

    // Fragmentation reassembly state.
    let mut frag_opcode: Option<u8> = None;
    let mut frag_buf: Vec<u8> = Vec::new();

    // If the client sent a leftover partial frame right after Upgrade headers,
    // ignore (standard clients wait for 101 first).
    drop(req.leftover);

    loop {
        let frame = match read_ws_frame(&stream, limits.idle_timeout, limits.frame_timeout, &cancel)
        {
            Ok(Some(f)) => f,
            Ok(None) => break,
            Err("unmasked") | Err("too_large") | Err("bad_len") => {
                let _ = outbound.send_frame(WS_OP_CLOSE, &1002u16.to_be_bytes());
                break;
            }
            Err(_) => break,
        };

        // Handle control frames immediately (they may interleave fragments).
        match frame.opcode {
            WS_OP_CLOSE => {
                let _ = outbound.send_frame(WS_OP_CLOSE, &[]);
                break;
            }
            WS_OP_PING => {
                if !outbound.send_frame(WS_OP_PONG, &frame.payload) {
                    break;
                }
                continue;
            }
            WS_OP_PONG => continue,
            WS_OP_CONT => {
                let Some(op) = frag_opcode else {
                    let _ = outbound.send_frame(WS_OP_CLOSE, &1002u16.to_be_bytes());
                    break;
                };
                let cap = if op == WS_OP_BINARY {
                    MAX_WS_BINARY_BYTES
                } else {
                    MAX_WS_TEXT_BYTES
                };
                if frag_buf.len().saturating_add(frame.payload.len()) > cap {
                    let _ = outbound.send_frame(WS_OP_CLOSE, &1009u16.to_be_bytes());
                    break;
                }
                frag_buf.extend_from_slice(&frame.payload);
                if !frame.fin {
                    continue;
                }
                let payload = std::mem::take(&mut frag_buf);
                frag_opcode = None;
                if !handle_ws_message(
                    &shared,
                    conn,
                    &ip,
                    &outbound,
                    op,
                    &payload,
                    &mut hello,
                    &mut session_id,
                    &mut pcm,
                    &mut audio,
                    &mut adpcm,
                    &mut recording,
                    &mut pcm_overflow,
                    &mut last_level_update,
                    &in_flight,
                ) {
                    break;
                }
            }
            WS_OP_TEXT | WS_OP_BINARY => {
                if !frame.fin {
                    frag_opcode = Some(frame.opcode);
                    frag_buf.clear();
                    frag_buf.extend_from_slice(&frame.payload);
                    continue;
                }
                if !handle_ws_message(
                    &shared,
                    conn,
                    &ip,
                    &outbound,
                    frame.opcode,
                    &frame.payload,
                    &mut hello,
                    &mut session_id,
                    &mut pcm,
                    &mut audio,
                    &mut adpcm,
                    &mut recording,
                    &mut pcm_overflow,
                    &mut last_level_update,
                    &in_flight,
                ) {
                    break;
                }
            }
            _ => {
                let _ = outbound.send_frame(WS_OP_CLOSE, &1002u16.to_be_bytes());
                break;
            }
        }
    }

    shared
        .subscribers
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&conn);
    shared.state.remove_device_if_owned(conn, &session_id);
    shared.state.reconcile_phase();
    shared.state.notify(Notify::Devices);
    outbound.close();
    let _ = stream.shutdown(Shutdown::Both);
    let _ = writer.join();
}

#[allow(clippy::too_many_arguments)]
fn handle_ws_message(
    shared: &Arc<ServerShared>,
    conn: ConnectionId,
    ip: &str,
    outbound: &WsOutbound,
    opcode: u8,
    payload: &[u8],
    hello: &mut Hello,
    session_id: &mut String,
    pcm: &mut Vec<u8>,
    audio: &mut AudioStart,
    adpcm: &mut audio::ImaAdpcmDecoder,
    recording: &mut bool,
    pcm_overflow: &mut Option<String>,
    last_level_update: &mut Option<Instant>,
    in_flight: &Arc<AtomicBool>,
) -> bool {
    if !shared.state.touch_connection(conn, session_id, None) {
        return false;
    }

    if opcode == WS_OP_BINARY {
        if !*recording || pcm_overflow.is_some() || payload.is_empty() {
            return true;
        }
        let decoded_chunk;
        let to_append: &[u8] = if audio.codec == AudioCodec::ImaAdpcm {
            let mut tmp = Vec::new();
            let res = if audio.adpcm_frame_header {
                adpcm.decode_framed_packet(payload, &mut tmp)
            } else {
                adpcm.decode_stream_into(payload, &mut tmp);
                Ok(())
            };
            if let Err(err) = res {
                pcm.clear();
                *pcm_overflow = Some(err.to_string());
                return true;
            }
            decoded_chunk = tmp;
            &decoded_chunk
        } else {
            payload
        };

        let decoded_audio = AudioStart {
            rate: audio.rate,
            channels: audio.channels,
            codec: AudioCodec::PcmS16Le,
            adpcm_frame_header: false,
            inject: audio.inject,
        };
        let total = pcm.len().saturating_add(to_append.len());
        if let Some(limit) = pcm_limit_violation(total, decoded_audio, &shared.limits) {
            pcm.clear();
            *pcm_overflow = Some(pcm_limit_message(limit, &shared.limits));
        } else {
            pcm.extend_from_slice(to_append);
            let now = Instant::now();
            if last_level_update
                .map_or(true, |t| now.duration_since(t) >= LEVEL_NOTIFY_INTERVAL)
            {
                *last_level_update = Some(now);
                shared
                    .state
                    .set_level(level_of(pcm, decoded_audio), "录音中");
                shared.state.notify(Notify::Level);
            }
        }
        return true;
    }

    // Text frame: JSON envelope with `type`.
    let msg: serde_json::Value = match serde_json::from_slice(payload) {
        Ok(v) => v,
        Err(_) => {
            return outbound.send_json(&serde_json::json!({
                "type": "error",
                "err": "JSON 格式错误",
            }));
        }
    };
    let kind = msg
        .get("type")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_ascii_lowercase();

    match kind.as_str() {
        "ping" => {
            let mut reply = serde_json::json!({ "type": "pong" });
            if let Some(p) = msg.get("payload") {
                reply["payload"] = p.clone();
            }
            outbound.send_json(&reply)
        }
        "hello" => {
            let parsed = net::parse_hello(payload);
            let cfg = shared.state.config();
            if cfg.auth_required() && !check_auth_token(&cfg.auth_token, &parsed.token) {
                let mut err = hello_ack_error("unauthorized", true);
                err["type"] = serde_json::json!("hello_ack");
                let _ = outbound.send_json(&err);
                return false;
            }
            let new_id = if parsed.device_id.is_empty() {
                session_id.clone()
            } else {
                parsed.device_id.clone()
            };
            if new_id != *session_id {
                shared.state.remove_device_if_owned(conn, session_id);
                *session_id = new_id;
            }
            *hello = parsed;
            let wants_sync = hello.has_capability("state_sync");
            if let Some(old) = register_session(
                &shared.state,
                conn,
                session_id,
                hello,
                ip,
                "ws",
                true,
                *recording,
            ) {
                net::kick_connection(shared, old);
            }
            if wants_sync {
                shared
                    .subscribers
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(conn, Subscriber::Ws(outbound.clone()));
            } else {
                shared
                    .subscribers
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&conn);
            }
            let mut ack = hello_ack_value(shared, session_id);
            ack["type"] = serde_json::json!("hello_ack");
            if !outbound.send_json(&ack) {
                return false;
            }
            if wants_sync {
                let mut st_msg = net::server_state_value(&shared.state);
                st_msg["type"] = serde_json::json!("server_state");
                return outbound.send_json(&st_msg);
            }
            true
        }
        "audio_start" => {
            *audio = AudioStart::from_json(payload);
            *adpcm = audio::ImaAdpcmDecoder::default();
            pcm.clear();
            *recording = true;
            *pcm_overflow = None;
            *last_level_update = None;
            if !shared.state.touch_connection(conn, session_id, Some(true)) {
                return false;
            }
            shared.state.set_level(0.0, "录音中");
            shared.state.notify(Notify::Devices);
            true
        }
        "audio_cancel" => {
            if payload.len() > MAX_AUDIO_CANCEL_BYTES {
                return outbound.send_json(&serde_json::json!({
                    "type": "error",
                    "err": "audio_cancel payload 超过上限",
                }));
            }
            pcm.clear();
            *recording = false;
            *pcm_overflow = None;
            *last_level_update = None;
            *audio = AudioStart::default();
            *adpcm = audio::ImaAdpcmDecoder::default();
            shared.state.clear_recording(conn, session_id);
            shared.state.reconcile_phase();
            shared.state.notify(Notify::Devices);
            true
        }
        "audio_stop" => {
            if !*recording {
                shared.state.reconcile_phase();
                shared.state.notify(Notify::Devices);
                return outbound.send_json(&serde_json::json!({
                    "type": "result",
                    "ok": false,
                    "text": "",
                    "raw": "",
                    "ms": 0,
                    "injected": false,
                    "summary": "",
                    "err": "收到 audio_stop，但当前没有进行中的录音",
                }));
            }
            *recording = false;
            *last_level_update = None;
            let overflow = pcm_overflow.take();
            let data = std::mem::take(pcm);
            let utt_audio = *audio;
            *audio = AudioStart::default();
            *adpcm = audio::ImaAdpcmDecoder::default();

            if let Some(err) = overflow {
                shared.state.clear_recording(conn, session_id);
                shared.state.reconcile_phase();
                shared.state.notify(Notify::Devices);
                return outbound.send_json(&serde_json::json!({
                    "type": "result",
                    "ok": false,
                    "text": "",
                    "raw": "",
                    "ms": 0,
                    "injected": false,
                    "summary": "",
                    "err": err,
                }));
            }
            if data.is_empty() {
                shared.state.clear_recording(conn, session_id);
                shared.state.reconcile_phase();
                shared.state.notify(Notify::Devices);
                return outbound.send_json(&serde_json::json!({
                    "type": "result",
                    "ok": false,
                    "text": "",
                    "raw": "",
                    "ms": 0,
                    "injected": false,
                    "summary": "",
                    "err": "音频为空，未提交识别",
                }));
            }
            if in_flight
                .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                .is_err()
            {
                shared.state.clear_recording(conn, session_id);
                shared.state.reconcile_phase();
                shared.state.notify(Notify::Devices);
                return outbound.send_json(&serde_json::json!({
                    "type": "result",
                    "ok": false,
                    "text": "",
                    "raw": "",
                    "ms": 0,
                    "injected": false,
                    "summary": "",
                    "err": "上一段音频仍在识别中，请稍后重试",
                }));
            }

            let origin = if hello.device_name.is_empty() {
                ip.to_string()
            } else {
                hello.device_name.clone()
            };
            let pending_guard = AsrPendingGuard::new(shared.state.clone());
            let job = AsrJob {
                state: shared.state.clone(),
                sink: net::JobSink::Ws(outbound.clone()),
                in_flight: in_flight.clone(),
                pending_guard,
                pcm: data,
                rate: utt_audio.rate,
                channels: utt_audio.channels,
                source: "ws".into(),
                origin,
                inject: utt_audio.inject,
            };
            match shared.jobs.try_push(job) {
                Ok(()) => {
                    shared.state.touch_connection(conn, session_id, Some(false));
                    shared.state.reconcile_phase();
                    shared.state.notify(Notify::Devices);
                    true
                }
                Err(_) => {
                    in_flight.store(false, Ordering::Release);
                    shared.state.clear_recording(conn, session_id);
                    shared.state.reconcile_phase();
                    shared.state.notify(Notify::Devices);
                    outbound.send_json(&serde_json::json!({
                        "type": "result",
                        "ok": false,
                        "text": "",
                        "raw": "",
                        "ms": 0,
                        "injected": false,
                        "summary": "",
                        "err": "识别队列已满，请稍后重试",
                    }))
                }
            }
        }
        "key_action" => {
            if payload.len() > MAX_KEY_ACTION_BYTES {
                return outbound.send_json(&serde_json::json!({
                    "type": "error",
                    "op": "key_action",
                    "err": "key_action payload 超过上限",
                }));
            }
            let key_name = msg.get("key").and_then(|v| v.as_str()).unwrap_or("");
            let Some(key) = KeyAction::parse_name(key_name) else {
                return outbound.send_json(&serde_json::json!({
                    "type": "error",
                    "op": "key_action",
                    "err": "未知按键",
                }));
            };
            let repeat = msg
                .get("repeat")
                .and_then(|v| v.as_u64())
                .unwrap_or(1)
                .clamp(1, protocol::MAX_KEY_ACTION_REPEAT as u64) as u32;
            match execute_key_action(&shared.state, key, repeat) {
                Ok(_) => true,
                Err(err) => outbound.send_json(&serde_json::json!({
                    "type": "error",
                    "op": "key_action",
                    "err": err,
                })),
            }
        }
        "text_action" => {
            let parsed = match TextActionRequest::from_json(payload) {
                Ok(v) => v,
                Err(err) => {
                    return outbound.send_json(&serde_json::json!({
                        "type": "error",
                        "op": "text_action",
                        "err": err,
                    }));
                }
            };
            let origin = if hello.device_name.is_empty() {
                ip.to_string()
            } else {
                hello.device_name.clone()
            };
            let (ok, summary, err) =
                execute_text_action(&shared.state, &parsed.text, parsed.enter, "ws", &origin);
            if ok {
                outbound.send_json(&serde_json::json!({
                    "type": "result",
                    "ok": true,
                    "text": parsed.text,
                    "raw": parsed.text,
                    "ms": 0,
                    "injected": true,
                    "summary": summary,
                    "err": "",
                }))
            } else {
                outbound.send_json(&serde_json::json!({
                    "type": "result",
                    "ok": false,
                    "text": parsed.text,
                    "raw": parsed.text,
                    "ms": 0,
                    "injected": false,
                    "summary": summary,
                    "err": err,
                }))
            }
        }
        "control" => {
            let op = match ControlOp::parse_json(payload) {
                Ok(op) => op,
                Err(err) => {
                    return outbound.send_json(&serde_json::json!({
                        "type": "error",
                        "op": "control",
                        "err": err,
                    }));
                }
            };
            match execute_control(&shared.state, op) {
                Ok(mut state) => {
                    state["type"] = serde_json::json!("server_state");
                    outbound.send_json(&state)
                }
                Err(err) => outbound.send_json(&serde_json::json!({
                    "type": "error",
                    "op": "control",
                    "err": err,
                })),
            }
        }
        _ => outbound.send_json(&serde_json::json!({
            "type": "error",
            "err": format!("未知消息类型: {kind}"),
        })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha1_matches_rfc_vectors() {
        let digest = sha1(b"abc");
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex, "a9993e364706816aba3e25717850c26c9cd0d89d");
    }

    #[test]
    fn ws_accept_key_matches_rfc6455_example() {
        assert_eq!(
            ws_accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[test]
    fn base64_encode_handles_padding() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
    }

    #[test]
    fn percent_decode_handles_query_values() {
        assert_eq!(percent_decode("hello+world%21"), "hello world!");
        assert_eq!(percent_decode("tok%3D123"), "tok=123");
    }

    #[test]
    fn encode_ws_frame_uses_rfc6455_lengths() {
        let small = encode_ws_frame(WS_OP_TEXT, b"hi");
        assert_eq!(small, vec![0x81, 2, b'h', b'i']);

        let med = encode_ws_frame(WS_OP_BINARY, &[0xAA; 200]);
        assert_eq!(med[0], 0x82);
        assert_eq!(med[1], 126);
        assert_eq!(u16::from_be_bytes([med[2], med[3]]), 200);
        assert_eq!(med.len(), 4 + 200);
    }
}
