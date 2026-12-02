import BiparaCore
import Foundation

enum ReadingViewChoice: Hashable {
    case paired(LayoutMode)
    case translationReader
}

/// View-facing per-tab presentation state; durable document content lives
/// in the Core `BiparaDocument`.
public struct TabState: Equatable, Sendable {
    public var sessionID: UUID
    public var document: BiparaDocument
    /// Uncommitted source text. Empty text is a valid draft.
    public var draftText: String {
        didSet {
            if !TextIdentity.equal(oldValue, draftText) {
                draftGeneration += 1
            }
        }
    }
    public var draftDirection: Direction {
        didSet { if oldValue != draftDirection { draftGeneration += 1 } }
    }
    public var draftFormat: ContentFormat {
        didSet { if oldValue != draftFormat { draftGeneration += 1 } }
    }
    public private(set) var draftGeneration = 0
    var markdownImportHint = false
    var readingView: ReadingViewChoice
    var isTranslationReader: Bool { readingView == .translationReader }
    public var layout: LayoutMode {
        get { document.layout }
        set { document.layout = newValue; readingView = .paired(newValue) }
    }
    public var saveURL: URL?
    /// Content generation of the last save snapshot.
    public var savedContentGeneration: Int
    /// Increments when the draft, job attribution, or translated rows are committed.
    public var contentGeneration: Int
    public var job: JobModel
    public var elapsed = TranslationElapsed()
    /// Presentation metadata; does not alter source text or stable identity.
    public var automaticTitle = true
    /// Private runtime endpoint binding frozen at job creation. Never
    /// persisted, never part of dirty-state tracking, and never implied by
    /// the current default configuration.
    public var runtimeBinding: RuntimeModelBinding?

    public init(document: BiparaDocument, layout: LayoutMode = .sideBySide) {
        sessionID = UUID()
        self.document = document
        draftText = document.source
        draftDirection = document.requestedDirection
        draftFormat = document.requestedFormat
        self.document.layout = layout
        readingView = .paired(layout)
        saveURL = nil
        savedContentGeneration = 0
        contentGeneration = document.source.isEmpty ? 0 : 1
        job = JobModel()
        runtimeBinding = nil
    }

    var hasNoProseToTranslate: Bool {
        !isDraftDirty && document.isMarkdown && document.canUseMarkdownPlan && document.units.isEmpty
    }

    var canCopyTranslation: Bool {
        if document.isMarkdown {
            return document.canUseMarkdownPlan && document.units.count == document.translations.count
        }
        return !document.units.isEmpty && document.units.count == document.translations.count && job.state == .completed
    }

    public var isDraftDirty: Bool {
        !TextIdentity.equal(draftText, document.source)
            || draftDirection != document.requestedDirection
            || draftFormat != document.requestedFormat
    }

    /// Close and Save include draft edits, confirmed jobs and completed translations.
    public var isDirty: Bool {
        isDraftDirty || contentGeneration != savedContentGeneration
    }
}

/// Initial title from meaningful source, without changing source bytes.
public enum DocumentTitle {
    public static func derive(from source: String, markdown: MarkdownPlan? = nil) -> String {
        if let markdown { return markdown.suggestedTitle.map(limitedTitle) ?? "Untitled" }
        for line in source.split(whereSeparator: { $0.isNewline }) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { continue }
            trimmed = trimmed.replacingOccurrences(of: #"^(?:#{1,6}\s+|[-*+>]\s+|\d+[.)]\s+)"#, with: "", options: .regularExpression)
            if trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                return limitedTitle(trimmed)
            }
        }
        return "Untitled"
    }

    private static func limitedTitle(_ text: String) -> String {
        var title = ""
        var scalars = 0
        for character in text.prefix(48) {
            let count = character.unicodeScalars.count
            guard scalars + count <= DocumentCodec.maxTitleCharacters else { break }
            title.append(character)
            scalars += count
        }
        return title.isEmpty ? "Untitled" : title
    }
}

/// MainActor workspace presentation state: independent document tabs with
/// add/switch/close, per-tab draft retention, and layout. Job scheduling
/// and gateway dispatch belong to `TranslationCoordinator`.
@MainActor
public final class WorkspaceStore: ObservableObject {
    public struct PreparedDocument: Sendable {
        let document: BiparaDocument

        @MainActor func applying(to tab: TabState, forceReplan: Bool) -> BiparaDocument {
            if !forceReplan && WorkspaceStore.preservesRevision(tab, proposed: document) {
                var retained = tab.document
                retained.requestedFormat = document.requestedFormat
                return retained
            }
            var updated = document
            updated.layout = tab.layout
            if updated.isMarkdown && tab.document.isMarkdown { updated.readingMode = tab.document.readingMode }
            return updated
        }
    }
    public enum PlanningError: Error { case documentTooLarge, staleDraft, revisionExhausted }
    @Published public private(set) var tabs: [TabState] = []
    @Published public private(set) var activeTabIndex: Int?
    var activeSessionDidChange: ((UUID?) -> Void)?
    private var untitledCounter = 0
    private let now: () -> ContinuousClock.Instant

    public init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    public var activeTab: TabState? {
        guard let index = activeTabIndex, tabs.indices.contains(index) else { return nil }
        return tabs[index]
    }

    public var isEmpty: Bool { tabs.isEmpty }

    // MARK: Tabs

    @discardableResult
    public func newTab(source: String = "", direction: Direction = .auto) throws -> Int {
        newTab(prepared:try Self.prepareDocument(source:source,direction:direction))
    }

    /// The app prepares nonempty imported/edited documents off the main actor.
    public nonisolated static func prepareDocument(
        source: String, direction: Direction, replacing old: BiparaDocument? = nil,
        format: ContentFormat = .auto, markdownHint: Bool = false, automaticTitle: Bool = true
    ) throws -> PreparedDocument {
        let markdown = try MarkdownPlan.prepare(source, format: format, markdownHint: markdownHint)
        let plan = try markdown.map { SourcePlan(source: source, paragraphs: $0.paragraphs, units: $0.units, markdownPlan: $0) }
            ?? SourcePlanner.plan(source)
        var document = BiparaDocument(
            documentID: old?.documentID ?? UUID(),
            title: DocumentTitle.derive(from: source, markdown: markdown),
            source: source,
            sourceRevision: try old.map { try nextSourceRevision($0.sourceRevision) } ?? (source.isEmpty ? 0 : 1),
            requestedDirection: direction,
            resolvedDirection: nil,
            paragraphs: plan.paragraphs,
            units: plan.units,
            translations: [],
            jobSnapshot: nil,
            layout: old?.layout ?? .sideBySide,
            readingAnchor: nil
        )
        document.requestedFormat = format
        document.markdownResolved = markdown != nil
        document.markdownPlan = markdown
        document.readingMode = markdown == nil ? .source : (old?.isMarkdown == true ? old?.readingMode ?? .rendered : .rendered)

        if let old, !automaticTitle || document.title == "Untitled" { document.title = old.title }
        guard try DocumentCodec.encode(document).count <= WorkerContract.documentFileByteLimit else { throw PlanningError.documentTooLarge }
        return PreparedDocument(document:document)
    }
    private nonisolated static func nextSourceRevision(_ revision: Int) throws -> Int {
        guard revision >= 0, revision < Int.max - 1 else { throw PlanningError.revisionExhausted }
        return revision + 1
    }
    @discardableResult
    public func newTab(prepared:PreparedDocument) -> Int {
        let previous = activeTab?.sessionID
        defer { if previous != activeTab?.sessionID { activeSessionDidChange?(previous) } }
        var document = prepared.document
        if document.title == "Untitled" {
            repeat { untitledCounter += 1 } while tabs.contains(where: { $0.document.title == "Untitled \(untitledCounter)" })
            document.title = "Untitled \(untitledCounter)"
        }
        tabs.append(TabState(document: document))
        activeTabIndex = tabs.count - 1
        return tabs.count - 1
    }

    public func switchTab(to index: Int) {
        let previous = activeTab?.sessionID
        defer { if previous != activeTab?.sessionID { activeSessionDidChange?(previous) } }
        guard tabs.indices.contains(index) else { return }
        activeTabIndex = index
    }

    /// Removes a tab by index after the caller resolved any dirty-state
    /// confirmation. Never deletes files or touches other tabs.
    public func closeTab(at index: Int) {
        let previous = activeTab?.sessionID
        defer { if previous != activeTab?.sessionID { activeSessionDidChange?(previous) } }
        guard tabs.indices.contains(index) else { return }
        tabs.remove(at: index)
        if let active = activeTabIndex {
            if tabs.isEmpty {
                activeTabIndex = nil
            } else if index < active {
                activeTabIndex = active - 1
            } else if active >= tabs.count {
                activeTabIndex = tabs.count - 1
            }
        }
    }

    // MARK: Draft application

    /// Applies the tab's draft locally: replanning the source under a new
    /// revision and invalidating translations/mappings, exactly as the
    /// design's source-edit rule requires. Cancel-of-work and model
    /// cancellation are the coordinator's concern.
    public func applyDraft(at index: Int, prepared: PreparedDocument? = nil, forceReplan: Bool = false) throws {
        guard tabs.indices.contains(index) else { return }
        let tab = tabs[index]
        let newText = tab.draftText
        let newDirection = tab.draftDirection
        guard tab.isDraftDirty || forceReplan else { return }
        let prepared = try prepared ?? Self.prepareDocument(
            source: newText, direction: newDirection, replacing: tab.document,
            format: tab.draftFormat,
            markdownHint: tab.markdownImportHint && TextIdentity.equal(tab.document.source, newText),
            automaticTitle: tab.automaticTitle
        )
        let document = prepared.document
        guard document.documentID == tab.document.documentID, document.sourceRevision == (try Self.nextSourceRevision(tab.document.sourceRevision)),
              TextIdentity.equal(document.source,newText), document.requestedDirection == newDirection,
              document.requestedFormat == tab.draftFormat,
              tab.automaticTitle || document.title == tab.document.title else { throw PlanningError.staleDraft }
        let applied = prepared.applying(to: tab, forceReplan: forceReplan)
        tabs[index].document = applied
        tabs[index].contentGeneration += 1
        guard applied.sourceRevision != tab.document.sourceRevision else { return }
        if !TextIdentity.equal(tab.document.source, applied.source) { tabs[index].markdownImportHint = false }
        tabs[index].job = JobModel()
        tabs[index].elapsed = TranslationElapsed()
    }

    static func preservesRevision(_ tab: TabState, proposed: BiparaDocument) -> Bool {
        tab.document.canUseMarkdownPlan
            && TextIdentity.equal(tab.document.source, proposed.source)
            && tab.document.requestedDirection == proposed.requestedDirection
            && tab.document.isMarkdown == proposed.isMarkdown
    }

    public func index(of sessionID: UUID) -> Int? { tabs.firstIndex { $0.sessionID == sessionID } }

    public func openDocument(_ document: BiparaDocument, at url: URL) {
        let previous = activeTab?.sessionID
        defer { if previous != activeTab?.sessionID { activeSessionDidChange?(previous) } }
        let canonical = DocumentFileService.canonicalURL(url)
        if let index = tabs.firstIndex(where: { tab in
            tab.saveURL.map { DocumentFileService.sameDestination($0, canonical) } == true
        }) {
            activeTabIndex = index
            return
        }
        var tab = TabState(document: document, layout: document.layout)
        tab.automaticTitle = false
        tab.elapsed.sinceOpen = true
        tab.saveURL = canonical
        tab.savedContentGeneration = tab.contentGeneration
        if let snapshot = document.jobSnapshot {
            tab.job.snapshot = snapshot
            tab.job.completedUnitIDs = Set(document.translations.map(\.unitID))
            tab.job.totalNonblankUnits = document.units.count
            tab.job.state = tab.job.isFinished ? .completed : .paused
        }
        tabs.append(tab)
        activeTabIndex = tabs.count - 1
    }

    // MARK: Mutations used by the coordinator

    public func withTab(_ index: Int, _ mutate: (inout TabState) -> Void) {
        guard tabs.indices.contains(index) else { return }
        mutate(&tabs[index])
        tabs[index].elapsed.observe(job: tabs[index].job, now: now())
    }

    @discardableResult
    func withTabAndReturn(_ index: Int, _ mutate: (inout TabState) -> Void) -> TabState? {
        guard tabs.indices.contains(index) else { return nil }
        mutate(&tabs[index])
        tabs[index].elapsed.observe(job: tabs[index].job, now: now())
        return tabs[index]
    }
}
