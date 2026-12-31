import Darwin
import Foundation

nonisolated enum CodexHome {
    static let directory: URL = {
        if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }()
    static let loginFile = directory.appendingPathComponent("auth.json")

    // Scope snapshots to a file generation, without storing any credentials or user identifiers.
    static func revision(at url: URL = loginFile) -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return "\(info.st_dev):\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_size)"
    }
}

// Watch metadata only. A CLI login can replace the file atomically, or remove
// it first. During the gap watch the directory until the new marker appears.
@MainActor
final class CodexLoginObserver {
    private let marker: URL
    private var revision: String?
    private let onChange: (String?) -> Void
    private var source: DispatchSourceFileSystemObject?
    private var pending: Task<Void, Never>?

    init(marker: URL = CodexHome.loginFile, onChange: @escaping (String?) -> Void) {
        self.marker = marker
        self.onChange = onChange
        revision = CodexHome.revision(at: marker)
        observe()
    }

    private func observe() {
        source?.cancel()
        source = nil
        let file = open(marker.path, O_EVTONLY | O_CLOEXEC)
        let fd = file >= 0 ? file : open(marker.deletingLastPathComponent().path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let next = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: .main
        )
        next.setCancelHandler { close(fd) }
        next.setEventHandler { [weak self] in self?.scheduleCheck() }
        source = next
        next.resume()
        if revision != CodexHome.revision(at: marker) { scheduleCheck() }
    }

    private func scheduleCheck() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self else { return }
            self.pending = nil
            let current = CodexHome.revision(at: self.marker)
            guard current != self.revision else { return }
            self.revision = current
            self.observe()
            self.onChange(current)
        }
    }

    deinit {
        source?.cancel()
        pending?.cancel()
    }
}
