import Foundation

struct RouteBindingControls: Equatable, Sendable {
    let gain: Float
    let muted: Bool

    init(gain: Float, muted: Bool) {
        self.gain = gain.isFinite ? min(max(gain, 0), 1) : 1
        self.muted = muted
    }
}

struct DefaultOutputSelection: Equatable, Sendable {
    let deviceUID: String?
    let defaultSelectionGeneration: UInt64
    let deviceGeneration: UInt64?

    init(deviceUID: String?, generation: UInt64, deviceGeneration: UInt64? = nil) {
        self.deviceUID = deviceUID
        defaultSelectionGeneration = generation
        self.deviceGeneration = deviceGeneration
    }
}

enum RouteOperation: Equatable, Sendable {
    case nativePassThrough(DefaultOutputSelection)
    case managed(DesiredRoute)
}

func operation(
    desired: DesiredRoute,
    defaultSelection: DefaultOutputSelection
) -> RouteOperation {
    if desired == .followSystemDefault {
        return .nativePassThrough(defaultSelection)
    }
    return .managed(desired)
}

enum RouteFailure: Equatable, Sendable {
    case captureControlLost
    case capturePermissionDenied
    case deviceUnavailable(uid: String)
    case deviceNotReady(uid: String)
    case audioServiceRestarted
    case routePreparationFailed
}

enum OutputBinding: Equatable, Sendable {
    case nativeDefault(deviceUID: String?)
    case managed(deviceUID: String)
    case none
}

enum RouteHealth: Equatable, Sendable {
    case active
    case recovering(reason: RouteFailure)
    case degraded(reason: RouteFailure)
    case failed(reason: RouteFailure)
}

struct EffectiveRoute: Equatable, Sendable {
    let binding: OutputBinding
    let health: RouteHealth
}
