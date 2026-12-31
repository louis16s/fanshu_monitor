import AppKit
import Foundation
import Testing
@testable import FanshuMonitor

@MainActor
struct F50DiscoveryTests {
    private func snapshot(_ hash: Any = Data([1]), service: String = "primary",
                          interface: String = "en0", router: String = "192.168.0.1") -> [String: Any] {
        [
            F50Network.globalKey: ["PrimaryService": service, "PrimaryInterface": interface, "Router": router],
            "State:/Network/Service/\(service)/IPv4": [
                "InterfaceName": interface, "Router": router, "NetworkSignatureHash": hash
            ]
        ]
    }

    @Test func identityRequiresMatchingPrimaryServiceAndSignature() throws {
        let first = try #require(F50Network(snapshot()))
        #expect(first == F50Network(snapshot()))
        #expect(first != F50Network(snapshot(Data([2]))))
        #expect(first != F50Network(snapshot(service: "secondary")))
        #expect(first != F50Network(snapshot(interface: "en1")))
        #expect(F50Network(snapshot(router: "192.168.1.1")) == nil)
        #expect(F50Network(snapshot(Data())) == nil)
        #expect(F50Network(snapshot("1")) == nil)
        #expect(F50Network([:]) == nil)
        var links = snapshot()
        links["State:/Network/Interface/en1/Link"] = ["Active": false]
        #expect(F50Network(links) == first)
        links["State:/Network/Interface/en0/Link"] = ["Active": false]
        #expect(F50Network(links) == nil)
        let key = "State:/Network/Service/primary/IPv4"
        var values = snapshot()
        values[key] = snapshot(interface: "en1")[key]
        #expect(F50Network(values) == nil)
        values[key] = snapshot(router: "192.168.1.1")[key]
        #expect(F50Network(values) == nil)
        values[key] = ["InterfaceName": "en0", "Router": "192.168.0.1"]
        #expect(F50Network(values) == nil)
        values[key] = nil
        values["State:/Network/Service/unrelated/IPv4"] = snapshot()[key]
        #expect(F50Network(values) == nil)
    }

    @Test func versionProbeIsPrivateAndReadOnly() {
        let request = F50VersionProbe.request
        #expect(request.url?.absoluteString == "http://192.168.0.1:2333/api/version_info")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(!request.httpShouldHandleCookies)
        #expect(request.timeoutInterval <= 2)
        for name in ["Authorization", "Cookie", "Proxy-Authorization", "kano-sign", "kano-t"] {
            #expect(request.value(forHTTPHeaderField: name) == nil)
        }
        let config = F50VersionProbe.configuration
        #expect(config.httpCookieStorage == nil)
        #expect(!config.httpShouldSetCookies)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.urlCache == nil)
        #expect(config.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.timeoutIntervalForResource <= 3)
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
            #expect(config.connectionProxyDictionary?[key] as? Int == 0)
        }
    }

    @Test func onlyExactTopLevelModelIdentifiesDevice() throws {
        let url = try #require(F50VersionProbe.request.url)
        let ok = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let version = #"{"model":"F50","app_ver":"4.1.6","app_ver_code":"20261123"}"#
        #expect(F50VersionProbe.matches(Data(version.utf8), response: ok))
        #expect(F50VersionProbe.matches(Data(#"{"model":"F50","app_ver":"5.0"}"#.utf8), response: ok))
        for other in ["", "<html>F50</html>", "{}", #"{"alias":"F50"}"#, #"{"model":50}"#,
                      #"{"model":"F50 Pro"}"#, #"{"model":"f50"}"#, #"{"data":{"model":"F50"}}"#] {
            #expect(!F50VersionProbe.matches(Data(other.utf8), response: ok))
        }
    }

    @Test func rejectsErrorsRedirectsAndUnexpectedOrigins() throws {
        let data = Data(#"{"model":"F50"}"#.utf8)
        let url = try #require(F50VersionProbe.request.url)
        let other = try #require(URL(string: "http://192.168.0.2:2333/api/version_info"))
        for (address, status) in [(url, 302), (url, 401), (url, 500), (other, 200), (url.appendingPathComponent("other"), 200)] {
            let response = try #require(HTTPURLResponse(url: address, statusCode: status, httpVersion: nil, headerFields: nil))
            #expect(!F50VersionProbe.matches(data, response: response))
        }
    }

    @MainActor private final class Source: F50Discovery.Source {
        let update: F50Discovery.Update
        var current: F50Network?
        var stopped = false

        init(_ update: @escaping F50Discovery.Update) { self.update = update }

        func send(_ network: F50Network?) {
            current = network
            update(network)
        }

        func snapshot(_ update: @escaping F50Discovery.Update) { update(current) }
        func stop() { stopped = true }
    }

    @MainActor private final class Fixture {
        let center = NotificationCenter()
        var clock = ContinuousClock.now
        var source: Source!
        var events: [Bool] = []
        var attempts = 0
        var result = true
        var holdNext = false
        var held: CheckedContinuation<Bool, Never>?
        var returned = false

        func makeDiscovery(onChange: @escaping @MainActor (Bool) -> Void = { _ in }) -> F50Discovery {
            F50Discovery(center: center, watch: { update in
                self.source = Source(update)
                return self.source
            }, probe: {
                self.attempts += 1
                guard self.holdNext else { return self.result }
                self.holdNext = false
                // Simulate an HTTP operation that completes despite cancellation.
                let success = await withCheckedContinuation { self.held = $0 }
                self.returned = true
                return success
            }, now: { self.clock }, onChange: { self.events.append($0); onChange($0) })
        }

        func release(_ success: Bool) {
            held?.resume(returning: success)
            held = nil
        }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition())
    }

    @MainActor private final class TestLogins: F50PasswordStore {
        var saved = Set<String>()
        var loads = 0
        var writes = 0
        var rejectLogin = false
        var failWrite = false
        var beforeReturn: (() -> Void)?
        var connections = 0

        @MainActor func load(for network: String) async throws -> String? {
            loads += 1
            beforeReturn?()
            return saved.contains(network) ? "fixture-only" : nil
        }

        @MainActor func save(_ password: String, for network: String) async throws {
            if failWrite { throw CocoaError(.fileWriteNoPermission) }
            writes += 1
            saved.insert(network)
        }

        @MainActor func remove(for network: String) async throws { saved.remove(network) }

        func read(_ endpoint: F50Client.Endpoint) throws -> F50Readings {
            if endpoint == .usage { connections += 1 }
            if rejectLogin { throw F50Error.rejected }
            return endpoint == .limit ? F50Readings(limit: .daily(100)) : F50Readings(today: 5)
        }

        func makeMonitor(defaults: UserDefaults, fixture: Fixture) -> F50Monitor {
            let monitor = F50Monitor(defaults: defaults, passwords: self, read: { _, endpoint in
                try await self.read(endpoint)
            })
            monitor.startDiscovery(make: fixture.makeDiscovery)
            return monitor
        }
    }

    @Test func remembersOnlyAfterSuccessAndOnlyOnTheVerifiedNetwork() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try #require(F50Network(snapshot()))
        let second = try #require(F50Network(snapshot(Data([2]))))
        let store = TestLogins()
        let fixture = Fixture()
        let monitor = store.makeMonitor(defaults: defaults, fixture: fixture)
        defer { monitor.stop() }
        fixture.source.send(first)
        try await eventually { monitor.isDetected }
        monitor.connect(password: "fixture-only")
        try await eventually { monitor.state == .connected }
        #expect(store.saved.isEmpty && !monitor.hasSavedPassword)
        monitor.disconnect()
        store.rejectLogin = true
        monitor.connect(password: "incorrect", remember: true)
        try await eventually { monitor.state == .rejected }
        #expect(store.saved.isEmpty && store.writes == 0)
        store.rejectLogin = false
        monitor.connect(password: "fixture-only", remember: true)
        try await eventually { monitor.state == .connected }
        #expect(monitor.hasSavedPassword && store.writes == 1)
        #expect(defaults.persistentDomain(forName: suite)?.values.allSatisfy { $0 is Bool } == true)
        monitor.disconnect()
        fixture.source.send(first)
        #expect(monitor.state == .signedOut && store.loads == 0)
        fixture.source.send(second)
        try await eventually { monitor.isDetected }
        #expect(!monitor.hasSavedPassword && store.loads == 0 && monitor.state == .signedOut)
        monitor.connect(password: "other", remember: true)
        try await eventually { monitor.state == .connected }
        await monitor.forgetPassword(for: first.credentialID)
        #expect(store.saved.count == 2)
        await monitor.forgetPassword(for: second.credentialID)
        #expect(!monitor.hasSavedPassword && store.saved == [first.credentialID])
        monitor.stop()

        let relaunched = store.makeMonitor(defaults: defaults, fixture: fixture)
        defer { relaunched.stop() }
        fixture.source.send(first)
        try await eventually { relaunched.state == .connected }
        #expect(store.loads == 1 && store.writes == 2)
        fixture.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        fixture.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        fixture.source.send(first)
        try await eventually { relaunched.state == .connected }
        #expect(store.loads == 2)
        fixture.source.send(nil)
        store.rejectLogin = true
        fixture.source.send(first)
        try await eventually { relaunched.state == .rejected }
        fixture.source.send(nil)
        fixture.source.send(first)
        try await eventually { relaunched.isDetected }
        #expect(relaunched.state == .signedOut && !relaunched.canConnectSaved && store.loads == 3)
    }

    @Test func routeChangeDuringKeychainLookupPreventsAnyLoginRequest() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try #require(F50Network(snapshot()))
        let second = try #require(F50Network(snapshot(Data([2]))))
        let store = TestLogins()
        let fixture = Fixture()
        let monitor = store.makeMonitor(defaults: defaults, fixture: fixture)
        defer { monitor.stop() }
        fixture.source.send(first)
        try await eventually { monitor.isDetected }
        monitor.connect(password: "fixture-only", remember: true)
        try await eventually { monitor.state == .connected }
        fixture.source.send(nil)
        // The OS has switched routes but its change notification hasn't arrived yet.
        store.beforeReturn = { fixture.source.current = second }
        fixture.source.send(first)
        try await eventually { store.loads == 1 && monitor.isDetected && !monitor.hasSavedPassword }
        #expect(store.connections == 1)
        #expect(monitor.state == .signedOut)
    }

    @Test func keychainFailureDoesNotLoseAnAuthenticatedSession() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = try #require(F50Network(snapshot()))
        let store = TestLogins()
        let fixture = Fixture()
        let monitor = store.makeMonitor(defaults: defaults, fixture: fixture)
        defer { monitor.stop() }
        fixture.source.send(network)
        try await eventually { monitor.isDetected }
        store.failWrite = true
        monitor.connect(password: "fixture-only", remember: true)
        try await eventually { monitor.state == .connected }
        #expect(monitor.keychainError && !monitor.hasSavedPassword)
        #expect(monitor.readings.remaining == 95 && !monitor.canConnectSaved)
    }

    @Test func noNetworkOrStoppedDoesNotProbe() async throws {
        let fixture = Fixture()
        let discovery = fixture.makeDiscovery()
        discovery.retry(force: true)
        #expect(fixture.source == nil)
        discovery.start()
        let first = try #require(fixture.source)
        discovery.start()
        #expect(fixture.source === first)
        first.send(nil)
        discovery.retry(force: true)
        #expect(fixture.events == [false])
        discovery.stop()
        discovery.stop()
        #expect(first.stopped)
        let network = try #require(F50Network(snapshot()))
        first.send(network)
        discovery.retry(force: true)
        await Task.yield()
        #expect(fixture.attempts == 0)
        #expect(fixture.events == [false])
    }

    @Test func sameLANEventsAndSuccessfulForcedRetryKeepSession() async throws {
        let network = try #require(F50Network(snapshot()))
        let fixture = Fixture()
        let discovery = fixture.makeDiscovery()
        defer { fixture.release(false); discovery.stop() }
        discovery.start()
        fixture.source.send(network)
        try await eventually { fixture.events == [true] }
        for _ in 0..<4 {
            fixture.clock += .seconds(17)
            fixture.source.send(network)
        }
        await Task.yield()
        #expect(fixture.attempts == 1)
        fixture.holdNext = true
        discovery.retry(force: true)
        try await eventually { fixture.held != nil }
        fixture.source.send(network)
        discovery.retry(force: true)
        #expect(fixture.events == [true])
        fixture.release(true)
        try await eventually { fixture.returned }
        #expect(fixture.attempts == 2)
        #expect(fixture.events == [true])
        fixture.source.send(nil)
        #expect(fixture.events == [true, false])
        fixture.source.send(network)
        try await eventually { fixture.events == [true, false, true] }
        #expect(fixture.attempts == 3)
    }

    @Test func panelRetriesAreThrottledAndAnActualFailureRevokesAvailability() async throws {
        let fixture = Fixture()
        let discovery = fixture.makeDiscovery()
        defer { discovery.stop() }
        fixture.result = false
        discovery.start()
        let network = try #require(F50Network(snapshot()))
        fixture.source.send(network)
        try await eventually { fixture.events == [false] }
        fixture.result = true
        fixture.clock += .seconds(29)
        discovery.retry(force: false)
        await Task.yield()
        #expect(fixture.attempts == 1)
        fixture.clock += .seconds(1)
        discovery.retry(force: false)
        try await eventually { fixture.events == [false, true] }
        fixture.result = false
        discovery.retry(force: true)
        try await eventually { fixture.events == [false, true, false] }
        #expect(fixture.attempts == 3)
    }

    @Test func sameGatewaySwitchAndReturnRejectLateSuccess() async throws {
        let first = try #require(F50Network(snapshot()))
        let second = try #require(F50Network(snapshot(Data([2]))))
        let fixture = Fixture()
        let discovery = fixture.makeDiscovery()
        defer { fixture.release(false); discovery.stop() }
        discovery.start()
        fixture.source.send(first)
        try await eventually { fixture.events == [true] }
        fixture.holdNext = true
        discovery.retry(force: true)
        try await eventually { fixture.held != nil }
        fixture.source.send(second)
        #expect(fixture.events == [true, false])
        try await eventually { fixture.events == [true, false, true] }
        fixture.result = false
        fixture.source.send(first)
        #expect(fixture.events == [true, false, true, false])
        try await eventually { fixture.attempts == 4 }
        fixture.release(true)
        try await eventually { fixture.returned }
        #expect(fixture.events == [true, false, true, false])
    }

    @Test func rechecksNetworkBeforeAcceptingSuccessWithoutPathNotification() async throws {
        let fixture = Fixture()
        let discovery = fixture.makeDiscovery()
        defer { fixture.release(false); discovery.stop() }
        fixture.holdNext = true
        discovery.start()
        let network = try #require(F50Network(snapshot()))
        fixture.source.send(network)
        try await eventually { fixture.held != nil }
        fixture.source.current = F50Network(snapshot(Data([2])))
        fixture.result = false
        fixture.release(true)
        try await eventually { fixture.attempts == 2 }
        #expect(fixture.events == [false])
    }

    @Test func stopAndRestartIgnoreLateFailureEvenOnTheSameNetwork() async throws {
        let network = try #require(F50Network(snapshot()))
        let fixture = Fixture()
        let discovery = fixture.makeDiscovery()
        defer { fixture.release(false); discovery.stop() }
        fixture.holdNext = true
        discovery.start()
        fixture.source.send(network)
        try await eventually { fixture.held != nil }
        discovery.stop()
        discovery.start()
        fixture.source.send(network)
        try await eventually { fixture.events == [false, true] }
        fixture.release(false)
        try await eventually { fixture.returned }
        #expect(fixture.events == [false, true])
        #expect(fixture.attempts == 2)
    }

    @Test func disappearingBeforeProbeStartsCancelsWork() async throws {
        let network = try #require(F50Network(snapshot()))
        let fixture = Fixture()
        var discovery: F50Discovery? = fixture.makeDiscovery()
        discovery?.start()
        fixture.source.send(network)
        fixture.source.send(nil)
        discovery = nil
        try await eventually { fixture.source.stopped }
        await Task.yield()
        #expect(fixture.events == [false])
        #expect(fixture.attempts == 0)
    }

    @Test func sleepAndWakeDropOldCallbacksAndReidentify() async throws {
        let network = try #require(F50Network(snapshot()))
        let fixture = Fixture()
        let discovery = fixture.makeDiscovery()
        discovery.start()
        let old = try #require(fixture.source)
        old.send(network)
        try await eventually { fixture.events == [true] }
        fixture.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(old.stopped)
        #expect(fixture.events == [true, false])
        discovery.retry(force: true)
        fixture.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(fixture.source !== old)
        fixture.source.send(network)
        try await eventually { fixture.events == [true, false, true] }
        old.send(nil)
        #expect(fixture.events == [true, false, true])
        #expect(fixture.attempts == 2)
        discovery.stop()
        #expect(fixture.events == [true, false, true, false])
        fixture.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(fixture.source.stopped)
    }
}
