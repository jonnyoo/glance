// Run from the repository root:
// swiftc glance/UnlockFeedback.swift tools/unlock_feedback_selftest.swift -o /tmp/glance-feedback-test
// /tmp/glance-feedback-test
// No camera, credentials, system notifications or login session required.
@main
enum UnlockFeedbackSelfTest {
    static func main() {
        let now = ContinuousClock.now
        let deadline = now + .seconds(3)
        for showsUI in [false, true] {
            let attempt = UnlockFeedback(unlockCountBeforeSubmission: 4, deadline: deadline, showsUI: showsUI)
            func check(_ expected: UnlockFeedback.State, submitted: Bool = true, count: Int = 4,
                       locked: Bool = true, at time: ContinuousClock.Instant? = nil, line: UInt = #line) {
                let result = attempt.state(submitted: submitted, unlockCount: count, stillLocked: locked, now: time ?? now)
                precondition(result == expected, "Expected \(expected), got \(result)", line: line)
            }
            check(.notSubmitted, submitted: false)
            check(.notSubmitted, submitted: false, count: 5, locked: false)
            check(.waiting)
            check(.waiting, locked: false)              // Stale signal from an older lock
            check(.waiting, count: 5)                    // Notification alone is insufficient
            check(.confirmed, count: 5, locked: false)   // Also covers a signal during submission
            check(.unconfirmed, at: deadline)
            check(.unconfirmed, count: 5, locked: false, at: deadline + .seconds(1))
        }
        print("Unlock feedback tests passed")
    }
}
