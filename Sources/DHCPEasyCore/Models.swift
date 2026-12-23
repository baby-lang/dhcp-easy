import Foundation

// MARK: - IPv4 helpers (single source of truth for string <-> UInt32)
public enum IPv4 {
    /// Strict dotted-quad parse: exactly four decimal octets 0...255.
    public static func parse(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII),
                  let octet = UInt8(part) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }

    public static func format(_ v: UInt32) -> String {
        "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
    }
}

// MARK: - Newline-delimited message framing for the IPC stream
public struct LineBuffer {
    private var buffer = Data()
    private let maxBuffered: Int

    public init(maxBuffered: Int = 1 << 20) {
        self.maxBuffered = maxBuffered
    }

    /// Feed raw bytes; returns every complete, non-empty line received so far.
    public mutating func append(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<newline]
            if let line = String(data: lineData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                lines.append(line)
            }
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        // A peer that never sends a newline must not grow memory without bound.
        if buffer.count > maxBuffered { buffer.removeAll() }
        return lines
    }
}

public struct ServerConfig: Codable, Equatable {
    public var interfaceName: String
    public var poolStart: String
    public var poolEnd: String
    public var subnetMask: String
    public var gateway: String
    public var provideGateway: Bool
    public var shareInternet: Bool
    public var internetInterface: String
    public var dns: String
    public var leaseTime: Int
    public var serverIP: String

    public init(
        interfaceName: String = "",
        poolStart: String = "1.1.1.100",
        poolEnd: String = "1.1.1.200",
        subnetMask: String = "255.255.255.0",
        gateway: String = "1.1.1.1",
        provideGateway: Bool = true,
        shareInternet: Bool = false,
        internetInterface: String = "",
        dns: String = "8.8.8.8",
        leaseTime: Int = 3600,
        serverIP: String = "1.1.1.1"
    ) {
        self.interfaceName = interfaceName
        self.poolStart = poolStart
        self.poolEnd = poolEnd
        self.subnetMask = subnetMask
        self.gateway = gateway
        self.provideGateway = provideGateway
        self.shareInternet = shareInternet
        self.internetInterface = internetInterface
        self.dns = dns
        self.leaseTime = leaseTime
        self.serverIP = serverIP
    }
}

public struct Lease: Identifiable, Codable, Equatable {
    public var id: String { macAddress }
    public let macAddress: String
    public let ipAddress: String
    public let hostname: String
    public let expiresAt: Date

    public init(macAddress: String, ipAddress: String, hostname: String, expiresAt: Date) {
        self.macAddress = macAddress
        self.ipAddress = ipAddress
        self.hostname = hostname
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool { Date() > expiresAt }
    public var remainingSeconds: Int { max(0, Int(expiresAt.timeIntervalSinceNow)) }
}

public struct LogEntry: Identifiable {
    public let id = UUID()
    public let timestamp: Date
    public let message: String

    public init(timestamp: Date, message: String) {
        self.timestamp = timestamp
        self.message = message
    }
}

public enum StartupCheckLevel: String, Codable {
    case ok
    case warning
    case error
}

public struct StartupCheck: Identifiable, Codable {
    public let id = UUID()
    public let level: StartupCheckLevel
    public let title: String
    public let detail: String

    public init(level: StartupCheckLevel, title: String, detail: String) {
        self.level = level
        self.title = title
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case level, title, detail
    }
}

public struct InterfaceInfo: Identifiable, Hashable {
    public let id = UUID()
    public let name: String
    public let displayName: String
    public let ipAddress: String?
    public let netmask: String?

    public init(name: String, displayName: String, ipAddress: String?, netmask: String?) {
        self.name = name
        self.displayName = displayName
        self.ipAddress = ipAddress
        self.netmask = netmask
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(name) }
    public static func == (lhs: InterfaceInfo, rhs: InterfaceInfo) -> Bool { lhs.name == rhs.name }
}

public enum ServerStatus: String {
    case stopped = "Stopped"
    case preparing = "Preparing..."
    case starting = "Starting..."
    case running = "Running"
    case error = "Needs Attention"
}

public enum IPCMessage: Equatable {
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

    public func toJSON() -> String? {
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

    public static func parse(_ line: String) -> IPCMessage? {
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
