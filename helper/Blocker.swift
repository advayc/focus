import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct FocusBlocklist: Codable {
    var entries: [String] = []
    var apps: [String] = []
    var allowlist: Bool = false
    var allowLocalNetworks: Bool = true
    var commonSubdomains: Bool = true
}

struct FocusStatus: Codable {
    var running: Bool = false
    var end: Double?
    var apps: [String] = []
    var error: String?
}

private struct FocusRequest: Codable {
    var blocklist: String
    var end: Int
    var status: String
    var uid: Int
    var gid: Int
}

struct FocusBlockError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum FocusBlock {
    static let protectedApps: Set<String> = [
        "com.apple.loginwindow", "com.apple.windowserver", "com.apple.dock", "com.apple.systemuiserver",
        "com.apple.finder", "com.apple.spotlight", "com.apple.security.agent", "com.apple.authd",
        "local.controltrack.tracker", "local.focus.tracker",
    ]
    static var supportURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Focus Ledger", isDirectory: true)
    }
    static var blocklistURL: URL { supportURL.appendingPathComponent("blocklist.json") }
    static var statusURL: URL { supportURL.appendingPathComponent("block-status.json") }

    static func executable() -> URL? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/focus-block")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        let installed = URL(fileURLWithPath: "/usr/local/libexec/focus-block")
        if FileManager.default.isExecutableFile(atPath: installed.path) { return installed }
        return nil
    }

    static func load() -> FocusBlocklist {
        if let data = try? Data(contentsOf: blocklistURL), let list = try? JSONDecoder().decode(FocusBlocklist.self, from: data) {
            return list
        }
        let defaults = UserDefaults(suiteName: "org.eyebeam.SelfControl")
        let hosts = defaults?.stringArray(forKey: "Blocklist") ?? []
        guard !hosts.isEmpty else { return FocusBlocklist() }
        var list = FocusBlocklist()
        list.entries = hosts
        list.allowlist = defaults?.bool(forKey: "BlockAsWhitelist") ?? false
        try? save(list)
        return list
    }

    static func save(_ list: FocusBlocklist) throws {
        try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(list).write(to: blocklistURL, options: .atomic)
    }

    static func readStatus() throws -> BlockState? {
        let data: Data
        do { data = try Data(contentsOf: statusURL) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
        let status = try JSONDecoder().decode(FocusStatus.self, from: data)
        return BlockState(running: status.running, end: status.end.map { Date(timeIntervalSince1970: $0) })
    }

    static func activeApps() -> [String] {
        guard let data = try? Data(contentsOf: statusURL), let status = try? JSONDecoder().decode(FocusStatus.self, from: data),
              status.running, status.end.map({ $0 > Date().timeIntervalSince1970 }) ?? true else { return [] }
        return status.apps
    }

    static func start(minutes: Int) throws {
        let list = load()
        if list.entries.isEmpty && list.apps.isEmpty { throw FocusBlockError("Add at least one website or app in Settings.") }
        if list.allowlist && list.entries.isEmpty { throw FocusBlockError("An allowlist needs at least one website. An empty allowlist would block the whole network.") }
        try save(list)
        let end = Int(Date().addingTimeInterval(Double(minutes * 60)).timeIntervalSince1970)
        try run(command: "start", end: end)
    }

    static func extend(by minutes: Int) throws {
        guard let state = try readStatus(), state.isActive(at: Date()), let end = state.end else { throw FocusBlockError("Start a block before extending it.") }
        try run(command: "extend", end: Int(end.addingTimeInterval(Double(minutes * 60)).timeIntervalSince1970))
    }

    static func enforceRunningApps() {
        let running = NSWorkspace.shared.runningApplications
        for app in activeApps() {
            let bundle = bundleIdentifier(for: app)
            guard !bundle.isEmpty, !protectedApps.contains(bundle.lowercased()) else { continue }
            for item in running where item.bundleIdentifier?.caseInsensitiveCompare(bundle) == .orderedSame {
                if item.terminate() == false { item.forceTerminate() }
            }
        }
    }

    private static func bundleIdentifier(for app: String) -> String {
        if app.hasSuffix(".app") || app.contains("/") {
            return Bundle(url: URL(fileURLWithPath: app))?.bundleIdentifier ?? ""
        }
        return app
    }

    private static func run(command: String, end: Int) throws {
        guard let binary = executable() else { throw FocusBlockError("The blocker is not installed. Run scripts/install-helper.sh from the Focus project.") }
        try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true)
        let request = FocusRequest(blocklist: blocklistURL.path, end: end, status: statusURL.path, uid: Int(getuid()), gid: Int(getgid()))
        let url = supportURL.appendingPathComponent("block-request.json")
        try JSONEncoder().encode(request).write(to: url, options: .atomic)
        let shell = "\(shellQuote(binary.path)) \(shellQuote(command)) --request \(shellQuote(url.path))"
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \(appleQuote(shell)) with administrator privileges")?.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { throw FocusBlockError("The block was not changed.") }
            let message = (error[NSAppleScript.errorMessage] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FocusBlockError((message?.isEmpty == false ? message! : nil) ?? "The block could not be changed.")
        }
    }

    private static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private static func appleQuote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
}

struct BlocklistEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sites = ""
    @State private var apps: [String] = []
    @State private var allowlist = false
    @State private var commonSubdomains = true
    @State private var allowLocalNetworks = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Blocklist").font(.title2.weight(.semibold))
            Text("One website per line, such as reddit.com or news.ycombinator.com:443. A block stays on until the timer ends, including after a restart.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $sites)
                .font(.body.monospaced())
                .frame(minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35)))
            Toggle("Block everything except these websites", isOn: $allowlist)
            if allowlist {
                Text("Allowlist mode also interrupts other network connections when the block starts. DNS, DHCP, and local network access stay available.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Also block www and known related names", isOn: $commonSubdomains)
            Toggle("In allowlist mode, keep local network access", isOn: $allowLocalNetworks)
            if !apps.isEmpty {
                ForEach(apps, id: \.self) { app in
                    HStack {
                        Text((app as NSString).lastPathComponent).lineLimit(1)
                        Spacer()
                        Button("Remove") { apps.removeAll { $0 == app } }
                            .buttonStyle(.borderless)
                            .buttonHover()
                    }
                }
            }
            Button("Add App…", action: addApp)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear(perform: load)
    }

    private func load() {
        let list = FocusBlock.load()
        sites = list.entries.joined(separator: "\n")
        apps = list.apps
        allowlist = list.allowlist
        commonSubdomains = list.commonSubdomains
        allowLocalNetworks = list.allowLocalNetworks
    }

    private func save() {
        var list = FocusBlocklist()
        list.entries = sites.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        list.apps = apps
        list.allowlist = allowlist
        list.commonSubdomains = commonSubdomains
        list.allowLocalNetworks = allowLocalNetworks
        if list.allowlist && list.entries.isEmpty {
            error = "An allowlist needs at least one website."
            return
        }
        do {
            try FocusBlock.save(list)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where url.pathExtension == "app" && !apps.contains(url.path) {
            apps.append(url.path)
        }
    }
}
