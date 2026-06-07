import Foundation
import Darwin

// MARK: - DHCP Server Daemon (runs with root privileges)
class DHCPServerDaemon {
    private var config: ServerConfig
    private let leaseStore: LeaseStore
    private let socketPath: String
    private let leaseFileURL: URL?
    private var dhcpSocket: Int32 = -1
    private var dhcpSendSocket: Int32 = -1
    private var ipcSocket: Int32 = -1
    private var ipcClient: Int32 = -1
    private var isDaemonAlive = true   // IPC accept loop runs while true
    private var isDHCPrunning = false  // DHCP service active
    private var timer: DispatchSourceTimer?
    private var packetCount = 0
    private var errorCount = 0

    private func diagLog(_ msg: String) {
        let ts = Date().timeIntervalSince1970
        fputs("[\(ts)] \(msg)\n", stderr)
        fflush(stderr)
        sendIPC(.log(msg))
    }

    init(config: ServerConfig, socketPath: String, leaseFile: String? = nil) {
        self.config = config
        self.socketPath = socketPath
        self.leaseFileURL = leaseFile.map { URL(fileURLWithPath: $0) }
        self.leaseStore = LeaseStore(poolStart: config.poolStart, poolEnd: config.poolEnd)
        if let leaseFileURL {
            self.leaseStore.loadPersistedLeases(from: leaseFileURL)
        }
    }

    func start() {
        setupIPCSocket()
        startDHCPService()
        dispatchMain()
    }

    // MARK: - DHCP Service Start / Stop

    private func startDHCPService() {
        if isDHCPrunning { return }
        cleanupNAT(log: false)

        guard setupDHCPSocket() else {
            sendIPC(.serverError("Failed to bind UDP port 67"))
            diagLog("ERROR: Could not bind port 67")
            return
        }
        isDHCPrunning = true

        // NAT / Internet Sharing setup (daemon runs as root — no password needed)
        setupNAT()

        // Lease expiration timer
        timer = DispatchSource.makeTimerSource(queue: .global())
        timer?.schedule(deadline: .now(), repeating: 5.0)
        timer?.setEventHandler { [weak self] in
            self?.checkExpiredLeases()
        }
        timer?.resume()

        // UDP receive thread
        let sock = dhcpSocket
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            while self.isDHCPrunning && self.dhcpSocket >= 0 {
                let n = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(sock, &buffer, buffer.count, 0, $0, &addrLen)
                    }
                }
                if n > 0 {
                    self.processDHCPData(Data(bytes: buffer, count: n))
                } else if n == 0 {
                    continue
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { usleep(20000); continue }
                    if errno == EINTR { continue }
                    if !self.isDHCPrunning { break }
                    diagLog("UDP recv error: \(String(cString: strerror(errno)))")
                    break
                }
            }
        }

        sendIPC(.serverStarted)
        // Push all active leases so the GUI is always in sync
        for lease in leaseStore.getAllLeases() {
            sendIPC(.leaseAdd(lease))
        }
        diagLog("DHCP server active on \(config.interfaceName)")

        if let leaseFileURL {
            leaseStore.savePersistedLeases(to: leaseFileURL)
        }
    }

    private func stopDHCPService() {
        isDHCPrunning = false
        timer?.cancel()
        timer = nil
        if dhcpSocket >= 0 { close(dhcpSocket); dhcpSocket = -1 }
        if dhcpSendSocket >= 0 { close(dhcpSendSocket); dhcpSendSocket = -1 }

        // Always flush our pf anchor. This also clears stale rules from older runs.
        cleanupNAT()
        diagLog("DHCP service stopped")
    }

    func fullShutdown() {
        stopDHCPService()
        isDaemonAlive = false
        sendIPC(.serverStopped)
        if ipcClient >= 0 { close(ipcClient); ipcClient = -1 }
        if ipcSocket >= 0 { close(ipcSocket); unlink(socketPath); ipcSocket = -1 }
        diagLog("--- DHCP Server Daemon exiting ---")
        exit(0)
    }

    // MARK: - NAT (pf) helpers — daemon runs as root, no password needed

    private func cidrFor(ip: String, mask: String) -> String? {
        let p1 = ip.split(separator: ".").compactMap { UInt8($0) }
        let p2 = mask.split(separator: ".").compactMap { UInt8($0) }
        guard p1.count == 4, p2.count == 4 else { return nil }
        let ipU32 = (UInt32(p1[0]) << 24) | (UInt32(p1[1]) << 16) | (UInt32(p1[2]) << 8) | UInt32(p1[3])
        let maskU32 = (UInt32(p2[0]) << 24) | (UInt32(p2[1]) << 16) | (UInt32(p2[2]) << 8) | UInt32(p2[3])
        let network = ipU32 & maskU32
        let prefix = maskU32.nonzeroBitCount
        return "\((network >> 24) & 0xFF).\((network >> 16) & 0xFF).\((network >> 8) & 0xFF).\(network & 0xFF)/\(prefix)"
    }

    @discardableResult
    private func shell(_ cmd: String, _ args: String...) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: cmd)
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
        } catch {
            return (127, error.localizedDescription)
        }
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (task.terminationStatus, output)
    }

    private func setupNAT() {
        guard config.shareInternet, !config.internetInterface.isEmpty,
              let subnet = cidrFor(ip: config.serverIP, mask: config.subnetMask) else { return }

        let pfConf = "nat on \(config.internetInterface) inet from \(subnet) to any -> (\(config.internetInterface))\n"

        let pfFile = "/tmp/dhcpserver-nat.conf"
        do {
            try pfConf.write(toFile: pfFile, atomically: true, encoding: .utf8)
        } catch {
            diagLog("NAT ERROR: cannot write \(pfFile): \(error.localizedDescription)")
            return
        }

        let sysctl = shell("/usr/sbin/sysctl", "-w", "net.inet.ip.forwarding=1")
        if sysctl.status != 0 {
            diagLog("NAT ERROR: enable forwarding failed: \(sysctl.output)")
            return
        }

        _ = shell("/sbin/pfctl", "-a", "com.apple/dhcpserver", "-F", "all")

        let load = shell("/sbin/pfctl", "-a", "com.apple/dhcpserver", "-f", pfFile)
        if load.status != 0 {
            diagLog("NAT ERROR: pf rule load failed: \(load.output)")
            return
        }

        let enable = shell("/sbin/pfctl", "-e")
        if enable.status != 0 && !enable.output.lowercased().contains("already enabled") {
            diagLog("NAT ERROR: pf enable failed: \(enable.output)")
            return
        }

        let loadedNat = shell("/sbin/pfctl", "-a", "com.apple/dhcpserver", "-s", "nat")
        diagLog("NAT enabled: \(subnet) via \(config.internetInterface) from \(config.interfaceName)")
        if !loadedNat.output.isEmpty {
            diagLog("NAT rule: \(loadedNat.output.replacingOccurrences(of: "\n", with: " | "))")
        }
    }

    private func cleanupNAT(log: Bool = true) {
        _ = shell("/sbin/pfctl", "-a", "com.apple/dhcpserver", "-F", "all")
        if log {
            diagLog("NAT rules removed")
        }
    }

    // MARK: - DHCP Socket

    private func setupDHCPSocket() -> Bool {
        let ifaceIdx = UInt32(if_nametoindex(config.interfaceName))
        guard ifaceIdx > 0 else {
            diagLog("Interface \(config.interfaceName) not found")
            return false
        }

        dhcpSocket = socket(AF_INET, SOCK_DGRAM, 0)
        guard dhcpSocket >= 0 else {
            diagLog("socket() failed: \(String(cString: strerror(errno)))")
            return false
        }

        var reuse: Int32 = 1
        setsockopt(dhcpSocket, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(dhcpSocket, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var broadcast: Int32 = 1
        setsockopt(dhcpSocket, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))

        var boundIface = ifaceIdx
        setsockopt(dhcpSocket, IPPROTO_IP, IP_BOUND_IF, &boundIface, socklen_t(MemoryLayout<UInt32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = DHCPPacket.serverPort.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        var bindOK = false
        for attempt in 1...4 {
            let bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(dhcpSocket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult >= 0 { bindOK = true; break }
            let err = String(cString: strerror(errno))
            diagLog("bind() attempt \(attempt) failed: \(err)")
            if attempt < 4 { usleep(500_000) }
        }

        guard bindOK else {
            let err = String(cString: strerror(errno))
            diagLog("bind() failed after 4 attempts: \(err)")
            close(dhcpSocket); dhcpSocket = -1; return false
        }

        diagLog("DHCP recv socket bound to 0.0.0.0:67, iface=\(config.interfaceName)(idx=\(ifaceIdx))")

        // Send socket bound to server IP
        dhcpSendSocket = socket(AF_INET, SOCK_DGRAM, 0)
        if dhcpSendSocket >= 0 {
            var bcast: Int32 = 1
            setsockopt(dhcpSendSocket, SOL_SOCKET, SO_BROADCAST, &bcast, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(dhcpSendSocket, SOL_SOCKET, SO_REUSEADDR, &bcast, socklen_t(MemoryLayout<Int32>.size))

            var sboundIface = ifaceIdx
            setsockopt(dhcpSendSocket, IPPROTO_IP, IP_BOUND_IF, &sboundIface, socklen_t(MemoryLayout<UInt32>.size))

            let ipBytes = DHCPPacket.ipToBytes(config.serverIP)
            let ipU32 = UInt32(ipBytes[0]) << 24 | UInt32(ipBytes[1]) << 16 |
                        UInt32(ipBytes[2]) << 8 | UInt32(ipBytes[3])
            var saddr = sockaddr_in()
            saddr.sin_family = sa_family_t(AF_INET)
            saddr.sin_port = DHCPPacket.serverPort.bigEndian
            saddr.sin_addr.s_addr = ipU32.bigEndian

            let _bind = withUnsafePointer(to: &saddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(dhcpSendSocket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if _bind >= 0 {
                diagLog("DHCP send socket bound to \(config.serverIP):67 (iface idx=\(ifaceIdx))")
            } else {
                diagLog("send socket bind failed: \(String(cString: strerror(errno))) — using recv socket for send")
                close(dhcpSendSocket); dhcpSendSocket = -1
            }
        }

        var flags = fcntl(dhcpSocket, F_GETFL, 0)
        flags |= O_NONBLOCK
        _ = fcntl(dhcpSocket, F_SETFL, flags)

        return true
    }

    // MARK: - DHCP Packet Handling

    private func processDHCPData(_ data: Data) {
        guard let packet = DHCPPacket.parse(from: data) else {
            diagLog("Bad DHCP packet (\(data.count) bytes)")
            return
        }

        guard let msgType = packet.dhcpMessageType else { return }
        let mac = packet.macString
        packetCount += 1

        let typeName = [1: "DISCOVER", 2: "OFFER", 3: "REQUEST", 5: "ACK", 6: "NAK", 7: "RELEASE"][msgType] ?? "UNKNOWN"
        diagLog("[pkt #\(packetCount)] DHCP\(typeName) from \(mac)")
        fflush(stderr)

        switch msgType {
        case 1: handleDiscover(packet: packet, mac: mac)
        case 3: handleRequest(packet: packet, mac: mac)
        case 7: handleRelease(mac: mac)
        default: break
        }
    }

    private func handleDiscover(packet: DHCPPacket, mac: String) {
        let hostname = packet.hostname ?? "unknown"
        diagLog("DHCPDISCOVER from \(mac) (\(hostname))")

        guard let offeredIP = leaseStore.allocateIP(
            for: mac, hostname: hostname, leaseTime: config.leaseTime
        ) else {
            diagLog("No IP available for \(mac)")
            return
        }

        var response = DHCPPacket()
        response.op = 2
        response.xid = packet.xid
        response.flags = packet.flags
        response.ciaddr = [0, 0, 0, 0]
        response.yiaddr = DHCPPacket.ipToBytes(offeredIP)
        response.siaddr = DHCPPacket.ipToBytes(config.serverIP)
        response.chaddr = packet.chaddr
        response.giaddr = packet.giaddr

        response.options.append((53, [2]))
        response.options.append((1, DHCPPacket.ipToBytes(config.subnetMask)))
        if !config.gateway.isEmpty {
            response.options.append((3, DHCPPacket.ipToBytes(config.gateway)))
        }
        response.options.append((6, DHCPPacket.ipToBytes(config.dns)))
        response.options.append((51, leaseTimeBytes))
        response.options.append((54, DHCPPacket.ipToBytes(config.serverIP)))

        sendDHCPResponse(response)
        diagLog("DHCPOFFER \(offeredIP) to \(mac)")

        if let lease = leaseStore.getLease(for: mac) {
            sendIPC(.leaseAdd(lease))
        }
        persistLeases()
    }

    private func handleRequest(packet: DHCPPacket, mac: String) {
        let hostname = packet.hostname ?? "unknown"

        let requestedIP: String
        if let ip = packet.requestedIP {
            requestedIP = ip
        } else {
            requestedIP = DHCPPacket.bytesToIP(packet.ciaddr)
        }

        diagLog("DHCPREQUEST for \(requestedIP) from \(mac)")

        if let serverID = packet.optionValue(54) {
            let sid = DHCPPacket.bytesToIP(serverID)
            if sid != config.serverIP && sid != "0.0.0.0" {
                diagLog("DHCPREQUEST for different server (\(sid)), ignoring")
                return
            }
        }

        let isSpecificRequest = packet.requestedIP != nil
        if isSpecificRequest && !leaseStore.isIPInPool(requestedIP) {
            diagLog("DHCPREQUEST for \(requestedIP) outside pool — sending NAK")
            sendDHCPNAK(packet: packet, reason: "requested IP \(requestedIP) not in pool")
            return
        }

        let assignedIP: String?
        if isSpecificRequest {
            assignedIP = leaseStore.allocateSpecificIP(
                requestedIP, for: mac, hostname: hostname, leaseTime: config.leaseTime
            )
        } else {
            assignedIP = leaseStore.allocateIP(
                for: mac, hostname: hostname, leaseTime: config.leaseTime
            )
        }

        guard let assignedIP else {
            sendDHCPNAK(packet: packet, reason: "requested IP taken or no IPs available")
            return
        }

        var response = DHCPPacket()
        response.op = 2
        response.xid = packet.xid
        response.flags = packet.flags
        response.ciaddr = [0, 0, 0, 0]
        response.yiaddr = DHCPPacket.ipToBytes(assignedIP)
        response.siaddr = DHCPPacket.ipToBytes(config.serverIP)
        response.chaddr = packet.chaddr
        response.giaddr = packet.giaddr

        response.options.append((53, [5]))
        response.options.append((1, DHCPPacket.ipToBytes(config.subnetMask)))
        if !config.gateway.isEmpty {
            response.options.append((3, DHCPPacket.ipToBytes(config.gateway)))
        }
        response.options.append((6, DHCPPacket.ipToBytes(config.dns)))
        response.options.append((51, leaseTimeBytes))
        response.options.append((54, DHCPPacket.ipToBytes(config.serverIP)))

        sendDHCPResponse(response)
        diagLog("DHCPACK \(assignedIP) to \(mac)")

        if let lease = leaseStore.getLease(for: mac) {
            sendIPC(.leaseAdd(lease))
        }
        persistLeases()
    }

    private func sendDHCPNAK(packet: DHCPPacket, reason: String) {
        var nak = DHCPPacket()
        nak.op = 2
        nak.xid = packet.xid
        nak.flags = packet.flags
        nak.chaddr = packet.chaddr
        nak.giaddr = packet.giaddr
        nak.options.append((53, [6]))
        nak.options.append((54, DHCPPacket.ipToBytes(config.serverIP)))
        sendDHCPResponse(nak)
        diagLog("DHCPNAK to \(packet.macString) - \(reason)")
    }

    private func handleRelease(mac: String) {
        diagLog("DHCPRELEASE from \(mac)")
        leaseStore.releaseIP(for: mac)
        sendIPC(.leaseRelease(mac))
        persistLeases()
    }

    private func sendDHCPResponse(_ packet: DHCPPacket) {
        let data = packet.serialize()
        var destAddr = sockaddr_in()
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = DHCPPacket.clientPort.bigEndian

        let ciaddr = packet.ciaddr
        let giaddr = packet.giaddr
        let isUnicast = (ciaddr[0] != 0 || ciaddr[1] != 0 || ciaddr[2] != 0 || ciaddr[3] != 0) &&
                        (giaddr[0] == 0 && giaddr[1] == 0 && giaddr[2] == 0 && giaddr[3] == 0)

        if isUnicast {
            destAddr.sin_addr.s_addr = (UInt32(ciaddr[0]) << 24 | UInt32(ciaddr[1]) << 16 |
                                        UInt32(ciaddr[2]) << 8 | UInt32(ciaddr[3])).bigEndian
        } else {
            destAddr.sin_addr.s_addr = UInt32(0xFFFFFFFF).bigEndian
        }

        let sock = (dhcpSendSocket >= 0) ? dhcpSendSocket : dhcpSocket
        let sent = data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) -> Int in
            withUnsafePointer(to: &destAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { destPtr in
                    sendto(sock, ptr.baseAddress, data.count, 0,
                           destPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        if sent < 0 {
            diagLog("sendto() failed: \(String(cString: strerror(errno)))")
        }
        fflush(stderr)
    }

    private var leaseTimeBytes: [UInt8] {
        let t = UInt32(config.leaseTime).bigEndian
        return [UInt8((t >> 24) & 0xFF), UInt8((t >> 16) & 0xFF),
                UInt8((t >> 8) & 0xFF), UInt8(t & 0xFF)]
    }

    private func checkExpiredLeases() {
        let expired = leaseStore.getExpiredLeases()
        for lease in expired {
            leaseStore.releaseIP(for: lease.macAddress)
            sendIPC(.leaseExpired(lease.macAddress))
            diagLog("Lease expired: \(lease.ipAddress) (\(lease.macAddress))")
        }
        if !expired.isEmpty { persistLeases() }
        diagLog("alive [pkts:\(packetCount) errs:\(errorCount) leases:\(leaseStore.getAllLeases().count)]")
    }

    // MARK: - IPC Socket

    private func setupIPCSocket() {
        unlink(socketPath)
        ipcSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard ipcSocket >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        socketPath.withCString { _ = strcpy(&addr.sun_path.0, $0) }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(ipcSocket, $0, addrLen)
            }
        }
        guard bindResult >= 0 else {
            close(ipcSocket); ipcSocket = -1; return
        }

        socketPath.withCString { _ = chmod($0, 0o666) }
        listen(ipcSocket, 1)

        // Continuous accept loop — survives GUI disconnect/reconnect
        DispatchQueue.global().async { [weak self] in
            guard let self = self else { return }
            while self.isDaemonAlive {
                self.ipcClient = accept(self.ipcSocket, nil, nil)
                guard self.ipcClient >= 0 else {
                    if self.isDaemonAlive { usleep(500_000) }
                    continue
                }
                var cflags = fcntl(self.ipcClient, F_GETFL, 0)
                cflags |= O_NONBLOCK
                _ = fcntl(self.ipcClient, F_SETFL, cflags)

                // Push full state to GUI on connect
                if self.isDHCPrunning {
                    self.sendIPC(.serverStarted)
                    for lease in self.leaseStore.getAllLeases() {
                        self.sendIPC(.leaseAdd(lease))
                    }
                }
                self.diagLog("status [pkts:\(self.packetCount) leases:\(self.leaseStore.getAllLeases().count) dhcp:\(self.isDHCPrunning)]")

                // Read control messages
                var buf = [UInt8](repeating: 0, count: 1024)
                while self.isDaemonAlive && self.ipcClient >= 0 {
                    let n = read(self.ipcClient, &buf, buf.count)
                    if n > 0 {
                        let data = Data(bytes: buf, count: n)
                        if let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           let msg = IPCMessage.parse(line) {
                            self.handleIPCMessage(msg)
                        }
                    } else if n == 0 {
                        break // client disconnected, back to accept
                    } else if errno != EAGAIN {
                        break
                    }
                    usleep(100_000)
                }
                if self.ipcClient >= 0 {
                    close(self.ipcClient)
                    self.ipcClient = -1
                }
            }
        }
    }

    private func handleIPCMessage(_ msg: IPCMessage) {
        switch msg {
        case .stopServer:
            stopDHCPService()
        case .shutdownDaemon:
            fullShutdown()
        case .releaseLease(let mac):
            diagLog("Manual release requested for \(mac)")
            leaseStore.releaseIP(for: mac)
            persistLeases()
            sendIPC(.leaseRelease(mac))
        default:
            break
        }
    }

    private func sendIPC(_ msg: IPCMessage) {
        guard let json = msg.toJSON(), let data = json.data(using: .utf8) else { return }
        if ipcClient >= 0 {
            _ = data.withUnsafeBytes { ptr in
                write(ipcClient, ptr.baseAddress, data.count)
            }
        }
    }

    private func persistLeases() {
        guard let leaseFileURL else { return }
        leaseStore.savePersistedLeases(to: leaseFileURL)
    }
}

// MARK: - Daemon entry point

private var gSignalSources: [DispatchSourceSignal] = []

private func installSignalHandlers(for daemon: DHCPServerDaemon) {
    for sig in [SIGTERM, SIGINT, SIGQUIT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        source.setEventHandler {
            daemon.fullShutdown()
        }
        source.resume()
        gSignalSources.append(source)
    }
}

func runDaemonMode(args: [String]) {
    var config = ServerConfig()
    var socketPath = "/tmp/dhcpserver.sock"
    var leaseFile: String?

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--socket": if i+1 < args.count { socketPath = args[i+1]; i += 1 }
        case "--interface": if i+1 < args.count { config.interfaceName = args[i+1]; i += 1 }
        case "--pool-start": if i+1 < args.count { config.poolStart = args[i+1]; i += 1 }
        case "--pool-end": if i+1 < args.count { config.poolEnd = args[i+1]; i += 1 }
        case "--subnet": if i+1 < args.count { config.subnetMask = args[i+1]; i += 1 }
        case "--gateway": if i+1 < args.count { config.gateway = args[i+1]; i += 1 }
        case "--dns": if i+1 < args.count { config.dns = args[i+1]; i += 1 }
        case "--lease-time": if i+1 < args.count { config.leaseTime = Int(args[i+1]) ?? 3600; i += 1 }
        case "--server-ip": if i+1 < args.count { config.serverIP = args[i+1]; i += 1 }
        case "--share-internet": config.shareInternet = true
        case "--internet-interface": if i+1 < args.count { config.internetInterface = args[i+1]; i += 1 }
        case "--lease-file": if i+1 < args.count { leaseFile = args[i+1]; i += 1 }
        default: break
        }
        i += 1
    }

    unlink(socketPath)

    let logPath = "/tmp/dhcpserver.log"
    freopen(logPath, "a", stderr)
    fputs("--- DHCP Server Daemon starting (pid \(getpid())) ---\n", stderr)
    fflush(stderr)

    let daemon = DHCPServerDaemon(config: config, socketPath: socketPath, leaseFile: leaseFile)
    installSignalHandlers(for: daemon)

    daemon.start()
}
