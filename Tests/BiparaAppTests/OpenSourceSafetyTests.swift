import AppKit
@testable import BiparaAppKit
import BiparaCore
import Foundation
import Testing

@MainActor @Suite("Document safety at publication boundaries")
struct OpenSourceSafetyTests {
    @Test func retainedJobDoesNotOfferAChangedEndpointBinding() async throws {
        let gateway = ScriptedGateway(), keys = FaultCredentials()
        let defaults = UserDefaults(suiteName: "dev.bipara.test.\(UUID())")!
        SavedResponsesFixture.install(defaults)
        let app = AppRuntime(gateway: gateway, keychain: keys, defaults: defaults)
        keys.prepareDefault(app.settings, defaults: defaults)
        let configuration = try #require(app.settings.record.defaultConfiguration)
        try app.workspace.newTab(source: "First sentence. Second sentence.")
        let original = try #require(app.workspace.activeTab?.document)
        let session = try #require(app.activeSession)
        let snapshot = JobSnapshot(jobID: UUID(), sourceRevision: original.sourceRevision,
                                   sourceLanguage: .en, targetLanguage: .zh, provider: configuration.provider,
                                   model: configuration.modelID, profile: configuration.profile, effort: configuration.effort,
                                   translationPromptVersion: "translation.v2", alignmentPromptVersion: "alignment.v1")
        app.workspace.withTab(0) {
            $0.document.jobSnapshot = snapshot; $0.document.resolvedDirection = .enToZh
            $0.job.snapshot = snapshot; $0.job.state = .paused
            $0.runtimeBinding = RuntimeModelBinding(configurationID: configuration.id, baseURL: configuration.baseURL, provider: configuration.provider)
        }
        app.settings.updateDraft { draft in
            let index = draft.modelConfigurations.firstIndex { $0.id == configuration.id }!
            draft.modelConfigurations[index].baseURL = "https://changed.example.com/v1/"
        }
        try app.settings.saveDraft()
        var offeredSettings = false
        app.alertHandler = { title, _, _ in offeredSettings = title == "The original model configuration is unavailable."; return 1 }
        await app.translate(session)
        #expect(offeredSettings)
        #expect(app.bindingRequest == nil)
        #expect(gateway.dispatchCount == 0)
        #expect(app.workspace.activeTab?.runtimeBinding?.baseURL == configuration.baseURL)
        #expect(app.workspace.activeTab?.document.sourceRevision == original.sourceRevision)
    }

    @Test func closeKeepsEditsMadeDuringItsSave() async throws {
        let barrier = TestBarrier()
        let files = DocumentFileService { _, _ in try await barrier.arrive(1) }
        let defaults = UserDefaults(suiteName: "dev.bipara.test.\(UUID())")!
        let app = AppRuntime(gateway: ScriptedGateway(), keychain: FaultCredentials(), defaults: defaults, files: files)
        try app.workspace.newTab(source: "Saved snapshot.")
        let session = try #require(app.activeSession)
        app.workspace.withTab(0) { $0.saveURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).bipara") }
        app.alertHandler = { _, _, _ in 0 }
        let closing = Task { await app.close(session) }
        await barrier.started(1)
        app.workspace.withTab(0) { $0.draftText = "New edit during save." }
        await barrier.release(1)
        #expect(!(await closing.value))
        #expect(app.workspace.tabs.count == 1)
        #expect(app.workspace.activeTab?.draftText == "New edit during save.")
        #expect(app.workspace.activeTab?.isDirty == true)
    }

    @Test(arguments: [false, true])
    func closeReviewsAFileOpenedDuringAnotherTabsPrompt(quitting: Bool) async throws {
        let defaults = UserDefaults(suiteName: "dev.bipara.test.\(UUID())")!
        let app = AppRuntime(gateway: ScriptedGateway(), keychain: FaultCredentials(), defaults: defaults)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("Arriving document".utf8).write(to: url)
        try app.workspace.newTab(source: "Original document")
        var reviewed: [String] = []
        app.alertHandler = { _, title, _ in
            reviewed.append(title)
            if reviewed.count == 1 {
                await app.open(url)
                return 1
            }
            return 2
        }

        let approved = quitting ? await app.prepareToQuit() : await app.closeAll()
        #expect(!approved)
        #expect(reviewed == ["Original document", url.deletingPathExtension().lastPathComponent])
        let tab = try #require(app.workspace.activeTab)
        #expect(tab.document.source == "Arriving document")
        #expect(tab.isDirty)
        app.newTab()
        let index = try #require(app.workspace.activeTabIndex)
        app.workspace.withTab(index) { $0.draftText = "After cancelling" }
        #expect(app.workspace.activeTab?.draftText == "After cancelling")
        await app.open(url)
        #expect(app.workspace.tabs.count == 3)
    }

    @Test(arguments: [false, true])
    func closeIsVetoedWhileChoosingFilesAndReviewsAllAcceptedURLs(quitting: Bool) async throws {
        let defaults = UserDefaults(suiteName: "dev.bipara.test.\(UUID())")!
        let app = AppRuntime(gateway: ScriptedGateway(), keychain: FaultCredentials(), defaults: defaults)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = ["First", "Second"].map { folder.appendingPathComponent($0 + ".txt") }
        for url in urls { try Data("Imported document".utf8).write(to: url) }

        var selection: (@MainActor ([URL]) -> Void)?
        app.chooseFiles { selection = $0 }
        try await appWaitUntil { selection != nil }
        let finish = try #require(selection)
        var approved: Bool?
        let closing = Task { approved = quitting ? await app.prepareToQuit() : await app.closeAll() }
        do { try await appWaitUntil { approved != nil } }
        catch {
            finish([])
            await closing.value
            Issue.record("Close waited for an unconfirmed file selection.")
            return
        }
        #expect(approved == false)

        var reviewed: [String] = []
        app.alertHandler = { _, title, _ in reviewed.append(title); return 1 }
        finish(urls)
        let retry = quitting ? await app.prepareToQuit() : await app.closeAll()
        #expect(retry)
        #expect(reviewed == ["First", "Second"])
        #expect(app.workspace.isEmpty)
    }

    @Test(arguments: [false, true])
    func fileChooserIsSuppressedUntilCloseReviewIsCancelled(quitting: Bool) async throws {
        let defaults = UserDefaults(suiteName: "dev.bipara.test.\(UUID())")!
        let app = AppRuntime(gateway: ScriptedGateway(), keychain: FaultCredentials(), defaults: defaults)
        try app.workspace.newTab(source: "Document under review")
        var presented: [String] = []
        app.alertHandler = { _, _, _ in
            app.chooseFiles { finish in presented.append("during review"); finish([]) }
            return 2
        }
        let approved = quitting ? await app.prepareToQuit() : await app.closeAll()
        #expect(!approved)
        app.chooseFiles { finish in presented.append("after cancellation"); finish([]) }
        try await appWaitUntil { presented.contains("after cancellation") }
        #expect(presented == ["after cancellation"])
    }

    @Test func quitWaitsForAnOpenRequestReceivedBeforeThereAreAnyTabs() async throws {
        let defaults = UserDefaults(suiteName: "dev.bipara.test.\(UUID())")!
        let app = AppRuntime(gateway: ScriptedGateway(), keychain: FaultCredentials(), defaults: defaults)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("# Document in transit".utf8).write(to: url)
        var reviews = 0
        app.alertHandler = { _, _, _ in reviews += 1; return 2 }
        app.requestOpen(url)
        #expect(app.workspace.isEmpty)

        #expect(!(await app.prepareToQuit()))
        #expect(reviews == 1)
        #expect(app.workspace.activeTab?.document.source == "# Document in transit")
    }

    @Test(arguments: [false, true])
    func onlyQuitApprovalStopsNewDocuments(quitting: Bool) async throws {
        let defaults = UserDefaults(suiteName: "dev.bipara.test.\(UUID())")!
        let app = AppRuntime(gateway: ScriptedGateway(), keychain: FaultCredentials(), defaults: defaults)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("Later import".utf8).write(to: url)
        let approved = quitting ? await app.prepareToQuit() : await app.closeAll()
        #expect(approved)
        app.newTab()
        await app.open(url)
        #expect(app.workspace.tabs.count == (quitting ? 0 : 2))
    }

    @Test func externalRevisionCannotOverflowOnEdit() throws {
        let workspace = WorkspaceStore()
        try workspace.newTab()
        var external = try #require(workspace.activeTab?.document)
        external.sourceRevision = Int.max
        let data = try DocumentCodec.encode(external)
        #expect(throws: CoreError.self) { try DocumentCodec.decode(data) }
        #expect(throws: WorkspaceStore.PlanningError.self) {
            try WorkspaceStore.prepareDocument(source: "Changed.", direction: .auto, replacing: external)
        }
    }

    @Test func copiedLongCommandRetainsFragmentWhitespace() throws {
        let source = "echo " + Array(repeating: "item", count: 600).joined(separator: "  ")
        let plan = try SourcePlanner.plan(source)
        #expect(plan.units.count > 1)
        let copied = Dictionary(uniqueKeysWithValues: plan.units.map { ($0.id, source.substring(utf16: $0.textRange)!) })
        for language in [Language.zh, .en] {
            #expect(ParagraphAssembler.assembleDocument(plan, translations: copied, targetLanguage: language) == source)
        }
    }

    @Test func oversizedImportIsRejectedAndBOMAtLimitIsAccepted() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let limit = WorkerContract.maxSourceUTF8Bytes
        try Data(repeating: 65, count: limit + 4).write(to: url)
        let service = DocumentFileService()
        #expect(throws: CoreError.self) { try service.importText(url) }
        var allowed = Data([0xEF, 0xBB, 0xBF])
        allowed.append(Data(repeating: 65, count: limit))
        try allowed.write(to: url)
        #expect(try service.importText(url).utf8.count == limit)
    }
}
