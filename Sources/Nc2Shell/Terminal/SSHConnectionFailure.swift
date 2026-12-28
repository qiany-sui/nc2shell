import Foundation
import Network
import Nc2ShellCore

enum SSHConnectionFailure: Equatable {
    case authentication, hostKey, timeout, refused, resolution
    case unreachable, restricted, localNetworkDenied

    var message: String {
        switch self {
        case .authentication: return "SSH 认证失败，请检查用户名、密钥或密码。"
        case .hostKey: return "SSH 主机密钥校验失败，请核实服务器指纹后再连接。"
        case .timeout: return "SSH 连接超时，请检查网络和服务器响应。"
        case .refused: return "服务器拒绝连接，请检查 SSH 服务和端口。"
        case .resolution: return "无法解析 SSH 主机名，请检查主机名和 DNS 设置。"
        case .unreachable: return "主机不可达，请检查网络连接、路由或 VPN。"
        case .restricted: return "系统限制了 SSH 网络连接，请检查网络访问策略。"
        case .localNetworkDenied:
            return "本地网络访问受限。请在“系统设置 → 隐私与安全性 → 本地网络”中允许 Nc2Shell，然后点击“重新连接”。"
        }
    }
}

struct SSHStartupDiagnostic {
    private let limit = 2048
    private var tail = [UInt8]()

    mutating func append(_ slice: ArraySlice<UInt8>) {
        // PTY 会分片，只需保留本次认证前的末行，不从终端历史或日志中提取错误。
        tail.append(contentsOf: slice.suffix(limit))
        if tail.count > limit { tail.removeFirst(tail.count - limit) }
    }

    func failure(for profile: ConnectionProfile) -> (issue: SSHConnectionFailure, checkPath: Bool)? {
        // 缓冲区开头可能是截断的横幅，不能把残留的后半行当成独立诊断。
        let bytes = tail.count == limit ? tail.drop(while: { $0 != 10 }) : tail[...]
        guard let line = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline).last else { return nil }
        if line == "Host key verification failed." { return (.hostKey, false) }
        if line.wholeMatch(of: #/\S+@\S+: Permission denied \([a-zA-Z0-9@._,-]+\)\./#) != nil {
            return (.authentication, false)
        }
        if line.hasPrefix("ssh: Could not resolve hostname ") { return (.resolution, false) }
        if line == "Connection timed out during banner exchange" ||
            line.wholeMatch(of: #/Connection to \S+ port [0-9]+ timed out/#) != nil {
            return (.timeout, false)
        }
        guard let match = line.wholeMatch(of: #/ssh: connect to host (\S+) port ([0-9]+): (.+)/#) else { return nil }
        // 跳板、别名或代理的报错不能让应用向输出中指定的其他地址发起检查。
        let sameTarget = match.1 == profile.host && Int(match.2) == profile.port
        switch match.3 {
        case "Connection refused": return (.refused, false)
        case "Operation timed out", "Connection timed out": return (.timeout, false)
        case "No route to host", "Network is unreachable", "Host is down": return (.unreachable, sameTarget)
        case "Operation not permitted", "Permission denied": return (.restricted, sameTarget)
        default: return nil
        }
    }
}

enum SSHLocalNetwork {
    static func endpoint(host: String, port: Int) -> NWEndpoint? {
        guard let number = UInt16(exactly: port), number > 0, let port = NWEndpoint.Port(rawValue: number) else { return nil }
        let address = NWEndpoint.Host(host)
        switch address {
        case .ipv4(let ip) where !ip.isLoopback && !ip.isMulticast && ip != .any && ip != .broadcast: break
        case .ipv6(let ip) where !ip.isLoopback && !ip.isMulticast && ip != .any: break
        default: return nil
        }
        return .hostPort(host: address, port: port)
    }

    static func isDenied(host: String, port: Int) async -> Bool {
        guard #available(macOS 15, *), !Task.isCancelled, let endpoint = endpoint(host: host, port: port) else { return false }
        // OpenSSH 不提供 NWPath。用同一数字地址检查 UDP 路径，不解析别名、不发送数据或另开 TCP。
        // 只有系统明确报告 localNetworkDenied 才给出授权指引，其他结果保留 SSH 原因。
        let connection = NWConnection(to: endpoint, using: .udp)
        defer { connection.cancel() }
        let (results, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .waiting:
                continuation.yield(connection?.currentPath?.unsatisfiedReason == .localNetworkDenied)
            case .ready, .failed, .cancelled: break
            default: return
            }
            continuation.finish()
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 1) { continuation.finish() }
        for await denied in results { return denied }
        return false
    }
}
