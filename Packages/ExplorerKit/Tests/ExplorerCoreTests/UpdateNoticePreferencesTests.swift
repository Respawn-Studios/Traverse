import ExplorerCore
import Foundation
import XCTest

final class UpdateNoticePreferencesTests: XCTestCase {
    func testNewInstallRecordsBaselineAndNextBuildPresentsOnce() throws {
        var preferences = UpdateNoticePreferences()
        XCTAssertFalse(preferences.shouldPresent(build: 124, confirmedInstallation: false))
        preferences.record(build: 124)
        preferences = try JSONDecoder().decode(UpdateNoticePreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertTrue(preferences.shouldPresent(build: 125, confirmedInstallation: false))
        preferences.record(build: 125)
        XCTAssertFalse(preferences.shouldPresent(build: 125, confirmedInstallation: true))
        preferences.record(build: 124)
        XCTAssertEqual(preferences.lastSeenBuild, 125)
        XCTAssertFalse(preferences.shouldPresent(build: 124, confirmedInstallation: false))
    }

    func testConfirmedUpdateDuringMigrationAndFutureOptOut() {
        var preferences = UpdateNoticePreferences()
        XCTAssertTrue(preferences.shouldPresent(build: 125, confirmedInstallation: true))
        preferences.enabled = false
        XCTAssertFalse(preferences.shouldPresent(build: 125, confirmedInstallation: true))
        preferences.record(build: 125)
        preferences.enabled = true
        XCTAssertFalse(preferences.shouldPresent(build: 125, confirmedInstallation: false))
        XCTAssertTrue(preferences.shouldPresent(build: 126, confirmedInstallation: false))
    }

    func testOldOptOutAndLatestRecordedBuildSurviveMigration() throws {
        let old = Data(#"{"enabled":false,"presentedReleases":["0.4.0 (105)","0.4.1 (106)"]}"#.utf8)
        let preferences = try JSONDecoder().decode(UpdateNoticePreferences.self, from: old)
        XCTAssertFalse(preferences.enabled)
        XCTAssertEqual(preferences.lastSeenBuild, 106)
    }

    func testReturningPreviewWithEmptyLegacyHistoryPresentsOnceAndPreservesOptOut() throws {
        let old = Data(#"{"enabled":true,"presentedReleases":[],"launchesBeforeFirstReminder":0}"#.utf8)
        var preferences = try JSONDecoder().decode(UpdateNoticePreferences.self, from: old)
        XCTAssertTrue(preferences.shouldPresent(build: 125, confirmedInstallation: false))
        preferences = try JSONDecoder().decode(UpdateNoticePreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertTrue(preferences.shouldPresent(build: 125, confirmedInstallation: false))
        preferences.record(build: 125)
        XCTAssertFalse(preferences.shouldPresent(build: 125, confirmedInstallation: false))

        let disabled = Data(#"{"enabled":false,"presentedReleases":[],"launchesBeforeFirstReminder":0}"#.utf8)
        let optedOut = try JSONDecoder().decode(UpdateNoticePreferences.self, from: disabled)
        XCTAssertFalse(optedOut.shouldPresent(build: 125, confirmedInstallation: false))
        let incomplete = Data(#"{"enabled":true,"presentedReleases":[]}"#.utf8)
        let unconfirmed = try JSONDecoder().decode(UpdateNoticePreferences.self, from: incomplete)
        XCTAssertFalse(unconfirmed.shouldPresent(build: 125, confirmedInstallation: false))
    }
}
