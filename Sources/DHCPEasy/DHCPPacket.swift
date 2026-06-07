import Foundation

// MARK: - DHCP Packet Structure (RFC 2131)
struct DHCPPacket {
    static let magicCookie: [UInt8] = [0x63, 0x82, 0x53, 0x63]
    static let serverPort: UInt16 = 67
    static let clientPort: UInt16 = 68

    var op: UInt8 = 2          // 1=BOOTREQUEST, 2=BOOTREPLY
    var htype: UInt8 = 1       // Ethernet
    var hlen: UInt8 = 6        // MAC length
    var hops: UInt8 = 0
    var xid: UInt32 = 0
    var secs: UInt16 = 0
    var flags: UInt16 = 0x8000 // Broadcast
    var ciaddr: [UInt8] = [0, 0, 0, 0]
    var yiaddr: [UInt8] = [0, 0, 0, 0]
    var siaddr: [UInt8] = [0, 0, 0, 0]
    var giaddr: [UInt8] = [0, 0, 0, 0]
    var chaddr: [UInt8] = Array(repeating: 0, count: 16)
    var sname: [UInt8] = Array(repeating: 0, count: 64)
    var file: [UInt8] = Array(repeating: 0, count: 128)
    var options: [(UInt8, [UInt8])] = [] // (code, value)

    // Parse from raw bytes
    static func parse(from data: Data) -> DHCPPacket? {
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
    func serialize() -> Data {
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

        data.append(contentsOf: ciaddr)
        data.append(contentsOf: yiaddr)
        data.append(contentsOf: siaddr)
        data.append(contentsOf: giaddr)
        data.append(contentsOf: chaddr)
        data.append(contentsOf: sname)
        data.append(contentsOf: file)
        data.append(contentsOf: Self.magicCookie)

        for (code, value) in options {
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
    func optionValue(_ code: UInt8) -> [UInt8]? {
        options.first(where: { $0.0 == code })?.1
    }

    // Get DHCP message type
    var dhcpMessageType: UInt8? {
        optionValue(53)?.first
    }

    // Get requested IP (option 50)
    var requestedIP: String? {
        guard let v = optionValue(50), v.count == 4 else { return nil }
        return "\(v[0]).\(v[1]).\(v[2]).\(v[3])"
    }

    // Get hostname (option 12)
    var hostname: String? {
        guard let v = optionValue(12), let s = String(bytes: v, encoding: .utf8) else { return nil }
        return s
    }

    // Get client identifier (option 61)
    var clientIdentifier: String? {
        guard let v = optionValue(61) else { return nil }
        return v.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // MAC address as colon-separated string
    var macString: String {
        chaddr[0..<6].map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // IP address helpers
    static func ipToBytes(_ ip: String) -> [UInt8] {
        ip.split(separator: ".").compactMap { UInt8($0) }
    }

    static func bytesToIP(_ bytes: [UInt8]) -> String {
        guard bytes.count == 4 else { return "0.0.0.0" }
        return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
    }
}
