import Foundation

/// The rules for a message in a ChatGPT desktop chat's queue: when to nudge ChatGPT, when to take the
/// message back and when to look again (D37, D39). Pure; the Engine asks after every scan.
enum DesktopQueuePolicy {
    /// ChatGPT picks messages up for a loaded chat within 10 s; after this the chat isn't loaded (S7, S8).
    static let wakeAfter: TimeInterval = 20
    static let withdrawAfter: TimeInterval = 120
    /// ChatGPT starts the turn before it removes the item, so a removal is only final once a scan this much
    /// later still shows no turn of ours.
    static let withdrawSettle: TimeInterval = 10
    /// How long the removal may take before the continue counts as unconfirmed.
    static let withdrawGrace: TimeInterval = 30
    /// The pace of looking for the owner's activity while the message is in the queue.
    static let watchInterval: TimeInterval = 10
    /// A turn without a sign of life for this long no longer counts as running (Codex may have been killed).
    static let runningMaxSilence: TimeInterval = 30 * 60
    /// After an add that changed nothing, the wait before each further try; then the stop is given up.
    static let retryDelays: [TimeInterval] = [30, 120]
    /// A countdown that starts over this soon after the last one is the same to the owner…
    static let countdownRepeat: TimeInterval = 120
    /// …but for no longer than this, or a message could go out long after the only notification.
    static let countdownSilence: TimeInterval = 600
    /// How long ChatGPT must be gone before its queue is forgotten; an update replaces it within minutes.
    static let forgetAfterUninstall: TimeInterval = 3600

    /// Why `pending` should leave the queue now; nil to leave it there. `stopTurn` is the stop it was sent
    /// for. `session` is nil when the chat is unknown. `gate` is a fresh `ordinaryUsageAllowed`, else nil.
    /// `isHealthy`: the limits are still reported in a way the app understands.
    static func withdrawal(
        of pending: PendingDelivery, session: SessionState?, stopTurn: String?, gate: Bool?, isHealthy: Bool,
        appIsRunning: Bool, settings: Settings, now: Date
    ) -> WithdrawReason? {
        if let session, session.rolloutStatus == .read, hasMovedOn(session, from: stopTurn) { return .ownerActed }
        if settings.desktopMode != .automatic || (!settings.autoContinue && pending.isManual != true) { return .modeChanged }
        if !isHealthy { return .readOnly }
        if gate == false { return .limitClosed }
        if !appIsRunning { return .appClosed }
        return now.timeIntervalSince(pending.sentAt) >= withdrawAfter ? .notPickedUp : nil
    }

    /// The chat no longer rests on that stop. It may be our own turn that started: the rollout gets
    /// `task_started` before the message, so the client id settles it later.
    static func hasMovedOn(_ session: SessionState, from stopTurn: String?) -> Bool {
        guard case let .usageLimit(_, turn) = session.lastStop else { return true }
        return session.userActivityAfterStop || turn != stopTurn
    }

    static func isDueForWake(_ pending: PendingDelivery, now: Date) -> Bool {
        pending.mayBeQueued && pending.withdrawal == nil && pending.wokenAt == nil
            && (wakeAfter..<withdrawAfter).contains(now.timeIntervalSince(pending.sentAt))
    }

    /// The link makes ChatGPT send, so it takes what a send takes: a gate and a chat that were just looked at.
    static func mayWake(session: SessionState?, stopTurn: String?, gate: Bool?, isHealthy: Bool) -> Bool {
        guard gate == true, isHealthy, let session, session.rolloutStatus == .read else { return false }
        return !hasMovedOn(session, from: stopTurn)
    }

    /// Every look runs its own app-server, so a message that can't be taken back is asked about ever less
    /// often. It is never given up: a forgotten one could still be sent days later.
    static func isDueForLook(_ pending: PendingDelivery, lastLook: Date?, now: Date) -> Bool {
        guard let lastLook else { return true }
        let interval: TimeInterval
        switch now.timeIntervalSince(pending.sentAt) {
        case ..<600: interval = 5
        case ..<86_400: interval = 300
        default: interval = 3600
        }
        return now.timeIntervalSince(lastLook) >= interval
    }

    /// When the Engine should tick for `pending`; nil when its regular pace is enough.
    static func nextTick(for pending: PendingDelivery, now: Date) -> Date? {
        guard pending.mayBeQueued else { return nil }
        var dates: [Date] = []
        if let withdrawnAt = pending.withdrawnAt {
            dates = [withdrawSettle, Engine.confirmWindow].map(withdrawnAt.addingTimeInterval)
        } else if now.timeIntervalSince(pending.sentAt) < withdrawAfter + withdrawGrace {
            dates = [now.addingTimeInterval(watchInterval), pending.sentAt.addingTimeInterval(withdrawAfter)]
            if pending.wokenAt == nil { dates.append(pending.sentAt.addingTimeInterval(wakeAfter)) }
        }
        return dates.filter { $0 > now }.min()
    }
}

extension PendingDelivery {
    var isDesktop: Bool { host == .desktop }

    /// Until the queue or the rollout says otherwise, ChatGPT could still send this message.
    var mayBeQueued: Bool { isDesktop && leftQueueAt == nil }

    var canBeWithdrawn: Bool { mayBeQueued && withdrawal == nil }

    /// Also while it is taken back only for now: a cancel then keeps it from being sent again.
    var canBeCancelled: Bool { mayBeQueued && withdrawal.map(\.resumesLater) ?? true }

    /// When the continue counts as unconfirmed; nil while its removal from the queue is being settled.
    var unconfirmedAfter: Date? {
        guard isDesktop else { return sentAt.addingTimeInterval(Engine.confirmWindow) }
        if let leftQueueAt { return leftQueueAt.addingTimeInterval(Engine.confirmWindow) }
        if withdrawnAt != nil { return nil }
        return sentAt.addingTimeInterval(DesktopQueuePolicy.withdrawAfter + DesktopQueuePolicy.withdrawGrace)
    }

    func isUnconfirmed(now: Date) -> Bool { unconfirmedAfter.map { now > $0 } ?? false }
}
