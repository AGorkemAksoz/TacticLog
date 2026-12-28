import SwiftUI

/// Standard empty / unavailable state placeholder.
struct TLEmptyState: View {
    var systemImage: String
    var title: String
    var message: String?
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: TLSpacing.sm) {
            Image(systemName: systemImage)
                .font(.system(size: 36))
                .foregroundStyle(TLColor.textSecondary)
            Text(title)
                .font(TLFont.headline)
                .foregroundStyle(TLColor.textPrimary)
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .font(TLFont.caption)
                    .foregroundStyle(TLColor.textSecondary)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle, let action {
                TLSecondaryButton(title: actionTitle, action: action)
                    .padding(.top, TLSpacing.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(TLSpacing.lg)
    }
}
