import AppKit
import SwiftUI

enum SettingsWindowMetrics {
    static func maximumContentSize(
        visibleScreenSize: CGSize,
        windowChromeSize: CGSize
    ) -> CGSize {
        CGSize(
            width: max(320, visibleScreenSize.width - windowChromeSize.width - 48),
            height: max(240, visibleScreenSize.height - windowChromeSize.height - 48)
        )
    }
}

struct SettingsWindowMetricsReader: NSViewRepresentable {
    let onChange: (CGSize) -> Void

    func makeNSView(context: Context) -> MetricsView {
        let view = MetricsView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: MetricsView, context: Context) {
        nsView.onChange = onChange
    }

    final class MetricsView: NSView {
        var onChange: ((CGSize) -> Void)?
        nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []
        private var lastReportedSize: CGSize?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()

            guard let window else { return }
            let center = NotificationCenter.default
            observerTokens.append(
                center.addObserver(
                    forName: NSWindow.didChangeScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshMetrics() }
                }
            )
            observerTokens.append(
                center.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshMetrics() }
                }
            )
            refreshMetrics()
        }

        func refreshMetrics() {
            guard let maximumContentSize = currentMaximumContentSize(),
                  maximumContentSize != lastReportedSize else { return }
            lastReportedSize = maximumContentSize
            onChange?(maximumContentSize)
        }

        func currentMaximumContentSize() -> CGSize? {
            guard let window, let screen = window.screen else { return nil }
            let chromeSize = CGSize(
                width: max(0, window.frame.width - window.contentLayoutRect.width),
                height: max(0, window.frame.height - window.contentLayoutRect.height)
            )
            return SettingsWindowMetrics.maximumContentSize(
                visibleScreenSize: screen.visibleFrame.size,
                windowChromeSize: chromeSize
            )
        }

        private func removeObservers() {
            let center = NotificationCenter.default
            for token in observerTokens {
                center.removeObserver(token)
            }
            observerTokens.removeAll()
        }

        deinit {
            let center = NotificationCenter.default
            for token in observerTokens {
                center.removeObserver(token)
            }
        }
    }
}
