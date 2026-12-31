import Foundation
import Testing
@testable import FanshuMonitor

struct CodexAppServerTests {
    @Test func standardHandshakeAndDedicatedCodexBucket() throws {
        var dialogue = CodexQuotaDialogue()
        let initialization = try dialogue.initialize()
        #expect(initialization.last == 10)
        let json = try #require(JSONSerialization.jsonObject(with: initialization) as? [String: Any])
        #expect(json["method"] as? String == "initialize")
        let params = try #require(json["params"] as? [String: Any])
        let capabilities = try #require(params["capabilities"] as? [String: Bool])
        #expect(capabilities["experimentalApi"] == false)
        guard case .send(let request) = try dialogue.accept(Data(#"{"id":1,"result":{}}"#.utf8)) else {
            Issue.record("Did not send the quota request")
            return
        }
        let lines = request.split(separator: 10)
        #expect(lines.count == 2)
        #expect(request.last == 10)
        for (line, method) in zip(lines, ["initialized", "account/rateLimits/read"]) {
            let body = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
            #expect(body["method"] as? String == method)
        }
        guard case .ignore = try dialogue.accept(Data(#"{"method":"account/updated","params":{}}"#.utf8)) else {
            Issue.record("Unexpected notification handling")
            return
        }
        let reply = Data("""
        {"id":2,"result":{"accountId":"fixture-a",
         "rateLimits":{"planType":"team","primary":{"usedPercent":99,"windowDurationMins":300}},
         "rateLimitsByLimitId":{
           "codex":{"planType":"plus","primary":{"windowDurationMins":10080,"usedPercent":17,"resetsAt":1800000000}},
           "other":{"primary":{"usedPercent":"not a Codex bucket"}}},
         "rateLimitResetCredits":{"availableCount":4}}}
        """.utf8)
        guard case .done(let limits) = try dialogue.accept(reply) else {
            Issue.record("A full response should require no account lookup")
            return
        }
        let report = try limits.report()
        #expect(report.accountKey?.count == 32)
        #expect(report.accountKey != "fixture-a")
        #expect(report.planType == "plus")
        #expect(report.periods.map(\.id) == ["week"])
        #expect(report.periods.first?.remaining == 83)
        #expect(report.resetCredits == 4)
    }

    @Test func accountFallbackIsReadOnlyAndRejectsMixedIdentities() throws {
        for mixed in [false, true] {
            var dialogue = CodexQuotaDialogue()
            _ = try dialogue.accept(Data(#"{"id":1,"result":{}}"#.utf8))
            let id = mixed ? #""accountId":"other","# : ""
            let line = Data(#"{"id":2,"result":{\#(id)"rateLimits":{"primary":{"windowDurationMins":300,"usedPercent":17}}}}"#.utf8)
            guard case .send(let request) = try dialogue.accept(line) else {
                Issue.record("Missing plan should trigger account/read")
                return
            }
            let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
            #expect(body["method"] as? String == "account/read")
            #expect((body["params"] as? [String: Bool]) == ["refreshToken": false])
            let info = Data(#"{"id":3,"result":{"account":{"type":"chatgpt","planType":"pro"},"workspaceRouting":{"chatgptAccountId":"first"}}}"#.utf8)
            if mixed {
                #expect(throws: CodexUsageError.invalidPayload) { try dialogue.accept(info) }
            } else if case .done(let limits) = try dialogue.accept(info) {
                let report = try limits.report()
                #expect(report.planType == "pro")
                #expect(report.accountKey != nil)
            } else {
                Issue.record("Did not finish the account fallback")
            }
        }
    }

    @Test func unsignedResponseDoesNotBecomeZeroOrLeakServerText() throws {
        var dialogue = CodexQuotaDialogue()
        _ = try dialogue.accept(Data(#"{"id":1,"result":{}}"#.utf8))
        _ = try dialogue.accept(Data(#"{"id":2,"error":{"code":-32000,"message":"private diagnostic"}}"#.utf8))
        #expect(throws: CodexUsageError.notLoggedIn) {
            try dialogue.accept(Data(#"{"id":3,"result":{"account":null}}"#.utf8))
        }
        for json in [
            #"{"rateLimits":{"primary":null,"secondary":null}}"#,
            #"{"rateLimits":{"limitId":"other","primary":{"usedPercent":8,"windowDurationMins":300}}}"#,
            #"{"rateLimits":{"primary":{"usedPercent":5,"windowDurationMins":1440}}}"#
        ] {
            let limits = try CodexRateLimits.fixture(json)
            #expect(throws: CodexUsageError.invalidPayload) { try limits.report() }
        }
    }

    @Test func changingTheOfficialAccountResetsHistoryWithoutFileChanges() async throws {
        let responses = AsyncStream<CodexRateLimits>.makeStream()
        for (account, used) in [("first", 15), ("first", 20), ("second", 80)] {
            let json = #"{"accountId":"\#(account)","rateLimits":{"primary":{"usedPercent":\#(used),"windowDurationMins":300}}}"#
            responses.continuation.yield(try .fixture(json))
        }
        responses.continuation.finish()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = CodexUsageClient(loginMarkerURL: marker, transport: {
            for await next in responses.stream { return next }
            throw CodexUsageError.notLoggedIn
        })
        let sampler = CodexQuotaSampler(client: client, saveReport: { _ in })
        let a = await sampler.sample(previous: nil, force: true)
        let a2 = await sampler.sample(previous: a, force: true)
        #expect(a2.samples == [85, 80])
        #expect(await sampler.effectiveRefreshInterval(defaultInterval: 300, adaptiveInterval: 60) == 60)
        let b = await sampler.sample(previous: a2, force: true)
        #expect(b.samples == [20])
        #expect(a2.context != b.context)
        #expect(await sampler.effectiveRefreshInterval(defaultInterval: 300, adaptiveInterval: 60) == 300)
        let result = await sampler.refresh(previous: b, force: true, refreshInterval: 300, adaptiveRefreshInterval: 60)
        let signedOut = result.module
        #expect(result.lastSuccessfulRefreshDate == nil)
        #expect(result.scheduledResetRefreshDate == nil)
        #expect(signedOut.samples.isEmpty)
        #expect(signedOut.context?.accountKey == nil)
        #expect(signedOut.metrics.first { $0.name == "five-hour" }?.value == "--")
        let retried = await sampler.sample(previous: b)
        #expect(retried.samples.isEmpty)
        #expect(retried.context?.accountKey == nil)
    }

    @Test func appServerProxySettingsAreScopedToChild() throws {
        let inherited = ["HTTPS_PROXY": "http://127.0.0.1:1234", "NO_PROXY": "localhost,127.0.0.1,::1"]
        for (type, scheme) in [("socks5", "socks5h"), ("http", "http")] {
            let options = CodexUsageProxySettings(enabled: true, host: "127.0.0.1", port: 10808, type: type)
            let env = try options.appServerEnvironment(inherited: inherited)
            #expect(env["HTTPS_PROXY"] == "\(scheme)://127.0.0.1:10808")
            #expect(env["https_proxy"] == env["HTTPS_PROXY"])
            #expect(env["NO_PROXY"] == inherited["NO_PROXY"])
        }
        let disabled = CodexUsageProxySettings(enabled: false, host: "", port: 0, type: "http")
        #expect(try disabled.appServerEnvironment(inherited: inherited) == inherited)
        for host in ["user@proxy", "http://invalid", "a b", "bad/host", "host?x"] {
            let invalid = CodexUsageProxySettings(enabled: true, host: host, port: 1, type: "http")
            #expect(throws: CodexUsageError.proxyConnectionFailed) {
                try invalid.appServerEnvironment(inherited: inherited)
            }
        }
    }

    @MainActor @Test func markerReplacementAndRecreationAreObservedWithoutReadingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("marker")
        try Data("a".utf8).write(to: marker)
        var changes: [String?] = []
        var observer: CodexLoginObserver? = CodexLoginObserver(marker: marker) { changes.append($0) }
        #expect(observer != nil)
        for (index, value) in ["b", nil, "c"].enumerated() {
            if let value {
                try Data(value.utf8).write(to: marker, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: marker)
            }
            for _ in 0..<60 where changes.count <= index { try await Task.sleep(for: .milliseconds(30)) }
            try #require(changes.count == index + 1)
            #expect(changes[index] == CodexHome.revision(at: marker))
        }
        observer = nil
        try Data("d".utf8).write(to: marker, options: .atomic)
        try await Task.sleep(for: .milliseconds(300))
        #expect(changes.count == 3)
    }

    private func withFixture(
        _ body: String, isolation: isolated (any Actor)? = #isolation, run: (URL) async throws -> Void
    ) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = "#!/bin/sh\n" + body
        try Data(source.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        try await run(file)
    }

    @Test func readsOnlyTheCurrentCLIHomeWithoutLoginOrProfileOverrides() async throws {
        try await withFixture(#"""
        set -eu
        test "$*" = "app-server --listen stdio://"
        test "$CODEX_HOME" = "/tmp/current-cli"
        read -r hello
        printf '%s\n' '{"id":1,"result":{}}'
        read -r initialized
        read -r query
        test "$query" = '{"method":"account/rateLimits/read","id":2}'
        printf '%s\n' '{"id":2,"result":{"accountId":"current","rateLimits":{"planType":"plus","secondary":{"windowDurationMins":10080,"usedPercent":21}}}}'
        """#) { url in
            let limits = try await CodexAppServer.request(
                executable: url, environment: ["CODEX_HOME": "/tmp/current-cli"], timeout: 3
            )
            #expect(try limits.report().periods.first?.remaining == 79)
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func onlySharedLoginChangesReachThePanel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("shared-login-b")
        let desktop = root.appendingPathComponent("desktop-login-b")
        try await withFixture(#"""
        read -r hello
        printf '%s\n' '{"id":1,"result":{}}'
        read -r initialized
        read -r query
        if test -f "$SHARED_B"; then
            printf '%s\n' '{"id":2,"result":{"accountId":"test-b","rateLimits":{"planType":"pro","primary":{"windowDurationMins":300,"usedPercent":65},"secondary":{"windowDurationMins":10080,"usedPercent":45}}}}'
        else
            printf '%s\n' '{"id":2,"result":{"accountId":"test-a","rateLimits":{"planType":"plus","primary":{"windowDurationMins":10080,"usedPercent":10}}}}'
        fi
        """#) { url in
            let client = CodexUsageClient(loginMarkerURL: marker, transport: {
                try await CodexAppServer.request(executable: url, environment: ["SHARED_B": marker.path])
            })
            let sampler = CodexQuotaSampler(client: client, saveReport: { _ in })
            let coordinator = SamplingCoordinator { sampler }
            let first = try #require(await coordinator.refreshCodex(previous: nil, force: true))
            var displayed = [first.module]
            var events = 0
            let observer = CodexLoginObserver(marker: marker) { revision in
                guard displayed.first?.context?.revision != revision else { return }
                events += 1
                Task { @MainActor in
                    if let next = await coordinator.refreshCodex(previous: displayed.first, force: true) {
                        displayed = MonitorModuleMergePolicy.replacing(next.module, in: displayed)
                    }
                }
            }
            defer { withExtendedLifetime(observer) {} }
            try Data("desktop B".utf8).write(to: desktop, options: .atomic)
            try await Task.sleep(for: .milliseconds(350))
            #expect(events == 0)
            let stillA = try #require(await coordinator.refreshCodex(previous: first.module, force: true))
            #expect(first.module.context == stillA.module.context)
            let initial = CodexQuotaPresentation(metrics: stillA.module.metrics)
            #expect(initial.weeklyText == "90%")
            #expect(!initial.hasFiveHourQuota)

            // No explicit refresh: the file event must drive the full exchange.
            try Data("shared B".utf8).write(to: marker, options: .atomic)
            for _ in 0..<100 where displayed.first?.summary != "Pro" {
                try await Task.sleep(for: .milliseconds(30))
            }
            let switched = try #require(displayed.first)
            let final = CodexQuotaPresentation(metrics: switched.metrics)
            #expect(events == 1)
            #expect(switched.context?.accountKey != stillA.module.context?.accountKey)
            #expect(final.fiveHourText == "35%")
            #expect(final.weeklyText == "55%")
            #expect(switched.samples == [35])
        }
    }

    @Test(.timeLimit(.minutes(1))) func earlyExitAndOversizedRepliesFailClosed() async throws {
        try await withFixture("exit 0") { url in
            await #expect(throws: CodexUsageError.serverFailed) {
                try await CodexAppServer.request(executable: url, environment: [:], timeout: 3)
            }
        }
        try await withFixture("read -r hello\nexec /bin/dd if=/dev/zero bs=65536 count=9") { url in
            await #expect(throws: CodexUsageError.invalidPayload) {
                try await CodexAppServer.request(executable: url, environment: [:], timeout: 3)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func stdioHandlesFragmentationAndIgnoresNotifications() async throws {
        try await withFixture(#"""
        read -r hello
        printf '%s\n' '{"id":1,"result":{}}'
        read -r initialized
        read -r query
        printf '%s\n' '{"method":"account/updated","params":{}}'
        printf '%s' '{"id":2,"result":{"accountId":"test","rateLimits":'
        /bin/sleep 0.02
        printf '%s\n' '{"planType":"plus","secondary":{"windowDurationMins":10080,"usedPercent":21}}}}'
        """#) { url in
            let limits = try await CodexAppServer.request(executable: url, environment: [:], timeout: 4)
            let report = try limits.report()
            #expect(report.periods.first?.remaining == 79)
        }
    }

    @Test(.timeLimit(.minutes(1))) func stuckAndCancelledProcessesAreBounded() async throws {
        try await withFixture("read -r hello\nread -r waitForEOF") { url in
            await #expect(throws: CodexUsageError.networkTimedOut) {
                try await CodexAppServer.request(executable: url, environment: [:], timeout: 0.3)
            }
            let task = Task { try await CodexAppServer.request(executable: url, environment: [:]) }
            try await Task.sleep(for: .milliseconds(80))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
    }
}
