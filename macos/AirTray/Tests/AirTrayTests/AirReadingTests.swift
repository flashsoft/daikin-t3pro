import XCTest
@testable import AirTray

final class AirReadingTests: XCTestCase {
    func testOTACapabilityReportingStartsAtV117() {
        XCTAssertFalse(makeReading(fw: nil, otaReady: false).reportsOTACapability)
        XCTAssertFalse(makeReading(fw: "1.1.6", otaReady: false).reportsOTACapability)
        XCTAssertTrue(makeReading(fw: "1.1.7", otaReady: true).reportsOTACapability)
        XCTAssertTrue(makeReading(fw: "1.1.9", otaReady: true).reportsOTACapability)
        XCTAssertTrue(makeReading(fw: "1.2.0", otaReady: true).reportsOTACapability)
        XCTAssertTrue(makeReading(fw: "2.0.0", otaReady: true).reportsOTACapability)
        XCTAssertFalse(makeReading(fw: "1.1", otaReady: true).reportsOTACapability)
    }

    /// v1.1.6 等旧固件不上报 bit2（恒为 0），不能误判为不支持 OTA；v1.1.7+ 明确上报 0 才禁止。
    func testLegacyFirmwareWithoutCapabilityBitCanStillAttemptOTA() {
        XCTAssertTrue(makeReading(fw: "1.1.6", otaReady: false).canAttemptOTA)
        XCTAssertTrue(makeReading(fw: "1.1.9", otaReady: true).canAttemptOTA)
        XCTAssertFalse(makeReading(fw: "1.1.7", otaReady: false).canAttemptOTA)
    }

    private func makeReading(fw: String?, otaReady: Bool) -> AirReading {
        AirReading(date: Date(), seq: 1, temp: 23, hum: 50, co2: 600, pm25: 5, pm10: 6,
                   hcho: nil, battery: 90, health: 7, bound: true, fwVersion: fw,
                   otaReady: otaReady, bootSlot: 0)
    }
}
