import AppKit
import CryptoKit
import Darwin
import Foundation
import Network
import SwiftUI

/// What a signed-in phone or browser is allowed to see. No blocklist, paths, or secrets.
struct FocusProgress: Codable, Equatable {
    var running: Bool
    var paused: Bool
    var name: String
    var mode: String
    var phase: String
    var remainingSeconds: Int
    var round: Int?
    var rounds: Int?
    var completedRounds: Int?

    static let idle = FocusProgress(running: false, paused: false, name: "", mode: "idle", phase: "idle", remainingSeconds: 0, round: nil, rounds: nil, completedRounds: nil)
}

enum FocusProgressBuilder {
    static func current(now: Date, running: Bool, blockPaused: Bool, blockPausedRemaining: TimeInterval, session: Session?, cycle: PomodoroCycle, settings: PomodoroSettings) -> FocusProgress {
        let paused = blockPaused || cycle.isBreakPaused
        let remaining: TimeInterval
        if cycle.phase == .focus && blockPaused {
            remaining = blockPausedRemaining
        } else if let held = cycle.pausedRemaining, cycle.phase.isBreak {
            remaining = held
        } else if cycle.phase == .focus, let session, running {
            remaining = session.plannedEnd.timeIntervalSince(now)
        } else if cycle.isBreakRunning, let end = cycle.breakEnd {
            remaining = end.timeIntervalSince(now)
        } else if cycle.phase == .idle, let session, running {
            remaining = blockPaused ? blockPausedRemaining : session.plannedEnd.timeIntervalSince(now)
        } else {
            remaining = 0
        }
        let active = running || cycle.isBreakRunning || cycle.isActive
        let mode = cycle.isActive ? "pomodoro" : (running ? "block" : "idle")
        let phase = cycle.isActive ? cycle.phase.rawValue : (running ? "focus" : "idle")
        let rounds = settings.roundsBeforeLongBreak
        return FocusProgress(
            running: active && phase != "idle" && phase != "ready",
            paused: paused,
            name: session?.name ?? "",
            mode: mode,
            phase: phase,
            remainingSeconds: max(0, Int(ceil(remaining))),
            round: cycle.isActive ? cycle.round(of: rounds) : nil,
            rounds: cycle.isActive ? rounds : nil,
            completedRounds: cycle.isActive ? cycle.completed : nil
        )
    }
}

/// Recent blocks a signed-in phone can list. Names and times only.
struct FocusStatusHistory: Codable, Equatable {
    var todaySeconds: Int
    var weekSeconds: Int
    var weekBlocks: Int
    var days: [FocusDayTotal]
    var sessions: [FocusSessionRecord]

    static let idle = FocusStatusHistory(todaySeconds: 0, weekSeconds: 0, weekBlocks: 0, days: [], sessions: [])
}

struct FocusDayTotal: Codable, Equatable {
    var label: String
    var seconds: Int
}

struct FocusSessionRecord: Codable, Equatable {
    var name: String
    var startedAt: Int
    var endedAt: Int?
    var seconds: Int
    var active: Bool
}

enum FocusStatusHistoryBuilder {
    static let sessionLimit = 40

    static func current(now: Date, sessions: [Session], calendar: Calendar = .current) -> FocusStatusHistory {
        let todayStart = calendar.startOfDay(for: now)
        let todayEnd = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? now
        let buckets = StatisticsRange.week.buckets(now: now, calendar: calendar)
        let weekStart = buckets[0].start
        let weekEnd = buckets[buckets.count - 1].end
        var dayTotals = Array(repeating: 0.0, count: buckets.count)
        var today: TimeInterval = 0
        for session in sessions {
            let stop = ended(session, now: now)
            today += overlap(session.start, stop, todayStart, todayEnd)
            for index in buckets.indices {
                dayTotals[index] += overlap(session.start, stop, buckets[index].start, buckets[index].end)
            }
        }
        let summary = StatisticsSummary(sessions: sessions, from: weekStart, to: weekEnd, now: now, calendar: calendar)
        let recent = sessions.sorted { $0.start > $1.start }.prefix(sessionLimit).map { record($0, now: now) }
        return FocusStatusHistory(
            todaySeconds: rounded(today),
            weekSeconds: rounded(summary.total),
            weekBlocks: summary.blocks,
            days: zip(buckets, dayTotals).map { bucket, seconds in FocusDayTotal(label: bucket.label, seconds: rounded(seconds)) },
            sessions: Array(recent)
        )
    }

    private static func ended(_ session: Session, now: Date) -> Date {
        session.actualEnd ?? min(now, session.plannedEnd)
    }

    private static func record(_ session: Session, now: Date) -> FocusSessionRecord {
        let stop = ended(session, now: now)
        let active = session.actualEnd == nil
        return FocusSessionRecord(
            name: displayName(session.name),
            startedAt: Int(session.start.timeIntervalSince1970.rounded()),
            endedAt: active ? nil : Int(stop.timeIntervalSince1970.rounded()),
            seconds: rounded(max(0, stop.timeIntervalSince(session.start))),
            active: active
        )
    }

    private static func displayName(_ name: String) -> String {
        let singleLine = name.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let trimmed = singleLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Focus session" }
        return trimmed.count > 120 ? String(trimmed.prefix(120)) : trimmed
    }

    private static func overlap(_ start: Date, _ stop: Date, _ from: Date, _ to: Date) -> TimeInterval {
        max(0, min(stop, to).timeIntervalSince(max(start, from)))
    }

    private static func rounded(_ seconds: TimeInterval) -> Int {
        max(0, Int(seconds.rounded()))
    }
}

enum FocusStatusAuth {
    static let iterations = 120_000
    private static let keyLength = 32

    static func rejection(_ password: String) -> String? {
        if password.count < 8 { return "Use at least 8 characters." }
        if password.count > 128 { return "Use at most 128 characters." }
        if password.contains(where: { $0.isNewline }) { return "Use a single line." }
        return nil
    }

    static func pbkdf2(password: Data, salt: Data, iterations: Int, length: Int = keyLength) -> Data {
        let key = SymmetricKey(data: password)
        let blocks = max(1, (length + 31) / 32)
        var derived = Data()
        for block in 1...blocks {
            var message = Data(salt)
            var index = UInt32(block).bigEndian
            withUnsafeBytes(of: &index) { message.append(contentsOf: $0) }
            var u = Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
            var mixed = u
            if iterations > 1 {
                for _ in 2...iterations {
                    u = Data(HMAC<SHA256>.authenticationCode(for: u, using: key))
                    for offset in mixed.indices { mixed[offset] ^= u[offset] }
                }
            }
            derived.append(mixed)
        }
        return derived.prefix(length)
    }

    static func constantTimeEqual(_ left: Data, _ right: Data) -> Bool {
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(left, right) { difference |= a ^ b }
        return difference == 0
    }

    static func selfTest() {
        let salt = Data("salt".utf8)
        let password = Data("password".utf8)
        precondition(pbkdf2(password: password, salt: salt, iterations: 1).hex == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
        precondition(pbkdf2(password: password, salt: salt, iterations: 4096).hex == "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")
        precondition(rejection("short") != nil && rejection(String(repeating: "a", count: 8)) == nil)
        precondition(!constantTimeEqual(Data([1, 2]), Data([1, 2, 3])))
        precondition(constantTimeEqual(Data([1, 2]), Data([1, 2])))
    }
}

/// Serves the current session on the local network. Nothing answers until a password is saved and sharing is on.
final class FocusStatusServer {
    static let shared = FocusStatusServer()
    static let enabledKey = "focusStatusShare"
    static let port: UInt16 = 4774
    private static let failureLimit = 8
    private static let failureWindow: TimeInterval = 15 * 60
    private static let tokenLifetime: TimeInterval = 12 * 60 * 60

    private let queue = DispatchQueue(label: "focus.status")
    private let cacheLock = NSLock()
    private var cached = FocusProgress.idle
    private var history = FocusStatusHistory.idle
    private var listener: NWListener?
    private var tokens: [String: Date] = [:]
    private var failures: [String: (count: Int, start: Date)] = [:]
    private let authURL: URL
    /// Fires on the main queue when the listener starts or stops.
    var onRunningChange: ((Bool) -> Void)?

    init(authURL: URL? = nil) {
        self.authURL = authURL ?? FocusBlock.supportURL.appendingPathComponent("status-auth.json")
    }

    func update(_ progress: FocusProgress, history: FocusStatusHistory) {
        cacheLock.lock()
        cached = progress
        self.history = history
        cacheLock.unlock()
    }

    func hasPassword() -> Bool { loadRecord() != nil }

    func savePassword(_ password: String) throws {
        if let reason = FocusStatusAuth.rejection(password) { throw FocusBlockError(reason) }
        var generator = SystemRandomNumberGenerator()
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        let hash = FocusStatusAuth.pbkdf2(password: Data(password.utf8), salt: salt, iterations: FocusStatusAuth.iterations)
        let record = AuthRecord(salt: salt.hex, hash: hash.hex, iterations: FocusStatusAuth.iterations)
        try writePrivate(JSONEncoder().encode(record), to: authURL)
        queue.async { [weak self] in self?.tokens.removeAll() }
    }

    func setEnabled(_ enabled: Bool) {
        queue.async { [weak self] in self?.apply(enabled) }
    }

    static func lanAddresses() -> [String] {
        var found: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = cursor {
            if let address = interface.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.pointee.ifa_name)
                if name.hasPrefix("en") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        if ip != "127.0.0.1", !ip.hasPrefix("169.254."), !found.contains(ip) { found.append(ip) }
                    }
                }
            }
            cursor = interface.pointee.ifa_next
        }
        return found
    }

    static func selfTest() {
        FocusStatusAuth.selfTest()
        let now = Date(timeIntervalSince1970: 10_000)
        let session = Session(name: "Math", start: now.addingTimeInterval(-60), plannedEnd: now.addingTimeInterval(90))
        var cycle = PomodoroCycle()
        cycle.begin(now: now)
        cycle.blockStarted()
        let progress = FocusProgressBuilder.current(now: now, running: true, blockPaused: true, blockPausedRemaining: 90, session: session, cycle: cycle, settings: .standard)
        precondition(progress.running && progress.paused && progress.remainingSeconds == 90 && progress.mode == "pomodoro" && progress.phase == "focus" && progress.name == "Math")
        let finished = Session(name: "History", start: now.addingTimeInterval(-7200), plannedEnd: now.addingTimeInterval(-3600), actualEnd: now.addingTimeInterval(-3600))
        let history = FocusStatusHistoryBuilder.current(now: now, sessions: [session, finished])
        precondition(history.sessions.count == 2 && history.sessions[0].active && history.sessions[0].name == "Math" && history.sessions[0].seconds == 60 && history.sessions[0].endedAt == nil)
        precondition(!history.sessions[1].active && history.sessions[1].name == "History" && history.sessions[1].seconds == 3600 && history.sessions[1].endedAt != nil)
        precondition(history.todaySeconds == 3660 && history.weekSeconds == 3660 && history.weekBlocks == 2)
        precondition(history.days.count == 7 && history.days.reduce(0) { $0 + $1.seconds } == 3660)
        let held = FocusStatusHistoryBuilder.current(now: now, sessions: [Session(name: "Held", start: now.addingTimeInterval(-100), plannedEnd: now.addingTimeInterval(-40))])
        precondition(held.sessions[0].active && held.sessions[0].seconds == 60)
        let messy = FocusStatusHistoryBuilder.current(now: now, sessions: [Session(name: "A\nB", start: now.addingTimeInterval(-30), plannedEnd: now)])
        precondition(messy.sessions[0].name == "A B")
        let blank = FocusStatusHistoryBuilder.current(now: now, sessions: [Session(name: "  ", start: now.addingTimeInterval(-10), plannedEnd: now)])
        precondition(blank.sessions[0].name == "Focus session")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("focus-status-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FocusStatusServer(authURL: directory.appendingPathComponent("status-auth.json"))
        try! server.savePassword("correct horse")
        precondition(server.hasPassword())
        do { try server.savePassword("nope"); preconditionFailure("short passwords are rejected") } catch {}
        server.update(progress, history: history)
        let port = server.startForTest()
        precondition(port > 0)
        defer { server.setEnabled(false) }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let denied = request(url: base.appendingPathComponent("api/status"), method: "GET", body: nil, token: nil)
        precondition(denied.status == 401)
        let wrong = request(url: base.appendingPathComponent("api/login"), method: "POST", body: #"{"password":"wrong horse"}"#.data(using: .utf8), token: nil)
        precondition(wrong.status == 401)
        let signedIn = request(url: base.appendingPathComponent("api/login"), method: "POST", body: #"{"password":"correct horse"}"#.data(using: .utf8), token: nil)
        precondition(signedIn.status == 200)
        let token = (try? JSONSerialization.jsonObject(with: signedIn.body) as? [String: Any])?["token"] as? String
        precondition(token?.count == 64)
        let status = request(url: base.appendingPathComponent("api/status"), method: "GET", body: nil, token: token)
        precondition(status.status == 200)
        let payload = try! JSONDecoder().decode(FocusProgress.self, from: status.body)
        precondition(payload == progress)
        let hidden = request(url: base.appendingPathComponent("api/sessions"), method: "GET", body: nil, token: nil)
        precondition(hidden.status == 401)
        let listed = request(url: base.appendingPathComponent("api/sessions"), method: "GET", body: nil, token: token)
        precondition(listed.status == 200)
        let decoded = try! JSONDecoder().decode(FocusStatusHistory.self, from: listed.body)
        precondition(decoded == history)
        precondition(listed.body.range(of: Data("\"id\"".utf8)) == nil && listed.body.range(of: Data("blocklist".utf8)) == nil)
        let page = request(url: base, method: "GET", body: nil, token: nil)
        precondition(page.status == 200 && String(decoding: page.body, as: UTF8.self).contains("Sessions"))
        let script = request(url: base.appendingPathComponent("app.js"), method: "GET", body: nil, token: nil)
        precondition(script.status == 200 && String(decoding: script.body, as: UTF8.self).contains("/api/sessions"))
    }

    private func startForTest() -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        var bound: UInt16 = 0
        queue.async { [weak self] in
            self?.startListener(port: .any) { port in
                bound = port
                ready.signal()
            }
        }
        _ = ready.wait(timeout: .now() + 5)
        return bound
    }

    private static func request(url: URL, method: String, body: Data?, token: String?) -> (status: Int, body: Data) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let ready = DispatchSemaphore(value: 0)
        var status = 0
        var payload = Data()
        URLSession.shared.dataTask(with: request) { data, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            payload = data ?? Data()
            ready.signal()
        }.resume()
        _ = ready.wait(timeout: .now() + 5)
        return (status, payload)
    }

    private struct AuthRecord: Codable {
        var salt: String
        var hash: String
        var iterations: Int
    }

    private func apply(_ enabled: Bool) {
        guard enabled, hasPassword() else {
            listener?.cancel()
            listener = nil
            tokens.removeAll()
            DispatchQueue.main.async { [weak self] in self?.onRunningChange?(false) }
            return
        }
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: Self.port) else { return }
        startListener(port: port, ready: nil)
    }

    private func startListener(port: NWEndpoint.Port, ready: ((UInt16) -> Void)?) {
        do {
            let listener = try NWListener(using: .tcp, on: port)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    DispatchQueue.main.async { self?.onRunningChange?(true) }
                    ready?(listener.port?.rawValue ?? 0)
                case .failed:
                    self?.listener = nil
                    DispatchQueue.main.async { self?.onRunningChange?(false) }
                    ready?(0)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            DispatchQueue.main.async { [weak self] in self?.onRunningChange?(false) }
            ready?(0)
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
        receive(connection, buffer: Data(), timeout: timeout)
    }

    private func receive(_ connection: NWConnection, buffer: Data, timeout: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > 16_384 {
                timeout.cancel()
                self.respond(connection, status: "413 Payload Too Large", body: Data("The request is too large.".utf8))
                return
            }
            if let request = HTTPRequest(buffer) {
                timeout.cancel()
                self.handle(connection, request)
                return
            }
            if isComplete || error != nil { connection.cancel(); return }
            self.receive(connection, buffer: buffer, timeout: timeout)
        }
    }

    private func handle(_ connection: NWConnection, _ request: HTTPRequest) {
        switch (request.method, request.path) {
        case ("GET", "/"):
            respond(connection, status: "200 OK", body: Data(Self.page.utf8), type: "text/html; charset=utf-8")
        case ("GET", "/app.js"):
            respond(connection, status: "200 OK", body: Data(Self.script.utf8), type: "text/javascript; charset=utf-8")
        case ("POST", "/api/login"):
            login(connection, request)
        case ("GET", "/api/status"):
            guard authorized(request) else {
                respond(connection, status: "401 Unauthorized", body: Data(#"{"error":"Sign in required."}"#.utf8), type: "application/json")
                return
            }
            cacheLock.lock()
            let progress = cached
            cacheLock.unlock()
            let body = (try? JSONEncoder().encode(progress)) ?? Data("{}".utf8)
            respond(connection, status: "200 OK", body: body, type: "application/json")
        case ("GET", "/api/sessions"):
            guard authorized(request) else {
                respond(connection, status: "401 Unauthorized", body: Data(#"{"error":"Sign in required."}"#.utf8), type: "application/json")
                return
            }
            cacheLock.lock()
            let snapshot = history
            cacheLock.unlock()
            let body = (try? JSONEncoder().encode(snapshot)) ?? Data("{}".utf8)
            respond(connection, status: "200 OK", body: body, type: "application/json")
        case ("POST", "/api/logout"):
            if let token = bearer(request) { tokens[tokenKey(token)] = nil }
            respond(connection, status: "204 No Content", body: Data())
        default:
            respond(connection, status: "404 Not Found", body: Data("Not found.".utf8))
        }
    }

    private func login(_ connection: NWConnection, _ request: HTTPRequest) {
        let ip = clientAddress(connection)
        let now = Date()
        guard allowLogin(ip: ip, now: now) else {
            respond(connection, status: "429 Too Many Requests", body: Data(#"{"error":"Too many attempts. Wait and try again."}"#.utf8), type: "application/json")
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let password = object["password"] as? String else {
            recordFailure(ip: ip, now: now)
            respond(connection, status: "400 Bad Request", body: Data(#"{"error":"Enter a password."}"#.utf8), type: "application/json")
            return
        }
        guard FocusStatusAuth.rejection(password) == nil, let record = loadRecord(),
              let salt = Data(hex: record.salt), let expected = Data(hex: record.hash),
              (100_000...200_000).contains(record.iterations) else {
            recordFailure(ip: ip, now: now)
            respond(connection, status: "401 Unauthorized", body: Data(#"{"error":"That password is not right."}"#.utf8), type: "application/json")
            return
        }
        let actual = FocusStatusAuth.pbkdf2(password: Data(password.utf8), salt: salt, iterations: record.iterations)
        guard FocusStatusAuth.constantTimeEqual(actual, expected) else {
            recordFailure(ip: ip, now: now)
            respond(connection, status: "401 Unauthorized", body: Data(#"{"error":"That password is not right."}"#.utf8), type: "application/json")
            return
        }
        failures[ip] = nil
        var generator = SystemRandomNumberGenerator()
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
        tokens[tokenKey(token)] = now.addingTimeInterval(Self.tokenLifetime)
        if tokens.count > 8 {
            let oldest = tokens.min { $0.value < $1.value }?.key
            if let oldest { tokens[oldest] = nil }
        }
        let body = try? JSONSerialization.data(withJSONObject: ["token": token])
        respond(connection, status: "200 OK", body: body ?? Data(), type: "application/json")
    }

    private func authorized(_ request: HTTPRequest) -> Bool {
        guard let token = bearer(request) else { return false }
        let key = tokenKey(token)
        guard let expiry = tokens[key] else { return false }
        if expiry < Date() { tokens[key] = nil; return false }
        return true
    }

    private func bearer(_ request: HTTPRequest) -> String? {
        guard let header = request.headers["authorization"], header.lowercased().hasPrefix("bearer ") else { return nil }
        let token = header.dropFirst(7).trimmingCharacters(in: .whitespaces)
        guard token.count == 64, token.allSatisfy({ $0.isHexDigit }) else { return nil }
        return token
    }

    private func tokenKey(_ token: String) -> String {
        Data(SHA256.hash(data: Data(token.utf8))).hex
    }

    private func allowLogin(ip: String, now: Date) -> Bool {
        guard let entry = failures[ip] else { return true }
        if now.timeIntervalSince(entry.start) >= Self.failureWindow { return true }
        return entry.count < Self.failureLimit
    }

    private func recordFailure(ip: String, now: Date) {
        var entry = failures[ip] ?? (0, now)
        if now.timeIntervalSince(entry.start) >= Self.failureWindow { entry = (0, now) }
        entry.count += 1
        failures[ip] = entry
    }

    private func clientAddress(_ connection: NWConnection) -> String {
        switch connection.endpoint {
        case .hostPort(let host, _): return "\(host)"
        default: return "local"
        }
    }

    private func loadRecord() -> AuthRecord? {
        guard let data = try? Data(contentsOf: authURL), let record = try? JSONDecoder().decode(AuthRecord.self, from: data) else { return nil }
        guard (100_000...200_000).contains(record.iterations), Data(hex: record.salt) != nil, Data(hex: record.hash)?.count == 32 else { return nil }
        return record
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".status-auth-\(UUID().uuidString)")
        try data.write(to: temporary, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func respond(_ connection: NWConnection, status: String, body: Data, type: String = "text/plain; charset=utf-8") {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'self'\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }

    private struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data

        init?(_ data: Data) {
            guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            guard let head = String(data: data.subdata(in: 0..<separator.lowerBound), encoding: .utf8) else { return nil }
            var lines = head.split(separator: "\r\n", omittingEmptySubsequences: false).makeIterator()
            guard let start = lines.next() else { return nil }
            let parts = start.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            method = String(parts[0])
            path = String(parts[1].split(separator: "?", maxSplits: 1).first ?? parts[1])
            var headers: [String: String] = [:]
            while let line = lines.next(), !line.isEmpty {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let length = Int(headers["content-length"] ?? "0") ?? -1
            guard (0...4096).contains(length) else { return nil }
            let startIndex = separator.upperBound
            guard data.count >= startIndex + length else { return nil }
            self.headers = headers
            body = data.subdata(in: startIndex..<(startIndex + length))
        }
    }

    private static let page = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="theme-color" content="#121417">
    <title>Focus</title>
    <style>
      :root { color-scheme: dark; }
      body { margin: 0; min-height: 100vh; background: #121417; color: #f3f0e8; font-family: ui-sans-serif, system-ui, sans-serif; padding: env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left); }
      main { width: min(520px, calc(100% - 32px)); margin: 0 auto; padding: 28px 0 48px; }
      h1, h2 { font-size: 13px; letter-spacing: 0.16em; text-transform: uppercase; font-weight: 650; color: #9a958c; margin: 0; }
      h1 { margin-bottom: 22px; }
      h2 { margin: 28px 0 4px; }
      .time { font-variant-numeric: tabular-nums; font-size: clamp(64px, 16vw, 88px); line-height: 0.95; font-weight: 560; letter-spacing: -0.045em; margin: 8px 0 0; }
      .name { margin: 14px 0 0; font-size: 20px; }
      .meta { margin: 6px 0 0; color: #9a958c; }
      form { display: grid; gap: 12px; }
      input, button { font: inherit; border-radius: 12px; padding: 12px 14px; }
      input { border: 1px solid #2c3036; background: #1b1e23; color: inherit; }
      button { border: 0; background: #2f6fed; color: white; font-weight: 650; }
      .ghost { margin-top: 22px; padding: 0; background: transparent; color: #9a958c; }
      .error { color: #ff8f80; min-height: 1.2em; font-size: 14px; margin: 0; }
      .stats { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; margin-top: 28px; }
      .stats div { background: #1b1e23; border-radius: 12px; padding: 12px; }
      .stat { margin: 0; font-variant-numeric: tabular-nums; font-size: 20px; font-weight: 620; }
      .days { display: grid; grid-template-columns: repeat(7, 1fr); gap: 6px; align-items: end; height: 84px; margin-top: 16px; }
      .days div { display: flex; flex-direction: column; justify-content: flex-end; align-items: center; height: 100%; gap: 6px; }
      .bar { width: 100%; background: #2f6fed; border-radius: 4px 4px 2px 2px; min-height: 2px; }
      .days span { font-size: 11px; color: #9a958c; }
      ul { list-style: none; margin: 8px 0 0; padding: 0; }
      li { display: grid; grid-template-columns: 1fr auto; column-gap: 12px; padding: 12px 0; border-top: 1px solid #2c3036; }
      .session-name { margin: 0; font-size: 16px; }
      .when { margin: 4px 0 0; color: #9a958c; font-size: 13px; }
      .session-length { margin: 0; align-self: center; font-variant-numeric: tabular-nums; color: #c8c3b8; }
      .mark { color: #8eb6ff; }
    </style>
    </head>
    <body>
    <main>
      <h1>Focus</h1>
      <form id="login">
        <input id="password" type="password" autocomplete="current-password" placeholder="Password" required>
        <button type="submit">Show sessions</button>
        <p id="error" class="error"></p>
      </form>
      <section id="live" hidden>
        <p id="phase" class="meta"></p>
        <p id="time" class="time">Ready</p>
        <p id="name" class="name"></p>
        <p id="meta" class="meta"></p>
        <div class="stats">
          <div><p id="today" class="stat">0m</p><p class="meta">Today</p></div>
          <div><p id="week" class="stat">0m</p><p class="meta">This week</p></div>
          <div><p id="blocks" class="stat">0</p><p class="meta">Blocks</p></div>
        </div>
        <div id="days" class="days"></div>
        <h2>Sessions</h2>
        <p id="empty" class="meta" hidden>Completed study blocks will appear here.</p>
        <ul id="sessions"></ul>
        <button id="signout" class="ghost" type="button">Sign out</button>
      </section>
    </main>
    <script src="/app.js"></script>
    </body>
    </html>
    """

    private static let script = """
    const phaseNames = { focus: "Focus", shortBreak: "Short break", longBreak: "Long break", ready: "Ready", idle: "Ready" };
    const login = document.getElementById("login");
    const live = document.getElementById("live");
    const error = document.getElementById("error");
    const sessionList = document.getElementById("sessions");
    const dayChart = document.getElementById("days");
    let snapshot = null;
    let received = 0;
    let history = null;
    let historyAt = 0;
    let nextHistory = 0;

    function text(id, value) { document.getElementById(id).textContent = value; }
    function clock(seconds) {
      const whole = Math.max(0, seconds);
      const hours = Math.floor(whole / 3600);
      const minutes = Math.floor((whole % 3600) / 60);
      const rest = String(whole % 60).padStart(2, "0");
      return hours > 0 ? hours + ":" + String(minutes).padStart(2, "0") + ":" + rest : String(minutes).padStart(2, "0") + ":" + rest;
    }
    function duration(seconds) {
      const minutes = Math.floor(Math.max(0, seconds) / 60);
      const hours = Math.floor(minutes / 60);
      return hours ? hours + "h " + (minutes % 60) + "m" : minutes + "m";
    }
    function drift() {
      if (!history || !history.sessions.some((session) => session.active)) return 0;
      if (snapshot && snapshot.paused) return 0;
      return (performance.now() - historyAt) / 1000;
    }
    function when(session) {
      const start = new Date(session.startedAt * 1000);
      const date = start.toLocaleDateString(undefined, { month: "short", day: "numeric" });
      const time = start.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
      if (session.active || session.endedAt == null) return date + " · " + time + " · In progress";
      const end = new Date(session.endedAt * 1000);
      const endText = start.toDateString() === end.toDateString()
        ? end.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" })
        : end.toLocaleString(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
      return date + " · " + time + " – " + endText;
    }
    function showLogin(message) {
      sessionStorage.removeItem("focusToken");
      snapshot = null;
      history = null;
      nextHistory = 0;
      live.hidden = true;
      login.hidden = false;
      error.textContent = message || "";
    }
    function render() {
      if (!snapshot) return;
      const elapsed = snapshot.paused ? 0 : (performance.now() - received) / 1000;
      const seconds = Math.max(0, snapshot.remainingSeconds - elapsed);
      const phase = phaseNames[snapshot.phase] || "Focus";
      text("phase", snapshot.paused ? phase + " · paused" : (snapshot.running ? phase : "Ready"));
      text("time", snapshot.running || snapshot.paused ? clock(Math.ceil(seconds)) : "Ready");
      text("name", snapshot.name && snapshot.name !== "Focus session" ? snapshot.name : "");
      const active = history && history.sessions.find((session) => session.active);
      const started = active ? "Started " + new Date(active.startedAt * 1000).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" }) : "";
      const round = snapshot.round && snapshot.rounds ? "Round " + snapshot.round + " of " + snapshot.rounds : "";
      text("meta", [round, started].filter(Boolean).join(" · "));
    }
    function renderHistory() {
      if (!history) return;
      const extra = drift();
      text("today", duration(history.todaySeconds + extra));
      text("week", duration(history.weekSeconds + extra));
      text("blocks", String(history.weekBlocks));
      const largest = history.days.reduce((max, day) => Math.max(max, day.seconds), 0);
      dayChart.textContent = "";
      history.days.forEach((day) => {
        const column = document.createElement("div");
        const bar = document.createElement("div");
        bar.className = "bar";
        const share = day.seconds > 0 && largest > 0 ? Math.max(4, Math.round((day.seconds / largest) * 100)) : 0;
        bar.style.height = share + "%";
        const label = document.createElement("span");
        label.textContent = day.label;
        column.appendChild(bar);
        column.appendChild(label);
        dayChart.appendChild(column);
      });
      const sessions = history.sessions || [];
      document.getElementById("empty").hidden = sessions.length > 0;
      sessionList.textContent = "";
      sessions.forEach((session) => {
        const item = document.createElement("li");
        const title = document.createElement("p");
        title.className = "session-name";
        title.textContent = session.name || "Focus session";
        if (session.active) {
          const mark = document.createElement("span");
          mark.className = "mark";
          mark.textContent = " · Active";
          title.appendChild(mark);
        }
        const detail = document.createElement("p");
        detail.className = "when";
        detail.textContent = when(session);
        const length = document.createElement("p");
        length.className = "session-length";
        length.textContent = duration(session.seconds + (session.active ? extra : 0));
        item.appendChild(title);
        item.appendChild(length);
        item.appendChild(detail);
        sessionList.appendChild(item);
      });
    }
    async function refresh() {
      const token = sessionStorage.getItem("focusToken");
      if (!token) return;
      const response = await fetch("/api/status", { headers: { Authorization: "Bearer " + token }, cache: "no-store" });
      if (response.status === 401) { showLogin("Sign in again."); return; }
      if (!response.ok) return;
      snapshot = await response.json();
      received = performance.now();
      login.hidden = true;
      live.hidden = false;
      render();
      if (performance.now() >= nextHistory) await loadHistory(token);
    }
    async function loadHistory(token) {
      const response = await fetch("/api/sessions", { headers: { Authorization: "Bearer " + token }, cache: "no-store" });
      if (response.status === 401) { showLogin("Sign in again."); return; }
      if (!response.ok) return;
      history = await response.json();
      historyAt = performance.now();
      nextHistory = historyAt + 15000;
      renderHistory();
    }
    login.addEventListener("submit", async (event) => {
      event.preventDefault();
      error.textContent = "";
      const password = document.getElementById("password").value;
      const response = await fetch("/api/login", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ password }) });
      const payload = await response.json().catch(() => ({}));
      if (!response.ok) { error.textContent = payload.error || "Could not sign in."; return; }
      sessionStorage.setItem("focusToken", payload.token);
      document.getElementById("password").value = "";
      nextHistory = 0;
      refresh();
    });
    document.getElementById("signout").addEventListener("click", async () => {
      const token = sessionStorage.getItem("focusToken");
      if (token) await fetch("/api/logout", { method: "POST", headers: { Authorization: "Bearer " + token } });
      showLogin("");
    });
    if (sessionStorage.getItem("focusToken")) refresh();
    setInterval(() => { if (!sessionStorage.getItem("focusToken")) return; render(); renderHistory(); refresh(); }, 1000);
    """
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}

struct FocusStatusSettings: View {
    var disabled: Bool
    @AppStorage(FocusStatusServer.enabledKey) private var share = false
    @State private var password = ""
    @State private var confirm = ""
    @State private var message = ""
    @State private var passwordSaved = false
    @State private var addresses: [String] = []

    var body: some View {
        Toggle("Share live progress", isOn: $share)
            .disabled(disabled || !passwordSaved)
            .onChange(of: share) { enabled in
                FocusStatusServer.shared.setEnabled(enabled && passwordSaved)
            }
        Text("Open the page on your phone or another computer on the same Wi-Fi. It asks for this password before it shows the active session and your recent blocks.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        SecureField("Password", text: $password)
        SecureField("Confirm password", text: $confirm)
        Button("Save password") { save() }
            .disabled(disabled)
            .buttonHover()
        if !message.isEmpty {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        if share && passwordSaved {
            VStack(alignment: .leading, spacing: 4) {
                link("This Mac", "http://127.0.0.1:\(FocusStatusServer.port)")
                ForEach(addresses, id: \.self) { address in
                    link("On your Wi-Fi", "http://\(address):\(FocusStatusServer.port)")
                }
            }
            Button("Copy Wi-Fi link") { copyLink() }
                .disabled(addresses.isEmpty)
                .buttonHover()
        }
        Text("The password travels on your local network, so use one you don't use anywhere else. Focus stores only a hash on this Mac.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear {
                passwordSaved = FocusStatusServer.shared.hasPassword()
                addresses = FocusStatusServer.lanAddresses()
            }
    }

    private func link(_ title: String, _ url: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(url).font(.caption.monospaced()).textSelection(.enabled)
        }
    }

    private func save() {
        guard password == confirm else { message = "Those passwords don't match."; return }
        do {
            try FocusStatusServer.shared.savePassword(password)
            password = ""
            confirm = ""
            passwordSaved = true
            message = "Password saved."
            if share { FocusStatusServer.shared.setEnabled(true) }
        } catch {
            message = error.localizedDescription
        }
    }

    private func copyLink() {
        guard let address = addresses.first else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("http://\(address):\(FocusStatusServer.port)", forType: .string)
        message = "Link copied."
    }
}
