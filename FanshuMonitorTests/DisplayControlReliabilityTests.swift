import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import FanshuMonitor

struct DisplayDisconnectVerificationTests {
    enum Scenario: CaseIterable, Sendable {
        case lastDisplayRemoved, anotherDisplayRemains, replug, sleep
    }

    @Test(arguments: Scenario.allCases)
    @MainActor
    func recoversOnlyWhenLastDisplayIsStillDisconnected(scenario: Scenario) async throws {
        let started = AsyncStream<Void>.makeStream()
        let response = AsyncStream<Int>.makeStream()
        var recoveries = 0
        let monitor = DisplayHardwareTopologyMonitor(
            topologyChanged: { _ in },
            lastExternalServiceRemoved: { recoveries += 1 },
            externalServiceCountOverride: {
                await withCheckedContinuation { reply in
                    Task.detached {
                        started.continuation.yield(())
                        var iterator = response.stream.makeAsyncIterator()
                        reply.resume(returning: await iterator.next())
                    }
                }
            }
        )
        defer {
            started.continuation.finish()
            response.continuation.finish()
            monitor.stop()
        }
        monitor.receive(.externalServiceRemoved)
        let verification = try #require(monitor.verificationTask)
        var events = started.stream.makeAsyncIterator()
        _ = await events.next()

        switch scenario {
        case .sleep:
            monitor.setSystemSleeping(true)
        case .replug:
            monitor.receive(.externalServiceAdded)
        case .lastDisplayRemoved, .anotherDisplayRemains:
            break
        }
        response.continuation.yield(scenario == .anotherDisplayRemains ? 1 : 0)
        await verification.value
        #expect(recoveries == (scenario == .lastDisplayRemoved ? 1 : 0))
    }
}

struct DDCFaultRegistryTests {
    private let key = ControlKey(displayID: 1, control: .brightness)

    @Test func startsEnabled() {
        let registry = DDCFaultRegistry()

        #expect(!registry.isDisabled(key))
        #expect(!registry.shouldUseLongerDelay(key))
    }

    @Test func usesLongerDelayAfterThreeReadFailures() {
        let registry = DDCFaultRegistry()

        registry.recordReadFailure(key)
        registry.recordReadFailure(key)
        #expect(!registry.shouldUseLongerDelay(key))

        registry.recordReadFailure(key)
        #expect(registry.shouldUseLongerDelay(key))
    }

    @Test func disablesAfterFiveReadFailures() {
        let registry = DDCFaultRegistry()

        for _ in 0..<4 {
            registry.recordReadFailure(key)
        }
        #expect(!registry.isDisabled(key))

        registry.recordReadFailure(key)
        #expect(registry.isDisabled(key))
    }

    @Test func readCooldownExpiresWithoutClearingTheFaultHistory() {
        let clock = DDCRegistryClock()
        let registry = DDCFaultRegistry(now: clock.now)

        for _ in 0..<5 {
            registry.recordReadFailure(key)
        }
        #expect(registry.isDisabled(key))

        clock.advance(by: DDCFaultRegistry.disableCooldown + 0.001)

        #expect(!registry.isDisabled(key))
        #expect(registry.shouldUseLongerDelay(key))
    }

    @Test func writeCooldownExpiresIndependentlyFromReadFaults() {
        let clock = DDCRegistryClock()
        let registry = DDCFaultRegistry(now: clock.now)

        for _ in 0..<10 {
            registry.recordWriteFailure(key)
        }
        #expect(registry.isDisabled(key))

        clock.advance(by: DDCFaultRegistry.disableCooldown + 0.001)

        #expect(!registry.isDisabled(key))
        #expect(!registry.shouldUseLongerDelay(key))
    }

    @Test func disablesAfterTenWriteFailures() {
        let registry = DDCFaultRegistry()

        for _ in 0..<9 {
            registry.recordWriteFailure(key)
        }
        #expect(!registry.isDisabled(key))

        registry.recordWriteFailure(key)
        #expect(registry.isDisabled(key))
    }

    @Test func successClearsFaultState() {
        let registry = DDCFaultRegistry()

        for _ in 0..<5 {
            registry.recordReadFailure(key)
        }
        #expect(registry.isDisabled(key))

        registry.recordReadSuccess(key)
        #expect(!registry.isDisabled(key))
        #expect(!registry.shouldUseLongerDelay(key))
    }

    @Test func resetClearsSingleDisplay() {
        let registry = DDCFaultRegistry()
        let other = ControlKey(displayID: 2, control: .brightness)

        for _ in 0..<5 {
            registry.recordReadFailure(key)
            registry.recordReadFailure(other)
        }

        registry.reset(displayID: 1)
        #expect(!registry.isDisabled(key))
        #expect(registry.isDisabled(other))
    }
}

private final class DDCRegistryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000)

    func now() -> Date { lock.withLock { value } }
    func advance(by interval: TimeInterval) {
        lock.withLock { value = value.addingTimeInterval(interval) }
    }
}

struct DDCTransportChannelRegistryTests {
    @Test func timeoutQuarantinesTheCurrentGeneration() {
        let clock = DDCRegistryClock()
        let registry = DDCTransportChannelRegistry(cooldown: 10, now: clock.now)
        let lease = registry.lease(for: 1)

        #expect(lease != nil)
        registry.recordTimeout(displayID: 1, generation: lease?.generation ?? 0)
        #expect(registry.isQuarantined(displayID: 1))
        #expect(registry.lease(for: 1) == nil)
    }

    @Test func oneRecoveryUsesANewQueueGenerationThenStopsRepeatedLeaks() {
        let clock = DDCRegistryClock()
        let registry = DDCTransportChannelRegistry(
            cooldown: 10,
            maximumRecoveries: 1,
            now: clock.now
        )
        let first = registry.lease(for: 1)
        registry.recordTimeout(displayID: 1, generation: first?.generation ?? 0)
        clock.advance(by: 11)

        let second = registry.lease(for: 1)
        #expect(second?.generation == 1)
        registry.recordTimeout(displayID: 1, generation: second?.generation ?? 0)
        clock.advance(by: 11)
        #expect(registry.lease(for: 1) == nil)

        registry.reset(displayID: 1)
        #expect(registry.lease(for: 1)?.generation == 0)
    }
}

struct DDCServiceRefreshPolicyTests {
    @Test func forcedRediscoveryDoesNotReplaceAnUnchangedService() {
        #expect(!DDCServiceRefreshPolicy.serviceWasReplaced(
            previousLocation: 1,
            previousIdentity: "service-a",
            currentLocation: 1,
            currentIdentity: "service-a"
        ))
    }

    @Test func changedServiceIdentityAllowsTransportRecovery() {
        #expect(DDCServiceRefreshPolicy.serviceWasReplaced(
            previousLocation: 1,
            previousIdentity: "service-a",
            currentLocation: 1,
            currentIdentity: "service-b"
        ))
    }

    @Test func serviceRemovalAndAdditionAreReplacements() {
        #expect(DDCServiceRefreshPolicy.serviceWasReplaced(
            previousLocation: 1,
            previousIdentity: "service-a",
            currentLocation: nil,
            currentIdentity: nil
        ))
        #expect(DDCServiceRefreshPolicy.serviceWasReplaced(
            previousLocation: nil,
            previousIdentity: nil,
            currentLocation: 1,
            currentIdentity: "service-a"
        ))
    }
}

struct DisplayClassifierTests {
    @Test func builtInDisplayWinsBeforeOtherSignals() {
        let classifier = makeClassifier(
            isBuiltIn: true,
            info: ["kCGDisplayIsVirtualDevice": true],
            hasNativeBrightness: false
        )

        #expect(classifier.classify(displayID: 1) == .builtIn)
    }

    @Test func virtualDisplayIsDetected() {
        let classifier = makeClassifier(
            info: ["kCGDisplayIsVirtualDevice": true],
            hasNativeBrightness: false
        )

        #expect(classifier.classify(displayID: 1) == .virtual)
    }

    @Test func airPlayDisplayIsTreatedAsVirtual() {
        let classifier = makeClassifier(
            info: ["kCGDisplayIsAirPlay": NSNumber(value: true)],
            hasNativeBrightness: false
        )

        #expect(classifier.classify(displayID: 1) == .virtual)
    }

    @Test func dummyDisplayIsDetectedByName() {
        let classifier = makeClassifier(
            info: ["DisplayProductName": ["en_US": "Virtual Dummy Display"]],
            hasNativeBrightness: false
        )

        #expect(classifier.classify(displayID: 1) == .dummy)
    }

    @Test func dummyDisplayIsDetectedByVendor() {
        let classifier = makeClassifier(
            info: ["DisplayVendorID": NSNumber(value: 0xF0F0)],
            hasNativeBrightness: false
        )

        #expect(classifier.classify(displayID: 1) == .dummy)
    }

    @Test func appleNativeBrightnessDisplayIsDetected() {
        let classifier = makeClassifier(hasNativeBrightness: true)

        #expect(classifier.classify(displayID: 1) == .appleNative)
    }

    @Test func ordinaryExternalDisplayFallsBackToDDC() {
        let classifier = makeClassifier(hasNativeBrightness: false)

        #expect(classifier.classify(displayID: 1) == .externalDDC)
    }

    private func makeClassifier(
        isBuiltIn: Bool = false,
        info: [String: Any] = [:],
        hasNativeBrightness: Bool
    ) -> DisplayClassifier {
        DisplayClassifier(
            probeNativeBrightness: { _ in hasNativeBrightness },
            isBuiltInDisplay: { _ in isBuiltIn },
            infoProvider: { _ in info }
        )
    }
}

struct DisplayBrightnessCapabilityTests {
    @Test func appleNativeDisplayRequiresNativeBrightnessProbe() {
        #expect(DisplayControlService.supportsBrightness(
            displayKind: .appleNative,
            nativeBrightnessAvailable: true,
            ddcBrightnessAvailable: false,
            ddcBrightnessPreviouslyVerified: false,
            isTemporarilyDisabled: false
        ))
        #expect(!DisplayControlService.supportsBrightness(
            displayKind: .appleNative,
            nativeBrightnessAvailable: false,
            ddcBrightnessAvailable: true,
            ddcBrightnessPreviouslyVerified: true,
            isTemporarilyDisabled: false
        ))
    }

    @Test func ddcServiceWithoutReadableOrKnownBrightnessIsNotControllable() {
        #expect(!DisplayControlService.supportsBrightness(
            displayKind: .externalDDC,
            nativeBrightnessAvailable: false,
            ddcBrightnessAvailable: false,
            ddcBrightnessPreviouslyVerified: false,
            isTemporarilyDisabled: false
        ))
    }

    @Test func previouslyVerifiedDDCDisplaySurvivesATransientReadFailure() {
        #expect(DisplayControlService.supportsBrightness(
            displayKind: .externalDDC,
            nativeBrightnessAvailable: false,
            ddcBrightnessAvailable: false,
            ddcBrightnessPreviouslyVerified: true,
            isTemporarilyDisabled: false
        ))
    }

    @Test func faultedDDCDisplayIsNotControllable() {
        #expect(!DisplayControlService.supportsBrightness(
            displayKind: .externalDDC,
            nativeBrightnessAvailable: false,
            ddcBrightnessAvailable: true,
            ddcBrightnessPreviouslyVerified: true,
            isTemporarilyDisabled: true
        ))
    }
}

struct DisplaySoftwareDimmingWindowPolicyTests {
    @Test func overlayStaysAboveScreenSaverWindows() {
        #expect(DisplaySoftwareDimmingWindowPolicy.level.rawValue > NSWindow.Level.screenSaver.rawValue)
    }

    @Test func fallbackOverlayIsExcludedFromWindowSharing() {
        #expect(DisplaySoftwareDimmingWindowPolicy.sharingType == .none)
    }
}

struct DisplayDDCBridgeLifecycleTests {
    @Test func releasingDDCServicesClearsCachedRangesAndCanRunTwice() {
        let bridge = DisplayDDCBridge()
        bridge.setValueRange(DDCValueRange(min: 0, max: 100), for: .brightness, displayID: 1)
        #expect(bridge.valueRange(for: .brightness, displayID: 1) != nil)
        bridge.releaseServices()
        bridge.releaseServices()
        #expect(bridge.valueRange(for: .brightness, displayID: 1) == nil)
    }
}

struct DisplayGammaServiceTests {
    @MainActor
    @Test func sleepingDimmingRejectsLateSyncAndLateUserWritesUntilResume() async {
        let id: CGDirectDisplayID = 123_456_789
        let hardware = FakeDisplayGammaHardware(displayID: id)
        let service = DisplaySoftwareDimmingService(gammaHardware: hardware)
        service.setUserBrightness(0, for: id)
        await service.waitForGammaOperations()
        service.suspendForDisplaySleep()
        service.sync(with: [])
        service.setUserBrightness(5, for: id)
        await service.waitForGammaOperations()
        #expect(hardware.tables[id] == FakeDisplayGammaHardware.identityTable)
        #expect(service.userBrightness(for: id, hardwareBrightness: 0) == 0)
        service.resumeAfterDisplaySleep()
        service.sync(with: [])
        await service.waitForGammaOperations()
        #expect(hardware.tables[id] == FakeDisplayGammaHardware.identityTable.scaled(by: 0.3))
        service.clearAll()
        await service.waitForGammaOperations()
    }

    @MainActor
    @Test func onlineMissingDisplayRetainsDimmingRequestButDisconnectedDisplayDropsIt() async {
        let id: CGDirectDisplayID = 123_456_789
        let hardware = FakeDisplayGammaHardware(displayID: id)
        let service = DisplaySoftwareDimmingService(gammaHardware: hardware)
        service.setUserBrightness(0, for: id)
        await service.waitForGammaOperations()
        service.sync(with: [])
        await service.waitForGammaOperations()
        #expect(service.userBrightness(for: id, hardwareBrightness: 0) == 0)
        #expect(hardware.readCounts[id] == 1)
        hardware.onlineDisplayIDs = []
        service.sync(with: [])
        await service.waitForGammaOperations()
        #expect(service.userBrightness(for: id, hardwareBrightness: 0) == 15)
        service.clearAll()
        await service.waitForGammaOperations()
    }

    @Test func disabledDimmingReadsHardwareCoordinatesEvenWithACachedUserValue() async {
        let id: CGDirectDisplayID = 123_456_789
        let hardware = FakeDisplayGammaHardware(displayID: id)
        let service = DisplaySoftwareDimmingService(gammaHardware: hardware)
        service.setUserBrightness(100, for: id)
        await service.waitForGammaOperations()
        for value in [0.0, 50, 100] {
            #expect(service.userBrightness(for: id, hardwareBrightness: value, enabled: false) == value)
        }
        #expect(service.userBrightness(for: id, hardwareBrightness: nil, enabled: false) == nil)
    }

    @MainActor
    @Test func discoveryDoesNotApplyDimmingUntilTheUserAdjustsBrightness() async {
        let displayID: CGDirectDisplayID = 123_456_789
        let hardware = FakeDisplayGammaHardware(displayID: displayID)
        let service = DisplaySoftwareDimmingService(gammaHardware: hardware)
        let display = ControlledDisplay(
            id: displayID, storageID: "external", name: "External", kind: .externalDDC,
            isBuiltIn: false, usesNativeBrightness: false, supportsBrightness: true,
            supportsVolume: false, supportsContrast: false, brightness: 0, volume: 0,
            contrast: 0, brightnessUnavailableReason: nil, volumeUnavailableReason: nil,
            contrastUnavailableReason: nil, capabilities: nil
        )

        #expect(service.userBrightness(for: displayID, hardwareBrightness: 50) == 57.5)
        service.sync(with: [display])
        await service.waitForGammaOperations()
        #expect(hardware.readCounts.isEmpty)
        #expect(hardware.tables[displayID] == FakeDisplayGammaHardware.identityTable)

        service.setUserBrightness(0, for: displayID)
        await service.waitForGammaOperations()
        #expect(hardware.tables[displayID] != FakeDisplayGammaHardware.identityTable)
        #expect(service.userBrightness(for: displayID, hardwareBrightness: 50) == 0)
        service.clearAll()
        await service.waitForGammaOperations()
    }

    @MainActor
    @Test func softwareDimmingKeepsSlowGammaWritesOffTheUIThreadAndRestoresInOrder() async throws {
        let displayID: CGDirectDisplayID = 123_456_789
        let hardware = FakeDisplayGammaHardware(displayID: displayID)
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        hardware.writeGate = gate
        hardware.writeEntered = entered
        let service = DisplaySoftwareDimmingService(gammaHardware: hardware)
        defer { gate.signal() }

        let start = ContinuousClock.now
        service.setUserBrightness(0, for: displayID)
        #expect(start.duration(to: .now) < .milliseconds(500))
        // A restore must also return while a previous hardware write is blocked.
        let writeStarted: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: entered.wait(timeout: .now() + 1) == .success)
            }
        }
        #expect(writeStarted)
        let restoreStart = ContinuousClock.now
        service.clearAll()
        #expect(restoreStart.duration(to: .now) < .milliseconds(500))
        gate.signal()
        await service.waitForGammaOperations()

        #expect(!hardware.writeWasOnMainThread)
        #expect(hardware.tables[displayID] == FakeDisplayGammaHardware.identityTable)

        service.setUserBrightness(0, for: displayID)
        await service.waitForGammaOperations()
        #expect(hardware.tables[displayID] == FakeDisplayGammaHardware.identityTable.scaled(
            by: DisplayDimmingCalibration.gammaFactor(forUserBrightness: 0)
        ))
        service.suspendForDisplaySleep()
        await service.waitForGammaOperations()
        #expect(hardware.tables[displayID] == FakeDisplayGammaHardware.identityTable)
    }

    private let displayID: CGDirectDisplayID = 42

    @Test func scalesTheOriginalBaselineInsteadOfThePreviouslyDimmedTable() {
        let hardware = FakeDisplayGammaHardware(displayID: displayID)
        let service = DisplayGammaService(hardware: hardware)

        #expect(service.apply(factor: 0.5, displayID: displayID))
        #expect(service.apply(factor: 0.4, displayID: displayID))

        #expect(hardware.readCounts[displayID] == 1)
        #expect(abs(Double(hardware.tables[displayID]?.red.last ?? 0) - 0.4) < 0.0001)
    }

    @Test func transientlyMissingOnlineDisplayKeepsItsBaseline() {
        let hardware = FakeDisplayGammaHardware(displayID: displayID)
        let service = DisplayGammaService(hardware: hardware)

        #expect(service.apply(factor: 0.5, displayID: displayID))
        service.removeMissingDisplays(keeping: [])
        #expect(service.apply(factor: 0.4, displayID: displayID))

        #expect(hardware.readCounts[displayID] == 1)
        #expect(abs(Double(hardware.tables[displayID]?.red.last ?? 0) - 0.4) < 0.0001)
    }

    @Test func disconnectedDisplayRecapturesItsBaselineAfterReconnect() {
        let hardware = FakeDisplayGammaHardware(displayID: displayID)
        let service = DisplayGammaService(hardware: hardware)

        #expect(service.apply(factor: 0.5, displayID: displayID))
        hardware.onlineDisplayIDs.remove(displayID)
        service.removeMissingDisplays(keeping: [])
        hardware.tables[displayID] = FakeDisplayGammaHardware.identityTable
        hardware.onlineDisplayIDs.insert(displayID)
        #expect(service.apply(factor: 0.4, displayID: displayID))

        #expect(hardware.readCounts[displayID] == 2)
        #expect(abs(Double(hardware.tables[displayID]?.red.last ?? 0) - 0.4) < 0.0001)
    }

    @Test func restoreAllFallsBackToTheColorSyncProfileWhenAWriteFails() {
        let hardware = FakeDisplayGammaHardware(displayID: displayID)
        let service = DisplayGammaService(hardware: hardware)

        #expect(service.apply(factor: 0.5, displayID: displayID))
        hardware.writeShouldFail = true
        service.restoreAll()

        #expect(hardware.restoreColorSyncCallCount == 1)
    }

    @Test func builtInDisplayNeverUsesGammaDimming() {
        let hardware = FakeDisplayGammaHardware(displayID: displayID)
        hardware.builtInDisplayIDs.insert(displayID)
        let service = DisplayGammaService(hardware: hardware)

        #expect(!service.apply(factor: 0.5, displayID: displayID))
        #expect(hardware.readCounts[displayID] == nil)
    }
}

nonisolated private final class FakeDisplayGammaHardware: DisplayGammaHardware, @unchecked Sendable {
    static let identityTable = DisplayGammaTable(
        red: [0, 0.5, 1],
        green: [0, 0.5, 1],
        blue: [0, 0.5, 1]
    )

    var onlineDisplayIDs: Set<CGDirectDisplayID>
    var builtInDisplayIDs: Set<CGDirectDisplayID> = []
    var tables: [CGDirectDisplayID: DisplayGammaTable]
    var readCounts: [CGDirectDisplayID: Int] = [:]
    var writeShouldFail = false
    var writeGate: DispatchSemaphore?
    var writeEntered: DispatchSemaphore?
    private(set) var writeWasOnMainThread = false
    private(set) var restoreColorSyncCallCount = 0

    init(displayID: CGDirectDisplayID) {
        onlineDisplayIDs = [displayID]
        tables = [displayID: Self.identityTable]
    }

    func isBuiltIn(displayID: CGDirectDisplayID) -> Bool {
        builtInDisplayIDs.contains(displayID)
    }

    func isOnline(displayID: CGDirectDisplayID) -> Bool {
        onlineDisplayIDs.contains(displayID)
    }

    func readTable(displayID: CGDirectDisplayID) -> DisplayGammaTable? {
        readCounts[displayID, default: 0] += 1
        return tables[displayID]
    }

    func writeTable(_ table: DisplayGammaTable, displayID: CGDirectDisplayID) -> Bool {
        writeWasOnMainThread = writeWasOnMainThread || Thread.isMainThread
        if let gate = writeGate {
            writeGate = nil
            writeEntered?.signal()
            _ = gate.wait(timeout: .now() + 2)
        }
        guard !writeShouldFail else { return false }
        tables[displayID] = table
        return true
    }

    func restoreColorSyncSettings() {
        restoreColorSyncCallCount += 1
        for displayID in onlineDisplayIDs {
            tables[displayID] = Self.identityTable
        }
    }
}

struct DisplayValueChangePolicyTests {
    @Test func unchangedNativeBrightnessDoesNotRepublishDisplayState() {
        #expect(!DisplayValueChangePolicy.shouldPublish(current: 50, next: 50))
        #expect(!DisplayValueChangePolicy.shouldPublish(current: 50, next: 50.05))
        #expect(DisplayValueChangePolicy.shouldPublish(current: 50, next: 50.2))
    }

    @Test func nativeBrightnessUsesALightweightTwoHundredMillisecondSync() {
        #expect(DisplayNativeBrightnessSyncPolicy.intervalMilliseconds == 200)
        #expect(DisplayNativeBrightnessSyncPolicy.shouldRun(
            panelVisible: true,
            moduleVisible: true,
            brightnessControlEnabled: true,
            hasNativeBrightnessDisplay: true
        ))
        #expect(!DisplayNativeBrightnessSyncPolicy.shouldRun(
            panelVisible: false,
            moduleVisible: true,
            brightnessControlEnabled: true,
            hasNativeBrightnessDisplay: true
        ))
        #expect(!DisplayNativeBrightnessSyncPolicy.shouldRun(
            panelVisible: true,
            moduleVisible: true,
            brightnessControlEnabled: true,
            hasNativeBrightnessDisplay: false
        ))
    }
}

struct DisplayHeaderBrightnessPolicyTests {
    @Test func showsBrightnessForOneWorkingControllableDisplay() {
        let display = makeDisplay(id: 1, isBuiltIn: true, supportsBrightness: true)

        #expect(DisplayHeaderBrightnessPolicy.targetID(
            displays: [display],
            blackedOutDisplayIDs: []
        ) == 1)
    }

    @Test func hidesBrightnessWhenMultipleDisplaysAreWorking() {
        #expect(DisplayHeaderBrightnessPolicy.targetID(
            displays: [
                makeDisplay(id: 1, isBuiltIn: true, supportsBrightness: true),
                makeDisplay(id: 2, isBuiltIn: false, supportsBrightness: true)
            ],
            blackedOutDisplayIDs: []
        ) == nil)
    }

    @Test func ignoresAClosedBuiltInDisplayWhenAnExternalDisplayIsWorking() {
        #expect(DisplayHeaderBrightnessPolicy.targetID(
            displays: [
                makeDisplay(id: 1, isBuiltIn: true, supportsBrightness: false),
                makeDisplay(id: 2, isBuiltIn: false, supportsBrightness: true)
            ],
            blackedOutDisplayIDs: [1]
        ) == 2)
    }

    @Test func hidesBrightnessWhenTheOnlyWorkingDisplayIsNotControllable() {
        #expect(DisplayHeaderBrightnessPolicy.targetID(
            displays: [makeDisplay(id: 2, isBuiltIn: false, supportsBrightness: false)],
            blackedOutDisplayIDs: []
        ) == nil)
    }

    private func makeDisplay(
        id: CGDirectDisplayID,
        isBuiltIn: Bool,
        supportsBrightness: Bool
    ) -> ControlledDisplay {
        ControlledDisplay(
            id: id,
            storageID: "display-\(id)",
            name: "Display \(id)",
            kind: isBuiltIn ? .builtIn : .externalDDC,
            isBuiltIn: isBuiltIn,
            usesNativeBrightness: isBuiltIn,
            supportsBrightness: supportsBrightness,
            supportsVolume: false,
            supportsContrast: false,
            brightness: 50,
            volume: 0,
            contrast: 0,
            brightnessUnavailableReason: supportsBrightness ? nil : "不可用",
            volumeUnavailableReason: nil,
            contrastUnavailableReason: nil,
            capabilities: nil
        )
    }
}

struct DisplayCapabilityFormatterTests {
    @Test func formatsFixedAndVariableRefreshRates() {
        #expect(DisplayCapabilityFormatter.refreshRate(
            current: 60,
            maximumFramesPerSecond: 60,
            maximumRefreshInterval: 1.0 / 60.0
        ) == "60 Hz")
        #expect(DisplayCapabilityFormatter.refreshRate(
            current: 0,
            maximumFramesPerSecond: 120,
            maximumRefreshInterval: 1.0 / 48.0
        ) == "48–120 Hz")
    }

    @Test func buildsCompactCapabilitySummary() {
        let capabilities = DisplayCapabilities(
            resolution: DisplayCapabilityFormatter.resolution(width: 2560, height: 1440),
            refreshRate: "144 Hz",
            dynamicRange: "HDR",
            colorSpace: DisplayCapabilityFormatter.colorSpace("Display P3"),
            connection: DisplayCapabilityFormatter.connection(for: .externalDDC)
        )

        #expect(capabilities.summary == "2560×1440 · 144 Hz · HDR · Display P3")
        #expect(capabilities.connection == "DDC")
    }
}

struct BuiltInDisplayRestorePolicyTests {
    @Test func keepsAClosedBuiltInRowVisibleWhileBlackoutIsIntentional() {
        #expect(BuiltInDisplayPresentationPolicy.shouldKeepCachedRow(
            detectedBuiltInCount: 0,
            blackoutDesired: true,
            isolatedDisplayCount: 0,
            hasCachedDisplay: true
        ))
        #expect(BuiltInDisplayPresentationPolicy.shouldKeepCachedRow(
            detectedBuiltInCount: 0,
            blackoutDesired: false,
            isolatedDisplayCount: 1,
            hasCachedDisplay: true
        ))
    }

    @Test func doesNotKeepAStaleBuiltInRowAfterRestore() {
        #expect(!BuiltInDisplayPresentationPolicy.shouldKeepCachedRow(
            detectedBuiltInCount: 0,
            blackoutDesired: false,
            isolatedDisplayCount: 0,
            hasCachedDisplay: true
        ))
        #expect(!BuiltInDisplayPresentationPolicy.shouldKeepCachedRow(
            detectedBuiltInCount: 1,
            blackoutDesired: true,
            isolatedDisplayCount: 1,
            hasCachedDisplay: true
        ))
    }

    @Test func restoresWhenTheLastExternalDisplayDisconnects() {
        #expect(BuiltInDisplayRestorePolicy.shouldRestore(
            externalDisplayCount: 0,
            blackoutDesired: true,
            isolatedDisplayCount: 1
        ))
        #expect(BuiltInDisplayRestorePolicy.shouldRestore(
            externalDisplayCount: 0,
            blackoutDesired: false,
            isolatedDisplayCount: 1
        ))
    }

    @Test func leavesTheTopologyAloneWhenAnExternalDisplayRemains() {
        #expect(!BuiltInDisplayRestorePolicy.shouldRestore(
            externalDisplayCount: 1,
            blackoutDesired: true,
            isolatedDisplayCount: 1
        ))
        #expect(!BuiltInDisplayRestorePolicy.shouldRestore(
            externalDisplayCount: 0,
            blackoutDesired: false,
            isolatedDisplayCount: 0
        ))
    }

    @Test func externalDisconnectUsesThirtyFivePercentBrightness() {
        #expect(BuiltInDisplayRestorePolicy.disconnectedExternalBrightness == 35)
        #expect(BuiltInDisplayRestorePolicy.topologyWatchdogInterval >= 5)
        #expect(!BuiltInDisplayRestorePolicy.topologyRetryDelays.isEmpty)
        #expect(!BuiltInDisplayRestorePolicy.brightnessRetryDelays.isEmpty)
        #expect(BuiltInDisplayRestorePolicy.brightnessRetryDelays.first == 0)
        #expect(DisplayHardwareDisconnectRecoveryPolicy.confirmedRemovalDelay <= 0.06)
        #expect(
            DisplayHardwareDisconnectRecoveryPolicy.unknownChangeDelay
                > DisplayHardwareDisconnectRecoveryPolicy.confirmedRemovalDelay
        )
    }

    @Test func anOnlineSleepingBuiltInDisplayDoesNotNeedTopologyRecovery() {
        #expect(!BuiltInDisplayAvailabilityPolicy.isUnavailable(isOnline: true))
        #expect(BuiltInDisplayAvailabilityPolicy.isUnavailable(isOnline: false))
    }

    @Test func builtInIsolationAndSafetyRestoreSharePermanentScope() {
        #expect(
            BuiltInDisplayConfigurationPolicy.isolationOption.rawValue
                == CGConfigureOption.permanently.rawValue
        )
        #expect(
            BuiltInDisplayConfigurationPolicy.restorationOption.rawValue
                == CGConfigureOption.permanently.rawValue
        )
        #expect(
            BuiltInDisplayConfigurationPolicy.fallbackRestorationOption.rawValue
                == CGConfigureOption.forSession.rawValue
        )
    }

    @Test func preservesTheUserIntentWhileSafetyRestoreIsActive() {
        #expect(BuiltInBlackoutIntentPolicy.shouldSuspendForMissingExternal(
            externalDisplayCount: 0,
            blackoutDesired: true,
            isolatedDisplayCount: 0,
            builtInDisplayIsOffline: false
        ))
        #expect(!BuiltInBlackoutIntentPolicy.shouldSuspendForMissingExternal(
            externalDisplayCount: 1,
            blackoutDesired: true,
            isolatedDisplayCount: 0,
            builtInDisplayIsOffline: false
        ))
        #expect(!BuiltInBlackoutIntentPolicy.shouldSuspendForMissingExternal(
            externalDisplayCount: 0,
            blackoutDesired: true,
            isolatedDisplayCount: 1,
            builtInDisplayIsOffline: true
        ))
    }

    @Test func automaticIsolationFailurePreservesIntentForRetry() {
        #expect(
            BuiltInBlackoutMaintenancePolicy.action(afterAttemptSucceeded: false)
                == .retryPreservingIntent
        )
        #expect(
            BuiltInBlackoutMaintenancePolicy.action(afterAttemptSucceeded: true)
                == .recordIsolation
        )
    }

    @Test func watchdogNeverRestoresTheBuiltInDisplayDuringSystemSleep() {
        #expect(!BuiltInBlackoutMaintenancePolicy.shouldRunDisconnectRecovery(
            isSystemSleeping: true
        ))
        #expect(BuiltInBlackoutMaintenancePolicy.shouldRunDisconnectRecovery(
            isSystemSleeping: false
        ))
    }

    @Test func watchdogReappliesOnlyWhenExternalHardwareStillExists() {
        #expect(BuiltInBlackoutMaintenancePolicy.shouldReapplyUnexpectedRestore(
            externalServiceCount: 1,
            hasKnownExternalDisplay: true,
            blackoutDesired: true,
            builtInDisplayIsOffline: false
        ))
        #expect(!BuiltInBlackoutMaintenancePolicy.shouldReapplyUnexpectedRestore(
            externalServiceCount: 0,
            hasKnownExternalDisplay: true,
            blackoutDesired: true,
            builtInDisplayIsOffline: false
        ))
        #expect(!BuiltInBlackoutMaintenancePolicy.shouldReapplyUnexpectedRestore(
            externalServiceCount: 1,
            hasKnownExternalDisplay: true,
            blackoutDesired: false,
            builtInDisplayIsOffline: false
        ))
        #expect(!BuiltInBlackoutMaintenancePolicy.shouldReapplyUnexpectedRestore(
            externalServiceCount: 1,
            hasKnownExternalDisplay: true,
            blackoutDesired: true,
            builtInDisplayIsOffline: true
        ))
        #expect(BuiltInBlackoutMaintenancePolicy.shouldReapplyUnexpectedRestore(
            externalServiceCount: nil,
            hasKnownExternalDisplay: true,
            blackoutDesired: true,
            builtInDisplayIsOffline: false
        ))
    }
}

struct DisplayHardwareTopologyTests {
    @Test func classifiesAppleSiliconDisplayServiceLocations() {
        #expect(DisplayHardwareServiceLocation(rawValue: "External") == .external)
        #expect(DisplayHardwareServiceLocation(rawValue: "embedded") == .embedded)
        #expect(DisplayHardwareServiceLocation(rawValue: nil) == .unknown)
        #expect(DisplayHardwareServiceLocation(rawValue: "Sidecar") == .unknown)
    }

    @Test func restoresOnlyWhenHardwareConfirmsTheLastExternalServiceIsGone() {
        #expect(DisplayHardwareDisconnectRecoveryPolicy.shouldForceRestore(
            externalServiceCount: 0,
            isolatedDisplayCount: 1,
            builtInDisplayIsOffline: true
        ))
        #expect(!DisplayHardwareDisconnectRecoveryPolicy.shouldForceRestore(
            externalServiceCount: 1,
            isolatedDisplayCount: 1,
            builtInDisplayIsOffline: true
        ))
        #expect(!DisplayHardwareDisconnectRecoveryPolicy.shouldAttemptWatchdogRecovery(
            externalServiceCount: 1,
            builtInRestoreRequired: true
        ))
        #expect(DisplayHardwareDisconnectRecoveryPolicy.shouldAttemptWatchdogRecovery(
            externalServiceCount: 0,
            builtInRestoreRequired: true
        ))
        #expect(DisplayHardwareDisconnectRecoveryPolicy.shouldAttemptWatchdogRecovery(
            externalServiceCount: nil,
            builtInRestoreRequired: true
        ))
        #expect(!DisplayHardwareDisconnectRecoveryPolicy.shouldForceRestore(
            externalServiceCount: nil,
            isolatedDisplayCount: 1,
            builtInDisplayIsOffline: true
        ))
        #expect(!DisplayHardwareDisconnectRecoveryPolicy.shouldForceRestore(
            externalServiceCount: 0,
            isolatedDisplayCount: 0,
            builtInDisplayIsOffline: false
        ))
    }

    @Test func externalConnectionFastPathStartsImmediatelyAndStaysBounded() {
        let delays = DisplayExternalConnectionPolicy.topologyRetryDelays
        #expect(delays.first == 0)
        #expect(delays == delays.sorted())
        #expect((delays.last ?? .infinity) <= 1.2)
        #expect(DisplayExternalConnectionPolicy.discoveryDelay < 0.15)
    }

    @Test func earlyWakeMaintenanceIsFastBoundedAndIgnoresSleepDisconnects() {
        let earlyDelays = DisplayWakeMaintenancePolicy.earlyRetryDelays
        let settledDelays = DisplayWakeMaintenancePolicy.settledRetryDelays

        #expect(earlyDelays.first == 0)
        #expect(earlyDelays == earlyDelays.sorted())
        #expect((earlyDelays.last ?? .infinity) <= 0.6)
        #expect(settledDelays.first == 0)
        #expect((settledDelays.last ?? .infinity) <= 0.8)
        #expect(!DisplayWakeMaintenancePolicy.shouldVerifyExternalDisconnect(
            isSystemSleeping: true
        ))
        #expect(DisplayWakeMaintenancePolicy.shouldVerifyExternalDisconnect(
            isSystemSleeping: false
        ))
    }

    @Test func earlyWakeMaintenanceRetriesUntilTopologyIsApplied() async {
        let recorder = WakeTopologyRecorder(succeedsAfter: 2)
        let coordinator = DisplayTopologyMaintenanceCoordinator(
            blackoutDesired: { true },
            reapplyTopology: { completion in
                completion(recorder.nextResult())
            },
            topologyApplied: { displayIDs in
                recorder.recordApplied(displayIDs)
            }
        )

        coordinator.handle(.willPowerOn)
        try? await Task.sleep(for: .milliseconds(180))

        #expect(recorder.attemptCount >= 2)
        #expect(recorder.appliedIDs == [42])
    }

    @Test func settledWakeEventDoesNotRepeatASuccessfulTopologyRequest() async {
        let recorder = WakeTopologyRecorder(succeedsAfter: 1)
        let coordinator = DisplayTopologyMaintenanceCoordinator(
            blackoutDesired: { true },
            reapplyTopology: { completion in
                completion(recorder.nextResult())
            },
            topologyApplied: { displayIDs in
                recorder.recordApplied(displayIDs)
            }
        )

        coordinator.handle(.willPowerOn)
        try? await Task.sleep(for: .milliseconds(40))
        coordinator.handle(.hasPoweredOn)
        try? await Task.sleep(for: .milliseconds(120))

        #expect(recorder.attemptCount == 1)
        #expect(recorder.appliedCount == 1)
    }

    @Test func repeatedSleepWakeCyclesReapplyTheRequestedTopology() async {
        let recorder = WakeTopologyRecorder(succeedsAfter: 1)
        let coordinator = DisplayTopologyMaintenanceCoordinator(
            blackoutDesired: { true },
            reapplyTopology: { completion in
                completion(recorder.nextResult())
            },
            topologyApplied: { displayIDs in
                recorder.recordApplied(displayIDs)
            }
        )

        coordinator.handle(.willPowerOn)
        try? await Task.sleep(for: .milliseconds(40))
        coordinator.handle(.willSleep)
        coordinator.handle(.willPowerOn)
        try? await Task.sleep(for: .milliseconds(40))

        #expect(recorder.attemptCount == 2)
        #expect(recorder.appliedCount == 2)
    }

    @Test func externalConnectionMaintenanceStopsAfterSuccess() async {
        let recorder = WakeTopologyRecorder(succeedsAfter: 2)
        let coordinator = DisplayTopologyMaintenanceCoordinator(
            blackoutDesired: { true },
            reapplyTopology: { completion in
                completion(recorder.nextResult())
            },
            topologyApplied: { displayIDs in
                recorder.recordApplied(displayIDs)
            }
        )

        coordinator.requestExternalConnectionMaintenance()
        try? await Task.sleep(for: .milliseconds(260))

        #expect(recorder.attemptCount == 2)
        #expect(recorder.appliedCount == 1)
    }
}

private final class WakeTopologyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let succeedsAfter: Int
    private var attempts = 0
    private var storedAppliedIDs: Set<CGDirectDisplayID> = []
    private var appliedEvents = 0

    init(succeedsAfter: Int) {
        self.succeedsAfter = succeedsAfter
    }

    func nextResult() -> Set<CGDirectDisplayID> {
        lock.withLock {
            attempts += 1
            return attempts >= succeedsAfter ? [42] : []
        }
    }

    func recordApplied(_ displayIDs: Set<CGDirectDisplayID>) {
        lock.withLock {
            storedAppliedIDs = displayIDs
            appliedEvents += 1
        }
    }

    var attemptCount: Int {
        lock.withLock { attempts }
    }

    var appliedIDs: Set<CGDirectDisplayID> {
        lock.withLock { storedAppliedIDs }
    }

    var appliedCount: Int {
        lock.withLock { appliedEvents }
    }
}

private final class BuiltInBrightnessAttemptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Float, CGDirectDisplayID)] = []

    func record(brightness: Float, displayID: CGDirectDisplayID) -> Bool {
        lock.withLock {
            values.append((brightness, displayID))
            return values.count >= 2
        }
    }

    var snapshot: [(Float, CGDirectDisplayID)] {
        lock.withLock { values }
    }
}

private final class BuiltInTopologyAttemptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0

    func restore(brightness: Float) -> CGDirectDisplayID? {
        lock.withLock {
            attempts += 1
            guard attempts >= 2, abs(brightness - 0.35) < 0.0001 else { return nil }
            return 42
        }
    }

    var count: Int { lock.withLock { attempts } }
}

struct BuiltInDisconnectRecoveryTests {
    @Test func skipsRestoreWhileAnotherExternalDisplayRemains() async {
        let result: BuiltInDisconnectRecoveryResult = await withCheckedContinuation { continuation in
            DisplayControlWorker().restoreBuiltInAfterExternalDisconnect(
                brightnessPercent: 35,
                topologyRetryDelays: [0],
                brightnessRetryDelays: [0],
                hasExternalDisplay: { true },
                restoreTopology: { _ in 42 },
                applyBrightness: { _, _ in true },
                completion: { continuation.resume(returning: $0) }
            )
        }

        #expect(result == .externalDisplayPresent)
    }

    @Test func forcedLastExternalRemovalBypassesAStaleExternalTopologySnapshot() async {
        let result: BuiltInDisconnectRecoveryResult = await withCheckedContinuation { continuation in
            DisplayControlWorker().restoreBuiltInAfterExternalDisconnect(
                brightnessPercent: 35,
                forceRestore: true,
                topologyRetryDelays: [0],
                brightnessRetryDelays: [0],
                hasExternalDisplay: { true },
                restoreTopology: { _ in 42 },
                applyBrightness: { _, _ in true },
                completion: { continuation.resume(returning: $0) }
            )
        }

        #expect(result == .restored(displayID: 42))
    }

    @Test func restoresTopologyThenRetriesThirtyFivePercentBrightness() async {
        let recorder = BuiltInBrightnessAttemptRecorder()
        let result: BuiltInDisconnectRecoveryResult = await withCheckedContinuation { continuation in
            DisplayControlWorker().restoreBuiltInAfterExternalDisconnect(
                brightnessPercent: 35,
                topologyRetryDelays: [0],
                brightnessRetryDelays: [0, 0],
                hasExternalDisplay: { false },
                restoreTopology: { brightness in
                    abs(brightness - 0.35) < 0.0001 ? 42 : nil
                },
                applyBrightness: recorder.record,
                completion: { continuation.resume(returning: $0) }
            )
        }

        #expect(result == .restored(displayID: 42))
        #expect(recorder.snapshot.count == 2)
        #expect(recorder.snapshot.allSatisfy { abs($0.0 - 0.35) < 0.0001 && $0.1 == 42 })
    }

    @Test func retriesTopologyUntilTheBuiltInDisplayIsActuallyVisible() async {
        let recorder = BuiltInTopologyAttemptRecorder()
        let result: BuiltInDisconnectRecoveryResult = await withCheckedContinuation { continuation in
            DisplayControlWorker().restoreBuiltInAfterExternalDisconnect(
                brightnessPercent: 35,
                topologyRetryDelays: [0, 0],
                brightnessRetryDelays: [0],
                hasExternalDisplay: { false },
                restoreTopology: recorder.restore,
                applyBrightness: { _, _ in true },
                completion: { continuation.resume(returning: $0) }
            )
        }

        #expect(result == .restored(displayID: 42))
        #expect(recorder.count == 2)
    }

    @Test func doesNotReportACompleteRecoveryWhenBrightnessNeverApplies() async {
        let result: BuiltInDisconnectRecoveryResult = await withCheckedContinuation { continuation in
            DisplayControlWorker().restoreBuiltInAfterExternalDisconnect(
                brightnessPercent: 35,
                topologyRetryDelays: [0],
                brightnessRetryDelays: [0, 0],
                hasExternalDisplay: { false },
                restoreTopology: { _ in 42 },
                applyBrightness: { _, _ in false },
                completion: { continuation.resume(returning: $0) }
            )
        }

        #expect(result == .brightnessPending(displayID: 42))
    }
}

struct BuiltInDisplayTopologyResultTests {
    @Test func acceptsOnlyAnObservedRestore() {
        #expect(BuiltInDisplayTopologyResult.reachedTarget(
            targetBlackoutEnabled: false,
            displayIsRestored: true
        ))
    }

    @Test func acceptsOnlyAnObservedBlackout() {
        #expect(BuiltInDisplayTopologyResult.reachedTarget(
            targetBlackoutEnabled: true,
            displayIsRestored: false
        ))
    }

    @Test func rejectsATopologyThatDidNotReachItsTargetState() {
        #expect(!BuiltInDisplayTopologyResult.reachedTarget(
            targetBlackoutEnabled: false,
            displayIsRestored: false
        ))
        #expect(!BuiltInDisplayTopologyResult.reachedTarget(
            targetBlackoutEnabled: true,
            displayIsRestored: true
        ))
    }
}

struct BuiltInDisplayRecoverySnapshotTests {
    @Test func persistsStableIdentityRuntimeIDAndBrightness() throws {
        let identity = BuiltInDisplayIdentity(
            vendorID: 1,
            modelID: 2,
            serialNumber: 3,
            unitNumber: 4
        )
        let snapshot = BuiltInDisplayRecoverySnapshot(
            identity: identity,
            lastRuntimeID: 42,
            brightness: 0.35
        )

        let decoded = try JSONDecoder().decode(
            BuiltInDisplayRecoverySnapshot.self,
            from: JSONEncoder().encode(snapshot)
        )

        #expect(decoded == snapshot)
        #expect(decoded.schemaVersion == BuiltInDisplayRecoverySnapshot.schemaVersion)
    }
}

struct DisplayControlWorkerTests {
    private let key = ControlKey(displayID: 1, control: .brightness)

    @Test func blockedSliderWriteRetainsOnlyTheLatestOfOneThousandUpdates() {
        let worker = DisplayControlWorker()
        let recorder = ThreadSafeValues()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        worker.setValue(0, for: key, sequence: 1, mode: .coalesced, performWrite: { value in
            started.signal()
            _ = release.wait(timeout: .now() + 5)
            recorder.append(value)
            return true
        }, completion: { _ in })
        worker.flushPendingWritesForTesting()
        #expect(started.wait(timeout: .now() + 1) == .success)
        for value in 1...1_000 {
            worker.setValue(Double(value), for: key, sequence: UInt64(value + 1), mode: .coalesced,
                            performWrite: { recorder.append($0); return true }, completion: { result in
                if result.sequence == 1_001 { finished.signal() }
            })
            worker.flushPendingWritesForTesting()
        }
        release.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(recorder.values == [0, 1_000])
    }

    @Test func mixedWriteModesEndAtTheLatestKeyboardRequestWithAQueuedSliderWrite() {
        let worker = DisplayControlWorker()
        let recorder = ThreadSafeValues()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        worker.setValue(10, for: key, sequence: 1, mode: .ordered, performWrite: { value in
            started.signal()
            _ = release.wait(timeout: .now() + 3)
            recorder.append(value)
            return true
        }, completion: { _ in })
        #expect(started.wait(timeout: .now() + 1) == .success)
        worker.setValue(20, for: key, sequence: 2, mode: .coalesced,
                        performWrite: { recorder.append($0); return true }, completion: { _ in })
        worker.flushPendingWritesForTesting()
        worker.setValue(30, for: key, sequence: 3, mode: .ordered,
                        performWrite: { recorder.append($0); return true }, completion: { _ in finished.signal() })
        worker.flushPendingWritesForTesting()
        release.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(recorder.values == [10, 30])
    }

    @Test func sleepCancellationDropsDebouncedAndQueuedHardwareWrites() {
        let worker = DisplayControlWorker()
        let recorder = ThreadSafeValues()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        defer { release.signal() }
        worker.setValue(10, for: key, sequence: 1, mode: .ordered, performWrite: { value in
            started.signal()
            _ = release.wait(timeout: .now() + 3)
            recorder.append(value)
            return true
        }, completion: { _ in })
        #expect(started.wait(timeout: .now() + 1) == .success)
        worker.setValue(20, for: key, sequence: 2, mode: .coalesced,
                        performWrite: { recorder.append($0); return true }, completion: { _ in })
        worker.flushPendingWritesForTesting()
        worker.setValue(30, for: key, sequence: 3, mode: .coalesced,
                        performWrite: { recorder.append($0); return true }, completion: { _ in })
        worker.cancelPendingWrites()
        worker.flushPendingWritesForTesting()
        worker.readNativeBrightness(displayID: key.displayID, performRead: { 0 },
                                    completion: { _ in drained.signal() })
        release.signal()
        #expect(drained.wait(timeout: .now() + 2) == .success)
        #expect(recorder.values == [10])
    }

    @Test func latestSliderRequestSupersedesPendingKeyboardRequest() {
        let worker = DisplayControlWorker()
        let recorder = ThreadSafeValues()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        worker.setValue(10, for: key, sequence: 1, mode: .ordered, performWrite: { value in
            started.signal()
            _ = release.wait(timeout: .now() + 3)
            recorder.append(value)
            return true
        }, completion: { _ in })
        #expect(started.wait(timeout: .now() + 1) == .success)
        worker.setValue(20, for: key, sequence: 2, mode: .ordered,
                        performWrite: { recorder.append($0); return true }, completion: { _ in })
        worker.setValue(30, for: key, sequence: 3, mode: .coalesced,
                        performWrite: { recorder.append($0); return true }, completion: { _ in finished.signal() })
        worker.flushPendingWritesForTesting()
        release.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(recorder.values == [10, 30])
    }

    @Test func cancelledForcedRecoveryDoesNotRetryTopology() {
        let worker = DisplayControlWorker()
        let calls = ThreadSafeCount()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        worker.restoreBuiltInAfterExternalDisconnect(
            brightnessPercent: 35, forceRestore: true,
            topologyRetryDelays: [0, 0], brightnessRetryDelays: [0],
            hasExternalDisplay: { true }, restoreTopology: { brightness in
                #expect(brightness == 0.35)
                calls.increment()
                started.signal()
                _ = release.wait(timeout: .now() + 3)
                return nil
            }, applyBrightness: { _, _ in Issue.record("Cancelled recovery wrote brightness"); return true },
            completion: { result in #expect(result == .cancelled); finished.signal() }
        )
        #expect(started.wait(timeout: .now() + 1) == .success)
        worker.cancelBuiltInRecovery()
        release.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(calls.value == 1)
    }

    @Test func cancelledRecoveryDoesNotRetryBrightness() {
        let worker = DisplayControlWorker()
        let calls = ThreadSafeCount()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        worker.restoreBuiltInAfterExternalDisconnect(
            brightnessPercent: 35, topologyRetryDelays: [0], brightnessRetryDelays: [0, 0],
            hasExternalDisplay: { false }, restoreTopology: { _ in 42 },
            applyBrightness: { brightness, id in
                #expect(brightness == 0.35 && id == 42)
                calls.increment()
                started.signal()
                _ = release.wait(timeout: .now() + 3)
                return false
            }, completion: { result in #expect(result == .cancelled); finished.signal() }
        )
        #expect(started.wait(timeout: .now() + 1) == .success)
        worker.cancelBuiltInRecovery()
        release.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(calls.value == 1)
    }

    @Test func orderedKeyboardWritesKeepTheActiveAndLatestLevels() {
        let worker = DisplayControlWorker()
        let recorder = ThreadSafeValues()
        let firstStarted = DispatchSemaphore(value: 0)
        let allowFirstToFinish = DispatchSemaphore(value: 0)
        let latestFinished = DispatchSemaphore(value: 0)
        let levels = (1...30).map(Double.init)

        for (sequence, level) in levels.enumerated() {
            worker.setValue(
                level,
                for: key,
                sequence: UInt64(sequence + 1),
                mode: .ordered,
                performWrite: { value in
                    if value == levels.first {
                        firstStarted.signal()
                        _ = allowFirstToFinish.wait(timeout: .now() + 2)
                    }
                    recorder.append(value)
                    return true
                },
                completion: { result in
                    if result.value == levels.last {
                        latestFinished.signal()
                    }
                }
            )
            if level == levels.first {
                #expect(firstStarted.wait(timeout: .now() + 1) == .success)
            }
        }

        allowFirstToFinish.signal()
        #expect(latestFinished.wait(timeout: .now() + 3) == .success)
        #expect(recorder.values == [levels.first, levels.last].compactMap { $0 })
    }

    @Test func coalescedSliderWritesOnlyTheLatestLevel() {
        let worker = DisplayControlWorker()
        let recorder = ThreadSafeValues()
        let completion = DispatchSemaphore(value: 0)

        for (sequence, level) in [20.0, 25.0, 30.0].enumerated() {
            worker.setValue(
                level,
                for: key,
                sequence: UInt64(sequence + 1),
                mode: .coalesced,
                performWrite: { value in
                    recorder.append(value)
                    return true
                },
                completion: { _ in completion.signal() }
            )
        }

        #expect(completion.wait(timeout: .now() + 3) == .success)
        #expect(recorder.values == [30])
    }

    @Test func disconnectOnlyCancelsWritesForRemovedDisplays() {
        let worker = DisplayControlWorker()
        let recorder = ThreadSafeValues()
        let kept = DispatchSemaphore(value: 0)
        for id in [CGDirectDisplayID(1), CGDirectDisplayID(2)] {
            worker.setValue(Double(id), for: ControlKey(displayID: id, control: .brightness),
                            sequence: UInt64(id), mode: .coalesced,
                            performWrite: { recorder.append($0); return true },
                            completion: { _ in if id == 2 { kept.signal() } })
        }
        worker.cancelPendingWrites(for: [1])
        worker.flushPendingWritesForTesting()
        #expect(kept.wait(timeout: .now() + 2) == .success)
        #expect(recorder.values == [2])
    }

    @Test func slowDisplayDoesNotBlockAnotherDisplay() {
        let worker = DisplayControlWorker()
        let slowStarted = DispatchSemaphore(value: 0)
        let slowFinished = DispatchSemaphore(value: 0)
        let fastFinished = DispatchSemaphore(value: 0)

        worker.setValue(
            25,
            for: ControlKey(displayID: 1, control: .brightness),
            sequence: 1,
            mode: .ordered,
            performWrite: { _ in
                slowStarted.signal()
                Thread.sleep(forTimeInterval: 0.8)
                return true
            },
            completion: { _ in slowFinished.signal() }
        )
        #expect(slowStarted.wait(timeout: .now() + 1) == .success)

        worker.setValue(
            25,
            for: ControlKey(displayID: 2, control: .brightness),
            sequence: 2,
            mode: .ordered,
            performWrite: { _ in true },
            completion: { _ in fastFinished.signal() }
        )

        #expect(fastFinished.wait(timeout: .now() + 0.5) == .success)
        #expect(slowFinished.wait(timeout: .now() + 1) == .success)
    }

    @Test func nativeBrightnessReadWaitsForPendingWriteOnTheSameDisplay() {
        let worker = DisplayControlWorker()
        let writeStarted = DispatchSemaphore(value: 0)
        let allowWriteToFinish = DispatchSemaphore(value: 0)
        let writeFinished = DispatchSemaphore(value: 0)
        let readFinished = DispatchSemaphore(value: 0)
        let recorder = ThreadSafeValues()

        worker.setValue(
            65,
            for: key,
            sequence: 1,
            mode: .ordered,
            performWrite: { value in
                writeStarted.signal()
                _ = allowWriteToFinish.wait(timeout: .now() + 2)
                recorder.append(value)
                return true
            },
            completion: { _ in writeFinished.signal() }
        )
        #expect(writeStarted.wait(timeout: .now() + 1) == .success)

        worker.readNativeBrightness(
            displayID: key.displayID,
            performRead: {
                recorder.append(66)
                return 66
            },
            completion: { _ in readFinished.signal() }
        )

        #expect(readFinished.wait(timeout: .now() + 0.1) == .timedOut)
        allowWriteToFinish.signal()
        #expect(writeFinished.wait(timeout: .now() + 1) == .success)
        #expect(readFinished.wait(timeout: .now() + 1) == .success)
        #expect(recorder.values == [65, 66])
    }

    @Test func slowDiscoveryDoesNotBlockNativeBrightnessOnAnotherDisplay() async {
        let worker = DisplayControlWorker()
        let discoveryStarted = ThreadSafeFlag()
        let allowDiscoveryToFinish = DispatchSemaphore(value: 0)
        let discoveryFinished = ThreadSafeFlag()
        let brightnessFinished = ThreadSafeFlag()

        worker.refresh(
            activeControls: [.brightness],
            performDiscovery: {
                discoveryStarted.set()
                _ = allowDiscoveryToFinish.wait(timeout: .now() + 2)
                return []
            },
            completion: { _ in discoveryFinished.set() }
        )
        #expect(await waitForFlag(discoveryStarted, timeout: .seconds(1)))

        worker.readNativeBrightness(
            displayID: 2,
            performRead: { 55 },
            completion: { _ in brightnessFinished.set() }
        )

        #expect(await waitForFlag(brightnessFinished, timeout: .milliseconds(500)))
        allowDiscoveryToFinish.signal()
        #expect(await waitForFlag(discoveryFinished, timeout: .seconds(1)))
    }

    @Test func displayDiscoveriesAreSerialized() async throws {
        let worker = DisplayControlWorker()
        let firstStarted = ThreadSafeFlag()
        let allowFirstToFinish = DispatchSemaphore(value: 0)
        let secondStarted = ThreadSafeFlag()
        let secondFinished = ThreadSafeFlag()

        worker.refresh(
            activeControls: [.brightness],
            performDiscovery: {
                firstStarted.set()
                _ = allowFirstToFinish.wait(timeout: .now() + 2)
                return []
            },
            completion: { _ in }
        )
        #expect(await waitForFlag(firstStarted, timeout: .seconds(1)))

        worker.refresh(
            activeControls: [.brightness, .contrast],
            performDiscovery: {
                secondStarted.set()
                return []
            },
            completion: { _ in secondFinished.set() }
        )

        try await Task.sleep(for: .milliseconds(100))
        #expect(!secondStarted.isSet)
        allowFirstToFinish.signal()
        #expect(await waitForFlag(secondStarted, timeout: .seconds(1)))
        #expect(await waitForFlag(secondFinished, timeout: .seconds(1)))
    }

    @Test func matchingDiscoveryRequestsShareOneHardwareScan() async {
        let worker = DisplayControlWorker()
        let scans = ThreadSafeCount()
        let firstStarted = ThreadSafeFlag()
        let allowFirstToFinish = DispatchSemaphore(value: 0)
        let completions = ThreadSafeCount()

        worker.refresh(
            activeControls: [.brightness],
            performDiscovery: {
                scans.increment()
                firstStarted.set()
                _ = allowFirstToFinish.wait(timeout: .now() + 2)
                return []
            },
            completion: { _ in completions.increment() }
        )
        #expect(await waitForFlag(firstStarted, timeout: .seconds(1)))

        worker.refresh(
            activeControls: [.brightness],
            performDiscovery: {
                scans.increment()
                return []
            },
            completion: { _ in completions.increment() }
        )

        allowFirstToFinish.signal()
        #expect(await waitForCondition(timeout: .seconds(1)) { completions.value == 2 })
        #expect(scans.value == 1)
    }
}

private final class ThreadSafeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var isSet: Bool { lock.withLock { storage } }

    func set() {
        lock.withLock { storage = true }
    }
}

private func waitForFlag(_ flag: ThreadSafeFlag, timeout: Duration) async -> Bool {
    await waitForCondition(timeout: timeout) { flag.isSet }
}

private func waitForCondition(
    timeout: Duration,
    condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private final class ThreadSafeValues: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []

    var values: [Double] {
        lock.withLock { storage }
    }

    func append(_ value: Double) {
        lock.withLock {
            storage.append(value)
        }
    }
}

private final class ThreadSafeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.withLock { storage }
    }

    func increment() {
        lock.withLock {
            storage += 1
        }
    }
}
