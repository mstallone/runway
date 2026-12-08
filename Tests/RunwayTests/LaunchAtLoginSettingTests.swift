import XCTest
@testable import Runway

@MainActor
final class LaunchAtLoginSettingTests: XCTestCase {
    func testCreatingTheSettingMakesNoStatusCheckAndRefreshSyncsStatus() {
        var statusChecks = 0
        var systemEnabled = true
        let setting = LaunchAtLoginSetting(
            currentStatus: {
                statusChecks += 1
                return systemEnabled
            },
            setEnabled: { _ in XCTFail("Creating or refreshing the setting must not update the login item") }
        )

        XCTAssertEqual(statusChecks, 0)
        XCTAssertFalse(setting.isEnabled)

        setting.refreshStatus()
        XCTAssertEqual(statusChecks, 1)
        XCTAssertTrue(setting.isEnabled)

        systemEnabled = false
        setting.refreshStatus()
        XCTAssertEqual(statusChecks, 2)
        XCTAssertFalse(setting.isEnabled)
    }

    func testFailedChangeRollsBackWithoutMakingASecondSystemCall() {
        let systemEnabled = false
        var requestedValues: [Bool] = []
        let setting = LaunchAtLoginSetting(
            currentStatus: { systemEnabled },
            setEnabled: { enabled in
                requestedValues.append(enabled)
                throw TestError.rejected
            }
        )

        setting.update(to: true)

        XCTAssertEqual(requestedValues, [true])
        XCTAssertFalse(setting.isEnabled)
        XCTAssertEqual(setting.errorMessage, LaunchAtLoginSetting.failureMessage)
    }

    func testLaterSuccessUpdatesTheSwitchAndClearsTheError() {
        var systemEnabled = false
        var shouldFail = true
        let setting = LaunchAtLoginSetting(
            currentStatus: { systemEnabled },
            setEnabled: { enabled in
                if shouldFail { throw TestError.rejected }
                systemEnabled = enabled
            }
        )
        setting.update(to: true)
        shouldFail = false

        setting.update(to: true)

        XCTAssertTrue(setting.isEnabled)
        XCTAssertNil(setting.errorMessage)
    }

    private enum TestError: Error {
        case rejected
    }
}
