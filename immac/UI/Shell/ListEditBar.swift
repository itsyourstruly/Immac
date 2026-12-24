import SwiftUI

/// The + and − buttons under an editable list, like in System Settings.
struct ListEditBar: View {
    let addLabel: String
    let removeLabel: String
    let canRemove: Bool
    let onAdd: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                button("plus", addLabel, action: onAdd)
                Divider()
                    .frame(height: 14)
                button("minus", removeLabel, action: onRemove)
                    .disabled(!canRemove)
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 2)
        }
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .help(label)
        .accessibilityLabel(label)
    }
}

extension View {
    /// The rounded box around a list and its `ListEditBar`.
    func editableListBox() -> some View {
        background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor))
            }
    }
}
