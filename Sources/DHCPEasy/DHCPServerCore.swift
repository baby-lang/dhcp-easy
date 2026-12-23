import Foundation
import Darwin
import DHCPEasyCore

// MARK: - DHCP Server Daemon (runs with root privileges)
//
// Threading model: every piece of mutable daemon state is confined to `queue`
// (a serial queue). Sockets are driven by DispatchSourceRead on that queue, so
// there is no polling and no data race between the DHCP, timer and IPC paths.
final class DHCPServerDaemon {
    private let config: ServerConfig
    private let leaseStore: LeaseStore
    private let socketPath: String
    private let ownerUID: uid_t?
    private let leaseFileURL: URL?

    let queue = DispatchQueue(label: "com.dhcpeasy.daemon")

    private var dhcpSocket: Int32 = -1
    private var dhcpSendSocket: Int32 = -1
    private var dhcpReadSource: DispatchSourceRead?

    private var ipcSocket: Int32 = -1
    private var ipcAcceptSource: DispatchSourceRead?
    private var ipcClient: Int32 = -1
    private var ipcClientSource: DispatchSourceRead?
    private var ipcLineBuffer = LineBuffer()

    private var isDHCPrunning = false
    private var timer: DispatchSourceTimer?
    private var packetCount = 0
    private var heartbeatTicks = 0

    // NAT state to restore on stop
    private static let pfAnchor = "com.apple/dhcpserver"
    private var pfToken: String?
    private var originalForwarding: String?

    init(config: ServerConfig, socketPath: String, ownerUID: uid_t?, leaseFile: String? = nil) {
        self.config = config
        self.socketPath = socketPath
        self.ownerUID = ownerUID
        self.leaseFileURL = leaseFile.map { URL(fileURLWithPath: $0) }
        self.leaseStore = LeaseStore(poolStart: config.poolStart, poolEnd: config.poolEnd)
        if let leaseFileURL {
            self.leaseStore.loadPersistedLeases(from: leaseFileURL)
        }
    }

    func start() {
        queue.async {
            self.setupIPCSocket()
            self.startDHCPService()
        }
        dispatchMain()
    }

    // MARK: - Logging

    private func fileLog(_ msg: String) {
        fputs("[\(Date().timeIntervalSince1970)] \(msg)\n", stderr)
        fflush(stderr)
    }

    /// Log to file and forward to the GUI.
    private func diagLog(_ msg: String) {
        fileLog(msg)
        sendIPC(.log(msg))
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

        setupNAT()

        // Lease expiration timer
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5.0, leeway: .seconds(1))
        t.setEventHandler { [weak self] in self?.checkExpiredLeases() }
        t.resume()
        timer = t

        // Event-driven UDP receive
        let fd = dhcpSocket
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.drainDHCPSocket() }
        src.setCancelHandler { close(fd) }
        src.resume()
        dhcpReadSource = src

        sendIPC(.serverStarted)
        for lease in leaseStore.getAllLeases() {
            sendIPC(.leaseAdd(lease))
        }
        diagLog("DHCP server active on \(config.interfaceName)")
        persistLeases()
    }

    private func stopDHCPService() {
        guard isDHCPrunning || dhcpSocket >= 0 else {
            cleanupNAT(log: false)
            return
        }
        isDHCPrunning = false
        timer?.cancel()
        timer = nil
        // The cancel handler closes the receive socket.
        dhcpReadSource?.cancel()
        dhcpReadSource = nil
        dhcpSocket = -1
        if dhcpSendSocket >= 0 { close(dhcpSendSocket); dhcpSendSocket = -1 }

        cleanupNAT()
        diagLog("DHCP service stopped")
    }

    /// Must be called on `queue`.
    func fullShutdown() {
        stopDHCPService()
        sendIPC(.serverStopped)
        dropIPCClient()
        ipcAcceptSource?.cancel()
        ipcAcceptSource = nil
        if ipcSocket >= 0 { unlink(socketPath); ipcSocket = -1 }
        fileLog("--- DHCP Server Daemon exiting ---")
        exit(0)
    }

    // MARK: - NAT (pf)

    private func cidrFor(ip: String, mask: String) -> String? {
        guard let ipU32 = IPv4.parse(ip), let maskU32 = IPv4.parse(mask) else { return nil }
        return "\(IPv4.format(ipU32 & maskU32))/\(maskU32.nonzeroBitCount)"
    }

    @discardableResult
    private func shell(_ cmd: String, _ args: [String], input: String? = nil) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: cmd)
        task.arguments = args
        let outPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = outPipe
        let inPipe = input.map { _ in Pipe() }
        if let inPipe { task.standardInput = inPipe }
        do {
            try task.run()
        } catch {
            return (127, error.localizedDescription)
        }
        if let inPipe, let input {
            inPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inPipe.fileHandleForWriting.close()
        }
        // Read before waiting so a chatty child can't block on a full pipe.
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (task.terminationStatus, output)
    }

    private func setupNAT() {
        guard config.shareInternet, !config.internetInterface.isEmpty,
              let subnet = cidrFor(ip: config.serverIP, mask: config.subnetMask) else { return }

        let pfConf = "nat on \(config.internetInterface) inet from \(subnet) to any -> (\(config.internetInterface))\n"

        let current = shell("/usr/sbin/sysctl", ["-n", "net.inet.ip.forwarding"])
        if current.status == 0 { originalForwarding = current.output }

        let sysctl = shell("/usr/sbin/sysctl", ["-w", "net.inet.ip.forwarding=1"])
        if sysctl.status != 0 {
            diagLog("NAT ERROR: enable forwarding failed: \(sysctl.output)")
            return
        }

        shell("/sbin/pfctl", ["-a", Self.pfAnchor, "-F", "all"])

        // Rules go through stdin — no world-writable temp file involved.
        let load = shell("/sbin/pfctl", ["-a", Self.pfAnchor, "-f", "-"], input: pfConf)
        if load.status != 0 {
            diagLog("NAT ERROR: pf rule load failed: \(load.output)")
            return
        }

        // -E takes a reference on pf; we release it with -X on stop so pf
        // goes back to its previous state instead of being left enabled.
        let enable = shell("/sbin/pfctl", ["-E"])
        if let range = enable.output.range(of: #"Token\s*:\s*(\d+)"#, options: .regularExpression) {
            pfToken = enable.output[range].components(separatedBy: ":").last?
                .trimmingCharacters(in: .whitespaces)
        } else if enable.status != 0 {
            diagLog("NAT ERROR: pf enable failed: \(enable.output)")
            return
        }

        let loadedNat = shell("/sbin/pfctl", ["-a", Self.pfAnchor, "-s", "nat"])
        diagLog("NAT enabled: \(subnet) via \(config.internetInterface) from \(config.interfaceName)")
        if !loadedNat.output.isEmpty {
            diagLog("NAT rule: \(loadedNat.output.replacingOccurrences(of: "\n", with: " | "))")
        }
    }

    private func cleanupNAT(log: Bool = true) {
        shell("/sbin/pfctl", ["-a", Self.pfAnchor, "-F", "all"])
        if let token = pfToken {
            shell("/sbin/pfctl", ["-X", token])
            pfToken = nil
        }
        if let original = originalForwarding {
            if original != "1" {
                shell("/usr/sbin/sysctl", ["-w", "net.inet.ip.forwarding=\(original)"])
            }
            originalForwarding = nil
        }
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

        var on: Int32 = 1
        let intLen = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(dhcpSocket, SOL_SOCKET, SO_REUSEADDR, &on, intLen)
        setsockopt(dhcpSocket, SOL_SOCKET, SO_REUSEPORT, &on, intLen)
        setsockopt(dhcpSocket, SOL_SOCKET, SO_BROADCAST, &on, intLen)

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
            diagLog("bind() attempt \(attempt) failed: \(String(cString: strerror(errno)))")
            if attempt < 4 { usleep(500_000) }
        }

        guard bindOK else {
            diagLog("bind() failed after 4 attempts")
            close(dhcpSocket); dhcpSocket = -1; return false
        }

        diagLog("DHCP recv socket bound to 0.0.0.0:67, iface=\(config.interfaceName)(idx=\(ifaceIdx))")

        // Send socket bound to server IP so replies carry the right source address
        dhcpSendSocket = socket(AF_INET, SOCK_DGRAM, 0)
        if dhcpSendSocket >= 0 {
            setsockopt(dhcpSendSocket, SOL_SOCKET, SO_BROADCAST, &on, intLen)
            setsockopt(dhcpSendSocket, SOL_SOCKET, SO_REUSEADDR, &on, intLen)
            var sboundIface = ifaceIdx
            setsockopt(dhcpSendSocket, IPPROTO_IP, IP_BOUND_IF, &sboundIface, socklen_t(MemoryLayout<UInt32>.size))

            var saddr = sockaddr_in()
            saddr.sin_family = sa_family_t(AF_INET)
            saddr.sin_port = DHCPPacket.serverPort.bigEndian
            saddr.sin_addr.s_addr = (IPv4.parse(config.serverIP) ?? 0).bigEndian

            let sendBind = withUnsafePointer(to: &saddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(dhcpSendSocket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if sendBind >= 0 {
                diagLog("DHCP send socket bound to \(config.serverIP):67 (iface idx=\(ifaceIdx))")
            } else {
                diagLog("send socket bind failed: \(String(cString: strerror(errno))) — using recv socket for send")
                close(dhcpSendSocket); dhcpSendSocket = -1
            }
        }

        let flags = fcntl(dhcpSocket, F_GETFL, 0)
        _ = fcntl(dhcpSocket, F_SETFL, flags | O_NONBLOCK)
        return true
    }

    private func drainDHCPSocket() {
        guard dhcpSocket >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(dhcpSocket, &buffer, buffer.count, 0)
            if n > 0 {
                processDHCPData(Data(buffer[0..<n]))
                continue
            }
            if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                diagLog("UDP recv error: \(String(cString: strerror(errno)))")
            }
            break
        }
    }

    // MARK: - DHCP Packet Handling

    private func processDHCPData(_ data: Data) {
        guard let packet = DHCPPacket.parse(from: data) else {
            fileLog("Bad DHCP packet (\(data.count) bytes)")
            return
        }
        guard packet.op == 1, let msgType = packet.dhcpMessageType else { return }
        let mac = packet.macString
        packetCount += 1

        let typeName = [1: "DISCOVER", 2: "OFFER", 3: "REQUEST", 4: "DECLINE", 5: "ACK", 6: "NAK", 7: "RELEASE", 8: "INFORM"][msgType] ?? "UNKNOWN"
        fileLog("[pkt #\(packetCount)] DHCP\(typeName) from \(mac)")

        switch msgType {
        case 1: handleDiscover(packet: packet, mac: mac)
        case 3: handleRequest(packet: packet, mac: mac)
        case 7: handleRelease(mac: mac)
        default: break
        }
    }

    /// Build an OFFER/ACK carrying our configured options.
    private func makeReply(to packet: DHCPPacket, type: UInt8, assignedIP: String) -> DHCPPacket {
        var response = DHCPPacket()
        response.op = 2
        response.xid = packet.xid
        response.flags = packet.flags
        response.yiaddr = DHCPPacket.ipToBytes(assignedIP)
        response.siaddr = DHCPPacket.ipToBytes(config.serverIP)
        response.chaddr = packet.chaddr
        response.giaddr = packet.giaddr

        let lease = UInt32(clamping: max(config.leaseTime, 60))
        response.options.append((53, [type]))
        response.appendIPOption(1, config.subnetMask)
        if !config.gateway.isEmpty {
            response.appendIPOption(3, config.gateway)
        }
        response.appendIPOption(6, config.dns)
        response.options.append((51, DHCPPacket.uint32Bytes(lease)))
        response.options.append((58, DHCPPacket.uint32Bytes(lease / 2)))       // T1 renewal
        response.options.append((59, DHCPPacket.uint32Bytes(lease / 8 * 7)))   // T2 rebinding
        response.appendIPOption(54, config.serverIP)
        return response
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

        sendDHCPResponse(makeReply(to: packet, type: 2, assignedIP: offeredIP))
        diagLog("DHCPOFFER \(offeredIP) to \(mac)")

        if let lease = leaseStore.getLease(for: mac) {
            sendIPC(.leaseAdd(lease))
        }
        persistLeases()
    }

    private func handleRequest(packet: DHCPPacket, mac: String) {
        let hostname = packet.hostname ?? "unknown"
        let requestedIP = packet.requestedIP ?? DHCPPacket.bytesToIP(packet.ciaddr)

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

        var response = makeReply(to: packet, type: 5, assignedIP: assignedIP)
        // RENEWING/REBINDING clients already own ciaddr: echo it so the ACK is unicast.
        if packet.requestedIP == nil, packet.ciaddr != [0, 0, 0, 0] {
            response.ciaddr = packet.ciaddr
        }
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
        nak.appendIPOption(54, config.serverIP)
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

        let isUnicast = packet.ciaddr != [0, 0, 0, 0] && packet.giaddr == [0, 0, 0, 0]
        if isUnicast {
            let c = packet.ciaddr
            destAddr.sin_addr.s_addr = (UInt32(c[0]) << 24 | UInt32(c[1]) << 16 |
                                        UInt32(c[2]) << 8 | UInt32(c[3])).bigEndian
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
    }

    private func checkExpiredLeases() {
        let expired = leaseStore.getExpiredLeases()
        for lease in expired {
            leaseStore.releaseIP(for: lease.macAddress)
            sendIPC(.leaseExpired(lease.macAddress))
            diagLog("Lease expired: \(lease.ipAddress) (\(lease.macAddress))")
        }
        if !expired.isEmpty { persistLeases() }

        // Heartbeat goes to the log file only (once a minute) so it doesn't flood the GUI log.
        heartbeatTicks += 1
        if heartbeatTicks % 12 == 0 {
            fileLog("alive [pkts:\(packetCount) leases:\(leaseStore.getAllLeases().count)]")
        }
    }

    // MARK: - IPC Socket

    private func setupIPCSocket() {
        unlink(socketPath)
        ipcSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard ipcSocket >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < capacity else {
            fileLog("IPC socket path too long (\(socketPath.utf8.count) >= \(capacity) bytes)")
            close(ipcSocket); ipcSocket = -1; return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                _ = strlcpy(dst, socketPath, capacity)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(ipcSocket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult >= 0 else {
            fileLog("IPC bind failed: \(String(cString: strerror(errno)))")
            close(ipcSocket); ipcSocket = -1; return
        }

        // Only the GUI user may talk to this root daemon.
        if let ownerUID {
            _ = chown(socketPath, ownerUID, gid_t(bitPattern: -1))
            _ = chmod(socketPath, 0o600)
        } else {
            _ = chmod(socketPath, 0o666)
        }
        listen(ipcSocket, 4)

        let flags = fcntl(ipcSocket, F_GETFL, 0)
        _ = fcntl(ipcSocket, F_SETFL, flags | O_NONBLOCK)

        let fd = ipcSocket
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptIPCClient() }
        src.setCancelHandler { close(fd) }
        src.resume()
        ipcAcceptSource = src
    }

    private func acceptIPCClient() {
        let fd = accept(ipcSocket, nil, nil)
        guard fd >= 0 else { return }

        // Single GUI at a time — the newest connection wins.
        dropIPCClient()

        // Blocking writes with a timeout; reads are driven by the dispatch source.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        ipcClient = fd
        ipcLineBuffer = LineBuffer()
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.readIPCClient() }
        src.setCancelHandler { close(fd) }
        src.resume()
        ipcClientSource = src

        // Push full state to GUI on connect
        if isDHCPrunning {
            sendIPC(.serverStarted)
            for lease in leaseStore.getAllLeases() {
                sendIPC(.leaseAdd(lease))
            }
        }
        fileLog("GUI connected [pkts:\(packetCount) leases:\(leaseStore.getAllLeases().count) dhcp:\(isDHCPrunning)]")
    }

    private func readIPCClient() {
        guard ipcClient >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(ipcClient, &buf, buf.count)
        if n > 0 {
            for line in ipcLineBuffer.append(Data(buf[0..<n])) {
                if let msg = IPCMessage.parse(line) {
                    handleIPCMessage(msg)
                }
            }
        } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
            fileLog("GUI disconnected")
            dropIPCClient()
        }
    }

    private func dropIPCClient() {
        ipcClientSource?.cancel()   // cancel handler closes the fd
        ipcClientSource = nil
        ipcClient = -1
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
        guard ipcClient >= 0, let json = msg.toJSON() else { return }
        let bytes = Array(json.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(ipcClient, $0.baseAddress, $0.count) }
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                fileLog("IPC write failed: \(String(cString: strerror(errno))) — dropping GUI connection")
                dropIPCClient()
                return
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
    // Writing to a socket whose peer went away must not kill the daemon.
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGTERM, SIGINT, SIGQUIT, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: daemon.queue)
        source.setEventHandler { daemon.fullShutdown() }
        source.resume()
        gSignalSources.append(source)
    }
}

func runDaemonMode(args: [String]) {
    var config = ServerConfig()
    var socketPath = "/tmp/dhcpserver.sock"
    var leaseFile: String?
    var ownerUID: uid_t?

    var i = 0
    while i < args.count {
        let next: String? = i + 1 < args.count ? args[i + 1] : nil
        switch args[i] {
        case "--socket": if let next { socketPath = next; i += 1 }
        case "--interface": if let next { config.interfaceName = next; i += 1 }
        case "--pool-start": if let next { config.poolStart = next; i += 1 }
        case "--pool-end": if let next { config.poolEnd = next; i += 1 }
        case "--subnet": if let next { config.subnetMask = next; i += 1 }
        case "--gateway": if let next { config.gateway = next; i += 1 }
        case "--dns": if let next { config.dns = next; i += 1 }
        case "--lease-time": if let next { config.leaseTime = Int(next) ?? 3600; i += 1 }
        case "--server-ip": if let next { config.serverIP = next; i += 1 }
        case "--share-internet": config.shareInternet = true
        case "--internet-interface": if let next { config.internetInterface = next; i += 1 }
        case "--lease-file": if let next { leaseFile = next; i += 1 }
        case "--owner-uid": if let next { ownerUID = uid_t(next); i += 1 }
        default: break
        }
        i += 1
    }

    // stdout/stderr are redirected to daemon.log by the launching shell script.
    fputs("--- DHCP Server Daemon starting (pid \(getpid())) ---\n", stderr)
    fflush(stderr)

    let daemon = DHCPServerDaemon(config: config, socketPath: socketPath, ownerUID: ownerUID, leaseFile: leaseFile)
    installSignalHandlers(for: daemon)
    daemon.start()
}
