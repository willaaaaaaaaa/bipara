import BiparaAppKit
import BiparaCore
@testable import BiparaWorker
import Foundation
import Testing

/// A scripted ModelGateway for ownership tests: it captures dispatched
/// requests and can delay or replay results after the document changed.
final class ScriptedGateway: ModelGateway, @unchecked Sendable {
    struct Recorded {
        var request: TranslateBatchRequest
        var configuration: ModelConfiguration
    }

    private let lock = NSLock()
    private var recorded: [Recorded] = []
    /// Delay before answering each request (seconds).
    var delay: TimeInterval = 0
    var barrier: TestBarrier?
    var waitsForReplyAfterCancellation = false
    var failAtDispatch: Int?
    var failureForRequest: (@Sendable (TranslateBatchRequest) -> GatewayError?)?
    var transformResult: (@Sendable (TranslateBatchRequest, inout TranslateBatchResult) -> Void)?
    /// Optional text prefix used in replies.
    var replyPrefix = "译"
    var attemptSender: TranslationBatchSender?

    func beginTranslationAttempt() -> TranslationBatchSender {
        attemptSender ?? translateBatch(_:configuration:resolveCredentials:)
    }

    private func record(_ entry: Recorded) -> (count: Int, prefix: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(entry)
        return (recorded.count, replyPrefix)
    }

    func translateBatch(
        _ request: TranslateBatchRequest,
        configuration: ModelConfiguration
    ) async throws -> TranslateBatchResult {
        let (count, prefix) = record(.init(request: request, configuration: configuration))
        if let barrier {
            if waitsForReplyAfterCancellation {
                try await Task.detached { try await barrier.arrive(count) }.value
            } else {
                try await barrier.arrive(count)
            }
        }
        if count == failAtDispatch { throw GatewayError(code: .network) }
        if let failure = failureForRequest?(request) { throw failure }
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        var result = TranslateBatchResult(
            translations: request.units.enumerated().map { index, unit in
                .init(unitID: unit.unitID, text: "\(prefix)\(count)-\(index)")
            },
            meta: GatewayMeta(
                provider: configuration.provider,
                requestedModel: configuration.model,
                requestedEffort: configuration.effort,
                returnedModel: nil,
                promptVersion: request.promptVersion,
                inputTokens: nil,
                outputTokens: nil
            )
        )
        transformResult?(request, &result)
        return result
    }

    func alignSelection(
        _ request: AlignSelectionRequest,
        configuration: ModelConfiguration
    ) async throws -> AlignSelectionResult {
        Issue.record("The desktop app must not request selection alignment.")
        throw GatewayError(code: .invalidRequest, isLocal: true)
    }

    func shutdown() async {}

    var requests: [TranslateBatchRequest] { lock.lock(); defer { lock.unlock() }; return recorded.map(\.request) }
    var configurations: [ModelConfiguration] { lock.lock(); defer { lock.unlock() }; return recorded.map(\.configuration) }

    var dispatchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.count
    }
}

/// Shared fixtures for coordinator-level tests: a frozen snapshot and
/// binding plus a static credential resolver.
@MainActor
enum DispatchFixtures {
    static func snapshot(provider: String = "openai", model: String = "gpt-4.1-mini-2025-04-14",
                         profile: String? = nil, effort: ModelEffort = .auto, revision: Int = 1) -> JobSnapshot {
        JobSnapshot(jobID: UUID(), sourceRevision: revision, sourceLanguage: .en, targetLanguage: .zh,
                    provider: provider, model: model,
                    profile: profile ?? WorkerContract.currentProfiles[provider] ?? "",
                    effort: effort,
                    translationPromptVersion: "translation.v1", alignmentPromptVersion: "alignment.v1")
    }
    static func binding(baseURL: String = WorkerContract.openAIStandardBaseURL) -> RuntimeModelBinding {
        RuntimeModelBinding(configurationID: UUID(), baseURL: baseURL, provider: "openai")
    }
    static func credential(_ key: String = "SYNTHETIC_TEST_CREDENTIAL") -> TranslationCoordinator.CredentialResolver {
        { _ in key }
    }
}

@MainActor
@Suite("Translation coordinator ownership")
struct CoordinatorTests {
    private func makeWorkspace() throws -> (WorkspaceStore, Int) {
        let workspace = WorkspaceStore()
        let index = try workspace.newTab(source: "The window is open. It rained today.")
        return (workspace, index)
    }

    @Test func translateCommitsThroughJobLifecycle() async throws {
        let gateway = ScriptedGateway()
        let coordinator = TranslationCoordinator(gateway: gateway)
        let (workspace, index) = try makeWorkspace()
        try await coordinator.translate(
            tabIndex: index, workspace: workspace,
            snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
            credential: DispatchFixtures.credential()
        )
        let tab = workspace.tabs[index]
        #expect(tab.job.state == .completed)
        #expect(tab.document.translations.count == tab.document.units.count)
        #expect(tab.document.jobSnapshot?.provider == "openai")
        #expect(tab.document.resolvedDirection == .enToZh)
        #expect(tab.contentGeneration >= 1)
        #expect(tab.isDirty) // committed work is unsaved
    }

    @Test(arguments: [false, true])
    func lateResultAfterEditCannotCommit(mismatchedIDs: Bool) async throws {
        // The scripted gateway delays its reply; the draft is applied (new
        // revision) while the batch is in flight. The late result must not
        // appear in the new revision's document.
        let gateway = ScriptedGateway()
        if mismatchedIDs {
            gateway.failureForRequest = { _ in .init(code: .invalidOutput, validationFailure: .unitMismatch) }
        }
        let barrier = TestBarrier(); gateway.barrier = barrier
        let coordinator = TranslationCoordinator(gateway: gateway)
        let (workspace, index) = try makeWorkspace()

        let job = Task {
            try await coordinator.translate(
                tabIndex: index, workspace: workspace,
                snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
                credential: DispatchFixtures.credential()
            )
        }
        await barrier.started(1)
        #expect(gateway.dispatchCount == 1)
        workspace.withTab(index) { $0.draftText = "The window is closed. It rained today." }
        try workspace.applyDraft(at: index)
        #expect(workspace.tabs[index].document.sourceRevision == 2)

        await barrier.release(1)
        try await job.value
        #expect(gateway.dispatchCount == 1)
        // Late result discarded: the new revision has no translations and
        // an idle job; the old revision's work is simply gone (by design).
        #expect(workspace.tabs[index].document.translations.isEmpty)
        #expect(workspace.tabs[index].job.state == .idle)
    }

    @Test func closedTabCannotReceiveLateResults() async throws {
        let gateway = ScriptedGateway()
        let barrier = TestBarrier(); gateway.barrier = barrier
        let coordinator = TranslationCoordinator(gateway: gateway)
        let (workspace, index) = try makeWorkspace()
        let closedSession = workspace.tabs[index].sessionID

        let job = Task {
            try await coordinator.translate(
                tabIndex: index, workspace: workspace,
                snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
                credential: DispatchFixtures.credential()
            )
        }
        await barrier.started(1)
        #expect(gateway.dispatchCount == 1)
        workspace.closeTab(at: index)
        #expect(workspace.isEmpty)

        await barrier.release(1)
        try await job.value
        // No crash, no resurrection: the workspace stays empty and the
        // closed session's identity was never reused.
        #expect(workspace.isEmpty)
        #expect(workspace.tabs.allSatisfy { $0.sessionID != closedSession })
    }

    @Test func emptyAndWhitespaceInputsRejectedWithoutDispatch() async throws {
        let gateway = ScriptedGateway()
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        _ = try workspace.newTab(source: "   \n\t")
        await #expect(throws: TranslationCoordinator.CoordinatorError.emptyInput) {
            try await coordinator.translate(
                tabIndex: 0, workspace: workspace,
                snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
                credential: DispatchFixtures.credential()
            )
        }
        #expect(gateway.dispatchCount == 0) // no model call for empty input
    }

    @Test func autoDirectionResolvesLocally() async throws {
        let gateway = ScriptedGateway()
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        _ = try workspace.newTab(source: "李明没有确认周五的会议。窗户开着。")
        try await coordinator.translate(
            tabIndex: 0, workspace: workspace,
            snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
            credential: DispatchFixtures.credential()
        )
        #expect(workspace.tabs[0].document.resolvedDirection == .zhToEn)

        let english = WorkspaceStore()
        _ = try english.newTab(source: "Revenue did not rise. It fell.")
        try await coordinator.translate(
            tabIndex: 0, workspace: english,
            snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
            credential: DispatchFixtures.credential()
        )
        #expect(english.tabs[0].document.resolvedDirection == .enToZh)
    }

    @Test func batchesDispatchInParallelWithinWindow() async throws {
        // >64 units so the plan splits into multiple batches.
        let sentences = (0..<200).map { "Sentence number \($0) with distinct content." }
        let gateway = ScriptedGateway()
        let barrier = TestBarrier(); gateway.barrier = barrier
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let index = try workspace.newTab(source: sentences.joined(separator: " "))

        let job = Task {
            try await coordinator.translate(
                tabIndex: index, workspace: workspace,
                snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
                credential: DispatchFixtures.credential()
            )
        }
        // Two batches are in flight simultaneously (the old serial loop
        // would block the second behind the first barrier).
        await barrier.started(2)
        #expect(gateway.dispatchCount == 2)
        await barrier.release(1)
        await barrier.started(3)
        #expect(gateway.dispatchCount == 3)
        await barrier.release(2)
        await barrier.started(4)
        #expect(gateway.dispatchCount == 4)
        await barrier.release(3)
        await barrier.release(4)
        try await job.value
        let tab = workspace.tabs[index]
        #expect(tab.job.state == .completed)
        #expect(tab.document.translations.count == tab.document.units.count)
    }

    @Test func batchFailureStopsDispatchAndKeepsCommittedWork() async throws {
        // Four planned batches: commit the first, then fail the second
        // while the third is parked. Observe the failure before releasing
        // that sibling, proving the fourth is withheld and committed work
        // survives without assuming continuation-resumption order.
        let sentences = (0..<200).map { "Sentence number \($0) with distinct content." }
        let gateway = ScriptedGateway()
        gateway.barrier = TestBarrier()
        gateway.failAtDispatch = 2
        let barrier = gateway.barrier!
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let index = try workspace.newTab(source: sentences.joined(separator: " "))

        let job = Task {
            try await coordinator.translate(
                tabIndex: index, workspace: workspace,
                snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
                credential: DispatchFixtures.credential()
            )
        }
        await barrier.started(2)
        await barrier.release(1)
        await barrier.started(3)
        #expect(!workspace.tabs[index].document.translations.isEmpty)
        await barrier.release(2)
        try await appWaitUntil { workspace.tabs[index].job.state == .failed }
        await barrier.release(3)
        await #expect(throws: GatewayError.self) { try await job.value }
        let tab = workspace.tabs[index]
        #expect(tab.job.state == .failed)
        // Batch 1's committed units survive; the fourth planned batch was
        // withheld after the failure.
        #expect(!tab.document.translations.isEmpty)
        #expect(gateway.dispatchCount == 3)
    }

    @Test func unitMismatchSplitsOnlyTheFailedBatch() async throws {
        let gateway = ScriptedGateway()
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let source = (0..<80).map { "Sentence number \($0) with distinct content." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source)
        let units = workspace.tabs[index].document.units.map(\.id)
        try #require(units.count == 80)
        let mismatch = GatewayError(code: .invalidOutput, validationFailure: .unitMismatch)
        gateway.failureForRequest = { $0.units.count == 64 ? mismatch : nil }
        let snapshot = DispatchFixtures.snapshot()

        try await coordinator.translate(tabIndex: index, workspace: workspace, snapshot: snapshot,
                                        binding: DispatchFixtures.binding(), credential: DispatchFixtures.credential())

        let tab = workspace.tabs[index]
        #expect(tab.job.state == .completed)
        #expect(tab.job.snapshot?.jobID == snapshot.jobID)
        #expect(tab.document.translations.map(\.unitID) == units)
        let requests = gateway.requests
        #expect(requests.count == 4)
        #expect(Set(requests.map { $0.units.map(\.unitID) }) ==
                Set([Array(units[..<64]), Array(units[..<32]), Array(units[32..<64]), Array(units[64...])]))
        let firstHalf = try #require(requests.first { $0.units.map(\.unitID) == Array(units[..<32]) })
        let secondHalf = try #require(requests.first { $0.units.map(\.unitID) == Array(units[32..<64]) })
        #expect(firstHalf.contextAfter.contains("Sentence number 32"))
        #expect(secondHalf.contextBefore.contains("Sentence number 31"))
    }

    @Test func repeatedUnitMismatchRecoversDownToIndividualUnits() async throws {
        let gateway = ScriptedGateway()
        let workspace = WorkspaceStore()
        let source = (0..<8).map { "Sentence number \($0) with distinct content." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source)
        let ids = workspace.tabs[index].document.units.map(\.id)
        let mismatch = GatewayError(code: .invalidOutput, validationFailure: .unitMismatch)
        gateway.failureForRequest = { $0.units.count > 1 ? mismatch : nil }

        try await TranslationCoordinator(gateway: gateway).translate(
            tabIndex: index, workspace: workspace, snapshot: DispatchFixtures.snapshot(),
            binding: DispatchFixtures.binding(), credential: DispatchFixtures.credential()
        )

        #expect(workspace.tabs[index].job.state == .completed)
        #expect(workspace.tabs[index].document.translations.map(\.unitID) == ids)
        let singletons = gateway.requests.filter { $0.singleTextRecovery }
        #expect(singletons.allSatisfy { $0.units.count == 1 })
        #expect(singletons.flatMap { $0.units.map(\.unitID) }.count == ids.count)
        #expect(Set(singletons.flatMap { $0.units.map(\.unitID) }) == Set(ids))
    }

    @Test func singleOriginalUnitCanRecoverWithoutEchoingItsID() async throws {
        let gateway = ScriptedGateway()
        let workspace = WorkspaceStore()
        let index = try workspace.newTab(source: "An isolated sentence.")
        let mismatch = GatewayError(code: .invalidOutput, validationFailure: .unitMismatch)
        gateway.failureForRequest = { $0.singleTextRecovery ? nil : mismatch }
        try await TranslationCoordinator(gateway: gateway).translate(
            tabIndex: index, workspace: workspace, snapshot: DispatchFixtures.snapshot(),
            binding: DispatchFixtures.binding(), credential: DispatchFixtures.credential()
        )
        #expect(gateway.requests.map(\.singleTextRecovery) == [false, true])
        #expect(workspace.tabs[index].job.state == .completed)
    }

    @Test func unresolvedUnitLeavesOtherBatchesReadableAndRetryOnlyRequestsThatUnit() async throws {
        let gateway = ScriptedGateway()
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let source = (0..<130).map { "Sentence number \($0)." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source)
        let ids = workspace.tabs[index].document.units.map(\.id)
        try #require(ids.count == 130)
        let badID = ids[2]
        gateway.failureForRequest = { request in
            guard request.units.contains(where: { $0.unitID == badID }) else { return nil }
            return GatewayError(code: .invalidOutput, validationFailure: request.singleTextRecovery ? .translationShape : .unitMismatch)
        }
        let snapshot = DispatchFixtures.snapshot()
        func translate() async throws {
            try await coordinator.translate(tabIndex: index, workspace: workspace, snapshot: snapshot,
                                           binding: DispatchFixtures.binding(), credential: DispatchFixtures.credential())
        }
        await #expect(throws: TranslationCoordinator.CoordinatorError.incompleteUnits(IndexSet(integer: 3))) {
            try await translate()
        }
        let partial = workspace.tabs[index].document.translations
        #expect(partial.map(\.unitID) == ids.filter { $0 != badID })
        #expect(workspace.tabs[index].job.state == .failed)
        for healthyBatch in [Array(ids[64..<128]), Array(ids[128...])] {
            #expect(gateway.requests.filter { $0.units.map(\.unitID) == healthyBatch }.count == 1)
        }
        let calls = gateway.dispatchCount
        gateway.failureForRequest = nil
        try await translate()
        #expect(gateway.requests.dropFirst(calls).map { $0.units.map(\.unitID) } == [[badID]])
        #expect(workspace.tabs[index].document.translations.filter { $0.unitID != badID } == partial)
        #expect(workspace.tabs[index].job.state == .completed)
    }

    @Test func exhaustedRecoveryBudgetStillRunsUnrelatedBatches() async throws {
        let gateway = ScriptedGateway()
        let workspace = WorkspaceStore()
        let source = (0..<130).map { "Sentence number \($0)." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source)
        let ids = workspace.tabs[index].document.units.map(\.id)
        try #require(ids.count == 130)
        let bad = Set(ids.prefix(64))
        let mismatch = GatewayError(code: .invalidOutput, validationFailure: .unitMismatch)
        gateway.failureForRequest = { request in request.units.contains { bad.contains($0.unitID) } ? mismatch : nil }
        await #expect(throws: TranslationCoordinator.CoordinatorError.incompleteUnits(IndexSet(integersIn: 1...64))) {
            try await TranslationCoordinator(gateway: gateway).translate(
                tabIndex: index, workspace: workspace, snapshot: DispatchFixtures.snapshot(),
                binding: DispatchFixtures.binding(), credential: DispatchFixtures.credential()
            )
        }
        #expect(gateway.dispatchCount == 3 + WorkerContract.maxUnitRecoveryRequests)
        #expect(workspace.tabs[index].document.translations.map(\.unitID) == Array(ids.dropFirst(64)))
        #expect(workspace.tabs[index].job.state == .failed)
    }

    @Test(arguments: ["1302", "1305"])
    func glmRateLimitReplaysOnlyFailedBatch(_ code: String) async throws {
        let gateway = ScriptedGateway()
        let workspace = WorkspaceStore()
        let source = (0..<80).map { "Sentence number \($0) with distinct content." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source)
        let error = GatewayError(code: .rateLimited, retryAfterMS: 25, httpStatus: 429, providerCode: code)
        gateway.failureForRequest = { request in
            request.units.count == 64 && request.rateLimitReplayDeadline == nil ? error : nil
        }
        let binding = RuntimeModelBinding(configurationID: UUID(), baseURL: WorkerContract.glmStandardBaseURL, provider: "glm")
        let snapshot = DispatchFixtures.snapshot(provider: "glm", model: "glm-5.3-flash", effort: .low)
        var credentialReads = 0
        try await TranslationCoordinator(gateway: gateway).translate(
            tabIndex: index, workspace: workspace, snapshot: snapshot, binding: binding,
            credential: { _ in credentialReads += 1; return "test" }
        )

        let replays = gateway.requests.filter { $0.rateLimitReplayDeadline != nil }
        let replay = try #require(replays.first)
        let failed = try #require(gateway.requests.first { $0.units.count == 64 && $0.rateLimitReplayDeadline == nil })
        #expect(replays.count == 1)
        #expect(replay.units == failed.units)
        #expect(replay.contextBefore == failed.contextBefore)
        #expect(replay.contextAfter == failed.contextAfter)
        #expect(gateway.requests.map { $0.units.count }.sorted() == [16, 64, 64])
        #expect(gateway.configurations.allSatisfy { $0.configurationID == binding.configurationID && $0.effort == .low })
        #expect(credentialReads == 3)
        #expect(workspace.tabs[index].job.state == .completed)
        #expect(workspace.tabs[index].document.translations.count == 80)
    }

    enum MixedWorkerOutcome: CaseIterable {
        case limitFirst, interruptionFirst, secondLimit, quota, unitMismatch
    }

    @Test(arguments: MixedWorkerOutcome.allCases)
    func workerInterruptionPreservesSiblingRetryEligibility(_ scenario: MixedWorkerOutcome) async throws {
        let source = (0..<80).map { "Sentence number \($0)." }.joined(separator: "\n")
        let workspace = WorkspaceStore()
        let index = try workspace.newTab(source: source)
        let gateway = ScriptedGateway()
        let limit = GatewayError(code: .rateLimited, retryAfterMS: 25, httpStatus: 429, providerCode: "1302")
        let quota = GatewayError(code: .rateLimited, httpStatus: 429, providerCode: "1308")
        let crash = GatewayError(code: .workerDied, isLocal: true)
        let interruption = WorkerQueueInterruption(cause: crash)
        var queuedCredential: ModelCredentialResolver?
        var sent = 0
        var replaySubmitted = false

        @MainActor @Sendable func send(_ request: TranslateBatchRequest, _: ModelConfiguration,
                                       _ credential: @escaping ModelCredentialResolver) async throws -> TranslateBatchResult {
            if request.units.count == 16 {
                queuedCredential = credential
                try await appWaitUntil {
                    if scenario == .limitFirst { return replaySubmitted }
                    return sent == (scenario == .secondLimit ? 2 : 1)
                }
                throw interruption
            }
            if request.rateLimitReplayDeadline != nil {
                replaySubmitted = true
                if scenario != .secondLimit { throw interruption }
            }
            _ = try credential()
            sent += 1
            if scenario == .limitFirst || (scenario == .secondLimit && sent == 1) { throw limit }
            // Admission observes this typed error once the coordinator consumes the other batch's interruption.
            try await appWaitUntil {
                guard let queuedCredential else { return false }
                do { _ = try queuedCredential(); return false }
                catch { return error is WorkerQueueInterruption }
            }
            if scenario == .unitMismatch { throw GatewayError(code: .invalidOutput, validationFailure: .unitMismatch) }
            throw scenario == .quota ? quota : limit
        }

        gateway.attemptSender = send
        let snapshot = DispatchFixtures.snapshot(provider: "glm", model: "glm-5.3-flash", effort: .low)
        let binding = RuntimeModelBinding(configurationID: UUID(), baseURL: WorkerContract.glmStandardBaseURL, provider: "glm")
        let expected = switch scenario {
        case .quota: quota
        case .secondLimit: limit
        case .limitFirst, .interruptionFirst, .unitMismatch: crash
        }
        await #expect(throws: expected) {
            try await TranslationCoordinator(gateway: gateway).translate(tabIndex: index, workspace: workspace, snapshot: snapshot,
                                                                         binding: binding, credential: DispatchFixtures.credential())
        }
        #expect(workspace.tabs[index].job.state == (expected == crash ? .paused : .failed))
        #expect(sent == (scenario == .secondLimit ? 2 : 1))
        #expect(replaySubmitted == (scenario == .limitFirst || scenario == .secondLimit))
    }

    @Test(arguments: ["1302", "1308", "", "long", "local"])
    func glmReplayStopsAfterSecondFailureAndSkipsIneligibleErrors(_ code: String) async throws {
        let gateway = ScriptedGateway()
        let (workspace, index) = try makeWorkspace()
        let isTransient = ["1302", "long", "local"].contains(code)
        let error = GatewayError(code: .rateLimited, retryAfterMS: code == "long" ? 61_000 : nil,
                                 isLocal: code == "local", httpStatus: 429, providerCode: isTransient ? "1302" : code)
        gateway.failureForRequest = { _ in error }
        let binding = RuntimeModelBinding(configurationID: UUID(), baseURL: WorkerContract.glmStandardBaseURL, provider: "glm")
        let snapshot = DispatchFixtures.snapshot(provider: "glm", model: "glm-5.3-flash", effort: .low)
        await #expect(throws: error) {
            try await TranslationCoordinator(gateway: gateway).translate(
                tabIndex: index, workspace: workspace, snapshot: snapshot, binding: binding, credential: DispatchFixtures.credential()
            )
        }
        #expect(gateway.dispatchCount == (code == "1302" ? 2 : 1))
        #expect(workspace.tabs[index].job.state == .failed)
    }
}

@MainActor
@Suite("Coordinator with the real packaged worker")
struct CoordinatorRealWorkerTests {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static var fixtureExecutable: URL {
        repoRoot.appendingPathComponent("build/worker-fixture/BiparaWorkerFixture.app/Contents/MacOS/BiparaWorkerFixture")
    }

    @Test(arguments: ["reverse", "omit", "duplicate"])
    func modelRowsCommitToTheirOwnSourceThroughPackagedWorker(reply: String) async throws {
        let gateway = PythonModelGateway(executableURL: Self.fixtureExecutable, environment: {
            var env = PythonModelGateway.sanitizedWorkerEnvironment()
            env["BIPARA_FIXTURE_UNIT_REPLY"] = reply
            return env
        })
        defer { Task { await gateway.shutdown() } }
        let workspace = WorkspaceStore()
        let index = try workspace.newTab(source: "李明没有确认周五的会议。\n我们仍然会按时完成。")
        var calls = 0
        try await TranslationCoordinator(gateway: gateway).translate(
            tabIndex: index, workspace: workspace, snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
            credential: { _ in calls += 1; return "SYNTHETIC_TEST_CREDENTIAL" }
        )
        let tab = workspace.tabs[index]
        #expect(tab.job.state == .completed)
        #expect(tab.document.translations.map(\.unitID) == tab.document.units.map(\.id))
        #expect(tab.document.translations.map(\.text) == ["Li Ming has not confirmed Friday's meeting.", "we will still finish on time."])
        #expect(calls == (reply == "reverse" ? 1 : 3))
    }

    @Test func endToEndTranslationThroughRealProcess() async throws {
        guard FileManager.default.isExecutableFile(atPath: Self.fixtureExecutable.path) else {
            Issue.record("fixture bundle not built; run script/build_worker.sh")
            return
        }
        let gateway = PythonModelGateway(executableURL: Self.fixtureExecutable)
        defer { Task { await gateway.shutdown() } }
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let index = try workspace.newTab(source: "李明没有确认周五的会议。")
        try await coordinator.translate(
            tabIndex: index, workspace: workspace,
            snapshot: DispatchFixtures.snapshot(), binding: DispatchFixtures.binding(),
            credential: DispatchFixtures.credential()
        )
        let tab = workspace.tabs[index]
        #expect(tab.job.state == .completed)
        #expect(tab.document.translations.first?.text == "Li Ming has not confirmed Friday's meeting.")
        // Assembled paragraph reading works offline through the real pipes.
        let plan = SourcePlan(source: tab.document.source, paragraphs: tab.document.paragraphs, units: tab.document.units)
        let translations = Dictionary(uniqueKeysWithValues: tab.document.translations.map { ($0.unitID, $0.text) })
        let assembly = ParagraphAssembler.assemble(
            plan, paragraph: tab.document.paragraphs[0], translations: translations, targetLanguage: .en
        )
        #expect(assembly?.text == "Li Ming has not confirmed Friday's meeting.")
    }
}

@MainActor
@Suite("Translation across worker admission")
struct CoordinatorAdmissionTests {
    enum SettingsChange: CaseIterable {
        case rotate, delete, deleteKey, retarget, authentication
    }

    @Test(arguments: SettingsChange.allCases)
    func queuedBatchRevalidatesWhileDispatchedSiblingFinishes(_ change: SettingsChange) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bipara-admission-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = try gatedWorker(in: directory)
        let gateway = PythonModelGateway(executableURL: worker, expectedMaxInflight: 2,
                                         timeouts: GatewayTimeouts(startup: 5, watchdog: 15))
        defer { Task { await gateway.shutdown() } }

        let suite = "dev.bipara.test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = FaultCredentials()
        let record = SavedResponsesFixture.record()
        let settings = SettingsStore(defaults: defaults, keychain: credentials, record: record)
        let model = try #require(record.defaultConfiguration)
        try credentials.setKey("original-fixture", configurationID: model.id)

        let blockRequest = TranslateBatchRequest(sourceLanguage: .en, targetLanguage: .zh, contextBefore: "",
            contextAfter: "", units: [.init(unitID: UUID(), kind: .sentence, text: "A separate job.")])
        let block = Task {
            try await gateway.translateBatch(blockRequest, configuration: ModelConfiguration(
                provider: model.provider, model: model.modelID, profile: model.profile, baseURL: model.baseURL,
                effort: model.effort, apiKey: "blocker-fixture", requestOptions: model.requestOptions))
        }
        defer { block.cancel() }
        try await waitUntil { exists("received-1", in: directory) }

        let workspace = WorkspaceStore()
        let source = (0..<80).map { "Sentence number \($0) with distinct content." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source, direction: .enToZh)
        let coordinator = TranslationCoordinator(gateway: gateway)
        let snapshot = DispatchFixtures.snapshot(provider: model.provider, model: model.modelID, profile: model.profile, effort: model.effort)
        let job = Task {
            try await coordinator.translate(tabIndex: index, workspace: workspace, snapshot: snapshot,
                                            binding: model.runtimeBinding) { binding in
                do { return try settings.resolveCredential(binding) }
                catch SettingsStore.SettingsError.configurationUnavailable {
                    throw GatewayError(code: .configurationUnavailable, isLocal: true)
                } catch SettingsStore.SettingsError.missingCredential {
                    throw GatewayError(code: .missingCredential, isLocal: true)
                }
            }
        }
        defer { job.cancel() }
        try await waitUntil {
            let status = await gateway.diagnostics()
            return exists("received-2", in: directory) && status.waiting == 1
        }
        #expect(try receivedKey(2, in: directory) == "original-fixture")

        switch change {
        case .rotate:
            settings.setKeyDraft(.set("rotated-fixture"), configurationID: model.id)
        case .delete:
            let replacement = record.modelConfigurations.first { $0.id != model.id }?.id
            settings.removeConfigurationFromDraft(id: model.id, replacement: replacement)
        case .deleteKey:
            settings.setKeyDraft(.delete, configurationID: model.id)
        case .retarget:
            settings.updateDraft { $0.modelConfigurations[0].baseURL = "https://replacement.example/v1/" }
            settings.setKeyDraft(.set("replacement-fixture"), configurationID: model.id)
        case .authentication:
            settings.updateDraft { $0.modelConfigurations[0].requestOptions?.authentication = .apiKey }
            settings.setKeyDraft(.set("replacement-fixture"), configurationID: model.id)
        }
        try settings.saveDraft()
        try release(1, in: directory)
        _ = try await block.value

        if change == .rotate {
            try await waitUntil { exists("received-3", in: directory) }
            #expect(try receivedKey(3, in: directory) == "rotated-fixture")
            try release(3, in: directory)
        } else {
            try await waitUntil { workspace.tabs[index].job.state == .failed }
            #expect(await gateway.diagnostics().slots == 1)
        }
        try release(2, in: directory)

        if change == .rotate {
            try await job.value
            #expect(workspace.tabs[index].document.translations.count == 80)
        } else {
            let code: GatewayError.Code = change == .deleteKey ? .missingCredential : .configurationUnavailable
            await #expect(throws: GatewayError(code: code, isLocal: true)) { try await job.value }
            #expect(workspace.tabs[index].job.state == .failed)
            let count = workspace.tabs[index].document.translations.count
            #expect(count == 16 || count == 64)
        }
        #expect(await gateway.diagnostics().slots == 0)
        await gateway.shutdown()
        #expect(exists("received-3", in: directory) == (change == .rotate))
        #expect(!exists("cancelled", in: directory))
    }

    @Test func resumeWaitsForTheOnlyCancelledFrameWhileAnotherTabTranslates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = PythonModelGateway(executableURL: try gatedWorker(in: directory), expectedMaxInflight: 2)
        defer { Task { await gateway.shutdown() } }
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let first = try workspace.newTab(source: "First tab.")
        let other = try workspace.newTab(source: "Other tab.")
        let snapshot = DispatchFixtures.snapshot()
        func start(_ index: Int, key: String) -> Task<Void, Error> {
            Task {
                try await coordinator.translate(tabIndex: index, workspace: workspace, snapshot: snapshot,
                                                binding: DispatchFixtures.binding(), credential: DispatchFixtures.credential(key))
            }
        }

        let original = start(first, key: "original")
        try await waitUntil { exists("received-1", in: directory) }
        coordinator.cancel(tabIndex: first, workspace: workspace)
        await #expect(throws: CancellationError.self) { try await original.value }
        try await waitUntil { exists("cancelled", in: directory) }
        let resumed = start(first, key: "resume")
        try await waitUntil {
            let status = await gateway.diagnostics()
            return status.waiting == 1 || exists("received-2", in: directory)
        }
        let independent = start(other, key: "other")
        try await waitUntil { exists("received-2", in: directory) }
        #expect(try receivedKey(2, in: directory) == "other")
        try release(2, in: directory)
        try release(1, in: directory)
        try await waitUntil { exists("received-3", in: directory) }
        #expect(try receivedKey(3, in: directory) == "resume")
        try release(3, in: directory)
        try await independent.value
        try await resumed.value
        #expect(workspace.tabs.map(\.job.state) == [.completed, .completed])
        #expect(workspace.tabs.map { $0.document.translations.count } == [1, 1])
        await gateway.shutdown()
    }

    @Test func workerExitFailsSentBatchesAndPausesUnsentTabsUntilResume() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = PythonModelGateway(executableURL: try gatedWorker(in: directory, slots: 4))
        defer { Task { await gateway.shutdown() } }
        let suite = "dev.bipara.test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = FaultCredentials()
        SavedResponsesFixture.install(defaults)
        let app = AppRuntime(gateway: gateway, keychain: keys, defaults: defaults)
        keys.prepareDefault(app.settings, defaults: defaults)
        let workspace = app.workspace
        var jobs: [Task<Void, Never>] = []
        let manyUnits = (0..<80).map { "Sentence number \($0)." }.joined(separator: "\n")
        for number in 1...5 {
            let index = try workspace.newTab(source: number == 4 ? manyUnits : "Tab number \(number).")
            let session = workspace.tabs[index].sessionID
            jobs.append(Task { await app.translate(session) })
            if number <= 4 { try await waitUntil { exists("received-\(number)", in: directory) } }
        }
        // The fourth tab has one sent batch and one waiter. The fifth only waits.
        try await waitUntil { await gateway.diagnostics().waiting == 2 }
        let configuration = ModelConfiguration(provider: "openai", model: "fixture", profile: "openai-json-schema-v1",
                                               baseURL: WorkerContract.openAIStandardBaseURL, effort: .auto, apiKey: "fixture")
        let direct = Task {
            try await gateway.translateBatch(.init(sourceLanguage: .en, targetLanguage: .zh, contextBefore: "", contextAfter: "",
                                                   units: [.init(unitID: UUID(), kind: .sentence, text: "Standalone.")]),
                                             configuration: configuration)
        }
        let alignment = Task {
            try await gateway.alignSelection(.init(readingText: "Source", counterpartText: "译文", before: "", selectedText: "Source", after: ""),
                                             configuration: configuration)
        }
        try await waitUntil { await gateway.diagnostics().waiting == 4 }
        try Data().write(to: directory.appendingPathComponent("crash"))
        let crash = GatewayError(code: .workerDied, isLocal: true)
        await #expect(throws: crash) { try await direct.value }
        await #expect(throws: crash) { try await alignment.value }
        for job in jobs { await job.value }
        #expect(app.errorMessage?.contains(GatewayError.Code.workerDied.rawValue) == true)
        #expect(workspace.tabs.map(\.job.state) == [.failed, .failed, .failed, .failed, .paused])
        #expect(workspace.tabs.allSatisfy { $0.job.activeBatchIDs.isEmpty && $0.job.queuedBatchIDs.isEmpty })
        #expect(!exists("received-5", in: directory))
        #expect(!exists("restarted", in: directory))

        app.primaryAction()
        try await waitUntil { exists("restarted", in: directory) }
        try release(1, in: directory)
        try await waitUntil { workspace.tabs[4].job.state == .completed }
        #expect(app.errorMessage == nil)
        await gateway.shutdown()
    }

    @Test func workerExitPreservesEarlierSuccessWhenOnlyRemainingBatchesAreQueued() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = PythonModelGateway(executableURL: try gatedWorker(in: directory, slots: 1), expectedMaxInflight: 1)
        defer { Task { await gateway.shutdown() } }
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let snapshot = DispatchFixtures.snapshot()
        func start(_ index: Int) -> Task<Void, Error> {
            Task {
                try await coordinator.translate(tabIndex: index, workspace: workspace, snapshot: snapshot,
                                                binding: DispatchFixtures.binding(), credential: DispatchFixtures.credential())
            }
        }
        let source = (0..<145).map { "Sentence number \($0)." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source)
        let job = start(index)
        try await waitUntil { await gateway.diagnostics().waiting == 1 }
        let other = start(try workspace.newTab(source: "Other tab."))
        try await waitUntil { await gateway.diagnostics().waiting == 2 }
        try release(1, in: directory)
        try await waitUntil { exists("received-2", in: directory) }
        try release(2, in: directory)
        try await waitUntil {
            let status = await gateway.diagnostics()
            return exists("received-3", in: directory) && status.waiting == 1 && workspace.tabs[index].document.translations.count == 128
        }
        let completed = workspace.tabs[index].document.translations
        try Data().write(to: directory.appendingPathComponent("crash"))
        let crash = GatewayError(code: .workerDied, isLocal: true)
        await #expect(throws: crash) { try await job.value }
        await #expect(throws: crash) { try await other.value }
        #expect(workspace.tabs.map(\.job.state) == [.paused, .failed])
        #expect(workspace.tabs[index].document.translations == completed)
        #expect(!exists("restarted", in: directory))

        try await start(index).value
        let final = workspace.tabs[index].document.translations
        #expect(final.count == 145)
        #expect(Array(final.prefix(128)) == completed)
        #expect(workspace.tabs[index].job.state == .completed)
        await gateway.shutdown()
    }

    @Test(arguments: [false, true])
    func aTerminalBurstCannotRestartTheWorkerForTheNextBatchOrReplay(glmReplay: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gateway = PythonModelGateway(executableURL: try gatedWorker(in: directory, slots: 4, terminalBurst: true))
        defer { Task { await gateway.shutdown() } }
        let stopped = DispatchSemaphore(value: 0)
        let probe = Task.detached {
            defer { stopped.signal() }
            let request = TranslateBatchRequest(sourceLanguage: .en, targetLanguage: .zh, contextBefore: "", contextAfter: "",
                                               units: [.init(unitID: UUID(), kind: .sentence, text: "Crash observer.")])
            let config = ModelConfiguration(provider: "openai", model: "fixture", profile: "openai-json-schema-v1",
                                           baseURL: WorkerContract.openAIStandardBaseURL, effort: .auto, apiKey: "fixture")
            return try await gateway.translateBatch(request, configuration: config)
        }
        try await waitUntil { exists("received-1", in: directory) }
        let coordinator = TranslationCoordinator(gateway: gateway)
        let workspace = WorkspaceStore()
        let total = glmReplay ? 1 : 145
        let source = (0..<total).map { "Sentence number \($0)." }.joined(separator: "\n")
        let index = try workspace.newTab(source: source)
        let snapshot = glmReplay ? DispatchFixtures.snapshot(provider: "glm", model: "glm-5.3-flash", effort: .low) : DispatchFixtures.snapshot()
        let binding = glmReplay
            ? RuntimeModelBinding(configurationID: UUID(), baseURL: WorkerContract.glmStandardBaseURL, provider: "glm")
            : DispatchFixtures.binding()
        func translate() async throws {
            try await coordinator.translate(tabIndex: index, workspace: workspace, snapshot: snapshot,
                                            binding: binding, credential: DispatchFixtures.credential())
        }
        let job = Task { try await translate() }
        try await waitUntil { exists(glmReplay ? "received-2" : "received-3", in: directory) }
        // Keep commits on this actor pending until the observer receives the transport failure.
        let didStop = try await MainActor.run {
            try Data().write(to: directory.appendingPathComponent("finish"))
            return stopped.wait(timeout: .now() + 5) == .success
        }
        try #require(didStop)
        let crash = GatewayError(code: .workerDied, isLocal: true)
        await #expect(throws: crash) { try await probe.value }
        await #expect(throws: crash) { try await job.value }
        #expect(workspace.tabs[index].job.state == .paused)
        #expect(workspace.tabs[index].document.translations.count == (glmReplay ? 0 : 128))
        #expect(!exists("restarted", in: directory))

        try await translate()
        #expect(workspace.tabs[index].job.state == .completed)
        #expect(workspace.tabs[index].document.translations.count == total)
        #expect(exists("restarted", in: directory))
        await gateway.shutdown()
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func exists(_ name: String, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    private func receivedKey(_ number: Int, in directory: URL) throws -> String {
        try String(contentsOf: directory.appendingPathComponent("received-\(number)"), encoding: .utf8)
    }

    private func release(_ number: Int, in directory: URL) throws {
        try Data().write(to: directory.appendingPathComponent("release-\(number)"))
    }

    private func gatedWorker(in directory: URL, slots: Int = 2, terminalBurst: Bool = false) throws -> URL {
        let python = CoordinatorRealWorkerTests.repoRoot.appendingPathComponent("Worker/.venv/bin/python")
        let worker = directory.appendingPathComponent("worker.py")
        let prompts = try String(decoding: JSONEncoder().encode(WorkerContract.promptVersions), as: UTF8.self)
        let source = #"""
        #!\#(python.path)
        import json, os, sys, threading, time
        from pathlib import Path

        root = Path(__file__).parent
        restarted = (root / "launched").exists()
        (root / ("restarted" if restarted else "launched")).touch()
        lock = threading.Lock()
        def send(frame):
            with lock:
                print(json.dumps(frame), flush=True)
        burst = \#(terminalBurst ? "True" : "False")
        batch_results = []
        def result(request):
            config = request["config"]
            rows = [{"unit_id": row["unit_id"], "text": "译文"} for row in request["input"]["units"]]
            meta = dict(provider=config["provider"], requested_model=config["model"], requested_effort=config["effort"],
                        prompt_version=request["prompt_version"], returned_model=None, input_tokens=None, output_tokens=None)
            return dict(v=2, type="result", id=request["id"], data=dict(translations=rows), meta=meta)
        def reply(request, number):
            while not (burst and restarted) and not (root / f"release-{number}").exists():
                if not restarted and (root / "crash").exists():
                    os._exit(1)
                time.sleep(0.005)
            send(result(request))

        sys.stdin.readline()
        send(dict(v=2, type="ready", worker_version="fixture", max_inflight=\#(slots), prompt_versions=\#(prompts)))
        number = 0
        for line in sys.stdin:
            request = json.loads(line)
            if request["type"] == "shutdown":
                send(dict(v=2, type="stopped"))
                break
            if request["type"] == "cancel":
                (root / "cancelled").touch()
                continue
            number += 1
            key = root / f"received-{number}"
            temporary = key.with_suffix(".tmp")
            temporary.write_text(request["credentials"]["api_key"])
            temporary.replace(key)
            if burst and not restarted:
                glm_replay = request["config"]["provider"] == "glm"
                if glm_replay:
                    batch_results.append(dict(v=2, type="error", id=request["id"], code="rate_limited",
                                              http_status=429, provider_code="1302", retry_after_ms=1))
                elif number > 1:
                    batch_results.append(result(request))
                if glm_replay or number == 3:
                    while not (root / "finish").exists():
                        time.sleep(0.005)
                    frames = batch_results + [dict(v=2, type="fatal", code="worker_failed")]
                    os.write(1, ("\n".join(map(json.dumps, frames)) + "\n").encode())
                    os._exit(1)
            else:
                threading.Thread(target=reply, args=(request, number), daemon=True).start()
        """#
        try source.write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        return worker
    }
}
