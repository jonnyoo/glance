// Presentation only. Never use distributed notifications to authorize an action.
nonisolated struct UnlockFeedback {
    enum State: Equatable {
        case notSubmitted, waiting, confirmed, unconfirmed
    }

    let unlockCountBeforeSubmission: Int
    let deadline: ContinuousClock.Instant
    let showsUI: Bool

    func state(submitted: Bool, unlockCount: Int, stillLocked: Bool, now: ContinuousClock.Instant) -> State {
        guard submitted else { return .notSubmitted }
        guard now < deadline else { return .unconfirmed }
        guard unlockCount > unlockCountBeforeSubmission, !stillLocked else { return .waiting }
        return .confirmed
    }
}
