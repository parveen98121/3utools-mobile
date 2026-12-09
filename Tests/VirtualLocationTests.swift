import XCTest
@testable import ThreeUTools

@MainActor
final class VirtualLocationManagerTests: XCTestCase {
    /// A separate, empty store for each test, so tests never see each other's data or the app's.
    private var defaults: UserDefaults {
        if let existing = store { return existing }
        let suite = "virtual-location-tests-\(UUID().uuidString)"
        let fresh = UserDefaults(suiteName: suite)!
        store = fresh
        return fresh
    }

    private var store: UserDefaults?

    func testStartsInactive() {
        let manager = VirtualLocationManager(defaults: defaults)
        XCTAssertFalse(manager.isActive)
        XCTAssertNil(manager.current)
    }

    func testSetStoresValidatedLocation() {
        let manager = VirtualLocationManager(defaults: defaults)
        XCTAssertTrue(manager.set(name: "New Delhi", address: "India", latitude: 28.6139, longitude: 77.2090))
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.current?.name, "New Delhi")
        XCTAssertEqual(manager.current?.point, Coordinate(latitude: 28.6139, longitude: 77.2090))
    }

    func testOutOfRangeCoordinatesAreRejectedAndStateIsKept() {
        let manager = VirtualLocationManager(defaults: defaults)
        XCTAssertFalse(manager.set(name: "Bad", address: "", latitude: 95, longitude: 10))
        XCTAssertFalse(manager.isActive)

        manager.set(name: "Good", address: "", latitude: 10, longitude: 10)
        XCTAssertFalse(manager.set(name: "Bad", address: "", latitude: 10, longitude: 200))
        XCTAssertEqual(manager.current?.name, "Good")
    }

    func testEmptyNameGetsADefault() {
        let manager = VirtualLocationManager(defaults: defaults)
        manager.set(name: "", address: "", latitude: 1, longitude: 2)
        XCTAssertEqual(manager.current?.name, "Virtual location")
    }

    func testLocationSurvivesReopeningTheApp() {
        VirtualLocationManager(defaults: defaults).set(name: "Mumbai", address: "", latitude: 19.0760, longitude: 72.8777)
        let reopened = VirtualLocationManager(defaults: defaults)
        XCTAssertEqual(reopened.current?.name, "Mumbai")
        XCTAssertEqual(reopened.current?.latitude, 19.0760)
    }

    func testRestoreClearsStateAndStorage() {
        let manager = VirtualLocationManager(defaults: defaults)
        manager.set(name: "Mumbai", address: "", latitude: 19.0760, longitude: 72.8777)
        manager.restore()
        XCTAssertFalse(manager.isActive)
        XCTAssertNil(VirtualLocationManager(defaults: defaults).current)
    }

    func testEffectiveLocationPrefersVirtualThenActual() {
        let manager = VirtualLocationManager(defaults: defaults)
        let actual = Coordinate(latitude: 1, longitude: 1)
        XCTAssertEqual(manager.effectiveLocation(actual: actual), actual)
        XCTAssertNil(manager.effectiveLocation(actual: nil))

        manager.set(name: "A", address: "", latitude: 5, longitude: 6)
        XCTAssertEqual(manager.effectiveLocation(actual: actual), Coordinate(latitude: 5, longitude: 6))
        XCTAssertEqual(manager.effectiveLocation(actual: nil), Coordinate(latitude: 5, longitude: 6))
    }

    func testDistanceFromActualNeedsBothLocations() {
        let manager = VirtualLocationManager(defaults: defaults)
        XCTAssertNil(manager.distanceFromActual(Coordinate(latitude: 0, longitude: 0)))
        manager.set(name: "A", address: "", latitude: 0, longitude: 1)
        XCTAssertNil(manager.distanceFromActual(nil))
        let metres = manager.distanceFromActual(Coordinate(latitude: 0, longitude: 0))
        XCTAssertEqual(metres ?? 0, 111_195, accuracy: 200)
    }
}

final class GeoMathTests: XCTestCase {
    func testDistanceBetweenSamePointIsZero() {
        let point = Coordinate(latitude: 28.6139, longitude: 77.2090)
        XCTAssertEqual(GeoMath.distance(from: point, to: point), 0, accuracy: 0.001)
    }

    func testDelhiToMumbaiIsAbout1150Kilometres() {
        let delhi = Coordinate(latitude: 28.6139, longitude: 77.2090)
        let mumbai = Coordinate(latitude: 19.0760, longitude: 72.8777)
        XCTAssertEqual(GeoMath.distance(from: delhi, to: mumbai), 1_150_000, accuracy: 15_000)
    }

    func testDistanceText() {
        XCTAssertEqual(GeoMath.distanceText(850), "850 m")
        XCTAssertEqual(GeoMath.distanceText(2740), "2.7 km")
        XCTAssertEqual(GeoMath.distanceText(1_150_000), "1150 km")
    }
}

@MainActor
final class LocationHistoryManagerTests: XCTestCase {
    func testMatchesUsesATightTolerance() {
        let saved = SavedLocation(name: "A", address: "", latitude: 10, longitude: 20)
        XCTAssertTrue(LocationHistoryManager.matches(saved, latitude: 10.000001, longitude: 20.000001))
        XCTAssertFalse(LocationHistoryManager.matches(saved, latitude: 10.001, longitude: 20))
    }

    func testRecentsAreNewestFirstAndLimited() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let saved = (0..<5).map {
            SavedLocation(name: "P\($0)", address: "", latitude: Double($0), longitude: 0,
                          date: base.addingTimeInterval(Double($0) * 60))
        }
        let recents = LocationHistoryManager.recents(from: saved, limit: 3)
        XCTAssertEqual(recents.map(\.name), ["P4", "P3", "P2"])
    }
}

final class DeveloperImageStoreTests: XCTestCase {
    func testCryptexIsUsedFromIOS26Point4() {
        XCTAssertFalse(DeveloperImageStore.usesCryptex(major: 17, minor: 6))
        XCTAssertFalse(DeveloperImageStore.usesCryptex(major: 26, minor: 3))
        XCTAssertTrue(DeveloperImageStore.usesCryptex(major: 26, minor: 4))
        XCTAssertTrue(DeveloperImageStore.usesCryptex(major: 27, minor: 0))
    }

    func testFileListsMatchTheImageKind() {
        XCTAssertEqual(DeveloperImageStore.fileNames(cryptex: false),
                       ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"])
        XCTAssertEqual(DeveloperImageStore.fileNames(cryptex: true).count, 5)
        XCTAssertTrue(DeveloperImageStore.fileNames(cryptex: true).contains("Image.dmg.root_hash"))
    }

    func testDownloadAddressesAndFoldersDifferByKind() {
        let personalized = DeveloperImageStore.downloadURL(for: "Image.dmg", cryptex: false)
        let cryptex = DeveloperImageStore.downloadURL(for: "Image.dmg", cryptex: true)
        XCTAssertEqual(personalized.scheme, "https")
        XCTAssertTrue(personalized.absoluteString.hasSuffix("Xcode_iOS_DDI_Personalized/Image.dmg"))
        XCTAssertTrue(cryptex.absoluteString.hasSuffix("Xcode_iOS_DDI_Cryptex/Image.dmg"))
        XCTAssertNotEqual(DeveloperImageStore.folder(cryptex: true), DeveloperImageStore.folder(cryptex: false))
    }
}

final class GPSNetworkStateTests: XCTestCase {
    func testWiFiWinsWhenBothAreUp() {
        XCTAssertEqual(GPSNetworkState.from(wifiAddress: "192.168.1.5", cellularAddress: "10.20.30.40"), .wifi)
        XCTAssertEqual(GPSNetworkState.from(wifiAddress: "192.168.1.5", cellularAddress: nil), .wifi)
    }

    func testMobileDataOnlyIsRecognised() {
        let state = GPSNetworkState.from(wifiAddress: nil, cellularAddress: "10.20.30.40")
        XCTAssertEqual(state, .mobileDataOnly)
        XCTAssertNotNil(state.connectionAdvice)
    }

    func testOnlyMobileDataGetsConnectionAdvice() {
        XCTAssertEqual(GPSNetworkState.from(wifiAddress: nil, cellularAddress: nil), .noNetwork)
        XCTAssertNil(GPSNetworkState.noNetwork.connectionAdvice)
        XCTAssertNil(GPSNetworkState.wifi.connectionAdvice)
    }
}

final class RemotePairingPortTests: XCTestCase {
    func testAnnouncedPortIsTriedFirst() {
        let list = RemotePairingPort.candidates(discovered: 50123, saved: 49200) { $0 == 49200 ? .open : .refused }
        XCTAssertEqual(list.map(\.port), [50123, 49200])
    }

    func testSavedPortIsUsedWhenNothingIsAnnounced() {
        // This is the mobile data case: Bonjour finds nothing, but the service is still on last time's port.
        let list = RemotePairingPort.candidates(discovered: nil, saved: 50123) { $0 == 50123 ? .open : .refused }
        XCTAssertEqual(list.map(\.port), [50123])
    }

    func testServiceIsFoundByLookingWhenNothingIsKnown() {
        let list = RemotePairingPort.candidates(discovered: nil, saved: nil) { $0 == 49170 ? .open : .refused }
        XCTAssertEqual(list.map(\.port), [49170])
    }

    func testFallsBackToAGuessWhenNothingAnswers() {
        let list = RemotePairingPort.candidates(discovered: nil, saved: nil) { _ in .refused }
        XCTAssertEqual(list.map(\.port), [RemotePairingPort.usual])
    }

    func testScanStopsWhenThePhoneStopsAnswering() {
        var asked = 0
        let open = RemotePairingPort.scan { _ in
            asked += 1
            return .timedOut
        }
        XCTAssertTrue(open.isEmpty)
        XCTAssertEqual(asked, 3)
    }

    func testProbeResultsAreClassified() {
        XCTAssertEqual(PortProbe.classify(0), .open)
        XCTAssertEqual(PortProbe.classify(ECONNREFUSED), .refused)
        XCTAssertEqual(PortProbe.classify(ETIMEDOUT), .timedOut)
        XCTAssertEqual(PortProbe.classify(ENETUNREACH), .failed(ENETUNREACH))
    }

    func testConclusionNamesTheStepThatFails() {
        func conclusion(vpn: Bool = true, viaVPN: PortProbe.Result = .refused, direct: PortProbe.Result? = nil,
                        lockdown: PortProbe.Result = .refused, secure: Bool? = nil) -> String {
            GPSConnectionTest.conclusion(vpnConnected: vpn, port: 57043, viaVPN: viaVPN, direct: direct, lockdown: lockdown,
                                         secureWorked: secure, secureDetail: "bad key", network: .mobileDataOnly)
        }
        XCTAssertTrue(conclusion(viaVPN: .open, secure: true).contains("connection works"))
        XCTAssertTrue(conclusion(vpn: false).contains("LocalDevVPN is not connected"))
        XCTAssertTrue(conclusion(viaVPN: .open, secure: false).contains("pairing file"))
        XCTAssertTrue(conclusion(direct: .open, secure: false).contains("bad key"))
        // The VPN loop works but the announced service does not accept the connection: an iOS limit.
        XCTAssertTrue(conclusion(lockdown: .open).contains("inside iOS"))
        // Nothing comes back at all: the stop is in the VPN, not in iOS.
        XCTAssertTrue(conclusion(viaVPN: .timedOut, lockdown: .timedOut).contains("inside the VPN's loop"))
        XCTAssertTrue(conclusion().contains("refuses it on every port"))
    }

    func testVPNRouteComesFirstAndTheAnnouncedAddressIsAFallback() {
        let direct = Data([16, 2, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0])
        let announcement = RemotePairingAnnouncement(port: 57043, host: "127.0.0.1", interfaces: ["lo0"], address: direct)
        let list = RemotePairingPort.destinations(announcement: announcement, saved: nil) { $0 == direct ? .open : .refused }
        XCTAssertEqual(list.map(\.viaVPN), [true, false])
        XCTAssertEqual(list.map(\.port), [57043, 57043])

        let closed = RemotePairingPort.destinations(announcement: announcement, saved: nil) { _ in .refused }
        XCTAssertEqual(closed.map(\.viaVPN), [true])
    }

    func testReportTextMarksEachStep() {
        let report = GPSTestReport(steps: [GPSTestStep(title: "A", passed: true, detail: "ok"),
                                           GPSTestStep(title: "B", passed: false, detail: "refused"),
                                           GPSTestStep(title: "C", passed: nil, detail: "skipped")],
                                   conclusion: "done")
        XCTAssertEqual(report.text, "[PASS] A: ok\n[FAIL] B: refused\n[INFO] C: skipped\n\nResult: done")
    }
}
