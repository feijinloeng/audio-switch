import SwiftUI

enum MotionCurve: Equatable {
    case easeOut
    case easeInOut
}

struct MotionSpec: Equatable {
    let duration: Double
    let curve: MotionCurve

    var animation: SwiftUI.Animation {
        switch curve {
        case .easeOut: return .easeOut(duration: duration)
        case .easeInOut: return .easeInOut(duration: duration)
        }
    }
}

enum DesignTokens {

    // MARK: - Colors

    enum Colors {
        static let textSecondary: Color = .secondary
        static let textTertiary = Color(nsColor: .tertiaryLabelColor)

        static let mutedIndicator = Color(nsColor: .systemRed).opacity(0.85)
        static let sliderFill: Color = .accentColor
    }

    // MARK: - Typography

    enum Typography {
        static let rowName = Font.system(size: 13, weight: .regular)
        static let percentage = Font.system(size: 11, weight: .medium, design: .monospaced)
        static let caption = Font.system(size: 10, weight: .regular)
    }

    // MARK: - Spacing

    enum Spacing {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 6
        static let md: CGFloat = 12
        static let xl: CGFloat = 20
    }

    // MARK: - Dimensions

    enum Dimensions {
        static let iconSize: CGFloat = 22
        static let rowContentHeight: CGFloat = 28
        static let appNameControlWidth: CGFloat = 130
        static let sliderWidth: CGFloat = 140
        static let panoramaDetailSliderWidth: CGFloat = 240
        static let muteButtonWidth: CGFloat = 24
        static let percentageWidth: CGFloat = 40
    }

    // MARK: - Animation

    enum Animation {
        static let press = MotionSpec(duration: 0.08, curve: .easeOut)
        static let hover = MotionSpec(duration: 0.12, curve: .easeOut)
        static let state = MotionSpec(duration: 0.16, curve: .easeOut)
        static let reveal = MotionSpec(duration: 0.20, curve: .easeOut)
        static let drawer = MotionSpec(duration: 0.26, curve: .easeOut)
        static let resize = MotionSpec(duration: 0.26, curve: .easeOut)
    }
}
