import SwiftUI

/// Section header with an accent-colored icon, title and optional trailing view.
struct TLSectionHeader<Trailing: View>: View {
    var title: String
    var systemImage: String
    var iconColor: Color = TLColor.primary
    @ViewBuilder var trailing: Trailing

    init(
        title: String,
        systemImage: String,
        iconColor: Color = TLColor.primary,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.systemImage = systemImage
        self.iconColor = iconColor
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(iconColor)
            Text(title)
                .font(TLFont.headline)
                .foregroundStyle(TLColor.textPrimary)
            Spacer(minLength: TLSpacing.xs)
            trailing
        }
    }
}

/// Small muted caption used as trailing text in section headers.
struct TLSectionCaption: View {
    var text: String

    var body: some View {
        Text(text)
            .font(TLFont.caption)
            .foregroundStyle(TLColor.textSecondary)
    }
}

/// Uppercase group label such as "Football Preferences" in Profile.
struct TLGroupLabel: View {
    var text: String

    var body: some View {
        Text(text)
            .font(TLFont.label)
            .foregroundStyle(TLColor.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
