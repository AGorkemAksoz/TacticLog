import SwiftUI

/// Circular team badge showing the team's short code (or logo when supplied).
/// The same visual style is reused for player shirt-number markers later.
struct TLTeamBadge: View {
    var code: String
    var logoURL: URL?
    var size: CGFloat = 36

    var body: some View {
        ZStack {
            Circle()
                .fill(TLColor.secondarySurface)
            Circle()
                .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
            if let logoURL {
                AsyncImage(url: logoURL) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    codeText
                }
                .padding(size * 0.18)
                .clipShape(Circle())
            } else {
                codeText
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var codeText: some View {
        Text(code)
            .font(.inter(size <= 28 ? 9 : 11, .semibold))
            .foregroundStyle(TLColor.textPrimary)
            .minimumScaleFactor(0.6)
            .lineLimit(1)
            .padding(.horizontal, 2)
    }
}
