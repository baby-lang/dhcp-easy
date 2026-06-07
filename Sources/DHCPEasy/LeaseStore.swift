import Foundation

class LeaseStore {
    private var leases: [String: Lease] = [:] // MAC → Lease
    private var availableIPs: [String] = []
    private var usedIPs: Set<String> = []
    private var lastIPForMAC: [String: String] = [:] // remember IP across leases
    private let lock = NSLock()

    init(poolStart: String, poolEnd: String) {
        availableIPs = Self.generateIPRange(from: poolStart, to: poolEnd)
    }

    func loadPersistedLeases(from url: URL) {
        lock.lock()
        defer { lock.unlock() }

        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([Lease].self, from: data) else { return }

        let pool = Set(availableIPs)
        for lease in saved where pool.contains(lease.ipAddress) {
            // Remember the MAC→IP mapping even for expired leases
            lastIPForMAC[lease.macAddress] = lease.ipAddress
            if !lease.isExpired {
                leases[lease.macAddress] = lease
                usedIPs.insert(lease.ipAddress)
            }
        }
        availableIPs = Array(pool.subtracting(usedIPs)).sorted()
    }

    func savePersistedLeases(to url: URL) {
        lock.lock()
        // Save all leases (including recently expired) so MAC→IP mappings persist
        // across daemon restarts. the load side filters by isExpired.
        let snapshot = Array(leases.values)
        lock.unlock()

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            // Lease persistence should never break DHCP service.
        }
    }

    func updatePool(start: String, end: String) {
        lock.lock()
        defer { lock.unlock() }
        let newPool = Set(Self.generateIPRange(from: start, to: end))
        // Keep existing leases if they are in the new pool; remove those outside
        for (mac, lease) in leases {
            if !newPool.contains(lease.ipAddress) {
                leases.removeValue(forKey: mac)
                usedIPs.remove(lease.ipAddress)
            }
        }
        availableIPs = Array(newPool.subtracting(usedIPs)).sorted()
    }

    func allocateIP(for mac: String, hostname: String, leaseTime: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }

        // Renew existing lease if still valid
        if let existing = leases[mac], !existing.isExpired {
            let renewed = Lease(
                macAddress: mac, ipAddress: existing.ipAddress, hostname: hostname,
                expiresAt: Date().addingTimeInterval(TimeInterval(leaseTime))
            )
            leases[mac] = renewed
            lastIPForMAC[mac] = existing.ipAddress
            return existing.ipAddress
        }

        // Free expired IPs before allocating
        freeExpiredIPs()

        // Prefer the same IP this client had last time (plug/unplug persistence)
        if let preferred = lastIPForMAC[mac], availableIPs.contains(preferred),
           !leases.values.contains(where: { $0.ipAddress == preferred && !$0.isExpired }) {
            if let idx = availableIPs.firstIndex(of: preferred) {
                availableIPs.remove(at: idx)
            }
            usedIPs.insert(preferred)
            let lease = Lease(
                macAddress: mac, ipAddress: preferred, hostname: hostname,
                expiresAt: Date().addingTimeInterval(TimeInterval(leaseTime))
            )
            leases[mac] = lease
            return preferred
        }

        guard let ip = availableIPs.first else { return nil }
        availableIPs.removeFirst()
        usedIPs.insert(ip)

        let lease = Lease(
            macAddress: mac,
            ipAddress: ip,
            hostname: hostname,
            expiresAt: Date().addingTimeInterval(TimeInterval(leaseTime))
        )
        leases[mac] = lease
        lastIPForMAC[mac] = ip
        return ip
    }

    func releaseIP(for mac: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let lease = leases.removeValue(forKey: mac) else { return }
        usedIPs.remove(lease.ipAddress)
        availableIPs.append(lease.ipAddress)
        availableIPs.sort()
    }

    func getLease(for mac: String) -> Lease? {
        lock.lock()
        defer { lock.unlock() }
        return leases[mac]
    }

    func getAllLeases() -> [Lease] {
        lock.lock()
        defer { lock.unlock() }
        return Array(leases.values).sorted { $0.ipAddress < $1.ipAddress }
    }

    func getExpiredLeases() -> [Lease] {
        lock.lock()
        defer { lock.unlock() }
        return leases.values.filter { $0.isExpired }
    }

    func freeExpiredIPs() {
        let expired = leases.filter { $0.value.isExpired }
        for (mac, lease) in expired {
            leases.removeValue(forKey: mac)
            usedIPs.remove(lease.ipAddress)
            availableIPs.append(lease.ipAddress)
        }
        availableIPs.sort()
    }

    var availableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return availableIPs.count
    }

    func isIPInPool(_ ip: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return Set(availableIPs).union(usedIPs).contains(ip)
    }

    /// Try to allocate a specific IP. Returns nil if it's taken by a different client.
    func allocateSpecificIP(_ ip: String, for mac: String, hostname: String, leaseTime: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }

        // Already assigned to this client — just renew
        if let existing = leases[mac], existing.ipAddress == ip {
            let renewed = Lease(
                macAddress: mac, ipAddress: ip, hostname: hostname,
                expiresAt: Date().addingTimeInterval(TimeInterval(leaseTime))
            )
            leases[mac] = renewed
            lastIPForMAC[mac] = ip
            return ip
        }

        // Already assigned to a DIFFERENT client — reject
        if leases.values.contains(where: { $0.ipAddress == ip && !$0.isExpired }) {
            return nil
        }

        // Free any expired entry for this IP
        if let idx = availableIPs.firstIndex(of: ip) {
            availableIPs.remove(at: idx)
        } else if !usedIPs.contains(ip) {
            // IP is not in our pool at all
            return nil
        }

        // Remove old lease for this MAC (different IP)
        if let old = leases.removeValue(forKey: mac) {
            usedIPs.remove(old.ipAddress)
            availableIPs.append(old.ipAddress)
            availableIPs.sort()
        }

        usedIPs.insert(ip)
        leases[mac] = Lease(
            macAddress: mac, ipAddress: ip, hostname: hostname,
            expiresAt: Date().addingTimeInterval(TimeInterval(leaseTime))
        )
        lastIPForMAC[mac] = ip
        return ip
    }

    // MARK: - Helpers

    private static func generateIPRange(from start: String, to end: String) -> [String] {
        guard let s = ipToInt(start), let e = ipToInt(end), s <= e else { return [] }
        return (s...e).map { intToIP($0) }
    }

    private static func ipToInt(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return nil }
        return (UInt32(parts[0]) << 24) | (UInt32(parts[1]) << 16) |
               (UInt32(parts[2]) << 8) | UInt32(parts[3])
    }

    private static func intToIP(_ v: UInt32) -> String {
        "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
    }
}
