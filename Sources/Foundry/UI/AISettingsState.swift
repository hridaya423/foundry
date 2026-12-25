import Foundation
import SwiftUI
import FoundryServices
import Observation

@MainActor
@Observable
final class AISettingsState {
    var aiProfiles: [AIProviderProfile]
    var defaultAIProfileID: UUID?
    var fallbackAIProfileIDs: [UUID]
    var selectedAIProfileID: UUID?
    var aiCredentialInput = ""
    var aiProfileStatus: String? { didSet { aiProfileStatusIsError = false } }
    private(set) var aiProfileStatusIsError = false
    var aiProfileTestingID: UUID?
    var aiAvailableModels: [AIModel] = []
    var aiModelsLoading = false
    var codexLoginState: CodexLoginState
    var codexDeviceAuthorization: OpenAIDeviceAuthorization?
    var acceptedCodexPrivateBackendWarning: Bool
    var settingsPersistenceError: String?
    private(set) var hasCredentialByProfileID: [UUID: Bool] = [:]

    private let configService: ConfigService
    private let diagnostics: DiagnosticsService
    private let aiCredentialStore: AICredentialStore
    private let codexOAuthService: OpenAICodexOAuthService
    private let modelListFetcher: @Sendable (AIProviderProfile) async -> AIModelListResult
    private var aiProfileTestTask: Task<Void, Never>?
    private var aiModelTask: Task<Void, Never>?
    private var codexOAuthTask: Task<Void, Never>?
    private var credentialRefreshTask: Task<Void, Never>?

    init(
        config: ConfigService,
        diagnostics: DiagnosticsService,
        credentialStore: any AICredentialStore = KeychainAICredentialStore(),
        codexOAuthService: OpenAICodexOAuthService = .shared,
        modelListFetcher: @escaping @Sendable (AIProviderProfile) async -> AIModelListResult = { await AITransportRouter.models(profile: $0) }
    ) {
        self.configService = config
        self.diagnostics = diagnostics
        self.aiCredentialStore = credentialStore
        self.codexOAuthService = codexOAuthService
        self.modelListFetcher = modelListFetcher
        self.aiProfiles = config.current.ai.profiles
        self.defaultAIProfileID = config.current.ai.defaultProfileID
        self.fallbackAIProfileIDs = config.current.ai.fallbackProfileIDs
        self.selectedAIProfileID = config.current.ai.defaultProfileID ?? config.current.ai.profiles.first?.id
        self.codexLoginState = .disconnected
        self.codexDeviceAuthorization = nil
        self.acceptedCodexPrivateBackendWarning = config.current.ai.acceptedCodexPrivateBackendWarning
        self.settingsPersistenceError = nil
    }

    /// Re-mirrors the config onto stored fields — called after a backup
    /// restore replaces config.json underneath the running app.
    func reloadFromConfig() {
        let ai = configService.current.ai
        aiProfiles = ai.profiles
        defaultAIProfileID = ai.defaultProfileID
        fallbackAIProfileIDs = ai.fallbackProfileIDs
        selectedAIProfileID = ai.defaultProfileID ?? ai.profiles.first?.id
        acceptedCodexPrivateBackendWarning = ai.acceptedCodexPrivateBackendWarning
        hasCredentialByProfileID.removeAll()
        refreshCredentialStatus()
    }

    var selectedAIProfile: AIProviderProfile? {
        guard let selectedAIProfileID else { return nil }
        return aiProfiles.first { $0.id == selectedAIProfileID }
    }

    func selectAIProfile(_ id: UUID) {
        selectedAIProfileID = id
        aiCredentialInput = ""
        aiProfileStatus = nil
        if hasCredentialByProfileID[id] == nil, let profile = selectedAIProfile {
            refreshCredentialStatus(for: [profile])
        }
        refreshAIModels()
    }

    func addAIProfile(presetID: String) {
        guard let preset = AIProviderPreset.find(presetID) else { return }
        let profile = preset.makeProfile()
        aiProfiles.append(profile)
        selectedAIProfileID = profile.id
        hasCredentialByProfileID[profile.id] = profile.authentication == .none
        aiCredentialInput = ""
        aiProfileStatus = nil
        refreshAIModels()
        do {
            try configService.updateAIProfile(profile)
            settingsPersistenceError = nil
        } catch {
            aiProfiles.removeAll { $0.id == profile.id }
            hasCredentialByProfileID.removeValue(forKey: profile.id)
            showSettingsPersistenceError(error)
        }
    }

    func removeSelectedAIProfile() {
        guard let profile = selectedAIProfile, profile.kind != .appleFoundationModels else { return }
        let previousProfiles = aiProfiles
        let previousDefault = defaultAIProfileID
        let previousFallbacks = fallbackAIProfileIDs
        aiProfiles.removeAll { $0.id == profile.id }
        fallbackAIProfileIDs.removeAll { $0 == profile.id }
        if defaultAIProfileID == profile.id { defaultAIProfileID = aiProfiles.first(where: { $0.enabled })?.id }
        selectedAIProfileID = defaultAIProfileID ?? aiProfiles.first?.id
        aiCredentialInput = ""
        do {
            try configService.removeAIProfile(id: profile.id)
            try aiCredentialStore.delete(for: profile.id)
            hasCredentialByProfileID.removeValue(forKey: profile.id)
            settingsPersistenceError = nil
        } catch {
            aiProfiles = previousProfiles
            defaultAIProfileID = previousDefault
            fallbackAIProfileIDs = previousFallbacks
            selectedAIProfileID = profile.id
            showSettingsPersistenceError(error)
        }
    }

    func setAIProfileEnabled(_ enabled: Bool, id: UUID) {
        if enabled, let profile = aiProfiles.first(where: { $0.id == id }),
           profile.kind == .openAISubscription, acceptedCodexPrivateBackendWarning == false {
            aiProfileStatus = String(localized: "Turn on ChatGPT sign-in before enabling the unofficial backend.")
            aiProfileStatusIsError = true
            return
        }
        updateAIProfile(id: id) { profile in
            profile.enabled = enabled
        }
    }

    func setAIProfileName(_ name: String, id: UUID) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty == false else { return }
        updateAIProfile(id: id) { profile in
            profile.name = value
        }
    }

    func setAIProfileEndpoint(_ endpoint: String, id: UUID) {
        guard let value = AIEndpointPolicy.normalized(endpoint) else {
            aiProfileStatus = String(localized: "Enter an absolute HTTP or HTTPS endpoint without embedded credentials.")
            aiProfileStatusIsError = true
            return
        }
        updateAIProfile(id: id) { profile in
            profile.endpoint = value
        }
        if AIEndpointPolicy.requiresPlainHTTPWarning(value) {
            aiProfileStatus = String(localized: "This endpoint uses unencrypted HTTP. Use it only on a network you trust.")
        } else {
            aiProfileStatus = nil
        }
    }

    func setAIProfileModel(_ model: String, id: UUID) {
        let value = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty == false else {
            aiProfileStatus = String(localized: "Enter a model name.")
            aiProfileStatusIsError = true
            return
        }
        updateAIProfile(id: id) { profile in
            profile.model = value
        }
        aiProfileStatus = nil
    }

    func setDefaultAIProfile(_ id: UUID) {
        let previous = defaultAIProfileID
        defaultAIProfileID = id
        do {
            try configService.setDefaultAIProfile(id: id)
            settingsPersistenceError = nil
        } catch {
            defaultAIProfileID = previous
            showSettingsPersistenceError(error)
        }
    }

    func setAIFallback(_ enabled: Bool, id: UUID) {
        let previous = fallbackAIProfileIDs
        if enabled {
            fallbackAIProfileIDs.append(contentsOf: fallbackAIProfileIDs.contains(id) ? [] : [id])
        } else {
            fallbackAIProfileIDs.removeAll { $0 == id }
        }
        do {
            try configService.setAIFallbackProfiles(fallbackAIProfileIDs)
            settingsPersistenceError = nil
        } catch {
            fallbackAIProfileIDs = previous
            showSettingsPersistenceError(error)
        }
    }

    func setAIProfileAPIKey(_ value: String, id: UUID) {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if key.isEmpty {
                try aiCredentialStore.delete(for: id)
                hasCredentialByProfileID[id] = false
                aiProfileStatus = String(localized: "Credential removed.")
            } else {
                try aiCredentialStore.save(.apiKey(key), for: id)
                hasCredentialByProfileID[id] = true
                aiProfileStatus = String(localized: "Credential stored in Keychain.")
            }
            aiCredentialInput = ""
        } catch {
            aiProfileStatus = String(localized: "Could not update the Keychain credential.")
            aiProfileStatusIsError = true
            diagnostics.log("AI credential update failed: \(error.localizedDescription)")
        }
    }

    func setCodexPrivateBackendWarningAccepted(_ accepted: Bool) {
        let previous = acceptedCodexPrivateBackendWarning
        acceptedCodexPrivateBackendWarning = accepted
        var ai = configService.current.ai
        ai.acceptedCodexPrivateBackendWarning = accepted
        do {
            try configService.updateAIConfig(ai)
            settingsPersistenceError = nil
        } catch {
            acceptedCodexPrivateBackendWarning = previous
            showSettingsPersistenceError(error)
        }
    }

    func loginCodexBrowser() {
        guard acceptedCodexPrivateBackendWarning, let profile = selectedAIProfile, profile.kind == .openAISubscription else {
            aiProfileStatus = String(localized: "Review and accept the private Codex backend warning before signing in.")
            return
        }
        codexOAuthTask?.cancel()
        codexDeviceAuthorization = nil
        persistCodexLoginMethod(.browser)
        codexLoginState = .waitingForBrowser
        aiProfileStatus = String(localized: "Complete ChatGPT sign-in in your browser.")
        codexOAuthTask = Task { [weak self] in
            do {
                _ = try await self?.codexOAuthService.browserLogin(profileID: profile.id)
                guard Task.isCancelled == false else { return }
                self?.codexLoginState = .connected
                self?.hasCredentialByProfileID[profile.id] = true
                self?.aiProfileStatus = String(localized: "ChatGPT subscription connected.")
                self?.updateAIProfile(id: profile.id) { $0.enabled = true }
            } catch {
                guard Task.isCancelled == false else { return }
                self?.codexLoginState = .failed(error.localizedDescription)
                self?.aiProfileStatus = error.localizedDescription
                self?.aiProfileStatusIsError = true
            }
        }
    }

    func requestCodexDeviceLogin() {
        guard acceptedCodexPrivateBackendWarning, selectedAIProfile?.kind == .openAISubscription else {
            aiProfileStatus = String(localized: "Review and accept the private Codex backend warning before signing in.")
            return
        }
        codexOAuthTask?.cancel()
        persistCodexLoginMethod(.device)
        codexLoginState = .starting
        aiProfileStatus = String(localized: "Requesting a device code…")
        codexOAuthTask = Task { [weak self] in
            do {
                let authorization = try await self?.codexOAuthService.requestDeviceAuthorization()
                guard let authorization, Task.isCancelled == false else { return }
                self?.codexDeviceAuthorization = authorization
                self?.codexLoginState = .waitingForDeviceApproval
                self?.aiProfileStatus = String(localized: "Open \(authorization.verificationURL) and enter \(authorization.userCode).")
            } catch {
                guard Task.isCancelled == false else { return }
                self?.codexLoginState = .failed(error.localizedDescription)
                self?.aiProfileStatus = error.localizedDescription
                self?.aiProfileStatusIsError = true
            }
        }
    }

    func completeCodexDeviceLogin() {
        guard let authorization = codexDeviceAuthorization, let profile = selectedAIProfile, profile.kind == .openAISubscription else { return }
        codexLoginState = .exchangingCode
        aiProfileStatus = String(localized: "Waiting for ChatGPT device approval…")
        codexOAuthTask?.cancel()
        codexOAuthTask = Task { [weak self] in
            do {
                _ = try await self?.codexOAuthService.completeDeviceLogin(authorization, profileID: profile.id)
                guard Task.isCancelled == false else { return }
                self?.codexDeviceAuthorization = nil
                self?.codexLoginState = .connected
                self?.hasCredentialByProfileID[profile.id] = true
                self?.aiProfileStatus = String(localized: "ChatGPT subscription connected.")
                self?.updateAIProfile(id: profile.id) { $0.enabled = true }
            } catch {
                guard Task.isCancelled == false else { return }
                self?.codexLoginState = .failed(error.localizedDescription)
                self?.aiProfileStatus = error.localizedDescription
                self?.aiProfileStatusIsError = true
            }
        }
    }

    func cancelCodexLogin() {
        codexOAuthTask?.cancel()
        codexOAuthTask = nil
        Task { await codexOAuthService.cancelCurrentLogin() }
        codexDeviceAuthorization = nil
        codexLoginState = .cancelled
        aiProfileStatus = String(localized: "ChatGPT login cancelled.")
    }

    func logoutCodex() {
        guard let profile = selectedAIProfile, profile.kind == .openAISubscription else { return }
        Task { [weak self] in
            do {
                try await self?.codexOAuthService.signOut(profileID: profile.id)
                self?.codexLoginState = .disconnected
                self?.hasCredentialByProfileID[profile.id] = false
                self?.aiProfileStatus = String(localized: "ChatGPT subscription disconnected.")
                self?.updateAIProfile(id: profile.id) { $0.enabled = false }
            } catch {
                self?.aiProfileStatus = String(localized: "Could not remove the ChatGPT credential.")
                self?.aiProfileStatusIsError = true
            }
        }
    }

    func aiProfileHasCredential(_ profile: AIProviderProfile) -> Bool {
        guard profile.authentication != .none else { return true }
        return hasCredentialByProfileID[profile.id] ?? false
    }

    func refreshCredentialStatus(for profiles: [AIProviderProfile]? = nil) {
        let targets = (profiles ?? aiProfiles).filter { $0.authentication != .none }
        guard targets.isEmpty == false else { return }
        credentialRefreshTask?.cancel()
        let store = aiCredentialStore
        credentialRefreshTask = Task { [weak self] in
            let resolved = await Task.detached(priority: .utility) {
                var result: [UUID: Bool] = [:]
                result.reserveCapacity(targets.count)
                for profile in targets {
                    if Task.isCancelled { return result }
                    result[profile.id] = Self.resolveCredentialPresence(for: profile, store: store)
                }
                return result
            }.value
            guard let self, Task.isCancelled == false else { return }
            for (id, present) in resolved where self.hasCredentialByProfileID[id] != present {
                self.hasCredentialByProfileID[id] = present
            }
            self.credentialRefreshTask = nil
        }
    }

    nonisolated private static func resolveCredentialPresence(for profile: AIProviderProfile, store: any AICredentialStore) -> Bool {
        if profile.authentication == .oauth {
            do {
                guard let credential = try store.credential(for: profile.id), case let .oauth(value) = credential else { return false }
                return value.isUsable
            } catch { return false }
        }
        guard profile.authentication == .apiKey || profile.authentication == .optionalAPIKey else { return profile.authentication == .none }
        do {
            return try store.credential(for: profile.id) != nil
        } catch {
            return false
        }
    }

    func testSelectedAIProfile() {
        guard let profile = selectedAIProfile else { return }
        aiProfileTestTask?.cancel()
        aiProfileTestingID = profile.id
        aiProfileStatus = String(localized: "Testing connection…")
        aiProfileTestTask = Task { [weak self] in
            let result = await AITransportRouter.test(profile: profile)
            guard Task.isCancelled == false else { return }
            await MainActor.run {
                guard let self else { return }
                self.aiProfileTestingID = nil
                self.aiProfileStatus = result.message
                self.aiProfileStatusIsError = result.isFailure
            }
        }
    }

    func refreshAIModels() {
        aiModelTask?.cancel()
        guard let profile = selectedAIProfile, profile.capabilities.modelDiscovery else {
            aiAvailableModels = []
            aiModelsLoading = false
            return
        }
        aiModelsLoading = true
        let fetcher = modelListFetcher
        aiModelTask = Task { [weak self] in
            let result = await fetcher(profile)
            await MainActor.run {
                guard let self, Task.isCancelled == false, self.selectedAIProfileID == profile.id else { return }
                self.aiModelsLoading = false
                switch result {
                case let .loaded(models):
                    self.aiAvailableModels = models
                    self.aiProfileStatus = models.isEmpty
                        ? String(localized: "This endpoint reported no models.")
                        : String(localized: "Found \(models.count) model\(models.count == 1 ? "" : "s").")
                case let .failed(message):
                    self.aiAvailableModels = []
                    self.aiProfileStatus = String(localized: "Could not load models. \(message)")
                    self.aiProfileStatusIsError = true
                }
            }
        }
    }

    func shutdown() {
        aiProfileTestTask?.cancel()
        aiProfileTestTask = nil
        aiModelTask?.cancel()
        aiModelTask = nil
        codexOAuthTask?.cancel()
        codexOAuthTask = nil
        credentialRefreshTask?.cancel()
        credentialRefreshTask = nil
        Task { await codexOAuthService.cancelCurrentLogin() }
    }

    private func persistCodexLoginMethod(_ method: OpenAICodexLoginMethod) {
        var ai = configService.current.ai
        ai.codexLoginMethod = method
        do {
            try configService.updateAIConfig(ai)
        } catch {
            showSettingsPersistenceError(error)
        }
    }

    private func updateAIProfile(id: UUID, change: (inout AIProviderProfile) -> Void) {
        guard let index = aiProfiles.firstIndex(where: { $0.id == id }) else { return }
        let previous = aiProfiles[index]
        var profile = previous
        change(&profile)
        aiProfiles[index] = profile
        do {
            try configService.updateAIProfile(profile)
            settingsPersistenceError = nil
        } catch {
            aiProfiles[index] = previous
            showSettingsPersistenceError(error)
        }
    }

    private func showSettingsPersistenceError(_ error: Error) {
        settingsPersistenceError = String(localized: "Preferences could not be saved. Your previous settings were kept.")
        diagnostics.log("Settings persistence failed: \(error.localizedDescription)")
    }
}
