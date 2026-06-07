import Foundation

struct ServerConfig: Codable, Equatable {
    var interfaceName: String = ""
    var poolStart: String = "192.168.10.100"
    var poolEnd: String = "192.168.10.200"
    var subnetMask: String = "255.255.255.0"
    var gateway: String = "192.168.10.1"
    var provideGateway: Bool = true
    var shareInternet: Bool = false
    var internetInterface: String = ""
    var dns: String = "8.8.8.8"
    var leaseTime: Int = 3600
    var serverIP: String = "192.168.10.1"
}

struct Lease: Identifiable, Codable, Equatable {
    var id: String { macAddress }
    let macAddress: String
    let ipAddress: String
    let hostname: String
    let expiresAt: Date

    var isExpired: Bool { Date() > expiresAt }
    var remainingSeconds: Int { max(0, Int(expiresAt.timeIntervalSinceNow)) }
}

struct LogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let message: String
}

enum StartupCheckLevel: String, Codable {
    case ok
    case warning
    case error
}

struct StartupCheck: Identifiable, Codable {
    let id = UUID()
    let level: StartupCheckLevel
    let title: String
    let detail: String

    enum CodingKeys: String, CodingKey {
        case level, title, detail
    }
}

struct InterfaceInfo: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let displayName: String
    let ipAddress: String?
    let netmask: String?

    func hash(into hasher: inout Hasher) { hasher.combine(name) }
    static func == (lhs: InterfaceInfo, rhs: InterfaceInfo) -> Bool { lhs.name == rhs.name }
}

enum ServerStatus: String {
    case stopped = "Stopped"
    case preparing = "Preparing..."
    case starting = "Starting..."
    case running = "Running"
    case error = "Needs Attention"
}

enum IPCMessage {
    case leaseAdd(Lease)
    case leaseExpired(String)
    case leaseRelease(String)
    case log(String)
    case serverStarted
    case serverStopped
    case serverError(String)
    case stopServer
    case releaseLease(String)
    case shutdownDaemon

    func toJSON() -> String? {
        let dict: [String: Any]
        switch self {
        case .leaseAdd(let lease):
            dict = ["type": "lease_add", "mac": lease.macAddress, "ip": lease.ipAddress, "hostname": lease.hostname, "expires": lease.expiresAt.timeIntervalSince1970]
        case .leaseExpired(let mac):
            dict = ["type": "lease_expired", "mac": mac]
        case .leaseRelease(let mac):
            dict = ["type": "lease_release", "mac": mac]
        case .log(let msg):
            dict = ["type": "log", "message": msg]
        case .serverStarted:
            dict = ["type": "server_started"]
        case .serverStopped:
            dict = ["type": "server_stopped"]
        case .serverError(let msg):
            dict = ["type": "server_error", "message": msg]
        case .stopServer:
            dict = ["type": "stop"]
        case .releaseLease(let mac):
            dict = ["type": "release_lease", "mac": mac]
        case .shutdownDaemon:
            dict = ["type": "shutdown"]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str + "\n"
    }

    static func parse(_ line: String) -> IPCMessage? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return nil }

        switch type {
        case "lease_add":
            guard let mac = obj["mac"] as? String,
                  let ip = obj["ip"] as? String,
                  let hostname = obj["hostname"] as? String,
                  let expiresTs = obj["expires"] as? TimeInterval else { return nil }
            return .leaseAdd(Lease(macAddress: mac, ipAddress: ip, hostname: hostname, expiresAt: Date(timeIntervalSince1970: expiresTs)))
        case "lease_expired":
            guard let mac = obj["mac"] as? String else { return nil }
            return .leaseExpired(mac)
        case "lease_release":
            guard let mac = obj["mac"] as? String else { return nil }
            return .leaseRelease(mac)
        case "log":
            guard let msg = obj["message"] as? String else { return nil }
            return .log(msg)
        case "server_started":
            return .serverStarted
        case "server_stopped":
            return .serverStopped
        case "server_error":
            guard let msg = obj["message"] as? String else { return nil }
            return .serverError(msg)
        case "release_lease":
            guard let mac = obj["mac"] as? String else { return nil }
            return .releaseLease(mac)
        case "stop":
            return .stopServer
        case "shutdown":
            return .shutdownDaemon
        default:
            return nil
        }
    }
}
