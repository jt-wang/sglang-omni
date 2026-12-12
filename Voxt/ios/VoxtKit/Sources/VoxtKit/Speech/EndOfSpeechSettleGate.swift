import Foundation

/// Controls post-`endAudio()` fast settling for Apple on-device speech recognition.
///
/// Key invariant: the settle timer NEVER runs while the user is still speaking
/// (`finishing == false`), so a mid-sentence pause longer than `delay` followed by
/// more speech never truncates or loses words. Once `beginFinishing` is called
/// after the user stops recording, unchanged partial text settles after `delay`,
/// resetting the timer whenever a newer partial arrives.
final class EndOfSpeechSettleGate: @unchecked Sendable {
    private let delay: Duration
    private let lock = NSLock()
    private var finishing = false
    private var task: Task<Void, Never>?

    init(delay: Duration) {
        self.delay = delay
    }

    func reset() {
        let old: Task<Void, Never>? = lock.withLock {
            finishing = false
            let t = task
            task = nil
            return t
        }
        old?.cancel()
    }

    func cancel() {
        reset()
    }

    func beginFinishing(hasPartial: Bool, onSettle: @escaping @Sendable () -> Void) {
        let old: Task<Void, Never>? = lock.withLock {
            finishing = true
            guard hasPartial else { return nil }
            let prev = task
            task = makeTimer(onSettle: onSettle)
            return prev
        }
        old?.cancel()
    }

    func recordPartial(onSettle: @escaping @Sendable () -> Void) {
        let old: Task<Void, Never>? = lock.withLock {
            guard finishing else { return nil }
            let prev = task
            task = makeTimer(onSettle: onSettle)
            return prev
        }
        old?.cancel()
    }

    private func makeTimer(onSettle: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        let delay = self.delay
        return Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let shouldFire: Bool = self?.lock.withLock { self?.finishing == true } ?? false
            if shouldFire {
                onSettle()
            }
        }
    }
}
