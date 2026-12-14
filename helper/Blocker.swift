import AppKit
import Foundation
import LocalAuthentication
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
    var approvalID: String?
    var approvedStop: Bool?
    var paused: Bool?
    var remaining: Double?

    enum CodingKeys: String, CodingKey {
        case running, end, apps, error, approvedStop, paused, remaining
        case approvalID = "approvalId"
    }
}

private struct FocusRequest: Codable {
    var blocklist: String
    var end: Int
    var status: String
    var uid: Int
    var gid: Int
    var approval: FocusApprovalTicket?
    var add: Int?
}

struct FocusBlockError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum FocusBlock {
    static let touchIDKey = "focusUseTouchID"

    static var touchIDConfigured: Bool {
        ["/etc/pam.d/sudo", "/etc/pam.d/sudo_local"].contains { path in
            guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return contents.split(whereSeparator: \.isNewline).contains { line in
                let fields = line.split(whereSeparator: \.isWhitespace)
                return fields.count >= 3 && fields[0] == "auth"
                    && fields[2].split(separator: "/").last == "pam_tid.so"
            }
        }
    }

    static func testTouchID() async throws {
        guard LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            throw FocusBlockError("Touch ID is unavailable. Check Touch ID settings or use your administrator password.")
        }
        try await runWithTouchID(executable: "/usr/bin/true", arguments: [])
    }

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
        return BlockState(running: status.running, end: status.end.map { Date(timeIntervalSince1970: $0) },
                          approvalID: status.approvalID, approvedStop: status.approvedStop == true, apps: status.apps,
                          paused: status.paused == true, remaining: status.remaining)
    }

    static func appIdentifiers(for apps: [String]) -> Set<String> {
        Set(Set(apps + load().apps).compactMap { app in
            let identifier = bundleIdentifier(for: app).lowercased()
            return identifier.isEmpty || protectedApps.contains(identifier) ? nil : identifier
        })
    }

    @MainActor static func start(minutes: Int, approval: FocusApprovalTicket? = nil) async throws {
        try await start(until: Date().addingTimeInterval(Double(minutes * 60)), approval: approval)
    }

    /// Starts a block that ends at `end`. Breaks use this so the block matches the break clock.
    @MainActor static func start(until end: Date, approval: FocusApprovalTicket? = nil) async throws {
        let list = load()
        if list.entries.isEmpty && list.apps.isEmpty { throw FocusBlockError("Add at least one website or app in Settings.") }
        if list.allowlist && list.entries.isEmpty { throw FocusBlockError("An allowlist needs at least one website. An empty allowlist would block the whole network.") }
        try save(list)
        let unix = Int(end.timeIntervalSince1970)
        if unix <= Int(Date().timeIntervalSince1970) { throw FocusBlockError("Choose a block that ends in the future.") }
        try await run(command: "start", end: unix, approval: approval)
    }

    /// Lifts a block before its end. Only a break that owns the block may call this.
    @MainActor static func clearEarly() async throws {
        try await runPrivileged(["clear", "--emergency"])
    }

    @MainActor static func extend(by minutes: Int) async throws {
        guard let state = try readStatus(), state.isActive(at: Date()) else { throw FocusBlockError("Start a block before extending it.") }
        if state.paused {
            try await run(command: "extend", end: 0, add: minutes * 60)
            return
        }
        guard let end = state.end else { throw FocusBlockError("Start a block before extending it.") }
        try await run(command: "extend", end: Int(end.addingTimeInterval(Double(minutes * 60)).timeIntervalSince1970))
    }

    /// Asks the block service to freeze or continue the countdown. The file cannot set a duration.
    static func writeHold(_ action: String) throws {
        guard action == "pause" || action == "resume" else { throw FocusBlockError("Focus could not change the pause.") }
        try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true)
        let url = supportURL.appendingPathComponent("block-hold")
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            try FileManager.default.removeItem(at: url)
        }
        try Data(action.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func bundleIdentifier(for app: String) -> String {
        if app.hasSuffix(".app") || app.contains("/") {
            return Bundle(url: URL(fileURLWithPath: app))?.bundleIdentifier ?? ""
        }
        return app
    }

    @MainActor private static func run(command: String, end: Int, approval: FocusApprovalTicket? = nil, add: Int? = nil) async throws {
        guard executable() != nil else { throw FocusBlockError("Focus is missing its blocker. Reinstall from github.com/advayc/focus.") }
        try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true)
        let request = FocusRequest(blocklist: blocklistURL.path, end: end, status: statusURL.path, uid: Int(getuid()), gid: Int(getgid()), approval: approval, add: add)
        let url = supportURL.appendingPathComponent("block-request.json")
        try JSONEncoder().encode(request).write(to: url, options: .atomic)
        try await runPrivileged([command, "--request", url.path])
    }

    @MainActor private static func runPrivileged(_ arguments: [String]) async throws {
        guard let binary = executable() else { throw FocusBlockError("Focus is missing its blocker. Reinstall from github.com/advayc/focus.") }
        let wantsTouchID = UserDefaults.standard.object(forKey: touchIDKey) as? Bool ?? true
        if wantsTouchID, touchIDConfigured,
           LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
            do {
                try await runWithTouchID(executable: binary.path, arguments: arguments)
                return
            } catch {
                // Touch ID can be dismissed or leave sudo waiting. Fall back to the
                // administrator prompt so the next attempt is never blocked by stale state.
            }
        }
        let shell = ([binary.path] + arguments).map(shellQuote).joined(separator: " ")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \(appleQuote(shell)) with administrator privileges")?.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { throw FocusBlockError("The block was not changed.") }
            let message = (error[NSAppleScript.errorMessage] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FocusBlockError((message?.isEmpty == false ? message! : nil) ?? "The block could not be changed.")
        }
    }

    private static func runWithTouchID(executable: String, arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
                // sudo's Touch ID PAM module needs a terminal; script provides a PTY for this GUI-launched command.
                process.arguments = ["-q", "/dev/null", "/usr/bin/sudo", "-k", "--", executable] + arguments
                process.standardInput = FileHandle.nullDevice
                process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
                let errors = Pipe()
                process.standardOutput = errors
                process.standardError = errors

                let lock = NSLock()
                var resumed = false
                func resumeOnce(_ error: Error? = nil) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }

                do {
                    try process.run()
                    let watchdog = DispatchWorkItem {
                        if process.isRunning {
                            process.terminate()
                            resumeOnce(FocusBlockError("Touch ID authorization didn’t complete. Try again or turn off Touch ID in Focus Settings to use your administrator password."))
                        }
                    }
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 45, execute: watchdog)
                    process.waitUntilExit()
                    watchdog.cancel()
                    let output = errors.fileHandleForReading.readDataToEndOfFile()
                    guard process.terminationStatus == 0 else {
                        let message = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if message.contains("sudo: a password is required") || message.contains("sudo: no password was provided") {
                            resumeOnce(FocusBlockError("Touch ID authorization didn’t complete. Try again or turn off Touch ID in Focus Settings to use your administrator password."))
                            return
                        }
                        resumeOnce(FocusBlockError(message.isEmpty ? "The administrator command did not complete." : message)); return
                    }
                    resumeOnce()
                } catch {
                    resumeOnce(error)
                }
            }
        }
    }

    private static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private static func appleQuote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
}

struct FocusTouchIDSettings: View {
    let disabled: Bool
    @AppStorage(FocusBlock.touchIDKey) private var enabled = true
    @State private var testing = false
    @State private var message = ""

    var body: some View {
        Toggle("Use Touch ID for blocks", isOn: $enabled)
            .disabled(disabled || testing)
        if enabled {
            Button("Test Touch ID") {
                testing = true
                message = ""
                Task {
                    defer { testing = false }
                    do {
                        try await FocusBlock.testTouchID()
                        message = "Touch ID authorization succeeded."
                    } catch {
                        message = error.localizedDescription
                    }
                }
            }
            .disabled(disabled || testing)
            .buttonHover()
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

enum FocusBlocklistInput {
    static func sites(from text: String) -> [String] {
        unique(
            text.split { $0.isNewline || $0 == "," || $0 == ";" }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    static func unique(_ items: [String]) -> [String] {
        var seen: [String] = []
        for item in items where !seen.contains(where: { $0.caseInsensitiveCompare(item) == .orderedSame }) {
            seen.append(item)
        }
        return seen
    }

    static func appName(for path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
    }
}

struct BlocklistEditor: View {
    var isDemo = false
    @Environment(\.dismiss) private var dismiss
    @State private var sites: [String] = []
    @State private var draft = ""
    @State private var apps: [String] = []
    @State private var allowlist = false
    @State private var commonSubdomains = true
    @State private var allowLocalNetworks = true
    @State private var error: String?
    @FocusState private var siteField: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Blocklist").font(.title2.weight(.semibold))
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    sectionCard {
                        sectionHeader("Websites", count: sites.count, symbol: "globe")
                        addSiteField
                        if sites.isEmpty {
                            emptyLine("Add reddit.com, news.ycombinator.com, or paste a list.")
                        } else {
                            VStack(spacing: 2) {
                                ForEach(sites, id: \.self) { site in
                                    siteRow(site)
                                }
                            }
                        }
                    }

                    sectionCard {
                        sectionHeader("Apps", count: apps.count, symbol: "macwindow")
                        if apps.isEmpty {
                            emptyLine("Messages, Safari, and anything else that should close with the block.")
                        } else {
                            VStack(spacing: 2) {
                                ForEach(apps, id: \.self) { app in
                                    appRow(app)
                                }
                            }
                        }
                        Button(action: addApp) {
                            Label("Add App", systemImage: "plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .buttonHover()
                    }

                    sectionCard {
                        Text("Options")
                            .font(.subheadline.weight(.semibold))
                        Toggle("Also block www and known related names", isOn: $commonSubdomains)
                        Toggle("Block everything except these websites", isOn: $allowlist)
                        if allowlist {
                            Toggle("Keep local network access", isOn: $allowLocalNetworks)
                            Text("Allowlist mode also interrupts other network connections when the block starts. DNS, DHCP, and local access stay available.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonHover()
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isDemo)
                    .buttonHover()
            }
        }
        .padding(22)
        .frame(width: 520)
        .frame(maxHeight: 640)
        .onAppear(perform: load)
    }

    private var summary: String {
        let siteText = sites.count == 1 ? "1 website" : "\(sites.count) websites"
        let appText = apps.count == 1 ? "1 app" : "\(apps.count) apps"
        return "\(siteText) · \(appText). They stay blocked until the timer ends, including after a restart."
    }

    private var addSiteField: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("reddit.com", text: $draft)
                .textFieldStyle(.plain)
                .focused($siteField)
                .onSubmit(addDraft)
            Button("Add", action: addDraft)
                .disabled(FocusBlocklistInput.sites(from: draft).isEmpty)
                .buttonHover()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1))
        )
    }

    private func sectionHeader(_ title: String, count: Int, symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title).font(.subheadline.weight(.semibold))
            Spacer()
            Text("\(count)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
        }
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
    }

    private func siteRow(_ site: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.primary.opacity(0.08)))
            Text(site)
                .font(.callout)
                .lineLimit(1)
                .help(site)
            Spacer(minLength: 8)
            GroupIconButton(symbol: "xmark", label: "Remove \(site)", destructive: true) {
                sites.removeAll { $0.caseInsensitiveCompare(site) == .orderedSame }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
    }

    private func appRow(_ path: String) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .interpolation(.high)
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(FocusBlocklistInput.appName(for: path))
                .font(.callout)
                .lineLimit(1)
                .help(path)
            Spacer(minLength: 8)
            GroupIconButton(symbol: "xmark", label: "Remove \(FocusBlocklistInput.appName(for: path))", destructive: true) {
                apps.removeAll { $0 == path }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
    }

    private func sectionCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    private func load() {
        if isDemo {
            sites = ["instagram.com", "x.com", "reddit.com", "youtube.com", "tiktok.com", "netflix.com"]
            apps = []
            allowlist = false
            commonSubdomains = true
            allowLocalNetworks = true
            return
        }
        let list = FocusBlock.load()
        sites = FocusBlocklistInput.unique(list.entries)
        apps = list.apps
        allowlist = list.allowlist
        commonSubdomains = list.commonSubdomains
        allowLocalNetworks = list.allowLocalNetworks
    }

    private func save() {
        if isDemo { return }
        var list = FocusBlocklist()
        list.entries = FocusBlocklistInput.unique(sites)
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

    private func addDraft() {
        let added = FocusBlocklistInput.sites(from: draft)
        guard !added.isEmpty else { return }
        sites = FocusBlocklistInput.unique(sites + added)
        draft = ""
        error = nil
        siteField = true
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
