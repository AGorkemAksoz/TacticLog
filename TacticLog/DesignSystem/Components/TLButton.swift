import SwiftUI

/// Full-width green primary action button with dark text.
struct TLPrimaryButton: View {
    var title: String
    var systemImage: String?
    var isEnabled = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TLSpacing.xs) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 15, weight: .semibold))
                }
                Text(title)
                    .font(TLFont.headline)
            }
            .foregroundStyle(TLColor.onPrimary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(isEnabled ? TLColor.primary : TLColor.primary.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: TLShape.button, style: .continuous))
        }
        .disabled(!isEnabled)
        .accessibilityLabel(title)
    }
}

/// Secondary pill button (outlined / dark surface).
struct TLSecondaryButton: View {
    var title: String
    var systemImage: String?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TLSpacing.xs) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 13, weight: .medium))
                }
                Text(title)
                    .font(TLFont.captionMedium)
            }
            .foregroundStyle(TLColor.textPrimary)
            .padding(.horizontal, TLSpacing.md)
            .frame(height: 36)
            .background(TLColor.secondarySurface)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth))
        }
    }
}

/// Compact green pill button used inside match cards.
struct TLInlinePrimaryButton: View {
    var title: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(TLFont.captionMedium)
                .foregroundStyle(TLColor.onPrimary)
                .padding(.horizontal, TLSpacing.md)
                .frame(height: 34)
                .background(TLColor.primary)
                .clipShape(Capsule())
        }
    }
}
