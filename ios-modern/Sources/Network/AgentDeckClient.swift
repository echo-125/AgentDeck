import Foundation
import UIKit

struct WSResultEvent {
    let ok: Bool
    let text: String
    let raw: String
    let ms: Int
    let injected: Bool
    let summary: String
    let err: String
    let isImage: Bool
}

struct HTTPProbeResult {
    let statusCode: Int
    let body: String
    let elapsedMs: Int
}

private final class WebSocketDelegateProxy: NSObject, URLSessionWebSocketDelegate {
    weak var owner: AgentDeckClient?

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        owner?.handleWebSocketOpened(task: webSocketTask)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        owner?.handleWebSocketClosed(task: webSocketTask, code: closeCode.rawValue, reason: reasonText)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let wsTask = task as? URLSessionWebSocketTask, let error = error else { return }
        owner?.handleWebSocketError(task: wsTask, error: error)
    }
}

final class AgentDeckClient {
    private static let deviceIdDefaultsKey = "agentdeck.modern.device_id"

    let deviceId: String
    let deviceName: String

    var onStatusChange: ((ConnectionStatus) -> Void)?
    var onServerState: ((ServerState) -> Void)?
    var onResult: ((WSResultEvent) -> Void)?
    var onProtocolError: ((String, String?) -> Void)?
    var onRTTUpdate: ((Int?) -> Void)?

    private(set) var status: ConnectionStatus = .disconnected
    private(set) var currentHost: HostProfile?
    private(set) var lastRTTMs: Int?
    private var sentAudioChunksValue: Int = 0
    var sentAudioChunks: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sentAudioChunksValue
    }
    private(set) var inFlightASR: Bool = false

    private let stateLock = NSLock()
    private let sendQueue = DispatchQueue(label: "com.agentdeck.modern.ws.send", qos: .userInitiated)
    private let delegateProxy = WebSocketDelegateProxy()
    private lazy var wsSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 300
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: delegateProxy, delegateQueue: nil)
    }()
    private lazy var httpSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private var activeTask: URLSessionWebSocketTask?
    private var generation: UInt64 = 0
    private var shouldStayConnected = false
    private var isInBackground = false
    private var reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var pingTimer: DispatchSourceTimer?
    private var pendingPingSentAt: [String: CFAbsoluteTime] = [:]

    init() {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: Self.deviceIdDefaultsKey), !existing.isEmpty {
            self.deviceId = existing
        } else {
            let short = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)
            let newId = "ios-\(short.lowercased())"
            defaults.set(newId, forKey: Self.deviceIdDefaultsKey)
            self.deviceId = newId
        }
        self.deviceName = UIDevice.current.name
        self.delegateProxy.owner = self
    }

    deinit {
        stopPingTimer()
        reconnectWorkItem?.cancel()
        activeTask?.cancel(with: .normalClosure, reason: nil)
        wsSession.invalidateAndCancel()
        httpSession.invalidateAndCancel()
    }

    // MARK: - Connection lifecycle

    func connect(to host: HostProfile) {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.currentHost = host
            self.shouldStayConnected = true
            self.isInBackground = false
            self.reconnectAttempt = 0
            self.openSocket(host: host, isReconnect: false)
        }
    }

    func manualReconnect() {
        sendQueue.async { [weak self] in
            guard let self = self, let host = self.currentHost else { return }
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.shouldStayConnected = true
            self.isInBackground = false
            self.reconnectAttempt = 0
            self.openSocket(host: host, isReconnect: false)
        }
    }

    func disconnect() {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.shouldStayConnected = false
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.reconnectAttempt = 0
            self.tearDownCurrentTask()
            self.setStatus(.disconnected)
        }
    }

    func disconnectForBackground() {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.isInBackground = true
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.tearDownCurrentTask()
            if self.shouldStayConnected {
                self.setStatus(.disconnected)
                DebugLogger.shared.log("App 进入后台，已暂停 WebSocket 连接", category: .net)
            }
        }
    }

    func resumeFromBackground() {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.isInBackground = false
            guard self.shouldStayConnected, let host = self.currentHost else { return }
            if self.activeTask != nil && self.status.isConnected { return }
            self.reconnectAttempt = 0
            DebugLogger.shared.log("App 回到前台，自动恢复 WebSocket 连接", category: .net)
            self.openSocket(host: host, isReconnect: false)
        }
    }

    private func openSocket(host: HostProfile, isReconnect: Bool) {
        tearDownCurrentTask()

        let trimmedHost = host.trimmedHost
        guard !trimmedHost.isEmpty else {
            setStatus(.disconnected)
            DebugLogger.shared.log("主机地址为空，无法连接", category: .err)
            return
        }

        var components = URLComponents()
        components.scheme = "ws"
        components.host = trimmedHost
        components.port = host.gatewayPort
        components.path = "/ws"
        let token = host.trimmedToken
        if !token.isEmpty {
            components.queryItems = [URLQueryItem(name: "token", value: token)]
        }

        guard let url = components.url else {
            setStatus(.disconnected)
            DebugLogger.shared.log("无法构造 WebSocket URL: \(trimmedHost):\(host.gatewayPort)", category: .err)
            return
        }

        generation += 1
        let myGen = generation
        setStatus(isReconnect ? .reconnecting(attempt: reconnectAttempt) : .connecting)
        DebugLogger.shared.log("WS 连接中 -> ws://\(trimmedHost):\(host.gatewayPort)/ws", category: .net)

        let task = wsSession.webSocketTask(with: url)
        task.maximumMessageSize = 4 * 1024 * 1024
        activeTask = task
        task.resume()
        receiveNext(task: task, gen: myGen)
    }

    private func tearDownCurrentTask() {
        stopPingTimer()
        generation += 1
        pendingPingSentAt.removeAll()
        inFlightASR = false
        updateRTT(nil)
        if let task = activeTask {
            activeTask = nil
            task.cancel(with: .normalClosure, reason: nil)
        }
    }

    fileprivate func handleWebSocketOpened(task: URLSessionWebSocketTask) {
        sendQueue.async { [weak self] in
            guard let self = self, task === self.activeTask else { return }
            DebugLogger.shared.log("WS TCP 握手成功，发送 hello...", category: .proto)
            self.sendHello(task: task)
        }
    }

    fileprivate func handleWebSocketClosed(
        task: URLSessionWebSocketTask,
        code: Int,
        reason: String
    ) {
        sendQueue.async { [weak self] in
            guard let self = self, task === self.activeTask else { return }
            DebugLogger.shared.log("WS 已关闭 code=\(code) reason=\(reason)", category: .net)
            self.handleDisconnectAndMaybeReconnect()
        }
    }

    fileprivate func handleWebSocketError(task: URLSessionWebSocketTask, error: Error) {
        sendQueue.async { [weak self] in
            guard let self = self, task === self.activeTask else { return }
            DebugLogger.shared.log("WS 连接错误: \(error.localizedDescription)", category: .err)
            self.handleDisconnectAndMaybeReconnect()
        }
    }

    private func handleDisconnectAndMaybeReconnect() {
        stopPingTimer()
        activeTask = nil
        pendingPingSentAt.removeAll()
        inFlightASR = false
        updateRTT(nil)

        if case .authFailed = status {
            return
        }
        guard shouldStayConnected, !isInBackground, let host = currentHost else {
            setStatus(.disconnected)
            return
        }

        reconnectAttempt += 1
        let delay = min(15.0, pow(2.0, Double(min(reconnectAttempt - 1, 4))))
        setStatus(.reconnecting(attempt: reconnectAttempt))
        DebugLogger.shared.log(String(format: "WS 将在 %.0fs 后重连 (第 %d 次)", delay, reconnectAttempt), category: .net)

        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.shouldStayConnected, !self.isInBackground else { return }
            self.openSocket(host: host, isReconnect: true)
        }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = item
        sendQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func receiveNext(task: URLSessionWebSocketTask, gen: UInt64) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.sendQueue.async {
                guard gen == self.generation, task === self.activeTask else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.handleIncomingText(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.handleIncomingText(text)
                        }
                    @unknown default:
                        break
                    }
                    self.receiveNext(task: task, gen: gen)
                case .failure(let error):
                    DebugLogger.shared.log("WS 接收失败: \(error.localizedDescription)", category: .err)
                    self.handleDisconnectAndMaybeReconnect()
                }
            }
        }
    }

    // MARK: - Protocol send helpers

    private func sendHello(task: URLSessionWebSocketTask) {
        var payload: [String: Any] = [
            "type": "hello",
            "device_id": deviceId,
            "device_name": deviceName,
            "device_type": "ios",
            "platform": "ios",
            "trigger_mode": "hold",
            "sample_rate": 16000,
            "channels": 1,
            "proto": 2,
            "client_version": AgentDeckConstants.clientVersion,
            "capabilities": AgentDeckConstants.capabilities,
        ]
        if let token = currentHost?.trimmedToken, !token.isEmpty {
            payload["token"] = token
        }
        sendJSONDict(payload, on: task, logTag: "hello")
    }

    func sendAudioStart(rate: Int = 16000, channels: Int = 1, inject: Bool? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self, let task = self.activeTask, self.status.isConnected else { return }
            var payload: [String: Any] = [
                "type": "audio_start",
                "rate": rate,
                "ch": channels,
                "codec": "pcm_s16le",
                "adpcm_frame_header": false,
            ]
            if let inject = inject {
                payload["inject"] = inject
            }
            let tag = inject.map { "audio_start(inject=\($0))" } ?? "audio_start"
            self.sendJSONDict(payload, on: task, logTag: tag)
        }
    }

    func sendAudioChunk(_ data: Data) {
        guard !data.isEmpty else { return }
        sendQueue.async { [weak self] in
            guard let self = self, let task = self.activeTask, self.status.isConnected else { return }
            task.send(.data(data)) { error in
                if let error = error {
                    DebugLogger.shared.log("WS 音频分片发送失败: \(error.localizedDescription)", category: .err)
                }
            }
            self.stateLock.lock()
            self.sentAudioChunksValue += 1
            self.stateLock.unlock()
        }
    }

    func sendAudioStop() {
        sendQueue.async { [weak self] in
            guard let self = self, let task = self.activeTask, self.status.isConnected else { return }
            if self.inFlightASR {
                DebugLogger.shared.log("提示：上一段音频仍在识别中", category: .proto)
            }
            self.inFlightASR = true
            self.sendJSONDict(["type": "audio_stop"], on: task, logTag: "audio_stop")
        }
    }

    func sendAudioCancel() {
        sendQueue.async { [weak self] in
            guard let self = self, let task = self.activeTask, self.status.isConnected else { return }
            self.sendJSONDict(["type": "audio_cancel"], on: task, logTag: "audio_cancel")
        }
    }

    func sendKeyAction(key: String, repeatCount: Int = 1) {
        let clamped = max(1, min(10, repeatCount))
        sendQueue.async { [weak self] in
            guard let self = self, let task = self.activeTask, self.status.isConnected else { return }
            let payload: [String: Any] = [
                "type": "key_action",
                "key": key,
                "repeat": clamped,
            ]
            self.sendJSONDict(payload, on: task, logTag: "key_action(\(key)x\(clamped))")
        }
    }

    func sendTextAction(text: String, enter: Bool = false) {
        sendQueue.async { [weak self] in
            guard let self = self, let task = self.activeTask, self.status.isConnected else { return }
            let payload: [String: Any] = [
                "type": "text_action",
                "text": text,
                "enter": enter,
            ]
            self.sendJSONDict(payload, on: task, logTag: "text_action(\(text.count)chars,enter=\(enter))")
        }
    }

    func sendControl(op: String, value: Bool? = nil) {
        sendQueue.async { [weak self] in
            guard let self = self, let task = self.activeTask, self.status.isConnected else { return }
            var payload: [String: Any] = [
                "type": "control",
                "op": op,
            ]
            if let value = value {
                payload["value"] = value
            }
            self.sendJSONDict(payload, on: task, logTag: "control(\(op))")
        }
    }

    func resetSentChunkCounter() {
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            self.sentAudioChunksValue = 0
            self.stateLock.unlock()
        }
    }

    private func sendPing() {
        guard let task = activeTask, status.isConnected else { return }
        let token = String(Int64(Date().timeIntervalSince1970 * 1000))
        pendingPingSentAt[token] = CFAbsoluteTimeGetCurrent()
        if pendingPingSentAt.count > 8 {
            pendingPingSentAt.removeAll()
            pendingPingSentAt[token] = CFAbsoluteTimeGetCurrent()
        }
        sendJSONDict(["type": "ping", "payload": token], on: task, logTag: nil)
    }

    private func sendJSONDict(
        _ dict: [String: Any],
        on task: URLSessionWebSocketTask,
        logTag: String?
    ) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            DebugLogger.shared.log("JSON 序列化失败", category: .err)
            return
        }
        if let tag = logTag {
            DebugLogger.shared.log("TX \(tag): \(text.prefix(160))", category: .proto)
        }
        task.send(.string(text)) { error in
            if let error = error {
                DebugLogger.shared.log("WS 发送失败: \(error.localizedDescription)", category: .err)
            }
        }
    }

    // MARK: - Incoming WS message router

    private func handleIncomingText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            DebugLogger.shared.log("RX 非 JSON 文本: \(text.prefix(120))", category: .err)
            return
        }
        let type = (dict["type"] as? String ?? "").lowercased()

        switch type {
        case "hello_ack":
            let ok = dict["ok"] as? Bool ?? false
            if ok {
                reconnectAttempt = 0
                setStatus(.connected)
                startPingTimer()
                if let stateDict = dict["state"] as? [String: Any] {
                    let st = ServerState.fromJSON(stateDict)
                    DispatchQueue.main.async { [weak self] in
                        self?.onServerState?(st)
                    }
                }
                let ver = dict["server_version"] as? String ?? ""
                DebugLogger.shared.log("RX hello_ack ok=true server_version=\(ver)", category: .proto)
            } else {
                let err = dict["err"] as? String ?? "unauthorized"
                setStatus(.authFailed(err))
                shouldStayConnected = false
                DebugLogger.shared.log("RX hello_ack 拒绝: \(err)", category: .err)
                activeTask?.cancel(with: .policyViolation, reason: nil)
                activeTask = nil
            }

        case "server_state":
            let st = ServerState.fromJSON(dict)
            DebugLogger.shared.log(
                "RX server_state phase=\(st.phase) inject=\(st.autoInject) enter=\(st.autoEnter) model=\(st.shortModelName)",
                category: .proto
            )
            DispatchQueue.main.async { [weak self] in
                self?.onServerState?(st)
            }

        case "result":
            inFlightASR = false
            let action = (dict["action"] as? String ?? "").lowercased()
            let isImage = (action == "image")
            let event = WSResultEvent(
                ok: dict["ok"] as? Bool ?? false,
                text: dict["text"] as? String ?? "",
                raw: dict["raw"] as? String ?? "",
                ms: dict["ms"] as? Int ?? 0,
                injected: dict["injected"] as? Bool ?? false,
                summary: dict["summary"] as? String ?? "",
                err: dict["err"] as? String ?? "",
                isImage: isImage
            )
            DebugLogger.shared.log(
                "RX result ok=\(event.ok) img=\(event.isImage) ms=\(event.ms) text=\(event.text.prefix(40)) err=\(event.err)",
                category: event.ok ? .proto : .err
            )
            DispatchQueue.main.async { [weak self] in
                self?.onResult?(event)
            }

        case "pong":
            if let token = dict["payload"] as? String,
               let sentAt = pendingPingSentAt.removeValue(forKey: token) {
                let ms = Int(((CFAbsoluteTimeGetCurrent() - sentAt) * 1000.0).rounded())
                updateRTT(max(1, ms))
            }

        case "error":
            let err = dict["err"] as? String ?? "未知协议错误"
            let op = dict["op"] as? String
            DebugLogger.shared.log("RX error op=\(op ?? "-") err=\(err)", category: .err)
            DispatchQueue.main.async { [weak self] in
                self?.onProtocolError?(err, op)
            }

        default:
            DebugLogger.shared.log("RX 未知消息类型: \(type)", category: .proto)
        }
    }

    // MARK: - Ping timer

    private func startPingTimer() {
        stopPingTimer()
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(
            deadline: .now() + AgentDeckConstants.pingIntervalSeconds,
            repeating: AgentDeckConstants.pingIntervalSeconds
        )
        timer.setEventHandler { [weak self] in
            self?.sendPing()
        }
        timer.resume()
        pingTimer = timer
    }

    private func stopPingTimer() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    private func setStatus(_ newStatus: ConnectionStatus) {
        stateLock.lock()
        status = newStatus
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChange?(newStatus)
        }
    }

    private func updateRTT(_ ms: Int?) {
        stateLock.lock()
        lastRTTMs = ms
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onRTTUpdate?(ms)
        }
    }

    // MARK: - HTTP REST API

    private func makeHTTPURL(host: HostProfile, path: String, queryItems: [URLQueryItem] = []) -> URL? {
        let trimmedHost = host.trimmedHost
        guard !trimmedHost.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = trimmedHost
        components.port = host.gatewayPort
        components.path = path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url
    }

    private func attachAuthHeader(to request: inout URLRequest, host: HostProfile) {
        let token = host.trimmedToken
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    func uploadImage(
        host: HostProfile,
        jpegData: Data,
        filename: String = "photo.jpg",
        completion: @escaping (Result<ImageUploadResponse, Error>) -> Void
    ) {
        guard let url = makeHTTPURL(
            host: host,
            path: "/api/v1/image",
            queryItems: [
                URLQueryItem(name: "filename", value: filename),
                URLQueryItem(name: "device_name", value: deviceName),
            ]
        ) else {
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "AgentDeck", code: -1, userInfo: [NSLocalizedDescriptionKey: "主机地址无效"])))
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.httpBody = jpegData
        attachAuthHeader(to: &request, host: host)

        DebugLogger.shared.log("HTTP POST /api/v1/image size=\(jpegData.count)B", category: .net)
        httpSession.dataTask(with: request) { data, response, error in
            if let error = error {
                DebugLogger.shared.log("图片上传失败: \(error.localizedDescription)", category: .err)
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data,
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let msg = statusCode == 401 ? "Token 鉴权失败 (401)" : "服务端响应异常 (\(statusCode))"
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "AgentDeck", code: statusCode, userInfo: [NSLocalizedDescriptionKey: msg])))
                }
                return
            }

            let parsed = ImageUploadResponse(
                ok: dict["ok"] as? Bool ?? false,
                pasted: dict["pasted"] as? Bool ?? false,
                clipboard: dict["clipboard"] as? Bool ?? false,
                width: dict["width"] as? Int ?? 0,
                height: dict["height"] as? Int ?? 0,
                targetApp: dict["target_app"] as? String ?? "",
                summary: dict["summary"] as? String ?? "",
                err: dict["err"] as? String ?? ""
            )
            DebugLogger.shared.log(
                "HTTP image 响应 code=\(statusCode) ok=\(parsed.ok) pasted=\(parsed.pasted) clip=\(parsed.clipboard)",
                category: parsed.ok ? .net : .err
            )
            DispatchQueue.main.async {
                completion(.success(parsed))
            }
        }.resume()
    }

    func postTextHTTP(
        host: HostProfile,
        text: String,
        enter: Bool = false,
        completion: @escaping (Result<HTTPProbeResult, Error>) -> Void
    ) {
        let bodyObj: [String: Any] = ["text": text, "enter": enter]
        let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj)
        performRawHTTP(
            host: host,
            method: "POST",
            path: "/api/v1/text",
            contentType: "application/json",
            body: bodyData,
            includeAuth: true,
            completion: completion
        )
    }

    func postKeyHTTP(
        host: HostProfile,
        key: String,
        repeatCount: Int = 1,
        completion: @escaping (Result<HTTPProbeResult, Error>) -> Void
    ) {
        let bodyObj: [String: Any] = ["key": key, "repeat": max(1, min(10, repeatCount))]
        let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj)
        performRawHTTP(
            host: host,
            method: "POST",
            path: "/api/v1/key",
            contentType: "application/json",
            body: bodyData,
            includeAuth: true,
            completion: completion
        )
    }

    func performRawHTTP(
        host: HostProfile,
        method: String,
        path: String,
        contentType: String? = nil,
        body: Data? = nil,
        includeAuth: Bool = true,
        completion: @escaping (Result<HTTPProbeResult, Error>) -> Void
    ) {
        guard let url = makeHTTPURL(host: host, path: path) else {
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "AgentDeck", code: -1, userInfo: [NSLocalizedDescriptionKey: "主机地址无效"])))
            }
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let contentType = contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let body = body {
            request.httpBody = body
        }
        if includeAuth {
            attachAuthHeader(to: &request, host: host)
        }

        let start = CFAbsoluteTimeGetCurrent()
        httpSession.dataTask(with: request) { data, response, error in
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())
            if let error = error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let bodyText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            DispatchQueue.main.async {
                completion(.success(HTTPProbeResult(statusCode: statusCode, body: bodyText, elapsedMs: elapsedMs)))
            }
        }.resume()
    }
}
