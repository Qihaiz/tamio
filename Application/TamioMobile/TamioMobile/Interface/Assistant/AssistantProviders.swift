//
//  AssistantProviders.swift
//  TamioMobile
//
//  Multi-provider AI configuration and Keychain-backed credential store.
//  Supports on-device Apple Intelligence (iOS 26+ FoundationModels) as well as
//  OpenAI-compatible and Anthropic Messages remote providers.
//

import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import Keychain
import Observation
import SwiftUI

// MARK: - Apple Intelligence Availability

enum AppleIntelligenceStatus: Equatable, Sendable {
    case available
    case requiresNewerOS
    case deviceNotEligible
    case notEnabled
    case modelNotReady
    case unavailable

    static var current: AppleIntelligenceStatus {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible:
                    return .deviceNotEligible
                case .appleIntelligenceNotEnabled:
                    return .notEnabled
                case .modelNotReady:
                    return .modelNotReady
                @unknown default:
                    return .unavailable
                }
            }
        }
        #endif
        return .requiresNewerOS
    }

    var localizedDescription: String {
        switch self {
        case .available:
            return String(localized: "Runs on device with no API key required.")
        case .requiresNewerOS:
            return String(localized: "Requires iOS 26 or later. Configure a remote AI provider instead.")
        case .deviceNotEligible:
            return String(localized: "This device does not support Apple Intelligence. Configure a remote AI provider instead.")
        case .notEnabled:
            return String(localized: "Enable Apple Intelligence in Settings, or configure a remote AI provider.")
        case .modelNotReady:
            return String(localized: "Apple Intelligence model is downloading. You can also configure a remote AI provider.")
        case .unavailable:
            return String(localized: "Apple Intelligence is currently unavailable. Configure a remote AI provider instead.")
        }
    }
}

// MARK: - Apple Intelligence Private Cloud Compute Availability (iOS 27+)

private enum PrivateCloudComputeEntitlement {
    static let key = "com.apple.developer.private-cloud-compute"

    /// Checks the app's signed `embedded.mobileprovision` before touching
    /// `PrivateCloudComputeLanguageModel`, because FoundationModels raises a
    /// fatal error on iOS 27 if the managed entitlement is missing.
    static let isGranted: Bool = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url),
              let text = String(data: raw, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>")
        else {
            return false
        }
        let xmlString = String(text[start.lowerBound ..< end.upperBound])
        guard let plistData = xmlString.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else {
            return false
        }
        return (entitlements[key] as? Bool) == true
    }()
}

enum ApplePrivateCloudComputeStatus: Equatable, Sendable {
    case available
    case missingEntitlement
    case requiresNewerOS
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case systemNotReady
    case unavailable

    static var current: ApplePrivateCloudComputeStatus {
        #if canImport(FoundationModels) && compiler(>=6.4)
        if #available(iOS 27.0, *) {
            guard PrivateCloudComputeEntitlement.isGranted else {
                return .missingEntitlement
            }
            switch PrivateCloudComputeLanguageModel().availability {
            case .available:
                return .available
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible:
                    return .deviceNotEligible
                case .systemNotReady:
                    if SystemLanguageModel.default.availability == .unavailable(.appleIntelligenceNotEnabled) {
                        return .appleIntelligenceNotEnabled
                    }
                    return .systemNotReady
                @unknown default:
                    return .unavailable
                }
            }
        }
        #endif
        return .requiresNewerOS
    }

    var isEligibleHardwareAndOS: Bool {
        switch self {
        case .requiresNewerOS, .deviceNotEligible, .missingEntitlement:
            return false
        default:
            return true
        }
    }

    var localizedDescription: String {
        switch self {
        case .available:
            return String(localized: "Runs on Apple's Private Cloud Compute with end-to-end privacy and no API key required.")
        case .missingEntitlement:
            return String(localized: "This build is signed without Apple's managed Private Cloud Compute entitlement.")
        case .requiresNewerOS:
            return String(localized: "Requires iOS 27 or later with Private Cloud Compute entitlement.")
        case .deviceNotEligible:
            return String(localized: "This device does not support Apple Intelligence Private Cloud Compute.")
        case .appleIntelligenceNotEnabled:
            return String(localized: "Turn on Apple Intelligence in System Settings to use Private Cloud Compute.")
        case .systemNotReady:
            return String(localized: "Private Cloud Compute is not ready yet. Check your network, iCloud sign-in, or app entitlement.")
        case .unavailable:
            return String(localized: "Apple Intelligence Private Cloud Compute is currently unavailable.")
        }
    }
}

// MARK: - Wire Format

nonisolated enum AIWireFormat: String, Codable, Hashable, Sendable {
    case openAIChatCompletions
    case anthropicMessages
    /// OpenAI Responses API, driven by a ChatGPT plan access token from
    /// Sign in with ChatGPT. Plan tokens do not work on Chat Completions.
    case openAIResponses
}

// MARK: - Provider Kind

nonisolated enum AIProviderKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case openAI
    case anthropic
    case gemini
    case deepSeek
    case openRouter
    case magpie
    case xAI
    case ollama
    case openAICompatible
    case anthropicCompatible
    /// ChatGPT plan usage via Sign in with ChatGPT (official open-source
    /// flow). No API key: the ChatGPT Plan sign-in supplies the token and
    /// the Responses API does the inference.
    case chatGPTPlan
    /// ChatGPT plan usage via Sign in with Codex (OpenAI's own Codex CLI
    /// client identity). No API key: the Codex sign-in supplies the token
    /// and the ChatGPT account ID, and the Codex backend does the
    /// inference. This is the fallback when a Team/Business workspace
    /// blocks the open-source flow (3p_delegated_access_policy_denied).
    case codexPlan

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic Claude"
        case .gemini: "Google Gemini"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        case .magpie: "Magpie"
        case .xAI: "xAI Grok"
        case .ollama: String(localized: "Ollama (Local)")
        case .openAICompatible: String(localized: "OpenAI Compatible")
        case .anthropicCompatible: String(localized: "Anthropic Compatible")
        case .chatGPTPlan: String(localized: "ChatGPT Plan")
        case .codexPlan: String(localized: "Codex (ChatGPT Plan)")
        }
    }

    var shortDescription: String {
        switch self {
        case .openAI: "GPT-4.1 · o4-mini"
        case .anthropic: "Claude Sonnet · Haiku"
        case .gemini: "Gemini 2.5 Flash / Pro"
        case .deepSeek: "DeepSeek Chat / Reasoner"
        case .openRouter: String(localized: "Multi-model router")
        case .magpie: String(localized: "Local AI gateway")
        case .xAI: "Grok 3"
        case .ollama: String(localized: "LAN / self-hosted")
        case .openAICompatible: String(localized: "Custom /v1 endpoint")
        case .anthropicCompatible: String(localized: "Custom Messages API")
        case .chatGPTPlan: String(localized: "ChatGPT Team / Plus / Pro · Sign in with ChatGPT")
        case .codexPlan: String(localized: "ChatGPT Team / Plus / Pro · Sign in with Codex")
        }
    }

    var systemImage: String {
        switch self {
        case .openAI: "sparkles"
        case .anthropic: "brain.head.profile"
        case .gemini: "wand.and.stars"
        case .deepSeek: "magnifyingglass.circle"
        case .openRouter: "network"
        case .magpie: "bird"
        case .xAI: "bolt.circle"
        case .ollama: "desktopcomputer"
        case .openAICompatible: "server.rack"
        case .anthropicCompatible: "slider.horizontal.3"
        case .chatGPTPlan: "person.crop.circle.badge.checkmark"
        case .codexPlan: "terminal"
        }
    }

    var tintColor: Color {
        switch self {
        case .openAI: .green
        case .anthropic: .orange
        case .gemini: .blue
        case .deepSeek: .indigo
        case .openRouter: .purple
        case .magpie: .teal
        case .xAI: .primary
        case .ollama: .secondary
        case .openAICompatible: .cyan
        case .anthropicCompatible: .pink
        case .chatGPTPlan: .green
        case .codexPlan: .teal
        }
    }

    var protocolBadgeText: String {
        switch wireFormat {
        case .openAIChatCompletions: "OpenAI API"
        case .anthropicMessages: "Anthropic API"
        case .openAIResponses: "Responses API"
        }
    }

    var wireFormat: AIWireFormat {
        switch self {
        case .anthropic, .anthropicCompatible:
            return .anthropicMessages
        case .chatGPTPlan, .codexPlan:
            return .openAIResponses
        case .openAI, .gemini, .deepSeek, .openRouter, .magpie, .xAI, .ollama, .openAICompatible:
            return .openAIChatCompletions
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openAI: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .deepSeek: "https://api.deepseek.com/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .magpie: "http://127.0.0.1:3425/v1"
        case .xAI: "https://api.x.ai/v1"
        case .ollama: "http://localhost:11434/v1"
        case .openAICompatible: "https://api.openai.com/v1"
        case .anthropicCompatible: "https://api.anthropic.com/v1"
        case .chatGPTPlan: "https://api.openai.com/v1"
        case .codexPlan: "https://chatgpt.com/backend-api/codex"
        }
    }

    var defaultAppendV1Suffix: Bool {
        switch self {
        case .gemini, .openRouter, .codexPlan:
            // Codex: https://chatgpt.com/backend-api/codex/responses
            // has no /v1 segment; appending one would break the URL.
            return false
        default:
            return true
        }
    }

    var requiresAPIKey: Bool {
        self != .ollama && self != .magpie && self != .chatGPTPlan && self != .codexPlan
    }

    var defaultAuthToken: String? {
        switch self {
        case .magpie:
            return "magpie-tamio"
        default:
            return nil
        }
    }

    var recommendedModels: [String] {
        switch self {
        case .openAI:
            ["gpt-4.1-mini", "gpt-4.1", "gpt-4o-mini", "gpt-4o", "o4-mini"]
        case .anthropic:
            ["claude-sonnet-4-20250514", "claude-3-7-sonnet-latest", "claude-3-5-haiku-latest"]
        case .gemini:
            ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"]
        case .deepSeek:
            ["deepseek-chat", "deepseek-reasoner"]
        case .openRouter:
            ["anthropic/claude-sonnet-4", "openai/gpt-4.1-mini", "google/gemini-2.5-flash", "deepseek/deepseek-chat-v3-0324"]
        case .magpie:
            ["anthropic/claude-sonnet-4-6", "openai/gpt-5.4", "google/gemini-2.5-pro", "deepseek/deepseek-chat"]
        case .xAI:
            ["grok-3-mini", "grok-3", "grok-2-latest"]
        case .ollama:
            ["qwen2.5:14b", "llama3.3", "deepseek-r1:14b", "mistral"]
        case .openAICompatible:
            ["gpt-4.1-mini", "gpt-4o-mini", "deepseek-chat"]
        case .anthropicCompatible:
            ["claude-sonnet-4-20250514", "claude-3-5-haiku-latest"]
        case .chatGPTPlan:
            // Starting suggestions only: the real catalog comes from
            // GET /v1/models with the plan token (see fetchModels).
            ["gpt-5", "gpt-5-mini", "gpt-5-nano"]
        case .codexPlan:
            // Codex backend models, verified 2026-11-27 against the
            // live catalog (kano-proxy mirror of the Codex client
            // models, as returned with client_version 0.171.0). The
            // 5.x models (gpt-5-codex, gpt-5) are retired. Starting
            // suggestions / offline fallback only: the real catalog
            // comes from GET /models with the plan token (see
            // fetchModels), and gpt-6.2-astra is the current flagship.
            ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna"]
        }
    }

    var defaultModel: String {
        recommendedModels.first ?? ""
    }
}

// MARK: - Custom Provider Icon

nonisolated struct AIProviderCustomIcon: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case brandAsset
        case symbol
    }

    var kind: Kind
    var value: String
    var tintName: String

    init(kind: Kind, value: String, tintName: String = "accent") {
        self.kind = kind
        self.value = value
        self.tintName = tintName
    }
}

// MARK: - Provider Config

/// Reasoning effort sent as `reasoning: {"effort": ...}` in the
/// Responses request body. Verified against the official Codex
/// source (`codex-rs/protocol/src/openai_models.rs`,
/// `ReasoningEffort`): the Responses API accepts
/// minimal/low/medium/high/xhigh, and the enum's default is Medium.
/// The Codex catalog also has per-model defaults (gpt-6.2-astra's
/// catalog default is Low) and extra display rungs — "max"/"ultra"
/// — but those are NOT Responses API values: the CLI maps Ultra to
/// "max" on the wire in `codex-rs/core/src/client.rs`
/// (`reasoning_effort_for_request`). We send xhigh as the top rung,
/// which is the Responses API maximum. `.default` omits the
/// `reasoning` key entirely so the backend applies its own default.
enum AIReasoningEffort: String, Codable, CaseIterable, Identifiable, Sendable {
    case `default`
    case low
    case medium
    case high
    case xhigh

    var id: String { rawValue }

    /// The wire value, or nil when the `reasoning` key must be omitted.
    var wireValue: String? {
        switch self {
        case .default: return nil
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh: return "xhigh"
        }
    }

    var displayName: String {
        switch self {
        case .default: return String(localized: "Default")
        case .low: return String(localized: "Low")
        case .medium: return String(localized: "Medium")
        case .high: return String(localized: "High")
        case .xhigh: return String(localized: "Max")
        }
    }
}

nonisolated struct AIProviderConfig: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var kind: AIProviderKind
    var baseURL: String
    var appendV1Suffix: Bool
    var model: String
    var availableModels: [String]
    var customUserAgent: String?
    var reasoningEffort: AIReasoningEffort?
    var customIcon: AIProviderCustomIcon?
    var isEnabled: Bool
    var createdAt: Date

    /// The effort actually sent for the plan providers (Codex and
    /// Sign in with ChatGPT). A provider that never stored a value
    /// behaves as Medium — the Codex CLI's own default. An explicit
    /// `.default` still resolves to `.default`, so the caller can
    /// omit the `reasoning` key.
    var resolvedReasoningEffort: AIReasoningEffort {
        reasoningEffort ?? .medium
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        kind: AIProviderKind,
        baseURL: String? = nil,
        appendV1Suffix: Bool? = nil,
        model: String? = nil,
        availableModels: [String]? = nil,
        customUserAgent: String? = nil,
        reasoningEffort: AIReasoningEffort? = nil,
        customIcon: AIProviderCustomIcon? = nil,
        isEnabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL ?? kind.defaultBaseURL
        self.appendV1Suffix = appendV1Suffix ?? kind.defaultAppendV1Suffix
        self.model = model ?? kind.defaultModel
        self.availableModels = availableModels ?? kind.recommendedModels
        self.customUserAgent = customUserAgent
        self.reasoningEffort = reasoningEffort
        self.customIcon = customIcon
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    var resolvedBaseURL: String {
        AIURLBuilder.normalizedBaseURL(baseURL, appendV1: appendV1Suffix)
    }

    var mergedModels: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for candidate in ([model] + availableModels + kind.recommendedModels) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

// MARK: - Active Selection

nonisolated enum AIActiveSelection: Codable, Equatable, Hashable, Sendable {
    case appleIntelligence
    case applePrivateCloudCompute
    case custom(providerId: String)
}

// MARK: - URL Builder

nonisolated enum AIURLBuilder {
    static func normalizedBaseURL(_ raw: String, appendV1: Bool) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if !trimmed.isEmpty, !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        guard appendV1, !trimmed.isEmpty else { return trimmed }

        if let url = URL(string: trimmed) {
            let path = url.path.lowercased()
            let alreadyVersioned = path.hasSuffix("/v1")
                || path.hasSuffix("/v1beta")
                || path.hasSuffix("/v1beta/openai")
                || path.hasSuffix("/v2")
                || path.hasSuffix("/v3")
                || path.hasSuffix("/v4")
                || path.hasSuffix("/chat/completions")
                || path.hasSuffix("/messages")
            if !alreadyVersioned {
                return trimmed + "/v1"
            }
        }
        return trimmed
    }

    static func endpointURL(baseURL: String, appendV1: Bool, path: String) -> URL? {
        let base = normalizedBaseURL(baseURL, appendV1: appendV1)
        guard !base.isEmpty else { return nil }
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if base.lowercased().hasSuffix("/" + cleanPath.lowercased()) {
            return URL(string: base)
        }
        return URL(string: "\(base)/\(cleanPath)")
    }
}

// MARK: - Connection Test Result

nonisolated struct AIProviderTestResult: Equatable, Sendable {
    let succeeded: Bool
    let latencyMs: Int
    let message: String
    let discoveredModels: [String]
}

// MARK: - Provider Store

@MainActor
@Observable
final class AIProviderStore {
    static let shared = AIProviderStore()

    private static let providersStorageKey = "sb.moe.tamio.ai.providers.v1"
    private static let activeSelectionStorageKey = "sb.moe.tamio.ai.activeSelection.v1"
    private static let pccEnabledStorageKey = "sb.moe.tamio.ai.pccEnabled.v1"
    private static let keychainService = "sb.moe.tamio.ai.apikeys"

    private(set) var providers: [AIProviderConfig] = []
    private(set) var activeSelection: AIActiveSelection = .appleIntelligence
    var privateCloudComputeEnabled: Bool = true {
        didSet {
            defaults.set(privateCloudComputeEnabled, forKey: Self.pccEnabledStorageKey)
        }
    }

    private let defaults: UserDefaults
    private let keychain: Keychain
    private let session: URLSession

    init(
        defaults: UserDefaults = .standard,
        session: URLSession = .shared
    ) {
        self.defaults = defaults
        self.keychain = Keychain(service: Self.keychainService)
        self.session = session
        if let storedPCC = defaults.object(forKey: Self.pccEnabledStorageKey) as? Bool {
            self.privateCloudComputeEnabled = storedPCC
        }
        loadFromDisk()
    }

    // MARK: - Queries

    var enabledProviders: [AIProviderConfig] {
        providers.filter(\.isEnabled)
    }

    func provider(id: String) -> AIProviderConfig? {
        providers.first { $0.id == id }
    }

    func effectiveSelection(
        appleIntelligenceAvailable: Bool,
        pccAvailable: Bool = ApplePrivateCloudComputeStatus.current == .available
    ) -> AIActiveSelection {
        let pccUsable = privateCloudComputeEnabled && pccAvailable
        switch activeSelection {
        case .custom(let id):
            if providers.contains(where: { $0.id == id && $0.isEnabled }) {
                return .custom(providerId: id)
            }
            if pccUsable { return .applePrivateCloudCompute }
            if appleIntelligenceAvailable { return .appleIntelligence }
            if let fallback = enabledProviders.first { return .custom(providerId: fallback.id) }
            return .appleIntelligence
        case .applePrivateCloudCompute:
            if pccUsable { return .applePrivateCloudCompute }
            if appleIntelligenceAvailable { return .appleIntelligence }
            if let fallback = enabledProviders.first { return .custom(providerId: fallback.id) }
            return .applePrivateCloudCompute
        case .appleIntelligence:
            if appleIntelligenceAvailable { return .appleIntelligence }
            if pccUsable { return .applePrivateCloudCompute }
            if let fallback = enabledProviders.first { return .custom(providerId: fallback.id) }
            return .appleIntelligence
        }
    }

    func activeDisplayName(appleIntelligenceAvailable: Bool) -> String {
        switch effectiveSelection(appleIntelligenceAvailable: appleIntelligenceAvailable) {
        case .appleIntelligence:
            return String(localized: "Apple Intelligence")
        case .applePrivateCloudCompute:
            return String(localized: "Apple Intelligence (PCC)")
        case .custom(let id):
            return provider(id: id)?.name ?? String(localized: "Custom AI")
        }
    }

    func activeModelSummary(appleIntelligenceAvailable: Bool) -> String {
        switch effectiveSelection(appleIntelligenceAvailable: appleIntelligenceAvailable) {
        case .appleIntelligence:
            return String(localized: "On-Device")
        case .applePrivateCloudCompute:
            return String(localized: "Private Cloud Compute")
        case .custom(let id):
            return provider(id: id)?.model ?? ""
        }
    }

    func apiKey(for providerId: String) -> String? {
        try? keychain.getString(providerId)
    }

    func hasCredential(for config: AIProviderConfig) -> Bool {
        if config.kind == .chatGPTPlan {
            // No API key exists for this kind: the credential is the
            // ChatGPT Plan sign-in, and it only counts when plan usage
            // was actually granted for the account.
            return ChatGPTPlanAuthManager.shared.isSignedIn
                && ChatGPTPlanAuthManager.shared.planUsageEnabled
        }
        if config.kind == .codexPlan {
            // No API key exists for this kind either: the credential is
            // the Codex sign-in (token + ChatGPT account ID).
            return CodexPlanAuthManager.shared.isSignedIn
        }
        if !config.kind.requiresAPIKey { return true }
        guard let key = apiKey(for: config.id) else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - ChatGPT Plan Provider

    func chatGPTPlanProvider() -> AIProviderConfig? {
        providers.first { $0.kind == .chatGPTPlan }
    }

    /// Creates the ChatGPT Plan provider the first time a ChatGPT account
    /// signs in, or returns the existing one. There is at most one: the
    /// sign-in, not a config row, identifies the account.
    @discardableResult
    func ensureChatGPTPlanProvider() -> AIProviderConfig {
        if let existing = chatGPTPlanProvider() { return existing }
        let config = AIProviderConfig(
            name: AIProviderKind.chatGPTPlan.displayName,
            kind: .chatGPTPlan
        )
        providers.append(config)
        persist()
        return config
    }

    // MARK: - Codex Plan Provider

    func codexPlanProvider() -> AIProviderConfig? {
        providers.first { $0.kind == .codexPlan }
    }

    /// Creates the Codex provider the first time a Codex account signs
    /// in, or returns the existing one. There is at most one: the
    /// sign-in, not a config row, identifies the account.
    @discardableResult
    func ensureCodexPlanProvider() -> AIProviderConfig {
        if let existing = codexPlanProvider() { return existing }
        let config = AIProviderConfig(
            name: AIProviderKind.codexPlan.displayName,
            kind: .codexPlan
        )
        providers.append(config)
        persist()
        return config
    }

    // MARK: - Mutations

    func addProvider(_ config: AIProviderConfig, apiKey: String?, makeActive: Bool = true) throws {
        var clean = config
        clean.name = clean.name.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.baseURL = clean.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.model = clean.model.trimmingCharacters(in: .whitespacesAndNewlines)

        if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            try keychain.set(key, key: clean.id)
        }
        providers.append(clean)
        if makeActive {
            activeSelection = .custom(providerId: clean.id)
        }
        persist()
    }

    func updateProvider(_ config: AIProviderConfig, apiKey: String?) throws {
        guard let index = providers.firstIndex(where: { $0.id == config.id }) else { return }
        var clean = config
        clean.name = clean.name.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.baseURL = clean.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.model = clean.model.trimmingCharacters(in: .whitespacesAndNewlines)

        if let key = apiKey {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try? keychain.remove(clean.id)
            } else {
                try keychain.set(trimmed, key: clean.id)
            }
        }
        providers[index] = clean
        if !clean.isEnabled, activeSelection == .custom(providerId: clean.id) {
            activeSelection = enabledProviders.first.map { .custom(providerId: $0.id) } ?? .appleIntelligence
        }
        persist()
    }

    func deleteProvider(id: String) {
        providers.removeAll { $0.id == id }
        try? keychain.remove(id)
        if activeSelection == .custom(providerId: id) {
            activeSelection = enabledProviders.first.map { .custom(providerId: $0.id) } ?? .appleIntelligence
        }
        persist()
    }

    func selectActive(_ selection: AIActiveSelection) {
        activeSelection = selection
        persist()
    }

    func setModel(_ model: String, for providerId: String) {
        guard let index = providers.firstIndex(where: { $0.id == providerId }) else { return }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        providers[index].model = trimmed
        if !providers[index].availableModels.contains(trimmed) {
            providers[index].availableModels.insert(trimmed, at: 0)
        }
        persist()
    }

    func importFromBackup(
        providers imported: [AIProviderConfig],
        apiKeys: [String: String],
        activeSelection importedSelection: AIActiveSelection?,
        replaceExisting: Bool
    ) {
        if replaceExisting {
            for existing in providers {
                try? keychain.remove(existing.id)
            }
            providers = imported
        } else {
            for item in imported {
                if let idx = providers.firstIndex(where: { $0.id == item.id }) {
                    providers[idx] = item
                } else {
                    providers.append(item)
                }
            }
        }
        for (providerID, rawKey) in apiKeys {
            let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                try? keychain.set(trimmed, key: providerID)
            }
        }
        if let importedSelection {
            switch importedSelection {
            case .appleIntelligence:
                if replaceExisting { activeSelection = .appleIntelligence }
            case .applePrivateCloudCompute:
                if replaceExisting { activeSelection = .applePrivateCloudCompute }
            case .custom(let id):
                if providers.contains(where: { $0.id == id && $0.isEnabled }) {
                    activeSelection = .custom(providerId: id)
                }
            }
        }
        persist()
    }

    // MARK: - Model Discovery & Connection Test

    func fetchModels(for config: AIProviderConfig, apiKeyOverride: String? = nil) async throws -> [String] {
        if config.kind == .chatGPTPlan {
            return try await fetchChatGPTPlanModels(for: config)
        }
        if config.kind == .codexPlan {
            return try await fetchCodexPlanModels(for: config)
        }
        let effectiveKey = (apiKeyOverride ?? apiKey(for: config.id))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let url = AIURLBuilder.endpointURL(
            baseURL: config.baseURL,
            appendV1: config.appendV1Suffix,
            path: "models"
        ) else {
            throw RemoteLLMError.invalidURL(config.baseURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        applyAuthHeaders(to: &request, config: config, apiKey: effectiveKey)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RemoteLLMError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw RemoteLLMError.httpError(statusCode: http.statusCode, message: Self.extractErrorMessage(from: body))
        }

        let models = Self.parseModelIDs(from: data)
        if let idx = providers.firstIndex(where: { $0.id == config.id }), !models.isEmpty {
            providers[idx].availableModels = models
            persist()
        }
        return models
    }

    /// The plan model catalog: GET /v1/models with the plan access token.
    /// The response is NOT the standard API shape — it is
    /// `{ "models": [{ "slug", "display_name", "visibility" }] }` in
    /// server order, and only `visibility == "list"` entries belong in a
    /// picker. A standard `{ "data": [{ "id" }] }` shape is accepted as a
    /// fallback so a future response shape does not break the picker.
    private func fetchChatGPTPlanModels(for config: AIProviderConfig) async throws -> [String] {
        let token = try await ChatGPTPlanAuthManager.shared.validAccessToken()
        guard let url = AIURLBuilder.endpointURL(
            baseURL: config.baseURL,
            appendV1: config.appendV1Suffix,
            path: "models"
        ) else {
            throw RemoteLLMError.invalidURL(config.baseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RemoteLLMError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw RemoteLLMError.httpError(statusCode: http.statusCode, message: Self.extractErrorMessage(from: body))
        }
        let models = Self.parseChatGPTPlanModels(from: data)
        if let idx = providers.firstIndex(where: { $0.id == config.id }), !models.isEmpty {
            providers[idx].availableModels = models
            persist()
        }
        return models
    }

    /// The Codex model catalog: GET /models on the Codex backend with
    /// the Codex access token and the ChatGPT-Account-ID header. The
    /// response shape is accepted in both the standard OpenAI form
    /// (`{ "data": [{ "id" }] }`) and the plan form
    /// (`{ "models": [{ "slug" }] }`); see `parseModelIDs`.
    private func fetchCodexPlanModels(for config: AIProviderConfig) async throws -> [String] {
        let token = try await CodexPlanAuthManager.shared.validAccessToken()
        let accountID = try CodexPlanAuthManager.shared.validAccountID()
        guard let baseURL = AIURLBuilder.endpointURL(
            baseURL: config.baseURL,
            appendV1: config.appendV1Suffix,
            path: "models"
        ), var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw RemoteLLMError.invalidURL(config.baseURL)
        }
        // The Codex backend requires client_version on /models and
        // gates model visibility on it (see codexClientVersion).
        components.queryItems = [URLQueryItem(name: "client_version", value: codexClientVersion)]
        guard let url = components.url else {
            throw RemoteLLMError.invalidURL(config.baseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        request.setValue(codexOriginator, forHTTPHeaderField: "originator")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RemoteLLMError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw RemoteLLMError.httpError(statusCode: http.statusCode, message: Self.extractErrorMessage(from: body))
        }
        let models = Self.parseChatGPTPlanModels(from: data)
        if let idx = providers.firstIndex(where: { $0.id == config.id }), !models.isEmpty {
            providers[idx].availableModels = models
            // A stored model retired by OpenAI (e.g. gpt-5-codex) must
            // not stay selected once the live catalog is known: fall
            // back to the current flagship when it is listed, else
            // the first catalog entry. Only this picker default
            // changes; nothing else in the stored config is rewritten.
            if !models.contains(providers[idx].model) {
                providers[idx].model = models.first(where: { $0 == AIProviderKind.codexPlan.defaultModel }) ?? models[0]
            }
            persist()
        }
        return models
    }

    nonisolated static func parseChatGPTPlanModels(from data: Data) -> [String] {        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        if let items = json["models"] as? [[String: Any]] {
            return items.compactMap { item -> String? in
                guard let slug = item["slug"] as? String, !slug.isEmpty else { return nil }
                if let visibility = item["visibility"] as? String, visibility != "list" {
                    return nil
                }
                return slug
            }
        }
        return parseModelIDs(from: data)
    }

    func testConnection(for config: AIProviderConfig, apiKeyOverride: String? = nil) async -> AIProviderTestResult {
        let start = ContinuousClock.now
        if config.kind == .codexPlan {
            guard CodexPlanAuthManager.shared.isSignedIn else {
                return AIProviderTestResult(
                    succeeded: false,
                    latencyMs: 0,
                    message: String(localized: "Sign in with Codex first."),
                    discoveredModels: []
                )
            }
            do {
                let models = try await fetchModels(for: config)
                let ms = elapsedMilliseconds(since: start)
                return AIProviderTestResult(
                    succeeded: true,
                    latencyMs: ms,
                    message: models.isEmpty
                        ? String(localized: "Connected")
                        : String(localized: "Connected · \(models.count) models available"),
                    discoveredModels: models
                )
            } catch {
                return AIProviderTestResult(
                    succeeded: false,
                    latencyMs: elapsedMilliseconds(since: start),
                    message: error.localizedDescription,
                    discoveredModels: []
                )
            }
        }
        if config.kind == .chatGPTPlan {
            guard ChatGPTPlanAuthManager.shared.isSignedIn else {
                return AIProviderTestResult(
                    succeeded: false,
                    latencyMs: 0,
                    message: String(localized: "Sign in with ChatGPT first."),
                    discoveredModels: []
                )
            }
            guard ChatGPTPlanAuthManager.shared.planUsageEnabled else {
                return AIProviderTestResult(
                    succeeded: false,
                    latencyMs: 0,
                    message: String(localized: "ChatGPT plan use isn’t enabled for this account."),
                    discoveredModels: []
                )
            }
            do {
                let models = try await fetchModels(for: config)
                let ms = elapsedMilliseconds(since: start)
                return AIProviderTestResult(
                    succeeded: true,
                    latencyMs: ms,
                    message: models.isEmpty
                        ? String(localized: "Connected")
                        : String(localized: "Connected · \(models.count) models available"),
                    discoveredModels: models
                )
            } catch {
                return AIProviderTestResult(
                    succeeded: false,
                    latencyMs: elapsedMilliseconds(since: start),
                    message: error.localizedDescription,
                    discoveredModels: []
                )
            }
        }
        let effectiveKey = (apiKeyOverride ?? apiKey(for: config.id))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if config.kind.requiresAPIKey, (effectiveKey ?? "").isEmpty {
            return AIProviderTestResult(
                succeeded: false,
                latencyMs: 0,
                message: String(localized: "Please enter an API key first."),
                discoveredModels: []
            )
        }

        do {
            let models = try await fetchModels(for: config, apiKeyOverride: effectiveKey)
            let ms = elapsedMilliseconds(since: start)
            let msg = models.isEmpty
                ? String(localized: "Connected")
                : String(localized: "Connected · \(models.count) models available")
            return AIProviderTestResult(succeeded: true, latencyMs: ms, message: msg, discoveredModels: models)
        } catch {
            // Some Anthropic-compatible relays omit /models; fall back to a minimal Messages ping.
            if config.kind.wireFormat == .anthropicMessages {
                do {
                    try await pingAnthropicEndpoint(config: config, apiKey: effectiveKey)
                    let ms = elapsedMilliseconds(since: start)
                    return AIProviderTestResult(
                        succeeded: true,
                        latencyMs: ms,
                        message: String(localized: "Connected"),
                        discoveredModels: []
                    )
                } catch {
                    return AIProviderTestResult(
                        succeeded: false,
                        latencyMs: elapsedMilliseconds(since: start),
                        message: error.localizedDescription,
                        discoveredModels: []
                    )
                }
            }
            return AIProviderTestResult(
                succeeded: false,
                latencyMs: elapsedMilliseconds(since: start),
                message: error.localizedDescription,
                discoveredModels: []
            )
        }
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func pingAnthropicEndpoint(config: AIProviderConfig, apiKey: String?) async throws {
        guard let url = AIURLBuilder.endpointURL(
            baseURL: config.baseURL,
            appendV1: config.appendV1Suffix,
            path: "messages"
        ) else {
            throw RemoteLLMError.invalidURL(config.baseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request, config: config, apiKey: apiKey)

        let body: [String: Any] = [
            "model": config.model.isEmpty ? config.kind.defaultModel : config.model,
            "max_tokens": 8,
            "messages": [["role": "user", "content": "ping"]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RemoteLLMError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw RemoteLLMError.httpError(statusCode: http.statusCode, message: Self.extractErrorMessage(from: text))
        }
    }

    private func applyAuthHeaders(to request: inout URLRequest, config: AIProviderConfig, apiKey: String?) {
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveToken = (trimmedKey?.isEmpty == false) ? trimmedKey : config.kind.defaultAuthToken

        switch config.kind.wireFormat {
        case .openAIChatCompletions, .openAIResponses:
            if let token = effectiveToken, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        case .anthropicMessages:
            if let token = effectiveToken, !token.isEmpty {
                request.setValue(token, forHTTPHeaderField: "x-api-key")
            }
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        if let ua = config.customUserAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
    }

    nonisolated static func parseModelIDs(from data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        if let items = json["data"] as? [[String: Any]] {
            return items.compactMap { $0["id"] as? String }.sorted()
        }
        if let items = json["models"] as? [[String: Any]] {
            return items.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }.sorted()
        }
        return []
    }

    nonisolated static func extractErrorMessage(from body: String) -> String {
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if let errorObj = json["error"] as? [String: Any],
               let msg = errorObj["message"] as? String, !msg.isEmpty
            {
                return msg
            }
            if let msg = json["message"] as? String, !msg.isEmpty {
                return msg
            }
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 240 ? String(trimmed.prefix(240)) + "…" : trimmed
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        if let data = defaults.data(forKey: Self.providersStorageKey),
           let decoded = try? JSONDecoder().decode([AIProviderConfig].self, from: data)
        {
            providers = decoded
        }
        if let data = defaults.data(forKey: Self.activeSelectionStorageKey),
           let decoded = try? JSONDecoder().decode(AIActiveSelection.self, from: data)
        {
            activeSelection = decoded
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(providers) {
            defaults.set(data, forKey: Self.providersStorageKey)
        }
        if let data = try? JSONEncoder().encode(activeSelection) {
            defaults.set(data, forKey: Self.activeSelectionStorageKey)
        }
    }
}
