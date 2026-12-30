import Foundation

// A transient failure or system sleep never changes the user's intent.
struct CapturePolicy {
    var wanted = false
    var systemSleeping = false
    var screensSleeping = false
    var awake: Bool { !systemSleeping && !screensSleeping }
    var shouldRun: Bool { wanted && awake }

    // Give CoreGraphics time to reflect sleep, but tolerate a missing wake notification.
    private var pollAfter = ContinuousClock.now
    mutating func screenNotification(asleep: Bool, at now: ContinuousClock.Instant = .now) {
        screensSleeping = asleep
        pollAfter = asleep ? now + .seconds(6) : now
    }

    func canPoll(at now: ContinuousClock.Instant = .now) -> Bool {
        !systemSleeping && now >= pollAfter
    }

    static func stale(_ heartbeats: [ContinuousClock.Instant], at now: ContinuousClock.Instant) -> Bool {
        heartbeats.contains { $0 + .seconds(45) < now }
    }
}

// A task group would wait indefinitely for an unresponsive ScreenCaptureKit call.
// Each attempt owns its completion channel, so a late callback cannot unlock a retry.
@MainActor final class CaptureStartup {
    enum Timeout: LocalizedError {
        case expired
        var errorDescription: String? { "Захват не запустился вовремя. Повторяю…" }
    }

    private var interrupt: ((Error) -> Void)?
    func cancel() { interrupt?(CancellationError()) }

    func run(timeout: Duration = .seconds(12), _ start: @escaping @MainActor () async throws -> Void) async throws {
        let (completion, result) = AsyncThrowingStream<Void, Error>.makeStream()
        let attempt = Task {
            do {
                try Task.checkCancellation()
                try await start()
                result.finish()
            } catch { result.finish(throwing: error) }
        }
        interrupt = { error in
            attempt.cancel()
            result.finish(throwing: error)
        }
        let timer = Task { [interrupt] in
            try await Task.sleep(for: timeout)
            interrupt?(Timeout.expired)
        }
        defer {
            timer.cancel()
            interrupt = nil
        }
        for try await _ in completion {}
    }
}
