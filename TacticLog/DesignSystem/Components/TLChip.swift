import SwiftUI

/// Selectable filter pill (competition filters, tags, categories).
struct TLFilterChip: View {
    var title: String
    var isSelected: Bool
    var systemImage: String?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TLSpacing.xxs + 2) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .medium))
                }
                Text(title)
                    .font(TLFont.captionMedium)
            }
            .foregroundStyle(isSelected ? TLColor.primary : TLColor.textSecondary)
            .padding(.horizontal, TLSpacing.md)
            .frame(height: 34)
            .background(isSelected ? TLColor.primarySubtle : TLColor.secondarySurface)
            .clipShape(Capsule())
            .overlay(
                Capsule().strokeBorder(
                    isSelected ? TLColor.primary : TLColor.divider,
                    lineWidth: TLShape.borderWidth
                )
            )
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Static green tag/badge chip (e.g. "+ Add tag", "Pressing" label).
struct TLTagChip: View {
    var title: String
    var systemImage: String?
    var color: Color = TLColor.primary
    var background: Color = TLColor.primarySubtle

    var body: some View {
        HStack(spacing: TLSpacing.xxs) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
            }
            Text(title)
                .font(TLFont.label)
        }
        .foregroundStyle(color)
        .padding(.horizontal, TLSpacing.sm)
        .frame(height: 24)
        .background(background)
        .clipShape(Capsule())
    }
}
