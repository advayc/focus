import AppKit
import Foundation
import Security
import SwiftUI

struct FocusRelease {
    var version: String
    var zipURL: URL
    var checksumURL: URL
}

enum FocusUpdate {
    static let repo = "advayc/focus"
    private static let installerQueue = DispatchQueue(label: "com.focus.updater", qos: .utility)
    private static let installerLabel = "local.focusledger.update"
    static let automaticUpdatesKey = "focusAutomaticallyInstallsUpdates"
    private static let lastAutomaticCheckKey = "focusLastAutomaticInstallCheck"
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let retryInterval: TimeInterval = 15 * 60
    static let userAgent = "Focus/\(currentVersion) (+https://github.com/advayc/focus)"

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var canAutomaticallyUpdate: Bool {
        Bundle.main.bundleURL.resolvingSymlinksInPath().path == FocusInstall.installedApp.resolvingSymlinksInPath().path
    }

    /// Who signed a build. Ad-hoc releases have no team.
    enum Trust: Equatable {
        case adHoc
        case team(String)
    }

    enum Decision: Equatable {
        case accept
        case reject(String)
    }

    /// A Developer ID build only accepts that same team, and only after Gatekeeper does.
    /// An ad-hoc build can install the next ad-hoc release from this repository, or move up to a notarized one.
    static func decide(current: Trust, update: Trust, gatekeeperAccepted: Bool) -> Decision {
        switch (current, update) {
        case (.adHoc, .adHoc):
            return .accept
        case (_, .team(let updateTeam)):
            guard gatekeeperAccepted else {
                return .reject("macOS did not accept this update. A signed update has to be notarized.")
            }
            if case .team(let currentTeam) = current, currentTeam != updateTeam {
                return .reject("The update was signed by a different developer.")
            }
            return .accept
        case (.team, .adHoc):
            return .reject("This update is not signed by the same developer.")
        }
    }

    @MainActor static func scheduleAutomaticCheck(canRestart: @escaping @MainActor () -> Bool) {
        guard canAutomaticallyUpdate else { return }
        let lastCheck = UserDefaults.standard.double(forKey: lastAutomaticCheckKey)
        let untilDue = lastCheck + checkInterval - Date().timeIntervalSince1970
        scheduleCheck(after: min(checkInterval, max(12, untilDue)), canRestart: canRestart)
    }

    @MainActor private static func scheduleCheck(after delay: TimeInterval, canRestart: @escaping @MainActor () -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if !automaticUpdatesEnabled {
                scheduleCheck(after: checkInterval, canRestart: canRestart)
                return
            }
            guard canRestart() else {
                scheduleCheck(after: retryInterval, canRestart: canRestart)
                return
            }
            installerQueue.async {
                do {
                    if let release = try latestRelease(), isNewer(release.version, than: currentVersion) {
                        let submitted = try installBlocking(release, automatic: true) {
                            DispatchQueue.main.sync { automaticUpdatesEnabled && canRestart() }
                        }
                        if !submitted {
                            DispatchQueue.main.async { scheduleCheck(after: retryInterval, canRestart: canRestart) }
                            return
                        }
                    }
                } catch {
                    NSLog("Focus automatic update failed: %@", error.localizedDescription)
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastAutomaticCheckKey)
                DispatchQueue.main.async { scheduleCheck(after: checkInterval, canRestart: canRestart) }
            }
        }
    }

    private static var automaticUpdatesEnabled: Bool {
        UserDefaults.standard.object(forKey: automaticUpdatesKey) as? Bool ?? true
    }

    static func latestRelease() throws -> FocusRelease? {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        let data = try urlData(request)
        let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let tag = parsed?["tag_name"] as? String ?? ""
        let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard !version.isEmpty else { return nil }
        let assets = parsed?["assets"] as? [[String: Any]] ?? []
        func asset(_ name: String) -> URL? {
            for item in assets where (item["name"] as? String) == name {
                if let value = item["browser_download_url"] as? String, let url = URL(string: value) { return url }
            }
            return nil
        }
        guard let zip = asset("Focus.zip"), let checksum = asset("Focus.zip.sha256"),
              [zip, checksum].allSatisfy({ $0.scheme == "https" && $0.host == "github.com" &&
                  $0.path.hasPrefix("/\(repo)/releases/download/") }) else { return nil }
        return FocusRelease(version: version, zipURL: zip, checksumURL: checksum)
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let left = numbers(candidate)
        let right = numbers(current)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a > b }
        }
        return false
    }

    static func install(_ release: FocusRelease, completion: @escaping (Error?) -> Void) {
        installerQueue.async {
            do {
                _ = try installBlocking(release, automatic: false, canRestart: { true })
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    private static func installBlocking(_ release: FocusRelease, automatic: Bool, canRestart: () -> Bool) throws -> Bool {
        if (try? run("/bin/launchctl", ["print", "gui/\(getuid())/\(installerLabel)"])) != nil {
            throw FocusBlockError("Focus is already installing an update.")
        }
        let incoming = FocusBlock.supportURL.appendingPathComponent(".update-incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: FocusBlock.supportURL, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: incoming)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        var submitted = false
        defer { if !submitted { try? FileManager.default.removeItem(at: incoming) } }
        let zip = incoming.appendingPathComponent("Focus.zip")
        var zipRequest = URLRequest(url: release.zipURL)
        zipRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        try urlData(zipRequest).write(to: zip, options: .atomic)
        do {
            var checksumRequest = URLRequest(url: release.checksumURL)
            checksumRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            let text = String(decoding: try urlData(checksumRequest), as: UTF8.self)
            let expected = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            let actual = try sha256(of: zip)
            guard !expected.isEmpty, expected.caseInsensitiveCompare(actual) == .orderedSame else {
                throw FocusBlockError("The update download did not match its checksum.")
            }
        }
        let extract = incoming.appendingPathComponent("extract", isDirectory: true)
        try FileManager.default.createDirectory(at: extract, withIntermediateDirectories: true)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, extract.path])
        let app = extract.appendingPathComponent("Focus.app", isDirectory: true)
        guard let candidate = Bundle(url: app),
              candidate.bundleIdentifier == Bundle.main.bundleIdentifier,
              candidate.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == release.version else {
            throw FocusBlockError("The download does not match this Focus release.")
        }
        try verifyUpdate(app)
        let installer = Bundle.main.url(forResource: "install-app", withExtension: "sh")
            ?? app.appendingPathComponent("Contents/Resources/install-app.sh")
        guard FileManager.default.isReadableFile(atPath: installer.path) else {
            throw FocusBlockError("Reinstall Focus from github.com/advayc/focus, then try updating again.")
        }
        let copiedInstaller = incoming.appendingPathComponent("install-app.sh")
        if installer.standardizedFileURL != copiedInstaller.standardizedFileURL {
            try? FileManager.default.removeItem(at: copiedInstaller)
            try FileManager.default.copyItem(at: installer, to: copiedInstaller)
        }
        try run("/bin/chmod", ["755", copiedInstaller.path])
        guard canRestart() else { return false }
        try detachInstall(script: copiedInstaller, app: app, incoming: incoming, automatic: automatic)
        submitted = true
        return true
    }

    private static func verifyUpdate(_ app: URL) throws {
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        let current = signingTeam(at: Bundle.main.bundleURL).map(Trust.team) ?? .adHoc
        let update = signingTeam(at: app).map(Trust.team) ?? .adHoc
        var gatekeeperAccepted = false
        if case .team = update {
            gatekeeperAccepted = (try? run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path])) != nil
        }
        if case .reject(let message) = decide(current: current, update: update, gatekeeperAccepted: gatekeeperAccepted) {
            throw FocusBlockError(message)
        }
    }

    private static func signingTeam(at app: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else { return nil }
        return (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func sha256(of file: URL) throws -> String {
        let output = try run("/usr/bin/shasum", ["-a", "256", file.path])
        return output.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
    }

    private static func numbers(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
    }

    private static func urlData(_ request: URLRequest) throws -> Data {
        var fetched: Data?
        var fetchedError: Error?
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error { fetchedError = error; return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data, (200..<300).contains(status) else {
                fetchedError = FocusBlockError("Could not reach GitHub (HTTP \(status)).")
                return
            }
            fetched = data
        }.resume()
        semaphore.wait()
        if let fetchedError { throw fetchedError }
        return fetched ?? Data()
    }

    @discardableResult
    private static func run(_ launchPath: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        if process.terminationStatus != 0 {
            let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FocusBlockError(message.isEmpty ? "Command failed: \(launchPath)" : message)
        }
        return output
    }

    private static func detachInstall(script: URL, app: URL, incoming: URL, automatic: Bool) throws {
        let log = FocusBlock.supportURL.appendingPathComponent("update.log")
        let command = """
        FOCUS_OPEN="$5" /bin/bash "$1" "$2"
        result=$?
        if [ "$result" -ne 0 ] && [ "$5" = "1" ]; then
            /usr/bin/open -a TextEdit "$3"
        fi
        /bin/rm -rf "$6"
        /bin/launchctl remove "$4"
        exit "$result"
        """
        // The updater must live in another launchd job. Booting out Focus also
        // terminates processes that only detached from its shell with nohup.
        try run("/bin/launchctl", ["submit", "-l", installerLabel, "-o", log.path, "-e", log.path, "--",
                                   "/bin/bash", "-c", command, "focus-update", script.path, app.path, log.path,
                                   installerLabel, automatic ? "0" : "1", incoming.path])
    }


}

struct FocusAboutSettings: View {
    var isDemo: Bool
    @AppStorage(FocusUpdate.automaticUpdatesKey) private var automaticUpdates = true
    @State private var busy = false
    @State private var detail = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Focus \(FocusUpdate.currentVersion)")
            if !isDemo && FocusUpdate.canAutomaticallyUpdate {
                Toggle("Install updates automatically", isOn: $automaticUpdates)
            }
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(busy ? "Updating…" : "Check for updates") { check() }
                .disabled(busy || isDemo)
                .buttonHover()
        }
    }

    private func check() {
        busy = true
        detail = "Checking GitHub for a new release…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let release = try FocusUpdate.latestRelease()
                DispatchQueue.main.async {
                    busy = false
                    guard let release else {
                        detail = "No prebuilt update is published yet."
                        return
                    }
                    if FocusUpdate.isNewer(release.version, than: FocusUpdate.currentVersion) {
                        install(release)
                    } else {
                        detail = "Focus is up to date (\(FocusUpdate.currentVersion))."
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    detail = error.localizedDescription
                }
            }
        }
    }

    private func install(_ release: FocusRelease) {
        busy = true
        detail = "Downloading Focus \(release.version)…"
        FocusUpdate.install(release) { error in
            DispatchQueue.main.async {
                busy = false
                if let error {
                    detail = error.localizedDescription
                } else {
                    detail = "The update is installing. Focus will restart."
                }
            }
        }
    }
}
