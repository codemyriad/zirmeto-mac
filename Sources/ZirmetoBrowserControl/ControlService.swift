// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoKit

/// Owns only browser management. Each audio session has a separate owner;
/// closing this service never sends Stop or finalizes an audio writer.
public final class BrowserControlService: @unchecked Sendable {
    private let queue = DispatchQueue(label:"io.codemyriad.zirmeto.control-state")
    private let key = DispatchSpecificKey<UInt8>()
    private var server: BrowserPipeServer?
    private var timer: DispatchSourceTimer?
    private var registry = BrowserControlRegistry()
    private enum PolicyScope: Hashable {
        case profile(BrowserInstance, String)
        case extensionInstance(String)
        case peer(UUID)
        var browserInstance: BrowserInstance? {
            if case let .profile(instance, _) = self { return instance }
            return nil
        }
    }
    private struct StoppedCallsV2Key: Hashable {
        let browserInstance: BrowserInstance?
        let tabID: Int
        let callID: String
    }
    private struct TabScopeKey: Hashable {
        let scope: PolicyScope
        let tabID: Int
    }
    private struct CallScopeKey: Hashable {
        let scope: PolicyScope
        let tabID: Int
        let callID: String
    }
    private enum CallDiagnosticState: Equatable {
        case retained(UUID)
        case discarded(UUID?)
    }
    private var connections: [UUID:BrowserPipeConnection] = [:]
    private var heartbeats: [UUID:ControlHeartbeat] = [:]
    private var callsPolicies: [PolicyScope:CallsV2Policy] = [:]
    private var peerScopes: [UUID:PolicyScope] = [:]
    private var latestPeerForScope: [PolicyScope:UUID] = [:]
    private var observedTabsByScope: [PolicyScope:Set<Int>] = [:]
    private var pendingMeetingsReconcile: [UUID:[CallsV2Policy.MeetingRow]] = [:]
    private var deferredAutoStarts: [TabScopeKey:String] = [:]
    private var resumeCreatedPolicy: Set<String> = []
    private var needsCallsV2AutoReconcile = false
    private var activeRecordingIDs: [TabScopeKey:UUID] = [:]
    private var drainingRecordingIDs: [TabScopeKey:UUID] = [:]
    private var activeCallIDs: [TabScopeKey:String] = [:]
    private var callDiagnosticStates: [CallScopeKey:CallDiagnosticState] = [:]
    private var discardedRecordingIDs: Set<UUID> = []
    private var userStoppedCallsV2: [StoppedCallsV2Key:UInt64] = [:]
    private var userStoppedCallsV2Order: UInt64 = 0
    private let clock: @Sendable () -> UInt64
    private var deadlines: [String:(BrowserControlRequest,UInt64)] = [:]
    private var automatic: Set<String> = []
    private var autoRecord = false, microphone = true
    private let changed: @Sendable ([BrowserControlPeerSnapshot]) -> Void
    private let audio: (any BrowserAudioHandler)?
    private let completed: @Sendable (BrowserControlOutcome,Bool) -> Void
    private let canStart: @Sendable () -> Bool
    /// Observes each control frame's type after the service has applied it (heartbeat
    /// liveness included), so a caller can wait on receipt instead of polling.
    private let received: @Sendable (String?) -> Void
    /// D52.5: which calls a recording waits to resume; read on this queue before any Start.
    private let ownership: CallOwnershipStore?
    /// `calls-v2` lifecycle actions (stop, discard, hold, continue) pushed to the app,
    /// together with the associated recording ID when known for that tab scope.
    private let onCallsV2Action: @Sendable (BrowserMeetingKey, CallsV2Policy.Action, UUID?) -> Void
    /// 7-day rolling content-free diagnostic transition history.
    public let diagnostics: CallDiagnosticHistory

    public init(changed: @escaping @Sendable ([BrowserControlPeerSnapshot]) -> Void,
                completed: @escaping @Sendable (BrowserControlOutcome,Bool) -> Void, audio: (any BrowserAudioHandler)? = nil,
                canStart: @escaping @Sendable () -> Bool = { true },
                clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
                received: @escaping @Sendable (String?) -> Void = { _ in }, ownership: CallOwnershipStore? = nil,
                requireMultiStream: Bool = false, requireCallsV2: Bool = false,
                diagnostics: CallDiagnosticHistory = .shared,
                onCallsV2Action: @escaping @Sendable (BrowserMeetingKey, CallsV2Policy.Action, UUID?) -> Void = { _, _, _ in }) {
        self.changed = changed; self.completed = completed; self.audio = audio; self.canStart = canStart; self.clock = clock; self.received = received
        self.ownership = ownership; self.diagnostics = diagnostics; self.onCallsV2Action = onCallsV2Action
        registry = BrowserControlRegistry(clock:{ TimeInterval(clock())/1000 })
        registry.requireMultiStream = requireMultiStream
        registry.requireCallsV2 = requireCallsV2
        queue.setSpecific(key:key,value:1)
    }

    public func start(root: URL = BrowserPipeServer.standardRoot) throws {
        try sync {
            guard server == nil else { throw BrowserIPCError.unavailable }
            let transport = BrowserPipeServer(root:root,connected:{ [weak self] connection in
                if connection.peer.role == .audio { self?.audio?.connected(connection); if self?.audio == nil { connection.close() } }
                else { self?.queue.async { [weak self] in self?.connect(connection) } }
            },received:{ [weak self] connection,data in
                if connection.peer.role == .audio { self?.audio?.received(data,from:connection) }
                else { self?.queue.async { [weak self] in self?.receive(data,from:connection) } }
            },disconnected:{ [weak self] peer in
                if peer.role == .audio { self?.audio?.disconnected(peer) }
                else { self?.queue.async { [weak self] in self?.disconnect(peer.id) } }
            })
            try transport.start(); server = transport
            let source = DispatchSource.makeTimerSource(queue:queue)
            source.schedule(deadline:.now() + .seconds(1),repeating:.seconds(1))
            source.setEventHandler { [weak self] in self?.expire() }
            timer = source; source.resume()
        }
    }

    private func migrateScope(from oldScope: PolicyScope, to newScope: PolicyScope) {
        guard oldScope != newScope else { return }
        if let oldPolicy = callsPolicies.removeValue(forKey: oldScope) {
            if callsPolicies[newScope] != nil {
                callsPolicies[newScope]!.adopt(from: oldPolicy)
            } else {
                var adopted = oldPolicy
                adopted.autoRecord = autoRecord
                callsPolicies[newScope] = adopted
            }
        }
        latestPeerForScope.removeValue(forKey: oldScope)
        for (peerID, mappedScope) in Array(peerScopes) where mappedScope == oldScope {
            peerScopes[peerID] = newScope
        }
        for (tabKey, recID) in Array(activeRecordingIDs) where tabKey.scope == oldScope {
            activeRecordingIDs.removeValue(forKey: tabKey)
            let migrated = TabScopeKey(scope: newScope, tabID: tabKey.tabID)
            if activeRecordingIDs[migrated] == nil { activeRecordingIDs[migrated] = recID }
        }
        for (tabKey, recID) in Array(drainingRecordingIDs) where tabKey.scope == oldScope {
            drainingRecordingIDs.removeValue(forKey: tabKey)
            let migrated = TabScopeKey(scope: newScope, tabID: tabKey.tabID)
            if drainingRecordingIDs[migrated] == nil { drainingRecordingIDs[migrated] = recID }
        }
        for (tabKey, callID) in Array(activeCallIDs) where tabKey.scope == oldScope {
            activeCallIDs.removeValue(forKey: tabKey)
            let migrated = TabScopeKey(scope: newScope, tabID: tabKey.tabID)
            if activeCallIDs[migrated] == nil { activeCallIDs[migrated] = callID }
        }
        for (tabKey, callID) in Array(deferredAutoStarts) where tabKey.scope == oldScope {
            deferredAutoStarts.removeValue(forKey: tabKey)
            let migrated = TabScopeKey(scope: newScope, tabID: tabKey.tabID)
            if deferredAutoStarts[migrated] == nil { deferredAutoStarts[migrated] = callID }
        }
        for (callKey, state) in Array(callDiagnosticStates) where callKey.scope == oldScope {
            callDiagnosticStates.removeValue(forKey: callKey)
            let migrated = CallScopeKey(scope: newScope, tabID: callKey.tabID, callID: callKey.callID)
            if callDiagnosticStates[migrated] == nil { callDiagnosticStates[migrated] = state }
        }
        if let oldTabs = observedTabsByScope.removeValue(forKey: oldScope) {
            observedTabsByScope[newScope, default: []].formUnion(oldTabs)
        }
    }

    private func hasActiveReferences(scope s: PolicyScope) -> Bool {
        if let policy = callsPolicies[s], !policy.recordings.isEmpty { return true }
        if activeRecordingIDs.keys.contains(where: { $0.scope == s }) { return true }
        if drainingRecordingIDs.keys.contains(where: { $0.scope == s }) { return true }
        if activeCallIDs.keys.contains(where: { $0.scope == s }) { return true }
        if callDiagnosticStates.keys.contains(where: { $0.scope == s }) { return true }
        return false
    }

    private func hasConnectedPeer(for scope: PolicyScope) -> Bool {
        if let latest = latestPeerForScope[scope], connections[latest] != nil { return true }
        return peerScopes.contains { $0.value == scope && connections[$0.key] != nil }
    }

    private func pruneDisconnectedPeerScopes(for targetScope: PolicyScope? = nil) {
        let scopesToCheck: Set<PolicyScope> = if let targetScope {
            [targetScope]
        } else {
            Set(peerScopes.values)
        }
        for s in scopesToCheck {
            guard !hasActiveReferences(scope: s) else { continue }
            for (peerID, mapped) in Array(peerScopes) where mapped == s && connections[peerID] == nil {
                peerScopes.removeValue(forKey: peerID)
            }
            if let latest = latestPeerForScope[s], connections[latest] == nil {
                latestPeerForScope.removeValue(forKey: s)
            }
        }
    }

    private func tabsForScope(_ s: PolicyScope) -> Set<Int> {
        var tabs = observedTabsByScope[s] ?? []
        if let policy = callsPolicies[s] {
            tabs.formUnion(policy.recordings.keys)
        }
        for tabKey in activeRecordingIDs.keys where tabKey.scope == s {
            tabs.insert(tabKey.tabID)
        }
        for tabKey in activeCallIDs.keys where tabKey.scope == s {
            tabs.insert(tabKey.tabID)
        }
        return tabs
    }

    private func callIDsForScope(_ s: PolicyScope) -> Set<String> {
        var ids: Set<String> = []
        if let policy = callsPolicies[s] {
            for rec in policy.recordings.values {
                if let callID = rec.callId { ids.insert(callID) }
            }
        }
        for (tabKey, callID) in activeCallIDs where tabKey.scope == s {
            ids.insert(callID)
        }
        return ids
    }

    /// Reconciles a replacement extension connection (new `extensionInstance` after reload/update)
    /// against any earlier scope proven to represent the same browser profile, while preserving
    /// isolation between disjoint profiles in the same browser process.
    private func adoptReplacedScopes(for peerID: UUID, scope s: PolicyScope, tabs: Set<Int>, callIDs: Set<String> = []) {
        if !tabs.isEmpty {
            observedTabsByScope[s, default: []].formUnion(tabs)
        }
        let instance = browserInstance(for: peerID, scope: s)
        let candidateScopes = Set(callsPolicies.keys)
            .union(observedTabsByScope.keys)
            .union(activeRecordingIDs.keys.map(\.scope))
            .union(activeCallIDs.keys.map(\.scope))
        for otherScope in candidateScopes where otherScope != s {
            if let instance {
                guard otherScope.browserInstance == instance,
                      !tabs.isEmpty,
                      !tabsForScope(otherScope).isDisjoint(with: tabs) else { continue }
                migrateScope(from: otherScope, to: s)
            } else {
                guard otherScope.browserInstance == nil,
                      !hasConnectedPeer(for: otherScope),
                      !callIDs.isEmpty,
                      !callIDsForScope(otherScope).isDisjoint(with: callIDs) else { continue }
                migrateScope(from: otherScope, to: s)
            }
        }
    }

    private func scope(for peerID: UUID) -> PolicyScope {
        let snapshot = registry.snapshots.first(where: { $0.id == peerID })
        let extensionInstance = snapshot?.diagnostics.extensionInstance
        let browserInstance = connections[peerID]?.peer.browserInstance ?? snapshot?.browserInstance
        if let extensionInstance {
            let desired: PolicyScope = browserInstance.map { .profile($0, extensionInstance) } ?? .extensionInstance(extensionInstance)
            if let previous = peerScopes[peerID], previous != desired {
                if case .peer = previous {
                    migrateScope(from: previous, to: desired)
                } else {
                    return previous
                }
            }
            peerScopes[peerID] = desired
            if connections[peerID] != nil { latestPeerForScope[desired] = peerID }
            return desired
        }
        if let existing = peerScopes[peerID] { return existing }
        let s = PolicyScope.peer(peerID)
        if connections[peerID] != nil {
            peerScopes[peerID] = s
            latestPeerForScope[s] = peerID
        }
        return s
    }

    private func browserInstance(for peerID: UUID, scope s: PolicyScope) -> BrowserInstance? {
        connections[peerID]?.peer.browserInstance
            ?? registry.snapshots.first(where: { $0.id == peerID })?.browserInstance
            ?? s.browserInstance
    }

    private func rememberCallsV2Stop(peerID: UUID, scope s: PolicyScope, tabID: Int, callID: String?) {
        guard let callID else { return }
        let key = StoppedCallsV2Key(browserInstance: browserInstance(for: peerID, scope: s), tabID: tabID, callID: callID)
        userStoppedCallsV2Order &+= 1
        userStoppedCallsV2[key] = userStoppedCallsV2Order
        while userStoppedCallsV2.count > UserStoppedCalls.limit {
            guard let oldest = userStoppedCallsV2.min(by: { $0.value < $1.value })?.key else { break }
            userStoppedCallsV2.removeValue(forKey: oldest)
        }
    }

    private func forgetCallsV2Stop(peerID: UUID, scope s: PolicyScope, tabID: Int, callID: String) {
        let key = StoppedCallsV2Key(browserInstance: browserInstance(for: peerID, scope: s), tabID: tabID, callID: callID)
        userStoppedCallsV2.removeValue(forKey: key)
    }

    private func inheritCallsV2Suppression(peerID: UUID, scope s: PolicyScope, tabID: Int, callID: String) {
        guard callsPolicies[s]?.isSuppressed(tabId: tabID, callId: callID) == false else { return }
        let instance = browserInstance(for: peerID, scope: s)
        let key = StoppedCallsV2Key(browserInstance: instance, tabID: tabID, callID: callID)
        if userStoppedCallsV2[key] != nil ||
           callsPolicies.contains(where: { otherScope, policy in
               otherScope != s && otherScope.browserInstance == instance && policy.isSuppressed(tabId: tabID, callId: callID)
           }) {
            callsPolicies[s]?.suppress(tabId: tabID, callId: callID)
        }
    }

    private func peerID(for scope: PolicyScope) -> UUID? {
        if let latest = latestPeerForScope[scope], connections[latest] != nil { return latest }
        if let connected = peerScopes.first(where: { $0.value == scope && connections[$0.key] != nil })?.key {
            latestPeerForScope[scope] = connected
            return connected
        }
        return latestPeerForScope[scope] ?? peerScopes.first(where: { $0.value == scope })?.key
    }

    private func isDiscarded(scope s: PolicyScope, tabID: Int, callID: String?, recordingID: UUID?) -> Bool {
        if let recordingID, discardedRecordingIDs.contains(recordingID) {
            return true
        }
        let resolvedCallID = callID ?? activeCallIDs[TabScopeKey(scope: s, tabID: tabID)]
        if let resolvedCallID,
           case .discarded = callDiagnosticStates[CallScopeKey(scope: s, tabID: tabID, callID: resolvedCallID)] {
            return true
        }
        return false
    }

    private func recordingID(for peerID: UUID, tabID: Int, callID: String? = nil, explicit: UUID? = nil) -> UUID? {
        if let explicit { return explicit }
        let s = scope(for: peerID)
        let tabKey = TabScopeKey(scope: s, tabID: tabID)
        if let active = activeRecordingIDs[tabKey] {
            return active
        }
        let resolvedCallID = callID ?? activeCallIDs[tabKey]
        if let resolvedCallID,
           case let .retained(recID) = callDiagnosticStates[CallScopeKey(scope: s, tabID: tabID, callID: resolvedCallID)] {
            return recID
        }
        return nil
    }

    private func updateActiveCalls(scope s: PolicyScope, meetings rows: [CallsV2Policy.MeetingRow]) {
        var rowsByTab: [Int: String?] = [:]
        for row in rows {
            rowsByTab[row.tabId] = row.callId
        }
        for (tabID, callID) in rowsByTab {
            let tabKey = TabScopeKey(scope: s, tabID: tabID)
            if let callID {
                activeCallIDs[tabKey] = callID
            } else {
                activeCallIDs.removeValue(forKey: tabKey)
            }
        }
        for tabKey in Array(activeCallIDs.keys) where tabKey.scope == s && rowsByTab[tabKey.tabID] == nil {
            if callsPolicies[s]?.recordings[tabKey.tabID]?.holdDeadlineMs == nil {
                activeCallIDs.removeValue(forKey: tabKey)
            }
        }
        for callKey in Array(callDiagnosticStates.keys) where callKey.scope == s {
            let currentCallID = rowsByTab[callKey.tabID] ?? nil
            if currentCallID != callKey.callID {
                callDiagnosticStates.removeValue(forKey: callKey)
            }
        }
    }

    public func associateRecording(_ recordingID: UUID, key: BrowserMeetingKey, sinceMonotonicMs: Int64? = nil) {
        queue.async { [self] in
            guard !discardedRecordingIDs.contains(recordingID) else {
                diagnostics.purge(recordingID: recordingID)
                return
            }
            let s = scope(for: key.peer)
            observedTabsByScope[s, default: []].insert(key.tabID)
            let tabKey = TabScopeKey(scope: s, tabID: key.tabID)
            drainingRecordingIDs.removeValue(forKey: tabKey)
            activeRecordingIDs[tabKey] = recordingID
            let since = sinceMonotonicMs ?? max(0, diagnostics.currentMonotonicMs() - 5_000)
            diagnostics.attach(recordingID: recordingID, peer: key.peer, tabID: key.tabID, sinceMonotonicMs: since)
        }
    }

    public func clearRecordingAssociation(_ recordingID: UUID, key: BrowserMeetingKey) {
        queue.async { [self] in
            let s = scope(for: key.peer)
            let tabKey = TabScopeKey(scope: s, tabID: key.tabID)
            if drainingRecordingIDs[tabKey] == recordingID {
                drainingRecordingIDs.removeValue(forKey: tabKey)
            }
            if activeRecordingIDs[tabKey] == recordingID {
                activeRecordingIDs.removeValue(forKey: tabKey)
                if let callID = callsPolicies[s]?.recordings[key.tabID]?.callId ?? activeCallIDs[tabKey],
                   !discardedRecordingIDs.contains(recordingID),
                   callDiagnosticStates[CallScopeKey(scope: s, tabID: key.tabID, callID: callID)] == nil {
                    callDiagnosticStates[CallScopeKey(scope: s, tabID: key.tabID, callID: callID)] = .retained(recordingID)
                }
            }
        }
    }

    /// Invalidates and tombstones any active or retained call association for a deleted
    /// recording so trailing call events (such as `callEnded` after deleting a stopped
    /// recording while still in the call) cannot recreate diagnostic entries.
    public func recordingDeleted(_ recordingID: UUID) {
        queue.async { [self] in
            discardedRecordingIDs.insert(recordingID)
            for (tabKey, activeID) in Array(activeRecordingIDs) where activeID == recordingID {
                activeRecordingIDs.removeValue(forKey: tabKey)
                if let callID = callsPolicies[tabKey.scope]?.recordings[tabKey.tabID]?.callId ?? activeCallIDs[tabKey] {
                    callDiagnosticStates[CallScopeKey(scope: tabKey.scope, tabID: tabKey.tabID, callID: callID)] = .discarded(recordingID)
                }
            }
            for (tabKey, drainingID) in Array(drainingRecordingIDs) where drainingID == recordingID {
                drainingRecordingIDs.removeValue(forKey: tabKey)
            }
            for (callKey, state) in Array(callDiagnosticStates) where state == .retained(recordingID) {
                callDiagnosticStates[callKey] = .discarded(recordingID)
            }
            diagnostics.purge(recordingID: recordingID)
        }
    }

    public func setAutoRecord(_ enabled: Bool, microphone: Bool) {
        queue.async { [self] in
            autoRecord = enabled; self.microphone = microphone
            for key in Array(callsPolicies.keys) {
                callsPolicies[key]?.autoRecord = enabled
            }
            if enabled { needsCallsV2AutoReconcile = true }
            else { deferredAutoStarts.removeAll() }
            reconcile()
        }
    }

    public func recordAll(microphone: Bool, choices: [BrowserMeetingKey:Bool] = [:], issued: @escaping @Sendable ([BrowserControlRequest]) -> Void = { _ in }) {
        queue.async { [self] in
            guard canStart() else { issued([]); return }
            let now = Int64(clock())
            advancePolicies(atMs: now)
            refreshLostCalls()
            let requests = registry.startAll(microphone:microphone,choices:choices)
            for req in requests {
                let s = scope(for: req.key.peer)
                let tabKey = TabScopeKey(scope: s, tabID: req.key.tabID)
                observedTabsByScope[s, default: []].insert(req.key.tabID)
                deferredAutoStarts.removeValue(forKey: tabKey)
                drainingRecordingIDs.removeValue(forKey: tabKey)
                if callsPolicies[s] != nil {
                    let callID = registry.snapshots.first(where:{ $0.id == req.key.peer })?.meetings.first(where:{ $0.key == req.key })?.callID ?? activeCallIDs[TabScopeKey(scope: s, tabID: req.key.tabID)]
                    if let callID {
                        callDiagnosticStates.removeValue(forKey: CallScopeKey(scope: s, tabID: req.key.tabID, callID: callID))
                    }
                    let actions = callsPolicies[s]!.userRecord(tabId: req.key.tabID, callId: callID, atMs: now)
                    applyCallsV2Actions(actions.filter { if case .start = $0 { return false }; return true }, peer: req.key.peer)
                    diagnostics.record(peer: req.key.peer, tabID: req.key.tabID, event: .recordingStarted, reason: "manual")
                }
            }
            send(requests); publish(); issued(requests)
        }
    }

    public func reloadMeetingTab(_ key: BrowserMeetingKey) {
        queue.async { [self] in
            do {
                guard connections[key.peer] != nil else { throw BrowserControlStateError.unavailable }
                let request = try registry.reloadTab(key)
                deadlines[request.id] = (request,DispatchTime.now().uptimeNanoseconds+30_000_000_000)
                send([request]); publish()
            }
            catch { completed(.init(requestID:"",key:key,action:.reloadTab,ok:false,error:nil,failure:"unavailable"),false) }
        }
    }

    public func recordMeeting(_ key: BrowserMeetingKey, microphone: Bool) {
        queue.async { [self] in
            do {
                guard canStart() else { throw BrowserIPCError.unavailable }
                let now = Int64(clock())
                let s = scope(for: key.peer)
                if callsPolicies[s] != nil {
                    let expired = callsPolicies[s]!.advance(atMs: now)
                    applyCallsV2Actions(expired, peer: key.peer)
                }
                refreshLostCalls()
                let request = try registry.start(key,microphone:microphone)
                let tabKey = TabScopeKey(scope: s, tabID: key.tabID)
                observedTabsByScope[s, default: []].insert(key.tabID)
                deferredAutoStarts.removeValue(forKey: tabKey)
                drainingRecordingIDs.removeValue(forKey: tabKey)
                if callsPolicies[s] != nil {
                    let callID = registry.snapshots.first(where:{ $0.id == key.peer })?.meetings.first(where:{ $0.key == key })?.callID ?? activeCallIDs[TabScopeKey(scope: s, tabID: key.tabID)]
                    if let callID {
                        callDiagnosticStates.removeValue(forKey: CallScopeKey(scope: s, tabID: key.tabID, callID: callID))
                    }
                    let actions = callsPolicies[s]!.userRecord(tabId: key.tabID, callId: callID, atMs: now)
                    applyCallsV2Actions(actions.filter { if case .start = $0 { return false }; return true }, peer: key.peer)
                    diagnostics.record(peer: key.peer, tabID: key.tabID, event: .recordingStarted, reason: "manual")
                }
                send([request]); publish()
            }
            catch { completed(.init(requestID:UUID().uuidString,key:key,action:.start,ok:false,error:nil,failure:BrowserControlOutcome.localFailure(error)),false) }
        }
    }

    public func resumeMeeting(_ key: BrowserMeetingKey, captureID: String, timelineOriginMs: Int, owner: OwnedBrowserCapture, expectedGeneration: String? = nil,
                              armed: @escaping @Sendable (String?,String?) -> Void) {
        owner.withCommittedResume { [self] reference in
            sync {
                do {
                    guard let reference, canStart() else { throw BrowserIPCError.unavailable }
                    let now = Int64(clock())
                    let s = scope(for: key.peer)
                    if callsPolicies[s] != nil {
                        let expired = callsPolicies[s]!.advance(atMs: now)
                        applyCallsV2Actions(expired, peer: key.peer)
                    }
                    try reference.dispatch {
                        let (request,generation) = try registry.resume(key,captureID:captureID,timelineOriginMs:timelineOriginMs,lostAtMs:reference.lostAtMs,expectedGeneration:expectedGeneration,captureLocal:!owner.nativeMe)
                        let tabKey = TabScopeKey(scope: s, tabID: key.tabID)
                        observedTabsByScope[s, default: []].insert(key.tabID)
                        deferredAutoStarts.removeValue(forKey: tabKey)
                        drainingRecordingIDs.removeValue(forKey: tabKey)
                        if callsPolicies[s] != nil {
                            let callID = registry.snapshots.first(where: { $0.id == key.peer })?
                                .meetings.first(where: { $0.key == key })?.callID
                                ?? activeCallIDs[tabKey]
                                ?? generation
                            callDiagnosticStates.removeValue(forKey: CallScopeKey(scope: s, tabID: key.tabID, callID: callID))
                            if callsPolicies[s]!.recordings[key.tabID] == nil {
                                let actions = callsPolicies[s]!.userRecord(tabId: key.tabID, callId: callID, atMs: now)
                                applyCallsV2Actions(actions.filter { if case .start = $0 { return false }; return true }, peer: key.peer)
                                resumeCreatedPolicy.insert(request.id)
                                diagnostics.record(peer: key.peer, tabID: key.tabID, event: .recordingStarted, reason: "manualResume")
                            }
                        }
                        armed(generation,request.id); send([request])
                    }
                    publish()
                }
                catch { armed(nil,nil); completed(.init(requestID:UUID().uuidString,key:key,action:.start,ok:false,error:nil,failure:BrowserControlOutcome.localFailure(error),resume:true),false) }
            }
        }
    }

    public func updateOwnership(_ body: @escaping @Sendable (inout CallOwnership) -> Void) {
        queue.async { [self] in ownership?.update(body); reconcile() }
    }

    private func refreshLostCalls() {
        if let ownership { registry.setLostCalls(ownership.lostCalls(among:registry.snapshots.flatMap(\.meetings))) }
    }

    public func rememberUserStop(captureID: String, key: BrowserMeetingKey?) {
        queue.async { [self] in registry.rememberUserStop(key:key,captureID:captureID) }
    }

    public func reportRemoteSpeech(_ key: BrowserMeetingKey) {
        queue.async { [self] in
            let s = scope(for: key.peer)
            guard callsPolicies[s] != nil else { return }
            let actions = callsPolicies[s]!.remoteSpeech(tabId: key.tabID, atMs: Int64(clock()))
            applyCallsV2Actions(actions, peer: key.peer)
        }
    }

    public func discardMeeting(_ key: BrowserMeetingKey, captureID: String? = nil, recordingID: UUID? = nil) {
        queue.async { [self] in
            let current = captureID.flatMap { id in
                registry.snapshots.flatMap { $0.captures + $0.interrupted }
                    .first { $0.captureID.map { Data($0.utf8) == Data(id.utf8) } == true }?.key
            } ?? key
            let s = scope(for: current.peer)
            let tabKey = TabScopeKey(scope: s, tabID: current.tabID)
            let callID = callsPolicies[s]?.recordings[current.tabID]?.callId ?? activeCallIDs[tabKey]
            let recID = self.recordingID(for: current.peer, tabID: current.tabID, callID: callID, explicit: recordingID)
                ?? drainingRecordingIDs[tabKey]
            if let recID {
                discardedRecordingIDs.insert(recID)
            }
            if let callID {
                callDiagnosticStates[CallScopeKey(scope: s, tabID: current.tabID, callID: callID)] = .discarded(recID)
            }
            activeRecordingIDs.removeValue(forKey: tabKey)
            drainingRecordingIDs.removeValue(forKey: tabKey)
            deferredAutoStarts.removeValue(forKey: tabKey)
            if let recID { diagnostics.purge(recordingID: recID) }
            if callsPolicies[s] != nil {
                rememberCallsV2Stop(peerID: current.peer, scope: s, tabID: current.tabID, callID: callID)
                let actions = callsPolicies[s]!.userDiscard(tabId: current.tabID, atMs: Int64(clock()))
                applyCallsV2Actions(
                    actions,
                    peer: current.peer,
                    originTabID: current.tabID,
                    sendStopForOrigin: false,
                    recordingIDOverride: recID,
                    suppressDiagnosticsForOrigin: true
                )
            }
            if let request = try? registry.stop(current,captureID:captureID,userInitiated:true,reason:.user) { send([request]) }
            publish()
        }
    }

    public func stopMeeting(_ meeting: BrowserMeetingKey, captureID: String? = nil, userInitiated: Bool? = nil, reason: CaptureEndReason = .user, recordingID: UUID? = nil) {
        queue.async { [self] in
            let current = captureID.flatMap { id in
                registry.snapshots.flatMap { $0.captures + $0.interrupted }
                    .first { $0.captureID.map { Data($0.utf8) == Data(id.utf8) } == true }?.key
            } ?? meeting
            let isUser = userInitiated ?? (reason == .user || reason == .appQuit)
            let s = scope(for: current.peer)
            let tabKey = TabScopeKey(scope: s, tabID: current.tabID)
            let callID = callsPolicies[s]?.recordings[current.tabID]?.callId ?? activeCallIDs[tabKey]
            let recID = self.recordingID(for: current.peer, tabID: current.tabID, callID: callID, explicit: recordingID)
                ?? drainingRecordingIDs[tabKey]
            let suppressed = isDiscarded(scope: s, tabID: current.tabID, callID: callID, recordingID: recID)
            if callsPolicies[s] != nil {
                var emittedStop = false
                if isUser {
                    deferredAutoStarts.removeValue(forKey: tabKey)
                    rememberCallsV2Stop(peerID: current.peer, scope: s, tabID: current.tabID, callID: callID)
                    let actions = callsPolicies[s]!.userStop(tabId: current.tabID, atMs: Int64(clock()))
                    emittedStop = actions.contains {
                        if case let .stop(tabId, _, _) = $0 { return tabId == current.tabID }
                        return false
                    }
                    applyCallsV2Actions(
                        actions,
                        peer: current.peer,
                        originTabID: current.tabID,
                        sendStopForOrigin: false,
                        recordingIDOverride: recID,
                        suppressDiagnosticsForOrigin: suppressed
                    )
                } else {
                    callsPolicies[s]?.clearRecording(tabId: current.tabID)
                }
                if !suppressed && !emittedStop {
                    diagnostics.record(peer: current.peer, tabID: current.tabID, event: .recordingStopped, reason: reason.rawValue, recordingID: recID)
                }
                if let prevRecID = activeRecordingIDs.removeValue(forKey: tabKey), !discardedRecordingIDs.contains(prevRecID) {
                    drainingRecordingIDs[tabKey] = prevRecID
                }
                if !suppressed, let callID, let recID {
                    callDiagnosticStates[CallScopeKey(scope: s, tabID: current.tabID, callID: callID)] = .retained(recID)
                }
            }
            if let request = try? registry.stop(current,captureID:captureID,userInitiated:userInitiated,reason:reason) { send([request]) }
            publish()
        }
    }

    public func stopRecordings(reason: CaptureEndReason = .user) {
        queue.async { [self] in
            let now = Int64(clock())
            let isUser = reason == .user || reason == .appQuit
            for s in Array(callsPolicies.keys) {
                if let tabs = callsPolicies[s]?.recordings.keys {
                    let pID = peerID(for: s) ?? UUID()
                    for tab in tabs {
                        let tabKey = TabScopeKey(scope: s, tabID: tab)
                        let callID = callsPolicies[s]?.recordings[tab]?.callId ?? activeCallIDs[tabKey]
                        let recID = activeRecordingIDs.removeValue(forKey: tabKey)
                        let suppressed = isDiscarded(scope: s, tabID: tab, callID: callID, recordingID: recID)
                        if isUser {
                            deferredAutoStarts.removeValue(forKey: tabKey)
                            rememberCallsV2Stop(peerID: pID, scope: s, tabID: tab, callID: callID)
                            _ = callsPolicies[s]?.userStop(tabId: tab, atMs: now)
                        } else {
                            callsPolicies[s]?.clearRecording(tabId: tab)
                        }
                        if !suppressed {
                            diagnostics.record(peer: pID, tabID: tab, event: .recordingStopped, reason: reason.rawValue, recordingID: recID)
                            if let callID, let recID {
                                callDiagnosticStates[CallScopeKey(scope: s, tabID: tab, callID: callID)] = .retained(recID)
                            }
                        }
                    }
                }
            }
            send(registry.stopAll(userInitiated:isUser,reason:reason)); publish()
        }
    }

    public func stop() {
        sync {
            autoRecord = false
            timer?.cancel(); timer = nil
            server?.stop(); server = nil
            for id in Array(connections.keys) { disconnect(id) }
            settleHeldStarts(shutdown:true)
        }
    }

    private func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key:key) != nil { return try body() }
        return try queue.sync(execute:body)
    }

    private func connect(_ connection: BrowserPipeConnection) {
        guard server != nil, connection.peer.role == .control else { connection.close(); return }
        do { try registry.connect(connection.peer); connections[connection.peer.id] = connection; heartbeats[connection.peer.id] = .init(); publish() }
        catch { connection.close() }
    }

    private func receive(_ data: Data, from connection: BrowserPipeConnection) {
        guard connections[connection.peer.id] === connection else { return }
        do {
            let message = try JSONParser.parse(data)
            try registry.receive(data,from:connection.peer.id)
            syncWholeTabPeers()
            // heartbeat-v1: every inbound frame (pong included) refreshes liveness.
            if message["type"]?.string == "hello" {
                let offered = message["capabilities"]?.array?.compactMap(\.string) ?? []
                var configuredCapabilities: [JSON] = []
                if offered.contains("calls-v2") {
                    configuredCapabilities.append(.string("calls-v2"))
                }
                if offered.contains("whole-tab-service-v1") {
                    configuredCapabilities.append(.string("whole-tab-service-v1"))
                }
                if !configuredCapabilities.isEmpty {
                    try connection.send(JSON.object([("type",.string("configure")),("capabilities",.array(configuredCapabilities))]).encoded(maximumBytes:1024))
                }
                if offered.contains("calls-v2") {
                    let s = scope(for: connection.peer.id)
                    if callsPolicies[s] == nil {
                        callsPolicies[s] = CallsV2Policy(autoRecord: autoRecord)
                    } else {
                        callsPolicies[s]?.autoRecord = autoRecord
                    }
                }
                heartbeats[connection.peer.id]?.hello(capabilities:offered,at:clock())
            } else {
                heartbeats[connection.peer.id]?.inbound(message["type"]?.string,at:clock())
            }
            // D57: each status (alone or in a result) confirms its sessions' documents to the
            // stale watchdog as it arrives, not on the policy's poll.
            if message["type"]?.string == "status" || (message["type"]?.string == "result" && message["status"].map { !$0.isNull } == true) {
                let s = scope(for: connection.peer.id)
                if let peer = registry.snapshots.first(where:{ $0.id == connection.peer.id }) {
                    let sessionTabs = Set((peer.captures + peer.interrupted).map(\.key.tabID))
                    if !sessionTabs.isEmpty {
                        adoptReplacedScopes(for: connection.peer.id, scope: s, tabs: sessionTabs)
                    }
                    if let audio {
                        for session in peer.captures + peer.interrupted {
                            guard let id = session.captureID else { continue }
                            audio.documentChanged(captureID:id,page:session.pageState,documentGeneration:session.documentGeneration)
                        }
                    }
                }
            }
            if message["type"]?.string == "result", let id = message["requestId"]?.string,
               let (request,_) = deadlines[id], request.key.peer == connection.peer.id,
               let outcome = registry.outcomes.last, outcome.requestID == id {
                deadlines.removeValue(forKey:id)
                let wasAutomatic = automatic.remove(id) != nil
                let createdByResume = resumeCreatedPolicy.remove(id) != nil
                if request.action == .start && !outcome.ok && (!request.resume || createdByResume) {
                    callsPolicies[scope(for: request.key.peer)]?.clearRecording(tabId: request.key.tabID)
                }
                completed(outcome,wasAutomatic)
            }
            handleControlEvents(registry.drainEvents(), peer: connection.peer.id)
            reconcile()
            received(message["type"]?.string)
        } catch { connection.close(); disconnect(connection.peer.id) }
    }

    private func handleControlEvents(_ events: [BrowserControlEvent], peer peerID: UUID) {
        let now = Int64(clock())
        for event in events {
            switch event {
            case let .hookStateChanged(key, hook):
                let s = scope(for: key.peer)
                adoptReplacedScopes(for: key.peer, scope: s, tabs: [key.tabID])
                let callID = activeCallIDs[TabScopeKey(scope: s, tabID: key.tabID)]
                if !isDiscarded(scope: s, tabID: key.tabID, callID: callID, recordingID: nil) {
                    let recID = recordingID(for: key.peer, tabID: key.tabID, callID: callID)
                    diagnostics.record(peer: key.peer, tabID: key.tabID, event: hook == "unavailable" ? .hookUnavailable : .hooked, reason: hook, recordingID: recID)
                }
            case let .callStarted(key, callID):
                let s = scope(for: key.peer)
                adoptReplacedScopes(for: key.peer, scope: s, tabs: [key.tabID], callIDs: [callID])
                activeCallIDs[TabScopeKey(scope: s, tabID: key.tabID)] = callID
                let suppressed = isDiscarded(scope: s, tabID: key.tabID, callID: callID, recordingID: nil)
                let recID = recordingID(for: key.peer, tabID: key.tabID, callID: callID)
                if !suppressed {
                    diagnostics.record(peer: key.peer, tabID: key.tabID, event: .callStarted, reason: "connected", recordingID: recID)
                }
                guard callsPolicies[s] != nil else { continue }
                inheritCallsV2Suppression(peerID: key.peer, scope: s, tabID: key.tabID, callID: callID)
                let wasSuppressed = callsPolicies[s]!.isSuppressed(tabId: key.tabID, callId: callID)
                let actions = callsPolicies[s]!.callStarted(tabId: key.tabID, callId: callID, atMs: now)
                let hasActionForOrigin = actions.contains { action in
                    switch action {
                    case let .start(tabId, _, _, _),
                         let .stop(tabId, _, _),
                         let .discard(tabId, _),
                         let .hold(tabId, _),
                         let .continueCall(tabId, _, _):
                        return tabId == key.tabID
                    }
                }
                if !hasActionForOrigin && !suppressed {
                    let reason = !autoRecord ? "autoRecordOff" : (wasSuppressed ? "userStopped" : "alreadyRecording")
                    diagnostics.record(peer: key.peer, tabID: key.tabID, event: .suppressed, reason: reason, recordingID: recID)
                }
                applyCallsV2Actions(
                    actions,
                    peer: key.peer,
                    originTabID: key.tabID,
                    recordingIDOverride: recID,
                    suppressDiagnosticsForOrigin: suppressed
                )
            case let .callEnded(key, callID, reason):
                let s = scope(for: key.peer)
                adoptReplacedScopes(for: key.peer, scope: s, tabs: [key.tabID], callIDs: [callID])
                let callKey = CallScopeKey(scope: s, tabID: key.tabID, callID: callID)
                let suppressed = isDiscarded(scope: s, tabID: key.tabID, callID: callID, recordingID: nil)
                let recID = recordingID(for: key.peer, tabID: key.tabID, callID: callID)
                if !suppressed {
                    diagnostics.record(peer: key.peer, tabID: key.tabID, event: .callEnded, reason: reason.rawValue, recordingID: recID)
                }
                if callsPolicies[s] != nil {
                    let actions = callsPolicies[s]!.callEnded(tabId: key.tabID, callId: callID, reason: reason, atMs: now)
                    applyCallsV2Actions(
                        actions,
                        peer: key.peer,
                        originTabID: key.tabID,
                        recordingIDOverride: recID,
                        suppressDiagnosticsForOrigin: suppressed
                    )
                }
                if reason != .reloaded {
                    forgetCallsV2Stop(peerID: key.peer, scope: s, tabID: key.tabID, callID: callID)
                }
                callDiagnosticStates.removeValue(forKey: callKey)
                let tabKey = TabScopeKey(scope: s, tabID: key.tabID)
                if activeCallIDs[tabKey] == callID {
                    activeCallIDs.removeValue(forKey: tabKey)
                }
                if deferredAutoStarts[tabKey] == callID {
                    deferredAutoStarts.removeValue(forKey: tabKey)
                }
            case let .meetingsUpdated(peer, rows):
                let s = scope(for: peer)
                adoptReplacedScopes(for: peer, scope: s, tabs: Set(rows.map(\.tabId)), callIDs: Set(rows.compactMap(\.callId)))
                updateActiveCalls(scope: s, meetings: rows)
                guard callsPolicies[s] != nil else { continue }
                if registry.snapshots.first(where: { $0.id == peer })?.reconciled == true {
                    pendingMeetingsReconcile.removeValue(forKey: peer)
                    for row in rows {
                        if let callID = row.callId {
                            inheritCallsV2Suppression(peerID: peer, scope: s, tabID: row.tabId, callID: callID)
                        }
                    }
                    let actions = callsPolicies[s]!.reconcile(meetings: rows, atMs: now)
                    applyCallsV2Actions(actions, peer: peer)
                } else {
                    pendingMeetingsReconcile[peer] = rows
                }
            case let .recordRequest(request):
                handlePopupRecordRequest(request, atMs: now)
            }
        }
    }

    private func handlePopupRecordRequest(_ request: BrowserPopupRecordRequest, atMs now: Int64) {
        guard let connection = connections[request.key.peer] else { return }
        func reply(ok: Bool, error: String? = nil) {
            var fields: [(String, JSON)] = [
                ("type", .string("recordRequestResult")),
                ("requestId", .string(request.requestID)),
                ("ok", .bool(ok))
            ]
            if !ok, let error { fields.append(("error", .string(error))) }
            if let data = try? JSON.object(fields).encoded(maximumBytes: 1024) {
                try? connection.send(data)
            }
        }
        switch request.action {
        case let .start(callID):
            guard canStart() else { reply(ok: false, error: "Recording cannot start right now."); return }
            do {
                let s = scope(for: request.key.peer)
                adoptReplacedScopes(for: request.key.peer, scope: s, tabs: [request.key.tabID], callIDs: callID.map { [$0] } ?? [])
                if callsPolicies[s] != nil {
                    let expired = callsPolicies[s]!.advance(atMs: now)
                    applyCallsV2Actions(expired, peer: request.key.peer)
                }
                refreshLostCalls()
                let cmd = try registry.startCallsV2(request.key, callID: callID, microphone: microphone, automatic: false)
                let tabKey = TabScopeKey(scope: s, tabID: request.key.tabID)
                deferredAutoStarts.removeValue(forKey: tabKey)
                drainingRecordingIDs.removeValue(forKey: tabKey)
                if let resolvedCallID = callID ?? activeCallIDs[TabScopeKey(scope: s, tabID: request.key.tabID)] {
                    callDiagnosticStates.removeValue(forKey: CallScopeKey(scope: s, tabID: request.key.tabID, callID: resolvedCallID))
                }
                if callsPolicies[s] != nil {
                    let actions = callsPolicies[s]!.userRecord(tabId: request.key.tabID, callId: callID, atMs: now)
                    applyCallsV2Actions(actions.filter { if case .start = $0 { return false }; return true }, peer: request.key.peer)
                }
                diagnostics.record(peer: request.key.peer, tabID: request.key.tabID, event: .recordingStarted, reason: "popupManual")
                reply(ok: true)
                send([cmd])
            } catch {
                reply(ok: false, error: "Could not start recording this tab.")
            }
        case let .stop(captureID):
            let s = scope(for: request.key.peer)
            adoptReplacedScopes(for: request.key.peer, scope: s, tabs: [request.key.tabID])
            let tabKey = TabScopeKey(scope: s, tabID: request.key.tabID)
            let callID = callsPolicies[s]?.recordings[request.key.tabID]?.callId ?? activeCallIDs[tabKey]
            let recID = recordingID(for: request.key.peer, tabID: request.key.tabID, callID: callID)
                ?? drainingRecordingIDs[tabKey]
            let suppressed = isDiscarded(scope: s, tabID: request.key.tabID, callID: callID, recordingID: recID)
            var emittedUserStopForOrigin = false
            if callsPolicies[s] != nil {
                deferredAutoStarts.removeValue(forKey: tabKey)
                rememberCallsV2Stop(peerID: request.key.peer, scope: s, tabID: request.key.tabID, callID: callID)
                let actions = callsPolicies[s]!.userStop(tabId: request.key.tabID, atMs: now)
                emittedUserStopForOrigin = actions.contains {
                    if case let .stop(tabId, reason, _) = $0 { return tabId == request.key.tabID && reason == .user }
                    return false
                }
                applyCallsV2Actions(
                    actions,
                    peer: request.key.peer,
                    originTabID: request.key.tabID,
                    sendStopForOrigin: false,
                    recordingIDOverride: recID,
                    suppressDiagnosticsForOrigin: suppressed
                )
            }
            if !emittedUserStopForOrigin {
                if !suppressed {
                    diagnostics.record(peer: request.key.peer, tabID: request.key.tabID, event: .recordingStopped, reason: "popupUser", recordingID: recID)
                }
                onCallsV2Action(request.key, .stop(tabId: request.key.tabID, reason: .user, atMs: now), recID)
            }
            if let prevRecID = activeRecordingIDs.removeValue(forKey: tabKey), !discardedRecordingIDs.contains(prevRecID) {
                drainingRecordingIDs[tabKey] = prevRecID
            }
            if !suppressed, let callID, let recID {
                callDiagnosticStates[CallScopeKey(scope: s, tabID: request.key.tabID, callID: callID)] = .retained(recID)
            }
            reply(ok: true)
            if let cmd = try? registry.stop(request.key, captureID: captureID, userInitiated: true, reason: .user) {
                send([cmd])
            }
        }
    }

    private func isWholeTabCapture(peer peerID: UUID, tabID: Int) -> Bool {
        guard let peer = registry.snapshots.first(where: { $0.id == peerID }) else { return false }
        return (peer.captures + peer.interrupted).contains { $0.key.tabID == tabID && $0.mode == "tab" }
    }

    private func syncWholeTabPeers() {
        guard let audio else { return }
        let configured = registry.snapshots.compactMap { snapshot -> BrowserPeer? in
            guard snapshot.wholeTabServiceConfigured, let conn = connections[snapshot.id] else { return nil }
            return conn.peer
        }
        audio.wholeTabPeersChanged(configured)
    }

    private func applyCallsV2Actions(
        _ actions: [CallsV2Policy.Action],
        peer peerID: UUID,
        originTabID: Int? = nil,
        sendStopForOrigin: Bool = true,
        recordingIDOverride: UUID? = nil,
        suppressDiagnosticsForOrigin: Bool = false
    ) {
        guard !actions.isEmpty else { return }
        let s = scope(for: peerID)
        var terminatedTabs: Set<Int> = []
        for action in actions {
            switch action {
            case let .start(tabId, callId, isAutomatic, _):
                let meetingKey = BrowserMeetingKey(peer: peerID, tabID: tabId)
                let tabKey = TabScopeKey(scope: s, tabID: tabId)
                let suppressDiag = originTabID == tabId ? suppressDiagnosticsForOrigin : false
                guard canStart() else {
                    callsPolicies[s]?.clearRecording(tabId: tabId)
                    if isAutomatic {
                        needsCallsV2AutoReconcile = true
                        if let callId { deferredAutoStarts[tabKey] = callId }
                    }
                    if !suppressDiag {
                        diagnostics.record(peer: peerID, tabID: tabId, event: .suppressed, reason: "cannotStart")
                    }
                    continue
                }
                refreshLostCalls()
                do {
                    let request = try registry.startCallsV2(meetingKey, callID: callId, microphone: microphone, automatic: isAutomatic)
                    deferredAutoStarts.removeValue(forKey: tabKey)
                    drainingRecordingIDs.removeValue(forKey: tabKey)
                    if !suppressDiag {
                        diagnostics.record(peer: peerID, tabID: tabId, event: .recordingStarted, reason: isAutomatic ? "auto" : "manual")
                    }
                    send([request], automatic: isAutomatic)
                    onCallsV2Action(meetingKey, action, nil)
                } catch {
                    callsPolicies[s]?.clearRecording(tabId: tabId)
                    let transientBusy: Bool = switch error {
                    case BrowserControlStateError.notReconciled, BrowserControlStateError.limit:
                        true
                    case BrowserControlStateError.busy:
                        registry.isSlotBusy(for: meetingKey)
                    default:
                        false
                    }
                    if isAutomatic, let callId, transientBusy {
                        deferredAutoStarts[tabKey] = callId
                    }
                    if !suppressDiag {
                        diagnostics.record(peer: peerID, tabID: tabId, event: .suppressed, reason: transientBusy ? "startDeferred" : "startUnavailable")
                    }
                }
            case let .stop(tabId, reason, _):
                if reason != .user && isWholeTabCapture(peer: peerID, tabID: tabId) {
                    continue
                }
                let meetingKey = BrowserMeetingKey(peer: peerID, tabID: tabId)
                let isOrigin = originTabID == tabId
                let recID = recordingID(for: peerID, tabID: tabId, explicit: isOrigin ? recordingIDOverride : nil)
                let suppressDiag = isOrigin ? suppressDiagnosticsForOrigin : false
                let shouldSendStop = isOrigin ? sendStopForOrigin : true
                if !suppressDiag && !isDiscarded(scope: s, tabID: tabId, callID: nil, recordingID: recID) {
                    diagnostics.record(peer: peerID, tabID: tabId, event: .recordingStopped, reason: reason.rawValue, recordingID: recID)
                }
                if shouldSendStop {
                    let endReason = CaptureEndReason(rawValue: reason.rawValue) ?? .callEnded
                    if let request = try? registry.stop(meetingKey, userInitiated: reason == .user, reason: endReason) {
                        send([request])
                    }
                }
                onCallsV2Action(meetingKey, action, recID)
                terminatedTabs.insert(tabId)
            case let .discard(tabId, _):
                if isWholeTabCapture(peer: peerID, tabID: tabId) {
                    continue
                }
                let meetingKey = BrowserMeetingKey(peer: peerID, tabID: tabId)
                let isOrigin = originTabID == tabId
                let recID = recordingID(for: peerID, tabID: tabId, explicit: isOrigin ? recordingIDOverride : nil)
                let suppressDiag = isOrigin ? suppressDiagnosticsForOrigin : false
                if !suppressDiag && !isDiscarded(scope: s, tabID: tabId, callID: nil, recordingID: recID) {
                    diagnostics.record(peer: peerID, tabID: tabId, event: .discarded, reason: "falseStart", recordingID: recID)
                }
                onCallsV2Action(meetingKey, action, recID)
                terminatedTabs.insert(tabId)
            case let .hold(tabId, _):
                if isWholeTabCapture(peer: peerID, tabID: tabId) {
                    continue
                }
                let meetingKey = BrowserMeetingKey(peer: peerID, tabID: tabId)
                let isOrigin = originTabID == tabId
                let recID = recordingID(for: peerID, tabID: tabId, explicit: isOrigin ? recordingIDOverride : nil)
                let suppressDiag = isOrigin ? suppressDiagnosticsForOrigin : false
                if !suppressDiag && !isDiscarded(scope: s, tabID: tabId, callID: nil, recordingID: recID) {
                    diagnostics.record(peer: peerID, tabID: tabId, event: .reloadHeld, reason: "reloaded", recordingID: recID)
                }
                onCallsV2Action(meetingKey, action, recID)
            case let .continueCall(tabId, callId, _):
                if isWholeTabCapture(peer: peerID, tabID: tabId) {
                    continue
                }
                let meetingKey = BrowserMeetingKey(peer: peerID, tabID: tabId)
                let isOrigin = originTabID == tabId
                let recID = recordingID(for: peerID, tabID: tabId, explicit: isOrigin ? recordingIDOverride : nil)
                let suppressDiag = isOrigin ? suppressDiagnosticsForOrigin : false
                if let recID {
                    ownership?.update { $0.continueCall(recID, key: meetingKey, callGeneration: callId) }
                }
                if !suppressDiag && !isDiscarded(scope: s, tabID: tabId, callID: nil, recordingID: recID) {
                    diagnostics.record(peer: peerID, tabID: tabId, event: .reloadContinued, reason: "callStarted", recordingID: recID)
                }
                onCallsV2Action(meetingKey, action, recID)
            }
        }
        for tabId in terminatedTabs where callsPolicies[s]?.recordings[tabId] == nil {
            let tabKey = TabScopeKey(scope: s, tabID: tabId)
            if let prevRecID = activeRecordingIDs.removeValue(forKey: tabKey),
               !discardedRecordingIDs.contains(prevRecID) {
                drainingRecordingIDs[tabKey] = prevRecID
            }
        }
    }

    private func settleHeldStarts(shutdown: Bool = false) {
        for outcome in registry.settleHeldStarts(shutdown:shutdown) {
            completed(outcome,automatic.remove(outcome.requestID) != nil)
        }
    }

    private func reconcile() {
        settleHeldStarts()
        registry.setRetainedCaptureIDs(audio?.retainedCaptureIDs ?? [])
        send(registry.drainStops())
        refreshLostCalls()
        // Publish reconciled peer snapshots before emitting reconnect reconciliation actions
        // so CaptureCollection rebinds live captures onto replacement peer UUIDs first.
        if !pendingMeetingsReconcile.isEmpty { publish() }
        reconcileCallsV2()
        if autoRecord && canStart() { send(registry.automaticStarts(microphone:microphone),automatic:true) }
        publish()
    }

    private func reconcileCallsV2() {
        let now = Int64(clock())
        let shouldAutoReconcile = autoRecord && canStart() && needsCallsV2AutoReconcile
        if shouldAutoReconcile { needsCallsV2AutoReconcile = false }
        for peer in registry.snapshots where peer.reconciled && peer.callsV2Configured {
            let s = scope(for: peer.id)
            guard callsPolicies[s] != nil else { continue }
            if let pendingRows = pendingMeetingsReconcile.removeValue(forKey: peer.id) {
                for row in pendingRows {
                    if let callID = row.callId {
                        inheritCallsV2Suppression(peerID: peer.id, scope: s, tabID: row.tabId, callID: callID)
                    }
                }
                let actions = callsPolicies[s]!.reconcile(meetings: pendingRows, atMs: now)
                applyCallsV2Actions(actions, peer: peer.id)
            }
            if shouldAutoReconcile {
                for meeting in peer.meetings {
                    guard let callID = meeting.callID else { continue }
                    inheritCallsV2Suppression(peerID: peer.id, scope: s, tabID: meeting.key.tabID, callID: callID)
                    guard callsPolicies[s]?.recordings[meeting.key.tabID] == nil,
                          callsPolicies[s]?.isSuppressed(tabId: meeting.key.tabID, callId: callID) == false,
                          !peer.captures.contains(where: { $0.key == meeting.key }) else { continue }
                    let actions = callsPolicies[s]!.callStarted(tabId: meeting.key.tabID, callId: callID, atMs: now)
                    applyCallsV2Actions(actions, peer: peer.id)
                }
            }
            let deferredForScope = deferredAutoStarts.filter { $0.key.scope == s }
            for (tabKey, deferredCallID) in deferredForScope.sorted(by: { $0.key.tabID < $1.key.tabID }) {
                guard autoRecord else {
                    deferredAutoStarts.removeValue(forKey: tabKey)
                    continue
                }
                guard activeCallIDs[tabKey] == deferredCallID else {
                    deferredAutoStarts.removeValue(forKey: tabKey)
                    continue
                }
                guard callsPolicies[s]?.recordings[tabKey.tabID] == nil else {
                    deferredAutoStarts.removeValue(forKey: tabKey)
                    continue
                }
                inheritCallsV2Suppression(peerID: peer.id, scope: s, tabID: tabKey.tabID, callID: deferredCallID)
                guard callsPolicies[s]?.isSuppressed(tabId: tabKey.tabID, callId: deferredCallID) == false else {
                    deferredAutoStarts.removeValue(forKey: tabKey)
                    continue
                }
                let meetingKey = BrowserMeetingKey(peer: peer.id, tabID: tabKey.tabID)
                guard canStart(), !registry.isSlotBusy(for: meetingKey) else { continue }
                deferredAutoStarts.removeValue(forKey: tabKey)
                let actions = callsPolicies[s]!.callStarted(tabId: tabKey.tabID, callId: deferredCallID, atMs: now)
                applyCallsV2Actions(actions, peer: peer.id)
            }
        }
    }

    private func send(_ requests: [BrowserControlRequest], automatic isAutomatic: Bool = false) {
        for request in requests {
            if isAutomatic && !canStart() { registry.cancelUnsent(request); continue }
            do {
                guard let connection = connections[request.key.peer] else { throw BrowserIPCError.closed }
                try connection.send(request.data)
                deadlines[request.id] = (request,DispatchTime.now().uptimeNanoseconds + 30_000_000_000)
                if isAutomatic { automatic.insert(request.id) }
            } catch is CancellationError {
                registry.cancelUnsent(request)
                if resumeCreatedPolicy.remove(request.id) != nil {
                    callsPolicies[scope(for: request.key.peer)]?.clearRecording(tabId: request.key.tabID)
                }
            }
            catch { connections[request.key.peer]?.close(); disconnect(request.key.peer) }
        }
    }

    private func disconnect(_ id: UUID, failure: String = "disconnected") {
        guard connections.removeValue(forKey:id) != nil else { return }
        syncWholeTabPeers()
        heartbeats.removeValue(forKey:id)
        pendingMeetingsReconcile.removeValue(forKey:id)
        if let s = peerScopes[id], callsPolicies[s] != nil {
            let targetPeer = peerID(for: s) ?? id
            let actions = callsPolicies[s]!.disconnected(atMs: Int64(clock()))
            applyCallsV2Actions(actions, peer: targetPeer)
            if case .peer = s {
                peerScopes.removeValue(forKey: id)
                callsPolicies.removeValue(forKey: s)
                latestPeerForScope.removeValue(forKey: s)
                observedTabsByScope.removeValue(forKey: s)
                for tabKey in Array(activeRecordingIDs.keys) where tabKey.scope == s {
                    activeRecordingIDs.removeValue(forKey: tabKey)
                }
                for tabKey in Array(drainingRecordingIDs.keys) where tabKey.scope == s {
                    drainingRecordingIDs.removeValue(forKey: tabKey)
                }
                for tabKey in Array(activeCallIDs.keys) where tabKey.scope == s {
                    activeCallIDs.removeValue(forKey: tabKey)
                }
                for tabKey in Array(deferredAutoStarts.keys) where tabKey.scope == s {
                    deferredAutoStarts.removeValue(forKey: tabKey)
                }
                for callKey in Array(callDiagnosticStates.keys) where callKey.scope == s {
                    callDiagnosticStates.removeValue(forKey: callKey)
                }
            } else {
                pruneDisconnectedPeerScopes(for: s)
            }
        } else {
            peerScopes.removeValue(forKey: id)
        }
        let requests = deadlines.values.map(\.0).filter { $0.key.peer == id }
        let held = registry.disconnect(id,holding:failure == "disconnected" ? Set(requests.map(\.id)) : [])
        for request in requests {
            deadlines.removeValue(forKey:request.id)
            resumeCreatedPolicy.remove(request.id)
            if held.contains(request.id) { continue }
            let wasAutomatic = automatic.remove(request.id) != nil
            completed(.init(requestID:request.id,key:request.key,action:request.action,ok:false,error:nil,failure:failure,resume:request.resume),wasAutomatic)
        }
        publish()
    }

    /// Runs the heartbeat now, as the 1 s timer does (tests drive it with an injected clock).
    func tickHeartbeats() { sync { beat(); advancePolicies(); diagnostics.pruneExpired() } }
    /// The latest inbound frame time across control connections (tests wait on it).
    func lastHeartbeatInbound() -> UInt64? { sync { heartbeats.values.map(\.lastInboundAt).max() } }

    private func advancePolicies(atMs nowOverride: Int64? = nil) {
        let now = nowOverride ?? Int64(clock())
        for s in Array(callsPolicies.keys) {
            guard callsPolicies[s] != nil, let pID = peerID(for: s) else { continue }
            let actions = callsPolicies[s]!.advance(atMs: now)
            applyCallsV2Actions(actions, peer: pID)
        }
    }

    private func beat() {
        let now = clock()
        for (id,var heartbeat) in heartbeats {
            let event = heartbeat.tick(at:now)
            heartbeats[id] = heartbeat
            switch event {
            case .ping(let sequence)?:
                guard let data = try? JSON.object([("type",.string("ping")),("seq",.number(String(sequence)))]).encoded(maximumBytes:1024),
                      (try? connections[id]?.send(data)) != nil else { connections[id]?.close(); disconnect(id); continue }
            case .lost?:
                connections[id]?.close(); disconnect(id)
            case nil: break
            }
        }
    }

    private func expire() {
        beat()
        advancePolicies()
        diagnostics.pruneExpired()
        pruneDisconnectedPeerScopes()
        registry.expireRememberedStops()
        userStoppedCallsV2 = userStoppedCallsV2.filter { key, _ in key.browserInstance?.isAlive != false }
        let now = DispatchTime.now().uptimeNanoseconds
        let peers = Set(deadlines.values.filter { $0.1 <= now }.map { $0.0.key.peer })
        for id in peers { connections[id]?.close(); disconnect(id,failure:"timeout") }
        reconcile()
    }

    private func publish() { changed(registry.snapshots) }

    deinit {
        timer?.cancel(); server?.stop()
        for connection in connections.values { connection.close() }
    }
}
