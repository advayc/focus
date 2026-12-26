import Foundation

enum FocusInstall {
    static var installedApp: URL {
        FocusBlock.supportURL.appendingPathComponent("Focus.app")
    }

    static func isPreview(_ arguments: [String]) -> Bool {
        arguments.contains { $0 == "--demo" || $0.hasPrefix("--preview-") || $0.hasPrefix("--export-") }
    }

    static func shouldAdopt(
        running: URL = Bundle.main.bundleURL,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["FOCUS_SKIP_INSTALL"] == "1" { return false }
        if arguments.contains("--self-test") { return false }
        if isPreview(arguments) { return false }
        return running.resolvingSymlinksInPath().standardizedFileURL
            != installedApp.resolvingSymlinksInPath().standardizedFileURL
    }

    private static let agentLabel = "local.focusledger.tracker"
    private static var agentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }

    static func canReuse(version: String, build: String, incomingVersion: String, incomingBuild: String) -> Bool {
        if version == incomingVersion {
            return !FocusUpdate.isNewer(incomingBuild, than: build)
        }
        return FocusUpdate.isNewer(version, than: incomingVersion)
    }

    // Finder can reopen the original copy in Applications long after an automatic update.
    private static var reuseInstalledApp: Bool {
        guard let installed = Bundle(url: installedApp),
              installed.bundleIdentifier == Bundle.main.bundleIdentifier,
              let version = installed.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = installed.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let incomingBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              canReuse(version: version, build: build, incomingVersion: FocusUpdate.currentVersion, incomingBuild: incomingBuild),
              FileManager.default.fileExists(atPath: agentURL.path),
              FileManager.default.isExecutableFile(atPath: installedApp.appendingPathComponent("Contents/MacOS/Focus").path),
              FileManager.default.isExecutableFile(atPath: installedApp.appendingPathComponent("Contents/MacOS/focus-block").path)
        else { return false }
        do {
            try FocusUpdate.verifyUpdate(installedApp)
            return true
        } catch {
            NSLog("Focus could not verify the installed copy: %@", error.localizedDescription)
            return false
        }
    }

    // 1.6.0 updates ran the outgoing installer, which set KeepAlive to true.
    // Only migrate our own unmodified login job, never a custom service.
    static func migrateAgent(at file: URL, executable: String) throws -> Bool {
        let data = try Data(contentsOf: file)
        guard var job = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              job.count == 4, job["Label"] as? String == agentLabel,
              job["ProgramArguments"] as? [String] == [executable, "--background"],
              job["RunAtLoad"] as? Bool == true, job["KeepAlive"] as? Bool == true
        else { return false }
        job["KeepAlive"] = ["SuccessfulExit": false]
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
            .write(to: file, options: .atomic)
        return true
    }

    static func finishLegacyUpgradeOnQuit() {
        guard FocusUpdate.canAutomaticallyUpdate, FileManager.default.fileExists(atPath: agentURL.path) else { return }
        do {
            let executable = installedApp.appendingPathComponent("Contents/MacOS/Focus").path
            guard try migrateAgent(at: agentURL, executable: executable) else { return }
            // Older Terminal installs did not create a Finder entry. Never replace
            // an existing app, file or symlink.
            let files = FileManager.default
            let apps = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            let shortcut = apps.appendingPathComponent("Focus.app")
            if !files.fileExists(atPath: "/Applications/Focus.app"), !files.fileExists(atPath: shortcut.path) {
                try? files.createDirectory(at: apps, withIntermediateDirectories: true)
                try? files.createSymbolicLink(at: shortcut, withDestinationURL: installedApp)
            }
            // The loaded job still holds the old policy until logout. Unload it only
            // after AppKit has accepted Quit, so a running block is never interrupted.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["bootout", "gui/\(getuid())/\(agentLabel)"]
            try process.run()
            // Do not wait for bootout here. It waits for this process to exit.
        } catch {
            NSLog("Focus could not migrate its login item: %@", error.localizedDescription)
        }
    }

    /// Install a new download or reopen the verified copy that already receives updates.
    static func adoptPersistentInstall() {
        guard shouldAdopt() else { return }
        guard let script = Bundle.main.url(forResource: "install-app", withExtension: "sh"),
              FileManager.default.isReadableFile(atPath: script.path) else { return }
        let support = FocusBlock.supportURL
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let log = support.appendingPathComponent("install.log")
        let open = CommandLine.arguments.contains("--background") ? "0" : "1"
        let action: String
        if reuseInstalledApp {
            // Launch after this process exits so Launch Services does not reopen the installer.
            let flags = open == "1" ? "" : "-g"
            let args = open == "1" ? "" : "--args --background"
            action = "/usr/bin/open \(flags) \(shellQuote(installedApp.path)) \(args)"
        } else {
            action = "FOCUS_OPEN=\(open) /bin/bash \(shellQuote(script.path)) \(shellQuote(Bundle.main.bundleURL.path))"
        }
        let command = """
        while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.05; done
        \(action) >> \(shellQuote(log.path)) 2>&1
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            exit(0)
        } catch {
            NSLog("Focus could not finish installing: %@", error.localizedDescription)
        }
    }

    static func selfTest() throws {
        precondition(canReuse(version: "1.6.1", build: "20", incomingVersion: "1.6.1", incomingBuild: "20"))
        precondition(canReuse(version: "1.10.0", build: "23", incomingVersion: "1.6.1", incomingBuild: "20"))
        precondition(!canReuse(version: "1.6.1", build: "20", incomingVersion: "1.6.1", incomingBuild: "21"))
        precondition(!canReuse(version: "1.6.0", build: "19", incomingVersion: "1.6.1", incomingBuild: "20"))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let executable = "/tmp/Focus Test.app/Contents/MacOS/Focus"
        let legacy: [String: Any] = ["Label": agentLabel, "RunAtLoad": true, "KeepAlive": true,
                                     "ProgramArguments": [executable, "--background"]]
        try PropertyListSerialization.data(fromPropertyList: legacy, format: .xml, options: 0).write(to: file)
        let unrelated = try migrateAgent(at: file, executable: "/another/Focus")
        let migrated = try migrateAgent(at: file, executable: executable)
        let repeated = try migrateAgent(at: file, executable: executable)
        precondition(!unrelated && migrated && !repeated)
        let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any]
        precondition(saved?["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
        precondition(saved?["ProgramArguments"] as? [String] == [executable, "--background"])
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
