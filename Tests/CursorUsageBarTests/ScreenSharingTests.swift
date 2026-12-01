import Foundation
import XCTest
@testable import CursorUsageBar

@MainActor
final class ScreenSharingTests: XCTestCase {
    func testMonitorTransitionsAndDeduplicatesEvents() {
        var sharing = false
        var events: [Bool] = []
        let monitor = ScreenSharingMonitor(pollInterval: 60) { sharing }
        monitor.onChange = { events.append($0) }

        XCTAssertFalse(monitor.isScreenSharing)

        monitor.setEnabled(true)
        XCTAssertFalse(monitor.isScreenSharing)
        XCTAssertEqual(events, [])

        sharing = true
        monitor.pollNow()
        monitor.pollNow()
        XCTAssertTrue(monitor.isScreenSharing)
        XCTAssertEqual(events, [true])

        sharing = false
        monitor.pollNow()
        monitor.pollNow()
        XCTAssertFalse(monitor.isScreenSharing)
        XCTAssertEqual(events, [true, false])

        monitor.setEnabled(false)
    }

    func testEnablingWhileAlreadySharingNotifiesImmediately() {
        var events: [Bool] = []
        let monitor = ScreenSharingMonitor(pollInterval: 60) { true }
        monitor.onChange = { events.append($0) }

        monitor.setEnabled(true)
        XCTAssertTrue(monitor.isScreenSharing)
        XCTAssertEqual(events, [true])

        monitor.setEnabled(false)
    }

    func testDisablingClearsStateAndStopsPolling() {
        var probeCalls = 0
        var events: [Bool] = []
        let monitor = ScreenSharingMonitor(pollInterval: 60) {
            probeCalls += 1
            return true
        }
        monitor.onChange = { events.append($0) }

        monitor.setEnabled(true)
        XCTAssertTrue(monitor.isScreenSharing)
        XCTAssertEqual(probeCalls, 1)

        monitor.setEnabled(false)
        XCTAssertFalse(monitor.isScreenSharing)
        XCTAssertEqual(events, [true, false])

        monitor.pollNow()
        XCTAssertEqual(probeCalls, 1)
        XCTAssertFalse(monitor.isScreenSharing)
    }

    func testHideWhenScreenSharingDefaultsToTrue() throws {
        let suiteName = "com.local.cursorusagebar.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(UsageStore.savedHideWhenScreenSharing(from: defaults))

        defaults.set(false, forKey: UsageStore.Keys.hideWhenScreenSharing)
        XCTAssertFalse(UsageStore.savedHideWhenScreenSharing(from: defaults))

        defaults.set(true, forKey: UsageStore.Keys.hideWhenScreenSharing)
        XCTAssertTrue(UsageStore.savedHideWhenScreenSharing(from: defaults))
    }

    func testDefaultProbeIsCallable() {
        _ = ScreenSharingMonitor.defaultProbe()
    }
}
