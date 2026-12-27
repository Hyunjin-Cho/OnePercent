import SwiftUI

/// A ready-made update section for your settings, in your app's language and the system's own look:
/// where things stand, the button for the next step (Check Now, Install New Version or Cancel), download progress,
/// the What's New link, and the switch for background checks.
///
/// ```swift
/// Form {
///     Section { OnePercentUpdateSection(updater: updater) }
/// }
/// ```
///
/// For a different look, build your own from ``OnePercentUpdater/presentation`` and ``OnePercentText`` — this view uses
/// nothing else.
///
/// 2026-11-24 (#37): 붙이는 앱마다 같은 화면(상태 한 줄·작은 줄·다음 단계 버튼·진행률·스위치)을 새로 짰다(PomoLight·시험 앱).
/// 그 규칙을 한 곳에 모았다. 문장을 고르는 부분은 ``UpdateSectionContent`` 로 떼어 SwiftUI 없이 시험한다.
public struct OnePercentUpdateSection: View {
    private let updater: OnePercentUpdater
    private let showsAutomaticChecksSwitch: Bool

    /// - Parameters:
    ///   - updater: Your app's one updater.
    ///   - showsAutomaticChecksSwitch: Show the switch for background checks. Default: `true`. It is never shown when
    ///     ``OnePercentConfiguration/schedule`` is `.manual`, where it would do nothing.
    public init(updater: OnePercentUpdater, showsAutomaticChecksSwitch: Bool = true) {
        self.updater = updater
        self.showsAutomaticChecksSwitch = showsAutomaticChecksSwitch
    }

    public var body: some View {
        let presentation = updater.presentation
        let content = UpdateSectionContent(updater: updater)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: content.headline)
                    HStack(spacing: 6) {
                        Text(verbatim: content.detail)
                        if let page = content.releasePage {
                            Link(destination: page) { Text(verbatim: OnePercentText.releaseNotes) }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if case .downloading(let fraction) = presentation.line {
                        if let fraction {
                            ProgressView(value: fraction).progressViewStyle(.linear)
                        } else {
                            ProgressView().progressViewStyle(.linear)
                        }
                    }
                    if let error = presentation.errorText {
                        Label { Text(verbatim: error) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
                button(presentation)
            }
            if showsAutomaticChecksSwitch, updater.configuration.schedule != .manual {
                Toggle(isOn: Binding(get: { updater.automaticChecksEnabled }, set: { updater.setAutomaticChecksEnabled($0) })) {
                    Text(verbatim: OnePercentText.automaticChecks)
                }
            }
        }
    }

    @ViewBuilder
    private func button(_ presentation: UpdateStatusPresentation) -> some View {
        if presentation.showsCancelButton {
            Button { updater.cancel() } label: { Text(verbatim: OnePercentText.cancel) }
        } else if presentation.showsInstallButton {
            Button { Task { await updater.installAvailableUpdate() } } label: { Text(verbatim: OnePercentText.install) }
                .buttonStyle(.borderedProminent)
        } else {
            // The result shows right here, so the found version also counts as announced (no popup repeats it later).
            Button { Task { await updater.checkNow(userInitiated: true, showNotice: false) } } label: { Text(verbatim: OnePercentText.checkNow) }
                .disabled(presentation.line != .none)
        }
    }
}

/// The words ``OnePercentUpdateSection`` shows, chosen from the updater's state.
@MainActor
struct UpdateSectionContent: Equatable {
    /// Where things stand: the progress line, "Updated to …", "You're up to date." or the installed version.
    let headline: String
    /// Under it: both versions while a new one is offered ("Installed version 1.0 · Latest version 1.1"), otherwise when
    /// GitHub was last asked.
    let detail: String
    /// The release notes of the offered version, or of the version just updated to.
    let releasePage: URL?

    init(updater: OnePercentUpdater) {
        let presentation = updater.presentation
        // What is on disk: this copy may still run the old version after an update that did not reopen the app.
        let installed = OnePercentText.installedVersion + " " + (updater.installedThisRun ?? updater.currentVersion)
        // 2026-12-27 (#57): 업데이트 직후의 실행에서 또 업데이트했으면(다시 열지 못함) 그 전 업데이트 이야기를 하지 않는다.
        let justUpdatedTo = updater.installedThisRun == nil ? updater.justUpdatedTo : nil
        let isUpToDate = updater.phase == .upToDate && !updater.newestVersionCannotRunHere
        if let line = presentation.text {
            headline = line
        } else if let updated = justUpdatedTo {
            headline = OnePercentText.updated(to: updated)
        } else if isUpToDate {
            headline = OnePercentText.upToDate
        } else {
            // A newer version exists that this Mac cannot open (#33): not "up to date" — the error line says why.
            headline = installed
        }
        let lastChecked = updater.lastCheck.map(OnePercentText.lastChecked) ?? OnePercentText.neverChecked
        if presentation.line == .newVersion, let latest = updater.latestVersion {
            detail = installed + " · " + OnePercentText.latestVersion + " " + latest
        } else if presentation.text == nil, justUpdatedTo != nil, isUpToDate {
            // 2026-11-24 (#50, 0.2.0 리뷰): 업데이트 직후엔 머리줄이 "…로 업데이트했어요"라, [지금 확인]의 결과가 안 보였다.
            detail = OnePercentText.upToDate + " · " + lastChecked
        } else {
            detail = lastChecked
        }
        if case .available(let update) = updater.phase {
            releasePage = update.pageURL
        } else if presentation.line == .none, let updated = justUpdatedTo {
            releasePage = updater.releasePageURL(forVersion: updated)
        } else {
            releasePage = nil
        }
    }
}
