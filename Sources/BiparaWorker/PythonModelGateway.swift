import BiparaCore
import Foundation

/// Real `ModelGateway` adapter: one lazily launched bundled Python worker
/// child process over pipes, per docs/design/worker-protocol.md.
///
/// The adapter owns child-process transport only — launch, handshake
/// validation, frame codec, request registry with drain accounting,
/// cancellation, watchdog, shutdown escalation, and restart isolation.
/// Document logic never sees `Process` or wire dictionaries.
public final class PythonModelGateway: ModelGateway, @unchecked Sendable {
    private let manager: WorkerManager

    public init(
        executableURL: URL,
        expectedPromptVersions: [String] = WorkerContract.promptVersions,
        expectedMaxInflight: Int = WorkerContract.maxInflightOperations,
        maxRequestsPerOwner: Int = WorkerContract.translationBatchesPerSession,
        timeouts: GatewayTimeouts = GatewayTimeouts(),
        environment: @escaping @Sendable () -> [String: String] = PythonModelGateway.sanitizedWorkerEnvironment
    ) {
        manager = WorkerManager(
            executableURL: executableURL,
            expectedPromptVersions: expectedPromptVersions,
            expectedMaxInflight: expectedMaxInflight,
            maxRequestsPerOwner: maxRequestsPerOwner,
            timeouts: timeouts,
            environment: environment
        )
    }

    public func beginTranslationAttempt() -> TranslationBatchSender {
        let attempt = WorkerAttempt()
        return { request, configuration, resolve in
            try await self.translateBatch(request, configuration: configuration, attempt: attempt, resolveCredentials: resolve)
        }
    }

    public func translateBatch(
        _ request: TranslateBatchRequest,
        configuration: ModelConfiguration
    ) async throws -> TranslateBatchResult {
        try ModelCredentials.validateKey(configuration.apiKey, for: configuration.requestOptions)
        return try await translateBatch(request, configuration: configuration) {
            ModelCredentials(apiKey: configuration.apiKey, headers: configuration.secretHeaders)
        }
    }

    public func translateBatch(
        _ request: TranslateBatchRequest,
        configuration: ModelConfiguration,
        resolveCredentials: @escaping ModelCredentialResolver
    ) async throws -> TranslateBatchResult {
        try await translateBatch(request, configuration: configuration, attempt: nil, resolveCredentials: resolveCredentials)
    }

    private func translateBatch(
        _ request: TranslateBatchRequest,
        configuration: ModelConfiguration,
        attempt: WorkerAttempt?,
        resolveCredentials: @escaping ModelCredentialResolver
    ) async throws -> TranslateBatchResult {
        try Self.validate(configuration)
        let input: [String: Any] = [
            "source_language": request.sourceLanguage.rawValue, "target_language": request.targetLanguage.rawValue,
            "context_before": request.contextBefore, "context_after": request.contextAfter,
            "units": request.units.map { ["unit_id": $0.unitID.uuidString.lowercased(), "kind": $0.kind.rawValue, "text": $0.text] },
        ]
        let markdown = WorkerContract.markdownTranslationPromptVersions.contains(request.promptVersion)
        guard WorkerContract.translationPromptVersions.contains(request.promptVersion),
              !request.singleTextRecovery || request.units.count == 1,
              request.sourceLanguage != request.targetLanguage,
              (1...WorkerContract.maxUnitsPerBatch).contains(request.units.count),
              Set(request.units.map(\.unitID)).count == request.units.count,
              request.units.allSatisfy({ unit in
                  unit.kind.isMarkdown == markdown && !unit.text.isEmpty && unit.text.isContractTrimmed
                      && unit.text.utf8.count <= (markdown ? WorkerContract.maxBatchTextBytes : WorkerContract.maxSentenceUTF8Bytes)
              }),
              request.units.reduce(0, { $0 + $1.text.utf8.count }) <= WorkerContract.maxBatchTextBytes,
              request.contextBefore.utf8.count <= WorkerContract.maxContextBytes,
              request.contextAfter.utf8.count <= WorkerContract.maxContextBytes,
              try JSONSerialization.data(withJSONObject: input, options: markdown ? [.withoutEscapingSlashes] : []).count <= WorkerContract.maxInputJSONBytes else { throw GatewayError(code: .invalidRequest, isLocal: true) }
        let payload = try Self.wirePayload(try await manager.perform(
            owner: request.ownerSessionID, route: GLMRoute(configuration),
            isTranslation: true, attempt: attempt, replayDeadline: request.rateLimitReplayDeadline
        ) { instance, requestID in
            let resolved = configuration.withCredentials(try resolveCredentials())
            try ModelCredentials.validateKey(resolved.apiKey, for: resolved.requestOptions)
            return { instance.sendTranslate(request, configuration: resolved, requestID: requestID) }
        })
        return try Self.mapTranslate(payload, requestedUnits: request.units, configuration: configuration,
                                     promptVersion: request.promptVersion)
    }

    public func alignSelection(
        _ request: AlignSelectionRequest,
        configuration: ModelConfiguration
    ) async throws -> AlignSelectionResult {
        try ModelCredentials.validateKey(configuration.apiKey, for: configuration.requestOptions)
        try Self.validate(configuration)
        let input: [String: Any] = ["reading_text": request.readingText, "counterpart_text": request.counterpartText,
            "selection": ["before": request.before, "text": request.selectedText, "after": request.after]]
        guard !request.selectedText.isEmpty, request.selectedText.utf8.count <= WorkerContract.maxAlignSelectionBytes,
              request.readingText.utf8.count + request.counterpartText.utf8.count <= WorkerContract.maxAlignTextBytes,
              TextIdentity.equal(request.before + request.selectedText + request.after, request.readingText),
              try JSONSerialization.data(withJSONObject: input).count <= WorkerContract.maxInputJSONBytes else {
            throw GatewayError(code: .invalidRequest, isLocal: true)
        }
        let payload = try Self.wirePayload(try await manager.perform(route: GLMRoute(configuration)) { instance, requestID in
            { instance.sendAlign(request, configuration: configuration, requestID: requestID) }
        })
        return try Self.mapAlign(payload, configuration: configuration, counterpart: request.counterpartText)
    }

    func diagnostics() async -> (slots: Int, waiting: Int) { await manager.diagnostics() }

    public func shutdown() async {
        await manager.shutdown()
    }

    private static func validate(_ configuration: ModelConfiguration) throws {
        guard !configuration.model.isEmpty,
              configuration.model == configuration.model.trimmingCharacters(in: .whitespacesAndNewlines),
              configuration.model.utf8.count <= 256,
              WorkerContract.accepts(provider: configuration.provider, profile: configuration.profile) else {
            throw GatewayError(code: .invalidRequest, isLocal: true)
        }
        guard ModelEffort(rawValue: configuration.effort.rawValue) != nil,
              CanonicalBaseURL.isValid(configuration.baseURL) else {
            throw GatewayError(code: .invalidRequest, isLocal: true)
        }
        if let api = ModelAPIProtocol.from(profile: configuration.profile) {
            guard let options = configuration.requestOptions, ModelEffort.editable.contains(configuration.effort) else {
                throw GatewayError(code: .invalidRequest, isLocal: true)
            }
            do { try options.validate(protocol: api) }
            catch { throw GatewayError(code: .invalidRequest, isLocal: true) }
        }
        if let legacyEffort = WorkerContract.legacyEffort(profile: configuration.profile) {
            // A legacy profile accepts only its original Standard API URL
            // and effective effort.
            guard configuration.baseURL == WorkerContract.legacyStandardBaseURL(provider: configuration.provider),
                  configuration.effort == legacyEffort else {
                throw GatewayError(code: .invalidRequest, isLocal: true)
            }
        }
    }

    // MARK: - Wire payload mapping

    /// A terminal `result` frame split into its strict data/meta objects.
    struct WirePayload {
        var data: [String: Any]
        var meta: [String: Any]
    }

    static func wirePayload(_ terminal: WireTerminal) throws -> WirePayload {
        guard let data = (try? JSONSerialization.jsonObject(with: terminal.dataJSON)) as? [String: Any],
              let meta = (try? JSONSerialization.jsonObject(with: terminal.metaJSON)) as? [String: Any] else {
            throw GatewayError(code: .invalidOutput)
        }
        return WirePayload(data: data, meta: meta)
    }

    static func mapTranslate(
        _ payload: WirePayload,
        requestedUnits: [TranslateBatchUnit], configuration: ModelConfiguration, promptVersion: String
    ) throws -> TranslateBatchResult {
        let markdown = WorkerContract.markdownTranslationPromptVersions.contains(promptVersion)
        var incompleteIDs: [UUID] = []
        var expectedRows = requestedUnits
        if let rawIDs = payload.data["incomplete_unit_ids"] {
            guard promptVersion == "translation.markdown.v5", Set(payload.data.keys) == ["translations", "incomplete_unit_ids"],
                  let ids = rawIDs as? [String], !ids.isEmpty, ids.count < requestedUnits.count else {
                throw GatewayError(code: .invalidOutput)
            }
            let missing = Set(ids)
            incompleteIDs = requestedUnits.filter { missing.contains($0.unitID.uuidString.lowercased()) }.map(\.unitID)
            guard incompleteIDs.map({ $0.uuidString.lowercased() }) == ids else { throw GatewayError(code: .invalidOutput) }
            expectedRows = requestedUnits.filter { !missing.contains($0.unitID.uuidString.lowercased()) }
        } else if Set(payload.data.keys) != ["translations"] {
            throw GatewayError(code: .invalidOutput)
        }
        guard let translated = payload.data["translations"],
              try JSONSerialization.data(withJSONObject: ["translations": translated], options: markdown ? [.withoutEscapingSlashes] : []).count <= WorkerContract.maxDecodedContentBytes else {
            throw GatewayError(code: .invalidOutput)
        }
        let rows = try jsonKey(payload.data, "translations") { value in
            try asArray(value).map { try asObject($0) }
        }
        guard rows.count == expectedRows.count else {
            throw GatewayError(code: .invalidOutput)
        }
        var translations: [TranslateBatchResult.UnitTranslation] = []
        translations.reserveCapacity(rows.count)
        for (row, unit) in zip(rows, expectedRows) {
            let id = try jsonKey(row, "unit_id") { try asString($0) }
            guard id == unit.unitID.uuidString.lowercased() else {
                throw GatewayError(code: .invalidOutput)
            }
            let text = try jsonKey(row, "text") { try asString($0) }
            let validLines = markdown
                ? !text.unicodeScalars.contains { $0.value == 13 }
                    && text.unicodeScalars.filter { $0.value == 10 }.count <= unit.text.unicodeScalars.filter { $0.value == 10 }.count
                    && text.split(separator: "\n", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !String($0).isWhitespaceOnly }
                : !text.contains(where: { $0.isNewline })
            guard Set(row.keys) == ["unit_id", "text"], !text.isEmpty, validLines,
                  text.utf8.count <= (markdown ? WorkerContract.maxMarkdownTranslationBytes : WorkerContract.maxTranslationBytes),
                  text.unicodeScalars.first.map({ !isContractWhitespace($0) }) == true,
                  text.unicodeScalars.last.map({ !isContractWhitespace($0) }) == true else {
                throw GatewayError(code: .invalidOutput)
            }
            translations.append(.init(unitID: unit.unitID, text: text))
        }
        return TranslateBatchResult(translations: translations, meta: try mapMeta(payload.meta, configuration: configuration, prompt: promptVersion), incompleteUnitIDs: incompleteIDs)
    }

    static func mapAlign(_ payload: WirePayload, configuration: ModelConfiguration, counterpart: String) throws -> AlignSelectionResult {
        guard Set(payload.data.keys) == ["status", "reason", "matches"] else { throw GatewayError(code: .invalidOutput) }
        let rows = try jsonKey(payload.data, "matches") { try asArray($0) }
        let status = try jsonKey(payload.data, "status") { try asString($0) }
        let reason = try jsonKey(payload.data, "reason") { try asString($0) }
        let match: AlignSelectionResult.Match
        switch status {
        case "matched":
            guard reason == "none" else { throw GatewayError(code: .invalidOutput) }
            let rows = try jsonKey(payload.data, "matches") { value in
                try asArray(value).map { try asObject($0) }
            }
            guard (1...WorkerContract.maxMatches).contains(rows.count) else {
                throw GatewayError(code: .invalidOutput)
            }
            var matches: [AlignSelectionResult.PhraseMatch] = []
            for row in rows {
                let quote = try jsonKey(row, "quote") { try asString($0) }
                let occurrence = try jsonKey(row, "occurrence") { try asInt($0) }
                guard Set(row.keys) == ["quote", "occurrence"], !quote.isEmpty, occurrence >= 1,
                      CorrespondenceResolver.occurrenceIndex(of: quote, in: counterpart, occurrence: occurrence) != nil else {
                    throw GatewayError(code: .invalidOutput)
                }
                matches.append(.init(quote: quote, occurrence: occurrence))
            }
            guard CorrespondenceResolver.resolveMatches(matches.map { ($0.quote, $0.occurrence) }, in: counterpart) != nil else { throw GatewayError(code: .invalidOutput) }
            match = .matched(matches: matches)
        case "no_match":
            if !rows.isEmpty {
                throw GatewayError(code: .invalidOutput)
            }
            guard ["not_expressed", "ambiguous", "selection_too_broad"].contains(reason) else { throw GatewayError(code: .invalidOutput) }
            match = .noMatch(reason: reason)
        default:
            throw GatewayError(code: .invalidOutput)
        }
        return AlignSelectionResult(match: match, meta: try mapMeta(payload.meta, configuration: configuration, prompt: "alignment.v1"))
    }

    static func mapMeta(_ raw: [String: Any], configuration: ModelConfiguration, prompt: String) throws -> GatewayMeta {
        let effort = try jsonKey(raw, "requested_effort") { try asString($0) }
        guard let requestedEffort = ModelEffort(rawValue: effort) else {
            throw GatewayError(code: .invalidOutput)
        }
        let meta = GatewayMeta(
            provider: try jsonKey(raw, "provider") { try asString($0) },
            requestedModel: try jsonKey(raw, "requested_model") { try asString($0) },
            requestedEffort: requestedEffort,
            returnedModel: try jsonKey(raw, "returned_model") { try asOptionalString($0) },
            promptVersion: try jsonKey(raw, "prompt_version") { try asString($0) },
            inputTokens: try jsonKey(raw, "input_tokens") { try asOptionalInt($0) },
            outputTokens: try jsonKey(raw, "output_tokens") { try asOptionalInt($0) }
        )
        guard meta.provider == configuration.provider, meta.requestedModel == configuration.model,
              meta.requestedEffort == configuration.effort, meta.promptVersion == prompt,
              (meta.inputTokens ?? 0) >= 0, (meta.outputTokens ?? 0) >= 0 else {
            throw GatewayError(code: .invalidOutput)
        }
        return meta
    }

    private static func isContractWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value)
    }

    // MARK: - Environment

    /// Minimal child environment: only the system temp directory is
    /// carried over. Inherited Python paths, HOME, proxy variables,
    /// provider credentials, and tracing/debug settings never reach the
    /// worker; the packaged runtime needs no user-installed interpreter.
    public static func sanitizedWorkerEnvironment() -> [String: String] {
        var environment: [String: String] = [:]
        if let tmpdir = ProcessInfo.processInfo.environment["TMPDIR"], !tmpdir.isEmpty {
            environment["TMPDIR"] = tmpdir
        }
        return environment
    }
}

/// Adapter-level timing knobs. Production defaults mirror the contract;
/// tests inject short deadlines without changing production constants.
public struct GatewayTimeouts: Sendable {
    public var startup: TimeInterval
    public var watchdog: TimeInterval
    public var shutdownTerm: TimeInterval
    public var shutdownKill: TimeInterval

    public init(
        startup: TimeInterval = WorkerContract.startupTimeoutSeconds,
        watchdog: TimeInterval = WorkerContract.transportWatchdogSeconds,
        shutdownTerm: TimeInterval = WorkerContract.shutdownGraceSeconds,
        shutdownKill: TimeInterval = 1.0
    ) {
        self.startup = startup
        self.watchdog = watchdog
        self.shutdownTerm = shutdownTerm
        self.shutdownKill = shutdownKill
    }
}

// MARK: - JSON value helpers (post-preflight frames only)

func jsonKey<T>(_ object: [String: Any], _ key: String, _ decode: (Any?) throws -> T) throws -> T {
    guard object.keysContains(key) else { throw GatewayError(code: .invalidOutput) }
    return try decode(object[key])
}

extension Dictionary where Key == String {
    func keysContains(_ key: String) -> Bool { index(forKey: key) != nil }
}

func asObject(_ value: Any?) throws -> [String: Any] {
    guard let object = value as? [String: Any] else { throw GatewayError(code: .invalidOutput) }
    return object
}

func asArray(_ value: Any?) throws -> [Any] {
    guard let array = value as? [Any] else { throw GatewayError(code: .invalidOutput) }
    return array
}

func asString(_ value: Any?) throws -> String {
    guard let string = value as? String else { throw GatewayError(code: .invalidOutput) }
    return string
}

func asOptionalString(_ value: Any?) throws -> String? {
    if value is NSNull || value == nil { return nil }
    return try asString(value)
}

/// Integer that rejects booleans and non-integral numbers.
func asInt(_ value: Any?) throws -> Int {
    guard let number = value as? NSNumber else { throw GatewayError(code: .invalidOutput) }
    if CFGetTypeID(number) == CFBooleanGetTypeID() {
        throw GatewayError(code: .invalidOutput)
    }
    let int = number.intValue
    guard number.isEqual(to: NSNumber(value: int)) else {
        throw GatewayError(code: .invalidOutput)
    }
    return int
}

func asOptionalInt(_ value: Any?) throws -> Int? {
    if value is NSNull || value == nil { return nil }
    return try asInt(value)
}
