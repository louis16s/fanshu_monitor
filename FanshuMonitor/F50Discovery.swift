import AppKit
import CryptoKit
import Foundation
import Network
import SystemConfiguration

@MainActor
final class F50Discovery {
    typealias Update = @MainActor @Sendable (F50Network?) -> Void

    @MainActor protocol Source: AnyObject {
        func snapshot(_ update: @escaping Update)
        func stop()
    }

    private let onChange: @MainActor (Bool) -> Void
    private let center: NotificationCenter
    private let watch: (@escaping Update) -> any Source
    private let probe: @MainActor () async -> Bool
    private let now: () -> ContinuousClock.Instant
    private var observers: [NSObjectProtocol] = []
    private var source: (any Source)?
    private var generation = 0
    private var network: F50Network?
    private var available: Bool?
    private var lastAttempt: ContinuousClock.Instant?
    private var task: Task<Void, Never>?

    convenience init(onChange: @escaping @MainActor (Bool) -> Void) {
        self.init(center: NSWorkspace.shared.notificationCenter, watch: F50NetworkSource.init,
                  probe: { await F50VersionProbe.check() }, onChange: onChange)
    }

    init(center: NotificationCenter, watch: @escaping (@escaping Update) -> any Source,
         probe: @escaping @MainActor () async -> Bool,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         onChange: @escaping @MainActor (Bool) -> Void) {
        self.center = center
        self.watch = watch
        self.probe = probe
        self.now = now
        self.onChange = onChange
    }

    func start() {
        guard observers.isEmpty else { return }
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspend() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume() }
            }
        ]
        resume()
    }

    func stop() {
        guard !observers.isEmpty else { return }
        observers.forEach(center.removeObserver)
        observers.removeAll()
        suspend()
        available = nil
    }

    private func suspend() {
        generation += 1
        source?.stop()
        source = nil
        reset()
        publish(false)
    }

    private func resume() {
        if source != nil { suspend() }
        guard !observers.isEmpty else { return }
        source = watch { [weak self, generation] network in
            guard let self, generation == self.generation else { return }
            self.receive(network)
        }
    }

    func retry(force: Bool) {
        source?.snapshot { [weak self, generation] network in
            guard let self, generation == self.generation else { return }
            self.receive(network, retry: true, force: force)
        }
    }

    var verifiedNetwork: F50Network? { available == true ? network : nil }

    // Keychain access may have taken long enough for the active route to change.
    func stillVerified(_ expected: F50Network) async -> Bool {
        guard verifiedNetwork == expected, let source else { return false }
        let current: F50Network? = await withCheckedContinuation { continuation in
            source.snapshot { continuation.resume(returning: $0) }
        }
        guard !Task.isCancelled, verifiedNetwork == expected else { return false }
        if current != expected {
            receive(current)
            return false
        }
        return true
    }

    private func reset() {
        task?.cancel()
        task = nil
        network = nil
        lastAttempt = nil
    }

    private func publish(_ value: Bool) {
        guard available != value else { return }
        available = value
        onChange(value)
    }

    private func receive(_ current: F50Network?, retry: Bool = false, force: Bool = false) {
        guard let current else {
            reset()
            publish(false)
            return
        }
        if network != current {
            let changed = network != nil
            reset()
            network = current
            if changed { publish(false) }
        }
        guard network == current, task == nil else { return }
        if !force {
            if available == true && !retry { return }
            if let lastAttempt, now() - lastAttempt < .seconds(30) { return }
        }
        lastAttempt = now()
        task = Task { [weak self, probe] in
            guard !Task.isCancelled else { return }
            let found = await probe()
            guard !Task.isCancelled, let source = self?.source else { return }
            guard found else {
                self?.task = nil
                self?.publish(false)
                return
            }
            // The path may have changed before its notification reached the main actor.
            let latest: F50Network? = await withCheckedContinuation { continuation in
                source.snapshot { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            if latest == current { self.publish(true) }
            else { self.receive(latest) }
        }
    }

    isolated deinit {
        observers.forEach(center.removeObserver)
        source?.stop()
        task?.cancel()
    }
}

nonisolated struct F50Network: Equatable, Sendable {
    static let gateway = "192.168.0.1"
    static let globalKey = "State:/Network/Global/IPv4"
    static let servicePattern = "State:/Network/Service/[^/]+/IPv4"
    static let linkPattern = "State:/Network/Interface/[^/]+/Link"
    private let service: String
    private let interface: String
    private let signature: Data

    var credentialID: String {
        let scope = Data("F50:\(service)\u{0}\(interface)\u{0}".utf8) + signature
        return Data(SHA256.hash(data: scope)).base64EncodedString()
    }

    init?(_ values: [String: Any]) {
        guard let global = values[Self.globalKey] as? [String: Any],
              let service = global["PrimaryService"] as? String, !service.isEmpty,
              let interface = global["PrimaryInterface"] as? String, !interface.isEmpty,
              global["Router"] as? String == Self.gateway,
              let ipv4 = values["State:/Network/Service/\(service)/IPv4"] as? [String: Any],
              ipv4["InterfaceName"] as? String == interface,
              ipv4["Router"] as? String == Self.gateway,
              let signature = ipv4["NetworkSignatureHash"] as? Data, !signature.isEmpty else { return nil }
        // IPv4 state can linger briefly after the interface has lost its link.
        let link = values["State:/Network/Interface/\(interface)/Link"] as? [String: Any]
        guard link?["Active"] as? Bool != false else { return nil }
        self.service = service
        self.interface = interface
        self.signature = signature
    }

    static func current(_ path: NWPath, store: SCDynamicStore) -> Self? {
        guard path.status == .satisfied, path.supportsIPv4,
              let values = SCDynamicStoreCopyMultiple(store, [globalKey] as CFArray,
                                                      [servicePattern, linkPattern] as CFArray) as? [String: Any],
              let network = Self(values),
              path.availableInterfaces.contains(where: { $0.name == network.interface }) else { return nil }
        return network
    }
}

// Path events, store notifications and explicit snapshots share one FIFO, including on teardown.
nonisolated private final class F50NetworkSource: F50Discovery.Source, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.fanshu.monitor.f50.discovery", qos: .utility)
    private let monitor = NWPathMonitor()
    private let update: F50Discovery.Update
    private var store: SCDynamicStore?

    init(_ update: @escaping F50Discovery.Update) {
        self.update = update
        queue.async { self.start() }
    }

    private func start() {
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                _ = Unmanaged<F50NetworkSource>.fromOpaque(info).retain()
                return info
            },
            release: { Unmanaged<F50NetworkSource>.fromOpaque($0).release() }, copyDescription: nil
        )
        let patterns = [F50Network.servicePattern, F50Network.linkPattern, "State:/Network/Interface/[^/]+/AirPort"]
        guard let store = SCDynamicStoreCreate(nil, "F50Discovery" as CFString, { _, keys, info in
            guard let info else { return }
            let source = Unmanaged<F50NetworkSource>.fromOpaque(info).takeUnretainedValue()
            // An empty change set means configd restarted.
            if CFArrayGetCount(keys) == 0 { source.send(nil, to: source.update) }
            source.read(source.monitor.currentPath, source.update)
        }, &context),
              SCDynamicStoreSetNotificationKeys(store, [F50Network.globalKey] as CFArray, patterns as CFArray),
              SCDynamicStoreSetDispatchQueue(store, queue) else {
            send(nil, to: update)
            return
        }
        self.store = store
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.read(path, self.update)
        }
        monitor.start(queue: queue)
    }

    func snapshot(_ update: @escaping F50Discovery.Update) {
        queue.async {
            // A failed configd subscription must be recoverable without toggling the module.
            if self.store == nil { self.start() }
            self.read(self.monitor.currentPath, update)
        }
    }

    private func read(_ path: NWPath, _ update: @escaping F50Discovery.Update) {
        send(store.flatMap { F50Network.current(path, store: $0) }, to: update)
    }

    private func send(_ network: F50Network?, to update: @escaping F50Discovery.Update) {
        DispatchQueue.main.async { update(network) }
    }

    func stop() {
        queue.async {
            self.monitor.cancel()
            if let store = self.store { SCDynamicStoreSetDispatchQueue(store, nil) }
            self.store = nil
        }
    }
}

nonisolated enum F50VersionProbe {
    private struct Version: Decodable { let model: String }
    private static let url = URL(string: "\(F50Client.baseAddress)/api/version_info")!

    static var request: URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    static var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        return config
    }

    static func matches(_ data: Data, response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 200, response.url == url else { return false }
        return (try? JSONDecoder().decode(Version.self, from: data))?.model == "F50"
    }

    @concurrent static func check() async -> Bool {
        let session = URLSession(configuration: configuration)
        return await withTaskCancellationHandler {
            defer { session.invalidateAndCancel() }
            do {
                let (data, response) = try await MonitorHTTP.read(request, session: session, maxLength: 8 * 1024)
                return matches(data, response: response)
            } catch {
                return false
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}
