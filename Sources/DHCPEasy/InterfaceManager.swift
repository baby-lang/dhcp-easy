import Foundation
import Darwin
import SystemConfiguration
import DHCPEasyCore

// MARK: - Network Interface Discovery & Configuration
class InterfaceManager {

    /// List all hardware network interfaces using networksetup + getifaddrs
    static func listInterfaces() -> [InterfaceInfo] {
        // 1. Get hardware port info from networksetup (includes USB adapters, Thunderbolt, etc.)
        let portMap = getHardwarePorts()

        // 2. Get IP/mask info from getifaddrs
        let addrMap = getAddressInfo()

        // 3. Merge: for every hardware port, look up IP info
        var results: [InterfaceInfo] = []
        for (device, displayName) in portMap {
            let addr = addrMap[device]
            results.append(InterfaceInfo(
                name: device,
                displayName: displayName,
                ipAddress: addr?.ip,
                netmask: addr?.mask
            ))
        }

        // 4. Also include any en/eth/bridge interfaces from getifaddrs not in networksetup
        let knownDevices = Set(portMap.keys)
        for (device, addr) in addrMap {
            if !knownDevices.contains(device) && isPhysicalInterface(device) {
                results.append(InterfaceInfo(
                    name: device,
                    displayName: formatFallbackName(device),
                    ipAddress: addr.ip,
                    netmask: addr.mask
                ))
            }
        }

        return results.sorted { a, b in
            let rankA = interfacePriority(a)
            let rankB = interfacePriority(b)
            if rankA != rankB { return rankA < rankB }
            return a.name < b.name
        }
    }

    // MARK: - Hardware Port Discovery

    private static func getHardwarePorts() -> [String: String] {
        // Returns [deviceName: displayName], e.g. ["en7": "USB 10/100/1000 LAN"]
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        task.arguments = ["-listallhardwareports"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return [:]
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return [:] }

        var result: [String: String] = [:]
        var currentPort: String?
        let lines = output.components(separatedBy: "\n")

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Hardware Port:") {
                currentPort = String(trimmed.dropFirst("Hardware Port:".count)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("Device:"), let port = currentPort {
                let device = String(trimmed.dropFirst("Device:".count)).trimmingCharacters(in: .whitespaces)
                // Skip Bluetooth and virtual modems
                if !port.lowercased().contains("bluetooth") &&
                   !port.lowercased().contains("modem") &&
                   !port.lowercased().contains("firewire") {
                    result[device] = port
                }
            }
        }
        return result
    }

    // MARK: - Address Info

    private static func getAddressInfo() -> [String: (ip: String, mask: String)] {
        var result: [String: (ip: String, mask: String)] = [:]

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [:] }
        defer { freeifaddrs(first) }

        var ptr = first
        while true {
            let name = String(cString: ptr.pointee.ifa_name)
            if let sockaddr = ptr.pointee.ifa_addr,
               sockaddr.pointee.sa_family == sa_family_t(AF_INET) {

                let addr = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }

                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addrCopy = addr.sin_addr
                inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: ipBuf)

                if ip != "0.0.0.0" && ip != "127.0.0.1" && !ip.isEmpty {
                    var maskStr = "255.255.255.0"
                    if let netmaskAddr = ptr.pointee.ifa_netmask {
                        let mask = netmaskAddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                        var maskBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        var maskCopy = mask.sin_addr
                        inet_ntop(AF_INET, &maskCopy, &maskBuf, socklen_t(INET_ADDRSTRLEN))
                        maskStr = String(cString: maskBuf)
                    }
                    result[name] = (ip, maskStr)
                }
            }

            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return result
    }

    // MARK: - Helpers

    private static func isPhysicalInterface(_ name: String) -> Bool {
        name.hasPrefix("en") || name.hasPrefix("eth") || name.hasPrefix("bridge")
    }

    /// Priority sort: USB Ethernet > built-in Ethernet > Wi-Fi > others.
    /// Lower number = shown first in list.
    private static func interfacePriority(_ iface: InterfaceInfo) -> Int {
        let name = iface.name.lowercased()
        let display = iface.displayName.lowercased()

        // 1. USB wired — highest priority
        if display.contains("usb") && (display.contains("lan") || display.contains("ethernet") || display.contains("10/100") || display.contains("1000") || display.contains("2.5g") || display.contains("5g")) {
            return 0
        }
        if name.hasPrefix("en") && display.contains("usb") {
            return 0
        }

        // 2. Thunderbolt wired
        if display.contains("thunderbolt") && (display.contains("ethernet") || display.contains("lan")) {
            return 1
        }

        // 3. Other wired Ethernet (PCI, built-in, docks)
        if display.contains("ethernet") || display.contains("lan") ||
           display.contains("10/100") || display.contains("1000") ||
           display.contains("2.5g") || display.contains("5g") || display.contains("10g") {
            return 2
        }

        // 4. Bridge
        if name.hasPrefix("bridge") {
            return 3
        }

        // 5. Wi-Fi / AirPort
        if display.contains("wi-fi") || display.contains("wifi") || display.contains("airport") || display.contains("wlan") {
            return 4
        }

        // 6. Generic en/eth interfaces (likely Ethernet, but unknown)
        if name.hasPrefix("en") || name.hasPrefix("eth") {
            return 5
        }

        // 7. Everything else
        return 6
    }

    private static func formatFallbackName(_ name: String) -> String {
        if name.hasPrefix("bridge") { return "Bridge (\(name))" }
        if name.hasPrefix("en") { return "Ethernet (\(name))" }
        return "Interface (\(name))"
    }

    // MARK: - Interface IP Configuration

    /// Look up the hardware port name for a BSD device name.
    static func hardwarePortName(for device: String) -> String? {
        return getHardwarePorts()[device]
    }

    static func defaultRouteInterface() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/route")
        task.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return nil
        }

        guard let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) else {
            return nil
        }

        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                return String(trimmed.dropFirst("interface:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Set IP address on the DHCP-facing interface without installing a default gateway.
    static func setInterfaceIP(interface: String, ip: String, netmask: String) -> (success: Bool, message: String) {
        // Keep the Wi-Fi/default internet route untouched by removing the
        // interface-scoped default route immediately after networksetup returns.
        if let portName = hardwarePortName(for: interface) {
            // Set static IP without a real gateway (0.0.0.0 = no route);
            // the -ifscope default route is deleted to avoid interference with internet connection
            let cmd = "/usr/sbin/networksetup -setmanual \"\(portName)\" \(ip) \(netmask) 0.0.0.0 && /sbin/ifconfig \(interface) up; rc=$?; /sbin/route -n delete default -ifscope \(interface) 2>/dev/null; exit $rc"
            let result = executePrivileged(command: cmd)
            if result.success { return result }
        }

        // Fallback: runtime interface address only, still without any gateway.
        let fallback = "/sbin/ifconfig \(interface) inet \(ip) netmask \(netmask) && /sbin/ifconfig \(interface) up"
        return executePrivileged(command: fallback)
    }

    /// Remove manually-set IP and switch back to DHCP on the interface.
    static func removeInterfaceIP(interface: String) -> (success: Bool, message: String) {
        if let portName = hardwarePortName(for: interface) {
            let cmd = "/usr/sbin/networksetup -setdhcp \"\(portName)\""
            return executePrivileged(command: cmd)
        }
        return (false, "No hardware port found for \(interface)")
    }

    /// Get MAC address for an interface
    static func interfaceMAC(_ device: String) -> String? {
        guard let output = ifconfigOutput(device) else { return nil }
        let etherLine = output.components(separatedBy: "\n")
            .first(where: { $0.contains("ether ") }) ?? ""
        let parts = etherLine.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: .whitespaces)
        if let idx = parts.firstIndex(of: "ether"), idx + 1 < parts.count {
            return parts[idx + 1]
        }
        return nil
    }

    /// Check physical link status (cable plugged in = active, unplugged = inactive)
    static func interfaceLinkStatus(_ device: String) -> (active: Bool, status: String) {
        if let systemStatus = systemConfigurationLinkStatus(device) {
            if systemStatus.active {
                let speed = linkSpeed(from: ifconfigOutput(device) ?? "")
                return (true, speed ?? systemStatus.status)
            }
            return systemStatus
        }

        return ifconfigLinkStatus(device)
    }

    private static func systemConfigurationLinkStatus(_ device: String) -> (active: Bool, status: String)? {
        guard let store = SCDynamicStoreCreate(nil, "DHCPServer" as CFString, nil, nil),
              let value = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(device)/Link" as CFString),
              let link = value as? [String: Any] else {
            return nil
        }

        if let active = link["Active"] as? Bool {
            return (active, active ? "Connected" : "Not Connected")
        }

        return nil
    }

    private static func ifconfigLinkStatus(_ device: String) -> (active: Bool, status: String) {
        guard var output = ifconfigOutput(device)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !output.isEmpty else { return (false, "Not Connected") }

        // Normalize whitespace for parsing
        output = output.replacingOccurrences(of: "\t", with: " ")

        let lines = output.components(separatedBy: "\n")
        let full = output

        if full.contains("status: inactive") {
            return (false, "Not Connected")
        }

        let flags = lines.first(where: { $0.contains("flags=") }) ?? ""
        let running = flags.contains("RUNNING")
        let up = flags.contains("UP")
        let statusActive = full.contains("status: active")

        if statusActive && up && running {
            return (true, linkSpeed(from: output) ?? "Connected")
        }

        return (false, "Not Connected")
    }

    private static func linkSpeed(from output: String) -> String? {
        let mediaLine = output.components(separatedBy: "\n")
            .first(where: { $0.contains("media:") }) ?? ""
        if mediaLine.contains("2500Base") || mediaLine.contains("2500base") { return "2.5 Gbps" }
        if mediaLine.contains("10G") { return "10 Gbps" }
        if mediaLine.contains("5G") { return "5 Gbps" }
        if mediaLine.contains("1000base") || mediaLine.contains("GbaseT") { return "1 Gbps" }
        if mediaLine.contains("100base") { return "100 Mbps" }
        if mediaLine.contains("10base") { return "10 Mbps" }
        return nil
    }

    private static func ifconfigOutput(_ device: String) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        task.arguments = [device]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run(); task.waitUntilExit() } catch { return nil }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }

    /// Get current IP of an interface via ifconfig
    static func getInterfaceIP(interface: String) -> String? {
        guard let output = ifconfigOutput(interface) else { return nil }

        for line in output.components(separatedBy: "\n") {
            if line.contains("inet ") && !line.contains("inet6") {
                let parts = line.trimmingCharacters(in: .whitespaces)
                    .components(separatedBy: .whitespaces)
                if let idx = parts.firstIndex(of: "inet"), idx + 1 < parts.count {
                    let ip = parts[idx + 1]
                    if ip != "127.0.0.1" { return ip }
                }
            }
        }
        return nil
    }

    // MARK: - Privileged execution

    static func executePrivileged(command: String) -> (success: Bool, message: String) {
        let escapedCommand = command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escapedCommand)\" with administrator privileges"
        let script = NSAppleScript(source: source)
        var error: NSDictionary?
        let result = script?.executeAndReturnError(&error)

        if let error = error {
            let msg = (error[NSAppleScript.errorMessage] as? String) ?? "Unknown error"
            return (false, msg)
        }
        return (true, result?.stringValue ?? "OK")
    }
}
