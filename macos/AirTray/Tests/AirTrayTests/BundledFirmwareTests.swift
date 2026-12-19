import XCTest
@testable import AirTray

final class BundledFirmwareTests: XCTestCase {
    func testVersionParsingAndNumericComparison() throws {
        let v119 = try XCTUnwrap(FirmwareVersion("1.1.9"))
        let v1110 = try XCTUnwrap(FirmwareVersion("1.1.10"))
        let v120 = try XCTUnwrap(FirmwareVersion("1.2.0"))
        let v200 = try XCTUnwrap(FirmwareVersion("2.0.0"))
        let v116 = try XCTUnwrap(FirmwareVersion(" 1.1.6\n"))

        XCTAssertTrue(v116 < v119)
        XCTAssertTrue(v119 < v1110) // 数值比较，不是字符串比较
        XCTAssertTrue(v1110 < v120)
        XCTAssertTrue(v120 < v200)
        XCTAssertEqual(v119, FirmwareVersion(major: 1, minor: 1, patch: 9))
        XCTAssertEqual(v1110.description, "1.1.10")

        XCTAssertNil(FirmwareVersion(nil))
        XCTAssertNil(FirmwareVersion(""))
        XCTAssertNil(FirmwareVersion("1.1"))
        XCTAssertNil(FirmwareVersion("1.1.9.1"))
        XCTAssertNil(FirmwareVersion("v1.1.9"))
        XCTAssertNil(FirmwareVersion("1.1.x"))
    }

    func testLoadValidatesHeaderSizeAndVersion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var good = Data(repeating: 0x00, count: 2048)
        good[0] = 0xE9
        let goodURL = dir.appendingPathComponent("good.bin")
        try good.write(to: goodURL)

        let fw = try XCTUnwrap(BundledFirmware.load(binaryURL: goodURL, versionText: "1.1.9\n"))
        XCTAssertEqual(fw.version, FirmwareVersion(major: 1, minor: 1, patch: 9))
        XCTAssertEqual(fw.size, 2048)
        XCTAssertEqual(fw.url, goodURL)

        var badMagic = good
        badMagic[0] = 0x00
        let badURL = dir.appendingPathComponent("bad.bin")
        try badMagic.write(to: badURL)
        XCTAssertNil(BundledFirmware.load(binaryURL: badURL, versionText: "1.1.9"))

        let tinyURL = dir.appendingPathComponent("tiny.bin")
        try Data([0xE9, 0x01, 0x02]).write(to: tinyURL)
        XCTAssertNil(BundledFirmware.load(binaryURL: tinyURL, versionText: "1.1.9"))

        XCTAssertNil(BundledFirmware.load(binaryURL: goodURL, versionText: "not-a-version"))
        XCTAssertNil(BundledFirmware.load(binaryURL: dir.appendingPathComponent("missing.bin"), versionText: "1.1.9"))
    }

    func testUpdateActionForDeviceVersion() throws {
        let fw = BundledFirmware(url: URL(fileURLWithPath: "/tmp/x.bin"),
                                 version: FirmwareVersion(major: 1, minor: 1, patch: 9), size: 2048)
        XCTAssertEqual(fw.action(forDeviceVersion: "1.1.6"), .upgrade)
        XCTAssertEqual(fw.action(forDeviceVersion: "1.1.8"), .upgrade)
        XCTAssertEqual(fw.action(forDeviceVersion: "1.1.9"), .reinstall)
        XCTAssertEqual(fw.action(forDeviceVersion: nil), .reinstall)
        XCTAssertEqual(fw.action(forDeviceVersion: "1.1.10"), .newerOnDevice)
        XCTAssertEqual(fw.action(forDeviceVersion: "1.2.0"), .newerOnDevice)
    }
}
