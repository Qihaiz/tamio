
//
//  ChatGPTPlanAuth.swift
//  TamioMobile
//
//  Sign in with ChatGPT (official open-source flow) for ChatGPT plan usage.
//
//  Docs: https://developers.openai.com/siwc/token-sharing-open-source/sign-in
//  and https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference
//
//  What this does, in the order the docs prescribe:
//  1. Persists one stable `ext_agent_host_id` (urn:uuid:…) for this device.
//  2. Starts an HTTP loopback listener on 127.0.0.1 (1455, then 54321,
//     then an ephemeral port) *before* opening the browser.
//  3. Opens https://auth.openai.com/api/accounts/authorize in an in-app
//     Safari view with client_id=dynamic_agent_client (first registration),
//     agent_name_hint=Tamio, PKCE S256, fresh state + nonce, and the plan
//     scopes (openid profile email offline_access resource.invoke
//     chatgpt.tokens.use.direct, resource=https://api.openai.com/v1).
//  4. Validates state on the callback, keeps the issued client_id the
//     callback returns (never dynamic_agent_client), and exchanges the code
//     at https://auth.openai.com/api/accounts/oauth/token.
//  5. Validates the ID token: issuer, audience (issued client ID),
//     expiration, nonce, and — when OpenAI's JWKS can be reached — its
//     RS256 signature. See `validateIDToken` for the one honest limitation:
//     if the JWKS endpoint is unreachable (for example behind a network
//     that blocks auth.openai.com), the token is still checked for issuer,
//     audience, expiration and nonce, but the signature cannot be verified
//     and the account record says so (`idTokenSignatureVerified == false`).
//  6. Stores the credential record in the iOS Keychain only
//     (service sb.moe.tamio.ai.chatgpt-plan) — never in UserDefaults and
//     never in a backup file. Tokens, codes and verifiers are never logged.
//  7. Refreshes the access token (1h) from the rotating refresh token
//     (30d) before inference, and once on a 401.
//
//  Plan tokens are only good for the public Responses API
//  (POST https://api.openai.com/v1/responses, store=false, stream=true).
//  They do not work as Chat Completions API keys, which is why Tamio gains
//  a separate `openAIResponses` wire format next to this file.
//

import CryptoKit
import Foundation
import Keychain
import Network
import SafariServices
import Security
import UIKit

// MARK: - Errors

nonisolated enum ChatGPTPlanError: LocalizedError, Sendable {
    case notSignedIn
    case planUsageNotEnabled
    case invalidState
    case accessDenied
    case cancelled
    case timeout
    case listenerFailed(String)
    case tokenExchangeFailed(String)
    case invalidIDToken(String)
    case refreshFailed

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return String(localized: "Not signed in with ChatGPT. Use “Continue with ChatGPT” in AI Providers.")
        case .planUsageNotEnabled:
            return String(localized: "ChatGPT plan use isn’t enabled for this account. In ChatGPT, open Settings → Usage and allow this app, or use a Plus, Pro or Team account with plan usage turned on.")
        case .invalidState:
            return String(localized: "The sign-in reply did not match this attempt. Please try signing in again.")
        case .accessDenied:
            return String(localized: "Sign-in was declined in the browser. No ChatGPT account was connected.")
        case .cancelled:
            return String(localized: "Sign-in was cancelled.")
        case .timeout:
            return String(localized: "Sign-in timed out waiting for the browser to return. Please try again.")
        case .listenerFailed(let detail):
            return String(localized: "Could not start the sign-in callback listener: \(detail)")
        case .tokenExchangeFailed(let detail):
            return String(localized: "ChatGPT sign-in failed: \(detail)")
        case .invalidIDToken(let detail):
            return String(localized: "ChatGPT returned an ID token that could not be verified: \(detail)")
        case .refreshFailed:
            return String(localized: "Your ChatGPT sign-in expired. Please sign in again with ChatGPT.")
        }
    }
}

// MARK: - Stored Account Record (Keychain only)

/// One verified ChatGPT account registration. Kept as a single JSON blob in
/// the Keychain; the issued client ID is the registration identity, so a
/// record is never shared between accounts.
struct ChatGPTPlanAccount: Codable, Sendable, Equatable {
    var clientID: String
    var email: String
    var subject: String
    var idToken: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var scopes: [String]
    /// False when the ID token's signature could not be checked because
    /// OpenAI's JWKS endpoint was unreachable at sign-in time. The issuer,
    /// audience, expiration and nonce were still verified.
    var idTokenSignatureVerified: Bool
    var savedAt: Date

    var planUsageEnabled: Bool { scopes.contains("chatgpt.tokens.use.direct") }
    var isAccessTokenExpired: Bool { expiresAt <= Date() }
    /// True when the access token runs out within the next two minutes.
    var needsRefresh: Bool { expiresAt.timeIntervalSinceNow < 120 }
}

/// One-shot flag safe to touch from the listener queue (Swift 6 rejects a
/// captured `var` mutated in concurrently-executing code).
private final class ChatGPTPlanResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    /// Returns true the first time it is called, false afterwards.
    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}

// MARK: - Loopback Callback Listener

/// A tiny HTTP server on 127.0.0.1 that serves one purpose: catching the
/// OAuth callback `GET /auth/callback?code=…&state=…&client_id=…`.
/// It answers every callback request with a small “you can go back to
/// Tamio” page so the browser does not hang on a dead connection.
// @unchecked Sendable: every mutable field is only touched under `lock`
// (the listener itself is also only ever read through it), except the
// immutable dispatch queue.
//
// Internal (not private) so the Codex sign-in in CodexPlanAuth.swift can
// reuse the same listener: the Codex redirect is fixed to
// localhost:1455, so it calls `start(on:)` with that exact port instead
// of the 1455 → 54321 → ephemeral fallback in `start()`.
final class ChatGPTPlanLoopbackServer: @unchecked Sendable {
    struct Callback: Sendable {
        var code: String?
        var state: String?
        var clientID: String?
        var oauthError: String?
        var errorDescription: String?
    }

    private let queue = DispatchQueue(label: "sb.moe.tamio.chatgpt-plan.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var continuation: CheckedContinuation<Callback, Error>?
    private var finished = false

    /// Starts listening and returns the port actually bound. Tries 1455,
    /// then 54321, then an OS-assigned ephemeral port.
    func start() async throws -> Int {
        for port in [1455, 54321, 0] {
            guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                continue
            }
            do {
                return try await start(on: endpointPort)
            } catch {
                continue
            }
        }
        throw ChatGPTPlanError.listenerFailed("could not bind 127.0.0.1 (tried 1455, 54321 and an ephemeral port)")
    }

    /// Starts listening on one exact port (used by the Codex sign-in,
    /// whose redirect is fixed to localhost:1455). Internal so
    /// CodexPlanAuth.swift can bind that port directly.
    func start(on port: NWEndpoint.Port) async throws -> Int {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            // State updates arrive on the listener's queue, so the
            // continuation must be resumed exactly once even if .ready is
            // followed by .failed. A lock-guarded flag is used because a
            // captured var cannot be mutated in concurrently-executing code.
            let didResume = ChatGPTPlanResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard didResume.claim() else { return }
                    continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    guard didResume.claim() else { return }
                    continuation.resume(throwing: error)
                case .cancelled:
                    guard didResume.claim() else { return }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
            lock.withLock { self.listener = listener }
        }
    }

    /// Waits for the first /auth/callback request, or throws on timeout.
    /// A cancelled wait resumes its pending continuation instead of
    /// leaving it stranded, so the enclosing task group can exit.
    func waitForCallback(timeoutSeconds: Double) async throws -> Callback {
        try await withThrowingTaskGroup(of: Callback.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Callback, Error>) in
                        self.lock.withLock {
                            if self.finished {
                                continuation.resume(throwing: CancellationError())
                            } else {
                                self.continuation = continuation
                            }
                        }
                    }
                } onCancel: {
                    self.cancelPendingWait()
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw ChatGPTPlanError.timeout
            }
            guard let result = try await group.next() else {
                throw ChatGPTPlanError.timeout
            }
            group.cancelAll()
            return result
        }
    }

    /// Resumes the pending callback wait with a cancellation, if any.
    private func cancelPendingWait() {
        lock.withLock {
            guard !finished, let continuation = continuation else { return }
            finished = true
            self.continuation = nil
            continuation.resume(throwing: CancellationError())
        }
    }

    func stop() {
        cancelPendingWait()
        lock.withLock {
            listener?.cancel()
            listener = nil
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        var requestData = Data()
        // The request line may arrive in more than one TCP chunk; keep
        // reading until the header terminator, the end of the stream, or
        // an error — every chunk is appended before responding.
        func receiveMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    requestData.append(data)
                }
                if requestData.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil {
                    self.respond(to: requestData, on: connection)
                } else {
                    receiveMore()
                }
            }
        }
        receiveMore()
    }

    private func respond(to data: Data, on connection: NWConnection) {
        let text = String(data: data, encoding: .utf8) ?? ""
        let firstLine = text.components(separatedBy: .newlines).first ?? ""
        let parts = firstLine.split(separator: " ")
        var callback: Callback?
        var status = 404
        var pageTitle = "Tamio"
        var pageBody = "This address is only for signing in to Tamio."
        if parts.count >= 2, let url = URL(string: "http://127.0.0.1\(parts[1])"),
           url.path == "/auth/callback",
           let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        {
            func value(_ name: String) -> String? {
                query.first { $0.name == name }?.value
            }
            callback = Callback(
                code: value("code"),
                state: value("state"),
                clientID: value("client_id"),
                oauthError: value("error"),
                errorDescription: value("error_description")
            )
            status = 200
            pageTitle = "Signed in to Tamio"
            pageBody = "Login succeeded. You can close this page and go back to Tamio."
        }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>\(pageTitle)</title></head><body style="font-family:-apple-system,Helvetica,Arial,sans-serif;text-align:center;padding:48px 24px;"><h2>\(pageTitle)</h2><p>\(pageBody)</p></body></html>
        """
        let body = Data(html.utf8)
        let header = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
        if let callback {
            lock.withLock {
                guard !finished, let continuation = continuation else { return }
                finished = true
                self.continuation = nil
                continuation.resume(returning: callback)
            }
        }
    }
}

/// Non-isolated Safari delegate: forwards "user closed the browser" onto the MainActor manager.
/// A @MainActor type cannot conform to SFSafariViewControllerDelegate directly (Swift 6 data-race error).
private final class ChatGPTPlanSafariDelegate: NSObject, SFSafariViewControllerDelegate {
    weak var manager: ChatGPTPlanAuthManager?

    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        Task { @MainActor [weak manager] in
            manager?.safariDidFinish()
        }
    }
}

// MARK: - Sign-In Manager

@MainActor
final class ChatGPTPlanAuthManager: NSObject, ObservableObject {
    static let shared = ChatGPTPlanAuthManager()

    // MARK: Published state (for the AI Providers UI)

    @Published private(set) var account: ChatGPTPlanAccount?
    @Published private(set) var isSigningIn = false
    @Published var lastError: String?

    var isSignedIn: Bool { account != nil }
    var signedInEmail: String? { account?.email }
    var planUsageEnabled: Bool { account?.planUsageEnabled ?? false }
    var accessTokenExpiresAt: Date? { account?.expiresAt }
    var idTokenSignatureVerified: Bool { account?.idTokenSignatureVerified ?? false }

    // MARK: Constants (official open-source flow)

    private static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    private static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    private static let openIDConfigurationURL = URL(string: "https://auth.openai.com/.well-known/openid-configuration")!
    private static let issuer = "https://auth.openai.com"
    private static let resource = "https://api.openai.com/v1"
    private static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    private static let agentNameHint = "Tamio"

    private static let keychainService = "sb.moe.tamio.ai.chatgpt-plan"
    private static let keychainAccountKey = "account"
    private static let hostIDDefaultsKey = "sb.moe.tamio.ai.chatgptPlan.hostId"

    private let keychain = Keychain(service: keychainService)
        .label("ChatGPT Plan Sign-In")
        .comment("ChatGPT plan OAuth tokens for Tamio's AI assistant")
    private let session: URLSession

    private var safariViewController: SFSafariViewController?
    private let safariDelegate = ChatGPTPlanSafariDelegate()
    /// The task waiting on the loopback callback. The Safari delegate
    /// cancels it when the user closes the browser, so sign-in ends
    /// at once instead of waiting out the 120s timeout.
    private var signInWaitTask: Task<ChatGPTPlanLoopbackServer.Callback, Error>?
    private var jwksCache: (keys: [[String: Any]], fetchedAt: Date)?

    override init() {
        self.session = .shared
        super.init()
        safariDelegate.manager = self
        account = loadAccount()
    }

    init(session: URLSession) {
        self.session = session
        super.init()
        safariDelegate.manager = self
        account = loadAccount()
    }

    // MARK: Host ID (stable per device, never a credential)

    /// The `ext_agent_host_id` for this device: one UUID, minted once and
    /// reused for every sign-in from this host, as the docs require.
    var hostID: String {
        if let saved = UserDefaults.standard.string(forKey: Self.hostIDDefaultsKey), !saved.isEmpty {
            return saved
        }
        let fresh = "urn:uuid:\(UUID().uuidString)"
        UserDefaults.standard.set(fresh, forKey: Self.hostIDDefaultsKey)
        return fresh
    }

    // MARK: Keychain persistence

    private func loadAccount() -> ChatGPTPlanAccount? {
        guard let json = try? keychain.getString(Self.keychainAccountKey),
              let data = json.data(using: .utf8),
              let record = try? JSONDecoder().decode(ChatGPTPlanAccount.self, from: data)
        else {
            return nil
        }
        return record
    }

    private func saveAccount(_ record: ChatGPTPlanAccount) {
        guard let data = try? JSONEncoder().encode(record),
              let json = String(data: data, encoding: .utf8)
        else {
            return
        }
        try? keychain.set(json, key: Self.keychainAccountKey)
        account = record
    }

    /// Signs out and wipes the Keychain record, including the issued
    /// client ID for this account. The host ID is kept: it is not a
    /// credential and must stay stable for this device.
    func signOut() {
        try? keychain.remove(Self.keychainAccountKey)
        account = nil
        lastError = nil
    }

    // MARK: Access tokens (refresh before inference)

    /// A usable plan access token, refreshing first when it is missing,
    /// expired, or about to expire. Throws `notSignedIn`,
    /// `planUsageNotEnabled` or `refreshFailed`.
    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let record = account else { throw ChatGPTPlanError.notSignedIn }
        guard record.planUsageEnabled else { throw ChatGPTPlanError.planUsageNotEnabled }
        if !forceRefresh, !record.needsRefresh {
            return record.accessToken
        }
        return try await refreshAccessToken()
    }

    /// Forces a refresh (used once after a 401). Returns the new token.
    func refreshAccessToken() async throws -> String {
        guard let record = account else { throw ChatGPTPlanError.notSignedIn }
        let fields: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", record.refreshToken),
            ("client_id", record.clientID),
            ("resource", Self.resource),
        ]
        let response: [String: Any]
        do {
            response = try await postForm(url: Self.tokenURL, fields: fields)
        } catch let error as ChatGPTPlanError {
            // A rejected refresh token means the sign-in is dead: drop the
            // record so the UI asks for a fresh sign-in instead of retrying
            // a token OpenAI will never accept again.
            if case .tokenExchangeFailed = error {
                signOut()
                throw ChatGPTPlanError.refreshFailed
            }
            throw error
        }
        guard let accessToken = response["access_token"] as? String, !accessToken.isEmpty,
              let newRefresh = response["refresh_token"] as? String, !newRefresh.isEmpty
        else {
            signOut()
            throw ChatGPTPlanError.refreshFailed
        }
        var updated = record
        updated.accessToken = accessToken
        updated.refreshToken = newRefresh
        if let expiresIn = response["expires_in"] as? Double {
            updated.expiresAt = Date().addingTimeInterval(expiresIn)
        } else {
            updated.expiresAt = Date().addingTimeInterval(3600)
        }
        if let scopeString = response["scope"] as? String {
            updated.scopes = scopeString.split(separator: " ").map(String.init)
        }
        if let newIDToken = response["id_token"] as? String, !newIDToken.isEmpty {
            updated.idToken = newIDToken
        }
        updated.savedAt = Date()
        saveAccount(updated)
        return accessToken
    }

    // MARK: Sign-in

    /// Runs the full Sign in with ChatGPT flow and returns true on success.
    /// Presents the browser in an in-app Safari view; the loopback listener
    /// captures the callback, the view is dismissed, and the code is
    /// exchanged. On failure `lastError` explains what happened and the
    /// attempt leaves no half-registered account behind.
    @discardableResult
    func signIn() async -> Bool {
        guard !isSigningIn else { return false }
        isSigningIn = true
        lastError = nil
        defer { isSigningIn = false }

        let server = ChatGPTPlanLoopbackServer()
        do {
            let port = try await server.start()
            let redirectURI = "http://127.0.0.1:\(port)/auth/callback"
            let state = Self.randomURLSafeString(byteCount: 32)
            let nonce = Self.randomURLSafeString(byteCount: 32)
            let verifier = Self.randomURLSafeString(byteCount: 64)
            let challenge = Self.pkceChallenge(for: verifier)
            let existing = account

            var items: [URLQueryItem] = []
            if let existing {
                // Returning sign-in: reuse the issued client ID, and let the
                // retained ID token skip the account selector.
                items.append(URLQueryItem(name: "client_id", value: existing.clientID))
                items.append(URLQueryItem(name: "id_token_hint", value: existing.idToken))
                items.append(URLQueryItem(name: "login_hint", value: existing.email))
            } else {
                items.append(URLQueryItem(name: "client_id", value: "dynamic_agent_client"))
                items.append(URLQueryItem(name: "agent_name_hint", value: Self.agentNameHint))
                items.append(URLQueryItem(name: "ext_agent_host_id", value: hostID))
            }
            items.append(contentsOf: [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "scope", value: Self.scope),
                URLQueryItem(name: "resource", value: Self.resource),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "nonce", value: nonce),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "code_challenge", value: challenge),
            ])
            var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
            components.queryItems = items
            guard let authorize = components.url else {
                throw ChatGPTPlanError.tokenExchangeFailed("could not build the sign-in URL")
            }

            let safari = SFSafariViewController(url: authorize)
            safari.delegate = safariDelegate
            safariViewController = safari
            guard let presenter = Self.topViewController() else {
                throw ChatGPTPlanError.listenerFailed("could not present the sign-in browser")
            }
            presenter.present(safari, animated: true)

            // Wait for the callback, the user closing the browser, or a timeout.
            let waitTask = Task { try await server.waitForCallback(timeoutSeconds: 120) }
            signInWaitTask = waitTask
            let callback = try await waitTask.value
            signInWaitTask = nil
            dismissSafari()
            server.stop()

            if let oauthError = callback.oauthError {
                if oauthError == "access_denied" { throw ChatGPTPlanError.accessDenied }
                throw ChatGPTPlanError.tokenExchangeFailed(callback.errorDescription ?? oauthError)
            }
            guard callback.state == state else { throw ChatGPTPlanError.invalidState }
            guard let code = callback.code, !code.isEmpty else {
                throw ChatGPTPlanError.tokenExchangeFailed("the sign-in reply contained no authorization code")
            }
            // A new registration returns its issued client ID; a returning
            // sign-in may omit it, in which case the retained one stands. A
            // different ID than the one this attempt started with is rejected.
            let issuedClientID: String
            if let returned = callback.clientID, !returned.isEmpty {
                if let existing, returned != existing.clientID {
                    throw ChatGPTPlanError.tokenExchangeFailed("the sign-in reply named a different ChatGPT registration")
                }
                issuedClientID = returned
            } else if let existing {
                issuedClientID = existing.clientID
            } else {
                throw ChatGPTPlanError.tokenExchangeFailed("registration did not return an issued client ID")
            }

            let tokens = try await postForm(url: Self.tokenURL, fields: [
                ("grant_type", "authorization_code"),
                ("code", code),
                ("code_verifier", verifier),
                ("client_id", issuedClientID),
                ("redirect_uri", redirectURI),
                ("resource", Self.resource),
            ])
            guard let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty,
                  let refreshToken = tokens["refresh_token"] as? String, !refreshToken.isEmpty,
                  let idToken = tokens["id_token"] as? String, !idToken.isEmpty
            else {
                throw ChatGPTPlanError.tokenExchangeFailed("the token reply was missing its tokens")
            }
            let expiresIn = (tokens["expires_in"] as? Double) ?? 3600
            let grantedScopes = ((tokens["scope"] as? String) ?? "")
                .split(separator: " ").map(String.init)

            let (email, subject, signatureVerified) = try await validateIDToken(
                idToken, expectedNonce: nonce, expectedClientID: issuedClientID
            )
            if let existing, existing.subject != subject {
                throw ChatGPTPlanError.invalidIDToken("the sign-in returned a different ChatGPT account than the one already connected")
            }
            saveAccount(ChatGPTPlanAccount(
                clientID: issuedClientID,
                email: email,
                subject: subject,
                idToken: idToken,
                accessToken: accessToken,
                refreshToken: refreshToken,
                expiresAt: Date().addingTimeInterval(expiresIn),
                scopes: grantedScopes,
                idTokenSignatureVerified: signatureVerified,
                savedAt: Date()
            ))
            return true
        } catch is CancellationError {
            lastError = ChatGPTPlanError.cancelled.errorDescription
            dismissSafari()
            server.stop()
            return false
        } catch let error as ChatGPTPlanError {
            lastError = error.errorDescription
            dismissSafari()
            server.stop()
            return false
        } catch {
            lastError = error.localizedDescription
            dismissSafari()
            server.stop()
            return false
        }
    }

    func safariDidFinish() {
        // The user closed the browser: abandon the pending callback wait.
        signInWaitTask?.cancel()
        safariViewController = nil
    }

    private func dismissSafari() {
        signInWaitTask?.cancel()
        signInWaitTask = nil
        safariViewController?.dismiss(animated: true)
        safariViewController = nil
    }

    private static func topViewController() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
            var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
        else {
            return nil
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }

    // MARK: ID Token Validation (JWKS RS256, with an honest fallback)

    /// Returns (email, sub, signatureVerified). Throws on any payload
    /// failure. The signature is verified against OpenAI's published JWKS;
    /// when the JWKS endpoint cannot be reached at all, the payload checks
    /// still run and the result records `signatureVerified == false` so the
    /// UI can say so instead of pretending the signature was checked.
    private func validateIDToken(
        _ idToken: String,
        expectedNonce: String,
        expectedClientID: String
    ) async throws -> (email: String, subject: String, signatureVerified: Bool) {
        let segments = idToken.split(separator: ".")
        guard segments.count == 3,
              let headerData = Self.base64URLDecode(String(segments[0])),
              let payloadData = Self.base64URLDecode(String(segments[1])),
              let signature = Self.base64URLDecode(String(segments[2])),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        else {
            throw ChatGPTPlanError.invalidIDToken("the ID token is not a well-formed JWT")
        }
        guard (header["alg"] as? String) == "RS256" else {
            throw ChatGPTPlanError.invalidIDToken("unexpected signing algorithm")
        }
        guard (payload["iss"] as? String) == Self.issuer else {
            throw ChatGPTPlanError.invalidIDToken("unexpected issuer")
        }
        guard (payload["aud"] as? String) == expectedClientID else {
            throw ChatGPTPlanError.invalidIDToken("audience does not match this registration")
        }
        guard let expiry = payload["exp"] as? Double, expiry > Date().timeIntervalSince1970 else {
            throw ChatGPTPlanError.invalidIDToken("the ID token is expired")
        }
        guard (payload["nonce"] as? String) == expectedNonce else {
            throw ChatGPTPlanError.invalidIDToken("nonce mismatch")
        }
        guard let subject = payload["sub"] as? String, !subject.isEmpty else {
            throw ChatGPTPlanError.invalidIDToken("the ID token has no subject")
        }
        let email = (payload["email"] as? String) ?? ""

        // Signature: RS256 over ASCII "<header>.<payload>".
        let signedData = Data("\(segments[0]).\(segments[1])".utf8)
        let kid = header["kid"] as? String
        do {
            let keys = try await fetchJWKS()
            guard let key = keys.first(where: { kid == nil || ($0["kid"] as? String) == kid }),
                  let modulus = key["n"] as? String,
                  let exponent = key["e"] as? String,
                  let secKey = Self.rsaPublicKey(modulusBase64URL: modulus, exponentBase64URL: exponent)
            else {
                // JWKS reached but no matching key: do not trust the token.
                throw ChatGPTPlanError.invalidIDToken("no matching signing key in OpenAI's JWKS")
            }
            var verifyError: Unmanaged<CFError>?
            let ok = SecKeyVerifySignature(
                secKey, .rsaSignatureMessagePKCS1v15SHA256,
                signedData as CFData, signature as CFData, &verifyError
            )
            guard ok else {
                throw ChatGPTPlanError.invalidIDToken("signature mismatch")
            }
            return (email, subject, true)
        } catch let error as ChatGPTPlanError {
            throw error
        } catch {
            // The JWKS endpoint itself was unreachable: payload checks above
            // already passed, so proceed with the limitation recorded.
            return (email, subject, false)
        }
    }

    private func fetchJWKS() async throws -> [[String: Any]] {
        if let cached = jwksCache, Date().timeIntervalSince(cached.fetchedAt) < 3600 {
            return cached.keys
        }
        let (configData, _) = try await session.data(from: Self.openIDConfigurationURL)
        guard let config = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
              let jwksURIString = config["jwks_uri"] as? String,
              let jwksURL = URL(string: jwksURIString)
        else {
            throw ChatGPTPlanError.invalidIDToken("could not read OpenAI's OpenID configuration")
        }
        let (jwksData, _) = try await session.data(from: jwksURL)
        guard let jwks = try? JSONSerialization.jsonObject(with: jwksData) as? [String: Any],
              let keys = jwks["keys"] as? [[String: Any]]
        else {
            throw ChatGPTPlanError.invalidIDToken("could not read OpenAI's signing keys")
        }
        jwksCache = (keys, Date())
        return keys
    }

    /// Builds a SecKey for an RSA public key from JWK `n`/`e` by wrapping
    /// them in a DER SubjectPublicKeyInfo structure.
    private static func rsaPublicKey(modulusBase64URL: String, exponentBase64URL: String) -> SecKey? {
        guard var modulus = base64URLDecode(modulusBase64URL),
              let exponent = base64URLDecode(exponentBase64URL)
        else {
            return nil
        }
        // DER INTEGERs are signed: prefix 0x00 when the top bit is set.
        if modulus.first.map({ $0 & 0x80 != 0 }) == true { modulus.insert(0, at: 0) }
        var exp = exponent
        if exp.first.map({ $0 & 0x80 != 0 }) == true { exp.insert(0, at: 0) }
        func derLength(_ count: Int) -> Data {
            if count < 128 { return Data([UInt8(count)]) }
            if count < 256 { return Data([0x81, UInt8(count)]) }
            return Data([0x82, UInt8(count >> 8), UInt8(count & 0xFF)])
        }
        func derTLV(tag: UInt8, content: Data) -> Data {
            var out = Data([tag])
            out.append(derLength(content.count))
            out.append(content)
            return out
        }
        let rsaOID = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
        let algorithmID = derTLV(tag: 0x30, content: rsaOID + derTLV(tag: 0x05, content: Data()))
        let publicKeySequence = derTLV(
            tag: 0x30,
            content: derTLV(tag: 0x02, content: modulus) + derTLV(tag: 0x02, content: exp)
        )
        var bitStringContent = Data([0x00])
        bitStringContent.append(publicKeySequence)
        let subjectPublicKeyInfo = derTLV(
            tag: 0x30,
            content: algorithmID + derTLV(tag: 0x03, content: bitStringContent)
        )
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: (modulus.count - (modulus.first == 0 ? 1 : 0)) * 8,
        ]
        return SecKeyCreateWithData(subjectPublicKeyInfo as CFData, attributes as CFDictionary, nil)
    }

    // MARK: HTTP Helpers (form posts; tokens are never logged)

    private func postForm(url: URL, fields: [(String, String)]) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formURLEncoded(fields).utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ChatGPTPlanError.tokenExchangeFailed("no response from ChatGPT")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ChatGPTPlanError.tokenExchangeFailed("unreadable reply (HTTP \(http.statusCode))")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let detail = (json["error_description"] as? String)
                ?? (json["error"] as? String)
                ?? "HTTP \(http.statusCode)"
            throw ChatGPTPlanError.tokenExchangeFailed(detail)
        }
        return json
    }

    private static func formURLEncoded(_ fields: [(String, String)]) -> String {
        fields.map { key, value in
            "\(percentEncode(key))=\(percentEncode(value))"
        }.joined(separator: "&")
    }

    private static func percentEncode(_ string: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    // MARK: PKCE + Random Values

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    private static func pkceChallenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
    }

    private static func base64URLDecode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - base64.count % 4) % 4
        base64 += String(repeating: "=", count: padding)
        return Data(base64Encoded: base64)
    }
}

// MARK: - Base64URL

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
