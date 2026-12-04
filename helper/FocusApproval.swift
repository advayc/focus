import Foundation
import Security
import SwiftUI

struct FocusApprovalTicket: Codable {
    let id: String
    let commitment: String
}

private struct FocusApprovalResponse: Decodable {
    enum State: String, Decodable { case ready, pending, approved, denied, failed }
    let state: State
    let proof: String?
}

private final class ApprovalNetwork: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class FocusApproval: ObservableObject {
    static let shared = FocusApproval()
    static let originKey = "focusApprovalOrigin"
    private static let pendingKey = "focusApprovalPendingTicket"
    private static let keychainQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.controltrack.tracker.stop-approval",
        kSecAttrAccount as String: "device",
    ]
    private static let network = URLSession(configuration: .ephemeral, delegate: ApprovalNetwork(), delegateQueue: nil)

    @Published private(set) var message = ""
    @Published private(set) var waiting = false
    @Published private(set) var decided = false
    private var activeID: String?
    private var task: Task<Void, Never>?

    static func validatedOrigin(_ input: String) throws -> URL {
        guard let parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else {
            throw FocusBlockError("Enter the approval service’s HTTPS address.")
        }
        return url
    }

    private static func readToken() throws -> String {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        var output: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &output) == errSecSuccess,
              let data = output as? Data, let token = String(data: data, encoding: .utf8) else {
            throw FocusBlockError("Add the device token in Stop Approval settings.")
        }
        return token
    }

    static func configure(origin: String, token: String) throws {
        let url = try validatedOrigin(origin)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            guard trimmed.count >= 32, trimmed.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
                throw FocusBlockError("Enter the device token from your approval service.")
            }
            let value: [String: Any] = [
                kSecValueData as String: Data(trimmed.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            let status = SecItemUpdate(keychainQuery as CFDictionary, value as CFDictionary)
            if status == errSecItemNotFound {
                let query = keychainQuery.merging(value) { original, _ in original }
                guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
                    throw FocusBlockError("Focus could not save the device token to Keychain.")
                }
            } else if status != errSecSuccess {
                throw FocusBlockError("Focus could not update the device token in Keychain.")
            }
        } else {
            _ = try readToken()
        }
        UserDefaults.standard.set(url.absoluteString, forKey: originKey)
    }

    static func disconnect() throws {
        let status = SecItemDelete(keychainQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw FocusBlockError("Focus could not remove the device token from Keychain.")
        }
        UserDefaults.standard.removeObject(forKey: originKey)
        UserDefaults.standard.removeObject(forKey: pendingKey)
    }

    static func prepare() async throws -> FocusApprovalTicket? {
        guard let origin = UserDefaults.standard.string(forKey: originKey), !origin.isEmpty else { return nil }
        let ticket: FocusApprovalTicket = try await call("POST", path: ["tickets"])
        guard isHex(ticket.id, count: 32), isHex(ticket.commitment, count: 64) else {
            throw FocusBlockError("The approval service returned an invalid ticket.")
        }
        return ticket
    }

    func reconcile(id: String?) {
        guard id != activeID else { return }
        task?.cancel()
        task = nil
        activeID = id
        waiting = false
        decided = false
        message = ""
        if let id, UserDefaults.standard.string(forKey: Self.pendingKey) == id {
            follow(id: id, sendEmail: false)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        }
    }

    func request(id: String) {
        guard Self.isHex(id, count: 32) else { return }
        reconcile(id: id)
        guard task == nil, !waiting, !decided else { return }
        UserDefaults.standard.set(id, forKey: Self.pendingKey)
        follow(id: id, sendEmail: true)
    }

    private func follow(id: String, sendEmail: Bool) {
        waiting = true
        message = sendEmail ? "Sending approval request…" : "Checking approval…"
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.task = nil
                    self.waiting = false
                }
            }

            var consecutiveFailures = 0
            var shouldSend = sendEmail
            while !Task.isCancelled {
                do {
                    let result: FocusApprovalResponse = if shouldSend {
                        try await Self.call("POST", path: ["tickets", id, "request"])
                    } else {
                        try await Self.call("GET", path: ["tickets", id])
                    }
                    try Task.checkCancellation()
                    switch result.state {
                    case .pending:
                        self.message = "Waiting for approval…"
                    case .approved:
                        guard let proof = result.proof else {
                            throw FocusBlockError("The approval service did not return a valid receipt.")
                        }
                        try self.applyProof(proof, id: id)
                        self.decided = true
                        self.message = "Approved. Focus is ending this block…"
                        return
                    case .denied, .failed, .ready:
                        self.decided = result.state != .ready
                        self.message = switch result.state {
                        case .denied: "The approver declined. This block will finish at its scheduled time."
                        case .failed: "The service could not send the approval email."
                        default: "The request was never sent. Try again."
                        }
                        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
                        return
                    }
                    consecutiveFailures = 0
                } catch is CancellationError {
                    return
                } catch {
                    consecutiveFailures += 1
                    self.message = error.localizedDescription
                    if consecutiveFailures >= 3 { return }
                }
                shouldSend = false
                do { try await Task.sleep(for: .seconds(20), tolerance: .seconds(2)) }
                catch { return }
            }
        }
    }

    private func applyProof(_ proof: String, id: String) throws {
        guard Self.isHex(proof, count: 64),
              let status = try FocusBlock.readStatus(), status.approvalID == id, status.isActive(at: .now) else {
            throw FocusBlockError("The approval no longer matches the active block.")
        }
        try Data(proof.utf8).write(to: FocusBlock.statusURL.deletingLastPathComponent()
            .appendingPathComponent("block-approval"), options: .atomic)
    }

    private static func call<Response: Decodable>(_ method: String, path: [String]) async throws -> Response {
        let origin = try validatedOrigin(UserDefaults.standard.string(forKey: originKey) ?? "")
        let url = (["v1"] + path).reduce(origin) { $0.appendingPathComponent($1) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer " + (try readToken()), forHTTPHeaderField: "Authorization")
        let (data, response) = try await network.data(for: request)
        guard data.count <= 8_192, let http = response as? HTTPURLResponse else {
            throw FocusBlockError("Invalid response from the approval service.")
        }
        if http.statusCode == 401 { throw FocusBlockError("The device token was rejected.") }
        if http.statusCode == 429 { throw FocusBlockError("The approval email limit was reached. Try again later.") }
        if http.statusCode == 404 { throw FocusBlockError("This approval ticket has expired.") }
        guard http.statusCode == 200 else { throw FocusBlockError("The approval service is unavailable.") }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private static func isHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct FocusApprovalButton: View {
    let id: String
    @ObservedObject private var approval = FocusApproval.shared

    var body: some View {
        VStack(spacing: 4) {
            Button("Request Early Stop") { approval.request(id: id) }
                .controlSize(.small)
                .disabled(approval.waiting || approval.decided)
            if !approval.message.isEmpty {
                Text(approval.message).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }
}

struct FocusApprovalSettings: View {
    var disabled: Bool
    @AppStorage(FocusApproval.originKey) private var savedOrigin = ""
    @State private var origin = ""
    @State private var token = ""
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Approval service URL", text: $origin, prompt: Text("https://approval.example.com"))
            SecureField("Device token", text: $token)
            HStack {
                Button("Save") {
                    do {
                        try FocusApproval.configure(origin: origin, token: token)
                        token = ""
                        feedback = "Approval is enabled for your next block."
                    } catch { feedback = error.localizedDescription }
                }
                if !savedOrigin.isEmpty {
                    Button("Disconnect") {
                        do {
                            try FocusApproval.disconnect()
                            origin = ""
                            token = ""
                            feedback = "Stop approval is disconnected."
                        } catch { feedback = error.localizedDescription }
                    }
                }
            }
            if !feedback.isEmpty {
                Text(feedback).font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(disabled)
        .onAppear { origin = savedOrigin }
    }
}
