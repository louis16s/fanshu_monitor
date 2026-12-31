import Combine
import Foundation

@MainActor
final class F50Monitor: ObservableObject {
    struct Demand: Equatable {
        let live: F50Client.Endpoint?
        let usage: Bool
        let month: Bool

        init(header: F50HeaderPreference, metrics: Set<F50Metric>) {
            var metrics = metrics
            if let titleMetric = header.metric { metrics.insert(titleMetric) }
            if header.showsBars { metrics.insert(.signalBars) }
            let rates = metrics.contains { $0.needsLiveData && $0.group != .signal && $0 != .networkType }
            let details = metrics.contains(where: \.needsSignalDetails)
            if rates {
                live = details ? .ratesWithSignalDetails : .rates
            } else if details {
                live = .signalDetails
            } else if metrics.contains(where: { $0.group == .signal || $0 == .networkType }) {
                live = .signal
            } else {
                live = nil
            }
            usage = metrics.contains { !$0.needsLiveData }
            month = metrics.contains(.month)
        }
    }

    enum State: Equatable {
        case signedOut, connecting, connected, rejected, disconnected, incompatible
    }

    @Published private(set) var state: State = .signedOut
    @Published private(set) var readings = F50Readings()
    @Published var isSignInPresented = false
    @Published private(set) var isDetected = false
    @Published private(set) var hasSavedPassword = false
    @Published private(set) var isForgettingPassword = false
    @Published var keychainError = false
    private let passwords: any F50PasswordStore
    private let defaults: UserDefaults
    private var network: F50Network?
    private var discovery: F50Discovery?
    private var client: F50Client?
    private var connectionTask: Task<Void, Never>?
    private var samplingTask: Task<Void, Never>?
    private var permissionTask: Task<Void, Never>?
    private var lastUsage: ContinuousClock.Instant?
    private var lastAlertCheck: ContinuousClock.Instant?
    private let alerts: F50LimitAlerts?
    private var visible = false
    private var demand = Demand(header: .remaining, metrics: [])
    private var needsPanelData: Bool { visible && (demand.usage || demand.live != nil) }
    private var wantsAlerts = false
    private var notify = false
    typealias Read = @Sendable (F50Client, F50Client.Endpoint) async throws -> F50Readings
    private let read: Read
    private let now: () -> ContinuousClock.Instant
    private static let usageInterval: Duration = .seconds(30)
    private static let alertInterval: Duration = .seconds(60)

    init(alerts: F50LimitAlerts? = nil, defaults: UserDefaults = .standard,
         passwords: any F50PasswordStore = F50Keychain(),
         now: @escaping () -> ContinuousClock.Instant = { .now },
         read: @escaping Read = { try await $0.read($1) }) {
        self.alerts = alerts
        self.defaults = defaults
        self.passwords = passwords
        self.now = now
        self.read = read
    }

    func startDiscovery(
        make: @MainActor (@escaping @MainActor (Bool) -> Void) -> F50Discovery = { F50Discovery(onChange: $0) }
    ) {
        guard discovery == nil else { return }
        discovery = make { [weak self] in self?.didDetectDevice($0) }
        discovery?.start()
    }

    func redetect() { discovery?.retry(force: true) }

    func didDetectDevice(_ detected: Bool) {
        let verified = detected ? discovery?.verifiedNetwork : nil
        guard detected != isDetected || verified != self.network else { return }
        if isDetected { disconnect() }
        self.network = verified
        isDetected = detected
        keychainError = false
        hasSavedPassword = false
        guard let verified else { return }
        let key = Self.preferenceKey(verified)
        hasSavedPassword = defaults.object(forKey: key) != nil
        if defaults.bool(forKey: key) { connectSaved() }
    }

    func stop() {
        discovery?.stop()
        discovery = nil
        didDetectDevice(false)
    }

    func configure(visible: Bool, metrics: Set<F50Metric>, notify: Bool, header: F50HeaderPreference = .remaining) {
        let next = Demand(header: header, metrics: metrics)
        guard self.visible != visible || demand != next || wantsAlerts != notify else { return }
        if visible && !self.visible && !isDetected { discovery?.retry(force: false) }
        self.visible = visible
        if next.month && !demand.month && readings.needsModemMonth && readings.month == nil {
            lastUsage = nil
        }
        demand = next
        if wantsAlerts != notify {
            wantsAlerts = notify
            refreshNotificationAccess()
        }
        schedule()
    }

    // Recheck on activation or a preference change, not on a background timer.
    func refreshNotificationAccess(loginSample: F50Readings? = nil) {
        permissionTask?.cancel()
        permissionTask = nil
        guard wantsAlerts, state == .connected, let alerts else {
            notify = false
            alerts?.cancel()
            return
        }
        permissionTask = Task { [weak self] in
            let allowed = await alerts.authorized()
            guard let self, !Task.isCancelled, self.notify != allowed else { return }
            self.notify = allowed
            if allowed, let loginSample { alerts.observe(loginSample) }
            if !allowed { alerts.cancel() }
            if !self.needsPanelData { self.schedule() }
        }
    }

    // Only an opt-in bit is stored in preferences. A rejected password stays
    // removable, but isn't retried on every wake.
    private static func preferenceKey(_ network: F50Network) -> String {
        "settings.f50.autoConnect." + network.credentialID
    }

    var canConnectSaved: Bool {
        guard hasSavedPassword, !isForgettingPassword, let network else { return false }
        return !keychainError && defaults.bool(forKey: Self.preferenceKey(network))
    }

    var savedNetworkID: String? { hasSavedPassword ? network?.credentialID : nil }

    func connectSaved() {
        guard canConnectSaved, let network, let discovery, discovery.verifiedNetwork == network,
              state != .connecting, client == nil else { return }
        state = .connecting
        connectionTask = Task { [weak self, passwords, discovery] in
            do {
                let password = try await passwords.load(for: network.credentialID)
                guard !Task.isCancelled, let self, self.network == network else { return }
                guard let password else {
                    self.defaults.removeObject(forKey: Self.preferenceKey(network))
                    self.hasSavedPassword = false
                    self.disconnect()
                    return
                }
                guard await discovery.stillVerified(network) else { return }
                guard !Task.isCancelled, self.network == network else { return }
                self.startConnection(password: password, remember: false)
            } catch {
                guard !Task.isCancelled, let self, self.network == network else { return }
                self.disconnect()
                self.keychainError = true
            }
        }
    }

    func forgetPassword(for networkID: String) async {
        guard let network, savedNetworkID == networkID, !isForgettingPassword, state != .connecting else { return }
        isForgettingPassword = true
        defer { isForgettingPassword = false }
        do {
            try await passwords.remove(for: network.credentialID)
            defaults.removeObject(forKey: Self.preferenceKey(network))
            guard self.network == network else { return }
            hasSavedPassword = false
            keychainError = false
        } catch {
            if self.network == network { keychainError = true }
        }
    }

    func connect(password: String, remember: Bool = false) {
        guard isDetected, !password.isEmpty, state != .connecting, !isForgettingPassword, client == nil else { return }
        startConnection(password: password, remember: remember)
    }

    private func startConnection(password: String, remember: Bool) {
        let toSave = remember ? password : nil
        let client = F50Client(password: password)
        self.client = client
        keychainError = false
        state = .connecting
        connectionTask = Task { [weak self, read, passwords, network] in
            do {
                let sample = try await Self.readUsage(client, read: read, live: nil,
                                                      showMonth: self?.demand.month == true)
                guard let self, self.client === client, !Task.isCancelled else { return }
                if let toSave, let network {
                    do {
                        try await passwords.save(toSave, for: network.credentialID)
                        self.defaults.set(true, forKey: Self.preferenceKey(network))
                        if self.network == network { self.hasSavedPassword = true }
                    } catch {
                        if !Task.isCancelled { self.keychainError = true }
                    }
                    guard self.client === client, !Task.isCancelled else { return }
                }
                self.readings = sample
                self.lastUsage = self.now()
                self.lastAlertCheck = self.lastUsage
                self.state = .connected
                self.isSignInPresented = false
                self.connectionTask = nil
                self.refreshNotificationAccess(loginSample: sample)
                self.schedule()
            } catch {
                guard let self, self.client === client else { return }
                self.disconnect(Self.failure(error))
                if self.state == .disconnected { self.redetect() }
            }
        }
    }

    func disconnect(_ reason: State = .signedOut) {
        if reason == .signedOut { isSignInPresented = false }
        if reason == .rejected, hasSavedPassword, let network {
            defaults.set(false, forKey: Self.preferenceKey(network))
        }
        connectionTask?.cancel()
        connectionTask = nil
        samplingTask?.cancel()
        samplingTask = nil
        permissionTask?.cancel()
        permissionTask = nil
        notify = false
        alerts?.cancel()
        client?.invalidate()
        client = nil
        lastUsage = nil
        lastAlertCheck = nil
        readings = F50Readings()
        state = reason
    }

    private static func readUsage(_ client: F50Client, read: Read, live: F50Client.Endpoint?,
                                  showMonth: Bool) async throws -> F50Readings {
        // Authenticate once before requesting the optional plan on compatible firmware.
        var usage = try await read(client, .usage)
        try Task.checkCancellation()
        do {
            usage.applyPlan(try await read(client, .limit))
        } catch F50Error.unexpectedResponse {
            // Older firmware can report usage and speeds without a plan.
        } catch let error as URLError where error.code == .timedOut {
            // Leave the remaining value unknown until the next confirmed plan.
        }
        try Task.checkCancellation()
        let monthlyLimit: Bool
        if case .monthly = usage.limit { monthlyLimit = true } else { monthlyLimit = false }
        let modem = live?.onlySignal == false ? live : nil
        if modem != nil || ((monthlyLimit || showMonth) && usage.needsModemMonth) {
            do {
                usage.applyLive(try await read(client, modem ?? .monthTotals))
            } catch F50Error.unexpectedResponse {
                // A missing modem counter is not evidence of zero usage.
            }
        }
        if let live, live.onlySignal {
            try Task.checkCancellation()
            do {
                usage.applySignal(try await read(client, live))
            } catch F50Error.unexpectedResponse {
                // A missing radio snapshot must not erase a confirmed usage reading.
            }
        }
        return usage
    }

    // One owner for visible sampling and optional background alerts, never two timers.
    private func schedule() {
        samplingTask?.cancel()
        samplingTask = nil
        guard state == .connected, needsPanelData || notify else { return }
        samplingTask = Task { [weak self] in
            while !Task.isCancelled, let delay = await self?.poll() {
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    func poll() async -> Duration? {
        guard let client, isDetected, state == .connected, needsPanelData || notify else { return nil }
        do {
            if notify && (!needsPanelData || !demand.usage) {
                let delay = lastAlertCheck.map { $0 + Self.alertInterval - now() } ?? .zero
                if delay <= .zero {
                    let sample = try await Self.readLimitForAlert(client, read: read)
                    guard !Task.isCancelled, self.client === client else { return nil }
                    lastAlertCheck = now()
                    alerts?.observe(sample)
                } else if !needsPanelData {
                    return delay
                }
            }
            guard needsPanelData else { return Self.alertInterval }
            var next = readings
            let delay = lastUsage.map { $0 + Self.usageInterval - now() } ?? .zero
            if demand.usage && delay <= .zero {
                next = try await Self.readUsage(client, read: read, live: demand.live, showMonth: demand.month)
                guard !Task.isCancelled, self.client === client else { return nil }
                lastUsage = now()
                lastAlertCheck = lastUsage
                if notify { alerts?.observe(next) }
            } else if let live = demand.live {
                let sample = try await read(client, live)
                guard !Task.isCancelled, self.client === client else { return nil }
                if live.onlySignal { next.applySignal(sample) }
                else { next.applyLive(sample) }
            } else {
                return delay
            }
            if readings != next { readings = next }
            return demand.live == nil ? Self.usageInterval : .seconds(2)
        } catch {
            guard !Task.isCancelled, self.client === client else { return nil }
            if case F50Error.rejected = error {
                disconnect(.rejected)
                return nil
            }
            redetect()
            return needsPanelData ? .seconds(10) : Self.alertInterval
        }
    }

    private static func readLimitForAlert(_ client: F50Client, read: Read) async throws -> F50Readings {
        let plan = try await read(client, .limit)
        try Task.checkCancellation()
        guard plan.cap != nil else { return plan }
        if case .billingCycle = plan.limit, plan.used != nil, plan.cycleStart != nil { return plan }
        if case .monthly = plan.limit, plan.usesModemCounters {
            var sample = plan
            sample.applyLive(try await read(client, .monthTotals))
            return sample
        }
        var sample = try await read(client, .usage)
        sample.applyPlan(plan)
        if case .monthly = plan.limit, sample.needsModemMonth {
            try Task.checkCancellation()
            sample.applyLive(try await read(client, .monthTotals))
        }
        return sample
    }

    private static func failure(_ error: Error) -> State {
        switch error {
        case F50Error.rejected: .rejected
        case F50Error.unexpectedResponse: .incompatible
        default: .disconnected
        }
    }

    deinit {
        connectionTask?.cancel()
        samplingTask?.cancel()
        permissionTask?.cancel()
    }
}
