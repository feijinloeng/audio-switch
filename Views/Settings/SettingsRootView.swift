import AppKit
import os
import SwiftUI
import UserNotifications

private let settingsLogger = Logger(subsystem: "io.github.feijinloeng.audioswitch", category: "Settings")

enum SettingsWindowSizePolicy {
    static func contentSize(for measuredSize: CGSize, maximumSize: CGSize) -> CGSize {
        CGSize(
            width: min(ceil(measuredSize.width), maximumSize.width),
            height: min(ceil(measuredSize.height), maximumSize.height)
        )
    }
}

struct AdaptiveSettingsLayout: Layout {
    let maximumSize: CGSize

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return SettingsWindowSizePolicy.contentSize(
            for: content.sizeThatFits(.unspecified),
            maximumSize: maximumSize
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let content = subviews.first else { return }
        content.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(bounds.size)
        )
    }
}

enum SettingsTypography {
    static let rowTitle = Font.system(size: 13, weight: .regular)
    static let secondary = Font.system(size: 11, weight: .regular)
    static let button = Font.system(size: 12, weight: .medium)
}

enum SettingsControlMetrics {
    static let buttonLabelWidth: CGFloat = 24
    static let buttonLabelHeight: CGFloat = 14
}

struct SettingsRootView: View {
    let audioEngine: TopologyPAudioEngine
    var isEmbedded = false
    @State private var startupLaunchError: String?
    @State private var requiresStartupApproval = false
    @State private var maximumContentSize = CGSize(width: 520, height: 520)

    var body: some View {
        @Bindable var settings = audioEngine.settingsManager
        let startupLaunchBinding = Binding<Bool>(
            get: { settings.appSettings.launchOnStartup },
            set: { updateStartupLaunch($0) }
        )

        AdaptiveSettingsLayout(maximumSize: maximumContentSize) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                SettingsControlRow("开机自启动") {
                    Toggle("开机自启动", isOn: startupLaunchBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                if requiresStartupApproval {
                    GridRow {
                        SecondarySettingsText("请在“系统设置 > 通用 > 登录项”中允许“音频切换”开机自启动。")
                            .gridCellColumns(2)
                    }
                }

                SettingsControlRow("设备断开通知") {
                    Toggle("设备断开通知", isOn: $settings.appSettings.showDeviceDisconnectAlerts)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .onChange(of: settings.appSettings.showDeviceDisconnectAlerts) { _, enabled in
                            guard enabled else { return }
                            requestDeviceDisconnectNotificationPermissionIfNeeded()
                        }
                }

                SettingsControlRow("蓝牙防暂停") {
                    Toggle("蓝牙防暂停", isOn: $settings.appSettings.enableBluetoothAVRCPGuard)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .onChange(of: settings.appSettings.enableBluetoothAVRCPGuard) { _, enabled in
                            audioEngine.setBluetoothAVRCPGuardEnabled(enabled)
                        }
                }

                GridRow {
                    SecondarySettingsText("避免其他应用暂停时静音蓝牙音箱（依赖系统媒体状态接口）。")
                        .gridCellColumns(2)
                }

                SettingsControlRow("隐私政策") {
                    SettingsActionButton("查看") {
                        if let url = URL(string: "https://github.com/feijinloeng/audio-switch/blob/main/PRIVACY.md") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }

                if let startupLaunchError {
                    GridRow {
                        Label(startupLaunchError, systemImage: "exclamationmark.triangle")
                            .font(SettingsTypography.secondary)
                            .foregroundStyle(.red)
                            .gridCellColumns(2)
                    }
                }

                if !combinedPersistenceErrors.isEmpty {
                    GridRow {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("设置未保存", systemImage: "exclamationmark.triangle.fill")
                                .font(SettingsTypography.rowTitle)
                                .foregroundStyle(.orange)
                            SecondarySettingsText("请检查磁盘空间或文件权限后重试。\(combinedPersistenceErrors.joined(separator: "；"))")
                            SettingsActionButton("重试") {
                                Task {
                                    await settings.flush()
                                    audioEngine.retryPanoramaGroupPersistence()
                                }
                            }
                        }
                        .gridCellColumns(2)
                    }
                }
            }
                    .modifier(SettingsContentPadding(isEmbedded: isEmbedded))
                    .fixedSize(horizontal: true, vertical: true)
                    .onAppear {
                        let actual = StartupLaunchManager.isEnabled
                        requiresStartupApproval = StartupLaunchManager.requiresApproval
                        if settings.appSettings.launchOnStartup != actual {
                            settings.appSettings.launchOnStartup = actual
                        }
                    }
                }
        .background {
            if !isEmbedded {
                SettingsWindowMetricsReader { size in
                    guard size != maximumContentSize else { return }
                    maximumContentSize = size
                }
            }
        }
        .background {
            if !isEmbedded {
                SettingsWindowTitle("设置")
            }
        }
    }

    private var combinedPersistenceErrors: [String] {
        [
            audioEngine.settingsManager.perAppPersistenceError,
            audioEngine.panoramaGroupPersistenceError,
        ].compactMap { $0 }
    }

    private func updateStartupLaunch(_ enabled: Bool) {
        do {
            try StartupLaunchManager.apply(enabled)
            startupLaunchError = nil
            requiresStartupApproval = StartupLaunchManager.requiresApproval
            audioEngine.settingsManager.appSettings.launchOnStartup = StartupLaunchManager.isEnabled
        } catch {
            requiresStartupApproval = StartupLaunchManager.requiresApproval
            audioEngine.settingsManager.appSettings.launchOnStartup = StartupLaunchManager.isEnabled
            startupLaunchError = "无法更新开机自启动设置：\(error.localizedDescription)"
        }
    }

    private func requestDeviceDisconnectNotificationPermissionIfNeeded() {
        Task {
            let center = UNUserNotificationCenter.current()
            let notificationSettings = await center.notificationSettings()
            guard notificationSettings.authorizationStatus == .notDetermined else { return }
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                settingsLogger.warning("Failed to request notification authorization: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

}

private struct SettingsContentPadding: ViewModifier {
    let isEmbedded: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEmbedded {
            content
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.xl)
        } else {
            content.scenePadding()
        }
    }
}

private struct SettingsControlRow<Control: View>: View {
    let title: String
    let control: Control

    init(_ title: String, @ViewBuilder control: () -> Control) {
        self.title = title
        self.control = control()
    }

    var body: some View {
        GridRow {
            Text(title)
                .font(SettingsTypography.rowTitle)
                .lineLimit(1)
            control
                .gridColumnAlignment(.trailing)
        }
    }
}

private struct SettingsActionButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
    }

    private var label: some View {
        Text(title)
            .font(SettingsTypography.button)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(
                width: SettingsControlMetrics.buttonLabelWidth,
                height: SettingsControlMetrics.buttonLabelHeight
            )
    }
}

private struct SecondarySettingsText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(SettingsTypography.secondary)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsWindowTitle: NSViewRepresentable {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    func makeNSView(context: Context) -> NSView {
        TitleView(title: title)
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.window?.title = title
    }

    private final class TitleView: NSView {
        let title: String

        init(title: String) {
            self.title = title
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.title = title
        }
    }
}
