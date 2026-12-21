import Combine
import Foundation

/// Strict SemVer 2.0.0 version value for comparing GitHub Release tags.
public struct SemanticVersion: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prereleaseIdentifiers: [String]

    public init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "v" || text.first == "V" {
            text.removeFirst()
        }
        if let plus = text.firstIndex(of: "+") {
            let buildMetadata = text[text.index(after: plus)...]
            guard !buildMetadata.isEmpty,
                  buildMetadata.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(Self.isValidIdentifier)
            else { return nil }
            text = String(text[..<plus])
        }
        guard !text.isEmpty else { return nil }

        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard coreParts.count == 3,
              let major = Self.parseCoreComponent(coreParts[0]),
              let minor = Self.parseCoreComponent(coreParts[1]),
              let patch = Self.parseCoreComponent(coreParts[2])
        else { return nil }

        var identifiers: [String] = []
        if parts.count == 2 {
            let preParts = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !parts[1].isEmpty, preParts.allSatisfy(Self.isValidIdentifier) else { return nil }
            for segment in preParts {
                if Self.isAllASCIIDigits(segment), segment.count > 1, segment.first == "0" {
                    return nil
                }
            }
            identifiers = preParts.map(String.init)
        }

        self.major = major
        self.minor = minor
        self.patch = patch
        self.prereleaseIdentifiers = identifiers
    }

    public var normalizedString: String {
        let core = "\(major).\(minor).\(patch)"
        return prereleaseIdentifiers.isEmpty ? core : "\(core)-\(prereleaseIdentifiers.joined(separator: "."))"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if (lhs.major, lhs.minor, lhs.patch) != (rhs.major, rhs.minor, rhs.patch) {
            return (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
        if lhs.prereleaseIdentifiers.isEmpty != rhs.prereleaseIdentifiers.isEmpty {
            return !lhs.prereleaseIdentifiers.isEmpty
        }
        for (left, right) in zip(lhs.prereleaseIdentifiers, rhs.prereleaseIdentifiers) where left != right {
            switch (parseNonNegativeInt(Substring(left)), parseNonNegativeInt(Substring(right))) {
            case let (l?, r?): return l < r
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return left < right
            }
        }
        return lhs.prereleaseIdentifiers.count < rhs.prereleaseIdentifiers.count
    }

    private static func parseCoreComponent(_ segment: Substring) -> Int? {
        if segment.count > 1, segment.first == "0" { return nil }
        return parseNonNegativeInt(segment)
    }

    private static func parseNonNegativeInt(_ segment: Substring) -> Int? {
        guard isAllASCIIDigits(segment) else { return nil }
        return Int(segment)
    }

    private static func isAllASCIIDigits(_ segment: Substring) -> Bool {
        !segment.isEmpty && segment.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
    }

    private static func isValidIdentifier(_ segment: Substring) -> Bool {
        guard !segment.isEmpty else { return false }
        return segment.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D
        }
    }
}

public struct AppBuildInfo: Equatable, Sendable {
    public static let appBundleIdentifier = "dev.bipara.Bipara"

    public let version: String
    public let build: String
    public let sourceRevision: String?
    public let sourceModified: Bool

    public init(
        version: String,
        build: String,
        sourceRevision: String? = nil,
        sourceModified: Bool = false
    ) {
        self.version = version
        self.build = build
        self.sourceRevision = sourceRevision
        self.sourceModified = sourceModified
    }

    public static func current(bundle: Bundle = .main) -> AppBuildInfo {
        guard bundle.bundleIdentifier == appBundleIdentifier else {
            return AppBuildInfo(version: "0.0.0", build: "0", sourceRevision: nil, sourceModified: false)
        }
        let version = nonEmpty(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
        let build = nonEmpty(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        let stampURL = bundle.url(forResource: "BuildSource", withExtension: "json")
            ?? bundle.bundleURL.appendingPathComponent("Contents/Resources/BuildSource.json")
        if let data = try? Data(contentsOf: stampURL),
           let payload = try? JSONDecoder().decode(BuildSourcePayload.self, from: data),
           let commit = nonEmpty(payload.commits.first)
        {
            return AppBuildInfo(
                version: version,
                build: build,
                sourceRevision: commit,
                sourceModified: payload.modified
            )
        }
        return AppBuildInfo(version: version, build: build, sourceRevision: nil, sourceModified: false)
    }

    public func formattedSourceRevision(unknownLabel: String, localChangesLabel: String) -> String {
        guard let revision = Self.nonEmpty(sourceRevision) else { return unknownLabel }
        let short = String(revision.prefix(12))
        return sourceModified ? "\(short) (\(localChangesLabel))" : short
    }

    private struct BuildSourcePayload: Decodable {
        let commits: [String]
        let modified: Bool
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

public struct ReleaseInfo: Equatable, Sendable {
    public let version: String
    public let tagName: String
    public let htmlURL: URL
    public let publishedAt: Date?
    public let notesSummary: String

    public init(
        version: String,
        tagName: String,
        htmlURL: URL,
        publishedAt: Date?,
        notesSummary: String
    ) {
        self.version = version
        self.tagName = tagName
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.notesSummary = notesSummary
    }
}

public enum UpdateCheckFailure: Equatable, Sendable {
    case rateLimited(Int)
    case httpStatus(Int)
    case invalidReleaseTag(String)
    case payloadTooLarge
    case transport(String)
}

public enum UpdateCheckState: Equatable, Sendable {
    case idle(lastCheckedAt: Date?)
    case checking
    case upToDate(version: String, checkedAt: Date)
    case updateAvailable(ReleaseInfo, checkedAt: Date)
    case failed(UpdateCheckFailure)
}

private struct GitHubLatestReleasePayload: Decodable, Sendable {
    let tagName: String
    let htmlURL: String?
    let body: String?
    let publishedAt: String?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case body
        case publishedAt = "published_at"
    }
}

private enum UpdateTransportLimitError: Error {
    case payloadTooLarge
}

/// Checks GitHub Releases on explicit user request or opt-in automatic cadence.
/// Uses an ephemeral URLSession with no cookies or disk cache and validates
/// payload size and release destination URLs at the network boundary.
@MainActor
public final class UpdateChecker: ObservableObject {
    public nonisolated static let repositoryURL = URL(string: "https://github.com/willaaaaaaaaa/bipara")!
    public nonisolated static let releasesPageURL = URL(string: "https://github.com/willaaaaaaaaa/bipara/releases")!
    public nonisolated static let issuesPageURL = URL(string: "https://github.com/willaaaaaaaaa/bipara/issues")!
    public nonisolated static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/willaaaaaaaaa/bipara/releases/latest")!
    public nonisolated static let homebrewUpgradeCommand = "brew upgrade --cask willaaaaaaaaa/tap/bipara"
    public nonisolated static let autoCheckInterval: TimeInterval = 24 * 60 * 60
    public nonisolated static let maxResponseBytes = 1_048_576
    public nonisolated static let lastCheckedDefaultsKey = "dev.bipara.updates.lastCheckedAt"

    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public let buildInfo: AppBuildInfo
    public var currentVersion: String { buildInfo.version }
    public var currentBuild: String { buildInfo.build }

    @Published public private(set) var state: UpdateCheckState
    @Published public private(set) var lastCheckedAt: Date?

    private let defaults: UserDefaults?
    private let now: @Sendable () -> Date
    private let transport: Transport
    private var activeTask: Task<Void, Never>?

    public init(
        buildInfo: AppBuildInfo = .current(),
        defaults: UserDefaults? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        transport: Transport? = nil
    ) {
        self.buildInfo = buildInfo
        self.defaults = defaults
        self.now = now
        self.transport = transport ?? Self.defaultTransport

        let persisted: Date?
        if let defaults,
           let number = defaults.object(forKey: Self.lastCheckedDefaultsKey) as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(),
           number.doubleValue.isFinite,
           number.doubleValue > 0
        {
            persisted = Date(timeIntervalSince1970: number.doubleValue)
        } else {
            persisted = nil
        }
        self.lastCheckedAt = persisted
        self.state = .idle(lastCheckedAt: persisted)
    }

    public func checkNow() async {
        guard state != .checking else { return }
        state = .checking
        defer { activeTask = nil }

        var request = URLRequest(
            url: Self.latestReleaseAPIURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bipara/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        do {
            let (data, response) = try await transport(request)
            let checkedAt = now()

            if response.statusCode == 404 {
                recordLastChecked(checkedAt)
                state = .upToDate(version: currentVersion, checkedAt: checkedAt)
                return
            }
            guard (200...299).contains(response.statusCode) else {
                state = .failed(
                    (response.statusCode == 403 || response.statusCode == 429)
                        ? .rateLimited(response.statusCode)
                        : .httpStatus(response.statusCode)
                )
                return
            }
            guard data.count <= Self.maxResponseBytes else {
                state = .failed(.payloadTooLarge)
                return
            }

            let payload = try JSONDecoder().decode(GitHubLatestReleasePayload.self, from: data)
            guard let remoteSemver = SemanticVersion(payload.tagName) else {
                state = .failed(.invalidReleaseTag(Self.boundedTagLabel(payload.tagName)))
                return
            }

            recordLastChecked(checkedAt)
            if let localSemver = SemanticVersion(currentVersion), remoteSemver <= localSemver {
                state = .upToDate(version: currentVersion, checkedAt: checkedAt)
                return
            }

            let release = ReleaseInfo(
                version: remoteSemver.normalizedString,
                tagName: payload.tagName,
                htmlURL: Self.validatedReleaseURL(payload.htmlURL),
                publishedAt: Self.parseISO8601Date(payload.publishedAt),
                notesSummary: Self.summarizeNotes(payload.body)
            )
            state = .updateAvailable(release, checkedAt: checkedAt)
        } catch is CancellationError {
            state = .idle(lastCheckedAt: lastCheckedAt)
        } catch UpdateTransportLimitError.payloadTooLarge {
            state = .failed(.payloadTooLarge)
        } catch {
            state = .failed(.transport(error.localizedDescription))
        }
    }

    @discardableResult
    public func checkAutomaticallyIfEnabled(isEnabled: Bool) -> Task<Void, Never>? {
        guard isEnabled else { return nil }
        if let lastCheckedAt {
            let elapsed = now().timeIntervalSince(lastCheckedAt)
            if elapsed >= 0, elapsed < Self.autoCheckInterval {
                return nil
            }
        }
        if state == .checking {
            return activeTask
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            await self?.checkNow()
        }
        activeTask = task
        return task
    }

    private func recordLastChecked(_ date: Date) {
        lastCheckedAt = date
        defaults?.set(date.timeIntervalSince1970, forKey: Self.lastCheckedDefaultsKey)
    }

    public nonisolated static func validatedReleaseURL(_ raw: String?) -> URL {
        guard let raw = nonEmpty(raw),
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.port == nil,
              url.user == nil,
              url.password == nil,
              url.path.hasPrefix("/willaaaaaaaaa/bipara/"),
              !url.pathComponents.contains(".."),
              !url.path.contains("\\")
        else { return releasesPageURL }
        return url
    }

    public nonisolated static func summarizeNotes(_ rawBody: String?) -> String {
        guard let rawBody else { return "" }
        let lines = rawBody
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    .drop(while: { $0 == "#" })
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }
        let joined = lines.prefix(4).joined(separator: "\n")
        if joined.count <= 260 {
            return joined
        }
        return String(joined.prefix(259)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private nonisolated static func boundedTagLabel(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > 64 else { return singleLine }
        return String(singleLine.prefix(63)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private nonisolated static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw = nonEmpty(raw) else { return nil }
        return (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(raw, strategy: .iso8601))
    }

    private nonisolated static func defaultTransport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        var cancelRemaining = false
        defer {
            if cancelRemaining {
                session.invalidateAndCancel()
            } else {
                session.finishTasksAndInvalidate()
            }
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            cancelRemaining = true
            return (Data(), httpResponse)
        }
        if httpResponse.expectedContentLength > Int64(maxResponseBytes) {
            cancelRemaining = true
            throw UpdateTransportLimitError.payloadTooLarge
        }
        var data = Data()
        if httpResponse.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(httpResponse.expectedContentLength), maxResponseBytes))
        }
        for try await byte in bytes {
            if data.count >= maxResponseBytes {
                cancelRemaining = true
                throw UpdateTransportLimitError.payloadTooLarge
            }
            data.append(byte)
        }
        return (data, httpResponse)
    }
}
