import AppKit
import SwiftUI

public struct AboutPane: View {
    @ObservedObject private var store: SettingsStore
    @ObservedObject private var updateChecker: UpdateChecker
    private let writeClipboard: (String) -> Bool

    @State private var brewCopied = false
    @State private var brewCopyResetTask: Task<Void, Never>?
    @State private var autoCheckError: String?

    public init(
        store: SettingsStore,
        updateChecker: UpdateChecker,
        writeClipboard: @escaping (String) -> Bool = { value in
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(value, forType: .string)
        }
    ) {
        self.store = store
        self.updateChecker = updateChecker
        self.writeClipboard = writeClipboard
    }

    private func t(_ key: String) -> String {
        AppLocalization.text(key, language: store.record.interfaceLanguage)
    }

    public var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Form {
                identityCardSection
                updatesSection
                linksAndLicenseSection
            }
            .formStyle(.grouped)
            .frame(maxWidth: 520)
            Spacer(minLength: 0)
        }
        .frame(width: 580, height: 700)
        .onDisappear {
            brewCopyResetTask?.cancel()
            brewCopyResetTask = nil
            brewCopied = false
            autoCheckError = nil
        }
    }

    private var identityCardSection: some View {
        let sourceText = updateChecker.buildInfo.formattedSourceRevision(
            unknownLabel: t("unknown"),
            localChangesLabel: t("local changes")
        )
        return Section {
            VStack(spacing: 10) {
                appIconView
                VStack(spacing: 3) {
                    Text(verbatim: "Bipara")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.primary)
                    Text(verbatim: String(format: t("Version %@ (Build %@)"), updateChecker.currentVersion, updateChecker.currentBuild))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("about.version")
                    Text(verbatim: String(format: t("Source: %@"), sourceText))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("about.source")
                }
                Text(verbatim: t("Native macOS app for LLM-powered English-Chinese translation and bilingual reading."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private var appIconView: some View {
        if Bundle.main.bundleIdentifier == AppBuildInfo.appBundleIdentifier,
           let iconImage = NSApplication.shared.applicationIconImage
        {
            Image(nsImage: iconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 76, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.19, blue: 0.31),
                            Color(red: 0.07, green: 0.13, blue: 0.22),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    Image(systemName: "text.book.closed")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                }
                .frame(width: 76, height: 76)
                .accessibilityHidden(true)
        }
    }

    private var updatesSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    updateStatusView
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("about.updates.status")
                    Spacer(minLength: 8)
                    Button {
                        Task { await updateChecker.checkNow() }
                    } label: {
                        Text(verbatim: t("Check for Updates…"))
                    }
                    .controlSize(.small)
                    .disabled(updateChecker.state == .checking)
                    .accessibilityIdentifier("about.updates.checkNow")
                }

                if case let .updateAvailable(release, _) = updateChecker.state {
                    if !release.notesSummary.isEmpty {
                        Text(verbatim: release.notesSummary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.primary.opacity(0.045))
                            )
                    }

                    HStack(spacing: 8) {
                        Button {
                            NSWorkspace.shared.open(release.htmlURL)
                        } label: {
                            Text(verbatim: t("Download Release…"))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("about.updates.download")

                        Button {
                            copyHomebrewCommand()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: brewCopied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .accessibilityHidden(true)
                                Text(verbatim: brewCopied ? t("about.updates.copied") : t("Copy Homebrew Command"))
                            }
                        }
                        .controlSize(.small)
                        .accessibilityIdentifier("about.updates.copyBrew")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(
                    get: { store.record.automaticUpdateChecksEnabled },
                    set: { value in
                        do {
                            try store.setAutoCheckForUpdates(value)
                            autoCheckError = nil
                            if value {
                                updateChecker.checkAutomaticallyIfEnabled(isEnabled: true)
                            }
                        } catch {
                            autoCheckError = "Could not save the update check preference."
                        }
                    }
                )) {
                    Text(verbatim: t("Automatically check for updates"))
                }
                .disabled(store.loadFailure != nil)
                .accessibilityIdentifier("about.updates.autoCheck")

                if let autoCheckError {
                    Text(verbatim: t(autoCheckError))
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("about.updates.autoCheckError")
                }
            }
        } header: {
            Text(verbatim: t("Updates"))
        }
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch updateChecker.state {
        case let .idle(lastCheckedAt):
            let text = lastCheckedAt.map { String(format: t("Last checked %@"), formatTimestamp($0)) }
                ?? t("Not checked yet.")
            Text(verbatim: text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(verbatim: t("Checking GitHub Releases…"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        case let .upToDate(version, _):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(nsColor: .systemGreen))
                    .accessibilityHidden(true)
                Text(verbatim: String(format: t("Bipara %@ is up to date."), version))
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
            }
        case let .updateAvailable(release, _):
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(verbatim: String(format: t("Bipara %@ is available."), release.version))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
            }
        case let .failed(failure):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                Text(verbatim: describeFailure(failure))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var linksAndLicenseSection: some View {
        Section {
            linkRow(
                title: t("GitHub Repository"),
                systemImage: "chevron.left.forwardslash.chevron.right",
                url: UpdateChecker.repositoryURL,
                accessibilityIdentifier: "about.link.repository"
            )
            linkRow(
                title: t("Release Notes"),
                systemImage: "tag",
                url: UpdateChecker.releasesPageURL,
                accessibilityIdentifier: "about.link.releases"
            )
            linkRow(
                title: t("Report an Issue"),
                systemImage: "exclamationmark.bubble",
                url: UpdateChecker.issuesPageURL,
                accessibilityIdentifier: "about.link.issues"
            )

            HStack {
                Text(verbatim: t("License"))
                Spacer(minLength: 8)
                Text(verbatim: t("MIT License"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(verbatim: t("Links & License"))
        }
    }

    private func linkRow(
        title: String,
        systemImage: String,
        url: URL,
        accessibilityIdentifier: String
    ) -> some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func copyHomebrewCommand() {
        guard writeClipboard(UpdateChecker.homebrewUpgradeCommand) else { return }
        brewCopyResetTask?.cancel()
        brewCopied = true
        brewCopyResetTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            brewCopied = false
        }
    }

    private func describeFailure(_ failure: UpdateCheckFailure) -> String {
        switch failure {
        case let .rateLimited(statusCode):
            String(format: t("GitHub API rate limit exceeded (HTTP %lld). Try again later."), Int64(statusCode))
        case let .httpStatus(statusCode):
            String(format: t("GitHub Releases returned HTTP %lld."), Int64(statusCode))
        case let .invalidReleaseTag(tag):
            String(format: t("Unexpected release tag format: %@"), tag)
        case .payloadTooLarge:
            t("Release response exceeded the maximum allowed size.")
        case let .transport(detail):
            String(format: t("Update check failed: %@"), detail)
        }
    }

    private func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: store.record.interfaceLanguage.rawValue)
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
