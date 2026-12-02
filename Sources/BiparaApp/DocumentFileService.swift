import BiparaCore
import Foundation

/// Explicit local `.bipara` save/open with atomic writes, serialized
/// per-destination operations, and destination-ownership checks. Draft
/// application is the caller's (WorkspaceStore) job under the same rules
/// as Apply; this service never mutates document content.
public actor DocumentFileService {
    public enum FileError: Error, Equatable {
        case oversized(actualBytes: Int)
        case writeFailed(String)
        case destinationOwnedByAnotherTab
        case readFailed(String)
        case incompleteTranslation
        case noCompletedParagraphs
        case unavailableMarkdownPlan
    }

    private struct DestinationKey: Hashable {
        let directory: String
        let name: String
        let caseSensitive: Bool

        init(_ url: URL) {
            let parent = url.deletingLastPathComponent()
            directory = DocumentFileService.fileIdentity(parent) ?? parent.path
            let resources = try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            caseSensitive = resources?.volumeSupportsCaseSensitiveNames != false
            name = url.lastPathComponent
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.directory == rhs.directory, lhs.caseSensitive == rhs.caseSensitive else { return false }
            if lhs.caseSensitive { return lhs.name.utf8.elementsEqual(rhs.name.utf8) }
            return lhs.name.compare(rhs.name, options: .caseInsensitive) == .orderedSame
        }

        func hash(into hasher: inout Hasher) {
            // Foundation's filename comparison can equate names with different folded bytes.
            hasher.combine(directory)
        }
    }

    // A present entry owns the write slot, even when it has no waiting saves.
    private var saveQueues: [DestinationKey: [CheckedContinuation<Void, Never>]] = [:]
    private var saveOwners: [DestinationKey: (url: URL, session: UUID)] = [:]

    private let write: @Sendable (Data, URL) async throws -> Void

    public init(write: @escaping @Sendable (Data, URL) async throws -> Void = DocumentFileService.atomicWrite) {
        self.write = write
    }

    public static func canonicalURL(_ url: URL) -> URL {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        return resolved.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(resolved.lastPathComponent)
    }

    static func sameDestination(_ lhs: URL, _ rhs: URL) -> Bool {
        DestinationKey(canonicalURL(lhs)) == DestinationKey(canonicalURL(rhs))
    }

    public func reserveDestination(_ url: URL, ownerSessionID: UUID) throws {
        let url = Self.canonicalURL(url)
        try reserveDestination(DestinationKey(url), at: url, ownerSessionID: ownerSessionID)
    }

    private func reserveDestination(_ destination: DestinationKey, at url: URL, ownerSessionID: UUID) throws {
        if let owner = saveOwners[destination], owner.session != ownerSessionID {
            throw FileError.destinationOwnedByAnotherTab
        }
        if let identity = Self.fileIdentity(url), saveOwners.values.contains(where: {
            $0.session != ownerSessionID && Self.fileIdentity($0.url) == identity
        }) {
            throw FileError.destinationOwnedByAnotherTab
        }
        saveOwners[destination] = (url, ownerSessionID)
    }

    private static func fileIdentity(_ url: URL) -> String? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let device = values[.systemNumber] as? NSNumber, let inode = values[.systemFileNumber] as? NSNumber else { return nil }
        return "\(device):\(inode)"
    }

    public nonisolated static func atomicWrite(_ data: Data, to url: URL) async throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).bipara.tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    // MARK: Save

    /// Writes caller-provided snapshots to a destination in queue order.
    /// The write is a sibling temporary file followed by an atomic replace.
    public func save(
        _ document: BiparaDocument,
        to url: URL,
        ownerSessionID: UUID
    ) async throws {
        let url = Self.canonicalURL(url)
        let destination = DestinationKey(url)
        try reserveDestination(destination, at: url, ownerSessionID: ownerSessionID)
        if saveQueues[destination] != nil {
            await withCheckedContinuation { continuation in
                saveQueues[destination, default: []].append(continuation)
            }
        } else { saveQueues[destination] = [] }
        defer { resumeNextWaiter(for: destination) }
        try Task.checkCancellation()

        let data: Data
        do {
            data = try DocumentCodec.encode(document)
        } catch {
            throw FileError.writeFailed("encoding failed")
        }
        guard data.count <= WorkerContract.documentFileByteLimit else { throw FileError.oversized(actualBytes:data.count) }
        do { try await write(data, url) }
        catch { throw FileError.writeFailed("write failed") }
    }

    private func resumeNextWaiter(for destination: DestinationKey) {
        if saveQueues[destination]?.isEmpty == false {
            saveQueues[destination]?.removeFirst().resume()
        } else { saveQueues[destination] = nil }
    }

    public func releaseDestination(_ url: URL, ownerSessionID: UUID) {
        let destination = DestinationKey(Self.canonicalURL(url))
        if saveOwners[destination]?.session == ownerSessionID {
            saveOwners[destination] = nil
        }
    }

    func queuedSaves(to url: URL) -> Int { saveQueues[DestinationKey(Self.canonicalURL(url))]?.count ?? 0 }

    // MARK: Open

    public func open(_ url: URL) async throws -> BiparaDocument {
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? Int, size > WorkerContract.documentFileByteLimit {
                throw FileError.oversized(actualBytes: size)
            }
            data = try Data(contentsOf: url)
        } catch let error as FileError {
            throw error
        } catch {
            throw FileError.readFailed("invalid or unreadable document")
        }
        do {
            return try DocumentCodec.decode(data)
        } catch is CoreError {
            throw FileError.readFailed("invalid or unreadable document")
        }
    }

    /// Local UTF-8 text or Markdown import with optional BOM; a wrong
    /// encoding is an error, never a silent replacement.
    public nonisolated func importText(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let readLimit = WorkerContract.maxSourceUTF8Bytes + 4 // BOM plus one overflow byte.
        var data = Data()
        while data.count < readLimit {
            let chunk = try handle.read(upToCount: readLimit - data.count) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        var bytes = data
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            bytes = bytes.dropFirst(3)
        }
        guard bytes.count <= WorkerContract.maxSourceUTF8Bytes else {
            throw CoreError.inputTooLarge(actualBytes: bytes.count, maxBytes: WorkerContract.maxSourceUTF8Bytes)
        }
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw FileError.readFailed("not UTF-8 text")
        }
        return text
    }

    /// Bilingual export: every paragraph; missing translations are marked
    /// as untranslated.
    public nonisolated func exportBilingual(_ document: BiparaDocument, markdown: Bool = false) throws -> String {
        if document.isMarkdown {
            guard document.canUseMarkdownPlan,
                  let value = document.markdownExport(bilingual: true, plain: !markdown, allowPartial: true) else {
                throw FileError.unavailableMarkdownPlan
            }
            return value
        }
        let plan = SourcePlan(source: document.source, paragraphs: document.paragraphs, units: document.units)
        let translated = Dictionary(uniqueKeysWithValues: document.translations.map { ($0.unitID, $0.text) })
        return document.paragraphs.map { paragraph in
            let original = document.source.substring(utf16: paragraph.sourceRange) ?? ""
            let target = ParagraphAssembler.assemble(plan, paragraph: paragraph, translations: translated,
                                                    targetLanguage: document.jobSnapshot?.targetLanguage ?? .zh)?.text ?? "[untranslated]"
            return original + "\n" + target
        }.joined(separator: "\n\n")
    }
    public nonisolated func exportTranslation(
        _ document: BiparaDocument, allowPartial: Bool = false, markdown: Bool = false
    ) throws -> String {
        if document.isMarkdown {
            guard document.canUseMarkdownPlan else { throw FileError.unavailableMarkdownPlan }
            if let value = document.markdownExport(bilingual: false, plain: !markdown, allowPartial: allowPartial) {
                return value
            }
            throw allowPartial ? FileError.noCompletedParagraphs : FileError.incompleteTranslation
        }
        let plan=SourcePlan(source:document.source,paragraphs:document.paragraphs,units:document.units)
        let translations=Dictionary(uniqueKeysWithValues:document.translations.map{($0.unitID,$0.text)})
        let language=document.jobSnapshot?.targetLanguage ?? .zh
        if let full=ParagraphAssembler.assembleDocument(plan,translations:translations,targetLanguage:language) { return full }
        guard allowPartial else { throw FileError.incompleteTranslation }
        let completed=document.paragraphs.compactMap{paragraph -> String? in
            guard !paragraph.unitIDs.isEmpty,let assembly=ParagraphAssembler.assemble(plan,paragraph:paragraph,translations:translations,targetLanguage:language) else { return nil }
            return assembly.text + (document.source.substring(utf16:paragraph.separatorRange) ?? "")
        }
        guard !completed.isEmpty else { throw FileError.noCompletedParagraphs }
        return completed.joined()
    }
}
