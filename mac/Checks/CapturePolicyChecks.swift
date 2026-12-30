@main
struct CapturePolicyChecks {
    @MainActor static func main() async throws {
        var policy = CapturePolicy()
        policy.wanted = true
        precondition(policy.shouldRun)
        policy.screensSleeping = true
        precondition(!policy.shouldRun)
        policy.systemSleeping = true
        policy.screensSleeping = false
        precondition(!policy.shouldRun)
        policy.systemSleeping = false
        precondition(policy.shouldRun)
        policy.wanted = false
        policy.screensSleeping = true
        policy.screensSleeping = false
        precondition(!policy.shouldRun)
        let now = ContinuousClock.now
        policy.screenNotification(asleep: true, at: now)
        precondition(!policy.canPoll(at: now))
        precondition(policy.canPoll(at: now + .seconds(6)))
        policy.screenNotification(asleep: false, at: now)
        precondition(policy.canPoll(at: now))
        precondition(!policy.shouldRun)

        let startup = CaptureStartup()
        var late: CheckedContinuation<Void, Never>?
        var ignored = false
        do {
            try await startup.run(timeout: .milliseconds(50)) {
                await withCheckedContinuation { late = $0 }
                ignored = Task.isCancelled
            }
            preconditionFailure("Stalled startup should time out")
        } catch CaptureStartup.Timeout.expired {}
        try await startup.run {
            late?.resume()
            await Task.yield()
        }
        precondition(ignored)
        do {
            try await startup.run { startup.cancel() }
            preconditionFailure("Sleep must cancel startup")
        } catch is CancellationError {}
        precondition(!CapturePolicy.stale([now], at: now))
        precondition(!CapturePolicy.stale([], at: now))
        precondition(CapturePolicy.stale([now, now - .seconds(60)], at: now))
    }
}
