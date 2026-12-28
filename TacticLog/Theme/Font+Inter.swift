import SwiftUI

enum InterFont: String {
    case regular = "Inter-Regular"
    case medium = "Inter-Medium"
    case semibold = "Inter-SemiBold"
    case bold = "Inter-Bold"
}

extension Font {
    static func inter(_ size: CGFloat, _ weight: InterFont = .regular) -> Font {
        .custom(weight.rawValue, size: size)
    }
}
