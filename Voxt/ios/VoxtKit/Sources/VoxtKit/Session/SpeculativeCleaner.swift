import Foundation

/// Runs capped speculative LLM cleanups while the user speaks or right as they
/// tap Stop, then delegates reuse/patching decisions to desktop Go's shared
/// `internal/compose.ApplyHeadMatch` through `CoreService.headMatch(_:)`.
///
/// Hard guarantees:
/// - At most `maxSpeculativeCalls` (default 2) speculative LLM requests per dictation
///   so extra API spend on the user's own key is strictly bounded.
/// - Once `cancelAll()` is called, no further speculative LLM request can start.
final class SpeculativeCleaner: @unchecked Sendable {
    /// Maximum speculative LLM requests allowed during a single dictation.
    static let defaultMaxCalls = 2

    private struct Candidate {
        let rawText: String
        let task: Task<ProcessResult?, Never>
    }

    private let core: CoreService
    private let maxCalls: Int
    private let lock = NSLock()
    private var candidates: [Candidate] = []
    private var launchedCount = 0
    private var cancelled = false

    init(core: CoreService, maxCalls: Int = SpeculativeCleaner.defaultMaxCalls) {
        self.core = core
        self.maxCalls = max(0, maxCalls)
    }

    /// Number of speculative LLM requests launched for this dictation.
    var launchCount: Int {
        lock.withLock { launchedCount }
    }

    /// Starts a speculative cleanup for `text` unless cancelled, capped, or identical
    /// to an already-launched candidate.
    @discardableResult
    func speculate(text: String, request: ProcessRequest) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let core = self.core
        return lock.withLock {
            guard !cancelled else { return false }
            guard launchedCount < maxCalls else { return false }
            if candidates.contains(where: { $0.rawText == trimmed }) {
                return false
            }
            launchedCount += 1
            let task = Task<ProcessResult?, Never> {
                do {
                    let res = try await core.process(request)
                    guard !Task.isCancelled else { return nil }
                    return res
                } catch {
                    return nil
                }
            }
            candidates.append(Candidate(rawText: trimmed, task: task))
            return true
        }
    }

    /// Resolves a precomputed cleanup against `finalText` using the shared Go
    /// `headmatch` engine. Returns `nil` when no candidate matches (caller runs
    /// a normal LLM call).
    func resolve(finalText: String) async -> ProcessResult? {
        let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancelAll()
            return nil
        }
        let snapshot: [Candidate] = lock.withLock {
            guard !cancelled else { return [] }
            return Array(candidates.reversed())
        }
        guard !snapshot.isEmpty else { return nil }

        for candidate in snapshot {
            guard !Task.isCancelled else {
                cancelAll()
                return nil
            }
            guard let precomputed = await candidate.task.value else { continue }
            guard !Task.isCancelled else {
                cancelAll()
                return nil
            }
            guard precomputed.degraded != true else { continue }
            if let match = try? await core.headMatch(HeadMatchRequest(
                speculatedRaw: candidate.rawText,
                finalRaw: trimmed,
                speculatedAnswer: precomputed.text
            )), match.matched, let patched = match.text, !patched.isEmpty {
                cancelAll()
                var adapted = precomputed
                adapted.text = patched
                return adapted
            }
        }
        cancelAll()
        return nil
    }

    /// Cancels all in-flight speculative requests and permanently blocks new ones
    /// for this dictation.
    func cancelAll() {
        let pending: [Candidate] = lock.withLock {
            cancelled = true
            let all = candidates
            candidates = []
            return all
        }
        for c in pending {
            c.task.cancel()
        }
    }
}
