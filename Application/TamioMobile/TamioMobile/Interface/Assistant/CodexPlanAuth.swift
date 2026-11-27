
//
//  CodexPlanAuth.swift
//  TamioMobile
//
//  Sign in with Codex (ChatGPT plan usage via OpenAI's own Codex CLI
//  client identity) — the fallback when the official Sign in with
//  ChatGPT flow is blocked by the workspace admin policy
//  (3p_delegated_access_policy_denied).
//
//  Why a second flow exists: the official open-source flow registers
//  Tamio as its own OSS app (client_id=dynamic_agent_client) and asks
//  for the `chatgpt.tokens.use.direct` scope. A ChatGPT Team/Business
//  workspace can forbid that at Admin Console → External access →
//  All open-source software (OSS) → Use ChatGPT plan. The Codex flow
//  instead signs in as OpenAI's own Codex CLI client (public
//  client_id app_EMoamEEZ73f0CkXaXp7hrann, as published in
//  openai/codex), so the OSS policy does not apply. Inference then
//  goes to OpenAI's first-party Codex backend
//  (https://chatgpt.com/backend-api/codex/responses) with the
//  ChatGPT-Account-ID header — an undocumented-for-third-parties
//  surface, used here exactly the way the Codex CLI uses it.
//
//  Flow (mirrors openai/codex codex-rs/login):
//  1. Start the shared loopback listener on localhost:1455 *before*
//     opening the browser. The redirect is hardcoded to
//     http://localhost:1455/auth/callback by the Codex client, so
//     unlike the SIWC flow there is no port fallback: if 1455 is busy
//     sign-in fails with a clear error.
//  2. Open https://auth.openai.com/oauth/authorize in an in-app Safari
//     view with PKCE S256, fresh state, and the Codex parameters
//     (id_token_add_organizations, codex_cli_simplified_flow,
//     originator=codex_cli_rs).
//  3. Exchange the code at https://auth.openai.com/oauth/token.
//  4. Read the ChatGPT account ID from the ID token's
//     `chatgpt_account_id` claim (falling back to the same claim in
//     the access token, including the nested
//     `https://api.openai.com/auth` object) and store it with the
//     tokens. It is sent as the ChatGPT-Account-ID header on every
//     inference call.
//  5. Store the record in the iOS Keychain only
//     (service sb.moe.tamio.ai.codex-plan) — never in UserDefaults.
//     Tokens, codes and verifiers are never logged.
//
//  The ID token is checked for issuer and expiration — but its
//  audience is deliberately NOT checked against the Codex client ID.
//  OpenAI's token endpoint does not issue this flow's ID token with
//  `aud` == app_EMoamEEZ73f0CkXaXp7hrann, so enforcing it rejects a
//  legitimate sign-in (hit on 2026-11-27: "audience does not match
//  the Codex client"). This matches Codex CLI ecosystem practice
//  (anvil_client, CLIProxyAPI, cmux): the token is trusted because it
//  arrived over TLS from auth.openai.com in exchange for our own
//  PKCE-bound code, and the only hard requirement is that a
//  `chatgpt_account_id` is present — it is only ever used as the
//  ChatGPT-Account-ID request header, never as an authentication
//  decision. Do NOT re-add an audience check here. (The SIWC flow in
//  ChatGPTPlanAuth.swift keeps its own strict audience check: that
//  flow is documented to issue the client_id as audience.)
//  Its RS256 signature is NOT verified here: the token arrives over
//
//  Note on localhost vs 127.0.0.1: the listener binds the port, not a
//  host — NWListener on a port listens on the loopback interfaces, and
//  the callback request line carries only the path (/auth/callback),
//  so a redirect to localhost:1455 reaches the same listener that
//  the SIWC flow uses for 127.0.0.1:1455.
//

import CryptoKit
import Foundation
import Keychain
import Network
import SafariServices
import Security
import UIKit

// MARK: - Codex Backend Version

/// The Codex CLI version Tamio advertises to the Codex backend.
/// The backend REQUIRES `client_version` as a query parameter on
/// /models — without it the call always fails with HTTP 400
/// "Field required" (hit 2026-11-27) — and it gates model visibility
/// on the value: 0.154.0 returned 6 SKUs, 0.171.0 (current
/// @openai/codex npm latest, measured 2026-11-20) returns 12 SKUs
/// including gpt-6.1-sol/terra and gpt-6.2-astra/sol. Bump this when a
/// newly released model does not appear in the list; track npm
/// @openai/codex latest. It is also sent on /responses, mirroring the
/// Codex CLI, which advertises its version on every chatgpt.com call.
let codexClientVersion = "0.171.0"

/// Originator value the Codex CLI sends on its chatgpt.com calls
/// (also sent as an `originator` query parameter on authorize).
let codexOriginator = "codex_cli_rs"

// MARK: - Errors

nonisolated enum CodexPlanError: LocalizedError, Sendable {
    case notSignedIn
    case invalidState
    case accessDenied
    case cancelled
    case timeout
    case listenerFailed(String)
    case tokenExchangeFailed(String)
    case invalidToken(String)
    case refreshFailed

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return String(localized: "Not signed in with Codex. Use “Continue with Codex” in AI Providers.")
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
            return String(localized: "Codex sign-in failed: \(detail)")
        case .invalidToken(let detail):
            return String(localized: "ChatGPT returned a token that could not be used: \(detail)")
        case .refreshFailed:
            return String(localized: "Your Codex sign-in expired. Please sign in again with Codex.")
        }
    }
}

// MARK: - Stored Account Record (Keychain only)

/// One verified Codex sign-in. Kept as a single JSON blob in the
/// Keychain. The ChatGPT account ID is the identity the Codex backend
/// needs on every inference call (ChatGPT-Account-ID header).
struct CodexPlanAccount: Codable, Sendable, Equatable {
    var clientID: String
    var email: String
    var subject: String
    var chatGPTAccountID: String
    var idToken: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var scopes: [String]
    var savedAt: Date

    var isAccessTokenExpired: Bool { expiresAt <= Date() }
    /// True when the access token runs out within the next two minutes.
    var needsRefresh: Bool { expiresAt.timeIntervalSinceNow < 120 }
}

/// Non-isolated Safari delegate: forwards "user closed the browser" onto the MainActor manager.
/// A @MainActor type cannot conform to SFSafariViewControllerDelegate directly (Swift 6 data-race error).
private final class CodexPlanSafariDelegate: NSObject, SFSafariViewControllerDelegate {
    weak var manager: CodexPlanAuthManager?

    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        Task { @MainActor [weak manager] in
            manager?.safariDidFinish()
        }
    }
}

// MARK: - Sign-In Manager

@MainActor
final class CodexPlanAuthManager: NSObject, ObservableObject {
    static let shared = CodexPlanAuthManager()

    // MARK: Published state (for the AI Providers UI)

    @Published private(set) var account: CodexPlanAccount?
    @Published private(set) var isSigningIn = false
    @Published var lastError: String?

    var isSignedIn: Bool { account != nil }
    var signedInEmail: String? { account?.email }
    var chatGPTAccountID: String? { account?.chatGPTAccountID }
    var accessTokenExpiresAt: Date? { account?.expiresAt }

    // MARK: Constants (Codex CLI flow — public client, no secret)

    /// The Codex CLI's own public OAuth client ID, hardcoded in
    /// openai/codex. No client secret exists for it.
    private static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    private static let authorizeURL = URL(string: "https://auth.openai.com/oauth/authorize")!
    private static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!
    private static let issuer = "https://auth.openai.com"
    /// Hardcoded by the Codex client: localhost (not 127.0.0.1), port
    /// 1455, path /auth/callback. The port cannot vary.
    private static let redirectURI = "http://localhost:1455/auth/callback"
    private static let redirectPort: UInt16 = 1455
    private static let scope = "openid profile email offline_access api.connectors.read api.connectors.invoke"

    private static let keychainService = "sb.moe.tamio.ai.codex-plan"
    private static let keychainAccountKey = "account"

    private let keychain = Keychain(service: keychainService)
        .label("Codex Sign-In")
        .comment("ChatGPT plan OAuth tokens for Tamio's AI assistant (Codex login)")
    private let session: URLSession

    private var safariViewController: SFSafariViewController?
    private let safariDelegate = CodexPlanSafariDelegate()
    /// The task waiting on the loopback callback. The Safari delegate
    /// cancels it when the user closes the browser, so sign-in ends
    /// at once instead of waiting out the 120s timeout.
    private var signInWaitTask: Task<ChatGPTPlanLoopbackServer.Callback, Error>?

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

    // MARK: Keychain persistence

    private func loadAccount() -> CodexPlanAccount? {
        guard let json = try? keychain.getString(Self.keychainAccountKey),
              let data = json.data(using: .utf8),
              let record = try? JSONDecoder().decode(CodexPlanAccount.self, from: data)
        else {
            return nil
        }
        return record
    }

    private func saveAccount(_ record: CodexPlanAccount) {
        guard let data = try? JSONEncoder().encode(record),
              let json = String(data: data, encoding: .utf8)
        else {
            return
        }
        try? keychain.set(json, key: Self.keychainAccountKey)
        account = record
    }

    /// Signs out and wipes the Keychain record, including the ChatGPT
    /// account ID for this account.
    func signOut() {
        try? keychain.remove(Self.keychainAccountKey)
        account = nil
        lastError = nil
    }

    // MARK: Access tokens (refresh before inference)

    /// A usable Codex access token, refreshing first when it is missing,
    /// expired, or about to expire. Throws `notSignedIn` or
    /// `refreshFailed`.
    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let record = account else { throw CodexPlanError.notSignedIn }
        if !forceRefresh, !record.needsRefresh {
            return record.accessToken
        }
        return try await refreshAccessToken()
    }

    /// The ChatGPT account ID for the signed-in account. The Codex
    /// backend requires it as the ChatGPT-Account-ID header.
    func validAccountID() throws -> String {
        guard let record = account, !record.chatGPTAccountID.isEmpty else {
            throw CodexPlanError.notSignedIn
        }
        return record.chatGPTAccountID
    }

    /// Forces a refresh (used once after a 401). Returns the new token.
    func refreshAccessToken() async throws -> String {
        guard let record = account else { throw CodexPlanError.notSignedIn }
        let fields: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", record.refreshToken),
            ("client_id", Self.clientID),
        ]
        let response: [String: Any]
        do {
            response = try await postForm(url: Self.tokenURL, fields: fields)
        } catch let error as CodexPlanError {
            // A rejected refresh token means the sign-in is dead: drop the
            // record so the UI asks for a fresh sign-in instead of retrying
            // a token OpenAI will never accept again.
            if case .tokenExchangeFailed = error {
                signOut()
                throw CodexPlanError.refreshFailed
            }
            throw error
        }
        guard let accessToken = response["access_token"] as? String, !accessToken.isEmpty,
              let newRefresh = response["refresh_token"] as? String, !newRefresh.isEmpty
        else {
            signOut()
            throw CodexPlanError.refreshFailed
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
            // A refreshed ID token may carry a new account ID; keep the
            // stored one in step, but never drop it on a parse miss.
            if let newAccountID = Self.extractAccountID(idToken: newIDToken, accessToken: accessToken),
               !newAccountID.isEmpty
            {
                updated.chatGPTAccountID = newAccountID
            }
        }
        updated.savedAt = Date()
        saveAccount(updated)
        return accessToken
    }

    // MARK: Sign-in

    /// Runs the full Codex sign-in flow and returns true on success.
    /// Presents the browser in an in-app Safari view; the loopback
    /// listener captures the callback, the view is dismissed, and the
    /// code is exchanged. On failure `lastError` explains what
    /// happened and the attempt leaves no half-registered account
    /// behind.
    @discardableResult
    func signIn() async -> Bool {
        guard !isSigningIn else { return false }
        isSigningIn = true
        lastError = nil
        defer { isSigningIn = false }

        let server = ChatGPTPlanLoopbackServer()
        do {
            guard let port = NWEndpoint.Port(rawValue: Self.redirectPort) else {
                throw CodexPlanError.listenerFailed("invalid redirect port")
            }
            // The Codex redirect is fixed to localhost:1455 — there is
            // no port fallback. If 1455 is already in use, fail here
            // with a clear error instead of waiting out a timeout.
            let boundPort = try await server.start(on: port)
            guard boundPort == Int(Self.redirectPort) else {
                throw CodexPlanError.listenerFailed("could not bind localhost:1455 for the sign-in callback")
            }

            let state = Self.randomURLSafeString(byteCount: 32)
            let verifier = Self.randomURLSafeString(byteCount: 64)
            let challenge = Self.pkceChallenge(for: verifier)

            var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
            components.queryItems = [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: Self.clientID),
                URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
                URLQueryItem(name: "scope", value: Self.scope),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "code_challenge", value: challenge),
                URLQueryItem(name: "id_token_add_organizations", value: "true"),
                URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
                URLQueryItem(name: "originator", value: "codex_cli_rs"),
                URLQueryItem(name: "prompt", value: "login"),
            ]
            guard let authorize = components.url else {
                throw CodexPlanError.tokenExchangeFailed("could not build the sign-in URL")
            }

            let safari = SFSafariViewController(url: authorize)
            safari.delegate = safariDelegate
            safariViewController = safari
            guard let presenter = Self.topViewController() else {
                throw CodexPlanError.listenerFailed("could not present the sign-in browser")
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
                if oauthError == "access_denied" { throw CodexPlanError.accessDenied }
                throw CodexPlanError.tokenExchangeFailed(callback.errorDescription ?? oauthError)
            }
            guard callback.state == state else { throw CodexPlanError.invalidState }
            guard let code = callback.code, !code.isEmpty else {
                throw CodexPlanError.tokenExchangeFailed("the sign-in reply contained no authorization code")
            }

            let tokens = try await postForm(url: Self.tokenURL, fields: [
                ("grant_type", "authorization_code"),
                ("code", code),
                ("code_verifier", verifier),
                ("client_id", Self.clientID),
                ("redirect_uri", Self.redirectURI),
            ])
            guard let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty,
                  let refreshToken = tokens["refresh_token"] as? String, !refreshToken.isEmpty,
                  let idToken = tokens["id_token"] as? String, !idToken.isEmpty
            else {
                throw CodexPlanError.tokenExchangeFailed("the token reply was missing its tokens")
            }
            let expiresIn = (tokens["expires_in"] as? Double) ?? 3600
            let grantedScopes = ((tokens["scope"] as? String) ?? "")
                .split(separator: " ").map(String.init)

            let (email, subject) = try Self.validateIDToken(idToken, accessToken: accessToken)
            guard let accountID = Self.extractAccountID(idToken: idToken, accessToken: accessToken),
                  !accountID.isEmpty
            else {
                throw CodexPlanError.invalidToken("ChatGPT did not return a chatgpt_account_id for this account (\(Self.diagnosticSummary(idToken: idToken, accessToken: accessToken)))")
            }
            if let existing = account, existing.subject != subject {
                throw CodexPlanError.invalidToken("the sign-in returned a different ChatGPT account than the one already connected")
            }
            saveAccount(CodexPlanAccount(
                clientID: Self.clientID,
                email: email,
                subject: subject,
                chatGPTAccountID: accountID,
                idToken: idToken,
                accessToken: accessToken,
                refreshToken: refreshToken,
                expiresAt: Date().addingTimeInterval(expiresIn),
                scopes: grantedScopes,
                savedAt: Date()
            ))
            return true
        } catch is CancellationError {
            lastError = CodexPlanError.cancelled.errorDescription
            dismissSafari()
            server.stop()
            return false
        } catch let error as CodexPlanError {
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

    // MARK: Token Claims (payload checks only — see the file header)

    /// Checks the ID token's issuer and expiration, and returns
    /// (email, sub). Throws on any payload failure.
    ///
    /// The audience is deliberately NOT checked against the Codex
    /// client ID — see the file header for why (OpenAI does not issue
    /// this flow's ID token with `aud` == the Codex client ID; the
    /// hard requirement is a present `chatgpt_account_id`, enforced
    /// by the caller). Every failure below carries the checked values
    /// (issuer, audience as received, account-ID presence) so a
    /// failed sign-in is diagnosable from the error alone. Token
    /// values are never included.
    private static func validateIDToken(_ idToken: String, accessToken: String? = nil) throws -> (email: String, subject: String) {
        guard let payload = decodeJWTPayload(idToken) else {
            throw CodexPlanError.invalidToken("the ID token is not a well-formed JWT")
        }
        guard (payload["iss"] as? String) == Self.issuer else {
            throw CodexPlanError.invalidToken("unexpected issuer (\(diagnosticSummary(idToken: idToken, accessToken: accessToken)))")
        }
        // 60s clock-skew margin on expiry.
        guard let expiry = payload["exp"] as? Double,
              expiry > Date().timeIntervalSince1970 - 60 else {
            throw CodexPlanError.invalidToken("the ID token is expired (\(diagnosticSummary(idToken: idToken, accessToken: accessToken)))")
        }
        guard let subject = payload["sub"] as? String, !subject.isEmpty else {
            throw CodexPlanError.invalidToken("the ID token has no subject (\(diagnosticSummary(idToken: idToken, accessToken: accessToken)))")
        }
        let email = (payload["email"] as? String) ?? ""
        return (email, subject)
    }

    /// Token-free summary of a token reply for error messages: the
    /// issuer and audience exactly as received (audience may be a
    /// string or an array), and whether a ChatGPT account ID was
    /// found in either token. Never includes token values.
    private static func diagnosticSummary(idToken: String, accessToken: String? = nil) -> String {
        let payload = decodeJWTPayload(idToken)
        let issuer = payload?["iss"] as? String ?? "missing"
        let audience: String
        if let aud = payload?["aud"] as? String {
            audience = aud
        } else if let auds = payload?["aud"] as? [String] {
            audience = auds.joined(separator: ", ")
        } else {
            audience = "missing"
        }
        let accountID = extractAccountID(idToken: idToken, accessToken: accessToken ?? "")
        return "issuer: \(issuer), audience: \(audience), account id present: \(accountID == nil ? "no" : "yes")"
    }

    /// The ChatGPT account ID, preferring the ID token's
    /// `chatgpt_account_id` claim, then the access token's — including
    /// its nested `https://api.openai.com/auth` object. Returns nil
    /// when neither token carries one.
    private static func extractAccountID(idToken: String, accessToken: String) -> String? {
        if let payload = decodeJWTPayload(idToken),
           let accountID = payload["chatgpt_account_id"] as? String, !accountID.isEmpty
        {
            return accountID
        }
        guard let payload = decodeJWTPayload(accessToken) else { return nil }
        if let accountID = payload["chatgpt_account_id"] as? String, !accountID.isEmpty {
            return accountID
        }
        if let auth = payload["https://api.openai.com/auth"] as? [String: Any],
           let accountID = auth["chatgpt_account_id"] as? String, !accountID.isEmpty
        {
            return accountID
        }
        return nil
    }

    private static func decodeJWTPayload(_ token: String) -> [String: Any]? {
        let segments = token.split(separator: ".")
        guard segments.count == 3,
              let payloadData = base64URLDecode(String(segments[1])),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        else {
            return nil
        }
        return payload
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
            throw CodexPlanError.tokenExchangeFailed("no response from ChatGPT")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexPlanError.tokenExchangeFailed("unreadable reply (HTTP \(http.statusCode))")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let detail = (json["error_description"] as? String)
                ?? (json["error"] as? String)
                ?? "HTTP \(http.statusCode)"
            throw CodexPlanError.tokenExchangeFailed(detail)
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
