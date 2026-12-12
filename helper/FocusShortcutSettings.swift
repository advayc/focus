import AppKit
import SwiftUI

struct FocusShortcutSettings: View {
    @EnvironmentObject private var shortcuts: FocusShortcuts
    @State private var expanded = false
    @State private var group: FocusShortcutGroup = .music

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            heading
            if expanded { editor }
            else { preview }
        }
        .onDisappear { shortcuts.cancelRecording() }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 11) {
            Picker("Shortcut category", selection: $group) {
                ForEach(FocusShortcutGroup.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: group) { _ in shortcuts.cancelRecording() }

            VStack(spacing: 0) {
                let rows = group.rows
                ForEach(rows) { row in
                    shortcutRow(row)
                    if row.id != rows.last?.id { Divider().padding(.leading, 42).opacity(0.65) }
                }
            }
            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.09)) }

            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Click a key to change or clear it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Restore Defaults") { shortcuts.restoreDefaults() }
                    .controlSize(.small)
                    .disabled(!shortcuts.hasChanges)
                    .buttonHover()
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 8) {
            Button {
                shortcuts.cancelRecording()
                withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(focusActionTint)
                        .frame(width: 38, height: 38)
                        .background(focusActionTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Keyboard Shortcuts").font(.headline)
                        Text("Music and timer shortcuts work on the Timer page.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .buttonHover()
            .accessibilityLabel("Keyboard Shortcuts")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            Toggle("Enable keyboard shortcuts", isOn: $shortcuts.enabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .help("Enable keyboard shortcuts in Focus")
        }
    }

    private var preview: some View {
        HStack(spacing: 12) {
            previewKey(.playPause, title: "Play / Pause")
            previewKey(.lyrics, title: "Lyrics")
            previewKey(.queue, title: "Queue")
        }
        .opacity(shortcuts.enabled ? 1 : 0.55)
    }

    @ViewBuilder private func previewKey(_ action: FocusShortcutAction, title: String) -> some View {
        if let chord = shortcuts.chord(for: action) {
            HStack(spacing: 5) {
                keycaps(chord)
                    .accessibilityHidden(true)
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(chord.spoken)
        }
    }

    private func shortcutRow(_ row: FocusShortcutDefinition) -> some View {
        let recording = shortcuts.recording == row.id
        let chord = shortcuts.chord(for: row.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: row.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(recording ? focusActionTint : .secondary)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).font(.callout.weight(.medium))
                    if let detail = row.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Button {
                    if recording { shortcuts.cancelRecording() }
                    else { shortcuts.beginRecording(row.id, in: NSApp.keyWindow) }
                } label: {
                    if recording {
                        Text("Press keys…")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(focusActionTint)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(focusActionTint.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                    } else if let chord {
                        keycaps(chord)
                    } else {
                        Text("Unassigned").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .buttonHover()
                .accessibilityLabel("Shortcut for \(row.title)")
                .accessibilityValue(recording ? "Recording" : chord?.spoken ?? "Unassigned")
                .help(recording ? "Cancel recording" : "Change shortcut for \(row.title)")
            }

            if recording {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(shortcuts.recordingError ?? "Press a key or combination. Esc cancels.")
                        .foregroundStyle(shortcuts.recordingError == nil ? Color.secondary : Color(nsColor: .systemOrange))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Clear") { shortcuts.clearRecording() }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .help("Remove this shortcut")
                }
                .padding(.leading, 32)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(minHeight: 37)
        .background(recording ? focusActionTint.opacity(0.07) : .clear)
    }

    private func keycaps(_ chord: FocusKeyChord) -> some View {
        HStack(spacing: 3) {
            ForEach(Array(chord.keycaps.enumerated()), id: \.offset) { keycap($0.element) }
        }
    }

    private func keycap(_ key: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        return Text(key)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 22)
            .padding(.bottom, 2)
            .background(alignment: .bottom) {
                shape.fill(.primary.opacity(0.12)).offset(y: 1)
            }
            .background(shape.fill(.background))
            .overlay(shape.strokeBorder(.primary.opacity(0.15)))
    }
}
