import SwiftUI

/// Elevated card container used for all list items and sections.
struct TLCard<Content: View>: View {
    var padding: CGFloat = TLSpacing.md
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TLColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: TLShape.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: TLShape.card, style: .continuous)
                    .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
            )
    }
}

/// Card with an amber accent border, used to highlight in-progress content.
struct TLHighlightCard<Content: View>: View {
    var padding: CGFloat = TLSpacing.md
    var accent: Color = TLColor.tertiary
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TLColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: TLShape.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: TLShape.card, style: .continuous)
                    .strokeBorder(accent, lineWidth: TLShape.borderWidth)
            )
    }
}

/// Inset card used for content nested inside a section card.
struct TLInnerCard<Content: View>: View {
    var padding: CGFloat = TLSpacing.sm
    var background: Color = TLColor.secondarySurface
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: TLShape.innerCard, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: TLShape.innerCard, style: .continuous)
                    .strokeBorder(TLColor.divider, lineWidth: TLShape.borderWidth)
            )
    }
}
