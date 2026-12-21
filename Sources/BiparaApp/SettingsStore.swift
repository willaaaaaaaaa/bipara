import BiparaCore
import Foundation

/// Interface language for app chrome only; document text and translation
/// direction are unaffected.
public enum InterfaceLanguage: String, Codable, Sendable, CaseIterable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
}

/// System-default appearance with explicit Light/Dark overrides.
public enum AppearanceMode: String, Codable, Sendable, CaseIterable {
    case system
    case light
    case dark
}

public enum AppTheme: String, Codable, Sendable, CaseIterable {
    case dynamicCapsule, smokedGlass, gradientFrame

    var title: String {
        switch self {
        case .dynamicCapsule: "Dynamic Capsule"
        case .smokedGlass: "Smoked Glass"
        case .gradientFrame: "Gradient Frame"
        }
    }
}

public enum ReadingWidth: String, Codable, Sendable, CaseIterable {
    case standard, wide, window
}

/// Reading typography shared across all tabs.
public struct ReadingTypography: Codable, Sendable, Equatable {
    public enum Family: String, Codable, Sendable, CaseIterable {
        case monospaced
        case system
        case serif
    }

    public enum LineHeight: String, Codable, Sendable, CaseIterable {
        case editor = "1.50"
        case compact = "1.45"
        case comfortable = "1.70"
        case spacious = "1.95"
    }

    public var family: Family
    /// Reading text size in points; 12...28, default 12.
    public var size: Double
    public var lineHeight: LineHeight

    public init(family: Family = .monospaced, size: Double = 12, lineHeight: LineHeight = .editor) {
        self.family = family
        self.size = size
        self.lineHeight = lineHeight
    }
}

/// The single versioned preferences record persisted in UserDefaults
/// (schema 2). Layout is per-document and deliberately not part of
/// preferences.
public struct PreferencesRecord: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var interfaceLanguage: InterfaceLanguage
    public var appearance: AppearanceMode
    private var preferredTheme: AppTheme?
    public var theme: AppTheme {
        get { preferredTheme ?? .dynamicCapsule }
        set { preferredTheme = newValue == .dynamicCapsule ? nil : newValue }
    }
    public var typography: ReadingTypography
    public var modelConfigurations: [ModelConfigurationRecord]
    public var defaultModelConfigurationID: UUID?
    public var preferredTranslationDirection: Direction?
    public var preferredReadingWidth: ReadingWidth?
    public var skipDocumentSavePrompt: Bool?
    public var autoCheckForUpdates: Bool?

    public var translationDirection: Direction { preferredTranslationDirection ?? .auto }
    public var readingWidth: ReadingWidth { preferredReadingWidth ?? .wide }
    public var dontAskToSaveOnClose: Bool { skipDocumentSavePrompt ?? false }
    public var automaticUpdateChecksEnabled: Bool { autoCheckForUpdates ?? false }

    public init(
        schemaVersion: Int = 2,
        interfaceLanguage: InterfaceLanguage = .english,
        appearance: AppearanceMode = .system,
        typography: ReadingTypography = ReadingTypography(),
        modelConfigurations: [ModelConfigurationRecord] = [],
        defaultModelConfigurationID: UUID? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.interfaceLanguage = interfaceLanguage
        self.appearance = appearance
        self.typography = typography
        self.modelConfigurations = modelConfigurations
        self.defaultModelConfigurationID = defaultModelConfigurationID ?? modelConfigurations.first?.id
    }

    public func configuration(id: UUID) -> ModelConfigurationRecord? {
        modelConfigurations.first { $0.id == id }
    }

    public var defaultConfiguration: ModelConfigurationRecord? {
        defaultModelConfigurationID.flatMap { configuration(id: $0) }
    }
}

/// The v1 provider-keyed record shape, read only by migration.
private struct LegacyPreferencesRecordV1: Codable, Equatable {
    struct Provider: Codable, Equatable {
        var model: String
    }

    var schemaVersion: Int?
    var interfaceLanguage: InterfaceLanguage?
    var appearance: AppearanceMode?
    var typography: ReadingTypography?
    var defaultProvider: String?
    var providers: [String: Provider]?
}

/// A blocking load or migration failure. The preserved record (corrupt or
/// newer v2) or the original v1 data stays authoritative; ordinary Save is
/// refused until the failure is resolved. A failed migration can be
/// retried after its underlying cause (for example a transient Keychain
/// failure) is resolved.
public struct SettingsLoadFailure: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A v2 record exists but is corrupt or from a newer schema. Data
        /// is preserved; this build refuses to interpret or overwrite it.
        case corruptOrNewerRecord
        /// Legacy settings are readable, but migrating credentials waits for user action.
        case migrationPending
        /// The one-time v1→v2 migration failed and was rolled back; v1
        /// remains authoritative and readable. Retrying re-runs only the
        /// migration.
        case migrationFailed
    }

    public let kind: Kind
    /// Localization key the UI surfaces verbatim through `t()`.
    public let messageKey: String

    public init(kind: Kind, messageKey: String) {
        self.kind = kind
        self.messageKey = messageKey
    }
}

/// MainActor observable settings state with an explicit draft: Save
/// validates and commits the whole draft atomically; Cancel discards it.
/// Keychain writes are coordinated by the owner before commit (see the
/// technical design's persistence-transaction rules). Credential reads
/// for model dispatch are serialized on this actor so they can never
/// observe a half-applied draft.
@MainActor
public final class SettingsStore: ObservableObject {
    public static let defaultsKey = "dev.bipara.preferences.v2"
    public static let legacyDefaultsKey = "dev.bipara.preferences.v1"
    /// UserDefaults marker listing provider-scoped legacy keys whose
    /// deletion is still pending after a successful migration (S4); the
    /// retry never re-runs the migration or recopies credentials.
    public static let pendingLegacyCleanupKey = "dev.bipara.preferences.pendingLegacyCleanup"
    public static let schemaVersion = 2

    // Localization keys for load/maintenance outcomes (surfaced via t()).
    public static let messageCorruptOrNewer = "settings.load.corruptNewer"
    public static let messageMigrationPending = "settings.load.migrationPending"
    public static let messageMigrationFailed = "settings.load.migrationFailed"
    public static let messageMigrationCompensation = "settings.load.migrationCompensation"
    public static let messageCleanupResidue = "settings.maintenance.cleanupResidue"

    /// Draft intent is separate from the eventual Keychain mutation: only
    /// endpoint-driven clearing is undone automatically on URL restoration.
    public enum KeyDraftChange: Equatable {
        case set(String)
        case delete
        case clearForEndpointChange
    }

    @Published public private(set) var record: PreferencesRecord
    @Published public private(set) var draft: PreferencesRecord
    @Published public private(set) var keyDrafts: [UUID: KeyDraftChange] = [:]
    /// Blocking load/migration failure: preserved data stays authoritative
    /// and ordinary Save is refused (never silently reset).
    @Published public private(set) var loadFailure: SettingsLoadFailure?
    /// Non-fatal legacy-key cleanup status for Settings.
    @Published public private(set) var maintenanceNotice: String?
    public var hasDraftChanges: Bool { draft != record || !keyDrafts.isEmpty }

    private var hasDraftModelSelection = false
    private let defaults: UserDefaults
    private let keychain: (any CredentialStore)?

    public init(
        defaults: UserDefaults = .standard,
        keychain: (any CredentialStore)? = nil,
        record: PreferencesRecord? = nil
    ) {
        self.defaults = defaults
        self.keychain = keychain
        if let record {
            self.record = record
            draft = record
            return
        }
        let loaded = Self.loadOrMigrate(defaults: defaults, keychain: keychain)
        self.record = loaded.record
        draft = loaded.record
        applyMaintenanceOutcome(loaded)
    }

    /// Applies the non-record parts of a load outcome (failure state and
    /// pending-cleanup persistence).
    private func applyMaintenanceOutcome(_ loaded: LoadOutcome) {
        loadFailure = loaded.loadFailure
        maintenanceNotice = loaded.maintenanceNotice
        if loaded.persistPendingCleanup {
            defaults.set(loaded.pendingCleanupProviders, forKey: Self.pendingLegacyCleanupKey)
        } else if loaded.clearPendingCleanup {
            defaults.removeObject(forKey: Self.pendingLegacyCleanupKey)
        }
    }

    /// Starts or retries the v1→v2 migration from an explicit user action.
    public func retryMigration() {
        guard loadFailure?.kind == .migrationPending || loadFailure?.kind == .migrationFailed else { return }
        let loaded = Self.loadOrMigrate(defaults: defaults, keychain: keychain, migrate: true)
        record = loaded.record
        draft = loaded.record
        hasDraftModelSelection = false
        keyDrafts = [:]
        applyMaintenanceOutcome(loaded)
    }

    public func retryLegacyCleanup() {
        guard loadFailure == nil, let keychain else { return }
        let remaining = Self.pendingCleanupProviders(from: defaults).filter { provider in
            do { try keychain.deleteLegacyKey(provider: provider); return false }
            catch { return true }
        }
        if remaining.isEmpty { defaults.removeObject(forKey: Self.pendingLegacyCleanupKey) }
        else { defaults.set(remaining, forKey: Self.pendingLegacyCleanupKey) }
        maintenanceNotice = remaining.isEmpty ? nil : Self.messageCleanupResidue
    }

    // MARK: Draft

    public func updateDraft(_ change: (inout PreferencesRecord) -> Void) {
        guard loadFailure == nil else { return }
        let priorID = draft.defaultModelConfigurationID
        change(&draft)
        if priorID != draft.defaultModelConfigurationID {
            hasDraftModelSelection = draft.defaultModelConfigurationID != record.defaultModelConfigurationID
        }
    }

    public func selectActiveModel(_ id: UUID) throws {
        guard loadFailure == nil, record.configuration(id: id) != nil else {
            throw SettingsError.configurationUnavailable
        }
        let previous = record
        guard id != previous.defaultModelConfigurationID else { return }
        var updated = previous
        updated.defaultModelConfigurationID = id
        try requireWritablePreferences()
        try persist(try JSONEncoder().encode(updated))
        if draft.configuration(id: id) == nil {
            // The toolbar picked an entry the draft no longer contains (a
            // staged deletion): the draft's active field is unset so Save
            // demands a replacement. This reset is reconciliation output,
            // not an explicit Settings edit — a later toolbar selection of
            // an entry the draft still contains refreshes the field.
            draft.defaultModelConfigurationID = nil
            hasDraftModelSelection = false
        } else if !hasDraftModelSelection {
            draft.defaultModelConfigurationID = id
        }
        record = updated
    }

    public func setAutoCheckForUpdates(_ enabled: Bool) throws {
        guard loadFailure == nil else {
            throw SettingsError.invalidField("stored preferences record")
        }
        let target: Bool? = enabled ? true : nil
        if record.automaticUpdateChecksEnabled == enabled {
            if draft.autoCheckForUpdates != record.autoCheckForUpdates {
                draft.autoCheckForUpdates = record.autoCheckForUpdates
            }
            return
        }
        var updated = record
        updated.autoCheckForUpdates = target
        try requireWritablePreferences()
        try persist(try JSONEncoder().encode(updated))
        record = updated
        draft.autoCheckForUpdates = updated.autoCheckForUpdates
    }

    /// The credential edit staged for one configuration. A URL change in
    /// the editor supersedes an inherited key (see the editor contract);
    /// explicit Replace/Delete survives a restored URL.
    public func setKeyDraft(_ change: KeyDraftChange?, configurationID: UUID) {
        guard loadFailure == nil else { return }
        keyDrafts[configurationID] = change
    }

    public func clearKeyDraft(configurationID: UUID) {
        keyDrafts[configurationID] = nil
    }

    public func cancelDraft() {
        draft = record
        hasDraftModelSelection = false
        keyDrafts = [:]
    }

    /// Removes a configuration from the draft (S2): a committed entry's
    /// Keychain item is deleted only through the next Save transaction,
    /// so Cancel leaves the Keychain unchanged; an entry added within the
    /// same draft was never committed and simply drops its staged key.
    public func removeConfigurationFromDraft(id: UUID, replacement: UUID?) {
        let committed = record.configuration(id: id) != nil
        updateDraft { draft in
            draft.modelConfigurations.removeAll { $0.id == id }
            if draft.defaultModelConfigurationID == id {
                draft.defaultModelConfigurationID = replacement
            }
        }
        if committed {
            setKeyDraft(.delete, configurationID: id)
        } else {
            clearKeyDraft(configurationID: id)
        }
    }

    /// Commits the draft as one record. Prepared Keychain writes happen
    /// first; a Keychain failure aborts the whole save and compensates
    /// attempted writes so no half-applied preferences draft persists.
    /// A blocking load/migration failure refuses the save so preserved
    /// data can never be silently replaced by an unrelated edit.
    public func saveDraft() throws {
        if loadFailure != nil {
            // Never overwrite preserved corrupt/newer data or bypass a
            // failed migration with an unrelated edit.
            throw SettingsError.invalidField("stored preferences record")
        }
        try Self.validate(draft)
        // Public callers can edit a draft without using the sheet. Keep the
        // portable binding revision tied to every effective request change.
        for index in draft.modelConfigurations.indices {
            let updated = draft.modelConfigurations[index]
            if updated.requestOptions != nil, let original = record.configuration(id: updated.id) {
                if updated.hasSameRequest(as: original) {
                    draft.modelConfigurations[index].revision = original.revision
                } else if updated.revision == original.revision {
                    draft.modelConfigurations[index].revision = UUID()
                }
            }
        }
        var changes: [UUID: KeychainStore.KeychainChange] = [:]
        for (id, intent) in keyDrafts {
            switch intent {
            case .set(let key): changes[id] = .set(key)
            case .delete: changes[id] = .delete
            case .clearForEndpointChange:
                if record.configuration(id: id)?.credentialIdentity != draft.configuration(id: id)?.credentialIdentity {
                    changes[id] = .delete
                }
            }
        }
        for (id, change) in changes {
            if case .set(let key) = change, key.isEmpty || key.utf8.count > 4096 {
                throw SettingsError.invalidField("API key")
            }
            guard record.configuration(id: id) != nil || draft.configuration(id: id) != nil else {
                throw SettingsError.invalidField("model configuration")
            }
        }
        // Committed-endpoint credential rule (N1): an endpoint change can
        // never retain the old credential. Unless an explicit replacement
        // key is staged for the new endpoint, the committed key is deleted
        // in this same transaction — a staged-deletion cancel inside the
        // editor cannot make the old key travel to the new endpoint.
        for configuration in draft.modelConfigurations {
            guard let committed = record.configuration(id: configuration.id),
                  committed.credentialIdentity != configuration.credentialIdentity else { continue }
            if case .set = changes[configuration.id] {} else {
                changes[configuration.id] = .delete
            }
        }
        try requireWritablePreferences()
        let encoded = try JSONEncoder().encode(draft)
        var attempted: [(UUID, String?)] = []
        do {
            if !changes.isEmpty {
                guard let keychain else { throw SettingsError.keychainFailure(underlying: "unavailable") }
                for id in changes.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    do {
                        attempted.append((id, try keychain.credential(configurationID: id)))
                        switch changes[id]! {
                        case .set(let value): try keychain.setKey(value, configurationID: id)
                        case .delete: try keychain.deleteKey(configurationID: id)
                        }
                    } catch {
                        throw SettingsError.keychainFailure(underlying: "credential write failed")
                    }
                }
            }
            try persist(encoded)
        } catch {
            if let keychain {
                var restored = true
                for (id, previous) in attempted.reversed() {
                    do {
                        if let previous { try keychain.setKey(previous, configurationID: id) }
                        else { try keychain.deleteKey(configurationID: id) }
                    } catch { restored = false }
                }
                if !restored { throw SettingsError.compensationFailed }
            }
            throw error
        }
        record = draft
        hasDraftModelSelection = false
        keyDrafts = [:]
    }

    // MARK: Runtime credential resolution

    /// Resolves the frozen runtime binding to a dispatchable credential.
    /// Requires the saved configuration to still exist with the exact
    /// snapshot Base URL; a missing/changed entry is a local
    /// `configuration_unavailable`. Runs on this actor so it is serialized
    /// with Settings persistence transactions.
    public func resolveCredential(_ binding: RuntimeModelBinding) throws -> String {
        guard let configuration = record.configuration(id: binding.configurationID) else {
            throw SettingsError.configurationUnavailable
        }
        guard configuration.credentialIdentity == binding.credentialIdentity else {
            throw SettingsError.configurationUnavailable
        }
        guard let keychain else { throw SettingsError.keychainFailure(underlying: "unavailable") }
        if binding.requestOptions?.authentication == ModelAuthentication.none, !keychain.hasKey(configurationID: binding.configurationID) { return "" }
        guard let key = try keychain.credential(configurationID: binding.configurationID),
              !key.isEmpty, key.utf8.count <= 4096 else {
            throw SettingsError.missingCredential
        }
        return key
    }

    /// Configurations matching a portable snapshot for explicit binding.
    public func matchingConfigurations(for snapshot: JobSnapshot) -> [ModelConfigurationRecord] {
        record.modelConfigurations.filter {
            $0.provider == snapshot.provider && $0.modelID == snapshot.model
                && $0.profile == snapshot.profile && $0.effort == snapshot.effort
                && $0.revision == snapshot.configurationRevision
        }
    }

    public func configuration(_ id: UUID) -> ModelConfigurationRecord? {
        record.configuration(id: id)
    }

    private func requireWritablePreferences() throws {
        let key = Self.defaultsKey
        // A managed or launch-argument override masks writes to the app domain.
        guard !defaults.objectIsForced(forKey: key),
              defaults.volatileDomain(forName: UserDefaults.argumentDomain)[key] == nil else {
            throw SettingsError.preferencesWriteFailed
        }
    }

    private func persist(_ encoded: Data) throws {
        let key = Self.defaultsKey
        let previous = defaults.data(forKey: key)
        defaults.set(encoded, forKey: key)
        guard defaults.data(forKey: key) == encoded else {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
            throw SettingsError.preferencesWriteFailed
        }
    }

    // MARK: Validation

    static func validate(_ draft: PreferencesRecord) throws {
        guard draft.schemaVersion == schemaVersion else {
            throw SettingsError.invalidField("schema version")
        }
        guard (12.0...28.0).contains(draft.typography.size) else {
            throw SettingsError.invalidField("reading size")
        }
        var seenNameEffort = Set<String>()
        for configuration in draft.modelConfigurations {
            guard WorkerContract.accepts(provider: configuration.provider, profile: configuration.profile) else {
                throw SettingsError.invalidField("profile")
            }
            let modelID = configuration.modelID
            guard !modelID.isEmpty,
                  modelID == modelID.trimmingCharacters(in: .whitespacesAndNewlines),
                  !modelID.containsCRorLF,
                  modelID.utf8.count <= 256 else {
                throw SettingsError.invalidField("model id")
            }
            if let displayName = configuration.displayName {
                let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed == displayName || trimmed.isEmpty || displayName.isEmpty,
                      !displayName.containsCRorLF,
                      displayName.unicodeScalars.count <= 128 else {
                    throw SettingsError.invalidField("display name")
                }
            }
            guard case .success = CanonicalBaseURL.canonicalize(configuration.baseURL) else {
                throw SettingsError.invalidField("API Base URL")
            }
            if let api = ModelAPIProtocol.from(profile: configuration.profile) {
                guard let options = configuration.requestOptions, configuration.revision != nil,
                      ModelEffort.editable.contains(configuration.effort) else { throw SettingsError.invalidField("model configuration") }
                if let vendor = configuration.vendorLabel {
                    guard !vendor.isEmpty, vendor.count <= 128, !vendor.contains(where: { $0.isNewline }) else {
                        throw SettingsError.invalidField("vendor label")
                    }
                }
                try options.validate(protocol: api)
            } else if configuration.requestOptions != nil || configuration.revision != nil {
                throw SettingsError.invalidField("profile options")
            } else if let legacyEffort = WorkerContract.legacyEffort(profile: configuration.profile) {
                guard configuration.baseURL == WorkerContract.legacyStandardBaseURL(provider: configuration.provider),
                      configuration.effort == legacyEffort else {
                    throw SettingsError.invalidField("legacy profile connection")
                }
            } else {
                guard ModelCapabilities.supports(configuration.effort, model: modelID, provider: configuration.provider) else {
                    throw SettingsError.invalidField("effort level")
                }
            }
            // Resolved display-name/effort pairs must be unique within the
            // draft, compared after trimming with case-insensitive names.
            let key = configuration.resolvedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                + "\u{1F}" + configuration.effort.rawValue
            guard seenNameEffort.insert(key).inserted else {
                throw SettingsError.duplicateNameEffort
            }
        }
        if let defaultID = draft.defaultModelConfigurationID {
            guard draft.modelConfigurations.contains(where: { $0.id == defaultID }) else {
                throw SettingsError.invalidField("default model")
            }
        }
        if !draft.modelConfigurations.isEmpty, draft.defaultModelConfigurationID == nil {
            throw SettingsError.invalidField("default model")
        }
    }

    // MARK: Load and migration

    private struct LoadOutcome {
        var record: PreferencesRecord
        var loadFailure: SettingsLoadFailure?
        var maintenanceNotice: String?
        /// Pending legacy-key cleanup state to persist for an explicit retry.
        var pendingCleanupProviders: [String] = []
        var persistPendingCleanup = false
        var clearPendingCleanup = false
    }

    /// Loads settings without Keychain access unless migration was requested.
    /// Migration is offline and never validates account
    /// entitlement with a network call. A failed legacy-credential read
    /// aborts the migration before any destructive cleanup, leaving v1
    /// authoritative (S1).
    private static func loadOrMigrate(
        defaults: UserDefaults,
        keychain: (any CredentialStore)?,
        migrate: Bool = false
    ) -> LoadOutcome {
        // A present v2 value of any type is authoritative evidence the key
        // exists: a present-but-non-Data value blocks (corrupt) instead of
        // being treated as absent and overwritten (N2).
        if defaults.object(forKey: defaultsKey) != nil {
            guard let data = defaults.data(forKey: defaultsKey) else {
                return LoadOutcome(record: PreferencesRecord(),
                                   loadFailure: SettingsLoadFailure(
                                       kind: .corruptOrNewerRecord, messageKey: messageCorruptOrNewer))
            }
            do {
                let record = try JSONDecoder().decode(PreferencesRecord.self, from: data)
                guard record.schemaVersion == schemaVersion else {
                    // Corrupt or newer: preserve data, do not fall back.
                    return LoadOutcome(record: PreferencesRecord(),
                                       loadFailure: SettingsLoadFailure(
                                           kind: .corruptOrNewerRecord, messageKey: messageCorruptOrNewer))
                }
                let notice = pendingCleanupProviders(from: defaults).isEmpty ? nil : messageCleanupResidue
                return LoadOutcome(record: record, maintenanceNotice: notice)
            } catch {
                return LoadOutcome(record: PreferencesRecord(),
                                   loadFailure: SettingsLoadFailure(
                                       kind: .corruptOrNewerRecord, messageKey: messageCorruptOrNewer))
            }
        }
        guard let legacyData = defaults.data(forKey: legacyDefaultsKey) else {
            return LoadOutcome(record: PreferencesRecord())
        }
        // One-time migration of a valid v1 record. Any failure is blocking
        // and retryable: v1 stays authoritative, Save is refused, and
        // nothing destructive has happened.
        let legacy = try? JSONDecoder().decode(LegacyPreferencesRecordV1.self, from: legacyData)
        let preview = PreferencesRecord(
            interfaceLanguage: legacy?.interfaceLanguage ?? .english,
            appearance: legacy?.appearance ?? .system,
            typography: legacy?.typography ?? ReadingTypography())
        func migrationFailed(_ messageKey: String = messageMigrationFailed) -> LoadOutcome {
            LoadOutcome(record: preview, loadFailure: .init(kind: .migrationFailed, messageKey: messageKey))
        }
        guard let legacy else { return migrationFailed() }
        guard let providers = legacy.providers, let defaultProvider = legacy.defaultProvider,
              WorkerContract.legacyProviders.contains(defaultProvider),
              WorkerContract.legacyProviders.allSatisfy({ providers[$0] != nil }) else {
            return migrationFailed()
        }
        var entries: [ModelConfigurationRecord] = []
        for provider in WorkerContract.legacyProviders {
            guard let model = providers[provider]?.model,
                  !model.trimmingCharacters(in: .whitespaces).isEmpty,
                  model.utf8.count <= 256 else {
                return migrationFailed()
            }
            // Preserve the old effective request profile and effort: OpenAI
            // v1 with Auto, GLM v1 with Off, original hardcoded Standard
            // API URL, and the exact existing model ID. No upgrades, no
            // Coding Plan, no recommended entries.
            let entry = ModelConfigurationRecord(
                id: UUID(),
                displayName: provider == "openai" ? "OpenAI" : "GLM",
                provider: provider,
                profile: WorkerContract.legacyProfiles[provider]!,
                modelID: model,
                effort: WorkerContract.legacyEffort(profile: WorkerContract.legacyProfiles[provider]!)!,
                baseURL: WorkerContract.legacyStandardBaseURL(provider: provider))
            entries.append(entry)
        }
        if !migrate {
            return LoadOutcome(record: preview,
                               loadFailure: .init(kind: .migrationPending, messageKey: messageMigrationPending))
        }
        var migrated = preview
        migrated.modelConfigurations = entries
        migrated.defaultModelConfigurationID = entries.first { $0.provider == defaultProvider }!.id

        // Stage independent configuration-scoped copies of the two legacy
        // provider-scoped Keychain items; a missing key stays missing. A
        // FAILED read (unlike a missing item) aborts the whole migration
        // before anything is persisted or cleaned up (S1).
        var stagedKeys: [(UUID, String)] = []
        if let keychain {
            for entry in entries {
                let legacyKey: String?
                do {
                    legacyKey = try keychain.legacyCredential(provider: entry.provider)
                } catch {
                    return migrationFailed()
                }
                if let legacyKey, !legacyKey.isEmpty {
                    stagedKeys.append((entry.id, legacyKey))
                }
            }
            do {
                for (id, key) in stagedKeys {
                    try keychain.setKey(key, configurationID: id)
                }
            } catch {
                // On failure compensate staged writes and leave v1
                // authoritative and readable; report compensation failures.
                var compensationFailed = false
                for (id, _) in stagedKeys {
                    do { try keychain.deleteKey(configurationID: id) } catch { compensationFailed = true }
                }
                return migrationFailed(compensationFailed ? messageMigrationCompensation : messageMigrationFailed)
            }
        }

        // Persist, then read back the complete v2 record; only verified
        // persistence makes v2 authoritative.
        do {
            let data = try JSONEncoder().encode(migrated)
            defaults.set(data, forKey: defaultsKey)
            guard let readBack = defaults.data(forKey: defaultsKey),
                  try JSONDecoder().decode(PreferencesRecord.self, from: readBack) == migrated else {
                throw CocoaError(.coderInvalidValue)
            }
        } catch {
            defaults.removeObject(forKey: defaultsKey)
            var compensationFailed = false
            if let keychain {
                for (id, _) in stagedKeys {
                    do { try keychain.deleteKey(configurationID: id) } catch { compensationFailed = true }
                }
            }
            return migrationFailed(compensationFailed ? messageMigrationCompensation : messageMigrationFailed)
        }

        // Cleanup of superseded legacy keys/record only after verified v2
        // persistence; a cleanup failure records the minimum pending state
        // so an explicit retry performs only that cleanup — never the
        // migration, never new IDs, never credential copies (S4).
        var remainingProviders: [String] = []
        if let keychain {
            for provider in WorkerContract.legacyProviders {
                do { try keychain.deleteLegacyKey(provider: provider) }
                catch { remainingProviders.append(provider) }
            }
        }
        defaults.removeObject(forKey: legacyDefaultsKey)
        if remainingProviders.isEmpty {
            return LoadOutcome(record: migrated, clearPendingCleanup: true)
        }
        return LoadOutcome(
            record: migrated,
            maintenanceNotice: messageCleanupResidue,
            pendingCleanupProviders: remainingProviders,
            persistPendingCleanup: true)
    }

    private static func pendingCleanupProviders(from defaults: UserDefaults) -> [String] {
        guard let providers = defaults.stringArray(forKey: pendingLegacyCleanupKey) else { return [] }
        return providers.filter { WorkerContract.legacyProviders.contains($0) }
    }

    public enum SettingsError: Error, Equatable {
        case invalidField(String)
        case duplicateNameEffort
        case keychainFailure(underlying: String)
        case compensationFailed
        case preferencesWriteFailed
        case missingCredential
        case configurationUnavailable
    }
}
