import AppKit
import Foundation
import os
import XCTest
@testable import BiparaAppKit
import BiparaCore

private final class TestClock: Sendable {
    private let current: OSAllocatedUnfairLock<Date>

    init(start: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
        self.current = OSAllocatedUnfairLock(initialState: start)
    }

    func now() -> Date {
        current.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class TestCounter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var value: Int { count.withLock { $0 } }

    func increment() {
        count.withLock { $0 += 1 }
    }
}

private final class CapturedRequestBox: Sendable {
    private let storage = OSAllocatedUnfairLock<URLRequest?>(initialState: nil)

    var value: URLRequest? { storage.withLock { $0 } }

    func set(_ request: URLRequest) {
        storage.withLock { $0 = request }
    }
}

private actor Gate {
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        arrived = true
        for waiter in arrivalWaiters { waiter.resume() }
        arrivalWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        guard !arrived else { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}

final class UpdateCheckerTests: XCTestCase {
    private static func makeResponse(statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: UpdateChecker.latestReleaseAPIURL,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
    }

    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "dev.bipara.test.updates.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testSemanticVersionParsingAndComparison() throws {
        let v100 = try XCTUnwrap(SemanticVersion("1.0.0"))
        let v100WithV = try XCTUnwrap(SemanticVersion("v1.0.0"))
        let v100UpperBuild = try XCTUnwrap(SemanticVersion("V1.0.0+build.42"))
        XCTAssertEqual(v100, v100WithV)
        XCTAssertEqual(v100, v100UpperBuild)
        XCTAssertEqual(v100UpperBuild.normalizedString, "1.0.0")

        let numPre = try XCTUnwrap(SemanticVersion("1.0.0-1"))
        let alpha = try XCTUnwrap(SemanticVersion("1.0.0-alpha"))
        let alpha1 = try XCTUnwrap(SemanticVersion("1.0.0-alpha.1"))
        let beta2 = try XCTUnwrap(SemanticVersion("1.0.0-beta.2"))
        let beta10 = try XCTUnwrap(SemanticVersion("1.0.0-beta.10"))
        XCTAssertLessThan(numPre, alpha)
        XCTAssertLessThan(alpha, alpha1)
        XCTAssertLessThan(alpha1, beta2)
        XCTAssertLessThan(beta2, beta10)
        XCTAssertLessThan(beta10, v100)
        XCTAssertEqual(beta10.normalizedString, "1.0.0-beta.10")

        let v020 = try XCTUnwrap(SemanticVersion("v0.2.0"))
        let v0100 = try XCTUnwrap(SemanticVersion("v0.10.0"))
        XCTAssertGreaterThan(v0100, v020)

        for invalid in ["", "1.2", "v1.2.x", "1.0.0-", "01.0.0", "1.0.0+", "1.0.0-alpha..1", "1.0.0-01", "1.0.0-alpha 1"] {
            XCTAssertNil(SemanticVersion(invalid), "Expected '\(invalid)' to be rejected")
        }
    }

    func testAppBuildInfoReadsBundleVersionAndBuildSourceStamp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bipara-bundle-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let info: [String: Any] = [
            "CFBundleIdentifier": AppBuildInfo.appBundleIdentifier,
            "CFBundleShortVersionString": "0.3.0",
            "CFBundleVersion": "7",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plistData.write(to: root.appendingPathComponent("Contents/Info.plist"))

        let stamp: [String: Any] = [
            "commits": ["abcdef1234567890fedcba", "0000000000000000"],
            "modified": true,
        ]
        try JSONSerialization.data(withJSONObject: stamp)
            .write(to: resources.appendingPathComponent("BuildSource.json"))

        let bundle = try XCTUnwrap(Bundle(url: root))
        let buildInfo = AppBuildInfo.current(bundle: bundle)
        XCTAssertEqual(buildInfo.version, "0.3.0")
        XCTAssertEqual(buildInfo.build, "7")
        XCTAssertEqual(buildInfo.sourceRevision, "abcdef1234567890fedcba")
        XCTAssertTrue(buildInfo.sourceModified)
        XCTAssertEqual(
            buildInfo.formattedSourceRevision(unknownLabel: "unknown", localChangesLabel: "local changes"),
            "abcdef123456 (local changes)"
        )

        let clean = AppBuildInfo(version: "0.3.0", build: "7", sourceRevision: "abcdef1234567890", sourceModified: false)
        XCTAssertEqual(
            clean.formattedSourceRevision(unknownLabel: "unknown", localChangesLabel: "local changes"),
            "abcdef123456"
        )

        let missing = AppBuildInfo(version: "0.3.0", build: "7", sourceRevision: nil, sourceModified: true)
        XCTAssertEqual(
            missing.formattedSourceRevision(unknownLabel: "unknown", localChangesLabel: "local changes"),
            "unknown"
        )

        let nonBipara = AppBuildInfo.current(bundle: Bundle(for: UpdateCheckerTests.self))
        XCTAssertEqual(nonBipara, AppBuildInfo(version: "0.0.0", build: "0", sourceRevision: nil, sourceModified: false))
    }

    @MainActor
    func testCheckNowSendsGitHubHeadersAndReportsUpdateAvailable() async {
        let clock = TestClock()
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let captured = CapturedRequestBox()
        let json = """
        {
          "tag_name": "v0.4.0",
          "html_url": "https://github.com/willaaaaaaaaa/bipara/releases/tag/v0.4.0",
          "published_at": "2026-12-20T12:00:00Z",
          "body": "### Highlights\\n- Added About tab\\n- Added update check\\n- Line 3\\n- Line 4\\n- Line 5 omitted"
        }
        """
        let checker = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            defaults: defaults,
            now: { clock.now() },
            transport: { request in
                captured.set(request)
                return (Data(json.utf8), Self.makeResponse(statusCode: 200))
            }
        )

        await checker.checkNow()

        let request = captured.value
        XCTAssertEqual(request?.url, UpdateChecker.latestReleaseAPIURL)
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "User-Agent"), "Bipara/0.3.0")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "X-GitHub-Api-Version"), "2022-11-28")

        guard case let .updateAvailable(info, checkedAt) = checker.state else {
            return XCTFail("Expected .updateAvailable, got \(checker.state)")
        }
        XCTAssertEqual(info.version, "0.4.0")
        XCTAssertEqual(info.tagName, "v0.4.0")
        XCTAssertEqual(info.htmlURL.absoluteString, "https://github.com/willaaaaaaaaa/bipara/releases/tag/v0.4.0")
        XCTAssertNotNil(info.publishedAt)
        XCTAssertEqual(info.notesSummary, "Highlights\n- Added About tab\n- Added update check\n- Line 3")
        XCTAssertEqual(checkedAt, clock.now())
        XCTAssertEqual(checker.lastCheckedAt, clock.now())

        let hydrated = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            defaults: defaults,
            now: { clock.now() }
        )
        XCTAssertEqual(hydrated.lastCheckedAt, clock.now())
        XCTAssertEqual(hydrated.state, .idle(lastCheckedAt: clock.now()))
    }

    @MainActor
    func testCheckNowRejectsUntrustedReleaseURLs() async {
        let untrustedCases = [
            "https://evil.example.com/willaaaaaaaaa/bipara/releases/tag/v1.0.0",
            "http://github.com/willaaaaaaaaa/bipara/releases/tag/v1.0.0",
            "https://user@github.com/willaaaaaaaaa/bipara/releases/tag/v1.0.0",
            "https://github.com:8443/willaaaaaaaaa/bipara/releases/tag/v1.0.0",
            "https://github.com/other-owner/bipara/releases/tag/v1.0.0",
            "https://github.com/willaaaaaaaaa/bipara/../../other/repo",
            "javascript:alert(1)",
        ]

        for rawURL in untrustedCases {
            let json = """
            {
              "tag_name": "v1.0.0",
              "html_url": "\(rawURL)",
              "body": "Release notes"
            }
            """
            let checker = UpdateChecker(
                buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
                transport: { _ in (Data(json.utf8), Self.makeResponse(statusCode: 200)) }
            )
            await checker.checkNow()
            guard case let .updateAvailable(info, _) = checker.state else {
                return XCTFail("Expected .updateAvailable for \(rawURL), got \(checker.state)")
            }
            XCTAssertEqual(
                info.htmlURL,
                UpdateChecker.releasesPageURL,
                "Expected untrusted URL '\(rawURL)' to fall back to releasesPageURL"
            )
        }
    }

    func testSummarizeNotesCapsLengthAt260Characters() {
        let longLine = String(repeating: "a", count: 300)
        let summary = UpdateChecker.summarizeNotes("### \(longLine)")
        XCTAssertEqual(summary.count, 260)
        XCTAssertTrue(summary.hasSuffix("…"))
    }

    @MainActor
    func testCheckNowReportsUpToDateForEqualOlderAndHTTP404() async {
        let clock = TestClock()
        let cases: [(Int, String)] = [
            (200, #"{"tag_name":"v0.3.0","html_url":"https://github.com/willaaaaaaaaa/bipara/releases/tag/v0.3.0"}"#),
            (200, #"{"tag_name":"v0.2.9","html_url":"https://github.com/willaaaaaaaaa/bipara/releases/tag/v0.2.9"}"#),
            (404, #"{"message":"Not Found"}"#),
        ]

        for (status, body) in cases {
            let (defaults, suite) = freshDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let checker = UpdateChecker(
                buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
                defaults: defaults,
                now: { clock.now() },
                transport: { _ in (Data(body.utf8), Self.makeResponse(statusCode: status)) }
            )
            await checker.checkNow()
            XCTAssertEqual(checker.state, .upToDate(version: "0.3.0", checkedAt: clock.now()))
            XCTAssertEqual(checker.lastCheckedAt, clock.now())
            XCTAssertEqual(defaults.double(forKey: UpdateChecker.lastCheckedDefaultsKey), clock.now().timeIntervalSince1970)
        }
    }

    @MainActor
    func testCheckNowHandlesPayloadLimitFailuresAndCancellation() async {
        let oversizedChecker = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            transport: { _ in (Data(count: UpdateChecker.maxResponseBytes + 1), Self.makeResponse(statusCode: 200)) }
        )
        await oversizedChecker.checkNow()
        XCTAssertEqual(oversizedChecker.state, .failed(.payloadTooLarge))
        XCTAssertNil(oversizedChecker.lastCheckedAt)

        for status in [403, 429] {
            let checker = UpdateChecker(
                buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
                transport: { _ in (Data(), Self.makeResponse(statusCode: status)) }
            )
            await checker.checkNow()
            XCTAssertEqual(checker.state, .failed(.rateLimited(status)))
        }

        let serverError = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            transport: { _ in (Data(), Self.makeResponse(statusCode: 502)) }
        )
        await serverError.checkNow()
        XCTAssertEqual(serverError.state, .failed(.httpStatus(502)))

        let badTag = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            transport: { _ in (Data(#"{"tag_name":"nightly"}"#.utf8), Self.makeResponse(statusCode: 200)) }
        )
        await badTag.checkNow()
        XCTAssertEqual(badTag.state, .failed(.invalidReleaseTag("nightly")))

        let hugeTag = String(repeating: "x", count: 200)
        let boundedBadTag = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            transport: { _ in (Data("{\"tag_name\":\"\(hugeTag)\"}".utf8), Self.makeResponse(statusCode: 200)) }
        )
        await boundedBadTag.checkNow()
        guard case let .failed(.invalidReleaseTag(displayedTag)) = boundedBadTag.state else {
            return XCTFail("Expected bounded .invalidReleaseTag, got \(boundedBadTag.state)")
        }
        XCTAssertEqual(displayedTag.count, 64)
        XCTAssertTrue(displayedTag.hasSuffix("…"))

        let transportError = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            transport: { _ in throw URLError(.notConnectedToInternet) }
        )
        await transportError.checkNow()
        guard case let .failed(.transport(message)) = transportError.state else {
            return XCTFail("Expected .failed(.transport), got \(transportError.state)")
        }
        XCTAssertFalse(message.isEmpty)

        let cancelled = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            transport: { _ in throw CancellationError() }
        )
        await cancelled.checkNow()
        XCTAssertEqual(cancelled.state, .idle(lastCheckedAt: nil))
    }

    @MainActor
    func testCheckNowReentrancyGuardPreventsConcurrentRequests() async {
        let gate = Gate()
        let counter = TestCounter()
        let json = #"{"tag_name":"v0.3.0"}"#
        let checker = UpdateChecker(
            buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
            transport: { _ in
                counter.increment()
                await gate.enterAndWait()
                return (Data(json.utf8), Self.makeResponse(statusCode: 200))
            }
        )

        let first = Task { await checker.checkNow() }
        await gate.waitUntilEntered()
        XCTAssertEqual(checker.state, .checking)

        await checker.checkNow()
        XCTAssertEqual(counter.value, 1)

        await gate.release()
        await first.value
        XCTAssertEqual(counter.value, 1)
    }

    @MainActor
    func testAutoCheckRespectsEnabledFlagAndPersisted24HourCadence() async {
        let clock = TestClock()
        let counter = TestCounter()
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let json = #"{"tag_name":"v0.3.0"}"#

        let makeChecker = {
            UpdateChecker(
                buildInfo: AppBuildInfo(version: "0.3.0", build: "7"),
                defaults: defaults,
                now: { clock.now() },
                transport: { _ in
                    counter.increment()
                    return (Data(json.utf8), Self.makeResponse(statusCode: 200))
                }
            )
        }

        let firstChecker = makeChecker()
        XCTAssertNil(firstChecker.checkAutomaticallyIfEnabled(isEnabled: false))
        XCTAssertEqual(counter.value, 0)

        let firstTask = firstChecker.checkAutomaticallyIfEnabled(isEnabled: true)
        XCTAssertNotNil(firstTask)
        await firstTask?.value
        XCTAssertEqual(counter.value, 1)

        clock.advance(by: 60 * 60)
        let relaunchedChecker = makeChecker()
        XCTAssertNil(relaunchedChecker.checkAutomaticallyIfEnabled(isEnabled: true))
        XCTAssertEqual(counter.value, 1)

        clock.advance(by: UpdateChecker.autoCheckInterval)
        let secondTask = relaunchedChecker.checkAutomaticallyIfEnabled(isEnabled: true)
        XCTAssertNotNil(secondTask)
        await secondTask?.value
        XCTAssertEqual(counter.value, 2)

        // A backward system clock jump treats the stored future timestamp as due rather than blocking updates.
        clock.advance(by: -3600)
        let rollbackChecker = makeChecker()
        let rollbackTask = rollbackChecker.checkAutomaticallyIfEnabled(isEnabled: true)
        XCTAssertNotNil(rollbackTask)
        await rollbackTask?.value
        XCTAssertEqual(counter.value, 3)
    }

    @MainActor
    func testPreferencesAutoCheckDefaultsFalsePersistsImmediatelyAndPreservesDraft() throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacyV2 = """
        {
          "schemaVersion": 2,
          "interfaceLanguage": "en",
          "appearance": "system",
          "typography": { "family": "monospaced", "size": 12, "lineHeight": "1.50" },
          "modelConfigurations": []
        }
        """
        defaults.set(Data(legacyV2.utf8), forKey: SettingsStore.defaultsKey)

        let store = SettingsStore(defaults: defaults)
        XCTAssertNil(store.loadFailure)
        XCTAssertFalse(store.record.automaticUpdateChecksEnabled)
        XCTAssertFalse(store.hasDraftChanges)

        try store.setAutoCheckForUpdates(true)
        XCTAssertTrue(store.record.automaticUpdateChecksEnabled)
        XCTAssertTrue(store.draft.automaticUpdateChecksEnabled)
        XCTAssertFalse(store.hasDraftChanges)

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertTrue(reloaded.record.automaticUpdateChecksEnabled)

        reloaded.updateDraft {
            $0.appearance = .dark
            $0.typography.size = 18
        }
        XCTAssertTrue(reloaded.hasDraftChanges)
        try reloaded.setAutoCheckForUpdates(false)
        XCTAssertFalse(reloaded.record.automaticUpdateChecksEnabled)
        XCTAssertNil(reloaded.record.autoCheckForUpdates)
        XCTAssertEqual(reloaded.draft.appearance, .dark)
        XCTAssertEqual(reloaded.draft.typography.size, 18)
        XCTAssertTrue(reloaded.hasDraftChanges)

        let persisted = SettingsStore(defaults: defaults)
        XCTAssertFalse(persisted.record.automaticUpdateChecksEnabled)
        XCTAssertEqual(persisted.record.appearance, .system)
        XCTAssertEqual(persisted.record.typography.size, 12)
    }

    @MainActor
    func testSetAutoCheckRefusesWritesWhenLoadFailureActive() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("corrupt".utf8), forKey: SettingsStore.defaultsKey)

        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.loadFailure?.kind, .corruptOrNewerRecord)
        XCTAssertThrowsError(try store.setAutoCheckForUpdates(true)) { error in
            XCTAssertEqual(error as? SettingsStore.SettingsError, .invalidField("stored preferences record"))
        }
        XCTAssertEqual(defaults.data(forKey: SettingsStore.defaultsKey), Data("corrupt".utf8))
    }

    @MainActor
    func testAppRuntimeOpenSettingsTabAndAutoCheckIntegration() async throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = TestCounter()
        let runtime = AppRuntime(
            gateway: ScriptedGateway(),
            keychain: FaultCredentials(),
            defaults: defaults,
            updateTransport: { _ in
                counter.increment()
                return (Data(#"{"tag_name":"v0.3.0"}"#.utf8), Self.makeResponse(statusCode: 200))
            },
            updateBuildInfo: AppBuildInfo(version: "0.3.0", build: "7", sourceRevision: "1234567890abcdef", sourceModified: false)
        )

        XCTAssertEqual(runtime.selectedSettingsTab, .preferences)
        runtime.openSettings(tab: .about)
        XCTAssertEqual(runtime.selectedSettingsTab, .about)
        XCTAssertTrue(runtime.settingsRequested)

        runtime.settingsRequested = false
        runtime.openSettings()
        XCTAssertEqual(runtime.selectedSettingsTab, .preferences)
        XCTAssertTrue(runtime.settingsRequested)

        XCTAssertNil(runtime.startAutomaticUpdateCheckIfNeeded())
        XCTAssertEqual(counter.value, 0)

        try runtime.settings.setAutoCheckForUpdates(true)
        let task = runtime.startAutomaticUpdateCheckIfNeeded()
        XCTAssertNotNil(task)
        await task?.value
        XCTAssertEqual(counter.value, 1)
    }

    func testSettingsTabMetadataAndLocalizationCoverage() {
        XCTAssertEqual(SettingsTab.allCases, [.preferences, .about])
        XCTAssertEqual(SettingsTab(toolbarIdentifier: SettingsTab.preferences.toolbarIdentifier), .preferences)
        XCTAssertEqual(SettingsTab(toolbarIdentifier: SettingsTab.about.toolbarIdentifier), .about)
        XCTAssertNil(SettingsTab(toolbarIdentifier: NSToolbarItem.Identifier("BiparaSettingsTab.unknown")))

        let localizedKeys = [
            "Preferences",
            "About",
            "About Bipara",
            "Version %@ (Build %@)",
            "Source: %@",
            "unknown",
            "local changes",
            "Native macOS app for LLM-powered English-Chinese translation and bilingual reading.",
            "Updates",
            "Not checked yet.",
            "Last checked %@",
            "Checking GitHub Releases…",
            "Bipara %@ is up to date.",
            "Bipara %@ is available.",
            "Update check failed: %@",
            "GitHub API rate limit exceeded (HTTP %lld). Try again later.",
            "GitHub Releases returned HTTP %lld.",
            "Unexpected release tag format: %@",
            "Release response exceeded the maximum allowed size.",
            "Check for Updates…",
            "Download Release…",
            "Copy Homebrew Command",
            "about.updates.copied",
            "Automatically check for updates",
            "Could not save the update check preference.",
            "Links & License",
            "GitHub Repository",
            "Release Notes",
            "Report an Issue",
            "License",
            "MIT License",
        ]

        for key in localizedKeys {
            let en = AppLocalization.text(key, language: .english)
            let zh = AppLocalization.text(key, language: .simplifiedChinese)
            XCTAssertFalse(en.isEmpty, "Missing en value for '\(key)'")
            XCTAssertFalse(zh.isEmpty, "Missing zh-Hans value for '\(key)'")
            if key.contains(".") && !key.contains(" ") {
                XCTAssertNotEqual(en, key, "Dotted key '\(key)' was not translated in en")
                XCTAssertNotEqual(zh, key, "Dotted key '\(key)' was not translated in zh-Hans")
            } else {
                XCTAssertNotEqual(en, zh, "Expected distinct zh-Hans translation for '\(key)'")
            }
        }
    }
}
