import AppKit
import SwiftUI

let dashboardBackground = NSColor(name: nil) { appearance in
    if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
        return NSColor(calibratedWhite: 0.14, alpha: 1)
    }
    return NSColor(calibratedWhite: 0.96, alpha: 1)
}

/// A named focus color. Built-in themes are fixed. Custom themes are stored on this Mac.
struct FocusTheme: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// Uppercase RRGGBB.
    var accent: String

    var color: Color { FocusThemeColor.color(accent) }
}

enum FocusThemeColor {
    static func color(_ hex: String) -> Color {
        let value = UInt(normalized(hex) ?? "", radix: 16) ?? 0x007AFF
        return Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }

    static func hex(_ color: Color) -> String? {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return String(format: "%02X%02X%02X", Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
    }

    static func normalized(_ hex: String) -> String? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "").uppercased()
        guard cleaned.count == 6, UInt(cleaned, radix: 16) != nil else { return nil }
        return cleaned
    }

    /// Dark checkmarks disappear on yellows and bright teals.
    static func isLight(_ hex: String) -> Bool {
        let value = UInt(normalized(hex) ?? "000000", radix: 16) ?? 0
        let red = Double((value >> 16) & 255)
        let green = Double((value >> 8) & 255)
        let blue = Double(value & 255)
        return (red * 0.2126 + green * 0.7152 + blue * 0.0722) > 150
    }
}

struct FocusThemeError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

enum FocusThemeCatalog {
    static let selectedKey = "focusTheme"
    static let customKey = "focusCustomThemes"
    static let dialColorKey = "focusDialColor"
    static let maxCustom = 24
    static let maxNameLength = 40

    static let builtins: [FocusTheme] = [
        FocusTheme(id: "blue", name: "Blue", accent: "007AFF"),
        FocusTheme(id: "green", name: "Green", accent: "34C759"),
        FocusTheme(id: "orange", name: "Orange", accent: "FF9500"),
        FocusTheme(id: "purple", name: "Purple", accent: "AF52DE"),
        FocusTheme(id: "pink", name: "Pink", accent: "FF2D55"),
        FocusTheme(id: "teal", name: "Teal", accent: "30B0C7"),
        FocusTheme(id: "red", name: "Red", accent: "FF3B30"),
        FocusTheme(id: "indigo", name: "Indigo", accent: "5856D6"),
        FocusTheme(id: "mint", name: "Mint", accent: "00C7BE"),
        FocusTheme(id: "yellow", name: "Yellow", accent: "FFD60A"),
        FocusTheme(id: "graphite", name: "Graphite", accent: "636366"),
        FocusTheme(id: "coral", name: "Coral", accent: "FF6961"),
        FocusTheme(id: "sky", name: "Sky", accent: "64D2FF"),
        FocusTheme(id: "violet", name: "Violet", accent: "BF5AF2")
    ]

    static func isBuiltin(_ id: String) -> Bool { builtins.contains { $0.id == id } }

    static func all(custom: [FocusTheme]) -> [FocusTheme] { builtins + sanitize(custom) }

    static func theme(id: String?, custom: [FocusTheme]) -> FocusTheme? {
        guard let id, !id.isEmpty else { return nil }
        return all(custom: custom).first { $0.id == id }
    }

    /// Drops blank, invalid, duplicate, and built-in entries. Keeps the first valid copy of each custom theme.
    static func sanitize(_ custom: [FocusTheme]) -> [FocusTheme] {
        var seenIDs = Set(builtins.map(\.id))
        var seenNames = Set(builtins.map { $0.name.lowercased() })
        var result: [FocusTheme] = []
        for theme in custom {
            guard result.count < maxCustom else { break }
            let id = theme.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !seenIDs.contains(id), let accent = FocusThemeColor.normalized(theme.accent) else { continue }
            guard let name = try? normalizedName(theme.name), !seenNames.contains(where: { sameGroup($0, name) }) else { continue }
            seenIDs.insert(id)
            seenNames.insert(name)
            result.append(FocusTheme(id: id, name: name, accent: accent))
        }
        return result
    }

    static func normalizedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FocusThemeError(message: "Name the theme.") }
        guard trimmed.count <= maxNameLength, trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw FocusThemeError(message: "Use a single line of at most \(maxNameLength) characters.")
        }
        return trimmed
    }

    static func added(_ name: String, accent: String, to custom: [FocusTheme]) throws -> [FocusTheme] {
        let clean = sanitize(custom)
        guard clean.count < maxCustom else { throw FocusThemeError(message: "Remove a theme before adding another.") }
        let title = try normalizedName(name)
        guard !all(custom: clean).contains(where: { sameGroup($0.name, title) }) else {
            throw FocusThemeError(message: "A theme with that name already exists.")
        }
        guard let hex = FocusThemeColor.normalized(accent) else { throw FocusThemeError(message: "Choose a color.") }
        return clean + [FocusTheme(id: UUID().uuidString, name: title, accent: hex)]
    }

    static func removed(_ id: String, from custom: [FocusTheme]) -> [FocusTheme] {
        sanitize(custom).filter { $0.id != id }
    }

    static func renamed(_ id: String, to name: String, in custom: [FocusTheme]) throws -> [FocusTheme] {
        let clean = sanitize(custom)
        guard let index = clean.firstIndex(where: { $0.id == id }) else { throw FocusThemeError(message: "That theme no longer exists.") }
        let title = try normalizedName(name)
        guard !all(custom: clean).contains(where: { $0.id != id && sameGroup($0.name, title) }) else {
            throw FocusThemeError(message: "A theme with that name already exists.")
        }
        var next = clean
        next[index].name = title
        return next
    }

    static func recolored(_ id: String, accent: String, in custom: [FocusTheme]) throws -> [FocusTheme] {
        let clean = sanitize(custom)
        guard let index = clean.firstIndex(where: { $0.id == id }) else { throw FocusThemeError(message: "That theme no longer exists.") }
        guard let hex = FocusThemeColor.normalized(accent) else { throw FocusThemeError(message: "Choose a color.") }
        var next = clean
        next[index].accent = hex
        return next
    }

    /// Matches the stored dial color to a theme. An unreadable color falls back to Blue, the historical default.
    static func inferredSelection(dialColor: String, custom: [FocusTheme]) -> String? {
        guard let hex = FocusThemeColor.normalized(dialColor) else { return builtins[0].id }
        return all(custom: custom).first { $0.accent == hex }?.id
    }

    static func loadCustom(_ defaults: UserDefaults = .standard) -> [FocusTheme] {
        guard let data = defaults.data(forKey: customKey),
              let decoded = try? JSONDecoder().decode([FocusTheme].self, from: data) else { return [] }
        return sanitize(decoded)
    }

    static func saveCustom(_ themes: [FocusTheme], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(sanitize(themes)) else { return }
        defaults.set(data, forKey: customKey)
    }

    static func selfTest() {
        precondition(FocusThemeColor.normalized("007aff") == "007AFF")
        precondition(FocusThemeColor.normalized("#34C759") == "34C759")
        precondition(FocusThemeColor.normalized("07AF") == nil)
        precondition(FocusThemeColor.normalized("GGGGGG") == nil)
        precondition(!FocusThemeColor.isLight("007AFF") && !FocusThemeColor.isLight("FF2D55"))
        precondition(FocusThemeColor.isLight("FFFFFF") && FocusThemeColor.isLight("34C759") && FocusThemeColor.isLight("FF9500"))
        precondition(FocusThemeColor.isLight("FFD60A") && FocusThemeColor.isLight("64D2FF") && !FocusThemeColor.isLight("5856D6"))
        precondition(Set(builtins.map(\.id)).count == builtins.count)
        precondition(Set(builtins.map(\.name)).count == builtins.count)
        precondition(builtins.count >= 12)
        precondition(builtins.contains { $0.id == "blue" && $0.accent == "007AFF" })
        precondition(builtins.contains { $0.id == "indigo" && $0.accent == "5856D6" })
        precondition(inferredSelection(dialColor: "FF3B30", custom: []) == "red")
        precondition(inferredSelection(dialColor: "64D2FF", custom: []) == "sky")
        precondition(sanitize([
            FocusTheme(id: "blue", name: "Sneaky", accent: "111111"),
            FocusTheme(id: "", name: "Blank", accent: "111111"),
            FocusTheme(id: "a", name: "  ", accent: "111111"),
            FocusTheme(id: "b", name: "Ok", accent: "zzzzzz"),
            FocusTheme(id: "c", name: "Ok", accent: "123456"),
            FocusTheme(id: "c", name: "Other", accent: "654321"),
            FocusTheme(id: "d", name: "ok", accent: "654321"),
            FocusTheme(id: "e", name: "Blue", accent: "000000")
        ]) == [FocusTheme(id: "c", name: "Ok", accent: "123456")])

        let night = try! added("  Night  ", accent: "#112233", to: [])
        precondition(night.count == 1 && night[0].name == "Night" && night[0].accent == "112233" && !night[0].id.isEmpty)
        let snapshot = night
        for (name, accent, message) in [
            ("night", "445566", "A theme with that name already exists."),
            ("Blue", "000000", "A theme with that name already exists."),
            ("  ", "000000", "Name the theme."),
            ("Bad\nName", "000000", "Use a single line of at most 40 characters."),
            (String(repeating: "A", count: maxNameLength + 1), "000000", "Use a single line of at most 40 characters."),
            ("Ok", "xyz", "Choose a color.")
        ] {
            do {
                _ = try added(name, accent: accent, to: night)
                preconditionFailure(message)
            } catch {
                precondition(error.localizedDescription == message && night == snapshot)
            }
        }
        do { _ = try renamed("missing", to: "Nope", in: night); preconditionFailure("Missing themes must be rejected") }
        catch { precondition(error.localizedDescription == "That theme no longer exists." && night == snapshot) }
        do { _ = try recolored(night[0].id, accent: "nope", in: night); preconditionFailure("Invalid colors must be rejected") }
        catch { precondition(error.localizedDescription == "Choose a color." && night == snapshot) }
        let renamedNight = try! renamed(night[0].id, to: "Late", in: night)
        precondition(renamedNight[0].id == night[0].id && renamedNight[0].name == "Late" && renamedNight[0].accent == "112233")
        do { _ = try renamed(night[0].id, to: "teal", in: night); preconditionFailure("Built-in theme names must be rejected") }
        catch { precondition(error.localizedDescription == "A theme with that name already exists.") }
        let painted = try! recolored(night[0].id, accent: "abcdef", in: night)
        precondition(painted[0].accent == "ABCDEF" && painted[0].name == "Night")
        precondition(removed("missing", from: night) == night)
        precondition(removed(night[0].id, from: night).isEmpty)
        precondition(removed("blue", from: night) == night)

        precondition(inferredSelection(dialColor: "007AFF", custom: []) == "blue")
        precondition(inferredSelection(dialColor: "007aff", custom: []) == "blue")
        precondition(inferredSelection(dialColor: "#34C759", custom: []) == "green")
        precondition(inferredSelection(dialColor: "112233", custom: night) == night[0].id)
        precondition(inferredSelection(dialColor: "010203", custom: []) == nil)
        precondition(inferredSelection(dialColor: "nope", custom: []) == "blue")
        let alsoBlue = try! added("Also Blue", accent: "007AFF", to: [])
        precondition(inferredSelection(dialColor: "007AFF", custom: alsoBlue) == "blue")

        var many: [FocusTheme] = []
        for index in 0..<maxCustom {
            many = try! added("Theme \(index)", accent: String(format: "%06X", index + 1), to: many)
        }
        precondition(many.count == maxCustom)
        do { _ = try added("Overflow", accent: "FFFFFF", to: many); preconditionFailure("The custom theme limit must be enforced") }
        catch { precondition(error.localizedDescription == "Remove a theme before adding another." && many.count == maxCustom) }
        let overflow = (0..<(maxCustom + 3)).map { FocusTheme(id: "extra-\($0)", name: "Extra \($0)", accent: String(format: "%06X", $0 + 1)) }
        precondition(sanitize(overflow).count == maxCustom)

        let suite = "focus.theme.selftest." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(loadCustom(defaults).isEmpty)
        saveCustom(night + [FocusTheme(id: "blue", name: "Sneaky", accent: "111111")], defaults: defaults)
        precondition(loadCustom(defaults) == night)
        defaults.set(Data("not-json".utf8), forKey: customKey)
        precondition(loadCustom(defaults).isEmpty)
    }
}

struct FocusThemeSettings: View {
    @AppStorage(FocusThemeCatalog.selectedKey) private var selectedID = ""
    @AppStorage(FocusThemeCatalog.dialColorKey) private var dialColor = "007AFF"
    @State private var custom: [FocusTheme] = []
    @State private var draftName = ""
    @State private var adding = false
    @State private var editingID: String?
    @State private var editingName = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 8)], spacing: 10) {
                ForEach(FocusThemeCatalog.builtins) { theme in
                    swatch(theme)
                }
            }
            ColorPicker("Timer dial color", selection: dialBinding, supportsOpacity: false)
            if !custom.isEmpty {
                Text("Your themes")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(custom) { theme in
                    FocusThemeRow(
                        theme: theme,
                        selected: selectedID == theme.id,
                        editing: editingID == theme.id,
                        editingName: $editingName,
                        select: { select(theme) },
                        beginEdit: {
                            editingID = theme.id
                            editingName = theme.name
                            error = nil
                        },
                        commitEdit: { commitRename(theme) },
                        cancelEdit: { editingID = nil },
                        remove: { remove(theme) }
                    )
                }
            }
            if adding {
                HStack(spacing: 8) {
                    TextField("Theme name", text: $draftName)
                        .onSubmit(addTheme)
                    Button("Add", action: addTheme)
                        .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button("Cancel") {
                    adding = false
                    draftName = ""
                    error = nil
                }
                .buttonHover()
            } else {
                Button("Add theme…") {
                    adding = true
                    editingID = nil
                    error = nil
                }
                .disabled(custom.count >= FocusThemeCatalog.maxCustom)
                .help(custom.count >= FocusThemeCatalog.maxCustom ? "Remove a theme before adding another." : "Save the current dial color as a theme.")
                .buttonHover()
            }
            Text(unsavedColor ? "This dial color is not saved as a theme yet." : "Pick a theme, or save the dial color as your own. Built-in themes stay fixed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.caption).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear(perform: load)
        .onChange(of: draftName) { _ in error = nil }
    }

    private var dialBinding: Binding<Color> {
        Binding(
            get: { FocusThemeColor.color(dialColor) },
            set: { color in
                guard let hex = FocusThemeColor.hex(color), hex != FocusThemeColor.normalized(dialColor) else { return }
                dialColor = hex
                if let theme = FocusThemeCatalog.theme(id: selectedID, custom: custom), !FocusThemeCatalog.isBuiltin(theme.id) {
                    do {
                        custom = try FocusThemeCatalog.recolored(theme.id, accent: hex, in: custom)
                        FocusThemeCatalog.saveCustom(custom)
                        error = nil
                    } catch {
                        self.error = error.localizedDescription
                    }
                } else if FocusThemeCatalog.theme(id: selectedID, custom: custom)?.accent != hex {
                    selectedID = ""
                }
            }
        )
    }

    private var unsavedColor: Bool {
        FocusThemeCatalog.inferredSelection(dialColor: dialColor, custom: custom) == nil
    }

    private func swatch(_ theme: FocusTheme) -> some View {
        let selected = selectedID == theme.id
        return Button { select(theme) } label: {
            VStack(spacing: 4) {
                Circle().fill(theme.color)
                    .frame(width: 22, height: 22)
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(FocusThemeColor.isLight(theme.accent) ? Color.black : Color.white)
                        }
                    }
                    .overlay {
                        Circle().strokeBorder(Color.primary.opacity(selected ? 0.9 : 0.2), lineWidth: selected ? 2 : 1)
                            .padding(selected ? -4 : -3)
                    }
                    .frame(width: 34, height: 34)
                Text(theme.name)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.name) theme")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(theme.name)
    }

    private func load() {
        custom = FocusThemeCatalog.loadCustom()
        if selectedID.isEmpty {
            guard let inferred = FocusThemeCatalog.inferredSelection(dialColor: dialColor, custom: custom),
                  let theme = FocusThemeCatalog.theme(id: inferred, custom: custom) else { return }
            selectedID = inferred
            if FocusThemeColor.normalized(dialColor) == nil { dialColor = theme.accent }
        } else if FocusThemeCatalog.theme(id: selectedID, custom: custom) == nil {
            selectedID = ""
        }
    }

    private func select(_ theme: FocusTheme) {
        selectedID = theme.id
        dialColor = theme.accent
        error = nil
    }

    private func addTheme() {
        do {
            let next = try FocusThemeCatalog.added(draftName, accent: dialColor, to: custom)
            custom = next
            FocusThemeCatalog.saveCustom(custom)
            if let theme = next.last {
                selectedID = theme.id
                dialColor = theme.accent
            }
            draftName = ""
            adding = false
            editingID = nil
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func commitRename(_ theme: FocusTheme) {
        do {
            custom = try FocusThemeCatalog.renamed(theme.id, to: editingName, in: custom)
            FocusThemeCatalog.saveCustom(custom)
            editingID = nil
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove(_ theme: FocusTheme) {
        custom = FocusThemeCatalog.removed(theme.id, from: custom)
        FocusThemeCatalog.saveCustom(custom)
        if selectedID == theme.id { selectedID = "" }
        if editingID == theme.id { editingID = nil }
        error = nil
    }
}

private struct FocusThemeRow: View {
    let theme: FocusTheme
    let selected: Bool
    let editing: Bool
    @Binding var editingName: String
    let select: () -> Void
    let beginEdit: () -> Void
    let commitEdit: () -> Void
    let cancelEdit: () -> Void
    let remove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(theme.color).frame(width: 10, height: 10)
            if editing {
                TextField("Theme name", text: $editingName)
                    .onSubmit(commitEdit)
                Button("Save", action: commitEdit)
                Button("Cancel", action: cancelEdit)
            } else {
                Button(action: select) {
                    Text(theme.name).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(theme.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
                GroupIconButton(symbol: "pencil", label: "Rename \(theme.name)", action: beginEdit)
                GroupIconButton(symbol: "trash", label: "Delete \(theme.name)", destructive: true, action: remove)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(selected ? 0.08 : hovered ? 0.05 : 0)))
        .animation(.easeOut(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
    }
}
