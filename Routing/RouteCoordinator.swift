import Foundation

/// The sole control-plane state machine for route requests. It deliberately
/// has no Core Audio resource ownership: production prepare/commit work will
/// arrive through the approved topology-P backend in a later phase.
actor RouteCoordinator {
    private struct RequestInput: Sendable {
        let desired: DesiredRoute
        let defaultSelection: DefaultOutputSelection
    }

    private var sessions: [AppIdentity: AppIdentityRouteSession] = [:]
    private var latestInputs: [AppIdentity: RequestInput] = [:]
    private var halEpoch: UInt64

    init(initialHALEpoch: UInt64 = 0) {
        halEpoch = initialHALEpoch
    }

    func request(
        identity: AppIdentity,
        desired: DesiredRoute,
        defaultSelection: DefaultOutputSelection
    ) -> RouteSessionState {
        let session = session(for: identity)
        latestInputs[identity] = RequestInput(
            desired: desired,
            defaultSelection: defaultSelection
        )
        return session.begin(
            desired: desired,
            defaultSelection: defaultSelection
        )
    }

    func resolveAuthorization(
        identity: AppIdentity,
        requestID: UUID,
        allowed: Bool
    ) -> RouteSessionState {
        guard let session = sessions[identity] else {
            return .idle(committed: nil)
        }
        guard session.state.requestID == requestID else { return session.state }
        let updated = allowed ? session.authorizationGranted() : session.authorizationDenied()
        if !allowed, updated.phase == .failed {
            latestInputs.removeValue(forKey: identity)
        }
        return updated
    }

    /// Returns false for stale async completions or for a completion that has
    /// not reached the expected control-plane phase.
    func commit(
        identity: AppIdentity,
        requestID: UUID,
        halEpoch: UInt64,
        defaultSelection: DefaultOutputSelection?,
        effectiveByInstance: [AppInstanceID: EffectiveRoute]
    ) -> Bool {
        guard let session = sessions[identity] else { return false }
        guard halEpoch == self.halEpoch,
              session.state.requestID == requestID,
              session.state.phase == .preflighting || session.state.phase == .preparingNative else {
            return false
        }
        _ = session.commit(
            effectiveByInstance: effectiveByInstance,
            defaultSelection: defaultSelection
        )
        return true
    }

    /// Marks an in-flight request failed so early exits never leave a session
    /// stuck in `.authorizing`, `.preflighting`, or `.preparingNative`.
    func failRequest(
        identity: AppIdentity,
        requestID: UUID,
        failure: RouteFailure
    ) {
        guard let session = sessions[identity],
              session.state.requestID == requestID else {
            return
        }
        _ = session.fail(failure)
        latestInputs.removeValue(forKey: identity)
    }

    /// Releases the bookkeeping for an identity whose managed route is fully
    /// torn down. A later route request recreates the session from the
    /// durable store, so nothing user-visible depends on the cached entry.
    func forget(_ identity: AppIdentity) {
        sessions.removeValue(forKey: identity)
        latestInputs.removeValue(forKey: identity)
    }

    func handleServiceRestart(newHALEpoch: UInt64) {
        guard newHALEpoch > halEpoch else { return }
        halEpoch = newHALEpoch
        for (identity, session) in sessions {
            guard let input = latestInputs[identity] else {
                _ = session.fail(.audioServiceRestarted)
                continue
            }
            switch operation(
                desired: input.desired,
                defaultSelection: input.defaultSelection
            ) {
            case .nativePassThrough:
                switch session.state.phase {
                case .active, .authorizing, .preflighting, .preparingNative:
                    _ = session.begin(
                        desired: input.desired,
                        defaultSelection: input.defaultSelection
                    )
                case .idle, .failed:
                    break
                }
            case .managed:
                _ = session.fail(.captureControlLost)
                latestInputs.removeValue(forKey: identity)
            }
        }
    }

    private func session(for identity: AppIdentity) -> AppIdentityRouteSession {
        if let existing = sessions[identity] { return existing }
        let created = AppIdentityRouteSession(identity: identity)
        sessions[identity] = created
        return created
    }
}
