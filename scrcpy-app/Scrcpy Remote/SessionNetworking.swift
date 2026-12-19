//
//  SessionNetworking.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/14/24.
//

import Foundation
import Network

/// Result of network configuration resolution
struct NetworkConnectionInfo {
    let host: String
    let port: String
    let isUsingTailscale: Bool
    let originalHost: String
    let originalPort: String
    let localForwardPort: Int?
    /// 是否走了自建中继隧道
    var isUsingRelay: Bool = false

    var description: String {
        if isUsingRelay, let forwardPort = localForwardPort {
            return "Relay: \(originalHost):\(originalPort) -> 127.0.0.1:\(forwardPort)"
        } else if isUsingTailscale, let forwardPort = localForwardPort {
            return "Tailscale: \(originalHost):\(originalPort) -> 127.0.0.1:\(forwardPort)"
        } else {
            return "Direct: \(host):\(port)"
        }
    }
}

/// Manages network connections for sessions, handling both direct and Tailscale connections
class SessionNetworking {
    static let shared = SessionNetworking()

    // Port range for local forwarding
    private let forwardPortMin = 20000
    private let forwardPortMax = 30000

    // Track active sessions and their port forwards
    private var activeSessionForwards: [UUID: (host: String, port: Int, localPort: Int)] = [:]

    // 走自建中继的会话（这些没有 Tailscale 的 forward 记录）
    private var activeRelayForwards = Set<UUID>()

    // Status callback for UI updates (e.g., "Regenerating auth key...")
    var statusUpdateCallback: ((String) -> Void)?

    private init() {}
    
    // MARK: - Public Methods
    
    /// Get the final connection info for a session
    /// - Parameter session: The session configuration
    /// - Returns: NetworkConnectionInfo with resolved connection details, or nil if setup failed
    func getConnectionInfo(for session: ScrcpySessionModel) async -> NetworkConnectionInfo? {
        let originalHost = session.hostReal
        let originalPort = session.port

        // 智能连接：优先 WiFi 直连，直连不通再切到自建中继（仅 ADB 会话有意义）
        if session.smartConnect, session.deviceType == .adb {
            if let relayConfig = session.relayConfig {
                statusUpdateCallback?("Smart connect: checking Wi-Fi direct...")
                let directPort = UInt16(originalPort) ?? 5555

                if await probeDirectConnection(host: originalHost, port: directPort) {
                    print("[SessionNetworking] Smart connect: Wi-Fi direct is reachable, using direct")
                    statusUpdateCallback?("Connected via Wi-Fi direct")
                    return NetworkConnectionInfo(
                        host: originalHost,
                        port: originalPort,
                        isUsingTailscale: false,
                        originalHost: originalHost,
                        originalPort: originalPort,
                        localForwardPort: nil
                    )
                }

                print("[SessionNetworking] Smart connect: Wi-Fi direct unreachable, falling back to relay")
                statusUpdateCallback?("Wi-Fi direct failed, switching to relay...")
                return await setupRelayConnection(
                    sessionId: session.id,
                    config: relayConfig,
                    originalHost: originalHost,
                    originalPort: originalPort
                )
            } else {
                print("[SessionNetworking] Smart connect enabled but relay config incomplete, using Wi-Fi direct only")
                statusUpdateCallback?("Smart connect: relay not configured, using Wi-Fi direct")
            }
        }

        // 自建中继优先：开了就完全走自己的服务器，和 Tailscale 二选一
        if session.useRelay {
            return await setupRelayConnection(
                sessionId: session.id,
                config: session.relayConfig,
                originalHost: originalHost,
                originalPort: originalPort
            )
        }

        // If not using Tailscale, return direct connection
        guard session.useTailscale else {
            return NetworkConnectionInfo(
                host: originalHost,
                port: originalPort,
                isUsingTailscale: false,
                originalHost: originalHost,
                originalPort: originalPort,
                localForwardPort: nil
            )
        }
        
        // For Tailscale connections, set up port forwarding
        return await setupTailscaleConnection(
            sessionId: session.id,
            remoteHost: originalHost,
            remotePort: Int(originalPort) ?? 0
        )
    }
    
    /// Stop port forwarding for a specific session
    /// - Parameter sessionId: The session ID
    /// - Returns: true if successful or no forwarding was active
    func stopForwarding(for sessionId: UUID) -> Bool {
        // 中继隧道：关掉本地监听与所有中继连接
        if activeRelayForwards.remove(sessionId) != nil {
            RelayTransport.shared.stopForward(sessionId: sessionId)
            print("[SessionNetworking] Stopped relay tunnel for session \(sessionId)")
            return true
        }

        guard let forward = activeSessionForwards[sessionId] else {
            // No active forwarding for this session
            return true
        }
        
        let success = TailscaleManager.shared.stopForward(
            remoteAddr: forward.host,
            remotePort: forward.port,
            localPort: forward.localPort
        )
        
        if success {
            activeSessionForwards.removeValue(forKey: sessionId)
            print("[SessionNetworking] Stopped forwarding for session \(sessionId)")
        } else {
            print("[SessionNetworking] Failed to stop forwarding for session \(sessionId)")
        }
        
        return success
    }
    
    /// Stop all active port forwards
    /// - Returns: true if successful
    func stopAllForwarding() -> Bool {
        for sessionId in Array(activeRelayForwards) {
            _ = stopForwarding(for: sessionId)
        }
        RelayTransport.shared.stopAll()

        let sessionIds = Array(activeSessionForwards.keys)
        var allSuccess = true
        
        for sessionId in sessionIds {
            if !stopForwarding(for: sessionId) {
                allSuccess = false
            }
        }
        
        return allSuccess
    }
    
    /// Get information about active forwards
    /// - Returns: Dictionary of session IDs to their forward info
    func getActiveForwards() -> [UUID: (host: String, port: Int, localPort: Int)] {
        return activeSessionForwards
    }
    
    // MARK: - Private Methods

    /// 快速探测目标 TCP 端口是否可连（带超时）。
    /// 智能连接用它判断 WiFi 直连是否可用，避免直连卡住太久才回退中继。
    private func probeDirectConnection(host: String, port: UInt16, timeout: TimeInterval = 3.0) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }

        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "SessionNetworking.smartConnectProbe")
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let lock = NSLock()
            var finished = false

            func finish(_ reachable: Bool) {
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                finished = true
                lock.unlock()
                connection.cancel()
                continuation.resume(returning: reachable)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
    }

    /// 自建中继隧道：在 127.0.0.1 上开一个随机端口，ADB 客户端连它即可
    private func setupRelayConnection(
        sessionId: UUID,
        config: RelayConfig?,
        originalHost: String,
        originalPort: String
    ) async -> NetworkConnectionInfo? {
        guard let config = config else {
            print("[SessionNetworking] Relay config incomplete")
            statusUpdateCallback?("Relay config incomplete (host/port/device)")
            return nil
        }

        statusUpdateCallback?("Connecting to relay...")

        // 先只做 TCP+TLS 握手，好给出「证书不对 / 连不上」这类可读的错误
        if let error = await RelayTransport.shared.preflight(config: config) {
            print("[SessionNetworking] Relay preflight failed: \(error)")
            statusUpdateCallback?(error)
            return nil
        }

        // 同一会话重复连接时先清掉旧监听
        _ = stopForwarding(for: sessionId)

        guard let localPort = await RelayTransport.shared.startForward(config: config, sessionId: sessionId) else {
            print("[SessionNetworking] Relay local listener failed")
            statusUpdateCallback?("Relay local port failed")
            return nil
        }

        activeRelayForwards.insert(sessionId)
        statusUpdateCallback?("Connected via relay")

        return NetworkConnectionInfo(
            host: "127.0.0.1",
            port: String(localPort),
            isUsingTailscale: false,
            originalHost: originalHost,
            originalPort: originalPort,
            localForwardPort: localPort,
            isUsingRelay: true
        )
    }
    /// Set up Tailscale connection and port forwarding
    private func setupTailscaleConnection(sessionId: UUID, remoteHost: String, remotePort: Int) async -> NetworkConnectionInfo? {
        let manager = TailscaleManager.shared

        // Check if auth key needs regeneration before connecting
        if manager.isAuthKeyExpired() {
            if manager.canAutoRegenerateAuthKey() {
                statusUpdateCallback?("Auth key expired, regenerating...")
                print("[SessionNetworking] Auth key expired, attempting auto-regeneration")

                let regenerated = await withCheckedContinuation { continuation in
                    manager.autoRegenerateAuthKeyIfNeeded { success, error in
                        if let error = error {
                            print("[SessionNetworking] Auth key regeneration failed: \(error)")
                        }
                        continuation.resume(returning: success)
                    }
                }

                if regenerated {
                    statusUpdateCallback?("Auth key regenerated successfully")
                    print("[SessionNetworking] Auth key regenerated successfully")
                } else {
                    statusUpdateCallback?("Failed to regenerate auth key")
                    print("[SessionNetworking] Failed to regenerate auth key, connection may fail")
                    // Continue anyway - the old key might still work
                }
            } else {
                print("[SessionNetworking] Auth key expired but OAuth not configured for auto-regeneration")
                statusUpdateCallback?("Auth key expired - configure OAuth for auto-renewal")
            }
        }

        // Check if Tailscale configuration is valid
        guard manager.isConfigurationValid() else {
            print("[SessionNetworking] Tailscale configuration is invalid")
            let configStatus = manager.getConfigurationStatus()
            print("[SessionNetworking] Configuration status: \(configStatus)")
            statusUpdateCallback?("Tailscale configuration invalid")
            return nil
        }

        statusUpdateCallback?("Connecting to Tailscale...")

        // Ensure Tailscale is connected
        guard manager.ensureConnected() else {
            print("[SessionNetworking] Failed to ensure Tailscale connection")
            if let lastError = manager.getLastError() {
                print("[SessionNetworking] Tailscale error: \(lastError)")
                statusUpdateCallback?("Tailscale error: \(lastError)")
            }
            return nil
        }

        statusUpdateCallback?("Waiting for Tailscale connection...")

        // Wait for connection to be established
        let connected = await waitForTailscaleConnection(timeout: 30.0)
        guard connected else {
            print("[SessionNetworking] Tailscale connection timeout")
            if let lastError = manager.getLastError() {
                print("[SessionNetworking] Tailscale error after timeout: \(lastError)")
                statusUpdateCallback?("Connection timeout: \(lastError)")
            } else {
                statusUpdateCallback?("Tailscale connection timeout")
            }
            return nil
        }

        statusUpdateCallback?("Setting up port forwarding...")

        // Find available local port
        guard let localPort = findAvailablePort() else {
            print("[SessionNetworking] No available ports in range \(forwardPortMin)-\(forwardPortMax)")
            statusUpdateCallback?("No available ports")
            return nil
        }

        // Stop existing forward for this session if any
        _ = stopForwarding(for: sessionId)

        // Start port forwarding
        let success = manager.startForward(
            remoteAddr: remoteHost,
            remotePort: remotePort,
            localPort: localPort
        )

        guard success else {
            print("[SessionNetworking] Failed to start port forwarding: \(remoteHost):\(remotePort) -> 127.0.0.1:\(localPort)")
            if let lastError = manager.getLastError() {
                print("[SessionNetworking] Port forwarding error: \(lastError)")
                statusUpdateCallback?("Port forwarding failed: \(lastError)")
            }
            return nil
        }

        // Track the forward
        activeSessionForwards[sessionId] = (host: remoteHost, port: remotePort, localPort: localPort)

        print("[SessionNetworking] Started port forwarding: \(remoteHost):\(remotePort) -> 127.0.0.1:\(localPort)")
        statusUpdateCallback?("Connected via Tailscale")

        return NetworkConnectionInfo(
            host: "127.0.0.1",
            port: String(localPort),
            isUsingTailscale: true,
            originalHost: remoteHost,
            originalPort: String(remotePort),
            localForwardPort: localPort
        )
    }
    
    /// Wait for Tailscale connection to be established
    private func waitForTailscaleConnection(timeout: TimeInterval) async -> Bool {
        let startTime = Date()
        
        while Date().timeIntervalSince(startTime) < timeout {
            let status = TailscaleManager.shared.getConnectionStatus()
            if status == 1 && TailscaleManager.shared.isStarted() {
                return true
            } else if status == -1 {
                // Connection failed
                return false
            }
            
            // Wait a bit before checking again
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
        }
        
        return false
    }
    
    /// Find an available port in the specified range
    private func findAvailablePort() -> Int? {
        // Get currently used ports
        let usedPorts = Set(activeSessionForwards.values.map { $0.localPort })
        
        // Try to find an available port
        for port in forwardPortMin...forwardPortMax {
            if !usedPorts.contains(port) && isPortAvailable(port: port) {
                return port
            }
        }
        
        return nil
    }
    
    /// Check if a port is available for binding
    private func isPortAvailable(port: Int) -> Bool {
        let socketFileDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFileDescriptor != -1 else {
            return false
        }
        
        defer {
            close(socketFileDescriptor)
        }
        
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFileDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        
        return bindResult != -1
    }
    
    // MARK: - Utility Methods
    
    /// Get connection summary for debugging
    func getConnectionSummary() -> String {
        var summary: [String] = []
        
        summary.append("Active Session Forwards: \(activeSessionForwards.count)")
        
        for (sessionId, forward) in activeSessionForwards {
            summary.append("  \(sessionId): \(forward.host):\(forward.port) -> 127.0.0.1:\(forward.localPort)")
        }
        
        if let tailscaleInfo = TailscaleManager.shared.getConnectionInfo() {
            summary.append("Tailscale Status:")
            summary.append(tailscaleInfo)
        }
        
        return summary.joined(separator: "\n")
    }
    
    /// Clean up all resources
    func cleanup() {
        _ = stopAllForwarding()
        activeSessionForwards.removeAll()
    }
} 