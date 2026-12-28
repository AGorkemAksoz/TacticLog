import SwiftUI

/// Custom three-segment pill selector used for status filters
/// (Upcoming / Live / Finished) and journal filters (All / In Progress / Completed).
struct TLSegmentedPicker<Option: Hashable>: View {
    var options: [Option]
    var title: (Option) -> String
    @Binding var selection: Option

    var body: some View {
        HStack(spacing: TLSpacing.xxs) {
            ForEach(options, id: \.self) { option in
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(TLFont.captionMedium)
                        .foregroundStyle(selection == option ? TLColor.onPrimary : TLColor.textSecondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(selection == option ? TLColor.primary : Color.clear)
                        .clipShape(Capsule())
                }
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(TLSpacing.xxs)
        .background(TLColor.secondarySurface)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth))
    }
}

/// Text-only segmented tabs used inside the Match Room (Overview / Tactics / Timeline).
struct TLTabSwitcher<Option: Hashable>: View {
    var options: [Option]
    var title: (Option) -> String
    @Binding var selection: Option

    var body: some View {
        HStack(spacing: TLSpacing.xxs) {
            ForEach(options, id: \.self) { option in
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(TLFont.captionMedium)
                        .foregroundStyle(selection == option ? TLColor.primary : TLColor.textSecondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(selection == option ? TLColor.primarySubtle : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TLShape.badge, style: .continuous)
                                .strokeBorder(
                                    selection == option ? TLColor.primary : .clear,
                                    lineWidth: TLShape.borderWidth
                                )
                        )
                }
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(TLSpacing.xxs)
        .background(TLColor.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: TLShape.button, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: TLShape.button, style: .continuous)
                .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
        )
    }
}
