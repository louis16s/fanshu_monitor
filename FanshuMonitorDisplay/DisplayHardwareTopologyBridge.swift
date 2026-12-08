import Foundation
import IOKit
import OSLog

nonisolated enum DisplayHardwareTopologyEvent: Sendable, Equatable {
    case externalServiceAdded
    case externalServiceRemoved
    case displayServiceChanged
}

nonisolated enum DisplayHardwareServiceLocation: Sendable, Equatable {
    case embedded
    case external
    case unknown

    init(rawValue: String?) {
        switch rawValue?.lowercased() {
        case "embedded":
            self = .embedded
        case "external":
            self = .external
        default:
            self = .unknown
        }
    }
}

nonisolated private final class DisplayHardwareTopologyCallbackContext: @unchecked Sendable {
    weak var bridge: DisplayHardwareTopologyBridge?

    init(bridge: DisplayHardwareTopologyBridge) {
        self.bridge = bridge
    }
}

/// Converts low-level IOKit events into stable topology notifications. The
/// controller never needs to reason about registry timing or service location.
@MainActor
final class DisplayHardwareTopologyMonitor {
    private let topologyChanged: @MainActor @Sendable (DisplayHardwareTopologyEvent) -> Void
    private let lastExternalServiceRemoved: @MainActor @Sendable () -> Void
    private var bridge: DisplayHardwareTopologyBridge?
    private var observationID = UUID()
    private(set) var verificationTask: Task<Void, Never>?
    private let externalServiceCountOverride: (@MainActor @Sendable () async -> Int?)?
    private var isSystemSleeping = false

    init(
        topologyChanged: @escaping @MainActor @Sendable (DisplayHardwareTopologyEvent) -> Void,
        lastExternalServiceRemoved: @escaping @MainActor @Sendable () -> Void,
        externalServiceCountOverride: (@MainActor @Sendable () async -> Int?)? = nil
    ) {
        self.topologyChanged = topologyChanged
        self.lastExternalServiceRemoved = lastExternalServiceRemoved
        self.externalServiceCountOverride = externalServiceCountOverride
    }

    @discardableResult
    func start() -> Bool {
        guard bridge == nil else { return true }
        let observationID = UUID()
        self.observationID = observationID
        let bridge = DisplayHardwareTopologyBridge { [weak self] event in
            guard let self, self.bridge != nil, self.observationID == observationID else { return }
            self.receive(event)
        }
        guard bridge.start() else { return false }
        self.bridge = bridge
        return true
    }

    func stop() {
        observationID = UUID()
        verificationTask?.cancel()
        verificationTask = nil
        bridge?.stop()
        bridge = nil
    }

    func externalServiceCount() async -> Int? {
        if let externalServiceCountOverride { return await externalServiceCountOverride() }
        return await bridge?.externalServiceCount()
    }

    func setSystemSleeping(_ sleeping: Bool) {
        isSystemSleeping = sleeping
        if sleeping {
            verificationTask?.cancel()
            verificationTask = nil
        }
    }

    func receive(_ event: DisplayHardwareTopologyEvent) {
        topologyChanged(event)
        switch event {
        case .externalServiceAdded:
            verificationTask?.cancel()
            verificationTask = nil
        case .externalServiceRemoved:
            AppLogger.ui.notice("External display hardware service terminated; verifying final disconnect")
            guard DisplayWakeMaintenancePolicy.shouldVerifyExternalDisconnect(
                isSystemSleeping: isSystemSleeping
            ) else {
                return
            }
            scheduleFinalDisconnectVerification(
                delay: DisplayHardwareDisconnectRecoveryPolicy.confirmedRemovalDelay
            )
        case .displayServiceChanged:
            // A terminated service can lose its Location property before the
            // callback is delivered, so unknown changes get a later recount.
            guard DisplayWakeMaintenancePolicy.shouldVerifyExternalDisconnect(
                isSystemSleeping: isSystemSleeping
            ) else {
                return
            }
            scheduleFinalDisconnectVerification(
                delay: DisplayHardwareDisconnectRecoveryPolicy.unknownChangeDelay
            )
        }
    }

    private func scheduleFinalDisconnectVerification(delay: TimeInterval) {
        verificationTask?.cancel()
        verificationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            let count = await self.externalServiceCount()
            guard !Task.isCancelled else { return }
            self.verificationTask = nil
            guard count == 0, !self.isSystemSleeping else { return }
            self.lastExternalServiceRemoved()
        }
    }

    deinit {
        verificationTask?.cancel()
        bridge?.stop()
    }
}

/// Watches the Apple Silicon display service tree independently from
/// WindowServer. CoreGraphics can retain a stale external display after a
/// physical disconnect, while the DCP service termination still arrives.
nonisolated final class DisplayHardwareTopologyBridge: @unchecked Sendable {
    private enum ServiceEvent: String {
        case matched
        case terminated

        var notificationName: String {
            switch self {
            case .matched: kIOFirstMatchNotification
            case .terminated: kIOTerminatedNotification
            }
        }
    }

    private static let serviceClass = "DCPAVServiceProxy"

    private let handler: @MainActor @Sendable (DisplayHardwareTopologyEvent) -> Void
    private let reconciliationQueue = DispatchQueue(
        label: "com.fanshu.monitor.display-topology-reconcile",
        qos: .utility
    )
    private var notificationPort: IONotificationPortRef?
    private var iterators: [io_iterator_t: ServiceEvent] = [:]
    private var knownLocations: [UInt64: DisplayHardwareServiceLocation] = [:]
    private var retainedCallbackRefcon: UnsafeMutableRawPointer?

    init(handler: @escaping @MainActor @Sendable (DisplayHardwareTopologyEvent) -> Void) {
        self.handler = handler
    }

    @discardableResult
    func start() -> Bool {
        guard notificationPort == nil else { return true }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            AppLogger.ui.error("Unable to create display hardware notification port")
            return false
        }

        notificationPort = port
        IONotificationPortSetDispatchQueue(port, .main)
        let callbackRefcon = Unmanaged.passRetained(
            DisplayHardwareTopologyCallbackContext(bridge: self)
        ).toOpaque()
        retainedCallbackRefcon = callbackRefcon

        for event in [ServiceEvent.matched, .terminated] {
            guard let matching = IOServiceMatching(Self.serviceClass) else { continue }
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(
                port,
                event.notificationName,
                matching,
                displayHardwareMatchingCallback,
                callbackRefcon,
                &iterator
            )
            guard result == KERN_SUCCESS else {
                AppLogger.ui.error(
                    "Unable to register display hardware event \(event.rawValue, privacy: .public): \(result, privacy: .public)"
                )
                continue
            }
            iterators[iterator] = event
            drain(iterator: iterator, event: event)
        }

        guard !iterators.isEmpty else {
            stop()
            return false
        }
        return true
    }

    func stop() {
        if let notificationPort {
            IONotificationPortSetDispatchQueue(notificationPort, nil)
        }
        for iterator in iterators.keys {
            IOObjectRelease(iterator)
        }
        iterators.removeAll()
        knownLocations.removeAll()
        if let notificationPort {
            IONotificationPortDestroy(notificationPort)
            self.notificationPort = nil
        }
        if let retainedCallbackRefcon {
            self.retainedCallbackRefcon = nil
            let refconAddress = UInt(bitPattern: retainedCallbackRefcon)
            DispatchQueue.main.async {
                guard let refcon = UnsafeMutableRawPointer(bitPattern: refconAddress) else { return }
                Unmanaged<DisplayHardwareTopologyCallbackContext>
                    .fromOpaque(refcon)
                    .release()
            }
        }
    }

    func externalServiceCount() async -> Int? {
        await withCheckedContinuation { continuation in
            reconciliationQueue.async {
                continuation.resume(returning: Self.readExternalServiceCount())
            }
        }
    }

    private static func readExternalServiceCount() -> Int? {
        guard let matching = IOServiceMatching(Self.serviceClass) else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var count = 0
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            if Self.location(of: service) == .external {
                count += 1
            }
            IOObjectRelease(service)
        }
        return count
    }

    fileprivate func receive(iterator: io_iterator_t) {
        guard let event = iterators[iterator] else { return }
        drain(iterator: iterator, event: event)
    }

    private func drain(iterator: io_iterator_t, event: ServiceEvent) {
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }

            let registryID = Self.registryID(of: service)
            let reportedLocation = Self.location(of: service)
            let location = reportedLocation == .unknown
                ? knownLocations[registryID] ?? .unknown
                : reportedLocation

            switch event {
            case .matched:
                knownLocations[registryID] = location
                send(location == .external ? .externalServiceAdded : .displayServiceChanged)
            case .terminated:
                knownLocations[registryID] = nil
                send(location == .external ? .externalServiceRemoved : .displayServiceChanged)
            }
            IOObjectRelease(service)
        }
    }

    private func send(_ event: DisplayHardwareTopologyEvent) {
        Task { @MainActor [handler] in
            handler(event)
        }
    }

    private static func registryID(of service: io_service_t) -> UInt64 {
        var registryID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &registryID)
        return registryID
    }

    private static func location(of service: io_service_t) -> DisplayHardwareServiceLocation {
        guard let value = IORegistryEntryCreateCFProperty(
            service,
            "Location" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String else {
            return .unknown
        }
        return DisplayHardwareServiceLocation(rawValue: value)
    }

    deinit {
        stop()
    }
}

nonisolated(unsafe) private let displayHardwareMatchingCallback: IOServiceMatchingCallback = {
    refcon,
    iterator
in
    guard let refcon else { return }
    Unmanaged<DisplayHardwareTopologyCallbackContext>
        .fromOpaque(refcon)
        .takeUnretainedValue()
        .bridge?
        .receive(iterator: iterator)
}
