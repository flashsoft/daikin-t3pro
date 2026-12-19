import XCTest
@testable import AirTray

@MainActor
final class SensorStoreSelectionTests: XCTestCase {
    private let home = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let office = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let lab = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    func testUnavailableSavedDeviceActivatesDiscoveredDevice() {
        withStore(savedDeviceID: home) { store, defaults in
            let now = Date()
            store.ingest(packet(co2: 612, seq: 1), deviceID: office, at: now)

            XCTAssertEqual(store.selectedDeviceID, office)
            XCTAssertEqual(store.latest?.co2, 612)
            XCTAssertEqual(defaults.string(forKey: "selected_device_id"), office.uuidString)
        }
    }

    func testOfflineSelectedDeviceFailsOverOnAdvertisement() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(1))
            XCTAssertEqual(store.selectedDeviceID, home)

            store.ingest(packet(co2: 590, seq: 2), deviceID: office, at: t0.addingTimeInterval(20))

            XCTAssertEqual(store.selectedDeviceID, office)
            XCTAssertEqual(store.latest?.co2, 590)
        }
    }

    func testOfflineDeviceFailsOverAtTimeoutWithoutNewAdvertisement() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(5))

            store.refreshSelection(at: t0.addingTimeInterval(14.9))
            XCTAssertEqual(store.selectedDeviceID, home)

            store.refreshSelection(at: t0.addingTimeInterval(15))
            XCTAssertEqual(store.selectedDeviceID, office)
            XCTAssertEqual(store.latest?.co2, 580)
        }
    }

    func testOnlineSelectionDoesNotFlapWhenAnotherDeviceIsMoreRecent() {
        withStore(savedDeviceID: home) { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(1))
            store.refreshSelection(at: t0.addingTimeInterval(2))
            XCTAssertEqual(store.selectedDeviceID, home)

            store.selectDevice(office, at: t0.addingTimeInterval(2))
            store.ingest(packet(co2: 645, seq: 2), deviceID: home, at: t0.addingTimeInterval(3))
            store.refreshSelection(at: t0.addingTimeInterval(4))
            XCTAssertEqual(store.selectedDeviceID, office)
        }
    }

    func testFailoverChoosesMostRecentlySeenOnlineDevice() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(3))
            store.ingest(packet(co2: 510, seq: 1), deviceID: lab, at: t0.addingTimeInterval(5))

            store.refreshSelection(at: t0.addingTimeInterval(16))

            XCTAssertEqual(store.selectedDeviceID, lab)
            XCTAssertEqual(store.latest?.co2, 510)
        }
    }

    func testFailoverBreaksTimestampTiesByDiscoveryOrder() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(4))
            store.ingest(packet(co2: 510, seq: 1), deviceID: lab, at: t0.addingTimeInterval(4))

            store.refreshSelection(at: t0.addingTimeInterval(16))

            XCTAssertEqual(store.selectedDeviceID, office)
        }
    }

    func testAllOfflineKeepsCachedDeviceUntilOneReturns() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(1))

            store.refreshSelection(at: t0.addingTimeInterval(30))
            XCTAssertEqual(store.selectedDeviceID, home)
            XCTAssertEqual(store.latest?.co2, 640)
            XCTAssertEqual(store.selectedDevice?.isOnline(at: t0.addingTimeInterval(30)), false)

            store.ingest(packet(co2: 590, seq: 2), deviceID: office, at: t0.addingTimeInterval(31))
            XCTAssertEqual(store.selectedDeviceID, office)
            XCTAssertEqual(store.latest?.co2, 590)
        }
    }

    func testDuplicateSequenceStillActivatesAvailableDevice() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(1))

            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(20))

            XCTAssertEqual(store.selectedDeviceID, office)
            XCTAssertEqual(store.latest?.co2, 580)
        }
    }

    func testManualOfflineInspectionKeepsCacheUntilDeviceReturns() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0)
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0.addingTimeInterval(5))
            store.refreshSelection(at: t0.addingTimeInterval(16))
            XCTAssertEqual(store.selectedDeviceID, home)

            store.selectDevice(office, at: t0.addingTimeInterval(17))
            store.refreshSelection(at: t0.addingTimeInterval(18))
            XCTAssertEqual(store.selectedDeviceID, office)
            XCTAssertEqual(store.latest?.co2, 580)

            store.ingest(packet(co2: 585, seq: 2), deviceID: office, at: t0.addingTimeInterval(19))
            store.ingest(packet(co2: 645, seq: 2), deviceID: home, at: t0.addingTimeInterval(21))
            store.refreshSelection(at: t0.addingTimeInterval(35))
            XCTAssertEqual(store.selectedDeviceID, home)
        }
    }

    func testSelectionLockedDuringCalibrationAndOTA() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(5))

            store.calibrating = true
            store.refreshSelection(at: t0.addingTimeInterval(16))
            store.selectDevice(office, at: t0.addingTimeInterval(16))
            XCTAssertEqual(store.selectedDeviceID, home)
            store.calibrating = false

            let ota = OTAManager()
            store.otaManager = ota
            ota.inProgress = true
            store.refreshSelection(at: t0.addingTimeInterval(17))
            store.selectDevice(office, at: t0.addingTimeInterval(17))
            XCTAssertEqual(store.selectedDeviceID, home)

            ota.inProgress = false
            store.refreshSelection(at: t0.addingTimeInterval(17))
            XCTAssertEqual(store.selectedDeviceID, office)
        }
    }

    func testMalformedAdvertisementsDoNotActivateDevice() {
        withStore(savedDeviceID: home) { store, _ in
            let now = Date()
            var wrongMagic = packet(co2: 612, seq: 1)
            wrongMagic[0] = 0x00
            var wrongVersion = packet(co2: 612, seq: 1)
            wrongVersion[1] = 0x02

            store.ingest(Data([0xD1, 0x01]), deviceID: office, at: now)
            store.ingest(wrongMagic, deviceID: office, at: now)
            store.ingest(wrongVersion, deviceID: office, at: now)
            store.refreshSelection(at: now)

            XCTAssertTrue(store.devices.isEmpty)
            XCTAssertEqual(store.selectedDeviceID, home)
            XCTAssertNil(store.latest)

            store.ingest(packet(co2: 612, seq: 1), deviceID: office, at: now)
            XCTAssertEqual(store.selectedDeviceID, office)
        }
    }

    func testRestartKeepsOfflineKnownDevicesSelectable() {
        withStore { store, defaults in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(1))
            store.renameDevice(home, alias: "家")
            store.renameDevice(office, alias: "办公室")

            let restarted = SensorStore(defaults: defaults, startsServices: false)
            XCTAssertEqual(restarted.deviceOrder, [home, office])
            XCTAssertEqual(restarted.devices[office]?.alias, "办公室")
            XCTAssertEqual(restarted.devices[office]?.isOnline, false)
            XCTAssertEqual(restarted.devices[office]?.history.last?.co2, 580)

            restarted.selectDevice(office)
            restarted.ingest(packet(co2: 645, seq: 2), deviceID: home, at: Date())
            restarted.refreshSelection()
            XCTAssertEqual(restarted.selectedDeviceID, office)

            restarted.selectDevice(home)
            XCTAssertEqual(restarted.selectedDeviceID, home)
        }
    }

    func testRestartDefaultsToReachableDeviceWhileKeepingOfflineDeviceInList() {
        withStore(savedDeviceID: office, aliases: [home: "家", office: "办公室"]) { store, _ in
            XCTAssertEqual(Set(store.deviceOrder), Set([home, office]))
            XCTAssertEqual(store.devices[office]?.isOnline, false)

            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: Date())
            XCTAssertEqual(store.selectedDeviceID, home)
            XCTAssertNotNil(store.devices[office])

            store.selectDevice(office)
            store.refreshSelection()
            XCTAssertEqual(store.selectedDeviceID, office)
        }
    }

    func testRestartRestoresHistoryOnlyDeviceAndIgnoresLegacyHistoryKey() {
        withStore { store, defaults in
            store.ingest(packet(co2: 588, seq: 1), deviceID: office, at: Date())
            defaults.set([["t": Date().timeIntervalSince1970, "co2": 700]], forKey: "air_history_v1")

            let restarted = SensorStore(defaults: defaults, startsServices: false)
            XCTAssertEqual(restarted.deviceOrder, [office])
            XCTAssertEqual(restarted.devices[office]?.history.last?.co2, 588)
            XCTAssertNil(restarted.devices[office]?.latest)
            XCTAssertEqual(restarted.devices[office]?.isOnline, false)
        }
    }

    func testMissingSavedDeviceFallsBackToKnownOfflineCache() {
        withStore(savedDeviceID: lab, aliases: [home: "家"]) { store, defaults in
            store.refreshSelection()
            XCTAssertEqual(store.selectedDeviceID, home)
            XCTAssertEqual(defaults.string(forKey: "selected_device_id"), home.uuidString)
        }
    }

    func testSelectionLockIgnoresOtherDevicesAdvertisements() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0.addingTimeInterval(5))

            store.calibrating = true
            store.ingest(packet(co2: 585, seq: 2), deviceID: office, at: t0.addingTimeInterval(16))
            XCTAssertEqual(store.selectedDeviceID, home)

            store.calibrating = false
            store.ingest(packet(co2: 590, seq: 3), deviceID: office, at: t0.addingTimeInterval(17))
            XCTAssertEqual(store.selectedDeviceID, office)
        }
    }

    func testCalibrationAndUnbindRejectSwitchedConfirmationTarget() {
        withStore { store, _ in
            let now = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: now)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: now)
            store.selectDevice(office, at: now)

            store.calibrateCO2(ppm: 420, for: home)
            XCTAssertFalse(store.calibrating)
            XCTAssertEqual(store.calibrationMessage, "设备已切换，请重试")

            store.calibrationMessage = nil
            store.unbindMijia(for: home)
            XCTAssertFalse(store.calibrating)
            XCTAssertEqual(store.calibrationMessage, "设备已切换，请重试")
        }
    }

    func testCO2SettlingStaysWithCalibratedDeviceAcrossSelection() {
        withStore { store, _ in
            let t0 = Date()
            store.ingest(packet(co2: 640, seq: 1), deviceID: home, at: t0)
            store.ingest(packet(co2: 580, seq: 1), deviceID: office, at: t0)
            store.selectDevice(home, at: t0)
            store.markCO2Settling(for: home, at: t0)

            XCTAssertTrue(store.isCO2Settling(at: t0.addingTimeInterval(10)))
            store.selectDevice(office, at: t0.addingTimeInterval(10))
            XCTAssertFalse(store.isCO2Settling(at: t0.addingTimeInterval(10)))
            store.selectDevice(home, at: t0.addingTimeInterval(10))
            XCTAssertTrue(store.isCO2Settling(at: t0.addingTimeInterval(10)))
            XCTAssertFalse(store.isCO2Settling(at: t0.addingTimeInterval(61)))
        }
    }

    func testManualSelectionSwitchesBetweenOfflineDevicesAndIgnoresUnknownID() {
        withStore(aliases: [home: "家", office: "办公室"]) { store, _ in
            store.selectDevice(office)
            XCTAssertEqual(store.selectedDeviceID, office)
            store.selectDevice(home)
            XCTAssertEqual(store.selectedDeviceID, home)
            store.selectDevice(lab)
            store.selectDevice(nil)
            XCTAssertEqual(store.selectedDeviceID, home)
        }
    }

    private func withStore(savedDeviceID: UUID? = nil,
                           aliases: [UUID: String] = [:],
                           _ body: (SensorStore, UserDefaults) -> Void) {
        let suite = "com.daikin.airtray.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        if let savedDeviceID {
            defaults.set(savedDeviceID.uuidString, forKey: "selected_device_id")
        }
        if !aliases.isEmpty {
            defaults.set(Dictionary(uniqueKeysWithValues: aliases.map { ($0.key.uuidString, $0.value) }),
                         forKey: "device_aliases")
        }
        let store = SensorStore(defaults: defaults, startsServices: false)
        body(store, defaults)
    }

    private func packet(co2: UInt16, seq: UInt16) -> Data {
        var bytes: [UInt8] = [
            0xD1, 0x01,
            0xEB, 0x00, // 23.5 ℃
            0xF4, 0x01, // 50.0 %
            0, 0,       // CO₂
            12, 0,      // PM2.5
            18, 0,      // PM10
            0xFF, 0xFF, // 无甲醛模块
            90,         // 电量
            0x07,       // 传感器健康
            0x0D,       // 已绑定、OTA 可用、ota_0
            0, 0,       // seq
            1, 1, 7     // 固件版本
        ]
        bytes[6] = UInt8(co2 & 0xFF)
        bytes[7] = UInt8(co2 >> 8)
        bytes[17] = UInt8(seq & 0xFF)
        bytes[18] = UInt8(seq >> 8)
        return Data(bytes)
    }
}
