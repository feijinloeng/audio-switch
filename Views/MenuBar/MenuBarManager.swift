import AppKit
import SwiftUI
import os

enum PopoverPlacement {
    static func anchor(in bounds: CGRect) -> CGRect {
        bounds
    }
}

enum PopoverRepositionPolicy {
    static func shouldReposition(from oldSize: CGSize, to newSize: CGSize) -> Bool {
        abs(oldSize.width - newSize.width) > 1
    }
}

enum PopoverDismissalPolicy {
    static func shouldDismiss(
        capturedPresentationGeneration: UInt64,
        currentPresentationGeneration: UInt64
    ) -> Bool {
        capturedPresentationGeneration == currentPresentationGeneration
    }
}

enum MenuBarLifecyclePolicy {
    static func shouldStart(hasStatusItem: Bool, hasPopover: Bool) -> Bool {
        !hasStatusItem && !hasPopover
    }
}

@MainActor
enum PopoverActivation {
    static func focus(_ window: NSWindow?) {
        NSApp.activate()
        window?.makeKey()
    }
}

/// 把 SwiftUI 内容固定在弹窗顶部并水平居中：窗口高度变化时内容不会跟着上下跳，
/// 而是由窗口从上往下逐帧露出（下拉抽屉效果）。
@MainActor
private final class TopAlignedContainerView: NSView {
    private weak var hostedView: NSView?
    private var contentSize: CGSize = .zero

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    func install(_ view: NSView) {
        hostedView = view
        addSubview(view)
        updateHostedFrame()
    }

    func setContentSize(_ size: CGSize) {
        guard size != contentSize else { return }
        contentSize = size
        updateHostedFrame()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateHostedFrame()
    }

    override func layout() {
        super.layout()
        updateHostedFrame()
    }

    private func updateHostedFrame() {
        guard let hostedView, contentSize.width > 0, contentSize.height > 0 else { return }
        let x = (bounds.width - contentSize.width) / 2
        hostedView.frame = CGRect(x: x, y: 0, width: contentSize.width, height: contentSize.height)
    }
}

private struct TopAlignedPopoverContent: View {
    let content: MenuBarPopupView

    var body: some View {
        GeometryReader { proxy in
            content
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
    }
}

@MainActor
final class PopoverContainerViewController: NSViewController {
    private let hostingController: NSHostingController<TopAlignedPopoverContent>
    private let containerView = TopAlignedContainerView(frame: .zero)

    init(rootView: MenuBarPopupView) {
        hostingController = NSHostingController(
            rootView: TopAlignedPopoverContent(content: rootView)
        )
        // 尺寸只走 popover.contentSize，避免 SwiftUI 自动缩放窗口后箭头偏离中心。
        hostingController.sizingOptions = []
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        view = containerView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(hostingController)
        containerView.install(hostingController.view)
    }

    func updateContentSize(_ size: CGSize) {
        containerView.setContentSize(size)
    }

}

@MainActor
final class PopoverSizeAnimator {
    nonisolated(unsafe) private var timer: Timer?
    private var fromSize: CGSize = .zero
    private var toSize: CGSize = .zero
    private var startTime: CFTimeInterval = 0
    private var duration: TimeInterval = 0
    var onFrame: ((CGSize) -> Void)?
    var onFinish: (() -> Void)?

    var isRunning: Bool { timer != nil }
    var targetSize: CGSize { toSize }

    deinit {
        if let timer {
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                nonisolated(unsafe) let detachedTimer = timer
                DispatchQueue.main.async { detachedTimer.invalidate() }
            }
        }
    }

    func animate(from: CGSize, to: CGSize, duration: Double) {
        timer?.invalidate()
        fromSize = from
        toSize = to
        self.duration = max(0.001, duration)
        startTime = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard timer != nil else { return }
        let progress = min(1, max(0, (CACurrentMediaTime() - startTime) / duration))
        let eased = 1 - pow(1 - progress, 3)
        let size = CGSize(
            width: fromSize.width + (toSize.width - fromSize.width) * eased,
            height: fromSize.height + (toSize.height - fromSize.height) * eased
        )
        onFrame?(size)
        if progress >= 1 {
            cancel()
            onFinish?()
        }
    }
}

/// Manages the menu bar status item and popover.
@MainActor
final class MenuBarManager: NSObject {
    nonisolated(unsafe) private(set) var statusItem: NSStatusItem?
    private(set) var popover: NSPopover?
    nonisolated(unsafe) private var eventMonitor: Any?
    private let presentationGenerationLock = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var popoverContainer: PopoverContainerViewController?
    nonisolated(unsafe) private var sizeAnimator: PopoverSizeAnimator?
    private var displayedSize: CGSize = .zero
    private var lastMeasuredSize: CGSize = .zero
    private var pendingRepositionAfterResize = false
    private let navigation = PopoverNavigationState()
    private var sizeProxy: PopoverSizeProxy?
    let audioEngine: TopologyPAudioEngine

    init(audioEngine: TopologyPAudioEngine) {
        self.audioEngine = audioEngine
        super.init()
    }

    deinit {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let item = statusItem {
            if Thread.isMainThread {
                NSStatusBar.system.removeStatusItem(item)
            } else {
                nonisolated(unsafe) let detachedItem = item
                DispatchQueue.main.async {
                    NSStatusBar.system.removeStatusItem(detachedItem)
                }
            }
        }
    }

    func start() {
        guard MenuBarLifecyclePolicy.shouldStart(
            hasStatusItem: statusItem != nil,
            hasPopover: popover != nil
        ) else {
            return
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            updateIcon(button: button)
            button.action = #selector(togglePopover)
            button.target = self
        }
        statusItem = item

        let popover = NSPopover()
        let sizeProxy = PopoverSizeProxy()
        self.sizeProxy = sizeProxy
        popover.behavior = .applicationDefined
        popover.animates = false
        let container = PopoverContainerViewController(
            rootView: MenuBarPopupView(
                audioEngine: audioEngine,
                sizeProxy: sizeProxy,
                navigation: navigation
            )
        )
        popover.contentViewController = container
        self.popover = popover
        self.popoverContainer = container

        let animator = PopoverSizeAnimator()
        animator.onFrame = { [weak self] size in
            self?.applyFrameSize(size)
        }
        animator.onFinish = { [weak self] in
            self?.finishAnimatedResize()
        }
        self.sizeAnimator = animator

        sizeProxy.onContentSizeChanged = { [weak self] rawSize in
            self?.popoverContainer?.updateContentSize(rawSize)
        }
        sizeProxy.onSizeChanged = { [weak self] size, animated in
            self?.handleContentSize(size, animated: animated)
        }

        // 监听弹窗外部的点击事件
        let generationLock = presentationGenerationLock
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let clickLocation = NSEvent.mouseLocation
            let capturedPresentationGeneration = generationLock.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let button = self.statusItem?.button, let window = button.window {
                    let buttonFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
                    // 点击菜单栏图标交给按钮 action 切换开关，避免这里先关掉又被重新打开。
                    if buttonFrame.contains(clickLocation) { return }
                }
                self.closePopover(ifCurrentPresentationGeneration: capturedPresentationGeneration)
            }
        }
    }

    func stop() {
        sizeAnimator?.cancel()
        sizeAnimator = nil
        popover?.performClose(nil)
        sizeProxy?.onSizeChanged = nil
        sizeProxy?.onContentSizeChanged = nil
        sizeProxy = nil
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        popover = nil
        popoverContainer = nil
    }

    private func updateIcon(button: NSStatusBarButton) {
        button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "音频切换")
    }

    func closePopover() {
        guard let popover, popover.isShown else { return }
        sizeAnimator?.cancel()
        pendingRepositionAfterResize = false
        popover.performClose(nil)
        navigation.showsSettings = false
        audioEngine.endBluetoothOutputPrewarm()
    }

    private func closePopover(ifCurrentPresentationGeneration capturedPresentationGeneration: UInt64) {
        let current = presentationGenerationLock.withLock { $0 }
        guard PopoverDismissalPolicy.shouldDismiss(
            capturedPresentationGeneration: capturedPresentationGeneration,
            currentPresentationGeneration: current
        ) else {
            return
        }
        closePopover()
    }

    func showPopover() {
        guard let popover else { return }
        presentationGenerationLock.withLock { $0 &+= 1 }

        let target: CGSize
        if let fitted = measureFittedSize() {
            target = fitted
        } else if lastMeasuredSize.width > 0, lastMeasuredSize.height > 0 {
            target = lastMeasuredSize
        } else {
            let fallback = popoverContainer?.view.fittingSize ?? .zero
            guard fallback.width.isFinite, fallback.height.isFinite,
                  fallback.width > 0, fallback.height > 0 else { return }
            target = CGSize(width: ceil(fallback.width), height: ceil(fallback.height))
        }

        sizeAnimator?.cancel()
        pendingRepositionAfterResize = false

        // 先以 1pt 高度挂在菜单栏下方，再逐帧拉到完整高度：形成向下拉出的菜单动画。
        let startSize = CGSize(width: target.width, height: 1)
        displayedSize = startSize
        popoverContainer?.updateContentSize(target)
        popover.contentSize = NSSize(width: startSize.width, height: startSize.height)
        audioEngine.beginBluetoothOutputPrewarm()
        positionPopover()
        PopoverActivation.focus(popover.contentViewController?.view.window)
        sizeAnimator?.animate(
            from: startSize,
            to: target,
            duration: DesignTokens.Animation.resize.duration
        )
    }

    private func measureFittedSize() -> CGSize? {
        guard let sizeProxy else { return nil }
        popoverContainer?.view.layoutSubtreeIfNeeded()
        let fitted = sizeProxy.measuredContentSize
        guard fitted.width.isFinite, fitted.height.isFinite,
              fitted.width > 0, fitted.height > 0 else { return nil }
        return CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
    }

    private func handleContentSize(_ size: CGSize, animated: Bool) {
        let target = CGSize(width: ceil(size.width), height: ceil(size.height))
        lastMeasuredSize = target
        guard let popover, popover.isShown else { return }

        if animated {
            startAnimatedResize(to: target)
            return
        }
        if let animator = sizeAnimator, animator.isRunning {
            if sizesMatch(animator.targetSize, target) { return }
            startAnimatedResize(to: target)
            return
        }
        applySizeImmediately(target)
    }

    private func startAnimatedResize(to target: CGSize) {
        guard let popover, popover.isShown, let animator = sizeAnimator else { return }
        let from = displayedSize.width > 0 && displayedSize.height > 0
            ? displayedSize
            : popover.contentSize
        if PopoverRepositionPolicy.shouldReposition(from: from, to: target) {
            pendingRepositionAfterResize = true
        }
        popoverContainer?.updateContentSize(target)
        animator.animate(from: from, to: target, duration: DesignTokens.Animation.resize.duration)
    }

    private func applySizeImmediately(_ target: CGSize) {
        guard let popover else { return }
        sizeAnimator?.cancel()
        pendingRepositionAfterResize = false
        let oldSize = displayedSize.width > 0 && displayedSize.height > 0
            ? displayedSize
            : popover.contentSize
        applyFrameSize(target)
        if PopoverRepositionPolicy.shouldReposition(from: oldSize, to: target) {
            repositionShownPopover()
        }
    }

    private func applyFrameSize(_ size: CGSize) {
        guard let popover else { return }
        let rounded = CGSize(width: max(1, ceil(size.width)), height: max(1, ceil(size.height)))
        guard abs(displayedSize.width - rounded.width) > 0.01
            || abs(displayedSize.height - rounded.height) > 0.01
        else { return }
        displayedSize = rounded
        popover.contentSize = NSSize(width: rounded.width, height: rounded.height)
    }

    private func finishAnimatedResize() {
        guard pendingRepositionAfterResize else { return }
        pendingRepositionAfterResize = false
        repositionShownPopover()
    }

    private func sizesMatch(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width - rhs.width) <= 1 && abs(lhs.height - rhs.height) <= 1
    }

    private func repositionShownPopover() {
        guard let popover, popover.isShown else { return }
        // 内容尺寸变化后重新执行完整定位，让 AppKit 同时处理箭头方向与屏幕安全边界。
        positionPopover()
    }

    private func positionPopover() {
        guard let button = statusItem?.button, let popover else { return }
        popover.show(
            relativeTo: PopoverPlacement.anchor(in: button.bounds),
            of: button,
            preferredEdge: .minY
        )
    }

    @objc private func togglePopover() {
        guard let popover else { return }
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }
}
