import Foundation

/// CRC-16/CCITT-FALSE: poly 0x1021, init 0xFFFF, no reflection, no xorout.
enum HistorySyncCRC {
    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}

/// 固件 Flash 原始历史记录（固定 24 字节，小端）
struct HistoryRecord: Equatable {
    static let size = 24
    static let commitByte: UInt8 = 0x7E
    static let formatVersion: UInt8 = 1

    static let flagTimeValid: UInt8 = 0x01
    static let flagPMValid: UInt8 = 0x02
    static let flagTHValid: UInt8 = 0x04
    static let flagCO2Valid: UInt8 = 0x08

    let flags: UInt8
    let health: UInt8
    let seq: UInt32
    let timestamp: UInt32
    let tempX10: Int16
    let humX10: UInt16
    let co2: UInt16
    let pm25Raw: UInt16
    let pm10Raw: UInt16

    var timeValid: Bool { (flags & Self.flagTimeValid) != 0 }
    var pmValid: Bool { (flags & Self.flagPMValid) != 0 }
    var thValid: Bool { (flags & Self.flagTHValid) != 0 }
    var co2Valid: Bool { (flags & Self.flagCO2Valid) != 0 }

    var temp: Double? {
        guard thValid else { return nil }
        return Double(tempX10) / 10.0
    }

    var hum: Double? {
        guard thValid, humX10 != 0xFFFF else { return nil }
        return Double(humX10) / 10.0
    }

    var co2Value: Int? {
        guard co2Valid, co2 != 0xFFFF, co2 > 0 else { return nil }
        return Int(co2)
    }

    var pm25: Int? {
        guard pmValid, pm25Raw != 0xFFFF else { return nil }
        return Int(pm25Raw)
    }

    var pm10: Int? {
        guard pmValid, pm10Raw != 0xFFFF else { return nil }
        return Int(pm10Raw)
    }

    var hasAnyValidMetric: Bool {
        temp != nil || hum != nil || co2Value != nil || pm25 != nil || pm10 != nil
    }

    func encode() -> Data {
        var b = [UInt8](repeating: 0, count: Self.size)
        b[0] = Self.commitByte
        b[1] = flags
        b[2] = Self.formatVersion
        b[3] = health
        writeLE32(seq, into: &b, at: 4)
        writeLE32(timestamp, into: &b, at: 8)
        writeLE16(UInt16(bitPattern: tempX10), into: &b, at: 12)
        writeLE16(humX10, into: &b, at: 14)
        writeLE16(co2, into: &b, at: 16)
        writeLE16(pm25Raw, into: &b, at: 18)
        writeLE16(pm10Raw, into: &b, at: 20)
        let crc = HistorySyncCRC.crc16(Data(b[1...21]))
        writeLE16(crc, into: &b, at: 22)
        return Data(b)
    }

    static func decode(_ data: Data) -> HistoryRecord? {
        guard data.count == size else { return nil }
        let b = [UInt8](data)
        guard b[0] == commitByte, b[2] == formatVersion else { return nil }
        let expectedCRC = readLE16(b, at: 22)
        let actualCRC = HistorySyncCRC.crc16(Data(b[1...21]))
        guard expectedCRC == actualCRC else { return nil }
        return HistoryRecord(
            flags: b[1],
            health: b[3],
            seq: readLE32(b, at: 4),
            timestamp: readLE32(b, at: 8),
            tempX10: Int16(bitPattern: readLE16(b, at: 12)),
            humX10: readLE16(b, at: 14),
            co2: readLE16(b, at: 16),
            pm25Raw: readLE16(b, at: 18),
            pm10Raw: readLE16(b, at: 20)
        )
    }
}

/// 0xDA20 UI 状态同步响应（18B）
struct TimeSyncResponse: Equatable {
    let status: UInt8
    let epochNow: UInt32
    let uptimeNow: UInt32
    let bootFirstSeq: UInt32
    let latestSeq: UInt32

    static let opcode: UInt8 = 0x10
    static let size = 18

    static func decode(_ data: Data) -> TimeSyncResponse? {
        guard data.count == size else { return nil }
        let b = [UInt8](data)
        guard b[0] == opcode else { return nil }
        return TimeSyncResponse(
            status: b[1],
            epochNow: readLE32(b, at: 2),
            uptimeNow: readLE32(b, at: 6),
            bootFirstSeq: readLE32(b, at: 10),
            latestSeq: readLE32(b, at: 14)
        )
    }
}

/// 0xDA20 历史读取 Header（24B）
struct HistoryHeader: Equatable {
    static let opcode: UInt8 = 0x11
    static let size = 24
    static let statusOK: UInt8 = 0
    static let statusCursorReset: UInt8 = 3

    let status: UInt8
    let count: UInt16
    let firstSeq: UInt32
    let latestSeq: UInt32
    let bootFirstSeq: UInt32
    let epochNow: UInt32
    let uptimeNow: UInt32

    var mergeContext: HistoryMergeContext {
        HistoryMergeContext(bootFirstSeq: bootFirstSeq, epochNow: epochNow, uptimeNow: uptimeNow)
    }

    static func decode(_ data: Data) -> HistoryHeader? {
        guard data.count == size else { return nil }
        let b = [UInt8](data)
        guard b[0] == opcode else { return nil }
        return HistoryHeader(
            status: b[1],
            count: readLE16(b, at: 2),
            firstSeq: readLE32(b, at: 4),
            latestSeq: readLE32(b, at: 8),
            bootFirstSeq: readLE32(b, at: 12),
            epochNow: readLE32(b, at: 16),
            uptimeNow: readLE32(b, at: 20)
        )
    }
}

/// 0xDA20 历史数据包：[0x12][packet_seq u16][count u8][count * 24B]
struct HistoryDataPacket: Equatable {
    static let opcode: UInt8 = 0x12
    static let maxRecordsPerPacket = 6

    enum DecodeError: Error, Equatable {
        case tooShort
        case wrongOpcode
        case invalidCount(UInt8)
        case lengthMismatch(expected: Int, actual: Int)
        case invalidRecord(index: Int)
    }

    let packetSeq: UInt16
    let records: [HistoryRecord]

    static func decode(_ data: Data) -> Result<HistoryDataPacket, DecodeError> {
        guard data.count >= 4 else { return .failure(.tooShort) }
        let b = [UInt8](data)
        guard b[0] == opcode else { return .failure(.wrongOpcode) }
        let count = b[3]
        guard count >= 1, Int(count) <= maxRecordsPerPacket else {
            return .failure(.invalidCount(count))
        }
        let expectedLength = 4 + Int(count) * HistoryRecord.size
        guard b.count == expectedLength else {
            return .failure(.lengthMismatch(expected: expectedLength, actual: b.count))
        }
        var records: [HistoryRecord] = []
        records.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            let start = 4 + i * HistoryRecord.size
            let slice = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + HistoryRecord.size))
            guard let rec = HistoryRecord.decode(slice) else {
                return .failure(.invalidRecord(index: i))
            }
            records.append(rec)
        }
        return .success(HistoryDataPacket(packetSeq: readLE16(b, at: 1), records: records))
    }
}

/// 0xDA20 传输结束包（6B）：[0x14][status][last_seq u32]
struct HistoryEnd: Equatable {
    static let opcode: UInt8 = 0x14
    static let size = 6

    let status: UInt8
    let lastSeq: UInt32

    static func decode(_ data: Data) -> HistoryEnd? {
        guard data.count == size else { return nil }
        let b = [UInt8](data)
        guard b[0] == opcode else { return nil }
        return HistoryEnd(status: b[1], lastSeq: readLE32(b, at: 2))
    }
}

/// Mac -> 设备命令编码
enum HistorySyncCommand {
    static let maxRecordsPerRequest: UInt16 = 1008 // 7 天 * 24 小时 * 6 条/小时

    static func timeSync(epoch: UInt32) -> Data {
        var b: [UInt8] = [0x10]
        appendLE32(epoch, to: &b)
        return Data(b)
    }

    static func readHistory(sinceSeq: UInt32, maxCount: UInt16 = maxRecordsPerRequest) -> Data {
        var b: [UInt8] = [0x11]
        appendLE32(sinceSeq, to: &b)
        appendLE16(maxCount, to: &b)
        return Data(b)
    }

    static func ack(nextPacketSeq: UInt16) -> Data {
        var b: [UInt8] = [0x13]
        appendLE16(nextPacketSeq, to: &b)
        return Data(b)
    }

    static func abort() -> Data {
        Data([0x15])
    }
}

// MARK: - Little-endian helpers

@inline(__always)
private func readLE16(_ b: [UInt8], at i: Int) -> UInt16 {
    UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
}

@inline(__always)
private func readLE32(_ b: [UInt8], at i: Int) -> UInt32 {
    UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
}

@inline(__always)
private func writeLE16(_ v: UInt16, into b: inout [UInt8], at i: Int) {
    b[i] = UInt8(v & 0xFF)
    b[i + 1] = UInt8((v >> 8) & 0xFF)
}

@inline(__always)
private func writeLE32(_ v: UInt32, into b: inout [UInt8], at i: Int) {
    b[i] = UInt8(v & 0xFF)
    b[i + 1] = UInt8((v >> 8) & 0xFF)
    b[i + 2] = UInt8((v >> 16) & 0xFF)
    b[i + 3] = UInt8((v >> 24) & 0xFF)
}

@inline(__always)
private func appendLE16(_ v: UInt16, to b: inout [UInt8]) {
    b.append(UInt8(v & 0xFF))
    b.append(UInt8((v >> 8) & 0xFF))
}

@inline(__always)
private func appendLE32(_ v: UInt32, to b: inout [UInt8]) {
    b.append(UInt8(v & 0xFF))
    b.append(UInt8((v >> 8) & 0xFF))
    b.append(UInt8((v >> 16) & 0xFF))
    b.append(UInt8((v >> 24) & 0xFF))
}
