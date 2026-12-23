// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// 7-day rolling, content-free state-transition diagnostic history (D-1444).
///
/// Stores ONLY timestamps, event names, content-free reason codes, tab aliases
/// (1, 2, ... in order of first appearance, never raw tabIds), and opaque recording UUIDs.
/// Never stores URLs, titles, participant names, call IDs, file paths, or audio/transcript
/// snippets. All entries for a recording are purged immediately when the user deletes or
/// discards it.
public final class CallDiagnosticHistory: @unchecked Sendable {
    public static let retentionMs: Int64 = 7 * 24 * 60 * 60 * 1000 // 7 days
    public static let maxEntries: Int = 4096

    public enum Event: String, Codable, Equatable, Sendable {
        case hooked
        case hookUnavailable
        case callStarted
        case callEnded
        case recordingStarted
        case recordingStopped
        case discarded
        case suppressed
        case reloadHeld
        case reloadContinued
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let timestampMs: Int64
        public let monotonicMs: Int64
        public let tabAlias: Int
        public let event: Event
        public let reason: String
        public let recordingID: UUID?

        public init(timestampMs: Int64, monotonicMs: Int64, tabAlias: Int, event: Event, reason: String, recordingID: UUID? = nil) {
            self.timestampMs = timestampMs
            self.monotonicMs = monotonicMs
            self.tabAlias = tabAlias
            self.event = event
            self.reason = reason
            self.recordingID = recordingID
        }
    }

    private struct Stored: Codable {
        var entries: [Entry]
    }

    private struct TabKey: Hashable {
        let peer: UUID
        let tabID: Int
    }

    public static let shared: CallDiagnosticHistory = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let url = appSupport?.appendingPathComponent("Zirmeto", isDirectory: true).appendingPathComponent("call-diagnostics.json")
        return CallDiagnosticHistory(storageURL: url)
    }()

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "io.codemyriad.zirmeto.call-diagnostics", qos: .utility)
    private let storageURL: URL?
    private let wallClockMs: @Sendable () -> Int64
    private let monotonicClockMs: @Sendable () -> Int64
    private var entries: [Entry] = []
    private var tabAliases: [TabKey: Int] = [:]
    private var nextTabAlias: Int = 1
    private var revision: UInt64 = 0
    private var lastPersistedRevision: UInt64 = 0
    private var idleTimer: DispatchSourceTimer?
    /// Internal test hook invoked after releasing `lock` and before enqueuing persistence on `ioQueue`.
    var beforePersistEnqueue: (@Sendable (UInt64) -> Void)?

    public func currentMonotonicMs() -> Int64 {
        monotonicClockMs()
    }

    public init(
        storageURL: URL? = nil,
        wallClockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        monotonicClockMs: @escaping @Sendable () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
    ) {
        self.storageURL = storageURL
        self.wallClockMs = wallClockMs
        self.monotonicClockMs = monotonicClockMs
        if let storageURL {
            load(from: storageURL)
            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            timer.schedule(deadline: .now() + .seconds(3600), repeating: .seconds(3600), leeway: .seconds(60))
            timer.setEventHandler { [weak self] in self?.pruneExpired() }
            idleTimer = timer
            timer.resume()
        }
    }

    deinit {
        idleTimer?.cancel()
    }

    /// Returns a stable per-session alias (1, 2, ...) for `(peer, tabID)` without exposing raw tabIds.
    public func alias(peer: UUID, tabID: Int) -> Int {
        lock.withLock {
            let key = TabKey(peer: peer, tabID: tabID)
            if let existing = tabAliases[key] { return existing }
            let assigned = nextTabAlias
            nextTabAlias += 1
            tabAliases[key] = assigned
            return assigned
        }
    }

    /// Records a content-free transition entry and prunes entries older than 7 days or beyond the safety cap.
    @discardableResult
    public func record(
        peer: UUID,
        tabID: Int,
        event: Event,
        reason: String,
        recordingID: UUID? = nil
    ) -> Entry {
        let nowWall = wallClockMs()
        let nowMono = monotonicClockMs()
        let sanitizedReason = Self.sanitizeReason(reason)
        let snapshot: (Entry, [Entry], UInt64) = lock.withLock {
            let key = TabKey(peer: peer, tabID: tabID)
            let tabAlias: Int
            if let existing = tabAliases[key] {
                tabAlias = existing
            } else {
                tabAlias = nextTabAlias
                nextTabAlias += 1
                tabAliases[key] = tabAlias
            }
            let entry = Entry(
                timestampMs: nowWall,
                monotonicMs: nowMono,
                tabAlias: tabAlias,
                event: event,
                reason: sanitizedReason,
                recordingID: recordingID
            )
            entries.append(entry)
            pruneLocked(nowWallMs: nowWall)
            revision &+= 1
            return (entry, entries, revision)
        }
        persistAsync(snapshot.1, revision: snapshot.2)
        return snapshot.0
    }

    /// Associates an existing recent entry for `(peer, tabID)` that has `recordingID == nil` with `recordingID`,
    /// or records a new entry directly.
    public func attach(recordingID: UUID, peer: UUID, tabID: Int, sinceMonotonicMs: Int64) {
        let updated: ([Entry], UInt64)? = lock.withLock {
            guard let tabAlias = tabAliases[TabKey(peer: peer, tabID: tabID)] else { return nil }
            var changed = false
            for idx in entries.indices where entries[idx].tabAlias == tabAlias && entries[idx].recordingID == nil && entries[idx].monotonicMs >= sinceMonotonicMs {
                let e = entries[idx]
                entries[idx] = Entry(
                    timestampMs: e.timestampMs,
                    monotonicMs: e.monotonicMs,
                    tabAlias: e.tabAlias,
                    event: e.event,
                    reason: e.reason,
                    recordingID: recordingID
                )
                changed = true
            }
            guard changed else { return nil }
            revision &+= 1
            return (entries, revision)
        }
        if let updated { persistAsync(updated.0, revision: updated.1) }
    }

    /// Immediately removes all entries associated with `recordingID` (e.g. when the user deletes or discards a recording).
    public func purge(recordingID: UUID) {
        let updated: ([Entry], UInt64)? = lock.withLock {
            let before = entries.count
            entries.removeAll { $0.recordingID == recordingID }
            guard entries.count != before else { return nil }
            revision &+= 1
            return (entries, revision)
        }
        if let updated { persistAsync(updated.0, revision: updated.1) }
    }

    /// Returns all entries still within the 7-day rolling window.
    public func snapshot() -> [Entry] {
        let nowWall = wallClockMs()
        let result: ([Entry], UInt64?) = lock.withLock {
            let before = entries.count
            pruneLocked(nowWallMs: nowWall)
            if entries.count != before {
                revision &+= 1
                return (entries, revision)
            }
            return (entries, nil)
        }
        if let rev = result.1 { persistAsync(result.0, revision: rev) }
        return result.0
    }

    /// Formats the content-free diagnostic history for Copy details.
    public func formatForCopyDetails(recordingID: UUID? = nil) -> String {
        let list = snapshot().filter { recordingID == nil || $0.recordingID == nil || $0.recordingID == recordingID }
        guard !list.isEmpty else { return "" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return list.map { entry in
            let iso = formatter.string(from: Date(timeIntervalSince1970: Double(entry.timestampMs) / 1000.0))
            let rec = entry.recordingID.map { " rec=\($0.uuidString.prefix(8).lowercased())" } ?? ""
            return "\(iso) +\(entry.monotonicMs)ms tab#\(entry.tabAlias) \(entry.event.rawValue) (\(entry.reason))\(rec)"
        }.joined(separator: "\n")
    }

    /// Prunes entries older than the 7-day retention window and persists cleanup if any were removed.
    public func pruneExpired() {
        let nowWall = wallClockMs()
        let pruned: ([Entry], UInt64)? = lock.withLock {
            guard !entries.isEmpty else { return nil }
            let before = entries.count
            pruneLocked(nowWallMs: nowWall)
            guard entries.count != before else { return nil }
            revision &+= 1
            return (entries, revision)
        }
        if let pruned {
            persistAsync(pruned.0, revision: pruned.1)
        }
    }

    /// Synchronously flushes pending persistence (for tests).
    public func flush() {
        ioQueue.sync {}
    }

    private func pruneLocked(nowWallMs: Int64) {
        let cutoff = nowWallMs - Self.retentionMs
        entries.removeAll { $0.timestampMs < cutoff }
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    private func load(from url: URL) {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        let nowWall = wallClockMs()
        let pruned: ([Entry], UInt64)? = lock.withLock {
            entries = decoded.entries
            let before = entries.count
            pruneLocked(nowWallMs: nowWall)
            guard entries.count != before else { return nil }
            revision &+= 1
            return (entries, revision)
        }
        if let pruned {
            persistAsync(pruned.0, revision: pruned.1)
        }
    }

    private func persistAsync(_ snapshot: [Entry], revision: UInt64) {
        beforePersistEnqueue?(revision)
        guard let url = storageURL else { return }
        ioQueue.async { [self] in
            guard revision > lastPersistedRevision else { return }
            lastPersistedRevision = revision
            do {
                let dir = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(Stored(entries: snapshot))
                let tmp = dir.appendingPathComponent(".call-diagnostics-\(UUID().uuidString).tmp")
                try data.write(to: tmp, options: [])
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } catch {
                // Diagnostic history persistence is best-effort; never fail recording.
            }
        }
    }

    /// Keeps reason codes strictly alphanumeric/dot/hyphen/underscore and bounded so no free-form content leaks in.
    static func sanitizeReason(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-" || $0 == "."
        }
        let result = String(String.UnicodeScalarView(allowed.prefix(64)))
        return result.isEmpty ? "unknown" : result
    }
}
