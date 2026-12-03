import BiparaCore
import BiparaWorker
import Foundation

/// Owns cancellable document attempts; persistent identities never depend on tab order.
@MainActor
public final class TranslationCoordinator: ObservableObject {
    private let gateway: any ModelGateway
    private struct AttemptOwner: Equatable {
        let session: UUID
        let documentID: UUID
        let sourceRevision: Int
        let jobID: UUID?
        let attempt: Int

        init(_ tab: TabState) {
            session = tab.sessionID
            documentID = tab.document.documentID
            sourceRevision = tab.document.sourceRevision
            jobID = (tab.job.snapshot ?? tab.document.jobSnapshot)?.jobID
            attempt = tab.job.attemptGeneration
        }

        @MainActor func index(in workspace: WorkspaceStore) -> Int? {
            guard let index = workspace.index(of: session), AttemptOwner(workspace.tabs[index]) == self else { return nil }
            return index
        }
    }

    @MainActor private final class Attempt {
        let requested: AttemptOwner
        let requiredContentGeneration: Int?
        let jobID: UUID
        var running: AttemptOwner?
        var waitingRetries = 0
        private var deferredFailures: [CheckedContinuation<Void, Never>] = []

        init(tab: TabState, jobID: UUID) {
            requested = AttemptOwner(tab)
            requiredContentGeneration = tab.job.state == .failed && requested.jobID != nil ? nil : tab.contentGeneration
            self.jobID = jobID
        }

        func index(in workspace: WorkspaceStore) -> Int? {
            if let running { return running.index(in: workspace) }
            guard let index = requested.index(in: workspace),
                  requiredContentGeneration == nil || workspace.tabs[index].contentGeneration == requiredContentGeneration else { return nil }
            return index
        }

        func result(of task: Task<Void, Error>) async throws {
            do {
                try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            } catch let failure as Failure {
                if waitingRetries > 0 {
                    await withCheckedContinuation { deferredFailures.append($0) }
                }
                throw failure
            }
        }

        func finishedWaitingForRetry() {
            waitingRetries -= 1
            if waitingRetries == 0 {
                for continuation in deferredFailures { continuation.resume() }
                deferredFailures.removeAll()
            }
        }

        func canShare(with other: Attempt) -> Bool {
            guard jobID == other.jobID else { return false }
            return running == other.requested
                || (requested == other.requested && requiredContentGeneration == other.requiredContentGeneration)
        }
    }

    struct Failure: Error {
        let underlying: any Error
        let isCurrent: @MainActor @Sendable () -> Bool
    }

    private var active: [UUID: (attempt: Attempt, task: Task<Void, Error>)] = [:]
    private(set) var waitingCallerCount = 0

    public init(gateway: any ModelGateway) { self.gateway = gateway }

    /// Resolves a frozen runtime binding to a dispatch credential on the
    /// main actor, serialized with Settings persistence. Missing/changed
    /// configurations and missing keys are local typed errors; an already
    /// dispatched request keeps its original key.
    public typealias CredentialResolver = @MainActor @Sendable (RuntimeModelBinding) throws -> String

    public func translate(
        tabIndex: Int,
        workspace: WorkspaceStore,
        snapshot: JobSnapshot,
        binding: RuntimeModelBinding,
        credential: @escaping CredentialResolver
    ) async throws {
        guard workspace.tabs.indices.contains(tabIndex) else { return }
        do {
            try await translate(tab: workspace.tabs[tabIndex], workspace: workspace, snapshot: snapshot, binding: binding, credential: credential)
        } catch let failure as Failure {
            if failure.isCurrent() { throw failure.underlying }
        }
    }

    func translate(
        tab: TabState,
        workspace: WorkspaceStore,
        snapshot: JobSnapshot,
        binding: RuntimeModelBinding,
        credential: @escaping CredentialResolver
    ) async throws {
        let attempt = Attempt(tab: tab, jobID: snapshot.jobID)
        guard snapshot.sourceRevision == attempt.requested.sourceRevision,
              attempt.requested.jobID == nil || attempt.requested.jobID == snapshot.jobID else { return }
        let session = tab.sessionID
        try Task.checkCancellation()
        while let previous = active[session] {
            let retryingFailure = tab.job.state == .failed && previous.attempt.running == attempt.requested
            if !previous.task.isCancelled && !retryingFailure {
                guard previous.attempt.index(in: workspace) != nil, previous.attempt.canShare(with: attempt) else { return }
                waitingCallerCount += 1
                defer { waitingCallerCount -= 1 }
                return try await previous.attempt.result(of: previous.task)
            }
            waitingCallerCount += 1
            if retryingFailure { previous.attempt.waitingRetries += 1 }
            _ = try? await previous.task.value
            if retryingFailure { previous.attempt.finishedWaitingForRetry() }
            waitingCallerCount -= 1
            if active[session]?.attempt === previous.attempt { active[session] = nil }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        guard attempt.index(in: workspace) != nil else { return }
        let task = Task {
            do {
                try await self.run(attempt: attempt, workspace: workspace, snapshot: snapshot, binding: binding, credential: credential)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure(underlying: error) {
                    if let active = self.active[session], active.attempt !== attempt { return false }
                    return attempt.index(in: workspace) != nil
                }
            }
        }
        active[session] = (attempt, task)
        defer { if active[session]?.attempt === attempt { active[session] = nil } }
        try await attempt.result(of: task)
    }

    private func run(
        attempt: Attempt,
        workspace: WorkspaceStore,
        snapshot: JobSnapshot,
        binding: RuntimeModelBinding,
        credential: @escaping CredentialResolver
    ) async throws {
        try Task.checkCancellation()
        guard let index = attempt.index(in: workspace) else { return }
        let tab = workspace.tabs[index]
        guard !tab.document.source.isEmpty, !tab.document.source.isWhitespaceOnly else { throw CoordinatorError.emptyInput }
        // Preflight prompt availability per operation: a retained snapshot
        // with a retired prompt version, or one operation's version in the
        // other operation's field, cannot dispatch. Its translations stay
        // readable and exportable; the app offers an explicit Retranslate
        // (D4, N6).
        guard tab.document.supportsTranslationPrompt(snapshot.translationPromptVersion),
              WorkerContract.alignmentPromptVersions.contains(snapshot.alignmentPromptVersion) else {
            throw CoordinatorError.retiredPromptVersion
        }
        var original = tab.document
        if tab.job.snapshot != nil, let savedPlan = original.markdownPlan {
            let upgraded = savedPlan.upgradedForRetry()
            if upgraded.planVersion != savedPlan.planVersion {
                let saved = original.translations
                let compatible = saved.isEmpty ? true : await Task.detached {
                    (try? upgraded.validateTranslations(saved, language: snapshot.targetLanguage)) != nil
                }.value
                if compatible { original.markdownPlan = upgraded }
            }
        }
        try Task.checkCancellation()
        let direction: (Language, Language)
        switch original.resolvedDirection {
        case .enToZh: direction = (.en, .zh)
        case .zhToEn: direction = (.zh, .en)
        case nil, .auto: direction = try Self.resolveDirection(original.requestedDirection, source: original.markdownPlan?.prose ?? original.source)
        }
        var resolved = snapshot
        resolved.sourceLanguage = direction.0
        resolved.targetLanguage = direction.1
        original.recordJob(resolved)
        let finished = Set(original.translations.map(\.unitID))
        let units = original.units.filter { !finished.contains($0.id) }
        let plan = SourcePlan(source: original.source, paragraphs: original.paragraphs, units: units, markdownPlan: original.markdownPlan)
        let initialBatches = try SourcePlanner.formBatches(plan)
        guard !initialBatches.isEmpty else { return }
        let changesDocument = original.jobSnapshot != tab.document.jobSnapshot
            || original.resolvedDirection != tab.document.resolvedDirection
            || original.markdownPlan?.planVersion != tab.document.markdownPlan?.planVersion
        if changesDocument {
            try await Task.detached { [original] in try Self.checkDocumentSize(original) }.value
            try Task.checkCancellation()
        }
        guard let index = attempt.index(in: workspace), workspace.tabs[index].contentGeneration == tab.contentGeneration else { return }
        workspace.withTab(index) { tab in
            if changesDocument {
                tab.document.recordJob(resolved)
                tab.document.markdownPlan = original.markdownPlan
                tab.contentGeneration += 1
            }
            if tab.job.snapshot != nil || tab.job.state != .idle {
                tab.job.snapshot = resolved
                tab.job.completedUnitIDs = finished
                tab.job.totalNonblankUnits = original.units.count
                if tab.job.state != .queued {
                    if tab.job.state == .idle { tab.job.state = .paused }
                    _ = tab.job.apply(.resume(batches: Array(initialBatches.indices)))
                }
            } else {
                _ = tab.job.apply(.translate(snapshot: resolved, batches: Array(initialBatches.indices), totalNonblankUnits: original.units.count))
            }
        }
        let owner = AttemptOwner(workspace.tabs[index])
        attempt.running = owner
        let byID = Dictionary(uniqueKeysWithValues: units.map { ($0.id, $0) })
        // One child task per in-flight batch; nil error marks a
        // cancellation. Everything mutating shared state happens on this
        // actor when the outcome is consumed.
        enum BatchOutcome: Sendable {
            case success(batchID: Int, unitIDs: [UUID], result: TranslateBatchResult)
            case failure(batchID: Int, error: (any Error)?)
        }

        // A single actor-isolated owner keeps mutable scheduling state out of
        // the captures shared by the group's nested helpers.
        @MainActor final class BatchSchedule {
            var batches: [TranslationBatch]
            var firstFailure: (any Error)?
            var interruption: WorkerQueueInterruption?
            var dispatchError: (any Error)? { firstFailure ?? interruption }
            var rejections: [MarkdownRejection] = []
            let originalCount: Int

            var cancelsSubmittedBatches: Bool {
                guard let firstFailure else { return false }
                guard let error = firstFailure as? GatewayError, error.isLocal else { return true }
                // Submitted siblings can finish or fail their own credential check.
                return error.code != .configurationUnavailable && error.code != .missingCredential
            }

            init(batches: [TranslationBatch]) {
                self.batches = batches
                originalCount = batches.count
            }

            func usesSingleText(_ batchID: Int) -> Bool {
                batchID >= originalCount && batches[batchID].unitIDs.count == 1
            }
        }

        let sendBatch = gateway.beginTranslationAttempt()
        let schedule = BatchSchedule(batches: initialBatches)
        let maxInFlight = max(1, WorkerContract.translationBatchesPerSession)
        var cancelledByUser = false
        var abandoned = false

        await withTaskGroup(of: BatchOutcome.self, isolation: #isolation) { group in
            var inFlight = 0

            @MainActor func canStartMore() -> Bool {
                guard inFlight < maxInFlight, schedule.dispatchError == nil, !cancelledByUser, !abandoned,
                      let i = owner.index(in: workspace) else { return false }
                return !workspace.tabs[i].job.queuedBatchIDs.isEmpty
            }

            // Marks the attempt cancelled once: the reducer drops queued
            // work and bumps the attempt generation, so late sibling
            // outcomes can no longer commit.
            @MainActor func markCancelled() {
                cancelledByUser = true
                if let i = owner.index(in: workspace) {
                    workspace.withTab(i) { _ = $0.job.apply(.cancel) }
                }
            }

            @MainActor func failBatch(_ batchID: Int, _ error: Error) {
                if let i = owner.index(in: workspace) {
                    workspace.withTab(i) { _ = $0.job.apply(.batchFailed(batchID: batchID)) }
                }
                if schedule.firstFailure == nil { schedule.firstFailure = error }
            }

            @MainActor func queueRecovery(_ ids: [UUID], splitting: Bool) throws -> [Int] {
                let nextID = schedule.batches.count
                let remaining = WorkerContract.maxUnitRecoveryRequests - (nextID - schedule.originalCount)
                guard !ids.isEmpty, remaining > 0, schedule.firstFailure == nil else { return [] }
                let units = ids.compactMap { byID[$0] }
                let midpoint = units.count / 2
                let groups = splitting && midpoint > 0 ? [units[..<midpoint], units[midpoint...]] : [units[...]]
                guard groups.count <= remaining else { return [] }
                let batches = try groups.flatMap { group in
                    try SourcePlanner.formBatches(SourcePlan(source: plan.source, paragraphs: plan.paragraphs,
                                                            units: Array(group), markdownPlan: plan.markdownPlan))
                }
                guard batches.count <= remaining else { return [] }
                schedule.batches.append(contentsOf: batches)
                return Array(nextID..<schedule.batches.count)
            }

            @MainActor func handleUnitFailure(_ batchID: Int, _ error: GatewayError) -> Bool {
                let singleTextRecovery = schedule.usesSingleText(batchID)
                let invalidMarkdownRows = original.isMarkdown &&
                    (error.validationFailure == .invalidTranslationText || error.validationFailure == .outputTooLarge)
                guard error.code == .invalidOutput, error.validationFailure == .unitMismatch || singleTextRecovery || invalidMarkdownRows,
                      schedule.firstFailure == nil, !Task.isCancelled,
                      let i = owner.index(in: workspace),
                      workspace.tabs[i].job.activeBatchIDs.contains(batchID) else { return false }
                do {
                    let replacements = singleTextRecovery ? [] : try queueRecovery(schedule.batches[batchID].unitIDs, splitting: true)
                    workspace.withTab(i) { _ = $0.job.apply(.batchNeedsRecovery(batchID: batchID, replacementIDs: replacements)) }
                } catch {
                    failBatch(batchID, error)
                }
                return true
            }

            // Prepares and launches the next batch inside the parallelism
            // window. A lost ownership/state guard stops further starts
            // without failing the job; remaining children still drain.
            @MainActor func startNext(group: inout TaskGroup<BatchOutcome>, replayBatchID: Int? = nil) {
                guard let i = owner.index(in: workspace),
                      [.queued, .running].contains(workspace.tabs[i].job.state),
                      let batchID = replayBatchID ?? workspace.tabs[i].job.queuedBatchIDs.first else {
                    abandoned = true
                    return
                }
                let batch = schedule.batches[batchID]
                workspace.withTab(i) { tab in
                    if !tab.job.activeBatchIDs.contains(batchID) { _ = tab.job.apply(.batchDispatched(batchID: batchID)) }
                }
                guard let i = owner.index(in: workspace),
                      workspace.tabs[i].job.activeBatchIDs.contains(batchID) else {
                    abandoned = true
                    return
                }
                let requestUnits = batch.unitIDs.compactMap { id -> TranslateBatchUnit? in
                    guard let unit = byID[id], let text = original.requestText(for: unit) else { return nil }
                    return .init(unitID: id, kind: unit.kind, text: text)
                }
                guard requestUnits.count == batch.unitIDs.count else {
                    failBatch(batchID, CoordinatorError.invalidBatch)
                    return
                }
                var request = TranslateBatchRequest(
                    sourceLanguage: resolved.sourceLanguage, targetLanguage: resolved.targetLanguage,
                    contextBefore: batch.contextBefore, contextAfter: batch.contextAfter,
                    units: requestUnits, ownerSessionID: owner.session, promptVersion: resolved.translationPromptVersion
                )
                request.singleTextRecovery = schedule.usesSingleText(batchID)
                if replayBatchID != nil {
                    request.rateLimitReplayDeadline = ContinuousClock.now + WorkerContract.glmAutomaticWaitBudget
                }
                let configuration = ModelConfiguration(
                    provider: resolved.provider, model: resolved.model, profile: resolved.profile,
                    baseURL: binding.baseURL, effort: resolved.effort,
                    configurationID: binding.configurationID, requestOptions: binding.requestOptions
                )
                let unitIDs = batch.unitIDs
                inFlight += 1
                group.addTask { [request] in
                    do {
                        let result = try await sendBatch(request, configuration) {
                            guard let current = owner.index(in: workspace),
                                  workspace.tabs[current].job.activeBatchIDs.contains(batchID) else { throw CancellationError() }
                            if let failure = schedule.dispatchError { throw failure }
                            do {
                                let credentials = try ModelCredentials.decode(credential(binding))
                                try ModelCredentials.validateKey(credentials.apiKey, for: binding.requestOptions)
                                return credentials
                            } catch {
                                // Parked siblings must observe the failure even if the key is restored before their turn.
                                if !(error is CancellationError) { schedule.firstFailure = error }
                                throw error
                            }
                        }
                        return .success(batchID: batchID, unitIDs: unitIDs, result: result)
                    } catch is CancellationError {
                        return .failure(batchID: batchID, error: nil)
                    } catch {
                        return .failure(batchID: batchID, error: error)
                    }
                }
            }

            var replayedBatches: Set<Int> = []

            @MainActor func handle(_ outcome: BatchOutcome, group: inout TaskGroup<BatchOutcome>) async {
                switch outcome {
                case let .success(batchID, unitIDs, result):
                    do {
                        try Task.checkCancellation()
                        guard let i = owner.index(in: workspace), workspace.tabs[i].job.activeBatchIDs.contains(batchID) else { return }
                        let missing = Set(result.incompleteUnitIDs)
                        guard !result.translations.isEmpty,
                              missing.isEmpty || (original.isMarkdown && resolved.translationPromptVersion == WorkerContract.markdownTranslationPromptVersion),
                              result.incompleteUnitIDs == unitIDs.filter({ missing.contains($0) }),
                              result.translations.map(\.unitID) == unitIDs.filter({ !missing.contains($0) }),
                              result.meta.provider == resolved.provider, result.meta.requestedModel == resolved.model,
                              result.meta.requestedEffort == resolved.effort, result.meta.promptVersion == resolved.translationPromptVersion else {
                            throw CoordinatorError.invalidBatch
                        }
                        let replacements = try queueRecovery(result.incompleteUnitIDs, splitting: false)
                        let rejected = try await commitBatch(result, batchID: batchID, replacements: replacements,
                                                             owner: owner, workspace: workspace, language: resolved.targetLanguage)
                        schedule.rejections.append(contentsOf: rejected)
                    } catch is CancellationError {
                        if !cancelledByUser { markCancelled() }
                    } catch {
                        failBatch(batchID, error)
                    }
                case let .failure(batchID, error):
                    if Task.isCancelled { markCancelled(); return }
                    guard owner.index(in: workspace) != nil else {
                        abandoned = true
                        return
                    }
                    if let interruption = error as? WorkerQueueInterruption {
                        schedule.interruption = interruption
                    } else if let gatewayError = error as? GatewayError {
                        if schedule.firstFailure == nil, !cancelledByUser, !abandoned, !Task.isCancelled,
                           let delay = gatewayError.glmCooldown(provider: resolved.provider),
                           delay <= WorkerContract.glmAutomaticWaitBudget,
                           replayedBatches.insert(batchID).inserted {
                            if schedule.interruption == nil { startNext(group: &group, replayBatchID: batchID) }
                        } else if !handleUnitFailure(batchID, gatewayError) {
                            failBatch(batchID, gatewayError)
                        }
                    } else if let error {
                        failBatch(batchID, error)
                    } else if schedule.firstFailure == nil && !cancelledByUser {
                        // A cancellation with no earlier failure is the
                        // user cancelling the attempt.
                        markCancelled()
                    } else if let i = owner.index(in: workspace) {
                        // A sibling aborted after a failure or user cancel:
                        // clear its reducer slot (a no-op once the attempt
                        // was cancelled or the job already failed).
                        workspace.withTab(i) { _ = $0.job.apply(.batchFailed(batchID: batchID)) }
                    }
                }
            }

            while canStartMore() { startNext(group: &group) }
            while let outcome = await group.next() {
                inFlight -= 1
                await handle(outcome, group: &group)
                if schedule.cancelsSubmittedBatches || cancelledByUser {
                    // Stop paying for further batches; in-flight siblings
                    // drain and may still commit if they already finished.
                    group.cancelAll()
                } else {
                    while canStartMore() { startNext(group: &group) }
                }
            }
        }
        if cancelledByUser { throw CancellationError() }
        guard let index = owner.index(in: workspace) else { return }
        if let interruption = schedule.interruption {
            workspace.withTab(index) { tab in
                // Interrupted batches still have their coordinator reservations. A missing
                // unit outside the outstanding batches already exhausted its recovery.
                let outstanding = (tab.job.queuedBatchIDs + tab.job.activeBatchIDs).flatMap { schedule.batches[$0].unitIDs }
                if schedule.firstFailure == nil, schedule.rejections.isEmpty,
                   tab.job.completedUnitIDs.union(outstanding).count == tab.job.totalNonblankUnits {
                    _ = tab.job.apply(.workerFailed)
                } else {
                    for batchID in tab.job.activeBatchIDs { _ = tab.job.apply(.batchFailed(batchID: batchID)) }
                }
            }
            if workspace.tabs[index].job.state == .paused { throw interruption.cause }
        }
        if schedule.rejections.isEmpty, let firstFailure = schedule.firstFailure { throw firstFailure }
        if !schedule.rejections.isEmpty || workspace.tabs[index].job.state == .failed {
            let completed = workspace.tabs[index].job.completedUnitIDs
            let missing = IndexSet(original.units.enumerated().compactMap { completed.contains($0.element.id) ? nil : $0.offset + 1 })
            guard !schedule.rejections.isEmpty else { throw CoordinatorError.incompleteUnits(missing) }
            let units = schedule.rejections.sorted { $0.passage.unitNumber < $1.passage.unitNumber }
            let otherFailure = schedule.firstFailure ?? schedule.interruption?.cause ?? (missing.count > units.count ? CoordinatorError.incompleteUnits(missing) : nil)
            throw MarkdownRejections(units: units, otherFailure: otherFailure)
        }
    }

    struct MarkdownRejection: Identifiable, Sendable {
        let difference: MarkdownPlan.ValidationFailure.Difference
        let passage: MarkdownPlan.ValidationFailure.Passage
        var id: UUID { passage.id }
    }

    struct MarkdownRejections: Error {
        let units: [MarkdownRejection]
        let otherFailure: (any Error)?
    }

    private struct PreparedBatch: Sendable {
        var translations: [UnitTranslation]
        var accepted: [UUID] = []
        var rejected: [MarkdownRejection] = []
    }

    private nonisolated static func prepareBatch(
        _ incoming: [UnitTranslation], document: BiparaDocument, language: Language
    ) throws -> PreparedBatch {
        let order = Dictionary(uniqueKeysWithValues: document.units.enumerated().map { ($0.element.id, $0.offset) })
        var prepared = PreparedBatch(translations: document.translations)

        func accept(_ rows: ArraySlice<UnitTranslation>) throws {
            try Task.checkCancellation()
            let ids = rows.map(\.unitID)
            let combined = (prepared.translations + rows).sorted { order[$0.unitID, default: 0] < order[$1.unitID, default: 0] }
            do {
                if let plan = document.markdownPlan {
                    prepared.translations = try plan.preparedBatch(combined, language: language, newUnitIDs: Set(ids))
                } else {
                    prepared.translations = combined
                }
                prepared.accepted.append(contentsOf: ids)
            } catch let failure as MarkdownPlan.ValidationFailure {
                if rows.count == 1 {
                    guard let passage = failure.passages.first, passage.id == rows.first?.unitID else { throw failure }
                    prepared.rejected.append(.init(difference: failure.difference, passage: passage))
                } else {
                    let middle = rows.index(rows.startIndex, offsetBy: rows.count / 2)
                    try accept(rows[..<middle])
                    try accept(rows[middle...])
                }
            }
        }

        try accept(incoming[...])
        if !prepared.accepted.isEmpty {
            var candidate = document
            candidate.translations = prepared.translations
            try checkDocumentSize(candidate)
        }
        return prepared
    }

    nonisolated static func checkDocumentSize(_ document: BiparaDocument) throws {
        guard try DocumentCodec.encode(document).count <= WorkerContract.documentFileByteLimit else {
            throw CoordinatorError.documentTooLarge
        }
    }

    private func commitBatch(
        _ result: TranslateBatchResult, batchID: Int, replacements: [Int], owner: AttemptOwner,
        workspace: WorkspaceStore, language: Language
    ) async throws -> [MarkdownRejection] {
        let incoming: [UnitTranslation] = result.translations.map {
            .init(unitID: $0.unitID, text: $0.text, returnedModel: result.meta.returnedModel, completedAt: Date())
        }
        while let i = owner.index(in: workspace), workspace.tabs[i].job.activeBatchIDs.contains(batchID) {
            let document = workspace.tabs[i].document
            let generation = workspace.tabs[i].contentGeneration
            let task = Task.detached { try Self.prepareBatch(incoming, document: document, language: language) }
            let outcome = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard let current = owner.index(in: workspace), workspace.tabs[current].job.activeBatchIDs.contains(batchID) else { break }
            guard workspace.tabs[current].contentGeneration == generation else { continue }
            let prepared = try outcome.get()
            workspace.withTab(current) { tab in
                if prepared.accepted.isEmpty {
                    _ = tab.job.apply(.batchNeedsRecovery(batchID: batchID, replacementIDs: replacements))
                } else {
                    tab.document.translations = prepared.translations
                    tab.contentGeneration += 1
                    _ = tab.job.apply(.batchSucceeded(batchID: batchID, unitIDs: prepared.accepted, replacementIDs: replacements))
                }
            }
            return prepared.rejected
        }
        return []
    }

    public func cancel(tabIndex: Int, workspace: WorkspaceStore) {
        guard workspace.tabs.indices.contains(tabIndex) else { return }
        active[workspace.tabs[tabIndex].sessionID]?.task.cancel()
        workspace.withTab(tabIndex) { _ = $0.job.apply(.cancel) }
    }

    public func resume(tabIndex: Int, workspace: WorkspaceStore) throws {
        guard workspace.tabs.indices.contains(tabIndex) else { return }
        let tab = workspace.tabs[tabIndex]
        let finished = Set(tab.document.translations.map(\.unitID))
        let plan = SourcePlan(source: tab.document.source, paragraphs: tab.document.paragraphs,
                              units: tab.document.units.filter { !finished.contains($0.id) }, markdownPlan: tab.document.markdownPlan)
        let batches = try SourcePlanner.formBatches(plan)
        workspace.withTab(tabIndex) { _ = $0.job.apply(.resume(batches: Array(batches.indices))) }
    }

    static func resolveDirection(_ requested: Direction, source: String) throws -> (Language, Language) {
        if requested == .enToZh { return (.en, .zh) }
        if requested == .zhToEn { return (.zh, .en) }
        var chinese = 0, english = 0
        for scalar in source.unicodeScalars.lazy.filter({ !$0.isContractWhitespace }).prefix(4000) {
            if (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) || (0x20000...0x323AF).contains(scalar.value) { chinese += 1 }
            else if (65...90).contains(scalar.value) || (97...122).contains(scalar.value) { english += 1 }
        }
        if chinese > 0, chinese >= english * 2 { return (.zh, .en) }
        if english > 0, english >= chinese * 2 { return (.en, .zh) }
        throw CoordinatorError.manualDirectionRequired
    }

    public enum CoordinatorError: Error, Equatable {
        case emptyInput, manualDirectionRequired, invalidBatch, documentTooLarge, retiredPromptVersion
        case incompleteUnits(IndexSet)
    }
}
