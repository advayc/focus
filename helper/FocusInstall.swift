import Foundation

enum FocusInstall {
    static var installedApp: URL {
        FocusBlock.supportURL.appendingPathComponent("Focus.app")
    }

    static func shouldAdopt(
        running: URL = Bundle.main.bundleURL,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["FOCUS_SKIP_INSTALL"] == "1" { return false }
        if arguments.contains("--self-test") { return false }
        if arguments.contains(where: { $0 == "--demo" || $0.hasPrefix("--preview-") || $0.hasPrefix("--export-") }) { return false }
        return running.resolvingSymlinksInPath().standardizedFileURL
            != installedApp.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Copies this app into Application Support and starts it at login, then exits.
    /// Double-clicking Focus.app from a zip or Downloads folder is enough.
    static func adoptPersistentInstall() {
        guard shouldAdopt() else { return }
        guard let script = Bundle.main.url(forResource: "install-app", withExtension: "sh"),
              FileManager.default.isReadableFile(atPath: script.path) else { return }
        let support = FocusBlock.supportURL
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let log = support.appendingPathComponent("install.log")
        let open = CommandLine.arguments.contains("--background") ? "0" : "1"
        let command = """
        while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.05; done
        FOCUS_OPEN=\(open) /bin/bash \(shellQuote(script.path)) \(shellQuote(Bundle.main.bundleURL.path)) >> \(shellQuote(log.path)) 2>&1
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

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
