import AppKit
import Foundation

@Observable
@MainActor
final class AudioPermissionManager {
    enum PermissionStatus: Equatable {
        case authorized
        case denied
        case notDetermined
    }

    private let openSystemSettings: @MainActor () -> Void
    private(set) var status: PermissionStatus
    var showsAuthorizationGuidance = false

    init(
        openSystemSettings: @escaping @MainActor () -> Void = AudioPermissionManager.openSystemAudioRecordingSettings
    ) {
        self.openSystemSettings = openSystemSettings
        status = .notDetermined
    }

    /// Explicit remote-triggered recovery probe: clear a stale `.denied`
    /// result back to `.notDetermined`; the next real route attempt performs
    /// the actual Process Tap probe.
    @discardableResult
    func resetDeniedForProbe() -> PermissionStatus {
        if status == .denied {
            status = .notDetermined
        }
        return status
    }

    /// A route request is an explicit permission probe. macOS has no public
    /// status preflight, so retry Process Tap creation and let its result
    /// refresh a stale denial after the user changed System Settings directly.
    @discardableResult
    func requestPermissionIfNeeded() async -> Bool {
        showsAuthorizationGuidance = false
        if status == .denied { status = .notDetermined }
        return true
    }

    /// A successfully created Process Tap is direct evidence that the current
    /// process has access. It is not persisted; later checks still reflect a
    /// user revoking access in System Settings.
    func markAuthorized() {
        status = .authorized
    }

    /// The tap creation path reports a failed authorization through a failed
    /// route. Defer recovery guidance until the next user request, rather than
    /// stacking it on top of macOS's own denial dialog.
    func recordCaptureFailure() {
        status = .denied
        showsAuthorizationGuidance = true
    }

    /// Only an explicit TAP authorization denial changes permission state.
    /// Cancellation and ordinary prepare failures keep the last confirmed state
    /// so a transient device error can never lock out subsequent routes.
    func recordRouteFailure(_ failure: RouteFailure) {
        guard failure == .capturePermissionDenied else { return }
        recordCaptureFailure()
    }

    func openSystemAudioRecordingSettings() {
        showsAuthorizationGuidance = false
        // A return from System Settings has no public audio-only status API.
        // Permit the next explicit route request to retry Process Tap creation.
        status = .notDetermined
        openSystemSettings()
    }

    private static func openSystemAudioRecordingSettings() {
        guard let settingsURL = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else { return }
        NSWorkspace.shared.open(settingsURL)
    }
}
