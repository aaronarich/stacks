import SwiftUI

/// The message shown where a list has nothing in it. Fills the space it's given, sitting a
/// little above the middle (dead centre reads as low in a tall window).
struct QuietEmptyState: View {
    let title: String
    let detail: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 64, height: 64)
                .background(.fill.quaternary, in: Circle())
                .padding(.bottom, 4)
            Text(title)
                .font(.system(.title3, design: .rounded, weight: .semibold))
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: -40)
    }
}
