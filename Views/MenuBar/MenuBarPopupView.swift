import SwiftUI
import AppKit

struct EmptyStatePresentation {
    enum Action: Equatable {
        case openSystemSettings

        var title: String {
            switch self {
            case .openSystemSettings:
                "打开系统设置"
            }
        }
    }

    let symbolName: String
    let title: String
    let message: String
    let action: Action?

    init(permissionStatus: AudioPermissionManager.PermissionStatus) {
        if permissionStatus == .denied {
            symbolName = "lock.shield"
            title = "需要系统音频权限"
            message = "请在系统设置中允许“音频切换”访问系统音频，然后重新播放声音。"
            action = .openSystemSettings
        } else {
            symbolName = "music.note"
            title = "等待音频播放"
            message = "播放声音后自动显示应用"
            action = nil
        }
    }
}

/// 可观察的尺寸代理，让 SwiftUI 内容尺寸变化能更新 NSPopover。
struct PopoverSizePolicy {
    func contentSize(for measuredSize: CGSize) -> CGSize {
        CGSize(
            width: ceil(measuredSize.width),
            height: ceil(measuredSize.height)
        )
    }
}

@Observable
@MainActor
final class PopoverSizeProxy {
    private var policy = PopoverSizePolicy()
    private(set) var size: CGSize = .zero
    private(set) var measuredContentSize: CGSize = .zero
    var onSizeChanged: ((CGSize, Bool) -> Void)?
    /// 宿主视图尺寸用未取整的原始高度：NSHostingView(sizingOptions: []) 会把固定尺寸内容
    /// 在宿主高度内垂直居中，ceil 取整会让宿主高度每帧和动画高度差最多 1pt，整窗内容上下抖动。
    var onContentSizeChanged: ((CGSize) -> Void)?
    private var animatesNextChange = false
    private var animationRequestID = UUID()

    /// 标记下一次尺寸变化（如切换设置页）交给窗口层做自动伸缩动画；
    /// 连续的下拉抽屉高度已经是逐帧变化，不需要再叠加动画。
    func animateNextSizeChange() {
        animatesNextChange = true
        let requestID = UUID()
        animationRequestID = requestID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.animationRequestID == requestID else { return }
            self.animatesNextChange = false
        }
    }

    func update(measuredSize: CGSize) {
        guard measuredSize.width.isFinite, measuredSize.height.isFinite,
              measuredSize.width > 0, measuredSize.height > 0 else { return }
        if abs(measuredContentSize.width - measuredSize.width) > 0.01
            || abs(measuredContentSize.height - measuredSize.height) > 0.01 {
            measuredContentSize = measuredSize
            onContentSizeChanged?(measuredSize)
        }
        let newSize = policy.contentSize(for: measuredSize)
        guard abs(size.width - newSize.width) > 1 || abs(size.height - newSize.height) > 1 else {
            return
        }
        let shouldAnimate = animatesNextChange
        animatesNextChange = false
        size = newSize
        onSizeChanged?(size, shouldAnimate)
    }
}

@Observable
@MainActor
final class PopoverNavigationState {
    var showsSettings = false
}

/// 主菜单栏弹窗。
struct MenuBarPopupView: View {
    let audioEngine: TopologyPAudioEngine
    let sizeProxy: PopoverSizeProxy
    let navigation: PopoverNavigationState
    @State private var contentOpacity: Double = 1
    @State private var opacityTask: Task<Void, Never>?

    private var showsSettings: Bool { navigation.showsSettings }

    var body: some View {
        @Bindable var permission = audioEngine.permission

        VStack(spacing: 0) {
            topBar
            Divider()
            Group {
                if showsSettings {
                    SettingsRootView(audioEngine: audioEngine, isEmbedded: true)
                } else {
                    appListSection
                }
            }
            .opacity(contentOpacity)
        }
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            sizeProxy.update(measuredSize: size)
        }
        .onChange(of: audioEngine.displayableApps.map(\.id)) { _, _ in
            sizeProxy.animateNextSizeChange()
        }
        .alert("需要系统音频权限", isPresented: $permission.showsAuthorizationGuidance) {
            Button("打开系统设置") {
                permission.openSystemAudioRecordingSettings()
            }
            Button("稍后", role: .cancel) {}
        } message: {
            Text("要将应用声音发送到其他输出设备，请在 macOS 的“隐私与安全性 > 屏幕与系统音频录制”中允许“音频切换”。")
        }
        .fixedSize(horizontal: true, vertical: true)
    }

    // MARK: - 主页顶栏

    private var topBar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Button {
                toggleSettings()
            } label: {
                ZStack(alignment: .leading) {
                    Image(systemName: "gearshape")
                        .opacity(showsSettings ? 0 : 1)
                    Image(systemName: "chevron.backward")
                        .opacity(showsSettings ? 1 : 0)
                }
                .frame(width: 28, height: 22, alignment: .leading)
                .contentShape(Rectangle())
                .hoverHighlight(cornerRadius: 5, scale: 1.06)
                .animation(DesignTokens.Animation.state.animation, value: showsSettings)
            }
            .buttonStyle(.plain)
            .help(showsSettings ? "返回" : "打开设置")
            .accessibilityLabel(showsSettings ? "返回" : "打开设置")
            Spacer()
            quitButton
                .opacity(showsSettings ? 0 : 1)
                .allowsHitTesting(!showsSettings)
                .accessibilityHidden(showsSettings)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    private func toggleSettings() {
        opacityTask?.cancel()
        sizeProxy.animateNextSizeChange()
        navigation.showsSettings.toggle()
        contentOpacity = 0
        opacityTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(DesignTokens.Animation.reveal.animation) {
                contentOpacity = 1
            }
        }
    }

    // MARK: - App 列表

    private var appListSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if audioEngine.displayableApps.isEmpty {
                emptyState
            } else {
                VStack(spacing: 1) {
                    ForEach(audioEngine.displayableApps, id: \.id) { displayable in
                        switch displayable {
                        case .active(let app):
                            AppRowView(
                                app: app,
                                audioEngine: audioEngine
                            )
                        case .pinnedInactive(let info):
                            InactiveAppRowView(info: info, audioEngine: audioEngine)
                        }
                    }
                }
            }
        }
        .padding(.bottom, DesignTokens.Spacing.sm)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var emptyState: some View {
        let presentation = EmptyStatePresentation(permissionStatus: audioEngine.permission.status)

        return VStack(spacing: DesignTokens.Spacing.sm) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(0.07))
                    .frame(width: 48, height: 48)
                Image(systemName: presentation.symbolName)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Text(presentation.title)
                .font(.system(size: 14, weight: .semibold))

            Text(presentation.message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let action = presentation.action {
                Button(action.title) {
                    switch action {
                    case .openSystemSettings:
                        audioEngine.permission.openSystemAudioRecordingSettings()
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(width: 280)
        .frame(minHeight: 145)
        .padding(.vertical, DesignTokens.Spacing.md)
    }

    private var quitButton: some View {
        Button {
            NSApp.terminate(nil)
        } label: {
            Image(systemName: "power")
                .frame(width: 28, height: 22, alignment: .trailing)
                .contentShape(Rectangle())
                .hoverHighlight(cornerRadius: 5, scale: 1.06)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("退出音频切换")
        .accessibilityLabel("退出音频切换")
    }
}
