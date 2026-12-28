import SwiftUI

/// Central color palette for TacticLog (dark-first design language).
/// Values come from the approved design reference: Primary #35D07F,
/// Secondary #141B24, Tertiary #F5B942, Background #0B0F14,
/// Elevated surface #1D2631, Text #FFFFFF / #929EAB, Divider #293440.
enum TLColor {
    static let primary = Color(hex: 0x35D07F)
    static let secondarySurface = Color(hex: 0x141B24)
    static let tertiary = Color(hex: 0xF5B942)
    static let background = Color(hex: 0x0B0F14)
    static let surface = Color(hex: 0x1D2631)
    static let textPrimary = Color(hex: 0xFFFFFF)
    static let textSecondary = Color(hex: 0x929EAB)
    static let divider = Color(hex: 0x293440)

    /// Dark text used on top of the green primary color (buttons, chips).
    static let onPrimary = Color(hex: 0x06130C)
    /// Dark text used on top of the amber tertiary color.
    static let onTertiary = Color(hex: 0x1A1204)

    // Derived semantic tints
    static let primarySubtle = primary.opacity(0.14)
    static let tertiarySubtle = tertiary.opacity(0.16)
    static let liveBadgeBackground = Color(hex: 0x0F2E1F)
    static let danger = Color(hex: 0xF06071)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}
