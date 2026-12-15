import AppKit
import Foundation
import SwiftUI

/// Loads and caches website favicons for the blocklist editor.
@MainActor
enum SiteIconStore {
    private static var memory: [String: NSImage] = [:]
    private static var missing: Set<String> = []
    private static var pending: [String: Task<Data?, Never>] = [:]

    /// Maps a blocklist entry to the host used for icon lookup.
    /// "instagram" becomes "instagram.com" and "https://www.reddit.com/r/x" becomes "reddit.com".
    nonisolated static func host(for site: String) -> String? {
        var text = site.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        if let end = text.firstIndex(where: { "/?#".contains($0) }) { text = String(text[..<end]) }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if let colon = text.firstIndex(of: ":") { text = String(text[..<colon]) }
        while text.hasPrefix("*.") { text.removeFirst(2) }
        while text.hasSuffix(".") { text.removeLast() }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-.")
        guard !text.isEmpty, text.allSatisfy({ allowed.contains($0) }) else { return nil }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") }) else { return nil }
        return labels.count == 1 ? "\(text).com" : text
    }

    static func cached(for host: String) -> NSImage? {
        if let image = memory[host] { return image }
        guard let data = try? Data(contentsOf: file(for: host)), let image = NSImage(data: data) else { return nil }
        memory[host] = image
        return image
    }

    static func icon(for host: String) async -> NSImage? {
        if let image = cached(for: host) { return image }
        if missing.contains(host) { return nil }
        let task: Task<Data?, Never>
        if let existing = pending[host] {
            task = existing
        } else {
            task = Task<Data?, Never> { await download(host) }
            pending[host] = task
        }
        let data = await task.value
        pending[host] = nil
        if let image = memory[host] { return image }
        guard let data, let image = NSImage(data: data) else {
            missing.insert(host)
            return nil
        }
        memory[host] = image
        return image
    }

    nonisolated private static func download(_ host: String) async -> Data? {
        guard let encoded = host.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) else { return nil }
        // A favicon service still works while the site itself is blocked.
        let sources = [
            "https://www.google.com/s2/favicons?domain=\(encoded)&sz=64",
            "https://icons.duckduckgo.com/ip3/\(encoded).ico",
        ]
        for source in sources {
            guard let url = URL(string: source) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 6)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let png = pngData(data) else { continue }
            store(png, host: host)
            return png
        }
        return nil
    }

    nonisolated private static func pngData(_ data: Data) -> Data? {
        guard let image = NSImage(data: data), let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    nonisolated private static func store(_ data: Data, host: String) {
        let destination = file(for: host)
        try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: destination, options: .atomic)
    }

    nonisolated private static func file(for host: String) -> URL {
        let safe = String(host.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Focus Ledger/SiteIcons", isDirectory: true)
            .appendingPathComponent("\(safe).png")
    }

    nonisolated static func selfTest() {
        precondition(host(for: "instagram") == "instagram.com")
        precondition(host(for: "facebook") == "facebook.com")
        precondition(host(for: "x.com") == "x.com")
        precondition(host(for: "www.linkedin.com") == "linkedin.com")
        precondition(host(for: "https://www.reddit.com/r/swift?x=1") == "reddit.com")
        precondition(host(for: "  Netflix.com:443/ ") == "netflix.com")
        precondition(host(for: "*.tiktok.com") == "tiktok.com")
        precondition(host(for: "dmoj.ca.") == "dmoj.ca")
        precondition(host(for: "") == nil)
        precondition(host(for: "   ") == nil)
        precondition(host(for: "bad host") == nil)
        precondition(host(for: "a..b") == nil)
    }
}

/// A website's favicon, falling back to a globe while loading or when none exists.
struct SiteIconView: View {
    let site: String
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
            }
        }
        .task(id: site) {
            guard let host = SiteIconStore.host(for: site) else { image = nil; return }
            image = SiteIconStore.cached(for: host)
            if image == nil { image = await SiteIconStore.icon(for: host) }
        }
    }
}
