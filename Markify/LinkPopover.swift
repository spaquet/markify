import SwiftUI

/// Adds, changes or removes a link in the Rendered lens without showing Markdown: the person types a web address,
/// a file or a relative path, and the editor writes `[text](destination)` itself.
struct LinkPopover: View {
    /// An existing link can only be changed or removed; a new one needs a destination and, with no selection, its text.
    enum Mode: Equatable {
        case add(hasSelection: Bool)
        case edit(destination: String)
    }

    let mode: Mode
    let apply: (_ destination: String, _ text: String) -> Void
    let remove: () -> Void
    let cancel: () -> Void

    @State private var destination = ""
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            if case .add(hasSelection: false) = mode {
                TextField("Text", text: $text)
            }
            TextField("Web address, file or path", text: $destination)
                .focused($focused)
                .onSubmit(confirm)
            HStack {
                if case .edit = mode {
                    Button("Remove Link", role: .destructive, action: remove)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(confirmTitle, action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canConfirm)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            if case let .edit(current) = mode { destination = current }
            focused = true
        }
    }

    private var title: LocalizedStringKey {
        if case .edit = mode { "Edit Link" } else { "Add Link" }
    }

    private var confirmTitle: LocalizedStringKey {
        if case .edit = mode { "Update" } else { "Add" }
    }

    private var trimmed: String { destination.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canConfirm: Bool {
        if case let .edit(current) = mode { return !trimmed.isEmpty && trimmed != current }
        return !trimmed.isEmpty
    }

    private func confirm() {
        guard canConfirm else { return }
        apply(trimmed, text)
    }
}
