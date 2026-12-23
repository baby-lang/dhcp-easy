import Foundation
import Network
import AppKit
import DHCPEasyCore

final class ServerManager: ObservableObject {
    @Published var status: ServerStatus = .stopped
    @Published var leases: [Lease] = []
    @Published var logs: [LogEntry] = []
    @Published var config = ServerConfig()
    @Published var interfaces: [InterfaceInfo] = []
    @Published var startupChecks: [StartupCheck] = []
    @Published var privilegeMessage = "管理员授权只在准备网卡和启动服务时需要。"
    @Published var selectedPreset: NetworkPreset = .lab
    @Published var interfaceMonitorMessage = "正在监测网卡变化"
    @Published private var interfaceLinkStatuses: [String: (active: Bool, status: String)] = [:]

    enum NetworkPreset: String, CaseIterable, Identifiable {
        case lab = "1.1.1.x"
        case rack = "192.168.2.x"
        case service = "10.10.10.x"

        var id: String { rawValue }
    }

    private var daemonPID: Int32 = 0
    private var ipcConnection: NWConnection?
    private var connectAttempts = 0
    private var interfaceMonitor: Timer?
    private var isRefreshingInterfaces = false
    private var knownInterfaceNames: Set<String> = []
    private var socketPath = "/tmp/dhcpeasy.sock"
    private let ipcQueue = DispatchQueue(label: "com.dhcpeasy.ipc")

    /// Per-connection framing state; only touched on `ipcQueue`.
    private final class FrameState { var buffer = LineBuffer() }
    private let maxLogs = 300
    private let supportDirectory: URL
    private let logExportDirectory: URL

    init() {
        let baseSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        supportDirectory = baseSupport.appendingPathComponent("DHCPEasy", isDirectory: true)
        logExportDirectory = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first ?? supportDirectory
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        socketPath = supportDirectory.appendingPathComponent("dhcp.sock").path

        loadConfig()
        refreshInterfacesSynchronously()
        syncPoolFromServerIP(logChange: false)
        runStartupChecks()
        startInterfaceMonitoring()
    }

    deinit {
        interfaceMonitor?.invalidate()
    }

    func refreshInterfaces(manual: Bool = true) {
        guard !isRefreshingInterfaces else { return }
        isRefreshingInterfaces = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let latest = InterfaceManager.listInterfaces()
            var linkStatuses: [String: (active: Bool, status: String)] = [:]
            for iface in latest {
                linkStatuses[iface.name] = InterfaceManager.interfaceLinkStatus(iface.name)
            }

            DispatchQueue.main.async {
                self?.applyInterfaceSnapshot(latest, linkStatuses: linkStatuses, manual: manual)
                self?.isRefreshingInterfaces = false
            }
        }
    }

    private func refreshInterfacesSynchronously() {
        let latest = InterfaceManager.listInterfaces()
        var linkStatuses: [String: (active: Bool, status: String)] = [:]
        for iface in latest {
            linkStatuses[iface.name] = InterfaceManager.interfaceLinkStatus(iface.name)
        }
        applyInterfaceSnapshot(latest, linkStatuses: linkStatuses, manual: false)
    }

    private func applyInterfaceSnapshot(
        _ latest: [InterfaceInfo],
        linkStatuses: [String: (active: Bool, status: String)],
        manual: Bool
    ) {
        let latestNames = Set(latest.map(\.name))
        let hadSnapshot = !knownInterfaceNames.isEmpty
        let added = hadSnapshot ? latestNames.subtracting(knownInterfaceNames) : []
        let removed = hadSnapshot ? knownInterfaceNames.subtracting(latestNames) : []

        interfaces = latest
        interfaceLinkStatuses = linkStatuses
        knownInterfaceNames = latestNames

        if !added.isEmpty {
            interfaceMonitorMessage = "发现新网卡：\(added.sorted().joined(separator: ", "))"
            addLog(interfaceMonitorMessage)
        } else if !removed.isEmpty {
            interfaceMonitorMessage = "网卡已移除：\(removed.sorted().joined(separator: ", "))"
            addLog(interfaceMonitorMessage)
        } else if manual {
            interfaceMonitorMessage = "网卡列表已刷新"
        }

        let canChangeSelection = status == .stopped || status == .error
        if let first = interfaces.first, canChangeSelection,
           config.interfaceName.isEmpty || !interfaces.contains(where: { $0.name == config.interfaceName }) {
            config.interfaceName = first.name
        }
        if config.internetInterface.isEmpty {
            config.internetInterface = InterfaceManager.defaultRouteInterface() ?? "en0"
        }
        fillFromSelectedInterfaceIfUseful()
        runStartupChecks()
    }

    func selectedInterface() -> InterfaceInfo? {
        interfaces.first { $0.name == config.interfaceName }
    }

    func selectedInterfaceLinkStatus() -> (active: Bool, status: String) {
        guard !config.interfaceName.isEmpty else { return (false, "未选择") }
        return interfaceLinkStatuses[config.interfaceName] ?? (false, "检测中")
    }

    private func startInterfaceMonitoring() {
        interfaceMonitor?.invalidate()
        interfaceMonitor = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshInterfaces(manual: false)
        }
        interfaceMonitor?.tolerance = 0.5
    }

    func applyPreset(_ preset: NetworkPreset) {
        selectedPreset = preset
        switch preset {
        case .lab:
            config.serverIP = "1.1.1.1"
        case .rack:
            config.serverIP = "192.168.2.1"
        case .service:
            config.serverIP = "10.10.10.1"
        }
        config.subnetMask = "255.255.255.0"
        config.gateway = config.serverIP
        syncPoolFromServerIP()
        runStartupChecks()
    }

    func fillFromSelectedInterfaceIfUseful() {
        guard status == .stopped || status == .error else { return }
        guard let iface = interfaces.first(where: { $0.name == config.interfaceName }) else { return }
        if let mask = iface.netmask, !mask.isEmpty {
            config.subnetMask = mask
        }
    }

    func syncPoolFromServerIP(logChange: Bool = true) {
        guard let server = Self.ipToUInt32(config.serverIP),
              let mask = Self.ipToUInt32(config.subnetMask) else { return }

        let network = server & mask
        let broadcast = network | ~mask
        guard broadcast > network + 2 else { return }

        let firstHost = network + 1
        let lastHost = broadcast - 1
        let preferredStart = min(max(network + 100, firstHost), lastHost)
        let preferredEnd = min(max(network + 200, preferredStart), lastHost)
        let range = Self.rangeExcludingServer(start: preferredStart, end: preferredEnd, server: server)
            ?? Self.rangeExcludingServer(start: firstHost, end: lastHost, server: server)
        guard let selected = range else { return }

        config.poolStart = Self.uint32ToIP(selected.start)
        config.poolEnd = Self.uint32ToIP(selected.end)
        if config.provideGateway || config.shareInternet {
            config.gateway = config.serverIP
        }
        saveConfig()
        if logChange {
            addLog("地址池已自动调整为 \(config.poolStart) - \(config.poolEnd)")
        }
    }

    func startOneClick() {
        guard status == .stopped || status == .error else { return }
        refreshInterfaces()
        let checks = runStartupChecks()
        if checks.contains(where: { $0.level == .error }) {
            status = .error
            addLog("启动被阻止：请先处理红色检查项")
            return
        }

        saveConfig()
        status = .preparing
        leases.removeAll()
        privilegeMessage = "正在请求管理员授权，用于设置网卡 IP、释放 67 端口并启动 DHCP 服务。"
        addLog("请求管理员授权：准备网卡并启动 DHCP")

        let command = privilegedStartCommand()
        let source = "do shell script \"\(Self.escapeAppleScript(command))\" with administrator privileges"

        DispatchQueue.global().async { [weak self] in
            let script = NSAppleScript(source: source)
            var error: NSDictionary?
            let result = script?.executeAndReturnError(&error)

            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    let number = error[NSAppleScript.errorNumber] as? Int ?? 0
                    let message = error[NSAppleScript.errorMessage] as? String ?? "未知错误"
                    self.status = .stopped
                    self.privilegeMessage = number == -128 ? "用户取消了管理员授权。" : "管理员命令失败：\(message)"
                    self.addLog(self.privilegeMessage)
                    return
                }

                let output = result?.stringValue ?? ""
                self.handlePrivilegedOutput(output)
                self.status = .starting
                self.tryConnect(retriesLeft: 10)
            }
        }
    }

    /// Stop = shut the root daemon down completely (it also cleans NAT/pf state).
    /// Keeping an idle daemon around would leak a root process on every restart,
    /// because starting always launches a fresh daemon with the new config.
    func stopServer() {
        connectAttempts = 0
        shutdownDaemon()
        addLog("DHCP 服务已停止，后台进程已退出")
    }

    func shutdownDaemon() {
        if let conn = ipcConnection, let data = IPCMessage.shutdownDaemon.toJSON()?.data(using: .utf8) {
            // Wait (briefly) for the bytes to actually leave before tearing the connection down.
            let sent = DispatchSemaphore(value: 0)
            conn.send(content: data, completion: .contentProcessed { _ in sent.signal() })
            _ = sent.wait(timeout: .now() + 0.5)
        }
        disconnectFromDaemon()
        leases.removeAll()
        status = .stopped
        daemonPID = 0
    }

    func releaseLease(_ lease: Lease) {
        leases.removeAll { $0.macAddress == lease.macAddress }
        sendToDaemon(.releaseLease(lease.macAddress))
        addLog("手动释放租约：\(lease.ipAddress) \(lease.macAddress)")
    }

    func exportLogs() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let file = logExportDirectory.appendingPathComponent("DHCPEasy-log-\(formatter.string(from: Date())).txt")
        let lineFormatter = DateFormatter()
        lineFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let body = logs.map { "[\(lineFormatter.string(from: $0.timestamp))] \($0.message)" }.joined(separator: "\n")
        do {
            try body.write(to: file, atomically: true, encoding: .utf8)
            addLog("日志已导出：\(file.path)")
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch {
            addLog("日志导出失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    func runStartupChecks() -> [StartupCheck] {
        let checks = Self.buildStartupChecks(
            config: config,
            linkStatus: interfaceLinkStatuses[config.interfaceName]
        )
        startupChecks = checks
        return checks
    }

    private func privilegedStartCommand() -> String {
        let binaryPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let leasePath = supportDirectory.appendingPathComponent("leases.json").path
        let logPath = supportDirectory.appendingPathComponent("daemon.log").path
        let pidPath = supportDirectory.appendingPathComponent("daemon.pid").path
        let gatewayForClients = config.shareInternet ? config.serverIP : (config.provideGateway ? config.gateway : "")
        let daemonArgs = [
            binaryPath,
            "--server-mode",
            "--socket", socketPath,
            "--interface", config.interfaceName,
            "--pool-start", config.poolStart,
            "--pool-end", config.poolEnd,
            "--subnet", config.subnetMask,
            "--gateway", gatewayForClients,
            "--dns", config.dns,
            "--lease-time", "\(config.leaseTime)",
            "--server-ip", config.serverIP,
            "--lease-file", leasePath,
            "--owner-uid", "\(getuid())"
        ] + (config.shareInternet ? ["--share-internet", "--internet-interface", config.internetInterface] : [])

        let daemonCommand = daemonArgs.map(Self.shellQuote).joined(separator: " ")
        let ipCommand: String
        if let portName = InterfaceManager.hardwarePortName(for: config.interfaceName) {
            ipCommand = """
            if /usr/sbin/networksetup -setmanual \(Self.shellQuote(portName)) \(Self.shellQuote(config.serverIP)) \(Self.shellQuote(config.subnetMask)) 0.0.0.0; then
              /sbin/ifconfig \(Self.shellQuote(config.interfaceName)) up
            else
              /sbin/ifconfig \(Self.shellQuote(config.interfaceName)) inet \(Self.shellQuote(config.serverIP)) netmask \(Self.shellQuote(config.subnetMask)) up
            fi
            /sbin/route -n delete default -ifscope \(Self.shellQuote(config.interfaceName)) >/dev/null 2>&1 || true
            """
        } else {
            ipCommand = "/sbin/ifconfig \(Self.shellQuote(config.interfaceName)) inet \(Self.shellQuote(config.serverIP)) netmask \(Self.shellQuote(config.subnetMask)) up"
        }

        let pidFile = Self.shellQuote(pidPath)
        let logFile = Self.shellQuote(logPath)
        return """
        set -e
        mkdir -p \(Self.shellQuote(supportDirectory.path))
        if [ -f \(pidFile) ]; then
          oldpid=$(/bin/cat \(pidFile) 2>/dev/null || true)
          if [ -n "$oldpid" ] && /bin/ps -p "$oldpid" -o command= 2>/dev/null | /usr/bin/grep -q -- '--server-mode'; then
            /bin/kill "$oldpid" >/dev/null 2>&1 || true
            echo STALE_DAEMON:$oldpid
          fi
          /bin/rm -f \(pidFile)
        fi
        \(ipCommand)
        echo READY_IP
        /bin/launchctl unload /System/Library/LaunchDaemons/bootps.plist >/dev/null 2>&1 || true
        /bin/launchctl unload /System/Library/LaunchDaemons/com.apple.bootpd.plist >/dev/null 2>&1 || true
        for pid in $(/usr/sbin/lsof -ti udp:67 2>/dev/null); do /bin/kill -9 $pid >/dev/null 2>&1 || true; done
        /bin/sleep 1
        if /usr/sbin/lsof -ti udp:67 >/dev/null 2>&1; then
          echo PORT_BUSY
          exit 2
        fi
        echo PORT_READY
        if [ -f \(logFile) ] && [ $(/usr/bin/stat -f%z \(logFile)) -gt 5242880 ]; then
          /bin/mv -f \(logFile) \(logFile).1
        fi
        \(daemonCommand) >> \(logFile) 2>&1 &
        echo $! > \(pidFile)
        echo PID:$!
        """
    }

    private func handlePrivilegedOutput(_ output: String) {
        for line in output.components(separatedBy: "\n").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !line.isEmpty {
            if line == "READY_IP" {
                addLog("网卡地址已准备：\(config.interfaceName) = \(config.serverIP)")
            } else if line == "PORT_READY" {
                addLog("UDP 67 端口已可用")
            } else if line == "PORT_BUSY" {
                addLog("UDP 67 端口仍被占用")
            } else if line.hasPrefix("STALE_DAEMON:") {
                addLog("已结束上次遗留的后台进程，PID \(line.dropFirst(13))")
            } else if line.hasPrefix("PID:"), let pid = Int32(line.dropFirst(4)) {
                daemonPID = pid
                addLog("后台 DHCP 进程已启动，PID \(pid)")
            } else {
                addLog(line)
            }
        }
    }

    private func tryConnect(retriesLeft: Int) {
        guard status == .starting else { return }
        connectToDaemon { [weak self] success in
            guard let self else { return }
            if success {
                self.connectAttempts = 0
                self.privilegeMessage = "已连接到后台服务。停止服务和释放租约不需要再次输入密码。"
                return
            }
            if retriesLeft > 0 {
                self.connectAttempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.tryConnect(retriesLeft: retriesLeft - 1)
                }
            } else {
                self.status = .error
                self.addLog("后台服务未及时响应，请检查日志或 67 端口占用")
            }
        }
    }

    private func connectToDaemon(completion: @escaping (Bool) -> Void) {
        disconnectFromDaemon()
        let conn = NWConnection(to: .unix(path: socketPath), using: .tcp)
        var completed = false
        conn.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                guard !completed else { return }
                switch state {
                case .ready:
                    completed = true
                    self?.status = .running
                    self?.addLog("已连接 DHCP 后台服务")
                    self?.startReceiving()
                    completion(true)
                case .failed, .cancelled:
                    completed = true
                    completion(false)
                default:
                    break
                }
            }
        }
        ipcConnection = conn
        conn.start(queue: ipcQueue)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if !completed {
                completed = true
                conn.cancel()
                completion(false)
            }
        }
    }

    private func disconnectFromDaemon() {
        ipcConnection?.cancel()
        ipcConnection = nil
    }

    private func startReceiving() {
        guard let conn = ipcConnection else { return }
        receiveNext(conn)
    }

    /// Runs on `ipcQueue`. Messages are newline-delimited JSON and may be split
    /// across (or packed into) arbitrary chunks, so they go through a LineBuffer.
    private func receiveNext(_ conn: NWConnection, frames: FrameState = FrameState()) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let messages = frames.buffer.append(data).compactMap(IPCMessage.parse)
                if !messages.isEmpty {
                    DispatchQueue.main.async {
                        messages.forEach(self.handleIPCMessage)
                    }
                }
            }
            if error != nil || isComplete {
                DispatchQueue.main.async {
                    // Only report if this is still the active connection (not a deliberate stop).
                    guard self.ipcConnection === conn else { return }
                    self.addLog("后台连接断开" + (error.map { "：\($0.localizedDescription)" } ?? ""))
                    self.ipcConnection = nil
                    if self.status == .running || self.status == .starting { self.status = .stopped }
                }
                return
            }
            self.receiveNext(conn, frames: frames)
        }
    }

    private func sendToDaemon(_ msg: IPCMessage) {
        guard let json = msg.toJSON(), let data = json.data(using: .utf8) else { return }
        ipcConnection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func handleIPCMessage(_ msg: IPCMessage) {
        switch msg {
        case .leaseAdd(let lease):
            if let idx = leases.firstIndex(where: { $0.macAddress == lease.macAddress }) {
                leases[idx] = lease
            } else {
                leases.append(lease)
            }
            leases.sort { (IPv4.parse($0.ipAddress) ?? 0) < (IPv4.parse($1.ipAddress) ?? 0) }
        case .leaseExpired(let mac), .leaseRelease(let mac):
            leases.removeAll { $0.macAddress == mac }
        case .log(let message):
            addLog(message)
        case .serverStarted:
            status = .running
        case .serverStopped:
            status = .stopped
            daemonPID = 0
            leases.removeAll()
        case .serverError(let message):
            status = .error
            addLog("错误：\(message)")
        default:
            break
        }
    }

    private func addLog(_ message: String) {
        logs.append(LogEntry(timestamp: Date(), message: message))
        if logs.count > maxLogs {
            logs.removeFirst(logs.count - maxLogs)
        }
    }

    private func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: "serverConfig")
        }
    }

    private func loadConfig() {
        guard let data = UserDefaults.standard.data(forKey: "serverConfig"),
              let saved = try? JSONDecoder().decode(ServerConfig.self, from: data) else { return }
        config = saved
    }

    private static func buildStartupChecks(
        config: ServerConfig,
        linkStatus: (active: Bool, status: String)?
    ) -> [StartupCheck] {
        var checks: [StartupCheck] = []
        if config.interfaceName.isEmpty {
            checks.append(StartupCheck(level: .error, title: "网卡", detail: "请选择用于发放 DHCP 的网卡。"))
        } else {
            let link = linkStatus ?? (false, "检测中")
            checks.append(StartupCheck(level: link.active ? .ok : .warning, title: "网线状态", detail: link.active ? "已连接，\(link.status)" : "未检测到物理连接"))
        }

        if !sameSubnet(ip: config.serverIP, other: config.poolStart, mask: config.subnetMask) ||
            !sameSubnet(ip: config.serverIP, other: config.poolEnd, mask: config.subnetMask) {
            checks.append(StartupCheck(level: .error, title: "地址池", detail: "起止地址必须与服务地址在同一网段。"))
        } else if ipInRange(config.serverIP, config.poolStart, config.poolEnd) {
            checks.append(StartupCheck(level: .error, title: "地址池", detail: "地址池不能包含服务地址 \(config.serverIP)。"))
        } else if (ipToUInt32(config.poolStart) ?? 1) > (ipToUInt32(config.poolEnd) ?? 0) {
            checks.append(StartupCheck(level: .error, title: "地址池", detail: "起始地址必须小于结束地址。"))
        } else {
            checks.append(StartupCheck(level: .ok, title: "地址池", detail: "\(config.poolStart) - \(config.poolEnd)"))
        }

        if config.shareInternet {
            if config.internetInterface.isEmpty {
                checks.append(StartupCheck(level: .error, title: "共享上网", detail: "请选择上联网卡。"))
            } else if config.internetInterface == config.interfaceName {
                checks.append(StartupCheck(level: .error, title: "共享上网", detail: "发放 DHCP 的网卡不能同时作为上联网卡。"))
            } else {
                checks.append(StartupCheck(level: .ok, title: "共享上网", detail: "\(config.interfaceName) -> \(config.internetInterface)"))
            }
        }

        if config.leaseTime < 60 {
            checks.append(StartupCheck(level: .warning, title: "租约时间", detail: "租约时间较短。"))
        } else {
            checks.append(StartupCheck(level: .ok, title: "租约时间", detail: "\(config.leaseTime) 秒"))
        }
        return checks
    }

    private static func sameSubnet(ip: String, other: String, mask: String) -> Bool {
        guard let a = ipToUInt32(ip), let b = ipToUInt32(other), let m = ipToUInt32(mask) else { return false }
        return (a & m) == (b & m)
    }

    private static func ipInRange(_ ip: String, _ start: String, _ end: String) -> Bool {
        guard let value = ipToUInt32(ip), let s = ipToUInt32(start), let e = ipToUInt32(end) else { return false }
        return s <= value && value <= e
    }

    private static func rangeExcludingServer(start: UInt32, end: UInt32, server: UInt32) -> (start: UInt32, end: UInt32)? {
        guard start <= end else { return nil }
        guard start <= server && server <= end else { return (start, end) }
        let lower: (start: UInt32, end: UInt32)? = server > start ? (start, server - 1) : nil
        let upper: (start: UInt32, end: UInt32)? = server < end ? (server + 1, end) : nil
        let lowerCount = lower.map { $0.end - $0.start + 1 } ?? 0
        let upperCount = upper.map { $0.end - $0.start + 1 } ?? 0
        return upperCount >= lowerCount ? (upper ?? lower) : (lower ?? upper)
    }

    static func ipToUInt32(_ ip: String) -> UInt32? { IPv4.parse(ip) }

    static func uint32ToIP(_ value: UInt32) -> String { IPv4.format(value) }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func escapeAppleScript(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
