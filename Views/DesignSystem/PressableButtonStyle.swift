import SwiftUI

/// 统一的按压动效：按下轻微缩小，松开弹回。用于设备方块、图标按钮等。
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(DesignTokens.Animation.press.animation, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
}

/// 统一的悬停反馈：轻微放大并浮现一层背景，移开鼠标后回落。
private struct HoverHighlightModifier: ViewModifier {
    let cornerRadius: CGFloat
    let hoverScale: CGFloat
    let hoverFill: Color
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isHovered ? hoverFill : Color.clear)
            )
            .scaleEffect(isHovered ? hoverScale : 1)
            .animation(DesignTokens.Animation.hover.animation, value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

extension View {
    func hoverHighlight(
        cornerRadius: CGFloat = 6,
        scale: CGFloat = 1,
        fill: Color = Color.primary.opacity(0.06)
    ) -> some View {
        modifier(
            HoverHighlightModifier(
                cornerRadius: cornerRadius,
                hoverScale: scale,
                hoverFill: fill
            )
        )
    }
}

/// 下拉展开容器：高度在 0 与内容自然高度之间逐帧插值，
/// 让 SwiftUI 内部布局和 NSPopover 窗口尺寸同步平滑变化。
struct CollapsibleSection<Content: View>: View {
    let isExpanded: Bool
    let animation: Animation
    let duration: TimeInterval
    private let content: Content
    @State private var contentHeight: CGFloat = 0
    @State private var hidesWidth = false

    init(
        isExpanded: Bool,
        animation: Animation = DesignTokens.Animation.drawer.animation,
        duration: TimeInterval = DesignTokens.Animation.drawer.duration,
        @ViewBuilder content: () -> Content
    ) {
        self.isExpanded = isExpanded
        self.animation = animation
        self.duration = duration
        self.content = content()
        _hidesWidth = State(initialValue: !isExpanded)
    }

    var body: some View {
        content
            .fixedSize(horizontal: hidesWidth, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                guard abs(contentHeight - height) > 0.25 else { return }
                contentHeight = height
            }
            .modifier(CollapsibleHeightModifier(height: isExpanded ? contentHeight : 0))
            // 收起后宽度归零：隐藏内容不再撑宽弹窗，再展开时恢复。
            .frame(width: hidesWidth ? 0 : nil, alignment: .leading)
            .clipped()
            .animation(animation, value: isExpanded)
            .allowsHitTesting(isExpanded)
            .accessibilityHidden(!isExpanded)
            .onChange(of: isExpanded) { _, expanded in
                if expanded { hidesWidth = false }
            }
            .task(id: isExpanded) {
                guard !isExpanded else { return }
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled else { return }
                hidesWidth = true
            }
    }
}

private struct CollapsibleHeightModifier: ViewModifier, Animatable {
    var height: CGFloat

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    func body(content: Content) -> some View {
        content
            .frame(height: max(0, height), alignment: .top)
            .clipped()
    }
}
