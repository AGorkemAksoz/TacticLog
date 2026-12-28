import CoreGraphics

/// Consistent 8pt spacing system used across all screens.
enum TLSpacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let sm: CGFloat = 12
    static let md: CGFloat = 16
    static let lg: CGFloat = 24
    static let xl: CGFloat = 32
    static let xxl: CGFloat = 48
}

/// Corner radii and border widths from the design reference.
enum TLShape {
    static let card: CGFloat = 16
    static let innerCard: CGFloat = 12
    static let chip: CGFloat = 18
    static let button: CGFloat = 14
    static let badge: CGFloat = 10
    static let marker: CGFloat = 22
    static let borderWidth: CGFloat = 1
}
