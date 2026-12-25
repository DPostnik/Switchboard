import AppCore

/// What `WorkspaceModel.deliver` knows about one message when it returns.
enum DeliveryOutcome: Equatable {
    /// The engine confirmed the message with a turn ID.
    case accepted
    /// The message waits in the persisted queue; the app sends it itself.
    case queued
    /// Nothing was sent, and nothing will be.
    case rejected
    /// The engine may have the message. Never send it again without checking.
    case unknown

    /// The outcome of a failed `AgentClient.send`. Only a definite "not sent" counts as rejected.
    init(sendFailure error: any Error) {
        let failure = error as? AgentOperationFailure
        self = failure?.rejection != nil || failure?.failure?.delivery == .notSent ? .rejected : .unknown
    }

    /// The engine or the app's queue has the message; sending it again would duplicate it.
    var isAcceptedOrQueued: Bool { self == .accepted || self == .queued }
}
