import Foundation
import IOKit.hid
import OSLog

nonisolated struct LogitechMouseDescriptor: Equatable, Sendable {
    let productID: Int
    let productName: String
    let primaryUsagePage: Int
    let primaryUsage: Int
}

nonisolated enum LogitechMouseDeviceMatcher {
    static let vendorID = 0x046D
    static let mxAnywhere3SProductID = 0xB037

    static func isSupported(_ descriptor: LogitechMouseDescriptor) -> Bool {
        if descriptor.productID == mxAnywhere3SProductID
            || descriptor.productName.localizedCaseInsensitiveContains("MX Anywhere") {
            return true
        }
        return descriptor.primaryUsagePage == 1
            && descriptor.primaryUsage == 2
            && descriptor.productName.localizedCaseInsensitiveContains("Logitech")
    }

    static func isSupported(_ device: IOHIDDevice) -> Bool {
        isSupported(descriptor(for: device))
    }

    static func descriptor(for device: IOHIDDevice) -> LogitechMouseDescriptor {
        LogitechMouseDescriptor(
            productID: intProperty(device, kIOHIDProductIDKey as CFString),
            productName: stringProperty(device, kIOHIDProductKey as CFString),
            primaryUsagePage: intProperty(device, kIOHIDPrimaryUsagePageKey as CFString),
            primaryUsage: intProperty(device, kIOHIDPrimaryUsageKey as CFString)
        )
    }

    private static func intProperty(_ device: IOHIDDevice, _ key: CFString) -> Int {
        (IOHIDDeviceGetProperty(device, key) as? NSNumber)?.intValue ?? 0
    }

    private static func stringProperty(_ device: IOHIDDevice, _ key: CFString) -> String {
        IOHIDDeviceGetProperty(device, key) as? String ?? ""
    }
}

nonisolated enum LogitechMouseDeviceDiscovery {
    static func supportedDevices() -> [IOHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(
            manager,
            [kIOHIDVendorIDKey as String: LogitechMouseDeviceMatcher.vendorID] as CFDictionary
        )
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            return []
        }
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            return []
        }
        return devices.filter(LogitechMouseDeviceMatcher.isSupported)
    }

    static func hasSupportedDevice() -> Bool {
        !supportedDevices().isEmpty
    }
}

nonisolated final class LogitechMousePresenceMonitor: @unchecked Sendable {
    typealias PresenceHandler = @Sendable (Bool) -> Void

    private let queue = DispatchQueue(label: "com.fanshu.monitor.mouse-presence", qos: .utility)
    // All manager access and callbacks are serialized on queue.
    private var manager: IOHIDManager?
    private var handler: PresenceHandler?
    private var lastPresence: Bool?

    private final class Registration: @unchecked Sendable {
        weak var owner: LogitechMousePresenceMonitor?
        init(_ owner: LogitechMousePresenceMonitor) { self.owner = owner }
    }
    private var registration: Registration?

    deinit {
        if let manager { IOHIDManagerCancel(manager) }
    }

    func start(handler: @escaping PresenceHandler) {
        queue.async { [weak self] in
            guard let self else { return }
            self.handler = handler
            if self.manager == nil { self.install() }
            self.publishPresence(force: true)
        }
    }

    private func install() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        let registration = Registration(self)
        self.manager = manager
        self.registration = registration
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey as String: LogitechMouseDeviceMatcher.vendorID
        ] as CFDictionary)
        let callback: IOHIDDeviceCallback = { context, _, _, _ in
            guard let context else { return }
            let token = Unmanaged<Registration>.fromOpaque(context).takeUnretainedValue()
            guard let owner = token.owner, owner.registration === token else { return }
            owner.publishPresence(force: false)
        }
        let context = Unmanaged.passUnretained(registration).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, callback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, callback, context)
        IOHIDManagerSetDispatchQueue(manager, queue)
        // Keep the callback context alive until IOKit has drained prior events.
        IOHIDManagerSetCancelHandler(manager) { [registration] in
            withExtendedLifetime(registration) {}
        }
        IOHIDManagerActivate(manager)
    }

    func refresh() {
        queue.async { [weak self] in self?.publishPresence(force: true) }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.handler = nil
            self.registration = nil
            self.lastPresence = nil
            if let manager = self.manager { IOHIDManagerCancel(manager) }
            self.manager = nil
        }
    }

    private func publishPresence(force: Bool) {
        guard let manager, let handler else { return }
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>
        let present = devices?.contains(where: LogitechMouseDeviceMatcher.isSupported) ?? false
        guard force || lastPresence != present else { return }
        lastPresence = present
        handler(present)
    }
}

nonisolated final class LogitechMouseWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.fanshu.monitor.mouse-hidpp", qos: .utility)
    private let service = LogitechHIDPPService()

    func detectDevice(readDPI: Bool) async -> LogitechMouseDevice? {
        await withCheckedContinuation { continuation in
            queue.async { [service] in
                continuation.resume(returning: service.detectDevice(readDPI: readDPI))
            }
        }
    }

    func hasDevice() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: LogitechMouseDeviceDiscovery.hasSupportedDevice())
            }
        }
    }

    func setDPI(_ dpi: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [service] in
                continuation.resume(returning: service.setDPI(dpi))
            }
        }
    }
}
