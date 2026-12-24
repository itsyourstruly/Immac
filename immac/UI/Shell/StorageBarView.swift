import SwiftUI

struct StorageBarView: View {
    let summary: StorageSummary?
    let isLoading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(
                    summary?.isQuotaBased == true ? "Account Quota" : "Server Storage",
                    systemImage: "internaldrive"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                Spacer()
                if let summary {
                    Text("\(Int((summary.fraction * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            if let summary {
                ProgressView(value: summary.fraction)
                    .progressViewStyle(.linear)
                    .tint(barColor(for: summary.fraction))

                Text(summary.label)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Storage unavailable")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func barColor(for fraction: Double) -> Color {
        if fraction > 0.90 { return .red }
        if fraction > 0.75 { return .orange }
        return .accentColor
    }
}
