import Foundation
import Testing
@testable import ClipNestCore

@Suite("Pending broadcast queue")
struct PendingBroadcastQueueTests {
    private func withQueue(_ body: (PendingBroadcastQueue) throws -> Void) throws {
        let suite = "clipnest-pending-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(PendingBroadcastQueue(defaults: defaults))
    }

    @Test("Returns queued items oldest first until they are removed")
    func keepsOrderAndRemoves() throws {
        try withQueue { queue in
            let (first, second) = (UUID(), UUID())
            let now = Date()
            queue.enqueue(second, now: now)
            queue.enqueue(first, now: now.addingTimeInterval(-60))
            #expect(queue.pendingIDs(now: now) == [first, second])

            queue.remove(first)
            #expect(queue.pendingIDs(now: now) == [second])
        }
    }

    @Test("Drops expired entries and caps the backlog at the newest items")
    func expiresAndCaps() throws {
        try withQueue { queue in
            let now = Date()
            queue.enqueue(UUID(), now: now.addingTimeInterval(-PendingBroadcastQueue.lifetime - 1))
            #expect(queue.pendingIDs(now: now).isEmpty)

            let ids = (0..<PendingBroadcastQueue.maxEntries + 5).map { _ in UUID() }
            for (offset, id) in ids.enumerated() {
                queue.enqueue(id, now: now.addingTimeInterval(Double(offset)))
            }
            #expect(queue.pendingIDs(now: now) == Array(ids.suffix(PendingBroadcastQueue.maxEntries)))
        }
    }
}
