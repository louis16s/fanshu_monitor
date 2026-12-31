import Darwin
import Foundation

// A single, read-only stdio exchange. No listener, daemon, login or token RPC.
nonisolated enum CodexAppServer {
    static func readQuota() async throws -> CodexRateLimits {
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex"
        ]
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:))
        else { throw CodexUsageError.unavailable }
        let environment = try CodexUsageProxySettings.load().appServerEnvironment()
        return try await request(executable: URL(fileURLWithPath: path), environment: environment)
    }

    static func request(
        executable: URL, environment: [String: String],
        timeout: TimeInterval = CodexUsageClient.requestTimeout
    ) async throws -> CodexRateLimits {
        let exchange = Exchange()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                exchange.start(executable, environment: environment, timeout: timeout, completion: continuation)
            }
        } onCancel: {
            exchange.cancel()
        }
    }

    // Process, pipes, timeout and cancellation all mutate state on this queue.
    // A dispatch read source avoids blocking Swift's cooperative pool on pipe I/O.
    private final class Exchange: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.fanshu.monitor.codex-stdio", qos: .utility)
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private var reader: DispatchSourceRead?
        private var pending = Data()
        private var received = 0
        private var dialogue = CodexQuotaDialogue()
        private var cancelled = false
        private var completion: CheckedContinuation<CodexRateLimits, Error>?

        func start(
            _ executable: URL, environment: [String: String], timeout: TimeInterval,
            completion: CheckedContinuation<CodexRateLimits, Error>
        ) {
            queue.async { [self] in
                self.completion = completion
                guard !cancelled else { finish(.failure(CancellationError())); return }
                process.executableURL = executable
                process.arguments = ["app-server", "--listen", "stdio://"]
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                process.environment = environment
                process.standardInput = input
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do {
                    let writer = input.fileHandleForWriting
                    guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                        throw CodexUsageError.serverFailed
                    }
                    try process.run()
                    let readHandle = output.fileHandleForReading
                    let source = DispatchSource.makeReadSource(fileDescriptor: readHandle.fileDescriptor, queue: queue)
                    reader = source
                    source.setEventHandler { [weak self] in self?.readAvailable() }
                    source.setCancelHandler { try? readHandle.close() }
                    source.resume()
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.finish(.failure(CodexUsageError.networkTimedOut))
                    }
                    try writer.write(contentsOf: dialogue.initialize())
                } catch {
                    finish(.failure(CodexUsageError.serverFailed))
                }
            }
        }

        func cancel() {
            queue.async { [self] in
                cancelled = true
                finish(.failure(CancellationError()))
            }
        }

        private func readAvailable() {
            guard completion != nil else { return }
            var bytes = [UInt8](repeating: 0, count: 16 * 1024)
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            if count < 0, errno == EINTR || errno == EAGAIN { return }
            guard count > 0 else { finish(.failure(CodexUsageError.serverFailed)); return }
            received += count
            guard received <= 512 * 1024 else { finish(.failure(CodexUsageError.invalidPayload)); return }
            pending.append(contentsOf: bytes.prefix(count))
            do {
                while let end = pending.firstIndex(of: 0x0a) {
                    let line = pending[..<end]
                    pending.removeSubrange(...end)
                    if line.isEmpty { continue }
                    switch try dialogue.accept(line) {
                    case .ignore: continue
                    case .send(let request): try input.fileHandleForWriting.write(contentsOf: request)
                    case .done(let result):
                        finish(.success(result))
                        return
                    }
                }
            } catch let error as CodexUsageError {
                finish(.failure(error))
            } catch {
                finish(.failure(CodexUsageError.invalidPayload))
            }
        }

        private func finish(_ result: Result<CodexRateLimits, Error>) {
            guard let completion else { return }
            self.completion = nil
            reader?.cancel()
            reader = nil
            try? input.fileHandleForWriting.close()
            // EOF normally stops app-server. Bound cleanup even if the CLI stalls.
            if process.isRunning {
                queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [process, queue] in
                    guard process.isRunning else { return }
                    process.terminate()
                    queue.asyncAfter(deadline: .now() + .seconds(1)) {
                        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
                    }
                }
            }
            completion.resume(with: result)
        }
    }
}

nonisolated struct CodexQuotaDialogue {
    enum Step {
        case ignore, send(Data), done(CodexRateLimits)
    }

    func initialize() throws -> Data {
        let message: [String: Any] = [
            "method": "initialize", "id": 1,
            "params": [
                "clientInfo": ["name": "fanshu_monitor", "version": AppVersion.current, "title": "Fanshu Monitor"],
                "capabilities": ["experimentalApi": false, "requestAttestation": false]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: message) + Data([0x0a])
    }

    private struct Header: Decodable {
        let id: Int?
        let method: String?
        let error: Failure?
        struct Failure: Decodable { let code: Int }
    }

    private struct Reply<Payload: Decodable>: Decodable {
        let result: Payload
    }

    private struct AccountRead: Decodable {
        struct Account: Decodable { let type: String; let planType: String? }
        struct Routing: Decodable { let chatgptAccountId: String? }
        let account: Account?
        let workspaceRouting: Routing?
    }

    private var expectedID = 1
    private var partial: CodexRateLimits?

    mutating func accept(_ line: Data) throws -> Step {
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: line)
        guard header.method == nil, header.id == expectedID else { return .ignore }
        switch expectedID {
        case 1:
            guard header.error == nil else { throw CodexUsageError.serverFailed }
            expectedID = 2
            return .send(Data("""
                {"method":"initialized"}
                {"method":"account/rateLimits/read","id":2}

                """.utf8))
        case 2:
            if header.error == nil {
                let limits = try decoder.decode(Reply<CodexRateLimits>.self, from: line).result
                if !limits.needsAccount { return .done(limits) }
                partial = limits
            }
            // Some versions omit accountId or planType. Query the same process,
            // never a second login store. Do not ask for a token or force a refresh.
            expectedID = 3
            return .send(Data(#"{"method":"account/read","id":3,"params":{"refreshToken":false}}"#.utf8) + Data([0x0a]))
        default:
            guard header.error == nil else { throw CodexUsageError.serverFailed }
            let info = try decoder.decode(Reply<AccountRead>.self, from: line).result
            guard let account = info.account, account.type == "chatgpt" else { throw CodexUsageError.notLoggedIn }
            guard var limits = partial else { throw CodexUsageError.serverFailed }
            if let id = info.workspaceRouting?.chatgptAccountId, !id.isEmpty {
                if let reported = limits.accountId, !reported.isEmpty, reported != id {
                    throw CodexUsageError.invalidPayload
                }
                limits.accountId = id
            }
            limits.fallbackPlan = account.planType
            return .done(limits)
        }
    }
}
