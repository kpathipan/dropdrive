import Foundation

/// App-wide cap on simultaneous work, shared by every active download. An owner
/// with nothing running is always admitted, so one huge folder cannot starve a
/// small file; anything beyond that waits, first come first served, for a slot.
actor TransferSlots {
    static let files = TransferSlots(limit: 5)
    /// Encoding saturates the CPU by itself, so this one makes no exceptions.
    static let conversions = TransferSlots(limit: 1, alwaysAdmitsFirst: false)

    private let limit: Int
    private let alwaysAdmitsFirst: Bool
    private var running: [UUID: Int] = [:]
    private var waiting: [(id: UUID, owner: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int, alwaysAdmitsFirst: Bool = true) {
        self.limit = limit
        self.alwaysAdmitsFirst = alwaysAdmitsFirst
    }

    nonisolated func run<T: Sendable>(owner: UUID, _ work: @Sendable () async throws -> T) async throws -> T {
        try await acquire(owner)
        do {
            let result = try await work()
            await release(owner)
            return result
        } catch {
            await release(owner)
            throw error
        }
    }

    private func admits(_ owner: UUID) -> Bool {
        (alwaysAdmitsFirst && running[owner] == nil) || running.values.reduce(0, +) < limit
    }

    private func acquire(_ owner: UUID) async throws {
        try Task.checkCancellation()
        if admits(owner) { running[owner, default: 0] += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting.append((id, owner, $0)) }
        } onCancel: {
            Task { await self.abandon(id) }
        }
    }

    private func abandon(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release(_ owner: UUID) {
        let left = running[owner, default: 1] - 1
        running[owner] = left > 0 ? left : nil
        while let index = waiting.firstIndex(where: { admits($0.owner) }) {
            let next = waiting.remove(at: index)
            running[next.owner, default: 0] += 1
            next.continuation.resume()
        }
    }
}
