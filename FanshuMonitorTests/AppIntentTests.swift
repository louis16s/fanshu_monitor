import AppIntents
import Testing
@testable import FanshuMonitor

struct AppIntentTests {
    @Test func shortcutsExposeBothActionsWithoutOpeningTheApp() {
        #expect(FanshuMonitorShortcuts.appShortcuts.count == 2)
        #expect(!GetPowerFlowIntent.openAppWhenRun)
        #expect(!LockScreenNowIntent.openAppWhenRun)
    }

    @Test func powerFlowIntentCompletesWithLiveOrUnavailableTelemetry() async throws {
        _ = try await GetPowerFlowIntent().perform()
    }

    @Test func cancelledPowerFlowIntentThrowsCancellation() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await GetPowerFlowIntent().perform()
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        #expect(await task.value)
    }
}
