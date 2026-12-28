import SwiftUI

/// Typography scale built on the bundled Inter typeface.
/// Falls back to the system font automatically when Inter is unavailable.
enum TLFont {
    static let display = Font.inter(28, .bold)
    static let title = Font.inter(20, .bold)
    static let headline = Font.inter(17, .semibold)
    static let body = Font.inter(15, .regular)
    static let bodyMedium = Font.inter(15, .medium)
    static let bodySemiBold = Font.inter(15, .semibold)
    static let caption = Font.inter(13, .regular)
    static let captionMedium = Font.inter(13, .medium)
    static let label = Font.inter(11, .medium)
    static let score = Font.inter(24, .bold)
}
