// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoKit
import ZirmetoRecording

public struct BrowserMeetingKey: Hashable, Sendable {
    public let peer: UUID
    public let tabID: Int
    public init(peer: UUID, tabID: Int) { self.peer = peer; self.tabID = tabID }
}
public struct BrowserMeeting: Equatable, Sendable {
    public let key: BrowserMeetingKey
    public let title: String
    public let url: String
    public let sourceCount: Int
    public let heard: Bool
    public var pageState: BrowserCallLifecycle.Page? = nil
    public var pageStateAt: TimeInterval? = nil
    /// D52: false when the extension could not read the inventory (unknown, not zero).
    public var sourceCountKnown = true
    public var callGeneration: String? = nil
    public var documentGeneration: String? = nil
    public var browserDocumentId: String? = nil
    /// `calls-v2`: built-in site service name (absent for user-enabled sites).
    public var service: String? = nil
    /// `calls-v2`: top-frame hook state ("ready", "pending", or "unavailable").
    public var hook: String? = nil
    /// `calls-v2`: current call's hook-generated opaque id (absent when no call).
    public var callID: String? = nil
    /// Host admission projection; raw meeting evidence remains visible separately.
    public var browserRecordable = true
}

public struct BrowserPopupRecordRequest: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case start(callID: String?)
        case stop(captureID: String?)
    }
    public let requestID: String
    public let key: BrowserMeetingKey
    public let action: Action
}

public enum BrowserControlEvent: Equatable, Sendable {
    case callStarted(key: BrowserMeetingKey, callID: String)
    case callEnded(key: BrowserMeetingKey, callID: String, reason: CallsV2Policy.EndReason)
    case meetingsUpdated(peer: UUID, rows: [CallsV2Policy.MeetingRow])
    case hookStateChanged(key: BrowserMeetingKey, hook: String)
    case recordRequest(BrowserPopupRecordRequest)
}
/// Reported paths are advisory status, never filesystem destinations or grants.
public struct BrowserCaptureStatus: Equatable, Sendable {
    public let key: BrowserMeetingKey
    public let captureID: String?
    public let path: String?
    public let recording: Bool
    public let stopping: Bool
    public let tracks: Int
    public var pageState: BrowserCallLifecycle.Page? = nil
    public var pageStateAt: TimeInterval? = nil
    /// D52: the call generation this capture belongs to, and sources still failing.
    public var callGeneration: String? = nil
    public var failedSources: [String] = []
    /// D57: the session's document, as this status reports it (it feeds the stale watchdog).
    public var documentGeneration: String? = nil
    /// Recording mode reported by the companion ("tracks" or "tab"), when present.
    public var mode: String? = nil
}
/// Stable identity of a browser profile's companion extension across control reconnects.
public enum BrowserPeerScope: Hashable, Sendable {
    case profile(BrowserInstance, String)
    case extensionInstance(String)
}

/// Rebinds and matches live captures against `calls-v2` lifecycle actions across control reconnects.
public enum CallsV2CaptureMatcher {
    public static func reboundKey(currentKey: BrowserMeetingKey?, captureID: String, peerScope: BrowserPeerScope?,
                                  peers: [BrowserControlPeerSnapshot]) -> BrowserMeetingKey? {
        if let reported = peers.flatMap({ $0.captures + $0.interrupted })
            .first(where: { $0.captureID.map { Data($0.utf8) == Data(captureID.utf8) } == true })?.key {
            return reported
        }
        if let currentKey, !peers.contains(where: { $0.id == currentKey.peer }),
           let peerScope {
            if let replacement = peers.first(where: { $0.peerScope == peerScope }) {
                return BrowserMeetingKey(peer: replacement.id, tabID: currentKey.tabID)
            }
            if case let .profile(instance, _) = peerScope,
               let replacement = peers.first(where: {
                   $0.browserInstance == instance && $0.meetings.contains(where: { $0.key.tabID == currentKey.tabID })
               }) {
                return BrowserMeetingKey(peer: replacement.id, tabID: currentKey.tabID)
            }
        }
        return currentKey
    }

    public static func matchesAction(captureID: UUID, captureKey: BrowserMeetingKey?, capturePeerScope: BrowserPeerScope?,
                                     actionKey: BrowserMeetingKey, actionRecordingID: UUID?,
                                     peers: [BrowserControlPeerSnapshot]) -> Bool {
        if let actionRecordingID, captureID == actionRecordingID { return true }
        if captureKey == actionKey { return true }
        if let captureKey, captureKey.tabID == actionKey.tabID, let capturePeerScope,
           peers.first(where: { $0.id == actionKey.peer })?.peerScope == capturePeerScope {
            return true
        }
        return false
    }

    public static func shouldDeliverStop(reason: CallsV2Policy.StopReason, alreadyStopping: Bool) -> Bool {
        reason == .user || !alreadyStopping
    }
}

public struct BrowserControlPeerSnapshot: Sendable {
    public let id: UUID
    public let browser: String?
    public let browserInstance: BrowserInstance?
    public let reconciled: Bool
    public let independent: Bool
    public let meetings: [BrowserMeeting]
    public let captures: [BrowserCaptureStatus]
    public let interrupted: [BrowserCaptureStatus]
    public var supportsCallsV2 = false
    public var callsV2Configured = false
    public var supportsWholeTabService = false
    public var wholeTabServiceConfigured = false
    public var automaticUnverified: Bool { reconciled && (!supportsCallsV2 || !callsV2Configured) }
    public var supportsSenderMe = false
    public var supportsPageState = false
    public var supportsMultiStream = false
    public var supportsResume = false
    public var supportsTabReadiness = false
    public var diagnostics = BrowserCompanionDiagnostics()
    public var browserHealth: BrowserCompanionHealth? = nil
    public var healthRevision: UInt64 = 0
    public var peerScope: BrowserPeerScope? {
        guard let extensionInstance = diagnostics.extensionInstance else { return nil }
        return browserInstance.map { .profile($0, extensionInstance) } ?? .extensionInstance(extensionInstance)
    }
    public var browserRecordableMeetings: [BrowserMeeting] { meetings.filter(\.browserRecordable) }
    public var setupComplete: Bool { reconciled && supportsMultiStream && !diagnostics.filesMissing }
}
public enum BrowserControlAction: String, Sendable { case start, stop, reloadTab }
public struct BrowserControlRequest: Sendable {
    public let id: String
    public let key: BrowserMeetingKey
    public let action: BrowserControlAction
    public let data: Data
    /// D58 #10: a resume ask. Its refusal belongs to the recording it would join.
    public var resume = false
}
public struct BrowserControlOutcome: Equatable, Sendable {
    public var admissionWithdrawn = false
    public let requestID: String
    public let key: BrowserMeetingKey
    public let action: BrowserControlAction
    public let ok: Bool
    public let error: String?
    /// D58: the ok:false result's `code`, kept only when it is a whole-string token.
    public var code: String? = nil
    /// D58: why a Start got no answer or was refused locally (startFailed detail: timeout,
    /// disconnected, busy, noSources, limit, notReady). nil for an answered result.
    public var failure: String? = nil
    /// D58 #10: the answer to a resume ask, never a Start refusal: no failed meeting, no banner.
    public var resume = false
    /// A held Start (its acknowledgement lost with its control link) that settled ok: the key
    /// under which the newer link of the same browser reports the capture.
    public var settledKey: BrowserMeetingKey? = nil
    /// A held Start whose call the user stopped while it was held: it ends quietly, neither a
    /// failure (no failed meeting, no banner) nor a start to announce.
    public var userStopped = false
    /// The refusal a refused Start records for the attempt: startRejected when the browser
    /// answered ok:false, startFailed (banner only) when it never answered or was refused here.
    public func startRefusal(atMs: Double = 0) -> CaptureRefusal? {
        guard action == .start, !ok, !resume else { return nil }
        if let failure { return CaptureRefusal(atMs:atMs,side:"browser",code:CaptureRefusal.startFailed,detail:failure) }
        return CaptureRefusal.startRejected(atMs:atMs,code:code,error:error)
    }
    /// The startFailed detail for a Start this app refused before sending it.
    public static func localFailure(_ error: Error) -> String {
        switch error as? BrowserControlStateError {
        case .busy?: return "busy"
        case .noSources?: return "noSources"
        case .limit?: return "limit"
        default: return "notReady"
        }
    }
}
public enum BrowserControlStateError: Error { case unavailable, notReconciled, incompatible, noSources, busy, malformed, limit }

/// Value-only control state. A driver serializes access; audio writers never run
/// here. Control loss removes discovery/pending requests, not audio recordings.
public struct BrowserControlRegistry: Sendable {
    private struct Pending: Sendable {
        let request: BrowserControlRequest
        let statusRevision: UInt64
        let order: UInt64
        let stopCaptureID: String?
        let url: String?
        /// The multi-stream call a Start was issued for (nil for a Stop or an older peer).
        var callGeneration: String? = nil
    }
    private struct PeerState: Sendable {
        let peer: BrowserPeer
        var hello = false, independent = false, callEvidence = false, reconciled = false
        var statusRevision: UInt64 = 0
        var commandOrder: UInt64 = 0, lastResultOrder: UInt64 = 0
        var meetings: [BrowserMeeting] = []
        var captures: [BrowserCaptureStatus] = []
        var interrupted: [BrowserCaptureStatus] = []
        var pending: [String:Pending] = [:]
        var autoAttempted: Set<Int> = []
        var requestedStops: Set<Int> = []
        var connectedAt: TimeInterval = 0
        var connectionOrder: UInt64 = 0
        var superseded = false
        // Native hello identifies the browser process, not its profile. Tab
        // overlap identifies connection lineage; keep bounded history through
        // empty inventories so an established profile never becomes ambiguous.
        var lineage: UUID?
        var observedTabs: [Int:TimeInterval] = [:]
        var absentSince: [Int:TimeInterval] = [:]
        var supportsCallsV2 = false, callsV2Configured = false
        var supportsWholeTabService = false, wholeTabServiceConfigured = false
        var lastHooks: [Int:String] = [:]
        var supportsSenderMe = false
        var supportsPageState = false
        var supportsMultiStream = false, supportsResume = false, supportsTabReadiness = false
        var diagnostics = BrowserCompanionDiagnostics()
        var browserHealth: BrowserCompanionHealth?
        var healthRevision: UInt64 = 0
        var pages: [Int:(BrowserCallLifecycle.Page,TimeInterval)] = [:]
        var stopReasons: [Int:CaptureEndReason] = [:]
    }
    /// Only tombstone owners survive disconnect. These summaries are not live
    /// peers/inventories and never participate in discovery or auto-start.
    private struct LineageHistory: Sendable {
        let connection: UUID
        let instance: BrowserInstance
        let order: UInt64
        var lineage: UUID
        let tabs: Set<Int>
        init?(_ peer: PeerState) {
            guard let instance = peer.peer.browserInstance, let lineage = peer.lineage else { return nil }
            connection = peer.peer.id; self.instance = instance; order = peer.connectionOrder
            self.lineage = lineage; tabs = Set(peer.observedTabs.keys)
        }
    }
    private var disconnectedLineages: [UUID:LineageHistory] = [:]
    var disconnectedLineageCount: Int { disconnectedLineages.count }
    private mutating func pruneDisconnectedLineages() {
        let owners = stoppedCalls.retirementConnections
        disconnectedLineages = disconnectedLineages.filter { owners.contains($0.key) }
    }
    private struct CallContext: Sendable { let call: BrowserCallIdentity; var callGeneration: String? = nil; var touched: TimeInterval }
    private var stoppedCalls = UserStoppedCalls()
    private var knownCalls: [BrowserMeetingKey:CallContext] = [:]
    private var captureCalls: [Data:CallContext] = [:]
    private var unretiredCaptures: [Data:TimeInterval] = [:]
    private var captureAuthority: [Data:UInt64] = [:]
    private struct CaptureStop: Sendable { var touched: TimeInterval }
    private var captureStops: [Data:CaptureStop] = [:]
    private struct IssuedCall: Sendable { let key: BrowserMeetingKey; let context: CallContext }
    private var unboundStarts: [String:IssuedCall] = [:]
    /// A Start whose control link closed before its result (an extension worker restart). The
    /// browser may have started it, so it is neither failed nor resent at once: it settles ok
    /// when a newer link of the same browser instance reports a running capture for the same tab
    /// and call generation, and fails as disconnected after `heldStartGrace`, when that browser
    /// instance exits, or at shutdown.
    private struct HeldStart: Sendable {
        let request: BrowserControlRequest
        let instance: BrowserInstance
        let connectionOrder: UInt64
        let callGeneration: String
        let deadline: TimeInterval
        let call: BrowserCallIdentity?
    }
    private var heldStarts: [String:HeldStart] = [:]
    public static let heldStartGrace: TimeInterval = 10
    var heldStartCount: Int { heldStarts.count }
    private let clock: @Sendable () -> TimeInterval
    private let instanceAlive: @Sendable (BrowserInstance) -> Bool?
    private var connectionOrder: UInt64 = 0
    private var peers: [UUID:PeerState] = [:]
    private var retainedCaptureIDs: Set<Data> = []
    public private(set) var outcomes: [BrowserControlOutcome] = []
    private var pendingEvents: [BrowserControlEvent] = []
    /// An app that follows calls only by the D52 policy starts no capture on a peer whose hello
    /// lacks multi-stream-v1 (Mac, D51: extension 0.2.12+). The protocol itself still allows them.
    public var requireMultiStream = false
    /// An app that adopts calls-v2 never auto-starts a legacy companion that lacks calls-v2.
    public var requireCallsV2 = false
    public init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                instanceAlive: @escaping @Sendable (BrowserInstance) -> Bool? = { $0.isAlive }) {
        self.clock = clock; self.instanceAlive = instanceAlive
    }
    public mutating func drainEvents() -> [BrowserControlEvent] {
        let drained = pendingEvents
        pendingEvents = []
        return drained
    }
    var rememberedStopCount: Int { stoppedCalls.count }
    private func call(_ meeting: BrowserMeeting, peer: PeerState) -> BrowserCallIdentity? {
        peer.peer.browserInstance.map { .init(instance:$0,tabID:meeting.key.tabID,url:meeting.url) }
    }
    private func newestOwner(_ peer: PeerState, tab: Int) -> Bool {
        guard !peer.superseded else { return false }
        guard let instance = peer.peer.browserInstance else { return true }
        return !peers.values.contains { other in
            other.peer.browserInstance == instance && other.connectionOrder > peer.connectionOrder &&
                other.meetings.contains(where:{ $0.key.tabID == tab })
        }
    }
    private func mayRemoveStops(_ peer: PeerState) -> Bool {
        guard !peer.superseded, let instance = peer.peer.browserInstance else { return !peer.superseded }
        // A newer identified, disjoint profile has no authority over this
        // owner's Stops. A still-unidentified connection could be its empty
        // replacement: preserve the conservative veto until discovery resolves
        // that ambiguity. Established lineage survives later empty inventories.
        return !peers.values.contains {
            $0.peer.browserInstance == instance && $0.connectionOrder > peer.connectionOrder && $0.reconciled &&
                ($0.lineage == nil || $0.lineage == peer.lineage)
        }
    }
    private func replacementFence(_ peer: PeerState) -> UInt64? {
        guard let instance = peer.peer.browserInstance else { return nil }
        return peers.values.filter { $0.peer.browserInstance == instance && $0.connectionOrder > peer.connectionOrder }.map(\.connectionOrder).max()
    }
    private mutating func identifyLineage(_ peer: inout PeerState, tabs: Set<Int>) {
        guard let instance = peer.peer.browserInstance, !tabs.isEmpty else { return }
        let related = peers.values.compactMap(LineageHistory.init).filter {
            $0.instance == instance && !$0.tabs.isDisjoint(with:tabs)
        } + disconnectedLineages.values.filter {
            $0.instance == instance && !$0.tabs.isDisjoint(with:tabs)
        }
        // A partial inventory can reveal the link only later. Merge its earlier
        // provisional lineage with the observed owner rather than losing that
        // connection's history when the overlapping tab finally arrives.
        let proofOrders = related.map(\.order) + [peer.connectionOrder]
        func proof(after order: UInt64) -> UInt64? { proofOrders.filter { $0 > order }.min() }
        var lineages = Set(related.map(\.lineage))
        if let lineage = peer.lineage { lineages.insert(lineage) }
        let lineage = related.min(by:{ $0.order < $1.order })?.lineage ?? peer.lineage ?? peer.peer.id
        peer.lineage = lineage
        for id in Array(peers.keys) where id != peer.peer.id {
            guard var other = peers[id], other.peer.browserInstance == instance,
                  let original = other.lineage, lineages.contains(original) else { continue }
            other.lineage = lineage
            if other.connectionOrder < peer.connectionOrder { other.superseded = true }
            else if other.connectionOrder > peer.connectionOrder { peer.superseded = true }
            stoppedCalls.resolveLineage(.init(connection:id,lineage:lineage),superseded:other.superseded && proof(after:other.connectionOrder) != nil,now:clock(),provingOrder:proof(after:other.connectionOrder) ?? 0)
            peers[id] = other
        }
        for id in Array(disconnectedLineages.keys) {
            guard var other = disconnectedLineages[id], other.instance == instance,
                  lineages.contains(other.lineage) else { continue }
            other.lineage = lineage
            if other.order > peer.connectionOrder { peer.superseded = true }
            stoppedCalls.resolveLineage(.init(connection:id,lineage:lineage),superseded:proof(after:other.order) != nil,now:clock(),provingOrder:proof(after:other.order) ?? 0)
            disconnectedLineages[id] = other
        }
        pruneDisconnectedLineages()
        stoppedCalls.resolveLineage(.init(connection:peer.peer.id,lineage:lineage),superseded:peer.superseded && proof(after:peer.connectionOrder) != nil,now:clock(),provingOrder:proof(after:peer.connectionOrder) ?? 0)
        for tab in tabs { peer.observedTabs[tab] = clock() }
        // At most100 incoming tabs and256 historical tabs per live connection;
        // preserve the current inventory when fake/real clock values tie.
        while peer.observedTabs.count > UserStoppedCalls.limit {
            guard let oldest = peer.observedTabs.filter({ !tabs.contains($0.key) }).min(by:{ $0.value < $1.value })?.key else { break }
            peer.observedTabs.removeValue(forKey:oldest)
        }
    }
    /// Runs before replacing inventories, including the first inventory after
    /// reconnect. Only the old live inventory can protect an otherwise old Stop.
    public mutating func expireRememberedStops() {
        let now = clock()
        let live = Set(peers.values.flatMap { peer in peer.meetings.filter { newestOwner(peer,tab:$0.key.tabID) }.compactMap { call($0,peer:peer) } })
        stoppedCalls.expire(now:now,priorLive:live,alive:instanceAlive)
        pruneDisconnectedLineages()
        knownCalls = knownCalls.filter { now-$0.value.touched < UserStoppedCalls.retention || live.contains($0.value.call) }
        captureCalls = captureCalls.filter { retainedCaptureIDs.contains($0.key) || now-$0.value.touched < UserStoppedCalls.retention }
        unretiredCaptures = unretiredCaptures.filter { retainedCaptureIDs.contains($0.key) || now-$0.value < UserStoppedCalls.retention }
        captureAuthority = captureAuthority.filter { captureCalls[$0.key] != nil || unretiredCaptures[$0.key] != nil }
        captureStops = captureStops.filter { retainedCaptureIDs.contains($0.key) || now-$0.value.touched < UserStoppedCalls.retention }
        unboundStarts = unboundStarts.filter { now-$0.value.context.touched < UserStoppedCalls.retention && instanceAlive($0.value.context.call.instance) != false }
        for id in retainedCaptureIDs {
            if var context = captureCalls[id] { context.touched = now; captureCalls[id] = context }
        }
    }
    private mutating func rememberContext(_ context: CallContext, key: BrowserMeetingKey) {
        knownCalls[key] = context
        if knownCalls.count > UserStoppedCalls.limit, let oldest = knownCalls.min(by:{ $0.value.touched < $1.value.touched })?.key {
            knownCalls.removeValue(forKey:oldest)
        }
    }
    private mutating func bindCaptures(_ peer: PeerState) {
        for capture in peer.captures + peer.interrupted {
            guard let id = capture.captureID.map({ Data($0.utf8) }) else { continue }
            if capture.recording || capture.stopping || unretiredCaptures[id] != nil || retainedCaptureIDs.contains(id) {
                unretiredCaptures[id] = clock()
            }
            if unretiredCaptures.count > UserStoppedCalls.limit, let oldest = unretiredCaptures.min(by:{ $0.value < $1.value })?.key { unretiredCaptures.removeValue(forKey:oldest) }
            captureAuthority[id] = max(captureAuthority[id] ?? 0,peer.connectionOrder)
            if var original = captureCalls[id] {
                original.touched = clock()
                if original.callGeneration == nil { original.callGeneration = capture.callGeneration }
                captureCalls[id] = original
                continue
            }
            let candidates = unboundStarts.filter { $0.value.context.call.instance == peer.peer.browserInstance && $0.value.key.tabID == capture.key.tabID }
            let pending = peer.pending.values.first { $0.request.action == .start && $0.request.key == capture.key }
            let reportedURL = peer.meetings.first(where:{ $0.key == capture.key })?.url
            // A disconnected, unbound Start is not proof that a newly reported
            // capture belongs to it after navigation. Keep the ID unresolved
            // rather than borrowing either address across that ambiguity.
            if pending == nil, !candidates.isEmpty,
               !candidates.values.contains(where:{ start in reportedURL.map { Data($0.utf8) == Data(start.context.call.url.utf8) } == true }) { continue }
            let matching = candidates.filter { start in reportedURL.map { Data($0.utf8) == Data(start.value.context.call.url.utf8) } == true }
            let original = matching.count == 1 ? matching.first : nil
            let requestedURL = pending?.url ?? reportedURL
            if let instance = peer.peer.browserInstance,
               let url = requestedURL ?? peer.meetings.first(where:{ $0.key == capture.key })?.url {
                let generation = capture.callGeneration ?? pending?.callGeneration ?? peer.meetings.first(where:{ $0.key == capture.key })?.callGeneration ?? knownCalls[capture.key]?.callGeneration
                bind(id,to:.init(call:.init(instance:instance,tabID:capture.key.tabID,url:url),callGeneration:generation,touched:clock()))
            } else if let context = knownCalls[capture.key] { bind(id,to:context) }
            if captureCalls[id] != nil {
                if let pending { unboundStarts.removeValue(forKey:pending.request.id) }
                else if let original { unboundStarts.removeValue(forKey:original.key) }
            }
        }
    }
    private mutating func bind(_ id: Data, to context: CallContext) {
        guard captureCalls[id] == nil else { return }
        captureCalls[id] = context
        if captureStops[id] != nil { stoppedCalls.remember(context.call,callGeneration:context.callGeneration,now:clock()) }
        if captureCalls.count > UserStoppedCalls.limit {
            let candidates = captureCalls.filter { !retainedCaptureIDs.contains($0.key) }
            if let oldest = (candidates.isEmpty ? captureCalls : candidates).min(by:{ $0.value.touched < $1.value.touched })?.key {
                captureCalls.removeValue(forKey:oldest)
            }
        }
    }
    /// Capture IDs bind to their original address as soon as status reports
    /// them, even before the audio peer/owned folder has registered.
    public mutating func rememberUserStop(key: BrowserMeetingKey? = nil, captureID: String? = nil) {
        expireRememberedStops()
        let context: CallContext?
        if let captureID {
            let id = Data(captureID.utf8)
            captureStops[id] = .init(touched:clock())
            if captureStops.count > UserStoppedCalls.limit, let oldest = captureStops.min(by:{ $0.value.touched < $1.value.touched })?.key { captureStops.removeValue(forKey:oldest) }
            context = captureCalls[id]
            if context == nil, let key {
                // An issued Start has an immutable URL even if discovery
                // navigated or its control peer disconnected meanwhile.
                for start in unboundStarts.values where start.key == key { stoppedCalls.remember(start.context.call,callGeneration:start.context.callGeneration,now:clock()) }
            }
        }
        else { context = key.flatMap { knownCalls[$0] } }
        if let context {
            let fallbackGeneration = context.callGeneration ?? key.flatMap { key in
                unboundStarts.values.first(where: { $0.key == key && $0.context.call == context.call })?.context.callGeneration
                    ?? peers[key.peer]?.pending.values.first(where: { $0.request.key == key && $0.request.action == .start })?.callGeneration
            }
            stoppedCalls.remember(context.call,callGeneration:fallbackGeneration,now:clock())
        }
    }
    private mutating func retireMissing(_ previous: [BrowserCaptureStatus], current: [BrowserCaptureStatus], peer: PeerState) {
        let active = Set(current.compactMap { $0.captureID.map { Data($0.utf8) } })
        for id in previous.compactMap({ $0.captureID.map { Data($0.utf8) } }) where !active.contains(id) {
            if peer.connectionOrder >= (captureAuthority[id] ?? 0) { unretiredCaptures.removeValue(forKey:id) }
        }
    }
    public var snapshots: [BrowserControlPeerSnapshot] {
        peers.values.filter { !$0.superseded }.sorted { $0.peer.id.uuidString < $1.peer.id.uuidString }.map {
            .init(id:$0.peer.id,browser:$0.peer.browser,browserInstance:$0.peer.browserInstance,reconciled:$0.reconciled,independent:$0.independent,meetings:$0.meetings,captures:$0.captures,interrupted:$0.interrupted,supportsCallsV2:$0.supportsCallsV2,callsV2Configured:$0.callsV2Configured,supportsWholeTabService:$0.supportsWholeTabService,wholeTabServiceConfigured:$0.wholeTabServiceConfigured,supportsSenderMe:$0.supportsSenderMe,supportsPageState:$0.supportsPageState,supportsMultiStream:$0.supportsMultiStream,supportsResume:$0.supportsResume,supportsTabReadiness:$0.supportsTabReadiness,diagnostics:$0.diagnostics,browserHealth:$0.browserHealth,healthRevision:$0.healthRevision)
        }
    }
    /// D52.5: a call (tabId, callGeneration) that has a recording on system/lost after its
    /// audio transport closed. That call is recording: it is never Started again, by auto
    /// or by Record, only resumed. callGeneration is browser-generated and unguessable, so
    /// it matches across every control peer, past and present.
    public struct LostCall: Hashable, Sendable {
        public let tabID: Int, callGeneration: String?
        public init(tabID: Int, callGeneration: String?) { self.tabID = tabID; self.callGeneration = callGeneration }
    }
    private var lostCalls: Set<LostCall> = []
    public mutating func setLostCalls(_ calls: Set<LostCall>) { lostCalls = calls }
    mutating func cancelUnsent(_ request: BrowserControlRequest) {
        guard var peer = peers[request.key.peer], peer.pending.removeValue(forKey:request.id) != nil else { return }
        peer.autoAttempted.remove(request.key.tabID); unboundStarts.removeValue(forKey:request.id); peers[request.key.peer] = peer
    }
    private func hasLostRecording(_ meeting: BrowserMeeting) -> Bool {
        lostCalls.contains(.init(tabID:meeting.key.tabID,callGeneration:meeting.callGeneration))
    }
    public mutating func setRetainedCaptureIDs(_ ids: [String]) {
        retainedCaptureIDs = Set(ids.map { Data($0.utf8) })
        for id in Array(peers.keys) {
            guard var peer = peers[id] else { continue }
            // A recovered tab whose app-owned folder is on system fallback is
            // already covered. Stop must not immediately auto-restart that call.
            peer.autoAttempted.formUnion(peer.interrupted.filter { Self.retained($0,ids:retainedCaptureIDs) }.map { $0.key.tabID })
            peers[id] = peer
        }
    }
    private static func retained(_ capture: BrowserCaptureStatus, ids: Set<Data>) -> Bool {
        capture.captureID.map { ids.contains(Data($0.utf8)) } ?? false
    }
    public mutating func connect(_ peer: BrowserPeer) throws {
        expireRememberedStops()
        guard peer.role == .control, peers[peer.id] == nil, peers.count < 128 else { throw BrowserControlStateError.unavailable }
        connectionOrder &+= 1
        peers[peer.id] = PeerState(peer:peer,connectedAt:clock(),connectionOrder:connectionOrder)
    }
    /// `holding` names the pending Starts that actually reached the link (the service passes the
    /// ones it sent); of those, a multi-stream Start is held for settlement instead of failed, and
    /// the IDs held are returned. A link closed for an unanswered command holds nothing.
    @discardableResult public mutating func disconnect(_ id: UUID, holding: Set<String> = []) -> Set<String> {
        expireRememberedStops()
        guard let peer = peers.removeValue(forKey:id) else { return [] }
        if stoppedCalls.retirementConnections.contains(id), let history = LineageHistory(peer) {
            disconnectedLineages[id] = history
        }
        pruneDisconnectedLineages()
        var held: Set<String> = []
        for pending in peer.pending.values.sorted(by:{ $0.order < $1.order }) {
            if holding.contains(pending.request.id), pending.request.action == .start, !pending.request.resume, peer.supportsMultiStream,
               let instance = peer.peer.browserInstance, let generation = pending.callGeneration, heldStarts.count < 128 {
                heldStarts[pending.request.id] = .init(request:pending.request,instance:instance,connectionOrder:peer.connectionOrder,
                                                       callGeneration:generation,deadline:clock()+Self.heldStartGrace,
                                                       // From the request itself: the instance, tab and address it was issued
                                                       // for. unboundStarts no longer has it once a status published before
                                                       // the result has bound its capture (bindCaptures, same identity).
                                                       call:pending.url.map { .init(instance:instance,tabID:pending.request.key.tabID,url:$0) })
                held.insert(pending.request.id); continue
            }
            appendOutcome(.init(requestID:pending.request.id,key:pending.request.key,action:pending.request.action,ok:false,error:nil,failure:"disconnected",resume:pending.request.resume))
        }
        return held
    }
    /// Settles held Starts (see `HeldStart`). `shutdown` fails every one still held.
    public mutating func settleHeldStarts(shutdown: Bool = false) -> [BrowserControlOutcome] {
        guard !heldStarts.isEmpty else { return [] }
        let now = clock()
        var settled: [BrowserControlOutcome] = []
        for (id,held) in heldStarts.sorted(by:{ $0.value.deadline < $1.value.deadline || $0.value.deadline == $1.value.deadline && $0.key < $1.key }) {
            let reported = shutdown ? nil : peers.values
                .filter { $0.peer.browserInstance == held.instance && $0.connectionOrder > held.connectionOrder && $0.reconciled }
                .sorted { $0.connectionOrder > $1.connectionOrder }
                .lazy.compactMap { peer in peer.captures.first { capture in
                    capture.key.tabID == held.request.key.tabID && (capture.recording || capture.stopping) && capture.captureID != nil &&
                    capture.callGeneration.map { Data($0.utf8) == Data(held.callGeneration.utf8) } == true
                } }.first
            if !shutdown, let call = held.call, stoppedCalls.contains(call,callGeneration:held.callGeneration) {
                heldStarts.removeValue(forKey:id)
                var outcome = BrowserControlOutcome(requestID:id,key:held.request.key,action:.start,ok:true,error:nil)
                outcome.userStopped = true
                settled.append(outcome)
            } else if let reported {
                heldStarts.removeValue(forKey:id)
                var outcome = BrowserControlOutcome(requestID:id,key:held.request.key,action:.start,ok:true,error:nil)
                outcome.settledKey = reported.key
                settled.append(outcome)
            } else if shutdown || now >= held.deadline || instanceAlive(held.instance) == false {
                heldStarts.removeValue(forKey:id)
                settled.append(.init(requestID:id,key:held.request.key,action:.start,ok:false,error:nil,failure:"disconnected"))
            }
        }
        for outcome in settled { appendOutcome(outcome) }
        return settled
    }
    /// A held Start may be recording this call already: no second Start goes out for it.
    private func holdsStart(_ meeting: BrowserMeeting, peer: PeerState) -> Bool {
        guard let instance = peer.peer.browserInstance, let generation = meeting.callGeneration else { return false }
        return heldStarts.values.contains { $0.instance == instance && $0.request.key.tabID == meeting.key.tabID && Data($0.callGeneration.utf8) == Data(generation.utf8) }
    }
    public mutating func receive(_ bytes: Data, from id: UUID) throws {
        let json = try JSONParser.parse(FrameIO.normalized(bytes))
        guard var peer = peers[id], let type = json["type"]?.string else { throw BrowserControlStateError.malformed }
        expireRememberedStops()
        switch type {
        case "hello":
            guard !peer.hello, json["version"]?.int == 1 else { throw BrowserControlStateError.malformed }
            if let raw = json["capabilities"], !raw.isNull {
                guard let values = raw.array, values.allSatisfy({ $0.string != nil }) else { throw BrowserControlStateError.malformed }
                peer.supportsCallsV2 = values.contains { $0.string == "calls-v2" }
                peer.supportsWholeTabService = values.contains { $0.string == "whole-tab-service-v1" }
                peer.independent = values.contains { $0.string == "independent-sessions-v1" }
                peer.callEvidence = values.contains { $0.string == "call-evidence-v1" }
                peer.supportsSenderMe = values.contains { $0.string == "sender-me-v1" }
                peer.supportsPageState = values.contains { $0.string == "page-state-v1" }
                peer.supportsMultiStream = values.contains { $0.string == "multi-stream-v1" }
                peer.supportsResume = values.contains { $0.string == "resume-capture-v1" }
                peer.supportsTabReadiness = values.contains { $0.string == "tab-readiness-v1" }
            }
            peer.diagnostics.update(json)
            peer.hello = true
        case "configured":
            guard peer.hello, let values = json["capabilities"]?.array,
                  values.allSatisfy({ $0.string == "calls-v2" || $0.string == "whole-tab-service-v1" }), values.count <= 2,
                  Set(values.compactMap(\.string)).count == values.count else { throw BrowserControlStateError.malformed }
            let callsV2 = values.contains { $0.string == "calls-v2" }
            let wholeTab = values.contains { $0.string == "whole-tab-service-v1" }
            guard (!callsV2 || peer.supportsCallsV2) && (!wholeTab || peer.supportsWholeTabService) else { throw BrowserControlStateError.malformed }
            peer.callsV2Configured = callsV2
            peer.wholeTabServiceConfigured = wholeTab
        case "callStarted":
            guard peer.hello, peer.callsV2Configured else { throw BrowserControlStateError.malformed }
            let tab = try Self.integer(json["tabId"])
            let callID = try Self.identity(json["callId"])
            pendingEvents.append(.callStarted(key: .init(peer: id, tabID: tab), callID: callID))
        case "callEnded":
            guard peer.hello, peer.callsV2Configured else { throw BrowserControlStateError.malformed }
            let tab = try Self.integer(json["tabId"])
            let callID = try Self.identity(json["callId"])
            guard let reasonText = json["reason"]?.string, let reason = CallsV2Policy.EndReason(rawValue: reasonText) else { throw BrowserControlStateError.malformed }
            pendingEvents.append(.callEnded(key: .init(peer: id, tabID: tab), callID: callID, reason: reason))
        case "recordRequest":
            guard peer.hello, peer.callsV2Configured else { throw BrowserControlStateError.malformed }
            guard let requestID = json["requestId"]?.string, !requestID.isEmpty, requestID.unicodeScalars.count <= 128 else { throw BrowserControlStateError.malformed }
            let tab = try Self.integer(json["tabId"])
            guard let actionName = json["action"]?.string else { throw BrowserControlStateError.malformed }
            switch actionName {
            case "start":
                // Greenfield calls-v2 Start shape: optional callId only; reject legacy Start fields.
                guard json["callGeneration"] == nil, json["title"] == nil, json["url"] == nil,
                      json["documentGeneration"] == nil, json["pageState"] == nil else { throw BrowserControlStateError.malformed }
                let callID = try Self.generation(json["callId"])
                pendingEvents.append(.recordRequest(.init(requestID: requestID, key: .init(peer: id, tabID: tab), action: .start(callID: callID))))
            case "stop":
                guard json["callId"] == nil, json["callGeneration"] == nil else { throw BrowserControlStateError.malformed }
                let captureID = try Self.generation(json["captureId"])
                pendingEvents.append(.recordRequest(.init(requestID: requestID, key: .init(peer: id, tabID: tab), action: .stop(captureID: captureID))))
            default:
                throw BrowserControlStateError.malformed
            }
        case "meetings":
            guard peer.hello, let values = json["meetings"]?.array, values.count <= 100 else { throw BrowserControlStateError.malformed }
            var found = Set<Int>()
            let meetings = try values.map { value -> BrowserMeeting in
                let tab = try Self.integer(value["tabId"])
                let title = try Self.string(value["title"],maximum:200)
                let url = try Self.string(value["url"],maximum:2048)
                guard let parts = URLComponents(string:url), ["http","https"].contains(parts.scheme?.lowercased() ?? ""),
                      parts.host?.isEmpty == false, found.insert(tab).inserted else { throw BrowserControlStateError.malformed }
                let heard: Bool
                if let raw = value["heard"] {
                    guard let boolean = raw.bool else { throw BrowserControlStateError.malformed }
                    heard = boolean
                } else { heard = false }
                let count = try Self.integer(value["sourceCount"],maximum:4096)
                let page = try Self.page(value["pageState"],enabled:peer.supportsPageState)
                let observed = observe(page,tab:tab,peer:&peer)
                var meeting = BrowserMeeting(key:.init(peer:id,tabID:tab),title:title,url:url,sourceCount:count,heard:heard,pageState:observed?.0,pageStateAt:observed?.1)
                if peer.supportsMultiStream {
                    if let raw = value["sourceCountKnown"], !raw.isNull {
                        guard let known = raw.bool else { throw BrowserControlStateError.malformed }; meeting.sourceCountKnown = known
                    }
                    meeting.callGeneration = try Self.generation(value["callGeneration"])
                    meeting.documentGeneration = try Self.generation(value["documentGeneration"])
                    meeting.browserDocumentId = try Self.generation(value["browserDocumentId"])
                }
                if peer.callsV2Configured {
                    if let rawService = value["service"], !rawService.isNull {
                        let service = try Self.string(rawService, maximum: 80)
                        guard !service.isEmpty else { throw BrowserControlStateError.malformed }
                        meeting.service = service
                    }
                    if let rawHook = value["hook"], !rawHook.isNull {
                        guard let hook = rawHook.string, ["ready", "pending", "unavailable"].contains(hook) else { throw BrowserControlStateError.malformed }
                        meeting.hook = hook
                    }
                    meeting.callID = try Self.generation(value["callId"])
                    if meeting.callGeneration == nil { meeting.callGeneration = meeting.callID }
                }
                return meeting
            }
            if peer.callsV2Configured {
                for row in meetings {
                    if let hook = row.hook, peer.lastHooks[row.key.tabID] != hook {
                        peer.lastHooks[row.key.tabID] = hook
                        if hook == "ready" || hook == "unavailable" {
                            pendingEvents.append(.hookStateChanged(key: row.key, hook: hook))
                        }
                    }
                }
                let liveTabs = Set(meetings.map { $0.key.tabID })
                peer.lastHooks = peer.lastHooks.filter { liveTabs.contains($0.key) }
                pendingEvents.append(.meetingsUpdated(peer: id, rows: meetings.map { .init(tabId: $0.key.tabID, callId: $0.callID) }))
            }
            let previous = Dictionary(uniqueKeysWithValues:peer.meetings.map { ($0.key.tabID,($0.url,$0.callGeneration)) })
            let incomingTabs = Set(meetings.map { $0.key.tabID })
            for tab in previous.keys where !incomingTabs.contains(tab) { peer.absentSince[tab] = clock() }
            peer.absentSince = peer.absentSince.filter { clock()-$0.value < UserStoppedCalls.retention }
            if peer.absentSince.count > UserStoppedCalls.limit {
                let keep = peer.absentSince.sorted { $0.value > $1.value }.prefix(UserStoppedCalls.limit)
                peer.absentSince = Dictionary(uniqueKeysWithValues:keep.map { ($0.key,$0.value) })
            }
            identifyLineage(&peer, tabs:incomingTabs)
            for meeting in meetings {
                let old = previous[meeting.key.tabID]
                // D52 M6: a new call generation in the same tab is a new call, even at the same URL.
                let callChanged = old.flatMap { $0.1 }.map { was in meeting.callGeneration.map { Data($0.utf8) != Data(was.utf8) } ?? false } ?? false
                if let old, Data(old.0.utf8) != Data(meeting.url.utf8) || callChanged {
                    peer.autoAttempted.remove(meeting.key.tabID)
                    peer.requestedStops.remove(meeting.key.tabID)
                }
                if let identity = call(meeting,peer:peer) {
                    if newestOwner(peer,tab:meeting.key.tabID) {
                        // The user stopped the previous call, not this one.
                        if callChanged { stoppedCalls.forget(identity) }
                        let fence = replacementFence(peer)
                        stoppedCalls.update(identity,callGeneration:meeting.callGeneration,absentSince:peer.absentSince[meeting.key.tabID],mayRemove:mayRemoveStops(peer),now:clock(),retiredBy:fence.map { _ in .init(connection:peer.peer.id,lineage:peer.lineage ?? peer.peer.id) },maximumReplacementOrder:fence ?? 0)
                        pruneDisconnectedLineages()
                    }
                    rememberContext(.init(call:identity,callGeneration:meeting.callGeneration,touched:clock()),key:meeting.key)
                }
            }
            for tab in incomingTabs { peer.absentSince.removeValue(forKey:tab) }
            peer.meetings = meetings
            peer.autoAttempted.formIntersection(Set(meetings.filter { $0.sourceCount > 0 }.map { $0.key.tabID }))
            peer.autoAttempted.formUnion(peer.captures.map { $0.key.tabID })
            peer.autoAttempted.formUnion(peer.interrupted.filter { Self.retained($0,ids:retainedCaptureIDs) }.map { $0.key.tabID })
            peer.autoAttempted.formUnion(peer.pending.values.filter { $0.request.action != .reloadTab }.map { $0.request.key.tabID })
            peer.autoAttempted.formUnion(peer.requestedStops)
        case "status":
            guard peer.hello else { throw BrowserControlStateError.malformed }
            peer.diagnostics.update(json["browserHealth"])
            peer.browserHealth = BrowserCompanionHealth.read(json["browserHealth"],peer:id)
            peer.healthRevision &+= 1
            let inventory = try Self.captures(json,peer:id,includeInactive:true,pageState:peer.supportsPageState)
            let captures = inventory.filter { $0.recording || $0.stopping }, interrupted = try Self.interrupted(json,peer:id,pageState:peer.supportsPageState)
            let reports = try Self.pageReports(json,inventory:inventory,interrupted:interrupted,enabled:peer.supportsPageState)
            let current = Self.statusInventory(json,captures:captures,interrupted:interrupted,previous:peer,reports:reports)
            retireMissing(peer.captures+peer.interrupted,current:current.captures+current.interrupted,peer:peer)
            peer.captures = current.captures; peer.interrupted = current.interrupted
            stamp(&peer,reports:reports)
            peer.autoAttempted.formUnion(peer.captures.map { $0.key.tabID })
            peer.autoAttempted.formUnion(peer.interrupted.filter { Self.retained($0,ids:retainedCaptureIDs) }.map { $0.key.tabID })
            peer.statusRevision &+= 1
            peer.reconciled = true
        case "result":
            guard peer.hello, let ok = json["ok"]?.bool else { throw BrowserControlStateError.malformed }
            if let number = json["requestId"]?.int, (0...9007199254740991).contains(number) { return }
            guard let requestID = json["requestId"]?.string, !requestID.isEmpty, requestID.unicodeScalars.count <= 128 else { throw BrowserControlStateError.malformed }
            guard let pending = peer.pending[requestID] else { return } // Old/unknown results cannot mutate current state.
            let error = try Self.optionalString(json["error"],maximum:2000)
            if !ok, pending.request.action == .start { unboundStarts.removeValue(forKey:requestID) }
            if let status = json["status"], !status.isNull {
                let inventory = try Self.captures(status,peer:id,includeInactive:true,pageState:peer.supportsPageState)
                let captures = inventory.filter { $0.recording || $0.stopping }
                let interrupted = try Self.interrupted(status,peer:id,pageState:peer.supportsPageState)
                let reports = try Self.pageReports(status,inventory:inventory,interrupted:interrupted,enabled:peer.supportsPageState)
                if pending.request.action == .start, ok, let instance = peer.peer.browserInstance,
                   let url = pending.url, let capture = captures.first(where:{ $0.key == pending.request.key }), let identity = capture.captureID {
                    let generation = capture.callGeneration ?? pending.callGeneration ?? peer.meetings.first(where:{ $0.key == pending.request.key })?.callGeneration
                    bind(Data(identity.utf8),to:.init(call:.init(instance:instance,tabID:capture.key.tabID,url:url),callGeneration:generation,touched:clock()))
                    unboundStarts.removeValue(forKey:requestID)
                }
                if pending.request.action == .start, ok,
                   let identity = captures.first(where:{ $0.key == pending.request.key })?.captureID {
                    // Stop can be queued before Start has published its ID.
                    // Bind that later Stop to this exact successful Start, not
                    // to an unrelated replacement seen in a newer snapshot.
                    for id in Array(peer.pending.keys) {
                        guard let stop = peer.pending[id],stop.request.action == .stop,
                              stop.request.key == pending.request.key,stop.order > pending.order,
                              stop.stopCaptureID == nil else { continue }
                        peer.pending[id] = .init(request:stop.request,statusRevision:stop.statusRevision,order:stop.order,stopCaptureID:identity,url:stop.url)
                    }
                }
                // An asynchronous command result may carry an older replacement
                // snapshot. Never resurrect captures removed by a newer status.
                // Issue order also matters when two independent results share
                // the same full-status baseline. Accept newer results in either
                // arrival order; an older one cannot replace the newer snapshot.
                if peer.statusRevision == pending.statusRevision && pending.order >= peer.lastResultOrder {
                    peer.diagnostics.update(status["browserHealth"])
                    peer.browserHealth = BrowserCompanionHealth.read(status["browserHealth"],peer:id)
                    peer.healthRevision &+= 1
                    let current = Self.statusInventory(status,captures:captures,interrupted:interrupted,previous:peer,reports:reports)
                    retireMissing(peer.captures+peer.interrupted,current:current.captures+current.interrupted,peer:peer)
                    peer.captures = current.captures; peer.interrupted = current.interrupted
                    stamp(&peer,reports:reports)
                    peer.lastResultOrder = pending.order
                    peer.autoAttempted.formUnion(peer.captures.map { $0.key.tabID })
                    peer.autoAttempted.formUnion(peer.interrupted.filter { Self.retained($0,ids:retainedCaptureIDs) }.map { $0.key.tabID })
                }
            }
            peer.pending.removeValue(forKey:requestID)
            if let original = pending.url, let current = peer.meetings.first(where:{ $0.key == pending.request.key })?.url,
               Data(original.utf8) != Data(current.utf8) {
                // An older command finishing after navigation must not keep
                // its tab-level attempt bit on the new meeting address.
                peer.autoAttempted.remove(pending.request.key.tabID)
            }
            if pending.request.action == .stop && ok {
                peer.requestedStops.remove(pending.request.key.tabID)
                peer.stopReasons.removeValue(forKey:pending.request.key.tabID)
                // A still-recording full status may have advanced the baseline
                // while this Stop flushed. Its success still retires that exact
                // capture; otherwise Stop All can send another Stop between the
                // acknowledgement and the following empty status. Never retire
                // a replacement capture which now occupies the same tab.
                if let stopped = pending.stopCaptureID {
                    let identity = Data(stopped.utf8)
                    if peer.connectionOrder >= (captureAuthority[identity] ?? 0) {
                        unretiredCaptures.removeValue(forKey:identity)
                        if captureCalls[identity] != nil { captureStops.removeValue(forKey:identity) }
                    }
                    let before = peer.captures.count + peer.interrupted.count
                    peer.captures.removeAll { $0.key == pending.request.key && $0.captureID.map { Data($0.utf8) } == identity }
                    peer.interrupted.removeAll { $0.key == pending.request.key && $0.captureID.map { Data($0.utf8) } == identity }
                    if before != peer.captures.count + peer.interrupted.count { peer.statusRevision &+= 1 }
                }
            }
            let code = ok ? nil : json["code"]?.string.flatMap { CaptureRefusal.isToken($0) ? $0 : nil }
            appendOutcome(.init(requestID:requestID,key:pending.request.key,action:pending.request.action,ok:ok,error:error,code:code,resume:pending.request.resume))
        default: return // Forward-compatible messages are not management actions.
        }
        peers[id] = peer
        bindCaptures(peer)
    }
    /// D52.1 R67: join an active native stand-in. Requires the peer's resume-capture-v1
    /// and multi-stream-v1 hello and the row's call generation; never a fresh Start.
    public mutating func resume(_ key: BrowserMeetingKey, captureID: String, timelineOriginMs: Int, lostAtMs: Double, expectedGeneration: String? = nil, captureLocal: Bool = true) throws -> (BrowserControlRequest,String) {
        guard var peer = peers[key.peer], !peer.superseded else { throw BrowserControlStateError.unavailable }
        guard peer.reconciled else { throw BrowserControlStateError.notReconciled }
        guard peer.independent, peer.supportsResume, peer.supportsMultiStream else { throw BrowserControlStateError.incompatible }
        guard let meeting = peer.meetings.first(where:{ $0.key == key && $0.sourceCount > 0 }), let generation = meeting.callGeneration else { throw BrowserControlStateError.noSources }
        // The caller judged one call; the tab may have moved on since (a call change).
        if let expectedGeneration, Data(expectedGeneration.utf8) != Data(generation.utf8) { throw BrowserControlStateError.busy }
        guard !peer.captures.contains(where:{ $0.key == key }), !peer.pending.values.contains(where:{ $0.request.key == key }) else { throw BrowserControlStateError.busy }
        guard !captureID.isEmpty, captureID.utf8.count <= 128, (0...253402300799000).contains(timelineOriginMs), lostAtMs.isFinite, lostAtMs >= 0 else { throw BrowserControlStateError.malformed }
        var request = try Self.command(key,action:.start,independent:true,microphone:false,captureLocal:captureLocal && peer.supportsSenderMe,keepOnNavigation:peer.supportsPageState,callGeneration:generation,
                                       resume:(captureID,timelineOriginMs,lostAtMs))
        request.resume = true
        guard peer.pending.count < 128 else { throw BrowserControlStateError.limit }
        peer.commandOrder &+= 1
        peer.pending[request.id] = .init(request:request,statusRevision:peer.statusRevision,order:peer.commandOrder,stopCaptureID:nil,url:meeting.url)
        peer.autoAttempted.insert(key.tabID)
        peers[key.peer] = peer
        return (request,generation)
    }
    /// Reload is a tab-scoped repair, never a Start/Stop or an inferred policy.
    public mutating func reloadTab(_ key: BrowserMeetingKey) throws -> BrowserControlRequest {
        guard var peer = peers[key.peer], !peer.superseded else { throw BrowserControlStateError.unavailable }
        guard peer.reconciled, peer.supportsTabReadiness,
              peer.browserHealth?.reloadTabs.contains(where:{ $0.key == key && $0.canReload }) == true else { throw BrowserControlStateError.unavailable }
        guard !peer.pending.values.contains(where:{ $0.request.key == key }), !peer.captures.contains(where:{ $0.key == key }) else { throw BrowserControlStateError.busy }
        guard peer.pending.count < 128 else { throw BrowserControlStateError.limit }
        let request = try Self.command(key,action:.reloadTab,independent:false,microphone:false)
        peer.commandOrder &+= 1
        peer.pending[request.id] = .init(request:request,statusRevision:peer.statusRevision,order:peer.commandOrder,stopCaptureID:nil,url:nil)
        peers[key.peer] = peer
        return request
    }
    public mutating func start(_ key: BrowserMeetingKey, microphone: Bool, automatic: Bool = false) throws -> BrowserControlRequest {
        guard var peer = peers[key.peer] else { throw BrowserControlStateError.unavailable }
        guard !peer.superseded else { throw BrowserControlStateError.unavailable }
        guard peer.reconciled else { throw BrowserControlStateError.notReconciled }
        guard peer.independent, !requireMultiStream || peer.supportsMultiStream else { throw BrowserControlStateError.incompatible }
        guard !peer.interrupted.contains(where:{ $0.key == key && Self.retained($0,ids:retainedCaptureIDs) }) else { throw BrowserControlStateError.busy }
        let meeting: BrowserMeeting
        if peer.callsV2Configured && !automatic {
            // calls-v2: manual Record works on any listed tab even before remote tracks arrive.
            guard let found = peer.meetings.first(where:{ $0.key == key }) else { throw BrowserControlStateError.noSources }
            meeting = found
        } else if peer.callsV2Configured && automatic {
            guard let found = peer.meetings.first(where:{ $0.key == key && ($0.callID != nil || $0.sourceCount > 0) }) else { throw BrowserControlStateError.noSources }
            meeting = found
        } else {
            guard let found = peer.meetings.first(where:{ $0.key == key && $0.sourceCount > 0 }) else { throw BrowserControlStateError.noSources }
            meeting = found
        }
        // D52.5: the call already has a recording on a lost transport; it is resumed, not started.
        guard !hasLostRecording(meeting) else { throw BrowserControlStateError.busy }
        guard !holdsStart(meeting,peer:peer) else { throw BrowserControlStateError.busy }
        if automatic, let identity = call(meeting,peer:peer), stoppedCalls.contains(identity,callGeneration:meeting.callGeneration) { throw BrowserControlStateError.busy }
        guard !peer.captures.contains(where:{ $0.key == key }), !peer.pending.values.contains(where:{ $0.request.key == key }) else { throw BrowserControlStateError.busy }
        let request = try Self.command(key,action:.start,independent:true,microphone:microphone,captureLocal:peer.supportsSenderMe,keepOnNavigation:peer.supportsPageState,
                                       callGeneration:peer.supportsMultiStream ? meeting.callGeneration : nil)
        guard peer.pending.count < 128 else { throw BrowserControlStateError.limit }
        peer.commandOrder &+= 1
        peer.pending[request.id] = .init(request:request,statusRevision:peer.statusRevision,order:peer.commandOrder,stopCaptureID:nil,url:peer.meetings.first(where:{ $0.key == key })?.url,
                                         callGeneration:peer.supportsMultiStream ? meeting.callGeneration : nil)
        peer.autoAttempted.insert(key.tabID)
        if let identity = call(meeting,peer:peer) {
            if !automatic {
                stoppedCalls.forget(identity) // Only explicit Record can override Stop.
                pruneDisconnectedLineages()
            }
            unboundStarts[request.id] = .init(key:key,context:.init(call:identity,callGeneration:meeting.callGeneration,touched:clock()))
            if unboundStarts.count > UserStoppedCalls.limit, let oldest = unboundStarts.min(by:{ $0.value.context.touched < $1.value.context.touched })?.key { unboundStarts.removeValue(forKey:oldest) }
        }
        peers[key.peer] = peer
        return request
    }
    /// Returns true when the tab's start slot is transiently occupied (unreconciled peer,
    /// active/retained capture, in-flight command, lost-call hold, or pending-request limit),
    /// distinguishing transient busy conditions from user-stop suppression.
    public func isSlotBusy(for key: BrowserMeetingKey) -> Bool {
        guard let peer = peers[key.peer], !peer.superseded else { return false }
        guard peer.reconciled else { return true }
        if peer.pending.count >= 128 { return true }
        if peer.captures.contains(where: { $0.key == key }) { return true }
        if peer.pending.values.contains(where: { $0.request.key == key }) { return true }
        if peer.interrupted.contains(where: { $0.key == key && Self.retained($0, ids: retainedCaptureIDs) }) { return true }
        if let meeting = peer.meetings.first(where: { $0.key == key }),
           hasLostRecording(meeting) || holdsStart(meeting, peer: peer) {
            return true
        }
        return false
    }
    /// `calls-v2`: starts a browser recording driven by `CallsV2Policy` (`callStarted`,
    /// `meetings` snapshot, or popup `recordRequest`), even if `callStarted` arrived
    /// before the `meetings` snapshot that reflects it.
    public mutating func startCallsV2(_ key: BrowserMeetingKey, callID: String?, microphone: Bool, automatic: Bool) throws -> BrowserControlRequest {
        expireRememberedStops()
        guard var peer = peers[key.peer], !peer.superseded else { throw BrowserControlStateError.unavailable }
        guard peer.reconciled, peer.callsV2Configured else { throw BrowserControlStateError.notReconciled }
        guard peer.independent, !requireMultiStream || peer.supportsMultiStream else { throw BrowserControlStateError.incompatible }
        guard !peer.interrupted.contains(where:{ $0.key == key && Self.retained($0,ids:retainedCaptureIDs) }) else { throw BrowserControlStateError.busy }
        let meeting = peer.meetings.first(where:{ $0.key == key })
        let generation = callID ?? meeting?.callID ?? meeting?.callGeneration
        if let meeting {
            guard !hasLostRecording(meeting), !holdsStart(meeting,peer:peer) else { throw BrowserControlStateError.busy }
            if automatic, let identity = call(meeting, peer: peer), stoppedCalls.contains(identity) {
                let generationChanged = stoppedCalls.generationDiffers(for: identity, from: generation)
                let meetingCallChanged = callID.flatMap { incoming in
                    (meeting.callID ?? meeting.callGeneration).map { Data(incoming.utf8) != Data($0.utf8) }
                } ?? false
                if generationChanged || meetingCallChanged {
                    stoppedCalls.forget(identity)
                    pruneDisconnectedLineages()
                } else {
                    throw BrowserControlStateError.busy
                }
            }
        }
        guard !peer.captures.contains(where:{ $0.key == key }), !peer.pending.values.contains(where:{ $0.request.key == key }) else { throw BrowserControlStateError.busy }
        let request = try Self.command(key,action:.start,independent:true,microphone:microphone,captureLocal:peer.supportsSenderMe,keepOnNavigation:peer.supportsPageState,
                                       callGeneration:peer.supportsMultiStream ? generation : nil)
        guard peer.pending.count < 128 else { throw BrowserControlStateError.limit }
        peer.commandOrder &+= 1
        peer.pending[request.id] = .init(request:request,statusRevision:peer.statusRevision,order:peer.commandOrder,stopCaptureID:nil,url:meeting?.url,
                                         callGeneration:peer.supportsMultiStream ? generation : nil)
        peer.autoAttempted.insert(key.tabID)
        if let meeting, let identity = call(meeting,peer:peer) {
            if !automatic {
                stoppedCalls.forget(identity)
                pruneDisconnectedLineages()
            }
            unboundStarts[request.id] = .init(key:key,context:.init(call:identity,callGeneration:generation,touched:clock()))
            if unboundStarts.count > UserStoppedCalls.limit, let oldest = unboundStarts.min(by:{ $0.value.context.touched < $1.value.context.touched })?.key { unboundStarts.removeValue(forKey:oldest) }
        }
        peers[key.peer] = peer
        return request
    }
    /// An explicit Stop suppresses auto-restart until discovery says this call
    /// ended. It may cancel a pending Start; it never targets another profile.
    /// nil means already pending or deferred until drainStops() frees capacity.
    public mutating func stop(_ key: BrowserMeetingKey, captureID: String? = nil, userInitiated explicitIntent: Bool? = nil, reason: CaptureEndReason = .user) throws -> BrowserControlRequest? {
        let userInitiated = explicitIntent ?? (reason == .user || reason == .appQuit)
        let currentCapture = peers[key.peer].flatMap { ($0.captures+$0.interrupted).first { $0.key == key } }?.captureID
        let originalCapture = captureID ?? currentCapture
        if userInitiated { rememberUserStop(key:key,captureID:originalCapture) }
        guard var peer = peers[key.peer] else { throw BrowserControlStateError.unavailable }
        guard !peer.superseded else { throw BrowserControlStateError.unavailable }
        if let captureID, let currentCapture, Data(captureID.utf8) != Data(currentCapture.utf8) { return nil }
        if let captureID, currentCapture == nil, let original = captureCalls[Data(captureID.utf8)],
           knownCalls[key]?.call != original.call { return nil } // An old capture cannot stop the tab's new call.
        guard peer.reconciled else { throw BrowserControlStateError.notReconciled }
        peer.autoAttempted.insert(key.tabID)
        peer.requestedStops.insert(key.tabID)
        if peer.stopReasons[key.tabID] == nil { peer.stopReasons[key.tabID] = reason }
        if peer.pending.values.contains(where:{ $0.request.key == key && $0.request.action == .stop }) { peers[key.peer] = peer; return nil }
        let request = try Self.command(key,action:.stop,independent:peer.independent,microphone:false,reason:peer.supportsPageState ? peer.stopReasons[key.tabID] : nil,
                                       captureID:peer.supportsMultiStream ? currentCapture : nil)
        guard peer.pending.count < 128 else { peers[key.peer] = peer; return nil }
        peer.commandOrder &+= 1
        let target = currentCapture
        let originalURL = target.flatMap { captureCalls[Data($0.utf8)]?.call.url }
            ?? peer.pending.values.first(where:{ $0.request.key == key && $0.request.action == .start })?.url
            ?? peer.meetings.first(where:{ $0.key == key })?.url
        let stopGeneration = target.flatMap { captureCalls[Data($0.utf8)]?.callGeneration }
            ?? peer.pending.values.first(where:{ $0.request.key == key && $0.request.action == .start })?.callGeneration
            ?? peer.meetings.first(where:{ $0.key == key })?.callGeneration
        peer.pending[request.id] = .init(request:request,statusRevision:peer.statusRevision,order:peer.commandOrder,stopCaptureID:target,url:originalURL,callGeneration:stopGeneration)
        peers[key.peer] = peer
        return request
    }
    /// Called after every replacement snapshot and when auto-record is enabled.
    /// Reconciliation and the per-call attempt set prevent reconnect/retry loops.
    public mutating func automaticStarts(microphone: Bool) -> [BrowserControlRequest] {
        guard !requireCallsV2 else { return [] }
        expireRememberedStops()
        var keys: [BrowserMeetingKey] = []
        for peer in peers.values where peer.reconciled && peer.independent && !peer.callsV2Configured {
            for meeting in peer.meetings where meeting.sourceCount > 0 && (!peer.callEvidence || meeting.heard) && !peer.autoAttempted.contains(meeting.key.tabID) && !peer.requestedStops.contains(meeting.key.tabID) {
                guard newestOwner(peer,tab:meeting.key.tabID), !hasLostRecording(meeting), !holdsStart(meeting,peer:peer) else { continue }
                if let identity = call(meeting,peer:peer), stoppedCalls.contains(identity,callGeneration:meeting.callGeneration) { continue }
                keys.append(meeting.key)
            }
        }
        keys.sort(by:Self.ordered)
        return keys.compactMap { try? start($0,microphone:microphone,automatic:true) }
    }
    /// Explicit Record takes all active meetings, independently of the auto switch.
    public mutating func startAll(microphone: Bool, choices: [BrowserMeetingKey:Bool] = [:]) -> [BrowserControlRequest] {
        let keys = snapshots.filter { $0.reconciled && $0.independent }.flatMap { peer in
            peer.meetings.filter { peer.callsV2Configured || $0.sourceCount > 0 }.map(\.key)
        }
        return keys.compactMap { try? start($0,microphone:choices[$0] ?? microphone) }
    }
    public mutating func stopAll(userInitiated explicitIntent: Bool? = nil, reason: CaptureEndReason = .user) -> [BrowserControlRequest] {
        let userInitiated = explicitIntent ?? (reason == .user || reason == .appQuit)
        if userInitiated {
            for id in Set(unretiredCaptures.keys).union(retainedCaptureIDs) { rememberUserStop(captureID:String(data:id,encoding:.utf8)) }
            for start in unboundStarts.values { stoppedCalls.remember(start.context.call,callGeneration:start.context.callGeneration,now:clock()) }
            for peer in peers.values {
                guard let instance = peer.peer.browserInstance else { continue }
                for pending in peer.pending.values where pending.request.action != .reloadTab {
                    if let url = pending.url { stoppedCalls.remember(.init(instance:instance,tabID:pending.request.key.tabID,url:url),callGeneration:pending.callGeneration,now:clock()) }
                }
            }
        }
        var keys = Set<BrowserMeetingKey>()
        for peer in peers.values where !peer.superseded {
            keys.formUnion(peer.captures.map(\.key))
            keys.formUnion(peer.pending.values.filter { $0.request.action != .reloadTab }.map { $0.request.key })
            keys.formUnion(peer.requestedStops.map { BrowserMeetingKey(peer:peer.peer.id,tabID:$0) })
        }
        return keys.sorted(by:Self.ordered).compactMap { try? stop($0,userInitiated:userInitiated,reason:reason) }
    }
    /// Drain after results/timeouts free space. Stop intent survives a full
    /// command window instead of being lost when many starts are pending.
    public mutating func drainStops() -> [BrowserControlRequest] {
        var keys: [BrowserMeetingKey] = []
        for peer in peers.values where !peer.superseded { keys += peer.requestedStops.map { BrowserMeetingKey(peer:peer.peer.id,tabID:$0) } }
        var requests = keys.sorted(by:Self.ordered).compactMap { try? stop($0,userInitiated:false,reason:peers[$0.peer]?.stopReasons[$0.tabID] ?? .user) }
        // A Stop can precede ID binding or control reconciliation. When that
        // same capture returns, send its queued Stop without targeting a
        // replacement capture or treating a missing URL as a wildcard.
        let returning = snapshots.flatMap { $0.captures + $0.interrupted }
        for capture in returning {
            guard capture.recording || capture.stopping,
                  let id = capture.captureID, captureStops[Data(id.utf8)] != nil,
                  let request = try? stop(capture.key,captureID:id,userInitiated:false) else { continue }
            requests.append(request)
        }
        return requests
    }
    private static func ordered(_ a: BrowserMeetingKey, _ b: BrowserMeetingKey) -> Bool {
        a.peer == b.peer ? a.tabID < b.tabID : a.peer.uuidString < b.peer.uuidString
    }
    /// Timeouts/failed sends are not retried blindly: a Start may have succeeded.
    public mutating func failed(_ request: BrowserControlRequest) {
        guard var peer = peers[request.key.peer], peer.pending.removeValue(forKey:request.id) != nil else { return }
        peers[request.key.peer] = peer
        if request.action == .start { unboundStarts.removeValue(forKey:request.id) }
        appendOutcome(.init(requestID:request.id,key:request.key,action:request.action,ok:false,error:nil,failure:"timeout",resume:request.resume))
    }
    private mutating func appendOutcome(_ outcome: BrowserControlOutcome) {
        outcomes.append(outcome); if outcomes.count > 128 { outcomes.removeFirst(outcomes.count-128) }
    }
    private static func command(_ key: BrowserMeetingKey, action: BrowserControlAction, independent: Bool, microphone: Bool, captureLocal: Bool = false, reason: CaptureEndReason? = nil, keepOnNavigation: Bool = false,
                                callGeneration: String? = nil, captureID: String? = nil, resume: (String,Int,Double)? = nil) throws -> BrowserControlRequest {
        guard (0...9007199254740991).contains(key.tabID), captureID.map(validIdentity) ?? true else { throw BrowserControlStateError.malformed }
        let id = UUID().uuidString.lowercased()
        var fields: [(String,JSON)] = [("type",.string("command")),("requestId",.string(id)),("action",.string(action.rawValue)),("tabId",.number(String(key.tabID)))]
        if independent { fields.append(("independent",.bool(true))) }
        if action == .stop, let reason { fields.append(("reason",.string(reason.rawValue))) }
        if action == .start, keepOnNavigation { fields.append(("keepOnNavigation",.bool(true))) }
        if action == .start { fields += [("mode",.string("tracks")),("captureLocal",.bool(captureLocal)),("microphone",.bool(microphone))] }
        // D52 M6: a Start names the call it was chosen for; a Stop names its capture.
        if action == .start, let callGeneration { fields.append(("callGeneration",.string(callGeneration))) }
        if action == .stop, let captureID { fields.append(("captureId",.string(captureID))) }
        if action == .start, let resume {
            fields.append(("resumeCapture",.object([("captureId",.string(resume.0)),("timelineOriginMs",.number(String(resume.1))),("lostAtMs",.number(String(resume.2)))])))
        }
        return .init(id:id,key:key,action:action,data:try JSON.object(fields).encoded(maximumBytes:FrameIO.maximum))
    }
    private static func generation(_ value: JSON?) throws -> String? {
        guard let value, !value.isNull else { return nil }
        guard let text = value.string, !text.isEmpty, text.utf8.count <= 200 else { throw BrowserControlStateError.malformed }
        return text
    }
    private static func page(_ value: JSON?, enabled: Bool) throws -> BrowserCallLifecycle.Page? {
        guard enabled, let value, !value.isNull else { return nil }
        guard let text = value.string, let page = BrowserCallLifecycle.Page(rawValue:text) else { throw BrowserControlStateError.malformed }
        return page
    }
    private func observe(_ page: BrowserCallLifecycle.Page?, tab: Int, peer: inout PeerState) -> (BrowserCallLifecycle.Page,TimeInterval)? {
        if peer.pages[tab]?.0 == .closed { return peer.pages[tab] }
        guard let page else { return nil }
        if peer.pages[tab]?.0 != page { peer.pages[tab] = (page,clock()) }
        if peer.pages.count > 512 {
            let kept = Set(peer.meetings.map { $0.key.tabID } + (peer.captures+peer.interrupted).map { $0.key.tabID } + [tab])
            peer.pages = peer.pages.filter { kept.contains($0.key) }
        }
        return peer.pages[tab]
    }
    private static func statusInventory(_ json: JSON, captures: [BrowserCaptureStatus], interrupted: [BrowserCaptureStatus],
                                        previous: PeerState, reports: [(Int,BrowserCallLifecycle.Page)]) -> (captures: [BrowserCaptureStatus], interrupted: [BrowserCaptureStatus]) {
        // A tab-level lifecycle report has no authority to replace an owned
        // recording. Explicit session snapshots remain authoritative.
        // Keep the legacy ID-less status behavior until an identity is known.
        guard json["sessions"] == nil || json["sessions"]?.isNull == true,
              json["captureId"] == nil || json["captureId"]?.isNull == true,
              json["tabId"]?.int != nil,
              (previous.captures+previous.interrupted).contains(where:{ $0.captureID != nil }) else { return (captures,interrupted) }
        var current = previous.captures
        var retained = json["interrupted"] == nil || json["interrupted"]?.isNull == true ? previous.interrupted : interrupted
        // An ID-less report cannot establish a new owned capture either.
        // Copy lifecycle evidence without borrowing the report's absent ID,
        // null path, default track count or placeholder recording state.
        for index in current.indices {
            if let page = reports.last(where:{ $0.0 == current[index].key.tabID })?.1 { current[index].pageState = page }
        }
        for index in retained.indices {
            if let page = reports.last(where:{ $0.0 == retained[index].key.tabID })?.1 { retained[index].pageState = page }
        }
        return (current,retained)
    }
    private static func pageReports(_ json: JSON, inventory: [BrowserCaptureStatus], interrupted: [BrowserCaptureStatus], enabled: Bool) throws -> [(Int,BrowserCallLifecycle.Page)] {
        guard enabled else { return [] }
        var reports: [(Int,BrowserCallLifecycle.Page)] = []
        if let page = try page(json["pageState"],enabled:true), let tab = json["tabId"], !tab.isNull {
            reports.append((try integer(tab),page))
        }
        reports += (inventory+interrupted).compactMap { row in row.pageState.map { (row.key.tabID,$0) } }
        return reports
    }
    private func stamp(_ peer: inout PeerState, reports: [(Int,BrowserCallLifecycle.Page)]) {
        for (tab,page) in reports {
            guard let observed = observe(page,tab:tab,peer:&peer),
                  let index = peer.meetings.firstIndex(where:{ $0.key.tabID == tab }) else { continue }
            let row = peer.meetings[index], invalidated = observed.0 == .navigating || observed.0 == .closed
            // Status supplies lifecycle evidence, never a fresh source count.
            // A returning present status cannot revive the departed document's
            // positive inventory. Other tabs retain their own evidence.
            var updated = BrowserMeeting(key:row.key,title:row.title,url:row.url,
                sourceCount:invalidated ? 0 : row.sourceCount,heard:invalidated ? false : row.heard,
                pageState:observed.0,pageStateAt:observed.1)
            updated.sourceCountKnown = row.sourceCountKnown; updated.callGeneration = row.callGeneration; updated.documentGeneration = row.documentGeneration; updated.browserDocumentId = row.browserDocumentId
            updated.service = row.service; updated.hook = row.hook; updated.callID = row.callID
            peer.meetings[index] = updated
        }
        for index in peer.captures.indices {
            let value = observe(peer.captures[index].pageState,tab:peer.captures[index].key.tabID,peer:&peer)
            peer.captures[index].pageState = value?.0; peer.captures[index].pageStateAt = value?.1
        }
        for index in peer.interrupted.indices {
            let value = observe(peer.interrupted[index].pageState,tab:peer.interrupted[index].key.tabID,peer:&peer)
            peer.interrupted[index].pageState = value?.0; peer.interrupted[index].pageStateAt = value?.1
        }
    }
    private static func integer(_ value: JSON?, maximum: Int = 9007199254740991) throws -> Int {
        guard let integer = value?.int, (0...maximum).contains(integer) else { throw BrowserControlStateError.malformed }; return integer
    }
    private static func string(_ value: JSON?, maximum: Int) throws -> String {
        guard let string = value?.string, string.unicodeScalars.count <= maximum else { throw BrowserControlStateError.malformed }; return string
    }
    /// A capture or source identity: 1 to 200 UTF-8 bytes, like CaptureLedger.validIdentity.
    private static func identity(_ value: JSON?) throws -> String {
        guard let text = value?.string, validIdentity(text) else { throw BrowserControlStateError.malformed }; return text
    }
    static func validIdentity(_ text: String) -> Bool { !text.isEmpty && text.utf8.count <= 200 }
    private static func optionalString(_ value: JSON?, maximum: Int) throws -> String? {
        guard let value, !value.isNull else { return nil }; return try string(value,maximum:maximum)
    }
    private static func interrupted(_ json: JSON, peer: UUID, pageState: Bool = false) throws -> [BrowserCaptureStatus] {
        guard let raw = json["interrupted"],!raw.isNull else { return [] }
        guard let list = raw.array,list.count <= 100 else { throw BrowserControlStateError.malformed }
        let wrapper = JSON.object([("type",.string("status")),("recording",.bool(false)),("tabId",.null),("path",.null),("message",.string("")),("sessions",.array(list))])
        return try captures(wrapper,peer:peer,includeInactive:true,pageState:pageState)
    }
    private static func captures(_ json: JSON, peer: UUID, includeInactive: Bool = false, pageState: Bool = false) throws -> [BrowserCaptureStatus] {
        guard json["type"]?.string == "status", let recording = json["recording"]?.bool else { throw BrowserControlStateError.malformed }
        guard json["tabId"] != nil, json["path"] != nil else { throw BrowserControlStateError.malformed }
        if let tab = json["tabId"], !tab.isNull { _ = try integer(tab) }
        _ = try optionalString(json["path"],maximum:4096)
        _ = try string(json["message"],maximum:2000)
        if let tracks = json["tracks"] { _ = try integer(tracks) }
        if let stopping = json["stopping"], stopping.bool == nil { throw BrowserControlStateError.malformed }
        let entries: [JSON]
        if let sessions = json["sessions"], !sessions.isNull {
            guard let list = sessions.array, list.count <= 100 else { throw BrowserControlStateError.malformed }; entries = list
        } else { entries = recording ? [json] : [] }
        var found = Set<Int>()
        return try entries.compactMap { value -> BrowserCaptureStatus? in
            guard value["tabId"] != nil, value["path"] != nil, let recording = value["recording"]?.bool else { throw BrowserControlStateError.malformed }
            let stopping = try value["stopping"].map { item -> Bool in guard let flag = item.bool else { throw BrowserControlStateError.malformed }; return flag } ?? false
            let capture = try value["captureId"].flatMap { $0.isNull ? nil : try identity($0) }
            _ = try string(value["message"],maximum:2000)
            let path = try optionalString(value["path"],maximum:4096)
            let tracks = try value["tracks"].map { try integer($0) } ?? 0
            // v1 permits an unknown tab. Such a status is advisory, not an
            // actionable meeting key; inactive entries cannot reserve a tab.
            guard value["tabId"]?.isNull != true else { return nil }
            let tab = try integer(value["tabId"])
            guard found.insert(tab).inserted else { throw BrowserControlStateError.malformed }
            guard recording || stopping || includeInactive else { return nil }
            var status = BrowserCaptureStatus(key:.init(peer:peer,tabID:tab),captureID:capture,path:path,recording:recording,stopping:stopping,tracks:tracks,
                         pageState:try page(value["pageState"],enabled:pageState))
            // Optional D52 fields; an older extension omits them.
            status.callGeneration = try generation(value["callGeneration"])
            status.documentGeneration = try generation(value["documentGeneration"])
            status.mode = try optionalString(value["mode"],maximum:32)
            if let raw = value["failedSources"], !raw.isNull {
                guard let list = raw.array, list.count <= 4096 else { throw BrowserControlStateError.malformed }
                status.failedSources = try list.map { try identity($0) }
                guard Set(status.failedSources).count == status.failedSources.count else { throw BrowserControlStateError.malformed }
            }
            return status
        }
    }
}
