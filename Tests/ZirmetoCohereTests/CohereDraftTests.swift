// SPDX-License-Identifier: GPL-3.0-or-later
import Testing

struct CohereDraftTests {
    typealias Replay = DraftReplay

    private func signal(_ frames: Int, quiet: Int = 0) -> [Float] {
        Array(repeating: 0.1, count: frames * 512) + Array(repeating: 0, count: quiet * 512)
    }

    private func ticks(_ inputs: [[Float]], demand: (Int, Int) -> Replay.Demand = { _, _ in .init() }) -> [Replay.Tick] {
        Replay.trace(inputs, probability: { _, frame in frame[0] == 0 ? 0 : 1 }, demand: demand)
    }

    private func fake(_ request: Replay.Request) -> Replay.Response {
        if request.draft {
            let text = request.range.count == 38_400 ? "One two" : "One too"
            return .init(text: text, wallMs: 480, cpuMs: 250)
        }
        return .init(text: "One two.", words: [.init(text: "One", startMs: 0, endMs: 500),
                                               .init(text: "two.", startMs: 500, endMs: 1_000)],
                     wallMs: 160, cpuMs: 100)
    }

    @Test func noCreditForAWordThatChangedAndCameBack() {
        let trace = ticks([signal(250)])
        let cold = Replay.run(trace, policy: .closed, decode: fake)
        let replay = Replay.run(trace, policy: .two, decode: fake)
        #expect(replay.closed == cold.closed)
        #expect(replay.attempted == 2)
        #expect(replay.revisions == 2)
        #expect(replay.firstUsefulMs == [2_880])
        #expect(replay.stableDelayMs == [2_380, 7_160])
        #expect(replay.cpuMs == 600)
        #expect(cold.cpuMs == 100)
    }

    @Test func guardedReplaySeesOtherTracksQuietRunBeforeTheClosedSpanIsReady() {
        // The second track closes on frame 81, six ticks into a 480 ms speculative call.
        let trace = ticks([signal(270), signal(62, quiet: 208)])
        let cold = Replay.run(trace, policy: .closed, decode: fake)
        let idle = Replay.run(trace, policy: .two, decode: fake)
        let guarded = Replay.run(trace, policy: .guarded, decode: fake)
        #expect(cold.closed == idle.closed)
        #expect(guarded.closed == cold.closed)
        #expect(guarded.closed.map { $0.request.id.track } == [1, 0])
        #expect(idle.extraWaitMs == 288)
        #expect(guarded.extraWaitMs == 0)
        #expect(guarded.attempted == 1)
        #expect(guarded.skipped >= 1)
    }

    @Test func simultaneousCloseWinsAndMissedTargetsNeverQueue() {
        let sameTick = ticks([signal(260), signal(56, quiet: 204)])
        let replay = Replay.run(sameTick, policy: .one, decode: fake)
        #expect(replay.attempted == 0)
        #expect(replay.extraWaitMs == 0)
        let simultaneous = ticks([signal(260), signal(260)])
        let busy = Replay.run(simultaneous, policy: .two, slowdown: 10, decode: fake)
        #expect(busy.attempted == 1)
        #expect(busy.skipped == 3)
        #expect(busy.closed == Replay.run(simultaneous, policy: .closed, decode: fake).closed)
        let noDemand: [Replay.Demand] = [.init(visible: false), .init(pressure: true), .init(behind: true), .init(muted: true)]
        for control in noDemand {
            let off = ticks([signal(260)]) { _, _ in control }
            #expect(Replay.run(off, policy: .two, decode: fake).attempted == 0)
        }
        let quietTarget = ticks([signal(72, quiet: 24)])
        #expect(Replay.run(quietTarget, policy: .two, decode: fake).attempted == 0)
    }

    @Test func budgetLearnsFromSlowCallsAndTheLongTurnGuardIsCausal() {
        let trace = ticks([signal(500)])
        let idle = Replay.run(trace, policy: .two, slowdown: 2, decode: fake)
        let bounded = Replay.run(trace, policy: .budgeted, slowdown: 2, decode: fake)
        #expect(idle.closed.count == 2)
        #expect(idle.closed == bounded.closed)
        #expect(idle.attempted == 2)
        #expect(bounded.attempted == 1)
        #expect(bounded.skipped == 1)
        let late = ticks([signal(443), signal(0, quiet: 340) + signal(103)])
        #expect(Replay.run(late, policy: .two, decode: fake).attempted == 3)
        #expect(Replay.run(late, policy: .guarded, decode: fake).attempted == 2)
    }

    @Test func stopAndInvalidationChargeAllTheWorkAndNeverPromoteDrafts() {
        let stop = ticks([signal(78)])
        let stopped = Replay.run(stop, policy: .one, decode: fake)
        #expect(stopped.discarded == 1)
        #expect(stopped.cpuMs == 350)
        #expect(stopped.extraWaitMs == 384)
        #expect(stopped.firstUsefulMs == [3_040])
        #expect(stopped.closed == Replay.run(stop, policy: .closed, decode: fake).closed)
        for change in [Replay.Demand(muted: true), .init(source: 1), .init(generation: 1), .init(visible: false)] {
            let trace = ticks([signal(240)]) { _, through in through < 40_960 ? .init() : change }
            let result = Replay.run(trace, policy: .two, decode: fake)
            let cold = Replay.run(trace, policy: .closed, decode: fake)
            #expect(result.discarded == 1)
            #expect(result.attempted == 1)
            #expect(result.closed == cold.closed)
            #expect(result.stableDelayMs == cold.stableDelayMs)
        }
    }
}
