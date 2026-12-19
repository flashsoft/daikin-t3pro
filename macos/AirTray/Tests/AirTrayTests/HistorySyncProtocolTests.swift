import XCTest
@testable import AirTray

final class HistorySyncProtocolTests: XCTestCase {
    // MARK: - CRC-16/CCITT-FALSE

    func testCRC16CCITTFalseStandardVectors() {
        XCTAssertEqual(HistorySyncCRC.crc16(Data("123456789".utf8)), 0x29B1)
        XCTAssertEqual(HistorySyncCRC.crc16(Data()), 0xFFFF)
        XCTAssertEqual(HistorySyncCRC.crc16(Data([0x00])), 0xE1F0)
        XCTAssertEqual(HistorySyncCRC.crc16(Data([0xFF])), 0xFF00)
    }

    // MARK: - 24B Record Codec

    func testRecordEncodeDecodeRoundTrip() throws {
        let record = HistoryRecord(
            flags: 0x0F, // time | pm | th | co2 valid
            health: 0x07,
            seq: 0x0102_0304,
            timestamp: 1_765_000_000,
            tempX10: -125, // -12.5 ℃
            humX10: 654,   // 65.4 %
            co2: 812,
            pm25Raw: 23,
            pm10Raw: 41
        )
        let data = record.encode()
        XCTAssertEqual(data.count, 24)
        XCTAssertEqual(data[0], 0x7E)
        XCTAssertEqual(data[1], 0x0F)
        XCTAssertEqual(data[2], 0x01)
        XCTAssertEqual(data[3], 0x07)
        // Little-endian seq at [4..7]
        XCTAssertEqual(Array(data[4..<8]), [0x04, 0x03, 0x02, 0x01])

        let decoded = try XCTUnwrap(HistoryRecord.decode(data))
        XCTAssertEqual(decoded, record)
        XCTAssertTrue(decoded.timeValid)
        XCTAssertTrue(decoded.pmValid)
        XCTAssertTrue(decoded.thValid)
        XCTAssertTrue(decoded.co2Valid)
        XCTAssertEqual(decoded.temp, -12.5)
        XCTAssertEqual(decoded.hum, 65.4)
        XCTAssertEqual(decoded.co2Value, 812)
        XCTAssertEqual(decoded.pm25, 23)
        XCTAssertEqual(decoded.pm10, 41)
    }

    func testRecordDecodeRejectsCorruptedPackets() {
        let valid = HistoryRecord(
            flags: 0x0F, health: 0x07, seq: 42, timestamp: 1_765_000_000,
            tempX10: 235, humX10: 500, co2: 600, pm25Raw: 10, pm10Raw: 15
        ).encode()

        XCTAssertNil(HistoryRecord.decode(valid.prefix(23)), "23B short record must fail")
        XCTAssertNil(HistoryRecord.decode(valid + Data([0x00])), "25B long record must fail")

        var badCommit = valid
        badCommit[0] = 0x7F
        XCTAssertNil(HistoryRecord.decode(badCommit), "Wrong commit byte must fail")

        var badVersion = valid
        badVersion[2] = 0x02
        XCTAssertNil(HistoryRecord.decode(badVersion), "Unsupported version must fail")

        var badPayloadCRC = valid
        badPayloadCRC[16] ^= 0x01 // flip CO2 bit without updating CRC
        XCTAssertNil(HistoryRecord.decode(badPayloadCRC), "CRC mismatch must fail")

        var badCRCLo = valid
        badCRCLo[22] ^= 0xFF
        XCTAssertNil(HistoryRecord.decode(badCRCLo), "Corrupted CRC low byte must fail")

        var badCRCHi = valid
        badCRCHi[23] ^= 0xFF
        XCTAssertNil(HistoryRecord.decode(badCRCHi), "Corrupted CRC high byte must fail")
    }

    func testRecordValidityFlagsAndSentinels() throws {
        // pm_valid = 0 -> PM must be nil even if raw bytes hold non-zero stale values
        let pmInvalidFlag = HistoryRecord(
            flags: 0x0D, // time + th + co2 valid, pm invalid
            health: 0x03, seq: 1, timestamp: 1000,
            tempX10: 220, humX10: 480, co2: 550, pm25Raw: 88, pm10Raw: 99
        )
        let d1 = try XCTUnwrap(HistoryRecord.decode(pmInvalidFlag.encode()))
        XCTAssertNil(d1.pm25)
        XCTAssertNil(d1.pm10)
        XCTAssertEqual(d1.co2Value, 550)
        XCTAssertEqual(d1.temp, 22.0)

        // pm_valid = 1 but sentinel 0xFFFF -> PM must be nil, never 65535
        let pmSentinel = HistoryRecord(
            flags: 0x0F, health: 0x07, seq: 2, timestamp: 1000,
            tempX10: 220, humX10: 480, co2: 550, pm25Raw: 0xFFFF, pm10Raw: 0xFFFF
        )
        let d2 = try XCTUnwrap(HistoryRecord.decode(pmSentinel.encode()))
        XCTAssertNil(d2.pm25)
        XCTAssertNil(d2.pm10)

        // th_valid = 0 and co2_valid = 0
        let thCo2Invalid = HistoryRecord(
            flags: 0x03, // time + pm valid only
            health: 0x04, seq: 3, timestamp: 1000,
            tempX10: 0, humX10: 0, co2: 0, pm25Raw: 12, pm10Raw: 18
        )
        let d3 = try XCTUnwrap(HistoryRecord.decode(thCo2Invalid.encode()))
        XCTAssertNil(d3.temp)
        XCTAssertNil(d3.hum)
        XCTAssertNil(d3.co2Value)
        XCTAssertEqual(d3.pm25, 12)
        XCTAssertEqual(d3.pm10, 18)
    }

    // MARK: - TIME_SYNC / READ_HISTORY / Header / Data / END / ACK / ABORT

    func testTimeSyncCommandAndResponse() throws {
        let cmd = HistorySyncCommand.timeSync(epoch: 0x0102_0304)
        XCTAssertEqual(Array(cmd), [0x10, 0x04, 0x03, 0x02, 0x01])

        var respBytes: [UInt8] = [0x10, 0x00]
        respBytes += le32(1_765_432_100) // epoch_now
        respBytes += le32(3600)          // uptime_now
        respBytes += le32(15)            // boot_first_seq
        respBytes += le32(120)           // latest_seq
        let resp = try XCTUnwrap(TimeSyncResponse.decode(Data(respBytes)))
        XCTAssertEqual(resp.status, 0)
        XCTAssertEqual(resp.epochNow, 1_765_432_100)
        XCTAssertEqual(resp.uptimeNow, 3600)
        XCTAssertEqual(resp.bootFirstSeq, 15)
        XCTAssertEqual(resp.latestSeq, 120)

        XCTAssertNil(TimeSyncResponse.decode(Data(respBytes.dropLast())))
        var wrongOp = respBytes
        wrongOp[0] = 0x11
        XCTAssertNil(TimeSyncResponse.decode(Data(wrongOp)))
    }

    func testReadHistoryCommandAndHeader() throws {
        let cmd = HistorySyncCommand.readHistory(sinceSeq: 0x0000_0064, maxCount: 1008)
        XCTAssertEqual(Array(cmd), [0x11, 0x64, 0x00, 0x00, 0x00, 0xF0, 0x03])

        var hdrBytes: [UInt8] = [0x11, 0x00]
        hdrBytes += le16(24)             // count
        hdrBytes += le32(10)             // first_seq
        hdrBytes += le32(33)             // latest_seq
        hdrBytes += le32(8)              // boot_first_seq
        hdrBytes += le32(1_765_432_100)  // epoch_now
        hdrBytes += le32(7200)           // uptime_now
        XCTAssertEqual(hdrBytes.count, 24)

        let hdr = try XCTUnwrap(HistoryHeader.decode(Data(hdrBytes)))
        XCTAssertEqual(hdr.status, 0)
        XCTAssertEqual(hdr.count, 24)
        XCTAssertEqual(hdr.firstSeq, 10)
        XCTAssertEqual(hdr.latestSeq, 33)
        XCTAssertEqual(hdr.bootFirstSeq, 8)
        XCTAssertEqual(hdr.epochNow, 1_765_432_100)
        XCTAssertEqual(hdr.uptimeNow, 7200)

        XCTAssertNil(HistoryHeader.decode(Data(hdrBytes.prefix(23))))
        var wrongOp = hdrBytes
        wrongOp[0] = 0x12
        XCTAssertNil(HistoryHeader.decode(Data(wrongOp)))
    }

    func testDataPacketDecodeAndValidation() throws {
        let r1 = makeRecord(seq: 10, co2: 610)
        let r2 = makeRecord(seq: 11, co2: 620)
        var pkt = Data([0x12, 0x03, 0x00, 0x02]) // packet_seq = 3, count = 2
        pkt.append(r1.encode())
        pkt.append(r2.encode())

        let decoded = try HistoryDataPacket.decode(pkt).get()
        XCTAssertEqual(decoded.packetSeq, 3)
        XCTAssertEqual(decoded.records, [r1, r2])

        // Wrong opcode
        var wrongOp = pkt
        wrongOp[0] = 0x11
        XCTAssertEqual(HistoryDataPacket.decode(wrongOp), .failure(.wrongOpcode))

        // Too short
        XCTAssertEqual(HistoryDataPacket.decode(Data([0x12, 0x00, 0x00])), .failure(.tooShort))

        // Count = 0 invalid
        XCTAssertEqual(HistoryDataPacket.decode(Data([0x12, 0x00, 0x00, 0x00])), .failure(.invalidCount(0)))

        // Count > 6 invalid
        var seven = Data([0x12, 0x00, 0x00, 0x07])
        for i in 0..<7 { seven.append(makeRecord(seq: UInt32(i + 1)).encode()) }
        XCTAssertEqual(HistoryDataPacket.decode(seven), .failure(.invalidCount(7)))

        // Truncated payload
        XCTAssertEqual(HistoryDataPacket.decode(pkt.dropLast()), .failure(.lengthMismatch(expected: 52, actual: 51)))

        // Bad CRC on second record
        var badCRC = pkt
        badCRC[4 + 24 + 22] ^= 0x01
        XCTAssertEqual(HistoryDataPacket.decode(badCRC), .failure(.invalidRecord(index: 1)))
    }

    func testEndAckAndAbortPackets() throws {
        var endBytes: [UInt8] = [0x14, 0x00]
        endBytes += le32(0x0000_03E8)
        let end = try XCTUnwrap(HistoryEnd.decode(Data(endBytes)))
        XCTAssertEqual(end.status, 0)
        XCTAssertEqual(end.lastSeq, 1000)

        XCTAssertNil(HistoryEnd.decode(Data(endBytes.prefix(5))))
        var wrongOp = endBytes
        wrongOp[0] = 0x13
        XCTAssertNil(HistoryEnd.decode(Data(wrongOp)))

        XCTAssertEqual(Array(HistorySyncCommand.ack(nextPacketSeq: 0x0104)), [0x13, 0x04, 0x01])
        XCTAssertEqual(Array(HistorySyncCommand.abort()), [0x15])
    }

    // MARK: - Helpers

    private func makeRecord(seq: UInt32, co2: UInt16 = 600) -> HistoryRecord {
        HistoryRecord(
            flags: 0x0F, health: 0x07, seq: seq, timestamp: 1_765_000_000 + seq * 600,
            tempX10: 230, humX10: 500, co2: co2, pm25Raw: 10, pm10Raw: 15
        )
    }

    private func le16(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8(v >> 8)]
    }

    private func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }
}
