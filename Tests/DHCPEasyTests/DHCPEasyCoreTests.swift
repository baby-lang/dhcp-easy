import XCTest
import DHCPEasyCore

final class DHCPEasyCoreTests: XCTestCase {

    // MARK: - IPv4

    func testIPv4ParseAndFormat() {
        XCTAssertEqual(IPv4.parse("0.0.0.0"), 0x0000_0000)
        XCTAssertEqual(IPv4.parse("1.1.1.1"), 0x0101_0101)
        XCTAssertEqual(IPv4.parse("192.168.2.100"), 0xC0A8_0264)
        XCTAssertEqual(IPv4.parse("255.255.255.255"), 0xFFFF_FFFF)

        XCTAssertEqual(IPv4.format(0xC0A8_0264), "192.168.2.100")
        XCTAssertEqual(IPv4.format(0x0A0A_0A01), "10.10.10.1")

        // Invalid inputs
        for bad in ["", "1.2.3", "1.2.3.4.5", "1.2.3.", ".1.2.3", "256.0.0.1", "1.-1.0.1", "a.b.c.d", "1.2.3.4 "] {
            XCTAssertNil(IPv4.parse(bad), "Expected nil for \(bad)")
        }
    }

    // MARK: - DHCPPacket

    func testLeaseTimeByteOrderIsBigEndian() {
        // Regression test for P0 bug #1: 3600s must encode as 0x00000E10, not 0x100E0000 (~8.5 years).
        XCTAssertEqual(DHCPPacket.uint32Bytes(3600), [0x00, 0x00, 0x0E, 0x10])
        XCTAssertEqual(DHCPPacket.uint32Bytes(1800), [0x00, 0x00, 0x07, 0x08])
        XCTAssertEqual(DHCPPacket.uint32Bytes(86400), [0x00, 0x01, 0x51, 0x80])
        XCTAssertEqual(DHCPPacket.uint32Bytes(0x1234_5678), [0x12, 0x34, 0x56, 0x78])
    }

    func testPacketSerializeAndParseRoundTrip() {
        var packet = DHCPPacket()
        packet.op = 2
        packet.xid = 0xDEADBEEF
        packet.flags = 0x8000
        packet.ciaddr = DHCPPacket.ipToBytes("192.168.2.50")
        packet.yiaddr = DHCPPacket.ipToBytes("192.168.2.100")
        packet.siaddr = DHCPPacket.ipToBytes("192.168.2.1")
        packet.chaddr = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF] + Array(repeating: 0, count: 10)
        packet.options.append((53, [5])) // DHCPACK
        packet.appendIPOption(1, "255.255.255.0")
        packet.appendIPOption(3, "192.168.2.1")
        packet.appendIPOption(6, "8.8.8.8")
        packet.appendIPOption(6, "") // invalid/empty should be skipped
        packet.options.append((51, DHCPPacket.uint32Bytes(3600)))
        packet.options.append((58, DHCPPacket.uint32Bytes(1800)))
        packet.options.append((59, DHCPPacket.uint32Bytes(3150)))
        packet.appendIPOption(54, "192.168.2.1")
        packet.options.append((12, Array("my-device".utf8)))

        let raw = packet.serialize()
        XCTAssertGreaterThanOrEqual(raw.count, 300, "RFC 2131 requires >= 300 bytes")

        guard let parsed = DHCPPacket.parse(from: raw) else {
            return XCTFail("Failed to parse serialized packet")
        }
        XCTAssertEqual(parsed.op, 2)
        XCTAssertEqual(parsed.xid, 0xDEADBEEF)
        XCTAssertEqual(parsed.flags, 0x8000)
        XCTAssertEqual(DHCPPacket.bytesToIP(parsed.ciaddr), "192.168.2.50")
        XCTAssertEqual(DHCPPacket.bytesToIP(parsed.yiaddr), "192.168.2.100")
        XCTAssertEqual(DHCPPacket.bytesToIP(parsed.siaddr), "192.168.2.1")
        XCTAssertEqual(parsed.macString, "aa:bb:cc:dd:ee:ff")
        XCTAssertEqual(parsed.dhcpMessageType, 5)
        XCTAssertEqual(parsed.optionValue(51), [0x00, 0x00, 0x0E, 0x10])
        XCTAssertEqual(parsed.optionValue(58), [0x00, 0x00, 0x07, 0x08])
        XCTAssertEqual(parsed.optionValue(59), [0x00, 0x00, 0x0C, 0x4E])
        XCTAssertEqual(parsed.hostname, "my-device")
        // Only the valid DNS option should be present
        XCTAssertEqual(parsed.options.filter { $0.0 == 6 }.count, 1)
    }

    func testPacketRejectsMalformedInputs() {
        XCTAssertNil(DHCPPacket.parse(from: Data(repeating: 0, count: 100)))
        XCTAssertNil(DHCPPacket.parse(from: Data(repeating: 0, count: 300))) // bad magic cookie

        // Invalid IP still yields 4 zero bytes so serialize() never shifts offsets
        XCTAssertEqual(DHCPPacket.ipToBytes("not-an-ip"), [0, 0, 0, 0])
    }

    // MARK: - LineBuffer & IPCMessage

    func testLineBufferReassemblesSplitChunksAndUTF8() {
        var buffer = LineBuffer()
        let msg1 = IPCMessage.log("网卡地址已准备：en7 = 192.168.2.1").toJSON()!
        let msg2 = IPCMessage.serverStarted.toJSON()!
        let combined = Data((msg1 + msg2).utf8)

        // Feed 7 bytes at a time so JSON and multi-byte Chinese characters are split across reads
        var received: [IPCMessage] = []
        var idx = 0
        while idx < combined.count {
            let end = min(idx + 7, combined.count)
            let lines = buffer.append(combined.subdata(in: idx..<end))
            received.append(contentsOf: lines.compactMap(IPCMessage.parse))
            idx = end
        }

        XCTAssertEqual(received, [
            .log("网卡地址已准备：en7 = 192.168.2.1"),
            .serverStarted
        ])
    }

    func testLineBufferHandlesLargeLeaseBurst() {
        var buffer = LineBuffer()
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let leases = (1...120).map { i in
            Lease(
                macAddress: String(format: "00:11:22:33:44:%02x", i),
                ipAddress: "192.168.2.\(i)",
                hostname: "device-\(i)",
                expiresAt: expiry
            )
        }

        var stream = Data()
        for lease in leases {
            stream.append(Data(IPCMessage.leaseAdd(lease).toJSON()!.utf8))
        }
        XCTAssertGreaterThan(stream.count, 8192, "Burst should exceed a single 4KB read")

        // Simulate 512-byte reads
        var decoded: [Lease] = []
        var offset = 0
        while offset < stream.count {
            let end = min(offset + 512, stream.count)
            for line in buffer.append(stream.subdata(in: offset..<end)) {
                if case .leaseAdd(let l) = IPCMessage.parse(line) {
                    decoded.append(l)
                }
            }
            offset = end
        }

        XCTAssertEqual(decoded, leases)
    }

    func testLineBufferDropsOversizedUnterminatedStream() {
        var buffer = LineBuffer(maxBuffered: 64)
        XCTAssertTrue(buffer.append(Data(repeating: 0x41, count: 100)).isEmpty)
        let lines = buffer.append(Data("ok\n".utf8))
        XCTAssertEqual(lines, ["ok"])
    }

    func testIPCMessageRoundTrip() {
        let lease = Lease(
            macAddress: "aa:bb:cc:dd:ee:01",
            ipAddress: "10.10.10.100",
            hostname: "host1",
            expiresAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let cases: [IPCMessage] = [
            .leaseAdd(lease),
            .leaseExpired("aa:bb:cc:dd:ee:01"),
            .leaseRelease("aa:bb:cc:dd:ee:01"),
            .log("hello"),
            .serverStarted,
            .serverStopped,
            .serverError("bind failed"),
            .stopServer,
            .releaseLease("aa:bb:cc:dd:ee:01"),
            .shutdownDaemon,
        ]
        for msg in cases {
            guard let json = msg.toJSON(),
                  let parsed = IPCMessage.parse(json.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                XCTFail("Round-trip failed for \(msg)")
                continue
            }
            XCTAssertEqual(parsed, msg)
        }
        XCTAssertNil(IPCMessage.parse("not json"))
        XCTAssertNil(IPCMessage.parse("{\"type\":\"unknown\"}"))
    }

    // MARK: - LeaseStore

    func testLeaseAllocationNumericOrderAndStickyIP() {
        let store = LeaseStore(poolStart: "10.0.0.8", poolEnd: "10.0.0.11")
        XCTAssertEqual(store.availableCount, 4)

        let ip1 = store.allocateIP(for: "00:00:00:00:00:01", hostname: "a", leaseTime: 3600)
        let ip2 = store.allocateIP(for: "00:00:00:00:00:02", hostname: "b", leaseTime: 3600)
        let ip3 = store.allocateIP(for: "00:00:00:00:00:03", hostname: "c", leaseTime: 3600)
        let ip4 = store.allocateIP(for: "00:00:00:00:00:04", hostname: "d", leaseTime: 3600)
        XCTAssertEqual([ip1, ip2, ip3, ip4], ["10.0.0.8", "10.0.0.9", "10.0.0.10", "10.0.0.11"])
        XCTAssertNil(store.allocateIP(for: "00:00:00:00:00:05", hostname: "e", leaseTime: 3600))

        // getAllLeases is numerically sorted (.9 before .10)
        XCTAssertEqual(store.getAllLeases().map(\.ipAddress), ["10.0.0.8", "10.0.0.9", "10.0.0.10", "10.0.0.11"])

        // Release MAC 3 (.10) and MAC 1 (.8); MAC 3 should get .10 back first
        store.releaseIP(for: "00:00:00:00:00:03")
        store.releaseIP(for: "00:00:00:00:00:01")
        XCTAssertEqual(store.allocateIP(for: "00:00:00:00:00:03", hostname: "c", leaseTime: 3600), "10.0.0.10")
        // Next unknown MAC gets lowest free IP (.8)
        XCTAssertEqual(store.allocateIP(for: "00:00:00:00:00:05", hostname: "e", leaseTime: 3600), "10.0.0.8")
    }

    func testAllocateSpecificIPAndExpirationReclaim() {
        let store = LeaseStore(poolStart: "192.168.2.100", poolEnd: "192.168.2.102")

        // Out of pool rejected
        XCTAssertNil(store.allocateSpecificIP("192.168.2.50", for: "aa:01", hostname: "h1", leaseTime: 3600))

        // Specific IP inside pool succeeds
        XCTAssertEqual(store.allocateSpecificIP("192.168.2.102", for: "aa:01", hostname: "h1", leaseTime: 3600), "192.168.2.102")
        // Another MAC cannot steal active IP
        XCTAssertNil(store.allocateSpecificIP("192.168.2.102", for: "aa:02", hostname: "h2", leaseTime: 3600))
        // Same MAC can renew it
        XCTAssertEqual(store.allocateSpecificIP("192.168.2.102", for: "aa:01", hostname: "h1", leaseTime: 3600), "192.168.2.102")

        // Expired lease can be reclaimed by another MAC via allocateSpecificIP
        XCTAssertEqual(store.allocateSpecificIP("192.168.2.101", for: "aa:03", hostname: "h3", leaseTime: -10), "192.168.2.101")
        XCTAssertEqual(store.allocateSpecificIP("192.168.2.101", for: "aa:02", hostname: "h2", leaseTime: 3600), "192.168.2.101")
        XCTAssertNil(store.getLease(for: "aa:03"))
        XCTAssertEqual(store.getLease(for: "aa:02")?.ipAddress, "192.168.2.101")
    }

    func testLeasePersistenceFiltersExpiredButKeepsStickyMapping() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = dir.appendingPathComponent("leases.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store1 = LeaseStore(poolStart: "192.168.2.100", poolEnd: "192.168.2.105")
        _ = store1.allocateSpecificIP("192.168.2.103", for: "aa:01", hostname: "active", leaseTime: 3600)
        _ = store1.allocateSpecificIP("192.168.2.104", for: "aa:02", hostname: "expired", leaseTime: -60)
        store1.savePersistedLeases(to: file)

        let store2 = LeaseStore(poolStart: "192.168.2.100", poolEnd: "192.168.2.105")
        store2.loadPersistedLeases(from: file)

        XCTAssertEqual(store2.getAllLeases().count, 1)
        XCTAssertEqual(store2.getLease(for: "aa:01")?.ipAddress, "192.168.2.103")
        XCTAssertNil(store2.getLease(for: "aa:02"))
        // Expired client still gets its remembered IP (.104) back when it reconnects
        XCTAssertEqual(store2.allocateIP(for: "aa:02", hostname: "expired", leaseTime: 3600), "192.168.2.104")
    }

    func testHugePoolIsRejectedSafely() {
        let store = LeaseStore(poolStart: "10.0.0.1", poolEnd: "10.255.255.254")
        XCTAssertEqual(store.availableCount, 0)
    }
}
