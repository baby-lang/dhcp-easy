import Foundation

// MARK: - DHCP Packet Structure (RFC 2131)
public struct DHCPPacket {
    public static let magicCookie: [UInt8] = [0x63, 0x82, 0x53, 0x63]
    public static let serverPort: UInt16 = 67
    public static let clientPort: UInt16 = 68

    public var op: UInt8 = 2          // 1=BOOTREQUEST, 2=BOOTREPLY
    public var htype: UInt8 = 1       // Ethernet
    public var hlen: UInt8 = 6        // MAC length
    public var hops: UInt8 = 0
    public var xid: UInt32 = 0
    public var secs: UInt16 = 0
    public var flags: UInt16 = 0x8000 // Broadcast
    public var ciaddr: [UInt8] = [0, 0, 0, 0]
    public var yiaddr: [UInt8] = [0, 0, 0, 0]
    public var siaddr: [UInt8] = [0, 0, 0, 0]
    public var giaddr: [UInt8] = [0, 0, 0, 0]
    public var chaddr: [UInt8] = Array(repeating: 0, count: 16)
    public var sname: [UInt8] = Array(repeating: 0, count: 64)
    public var file: [UInt8] = Array(repeating: 0, count: 128)
    public var options: [(UInt8, [UInt8])] = [] // (code, value)

    public init(
        op: UInt8 = 2,
        htype: UInt8 = 1,
        hlen: UInt8 = 6,
        hops: UInt8 = 0,
        xid: UInt32 = 0,
        secs: UInt16 = 0,
        flags: UInt16 = 0x8000,
        ciaddr: [UInt8] = [0, 0, 0, 0],
        yiaddr: [UInt8] = [0, 0, 0, 0],
        siaddr: [UInt8] = [0, 0, 0, 0],
        giaddr: [UInt8] = [0, 0, 0, 0],
        chaddr: [UInt8] = Array(repeating: 0, count: 16),
        sname: [UInt8] = Array(repeating: 0, count: 64),
        file: [UInt8] = Array(repeating: 0, count: 128),
        options: [(UInt8, [UInt8])] = []
    ) {
        self.op = op
        self.htype = htype
        self.hlen = hlen
        self.hops = hops
        self.xid = xid
        self.secs = secs
        self.flags = flags
        self.ciaddr = ciaddr
        self.yiaddr = yiaddr
        self.siaddr = siaddr
        self.giaddr = giaddr
        self.chaddr = chaddr
        self.sname = sname
        self.file = file
        self.options = options
    }

    // Parse from raw bytes
    public static func parse(from data: Data) -> DHCPPacket? {
        guard data.count >= 240 else { return nil }

        let bytes = [UInt8](data)

        let op = bytes[0]
        let htype = bytes[1]
        let hlen = bytes[2]
        let hops = bytes[3]
        let xid = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        let secs = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        let flags = UInt16(bytes[10]) << 8 | UInt16(bytes[11])
        let ciaddr = Array(bytes[12..<16])
        let yiaddr = Array(bytes[16..<20])
        let siaddr = Array(bytes[20..<24])
        let giaddr = Array(bytes[24..<28])
        let chaddr = Array(bytes[28..<44])

        // Parse options — magic cookie at offset 236 (after 236-byte BOOTP header)
        var options: [(UInt8, [UInt8])] = []
        var idx = 236
        guard idx + 4 <= bytes.count,
              bytes[idx] == 0x63, bytes[idx+1] == 0x82,
              bytes[idx+2] == 0x53, bytes[idx+3] == 0x63 else {
            return nil // bad magic cookie
        }
        idx += 4

        while idx < bytes.count {
            let code = bytes[idx]
            if code == 255 { break } // End
            if code == 0 { idx += 1; continue } // Pad

            idx += 1
            guard idx < bytes.count else { break }
            let len = Int(bytes[idx])
            idx += 1
            guard idx + len <= bytes.count else { break }
            let value = Array(bytes[idx..<idx+len])
            options.append((code, value))
            idx += len
        }

        return DHCPPacket(
            op: op, htype: htype, hlen: hlen, hops: hops,
            xid: xid, secs: secs, flags: flags,
            ciaddr: ciaddr, yiaddr: yiaddr, siaddr: siaddr, giaddr: giaddr,
            chaddr: chaddr, options: options
        )
    }

    // Build raw bytes for sending
    public func serialize() -> Data {
        var data = Data()

        data.append(op)
        data.append(htype)
        data.append(hlen)
        data.append(hops)

        data.append(UInt8((xid >> 24) & 0xFF))
        data.append(UInt8((xid >> 16) & 0xFF))
        data.append(UInt8((xid >> 8) & 0xFF))
        data.append(UInt8(xid & 0xFF))

        data.append(UInt8((secs >> 8) & 0xFF))
        data.append(UInt8(secs & 0xFF))
        data.append(UInt8((flags >> 8) & 0xFF))
        data.append(UInt8(flags & 0xFF))

        data.append(contentsOf: Self.fixedBytes(ciaddr, count: 4))
        data.append(contentsOf: Self.fixedBytes(yiaddr, count: 4))
        data.append(contentsOf: Self.fixedBytes(siaddr, count: 4))
        data.append(contentsOf: Self.fixedBytes(giaddr, count: 4))
        data.append(contentsOf: Self.fixedBytes(chaddr, count: 16))
        data.append(contentsOf: Self.fixedBytes(sname, count: 64))
        data.append(contentsOf: Self.fixedBytes(file, count: 128))
        data.append(contentsOf: Self.magicCookie)

        for (code, value) in options {
            guard value.count <= 255 else { continue }
            data.append(code)
            data.append(UInt8(value.count))
            data.append(contentsOf: value)
        }
        data.append(255) // End option

        // RFC 2131: DHCP messages shorter than 300 octets are silently discarded by clients.
        // Pad with zeros to reach the minimum.
        let minSize = 300
        while data.count < minSize {
            data.append(0)
        }

        return data
    }

    // Get option value by code
    public func optionValue(_ code: UInt8) -> [UInt8]? {
        options.first(where: { $0.0 == code })?.1
    }

    // Get DHCP message type
    public var dhcpMessageType: UInt8? {
        optionValue(53)?.first
    }

    // Get requested IP (option 50)
    public var requestedIP: String? {
        guard let v = optionValue(50), v.count == 4 else { return nil }
        return "\(v[0]).\(v[1]).\(v[2]).\(v[3])"
    }

    // Get hostname (option 12)
    public var hostname: String? {
        guard let v = optionValue(12), let s = String(bytes: v, encoding: .utf8) else { return nil }
        return s
    }

    // Get client identifier (option 61)
    public var clientIdentifier: String? {
        guard let v = optionValue(61) else { return nil }
        return v.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // MAC address as colon-separated string
    public var macString: String {
        Self.fixedBytes(chaddr, count: 6).map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // IP address helpers — always returns 4 bytes (0.0.0.0 if invalid) so header fields stay aligned.
    public static func ipToBytes(_ ip: String) -> [UInt8] {
        guard let v = IPv4.parse(ip) else { return [0, 0, 0, 0] }
        return uint32Bytes(v)
    }

    /// Append an option carrying a single IPv4 address; skipped if the address is invalid/empty.
    public mutating func appendIPOption(_ code: UInt8, _ ip: String) {
        guard let v = IPv4.parse(ip) else { return }
        options.append((code, Self.uint32Bytes(v)))
    }

    /// Network byte order (big-endian) encoding of a 32-bit value.
    public static func uint32Bytes(_ value: UInt32) -> [UInt8] {
        [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
         UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    public static func bytesToIP(_ bytes: [UInt8]) -> String {
        guard bytes.count == 4 else { return "0.0.0.0" }
        return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
    }

    private static func fixedBytes(_ bytes: [UInt8], count: Int) -> [UInt8] {
        if bytes.count == count { return bytes }
        if bytes.count > count { return Array(bytes[0..<count]) }
        return bytes + Array(repeating: 0, count: count - bytes.count)
    }
}
