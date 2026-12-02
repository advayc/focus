import AppKit
import Foundation
import SwiftUI

struct FocusRelease {
    var version: String
    var zipURL: URL
    var checksumURL: URL?
}

enum FocusUpdate {
    static let repo = "advayc/focus"
    static let userAgent = "Focus/\(currentVersion) (+https://github.com/advayc/focus)"

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static func scheduleAutomaticCheck() {
        let defaults = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        let last = defaults.double(forKey: "focusLastUpdateCheck")
        if last > 0, now - last < 24 * 60 * 60 { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12) {
            defaults.set(Date().timeIntervalSince1970, forKey: "focusLastUpdateCheck")
            do {
                guard let release = try latestRelease(), isNewer(release.version, than: currentVersion) else { return }
                DispatchQueue.main.async { prompt(for: release) }
            } catch {
                NSLog("Focus update check failed: %@", error.localizedDescription)
            }
        }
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
        guard let zip = asset("Focus.zip") else { return nil }
        return FocusRelease(version: version, zipURL: zip, checksumURL: asset("Focus.zip.sha256"))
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
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try installBlocking(release)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    private static func prompt(for release: FocusRelease) {
        let alert = NSAlert()
        alert.messageText = "Focus \(release.version) is available"
        alert.informativeText = "You have \(currentVersion). The update installs in place and restarts Focus. Your sessions stay on this Mac."
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        install(release) { error in
            DispatchQueue.main.async {
                if let error { NSAlert(error: error).runModal() }
            }
        }
    }

    private static func installBlocking(_ release: FocusRelease) throws {
        let incoming = FocusBlock.supportURL.appendingPathComponent(".update-incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: FocusBlock.supportURL, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: incoming)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let zip = incoming.appendingPathComponent("Focus.zip")
        var zipRequest = URLRequest(url: release.zipURL)
        zipRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        try urlData(zipRequest).write(to: zip, options: .atomic)
        if let checksumURL = release.checksumURL {
            var checksumRequest = URLRequest(url: checksumURL)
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
        guard let app = firstApp(in: extract) else { throw FocusBlockError("The update did not contain Focus.app.") }
        let installer = Bundle.main.url(forResource: "install-app", withExtension: "sh")
            ?? extract.appendingPathComponent("install-app.sh")
        guard FileManager.default.isReadableFile(atPath: installer.path) else {
            throw FocusBlockError("Reinstall Focus from github.com/advayc/focus, then try updating again.")
        }
        let copiedInstaller = incoming.appendingPathComponent("install-app.sh")
        if installer.standardizedFileURL != copiedInstaller.standardizedFileURL {
            try? FileManager.default.removeItem(at: copiedInstaller)
            try FileManager.default.copyItem(at: installer, to: copiedInstaller)
        }
        try run("/bin/chmod", ["755", copiedInstaller.path])
        try detachInstall(script: copiedInstaller, app: app)
    }

    private static func firstApp(in directory: URL) -> URL? {
        let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "app" { enumerator?.skipDescendants(); return url }
        }
        return nil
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
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? output
            let message = err.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FocusBlockError(message.isEmpty ? "Command failed: \(launchPath)" : message)
        }
        return output
    }

    private static func detachInstall(script: URL, app: URL) throws {
        let log = FocusBlock.supportURL.appendingPathComponent("update.log")
        let command = "nohup /bin/bash \(shellQuote(script.path)) \(shellQuote(app.path)) >\(shellQuote(log.path)) 2>&1 &"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw FocusBlockError("Could not start the updater.")
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct FocusAboutSettings: View {
    var isDemo: Bool
    @State private var busy = false
    @State private var detail = ""
    @State private var pending: FocusRelease?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Focus \(FocusUpdate.currentVersion)")
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let pending {
                Button("Install \(pending.version)…") { install(pending) }
                    .disabled(busy || isDemo)
                    .buttonHover()
            } else {
                Button(busy ? "Checking…" : "Check for updates") { check() }
                    .disabled(busy || isDemo)
                    .buttonHover()
            }
        }
    }

    private func check() {
        busy = true
        detail = ""
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let release = try FocusUpdate.latestRelease()
                DispatchQueue.main.async {
                    busy = false
                    guard let release else {
                        pending = nil
                        detail = "No prebuilt update is published yet."
                        return
                    }
                    if FocusUpdate.isNewer(release.version, than: FocusUpdate.currentVersion) {
                        pending = release
                        detail = "Version \(release.version) is available."
                    } else {
                        pending = nil
                        detail = "Focus is up to date (\(FocusUpdate.currentVersion))."
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    pending = nil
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
