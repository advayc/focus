import SwiftUI

struct GroupIconButton: View {
    let symbol: String
    let label: String
    var destructive = false
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundColor(hovered ? (destructive ? .red : .accentColor) : .secondary)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 5).fill((destructive ? Color.red : Color.accentColor).opacity(hovered ? 0.16 : 0)))
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
        .animation(.easeOut(duration: 0.12), value: hovered).onHover { hovered = $0 }
    }
}
struct GroupActions: View {
    let name: String
    let duration: String?
    let color: Color
    let rename: () -> Void
    let remove: () -> Void
    @State private var hovered = false
    var body: some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name)
            Spacer()
            if let duration { Text(duration).monospacedDigit().foregroundColor(.secondary) }
            GroupIconButton(symbol: "pencil", label: "Rename " + name, action: rename)
            GroupIconButton(symbol: "trash", label: "Delete " + name, destructive: true, action: remove)
        }.padding(.horizontal, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hovered ? 0.08 : 0)))
        .animation(.easeOut(duration: 0.15), value: hovered).onHover { hovered = $0 }
    }
}
struct GroupEditorRequest: Identifiable {
    let id = UUID()
    let original: String?
}
struct GroupEditor: View {
    @ObservedObject var store: Store
    let original: String?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedColor: Color
    @State private var error: String?
    @FocusState private var nameFocused: Bool
    init(store: Store, original: String?) {
        self.store = store
        self.original = original
        _name = State(initialValue: original ?? "")
        _selectedColor = State(initialValue: original.map { store.displayColor($0) } ?? .blue)
    }
    private func save() {
        do {
            if let original { try store.renameGroup(original, to: name, color: selectedColor) }
            else { try store.addGroup(name, color: selectedColor) }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(original == nil ? "New Group" : "Edit Group").font(.headline)
            TextField("Subject or group", text: $name)
                .focused($nameFocused)
                .onSubmit(save)
            HStack(spacing: 8) {
                ForEach(Array(Store.palette.enumerated()), id: \.offset) { index, color in
                    Button { selectedColor = color } label: {
                        Circle().fill(color).frame(width: 18, height: 18)
                            .overlay {
                                if selectedColor == color {
                                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                }
                            }
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(["Blue", "Green", "Orange", "Purple", "Pink", "Teal"][index])
                    .accessibilityAddTraits(selectedColor == color ? .isSelected : [])
                }
                Spacer()
                ColorPicker("Custom color", selection: $selectedColor, supportsOpacity: false)
                    .labelsHidden()
                    .help("Choose a custom color")
            }
            if let error { Text(error).font(.caption).foregroundColor(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 360)
        .defaultFocus($nameFocused, true)
    }
}
struct SessionGroupEditor: View {
    @ObservedObject var store: Store
    let session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var selectedGroup: String
    @State private var newGroup = ""
    @State private var error: String?
    @FocusState private var newGroupFocused: Bool

    init(store: Store, session: Session) {
        self.store = store
        self.session = session
        let current = store.groups().first { sameGroup($0, session.name) } ?? "Focus session"
        _selectedGroup = State(initialValue: current)
    }

    private func save() {
        do {
            try store.setSessionGroup(session.id, to: selectedGroup.isEmpty ? newGroup : selectedGroup)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private var switchesLiveBlock: Bool { session.actualEnd == nil }
    private var currentGroupLabel: String {
        sameGroup(session.name, "Focus session") ? "No group" : session.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(switchesLiveBlock ? "Switch group" : "Edit Session").font(.headline)
            if switchesLiveBlock {
                Text("Time already spent stays with \(currentGroupLabel). The time left counts toward the group you choose.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(sessionTimeText(session)).font(.caption).foregroundColor(.secondary)
            }
            Picker("Group", selection: $selectedGroup) {
                Text("No group").tag("Focus session")
                ForEach(store.groups(), id: \.self) { name in Text(name).tag(name) }
                Divider()
                Text("New group…").tag("")
            }
            .onChange(of: selectedGroup) { value in
                error = nil
                newGroupFocused = value.isEmpty
            }
            if selectedGroup.isEmpty {
                TextField("New group name", text: $newGroup)
                    .focused($newGroupFocused)
                    .onSubmit(save)
            }
            if let error { Text(error).font(.caption).foregroundColor(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(switchesLiveBlock ? "Switch" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedGroup.isEmpty && newGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(16).frame(width: 300)
    }
}
struct SessionGroupButton: View {
    @ObservedObject var store: Store
    let session: Session
    @State private var isEditing = false

    private var switchesLiveBlock: Bool { session.actualEnd == nil }

    var body: some View {
        GroupIconButton(
            symbol: switchesLiveBlock ? "arrow.left.arrow.right" : "pencil",
            label: switchesLiveBlock ? "Switch the rest of this block to another group" : "Change this session’s group"
        ) { isEditing = true }
        .accessibilityLabel(switchesLiveBlock
            ? "Switch group for \(session.name)"
            : "Edit group for \(session.name), \(sessionTimeText(session))")
        .accessibilityIdentifier("edit-session-\(session.id.uuidString)")
        .popover(isPresented: $isEditing) { SessionGroupEditor(store: store, session: session) }
    }
}
