import Foundation
import OSLog
import Darwin

nonisolated struct CodexTaskProgress: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let completedSteps: Int
    let totalSteps: Int
    let activeStep: String?

    var percent: Double? {
        guard totalSteps > 0 else { return nil }
        return Double(completedSteps) / Double(totalSteps) * 100
    }

    var countText: String {
        guard totalSteps > 0 else { return String(localized: "codex.task.running") }
        return "\(completedSteps)/\(totalSteps)"
    }
}

actor CodexTaskProgressReader {
    // A rollout can survive an interrupted Codex process without receiving a
    // terminal event. Keep the fallback long enough for quiet tool calls, but
    // never let an abandoned task remain visible indefinitely.
    static let staleTaskTimeout: TimeInterval = 120
    // Some tools return just after two minutes. Only an outstanding, paired
    // call warrants extra time, and even that must expire after a crash.
    static let pendingToolTimeout: TimeInterval = 300
    private static let readChunkBytes = 256 * 1_024
    private static let maximumRecordBytes = 1_024 * 1_024
    static let maximumRolloutReadBytes: UInt64 = 2 * 1_024 * 1_024
    private static let maximumCachedTitles = 256
    private static let threadIDRegex = try? NSRegularExpression(
        pattern: #"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$"#
    )

    private struct FileIdentity: Equatable {
        let volume: UInt64
        let file: UInt64

        init?(attributes: [FileAttributeKey: Any]) {
            guard let volume = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
                  let file = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else {
                return nil
            }
            self.volume = volume
            self.file = file
        }
    }

    private struct JSONLineBuffer {
        var remainder = Data()
        var isDroppingPartialLine = false
        private(set) var deferredBytes: UInt64 = 0

        // Keep the observed EOF as the high-water mark. Revisit a large
        // unfinished record only when the file actually grows.
        mutating func deferTail(above limit: Int = 16 * 1024) {
            guard remainder.count > limit else { return }
            deferredBytes = UInt64(remainder.count)
            remainder = Data()
        }

        mutating func consume(_ data: Data, processLine: (Data.SubSequence) -> Void) {
            deferredBytes = 0
            let limit = CodexTaskProgressReader.maximumRecordBytes
            var start = data.startIndex
            while let end = data[start...].firstIndex(of: 0x0A) {
                let fragment = data[start..<end]
                if !isDroppingPartialLine, remainder.count + fragment.count <= limit {
                    if remainder.isEmpty {
                        if !fragment.isEmpty { autoreleasepool { processLine(fragment) } }
                    } else {
                        remainder.append(fragment)
                        autoreleasepool { processLine(remainder) }
                    }
                }
                if !remainder.isEmpty { remainder = Data() }
                isDroppingPartialLine = false
                start = data.index(after: end)
            }
            // Only an incomplete record needs to outlive this read.
            guard !isDroppingPartialLine, start < data.endIndex else { return }
            let tail = data[start...]
            if remainder.count + tail.count > limit {
                remainder = Data()
                isDroppingPartialLine = true
            } else {
                remainder.append(tail)
            }
        }
    }

    private struct RolloutState {
        var offset: UInt64 = 0
        var fileIdentity: FileIdentity?
        var lines = JSONLineBuffer()
        var currentTurnID: String?
        var hasEnded = false
        var isTaskActive = false
        var completedSteps = 0
        var totalSteps = 0
        var activeStep: String?
        var lastActivityAt: Date?
        var pendingCalls: Set<String> = []

        var idleLimit: TimeInterval {
            pendingCalls.isEmpty ? CodexTaskProgressReader.staleTaskTimeout : CodexTaskProgressReader.pendingToolTimeout
        }

        mutating func resetTask(ended: Bool = false) {
            hasEnded = ended
            currentTurnID = nil
            isTaskActive = false
            completedSteps = 0
            totalSteps = 0
            activeStep = nil
            lastActivityAt = nil
            pendingCalls.removeAll()
        }
    }

    private struct RolloutCandidate {
        let url: URL
        let threadID: String
        let modifiedAt: Date
    }

    private let sessionsRoot: URL
    private let sessionIndexURL: URL
    private var candidates: [RolloutCandidate] = []
    private var statesByURL: [URL: RolloutState] = [:]
    private var titleByThreadID: [String: String] = [:]
    private var titleOrderByThreadID: [String: UInt64] = [:]
    private var titleOrder: UInt64 = 0
    private var missingTitleIDs: Set<String> = []
    private var lastDiscovery = Date.distantPast
    private var lastObservedDate: Date?
    private var sessionIndexOffset: UInt64 = 0
    private var sessionIndexIdentity: FileIdentity?
    private var sessionIndexLines = JSONLineBuffer()
    private var indexRevision: String?

    init(
        sessionsRoot: URL = CodexHome.directory.appendingPathComponent("sessions", isDirectory: true),
        sessionIndexURL: URL = CodexHome.directory.appendingPathComponent("session_index.jsonl")
    ) {
        self.sessionsRoot = sessionsRoot
        self.sessionIndexURL = sessionIndexURL
    }

    func trimIdleCache() {
        for url in Array(statesByURL.keys) {
            statesByURL[url]?.lines.deferTail(above: 0)
        }
        sessionIndexLines.deferTail(above: 0)
        let pinned = Set(candidates.map(\.threadID))
        titleByThreadID = titleByThreadID.filter { pinned.contains($0.key) }
        titleOrderByThreadID = titleOrderByThreadID.filter { pinned.contains($0.key) }
    }

    func load(now: Date = Date(), refreshDiscovery: Bool = false) -> [CodexTaskProgress] {
        guard !Task.isCancelled else { return [] }
        if let lastObservedDate, now < lastObservedDate {
            lastDiscovery = .distantPast
            for url in Array(statesByURL.keys) {
                guard var state = statesByURL[url], state.isTaskActive else { continue }
                state.lastActivityAt = now
                statesByURL[url] = state
            }
        }
        lastObservedDate = now

        let revision = CodexHome.revision(at: sessionIndexURL)
        if refreshDiscovery || revision != indexRevision || now.timeIntervalSince(lastDiscovery) >= 30 {
            indexRevision = revision
            discoverRecentRollouts(now: now)
        }
        guard !Task.isCancelled else {
            lastDiscovery = .distantPast
            return []
        }

        var result: [CodexTaskProgress] = []
        var included = Set<String>()
        for candidate in candidates {
            guard !Task.isCancelled else { return [] }
            var state = statesByURL.removeValue(forKey: candidate.url) ?? RolloutState()
            update(candidate: candidate, state: &state, now: now)
            statesByURL[candidate.url] = state
            guard state.isTaskActive, included.insert(candidate.threadID).inserted else { continue }

            result.append(
                CodexTaskProgress(
                    id: candidate.threadID,
                    title: titleByThreadID[candidate.threadID] ?? "Codex 任务",
                    completedSteps: state.completedSteps,
                    totalSteps: state.totalSteps,
                    activeStep: state.activeStep
                )
            )
        }
        return Task.isCancelled ? [] : result
    }

    #if DEBUG
    func retainedStateCounts() -> (candidates: Int, titles: Int, bufferedBytes: Int) {
        (
            candidates.count,
            titleByThreadID.count,
            sessionIndexLines.remainder.count + statesByURL.values.reduce(0) { $0 + $1.lines.remainder.count }
        )
    }
    #endif

    private func discoverRecentRollouts(now: Date) {
        lastDiscovery = now

        do {
            candidates = try recentRollouts(now: now)
        } catch {
            if !Task.isCancelled {
                AppLogger.codex.debug("Session directory temporarily unavailable; keeping current task state")
            }
            return
        }
        let retainedURLs = Set(candidates.map(\.url))
        statesByURL = statesByURL.filter { retainedURLs.contains($0.key) }
        missingTitleIDs.formIntersection(Set(candidates.map(\.threadID)))
        guard !candidates.isEmpty else { return }
        let readWholeIndex = updateSessionTitles()
        recoverMissingTitles(indexWasFullyRead: readWholeIndex)
    }

    private func recentRollouts(now: Date) throws -> [RolloutCandidate] {
        guard let enumerator = FileManager.default.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            let status = sessionsRoot.path.withCString { Darwin.access($0, F_OK) }
            if status == -1, errno == ENOENT { return [] }
            throw CocoaError(.fileReadUnknown)
        }

        let known = Dictionary(uniqueKeysWithValues: candidates.map { ($0.url, $0.threadID) })
        var discovered: [RolloutCandidate] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            guard url.pathExtension == "jsonl",
                  url.lastPathComponent.hasPrefix("rollout-")
            else {
                continue
            }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true, let modifiedAt = values?.contentModificationDate,
                  now.timeIntervalSince(modifiedAt) < Self.pendingToolTimeout,
                  let filenameID = threadID(from: url) else {
                continue
            }
            guard let id = known[url] ?? conversationID(at: url, fallback: filenameID) else { continue }
            discovered.append(RolloutCandidate(url: url, threadID: id, modifiedAt: modifiedAt))
        }

        return discovered.sorted {
            $0.modifiedAt == $1.modifiedAt ? $0.url.path < $1.url.path : $0.modifiedAt > $1.modifiedAt
        }
    }

    // A migrated conversation may no longer match its filename. A subagent's
    // own rollout is work within the parent, not another desktop conversation.
    private func conversationID(at url: URL, fallback: String) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return fallback }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 128 * 1024),
              let end = prefix.firstIndex(of: 10),
              let record = try? JSONSerialization.jsonObject(with: prefix[..<end]) as? [String: Any],
              record["type"] as? String == "session_meta",
              let payload = record["payload"] as? [String: Any] else { return fallback }
        if let source = payload["source"] as? [String: Any], source["subagent"] != nil { return nil }
        guard let id = payload["id"] as? String, UUID(uuidString: id) != nil else { return fallback }
        return id.lowercased()
    }

    private func update(candidate: RolloutCandidate, state: inout RolloutState, now: Date) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: candidate.url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.uint64Value
        else {
            // Keep the last known task during transient filesystem failures. The
            // next discovery pass removes files that are genuinely gone.
            expireIfStale(state: &state, now: now)
            return
        }

        let fileIdentity = FileIdentity(attributes: attributes)
        let replaced = state.fileIdentity != nil && fileIdentity != nil && state.fileIdentity != fileIdentity
        if replaced || fileSize < state.offset {
            state = RolloutState()
        }
        state.fileIdentity = fileIdentity

        if let modifiedAt = attributes[.modificationDate] as? Date,
           state.isTaskActive,
           now.timeIntervalSince(modifiedAt) >= state.idleLimit {
            state.resetTask()
            return
        }

        guard fileSize > state.offset else {
            expireIfStale(state: &state, now: now)
            return
        }

        let initialRead = state.offset == 0
        guard let handle = try? FileHandle(forReadingFrom: candidate.url) else {
            expireIfStale(state: &state, now: now)
            return
        }
        defer { try? handle.close() }
        defer { state.lines.deferTail() }

        do {
            let readOffset = initialRead
                ? try initialReadOffset(handle: handle, fileSize: fileSize)
                : state.offset - state.lines.deferredBytes
            try Task.checkCancellation()
            if initialRead && readOffset > 0 {
                try handle.seek(toOffset: readOffset - 1)
                state.lines.isDroppingPartialLine = try handle.read(upToCount: 1) != Data([0x0A])
            }
            try handle.seek(toOffset: readOffset)
            let readLimit = readOffset + min(Self.maximumRolloutReadBytes, fileSize - readOffset)
            _ = try readChunks(handle: handle, fileSize: readLimit) { data, offset in
                var lines = JSONLineBuffer()
                swap(&lines, &state.lines)
                lines.consume(data) { line in
                    process(line: line, state: &state, now: now)
                }
                state.lines = lines
                state.offset = offset
            }
        } catch {
            expireIfStale(state: &state, now: now)
            return
        }

        expireIfStale(state: &state, now: now)
    }

    private func initialReadOffset(handle: FileHandle, fileSize: UInt64) throws -> UInt64 {
        guard fileSize > Self.maximumRolloutReadBytes else { return 0 }
        let chunkSize = UInt64(Self.readChunkBytes)
        let maximumSearchBytes: UInt64 = 16 * 1_024 * 1_024
        let lowerBound = fileSize > maximumSearchBytes ? fileSize - maximumSearchBytes : 0
        var chunkEnd = fileSize
        while chunkEnd > lowerBound {
            try Task.checkCancellation()
            let chunkStart = max(lowerBound, chunkEnd > chunkSize ? chunkEnd - chunkSize : 0)
            do {
                let containsLifecycle = try autoreleasepool {
                    try handle.seek(toOffset: chunkStart)
                    let data = try handle.read(upToCount: Int(chunkEnd - chunkStart)) ?? Data()
                    return Self.lifecycleEventMarkers.contains { marker in
                        data.range(of: marker) != nil
                    }
                }
                if containsLifecycle {
                    return chunkStart
                }
            } catch {
                break
            }
            chunkEnd = chunkStart
        }
        return lowerBound
    }

    private func process(line: Data.SubSequence, state: inout RolloutState, now: Date) {
        guard let root = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = root["payload"] as? [String: Any],
              let payloadType = payload["type"] as? String
        else {
            return
        }

        let eventTime = (root["timestamp"] as? String).flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        } ?? now

        if root["type"] as? String == "event_msg" {
            switch payloadType {
            case "task_started", "turn_started":
                state.resetTask()
                state.isTaskActive = true
                state.currentTurnID = payload["turn_id"] as? String
                state.lastActivityAt = eventTime
            case "item_started", "item_completed":
                guard !state.hasEnded, let turn = payload["turn_id"] as? String, !turn.isEmpty,
                      let item = payload["item"] as? [String: Any],
                      let kind = item["type"] as? String else { return }
                if kind == "AgentMessage", item["phase"] as? String == "final_answer" {
                    // A tool can publish an AgentMessage while its turn keeps
                    // running. Only an actual final response or terminal event
                    // rules out later activity in this turn.
                    if state.pendingCalls.isEmpty, state.currentTurnID == nil || state.currentTurnID == turn {
                        state.resetTask()
                    }
                    return
                }
                // A long turn can start many megabytes before the tail. Only
                // turn-scoped work, not a usage counter or file touch, can resume it.
                guard Self.workItemTypes.contains(kind),
                      state.currentTurnID == nil || state.currentTurnID == turn else { return }
                state.isTaskActive = true
                state.currentTurnID = turn
                state.lastActivityAt = eventTime
            case let type where Self.terminalTaskEventTypes.contains(type):
                let completedTurnID = payload["turn_id"] as? String
                if state.currentTurnID == nil || completedTurnID == nil || completedTurnID == state.currentTurnID {
                    state.resetTask(ended: true)
                }
            default:
                if state.isTaskActive,
                   ["agent_message", "agent_reasoning", "token_count"].contains(payloadType) {
                    state.lastActivityAt = eventTime
                }
                break
            }
            return
        }

        guard root["type"] as? String == "response_item" else { return }
        if payloadType == "message", payload["role"] as? String == "assistant",
           payload["channel"] as? String == "final" || payload["phase"] as? String == "final_answer" {
            state.resetTask(ended: true)
            return
        }
        guard state.isTaskActive else { return }
        if let id = payload["call_id"] as? String, !id.isEmpty, id.utf8.count <= 128 {
            switch payloadType {
            case "function_call", "custom_tool_call":
                if state.pendingCalls.count < 32 { state.pendingCalls.insert(id) }
            case "function_call_output", "custom_tool_call_output":
                state.pendingCalls.remove(id)
            default: break
            }
        }
        if payloadType != "message" || payload["role"] as? String == "assistant" {
            state.lastActivityAt = eventTime
        }
        guard let input = planInput(payload: payload, payloadType: payloadType) else { return }
        applyPlan(from: input, state: &state)
    }

    private func expireIfStale(state: inout RolloutState, now: Date) {
        guard state.isTaskActive,
              let lastActivityAt = state.lastActivityAt,
              now.timeIntervalSince(lastActivityAt) >= state.idleLimit else {
            return
        }
        state.resetTask()
    }

    private static let terminalTaskEventTypes: Set<String> = [
        "task_complete",
        "task_failed",
        "task_cancelled",
        "task_canceled",
        "task_aborted",
        "turn_complete",
        "turn_failed",
        "turn_cancelled",
        "turn_canceled",
        "turn_aborted",
        "session_end",
        "session_ended",
        "interrupted"
    ]

    private static let workItemTypes: Set<String> = [
        "Reasoning", "AgentMessage", "CommandExecution", "McpToolCall", "DynamicToolCall",
        "FileChange", "WebSearch", "ImageGeneration", "Plan", "CollabAgentToolCall"
    ]

    private static let lifecycleEventMarkers = terminalTaskEventTypes.union([
        "task_started", "turn_started", "item_started", "item_completed"
    ]).map {
        Data(("\"type\":\"" + $0 + "\"").utf8)
    }

    private func planInput(payload: [String: Any], payloadType: String) -> String? {
        if payloadType == "function_call",
           payload["name"] as? String == "update_plan" {
            return payload["arguments"] as? String
        }
        if payloadType == "custom_tool_call",
           let input = payload["input"] as? String,
           payload["name"] as? String == "update_plan" || input.contains("update_plan") {
            return input
        }
        return nil
    }

    private func applyPlan(from input: String, state: inout RolloutState) {
        if let data = input.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let plan = root["plan"] as? [[String: Any]] {
            let entries = plan.compactMap { item -> (step: String, status: String)? in
                guard let step = item["step"] as? String,
                      let status = item["status"] as? String else {
                    return nil
                }
                return (step, status)
            }
            if !entries.isEmpty {
                applyPlanEntries(entries, state: &state)
                return
            }
        }

        let pattern = #"step\s*:\s*\"((?:\\.|[^\"])*)\"\s*,\s*status\s*:\s*\"(pending|in_progress|completed)\""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let range = NSRange(input.startIndex..., in: input)
        let matches = regex.matches(in: input, range: range)
        guard !matches.isEmpty else { return }

        var entries: [(step: String, status: String)] = []
        for match in matches {
            guard let stepRange = Range(match.range(at: 1), in: input),
                  let statusRange = Range(match.range(at: 2), in: input)
            else {
                continue
            }
            let step = String(input[stepRange]).replacingOccurrences(of: #"\""#, with: "\"")
            entries.append((step, String(input[statusRange])))
        }
        applyPlanEntries(entries, state: &state)
    }

    private func applyPlanEntries(
        _ entries: [(step: String, status: String)],
        state: inout RolloutState
    ) {
        state.totalSteps = entries.count
        let completed = entries.lazy.filter { $0.status == "completed" }.count
        state.completedSteps = min(completed, state.totalSteps)
        state.activeStep = entries.first { $0.status == "in_progress" }?.step
    }

    private func updateSessionTitles() -> Bool {
        let fileSize: UInt64
        let fileIdentity: FileIdentity?
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: sessionIndexURL.path)
            guard let size = (attributes[.size] as? NSNumber)?.uint64Value else { return false }
            fileSize = size
            fileIdentity = FileIdentity(attributes: attributes)
        } catch {
            AppLogger.codex.debug("Session index unavailable: \(error.localizedDescription, privacy: .private(mask: .hash))")
            return false
        }

        if let previousIdentity = sessionIndexIdentity,
           let fileIdentity,
           previousIdentity != fileIdentity {
            sessionIndexOffset = 0
            sessionIndexLines = JSONLineBuffer()
            titleByThreadID.removeAll(keepingCapacity: true)
            titleOrderByThreadID.removeAll(keepingCapacity: true)
            missingTitleIDs.removeAll()
        }
        sessionIndexIdentity = fileIdentity

        if fileSize < sessionIndexOffset {
            sessionIndexOffset = 0
            sessionIndexLines = JSONLineBuffer()
            titleByThreadID.removeAll(keepingCapacity: true)
            titleOrderByThreadID.removeAll(keepingCapacity: true)
            missingTitleIDs.removeAll()
        }
        guard fileSize > sessionIndexOffset else { return false }
        let readingFromStart = sessionIndexOffset == 0

        do {
            let handle = try FileHandle(forReadingFrom: sessionIndexURL)
            defer { try? handle.close() }
            defer { sessionIndexLines.deferTail() }
            try handle.seek(toOffset: sessionIndexOffset - sessionIndexLines.deferredBytes)
            let completed = try readChunks(handle: handle, fileSize: fileSize) { data, offset in
                var lines = JSONLineBuffer()
                swap(&lines, &sessionIndexLines)
                lines.consume(data) { parseSessionIndexLine($0) }
                sessionIndexLines = lines
                sessionIndexOffset = offset
                trimTitleCache()
            }
            return readingFromStart && completed
        } catch {
            AppLogger.codex.error("Unable to update session index: \(error.localizedDescription, privacy: .private(mask: .hash))")
            return false
        }
    }

    private func readChunks(
        handle: FileHandle,
        fileSize: UInt64,
        processChunk: (Data, UInt64) -> Void
    ) throws -> Bool {
        var offset = try handle.offset()
        while offset < fileSize {
            guard !Task.isCancelled else { return false }
            let count = Int(min(UInt64(Self.readChunkBytes), fileSize - offset))
            let didRead = try autoreleasepool {
                guard let data = try handle.read(upToCount: count), !data.isEmpty else { return false }
                offset = try handle.offset()
                processChunk(data, offset)
                return true
            }
            guard didRead else { return false }
        }
        return true
    }

    private func recoverMissingTitles(indexWasFullyRead: Bool) {
        let unresolvedIDs = Set(candidates.map(\.threadID)).filter {
            titleByThreadID[$0] == nil && !missingTitleIDs.contains($0)
        }
        guard !unresolvedIDs.isEmpty else { return }
        if indexWasFullyRead {
            missingTitleIDs.formUnion(unresolvedIDs)
            return
        }

        do {
            let handle = try FileHandle(forReadingFrom: sessionIndexURL)
            defer { try? handle.close() }
            let fileSize = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
            var lines = JSONLineBuffer()
            let completed = try readChunks(handle: handle, fileSize: fileSize) { data, _ in
                lines.consume(data) { parseSessionIndexLine($0, matching: unresolvedIDs) }
            }
            if completed {
                missingTitleIDs.formUnion(unresolvedIDs.filter { titleByThreadID[$0] == nil })
            }
            trimTitleCache()
        } catch {
            AppLogger.codex.debug("Session title lookup temporarily unavailable")
        }
    }

    private func parseSessionIndexLine(_ line: Data.SubSequence, matching ids: Set<String>? = nil) {
        guard !line.isEmpty,
              let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = record["id"] as? String,
              ids?.contains(id) ?? true,
              let title = record["thread_name"] as? String,
              !title.isEmpty
        else {
            return
        }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        titleByThreadID[id] = String(name.prefix(512))
        titleOrder &+= 1
        titleOrderByThreadID[id] = titleOrder
        missingTitleIDs.remove(id)
    }

    private func trimTitleCache() {
        guard titleByThreadID.count > Self.maximumCachedTitles else { return }
        let pinnedIDs = Set(candidates.map(\.threadID)).filter { titleByThreadID[$0] != nil }
        let recentIDs = titleOrderByThreadID
            .filter { !pinnedIDs.contains($0.key) }
            .sorted { $0.value > $1.value }
            .prefix(max(0, Self.maximumCachedTitles - pinnedIDs.count))
            .map(\.key)
        let retainedIDs = pinnedIDs.union(recentIDs)
        titleByThreadID = titleByThreadID.filter { retainedIDs.contains($0.key) }
        titleOrderByThreadID = titleOrderByThreadID.filter { retainedIDs.contains($0.key) }
    }

    private func threadID(from url: URL) -> String? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard let regex = Self.threadIDRegex,
              let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
              let range = Range(match.range(at: 1), in: stem)
        else {
            return nil
        }
        return String(stem[range])
    }

}
