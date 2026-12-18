//
//  RelayTransport.swift
//  Scrcpy Remote
//
//  自建中继隧道（TLS）：把远端安卓的 5555 端口搬到本机 127.0.0.1:随机端口。
//
//  链路：ADB 客户端 → 127.0.0.1:本地端口 →（本文件）→ 中继服务器(TLS) → 安卓 App → 127.0.0.1:5555
//
//  和中继的协议（握手阶段帧 = 4 字节大端长度 + UTF-8 JSON）：
//    连上后发  {"type":"tunnel","device":"myphone","port":5555,"token":"..."}
//    成功收  {"type":"tunnel-ok","id":"t1"}     → 之后两侧都是原始字节
//    失败收  {"type":"error","text":"..."}
//
//  一条本地连接对应一条中继连接：libadb/scrcpy 会同时开多条 TCP
//  （视频一条、控制一条），共用一条连接切成裸流之后就分不出新连接了。
//

import Foundation
import Network
import Security

/// 一条中继隧道的配置（存在会话模型里）
struct RelayConfig {
    var host: String        // 中继服务器域名（自签证书时也能填 IP）
    var port: Int           // 中继 TLS 端口
    var token: String       // 与服务器启动参数一致
    var device: String      // 安卓端填的设备名
    var insecure: Bool      // 允许自签证书（不校验证书链）

    var isValid: Bool {
        !host.isEmpty && port > 0 && port <= 65535
    }
}

/// 管理本地监听端口与中继连接，接口形态对齐 TailscaleManager 的 startForward / stopForward
final class RelayTransport {
    static let shared = RelayTransport()

    /// 所有 Network.framework 回调都在这个串行队列上跑
    private let netQueue = DispatchQueue(label: "RelayTransport.net")

    /// 保护下面的字典（可能被主线程读、被 netQueue 写）
    private let lock = NSLock()
    private var listeners: [UUID: NWListener] = [:]
    private var connections: [UUID: [NWConnection]] = [:]

    private init() {}

    // MARK: - 对外接口

    /// 开始转发：在本机回环上开一个随机端口，返回端口号（失败返回 nil）
    func startForward(config: RelayConfig, sessionId: UUID) async -> Int? {
        guard config.isValid else {
            print("[RelayTransport] 配置不完整，无法建立隧道")
            return nil
        }
        _ = stopForward(sessionId: sessionId)

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // 只监听回环：ADB 客户端连 127.0.0.1，外部也没必要接进来
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host.ipv4(IPv4Address.loopback),
            port: NWEndpoint.Port.any
        )

        guard let listener = try? NWListener(using: params) else {
            print("[RelayTransport] 本地监听端口创建失败")
            return nil
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleLocalConnection(connection, config: config, sessionId: sessionId)
        }

        let port: Int? = await withCheckedContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run {
                        let p = listener.port.map { Int($0.rawValue) }
                        continuation.resume(returning: p)
                    }
                case .failed, .cancelled:
                    once.run { continuation.resume(returning: nil) }
                default:
                    break
                }
            }
            listener.start(queue: netQueue)
        }

        guard let localPort = port else {
            listener.cancel()
            print("[RelayTransport] 本地监听启动失败")
            return nil
        }

        lock.lock()
        listeners[sessionId] = listener
        connections[sessionId] = []
        lock.unlock()

        print("[RelayTransport] 本机 127.0.0.1:\(localPort) → 中继 \(config.host):\(config.port)（设备 \(config.device)）")
        return localPort
    }

    /// 只做 TCP+TLS 握手（不建隧道），用来在真正连接前给出可读的错误
    func preflight(config: RelayConfig, timeout: TimeInterval = 8) async -> String? {
        guard config.isValid else { return "中继配置不完整（域名/端口/设备名）" }
        guard let connection = makeRelayConnection(config) else { return "中继端口非法" }

        let result: String? = await withCheckedContinuation { continuation in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run {
                        connection.cancel()
                        continuation.resume(returning: nil)
                    }
                case .failed(let error):
                    once.run {
                        connection.cancel()
                        continuation.resume(returning: "连不上中继：\(error.localizedDescription)")
                    }
                default:
                    break
                }
            }
            connection.start(queue: netQueue)
            netQueue.asyncAfter(deadline: .now() + timeout) {
                once.run {
                    connection.cancel()
                    continuation.resume(returning: "连接中继超时（\(config.host):\(config.port)）")
                }
            }
        }
        return result
    }

    /// 停止某会话的隧道
    @discardableResult
    func stopForward(sessionId: UUID) -> Bool {
        lock.lock()
        let listener = listeners.removeValue(forKey: sessionId)
        let conns = connections.removeValue(forKey: sessionId) ?? []
        lock.unlock()

        listener?.cancel()
        for c in conns { c.cancel() }
        if listener != nil || !conns.isEmpty {
            print("[RelayTransport] 已关闭隧道 (\(sessionId))")
        }
        return true
    }

    /// 停止全部隧道
    @discardableResult
    func stopAll() -> Bool {
        lock.lock()
        let allListeners = Array(listeners.values)
        let allConns = connections.values.flatMap { $0 }
        listeners.removeAll()
        connections.removeAll()
        lock.unlock()

        for l in allListeners { l.cancel() }
        for c in allConns { c.cancel() }
        return true
    }

    // MARK: - 单条本地连接

    private func handleLocalConnection(_ local: NWConnection, config: RelayConfig, sessionId: UUID) {
        print("[RelayTransport] 有本地连接接入，开始拨中继")
        local.start(queue: netQueue)
        register(local, sessionId: sessionId)

        let relay = makeRelayConnection(config)
        guard let relay = relay else {
            print("[RelayTransport] 中继端口非法: \(config.port)")
            local.cancel()
            return
        }
        register(relay, sessionId: sessionId)

        waitReady(relay) { [weak self] ok in
            guard let self = self, ok else {
                print("[RelayTransport] 中继 TLS 连接失败")
                local.cancel()
                relay.cancel()
                return
            }
            let request: [String: Any] = [
                "type": "tunnel",
                "device": config.device,
                "port": 5555,
                "token": config.token,
            ]
            guard let frame = Self.encodeFrame(request) else {
                local.cancel()
                relay.cancel()
                return
            }
            relay.send(content: frame, completion: .contentProcessed { error in
                if error != nil {
                    local.cancel()
                    relay.cancel()
                    return
                }
                self.readFrame(relay) { obj in
                    let type = (obj?["type"] as? String) ?? ""
                    guard type == "tunnel-ok" else {
                        let text = (obj?["text"] as? String) ?? "隧道建立失败"
                        print("[RelayTransport] 中继返回 \(type): \(text)")
                        local.cancel()
                        relay.cancel()
                        return
                    }
                    print("[RelayTransport] 隧道已连通，切原始字节透传")
                    // 握手结束：两侧都不再解析帧，直接对拷字节
                    self.pump(from: local, to: relay, sessionId: sessionId)
                    self.pump(from: relay, to: local, sessionId: sessionId)
                }
            })
        }
        relay.start(queue: netQueue)
    }

    /// 建一条到中继的 TLS 连接
    private func makeRelayConnection(_ config: RelayConfig) -> NWConnection? {
        let tls = NWProtocolTLS.Options()
        if config.insecure {
            // 自签证书：只加密不校验证书链（服务器没域名时只能这样）
            sec_protocol_options_set_verify_block(
                tls.securityProtocolOptions,
                { _, _, complete in complete(true) },
                netQueue
            )
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)
        guard let port = NWEndpoint.Port(rawValue: UInt16(config.port)) else { return nil }
        return NWConnection(host: NWEndpoint.Host(config.host), port: port, using: params)
    }

    private func waitReady(_ connection: NWConnection, _ done: @escaping (Bool) -> Void) {
        let once = OnceFlag()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                once.run { done(true) }
            case .failed, .cancelled, .waiting:
                once.run { done(false) }
            default:
                break
            }
        }
    }

    // MARK: - 帧收发

    private static func encodeFrame(_ obj: [String: Any]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        var len = UInt32(body.count).bigEndian
        var data = Data(bytes: &len, count: 4)
        data.append(body)
        return data
    }

    private func receiveExactly(_ connection: NWConnection, _ n: Int, _ done: @escaping (Data?) -> Void) {
        connection.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, error in
            if error != nil {
                done(nil)
                return
            }
            guard let data = data, data.count == n else {
                done(nil)
                return
            }
            done(data)
        }
    }

    private func readFrame(_ connection: NWConnection, _ done: @escaping ([String: Any]?) -> Void) {
        receiveExactly(connection, 4) { head in
            guard let head = head, head.count == 4 else {
                done(nil)
                return
            }
            // 用逐字节拼，避免 Data 内部偏移导致的对齐问题
            let len = (Int(head[head.startIndex]) << 24)
                | (Int(head[head.startIndex + 1]) << 16)
                | (Int(head[head.startIndex + 2]) << 8)
                | Int(head[head.startIndex + 3])
            guard len > 0, len <= 1 << 20 else {
                done(nil)
                return
            }
            self.receiveExactly(connection, len) { body in
                guard let body = body,
                      let raw = try? JSONSerialization.jsonObject(with: body),
                      let obj = raw as? [String: Any] else {
                    done(nil)
                    return
                }
                done(obj)
            }
        }
    }

    // MARK: - 原始字节透传

    private func pump(from source: NWConnection, to target: NWConnection, sessionId: UUID) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                target.send(content: data, completion: .contentProcessed { sendError in
                    if sendError != nil {
                        source.cancel()
                        target.cancel()
                    }
                })
            }
            if error != nil || isComplete {
                // 一侧结束：两端都收掉，另一条 pump 会随之退出
                source.cancel()
                target.cancel()
                self.forget(source, sessionId: sessionId)
                self.forget(target, sessionId: sessionId)
                return
            }
            self.pump(from: source, to: target, sessionId: sessionId)
        }
    }

    // MARK: - 连接登记（停止会话时统一收掉）

    private func register(_ connection: NWConnection, sessionId: UUID) {
        lock.lock()
        connections[sessionId, default: []].append(connection)
        lock.unlock()
    }

    private func forget(_ connection: NWConnection, sessionId: UUID) {
        lock.lock()
        connections[sessionId]?.removeAll { $0 === connection }
        lock.unlock()
    }
}

/// 只需要跑一次的闭包（NWConnection / NWListener 的状态回调可能重复触发）
private final class OnceFlag {
    private let lock = NSLock()
    private var used = false

    func run(_ body: () -> Void) {
        lock.lock()
        if used {
            lock.unlock()
            return
        }
        used = true
        lock.unlock()
        body()
    }
}
