// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import ZirmetoSummary

@Suite @MainActor struct TitleRefinementQueueTests {
    private let first = URL(fileURLWithPath: "/first")
    private let second = URL(fileURLWithPath: "/second")

    @Test func batchDrainsOnceInCompletionOrder() async {
        var calls: [URL] = []
        let queue = TitleRefinementQueue(attempt: { folder, _, _ in
            calls.append(folder)
            return .skipped
        }, refresh: { _ in })
        queue.enqueue(folder: first, id: UUID())
        queue.enqueue(folder: second, id: UUID())
        queue.enqueue(folder: first, id: UUID())
        #expect(!queue.isRunning)
        queue.setIdle(true)
        await queue.waitForCompletion()
        #expect(calls == [first, second])
    }

    @Test func trashDropsPreemptedHead() async {
        var refreshed: [URL] = []
        let queue = TitleRefinementQueue(attempt: { _, _, _ in
            .init(digest: Data([1]), changed: true)
        }, refresh: { refreshed.append($0) })
        queue.enqueue(folder: first, id: UUID())
        queue.enqueue(folder: second, id: UUID())
        queue.setIdle(true)
        queue.setIdle(false)
        let barrier = queue.cancel(folder: first)
        #expect(barrier != nil)
        await barrier?.value
        queue.setIdle(true)
        await queue.waitForCompletion()
        #expect(refreshed == [second])
    }

    @Test(arguments: [true, false])
    func preemptionResumesButUnrelatedTrashLeavesWorkerAlone(_ preempt: Bool) async {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var calls: [URL] = []
        var refreshed: [URL] = []
        let queue = TitleRefinementQueue(attempt: { folder, _, _ in
            calls.append(folder)
            if calls.count == 1 {
                started.continuation.finish()
                for await _ in release.stream {}
            }
            return .init(digest: Data([1]), changed: true)
        }, refresh: { refreshed.append($0) })
        queue.enqueue(folder: first, id: UUID())
        queue.enqueue(folder: second, id: UUID())
        queue.setIdle(true)
        for await _ in started.stream {}
        if preempt {
            queue.setIdle(false)
        } else {
            let cancelled = queue.cancel(folder: second)
            #expect(cancelled == nil)
        }
        release.continuation.finish()
        await queue.waitForCompletion()
        if preempt {
            #expect(refreshed.isEmpty)
            queue.setIdle(true)
            await queue.waitForCompletion()
            #expect(calls == [first, first, second])
            #expect(refreshed == [first, second])
        } else {
            #expect(calls == [first])
            #expect(refreshed == [first])
        }
    }
}
