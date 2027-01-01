import AppKit
import Foundation
import Observation

/// Where OnePercent keeps its few values. `UserDefaults` already conforms; tests use an in-memory store.
public protocol OnePercentStore: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

extension UserDefaults: OnePercentStore {}

/// Checks GitHub for a newer release, tells the user, and — only when the user asks — downloads, verifies and installs it,
/// then reopens the app.
///
/// Security boundary: **this replaces your app with a file from the internet.** So:
/// - Nothing touches the installed app before every check passes: archive listing and limits, a real folder, the bundle ID,
///   your Team's Apple-issued signature (Security.framework and `codesign --deep --strict`), notarization (`spctl` and the `notarized` requirement),
///   a higher version and build, the exact version that was announced, and that this Mac can open it (its
///   `LSMinimumSystemVersion` and processors — #33; a version that cannot run here is not offered again on this Mac).
/// - The old app is never deleted first. The new one is staged next to it and swapped in one step, or (administrator path)
///   moved aside as a backup that is restored if placing the new one fails.
/// - Tools run with argument arrays. The single shell command (administrator path) quotes every path.
/// - HTTPS only; redirects only within ``OnePercentConfiguration/allowedHosts``.
/// - Requests carry only `Accept`, `User-Agent` and a fixed `Accept-Language: en` (so the user's language list is not sent).
/// - Background checks only announce. Installing always needs ``installAvailableUpdate()``.
///
/// Your app must not refuse to quit (`applicationShouldTerminate` returning `.terminateCancel`) while an update reopens it.
///
/// 2026-11-20: 하늘키보드 `Updater`(2026-09-21 #19 — Sparkle 대신 직접 구현, 흐름은 exelban/stats 참고·코드는 새로 씀)를
/// 설정·버전 규칙·문구·위치 정책을 바꿔 끼울 수 있게 일반화했다. Fable 리뷰로 고친 것: 실패가 "새 버전 있음"을 덮어쓰지 않음,
/// 설치 파일 없는 새 태그는 확인 시각을 남기지 않음(다음 정시에 다시 확인), 내려받기 진행률·취소, 남은 staging 정리.
/// 2026-11-20 (PR #1 코드 리뷰, Fable 5.2): 재실행 뒤 설치 버튼이 스스로 다시 확인 · 검증 중 취소 · 설치 파일 없는 태그를
/// 최신 번호로 저장하지 않음 · 재실행 실패·종료 거부 뒤 상태 · 빌드 번호 판정 분리 · 설치 시작 틈의 suspend · 짝 없는 resume ·
/// 첫 확인 취소 · 일정 여유 · 두 번째 noteLaunch.
@MainActor
@Observable
public final class OnePercentUpdater {
    public enum Phase: Equatable, Sendable {
        case idle
        case checking
        case upToDate
        case available(AvailableUpdate)
        case downloading(fraction: Double?)
        case verifying
        case installing
    }

    public private(set) var phase: Phase = .idle
    /// The most recent failure. Cleared when a new check or install starts. A failure never hides a known update.
    public private(set) var lastError: OnePercentError?
    /// The last time GitHub was asked **successfully**. Failed attempts do not move it, so the next hourly tick tries again.
    public private(set) var lastCheck: Date?
    public private(set) var automaticChecksEnabled: Bool
    /// The newest installable version seen on GitHub (stored across launches). A tag whose ZIP is missing does not count.
    public private(set) var latestVersion: String?
    /// Set by ``noteLaunch()`` when this launch is the first one after an update: the new version.
    public private(set) var justUpdatedTo: String?
    /// Set when a newer version is already in place but this copy has not reopened (it is installed; the running copy is old) —
    /// put there by this run, or by another running copy of the app.
    public var installedThisRun: String? { installedRelease?.version }
    // Keep the public version (including a possible hotfix suffix) and its verified build together.
    private var installedRelease: (version: String, build: String)?

    public let configuration: OnePercentConfiguration

    /// Called when a check finds a new version that should be announced (automatic checks announce each version once).
    /// Show your own notice here. Installing does not start from this callback.
    @ObservationIgnored public var onUpdateAvailable: (@MainActor (AvailableUpdate) -> Void)?
    /// Asked right before downloading and again right before replacing. Return a short, localized reason to refuse
    /// (for example "A timer is running.") or `nil` to allow.
    @ObservationIgnored public var installGuard: (@MainActor () -> String?)?
    /// Called after the new app is in place, right before the app reopens. **Save state here** — the new copy starts
    /// before this one's `applicationWillTerminate` runs.
    @ObservationIgnored public var willRelaunch: (@MainActor () -> Void)?

    @ObservationIgnored private let store: OnePercentStore
    @ObservationIgnored private let sessionConfiguration: URLSessionConfiguration
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let gate: OperationGate
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private(set) var timer: Timer?
    @ObservationIgnored private var firstCheck: Task<Void, Never>?
    /// The check that is waiting for GitHub. An answer counts only while its check is still this one.
    @ObservationIgnored private var activeCheck: ActiveCheck?
    /// The file of the known update turned out not to be what GitHub said — ask again before the next download.
    private var needsRecheck = false
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var installing = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var wasScheduled = false
    @ObservationIgnored private var launchNoted = false
    @ObservationIgnored private var lastNotifiedVersion: String?
    @ObservationIgnored private var installTask: Task<Void, Never>?
    @ObservationIgnored private var lastReportedFraction: Double = -1
    @ObservationIgnored private var currentDownload: UUID?

    private struct ActiveCheck {
        let id = UUID()
        let fetch: Task<ReleaseInfo, Error>
        /// The phase to go back to when the check ends without an answer.
        let restore: Phase
        let isAutomatic: Bool
    }

    /// - Parameters:
    ///   - configuration: Your app's release settings.
    ///   - defaults: Where to keep the stored values. Default: `UserDefaults.standard`.
    ///   - gate: Share one gate with your own long operations so they never overlap with an update. A check does not hold
    ///     the gate; when one of your operations starts meanwhile, the check's answer is dropped.
    public convenience init(configuration: OnePercentConfiguration, defaults: OnePercentStore = UserDefaults.standard,
                            gate: OperationGate? = nil) {
        self.init(configuration: configuration, store: defaults, session: nil, now: Date.init, gate: gate, environment: .live)
    }

    init(configuration: OnePercentConfiguration, store: OnePercentStore, session: URLSession?, now: @escaping () -> Date,
         gate: OperationGate?, environment: Environment) {
        self.configuration = configuration
        self.store = store
        self.now = now
        self.gate = gate ?? OperationGate()
        self.environment = environment
        let stored = StoredState(store: store, configuration: configuration)
        automaticChecksEnabled = stored.automaticChecksEnabled
        lastCheck = stored.lastCheck
        latestVersion = stored.latestVersion
        lastNotifiedVersion = stored.lastNotifiedVersion
        sessionConfiguration = session?.configuration ?? Self.sessionConfiguration()
    }

    /// Request settings: no disk cache, no cookies. 30 s without data ends a request; a whole download may take an hour.
    /// 2026-11-20 (리뷰 P3-13): 전체 제한 10분은 500 MiB 기본 상한과 맞지 않았다(느린 회선에서 항상 실패).
    nonisolated static func sessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        return config
    }

    // MARK: - Stored values

    struct Keys {
        let automaticChecks, lastCheck, latestVersion, lastNotifiedVersion, lastLaunchedVersion, incompatibleUpdate: String
        /// A newer release was found without its ZIP: when that was. Asked again once an hour. (0.2.3 stored `true`, without the time.)
        let awaitingAsset: String
        /// The tag of the release installed last, exactly as published (`1.2.0` for version `1.2`).
        let installedTag: String
        init(_ prefix: String) {
            automaticChecks = prefix + "automaticChecks"
            lastCheck = prefix + "lastCheck"
            latestVersion = prefix + "latestVersion"
            lastNotifiedVersion = prefix + "lastNotifiedVersion"
            lastLaunchedVersion = prefix + "lastLaunchedVersion"
            incompatibleUpdate = prefix + "incompatibleUpdate"
            awaitingAsset = prefix + "awaitingAsset"
            installedTag = prefix + "installedTag"
        }
        var all: [String] {
            [automaticChecks, lastCheck, latestVersion, lastNotifiedVersion, lastLaunchedVersion, incompatibleUpdate, awaitingAsset, installedTag]
        }
    }

    /// The stored values this object also keeps in memory.
    private struct StoredState: Equatable {
        var automaticChecksEnabled: Bool
        var lastCheck: Date?
        var latestVersion: String?
        var lastNotifiedVersion: String?

        init(automaticChecksEnabled: Bool, lastCheck: Date?, latestVersion: String?, lastNotifiedVersion: String?) {
            self.automaticChecksEnabled = automaticChecksEnabled
            self.lastCheck = lastCheck
            self.latestVersion = latestVersion
            self.lastNotifiedVersion = lastNotifiedVersion
        }

        init(store: OnePercentStore, configuration: OnePercentConfiguration) {
            let keys = Keys(configuration.defaultsKeyPrefix)
            self.init(automaticChecksEnabled: store.object(forKey: keys.automaticChecks) as? Bool ?? configuration.automaticChecksByDefault,
                      lastCheck: store.object(forKey: keys.lastCheck) as? Date,
                      latestVersion: (store.object(forKey: keys.latestVersion) as? String)
                          .flatMap { configuration.versionScheme.isValid($0) ? $0 : nil },
                      lastNotifiedVersion: store.object(forKey: keys.lastNotifiedVersion) as? String)
        }
    }

    /// A version found unable to run on this Mac (#33), while it still applies here.
    /// Like every stored value it is trusted: same-user code could write one and hide that version on this Mac — but
    /// same-user code can also replace an app the user can write, so the store is not a security boundary
    /// (owner decision 2026-11-24, #50).
    private var incompatible: IncompatibleRecord? {
        IncompatibleRecord(stored: store.object(forKey: keys.incompatibleUpdate)).flatMap { $0.applies(to: environment.system) ? $0 : nil }
    }

    /// `version` is the version this Mac cannot run.
    private func isIncompatible(_ version: String) -> Bool {
        incompatible.map { configuration.versionScheme.isSame($0.version, version) } ?? false
    }

    /// A newer version is out, but not for this Mac — so "up to date" would be wrong, whatever ``lastError`` says by now.
    var newestVersionCannotRunHere: Bool {
        latestVersion.map { configuration.versionScheme.isNewer($0, than: effectiveInstalledVersion) && isIncompatible($0) } ?? false
    }

    /// Shows `error` for a request that was turned down before it started. The reason a newer version cannot run here is
    /// replaced by it, so the phase must stop saying "up to date" too — apps with their own screens read both.
    private func refuse(_ error: OnePercentError) {
        lastError = error
        if phase == .upToDate, newestVersionCannotRunHere { phase = .idle }
    }

    private var keys: Keys { Keys(configuration.defaultsKeyPrefix) }

    /// Every key OnePercent may write. Remove them when your app resets itself.
    public nonisolated static func storedKeys(configuration: OnePercentConfiguration) -> [String] {
        Keys(configuration.defaultsKeyPrefix).all
    }

    /// Prefix of the work folders in the temporary directory (followed by a UUID).
    var workPrefix: String { Self.workPrefix(configuration) }

    private nonisolated static func workPrefix(_ configuration: OnePercentConfiguration) -> String {
        "OnePercent-\(UpdateReplacement.fittingName(configuration.bundleIdentifier))-"
    }

    /// Removes what an interrupted update left behind — the hidden staging copy next to the app and the work folders in
    /// the temporary directory. Skips locked work directories. Only this user's items for this app (by name, ending in a UUID), never links.
    /// ``noteLaunch()`` already does this at launch for items older than ten minutes; call this from your app's own
    /// "remove the app" feature with `olderThan: 0`. Returns how many items were removed.
    /// 2026-11-20: PomoLight 의 삭제 기능이 앱을 휴지통으로 옮길 때 옆에 남은 숨은 사본까지 치우려고 공개했다.
    @discardableResult
    public nonisolated static func removeLeftovers(configuration: OnePercentConfiguration,
                                                   installedApp: URL = Bundle.main.bundleURL,
                                                   olderThan minimumAge: TimeInterval = 10 * 60) -> Int {
        UpdateReplacement.removeLeftovers(installedApp: installedApp,
                                          workPrefix: workPrefix(configuration),
                                          olderThan: minimumAge)
    }

    // MARK: - Versions

    /// The running app's public version (`CFBundleShortVersionString` plus the optional suffix key).
    public var currentVersion: String { environment.currentVersion(configuration) }

    /// The repository being checked: ``OnePercentConfiguration/testRepository`` in debug builds when the app set it, otherwise
    /// ``OnePercentConfiguration/repository``.
    var repository: String {
        #if DEBUG
        if let test = configuration.testRepository, OnePercentConfiguration.isValidRepository(test) { return test }
        #endif
        return configuration.repository
    }

    /// The configuration with ``repository`` filled in — what releases are matched against.
    private var effectiveConfiguration: OnePercentConfiguration {
        var effective = configuration
        effective.repository = repository
        return effective
    }

    /// The release page for a version (for "What's new" after an update).
    public func releasePageURL(forVersion version: String) -> URL? {
        // 2026-12-27 (#57): 태그가 `1.2.0`, 앱 버전이 `1.2` 면 버전으로 만든 주소는 없는 페이지였다 — 설치한 릴리스의 태그를 쓴다.
        let installed = store.object(forKey: keys.installedTag) as? String
        let tag = installed.flatMap { tag in
            ReleaseDecision.version(fromTag: tag, configuration: configuration)
                .flatMap { configuration.versionScheme.isSame($0, version) ? tag : nil }
        }
        return ReleaseDecision.releasePageURL(tag: tag ?? configuration.tagPrefix + version, configuration: effectiveConfiguration)
    }

    /// The installed version as far as updates are concerned: what this run put in place, or the running version.
    private var effectiveInstalledVersion: String { installedThisRun ?? currentVersion }

    /// After an update that did not reopen the app, what is on disk **now** counts: the user may have put the old app back.
    /// 2026-12-28 (#59): 기억한 새 버전만 봐서, 옛 앱을 되돌려 놓아도 앱을 다시 켤 때까지 "최신"이라고 했다.
    private func refreshInstalledRelease() {
        guard installedRelease != nil,
              let onDisk = UpdateDecision.installedApp(at: environment.runningBundleURL(), configuration: configuration,
                                                       alsoKnownAs: environment.currentIdentifier()),
              let build = onDisk.build else { return }
        installedRelease = configuration.versionScheme.isNewer(onDisk.version, than: currentVersion) ? (onDisk.version, build) : nil
    }

    /// The error to report when the version scheme cannot read the running version, or `nil` when it can.
    /// Nothing is newer than an unreadable version, so a check could only ever answer "up to date".
    /// 2026-11-22 (#6): noteLaunch() 만 이 오류를 냈고, 첫 확인이 오류를 지우고 "최신"으로 기록했다 — 둘이 같은 판단을 쓴다.
    private var unreadableRunningVersion: OnePercentError? {
        let current = currentVersion
        guard !configuration.versionScheme.isValid(current) else { return nil }
        // 2026-11-22 (#23): 접미어 키를 쓰면 그 키도 짚어 준다 — 깨진 값은 대개 그 키에 있다.
        let hint = configuration.versionSuffixInfoKey.map { " (CFBundleShortVersionString + Info.plist key \($0))" } ?? ""
        return .badConfiguration("the running version \"\(current)\"\(hint) is not a \(configuration.versionScheme.name) version")
    }

    private var storedLatestIsNewer: Bool {
        // 2026-11-24 (#33): 이 Mac 에서 열 수 없다고 확인된 버전이면 다시 켠 뒤에도 설치 버튼을 내지 않는다.
        latestVersion.map { configuration.versionScheme.isNewer($0, than: effectiveInstalledVersion) && !isIncompatible($0) } ?? false
    }

    public var presentation: UpdateStatusPresentation {
        .resolve(phase: phase, error: lastError, storedLatestIsNewer: storedLatestIsNewer, needsRecheck: needsRecheck)
    }

    // MARK: - Settings

    public func setAutomaticChecksEnabled(_ enabled: Bool) {
        guard !suspended else { return }
        automaticChecksEnabled = enabled
        store.set(enabled, forKey: keys.automaticChecks)
    }

    /// Takes over the switch as it is stored now. 2026-12-28 (#59): 같은 앱을 두 개 켜 두고 한쪽에서 끄면, 다른 쪽은 처음 읽은 값으로
    /// 계속 묻고 알렸다.
    private func refreshAutomaticChecks() {
        let stored = StoredState(store: store, configuration: configuration).automaticChecksEnabled
        if stored != automaticChecksEnabled { automaticChecksEnabled = stored }
    }

    /// Call once at launch. Records the running version, reports whether this launch follows an update, and removes
    /// leftovers of an interrupted update. Returns the new version when this launch follows an update.
    /// Calling it again in the same run returns the same answer without recording anything.
    @discardableResult
    public func noteLaunch() -> String? {
        guard !suspended else { return nil }
        guard !launchNoted else { return justUpdatedTo }
        launchNoted = true
        let current = currentVersion
        // 2026-11-20 (리뷰 P3-11): 실행 중인 버전을 규칙이 못 읽으면 어떤 릴리스도 새것이 아니다 — 조용히 넘기지 않고 알린다.
        if let problem = unreadableRunningVersion {
            lastError = problem
            return nil
        }
        let updated = UpdateDecision.justUpdatedVersion(current: current, lastLaunched: store.object(forKey: keys.lastLaunchedVersion) as? String,
                                                        configuration: configuration)
        store.set(current, forKey: keys.lastLaunchedVersion)
        justUpdatedTo = updated
        let installed = environment.runningBundleURL()
        let prefix = workPrefix
        let temporary = environment.temporaryDirectory
        Task.detached(priority: .utility) {
            let removed = UpdateReplacement.removeLeftovers(installedApp: installed, workPrefix: prefix, temporaryDirectory: temporary)
            if removed > 0 { onePercentLog.notice("removed \(removed) leftover update item(s)") }
        }
        return updated
    }

    // MARK: - Background checks

    /// Checks shortly after launch and then every hour whether a check is due (by ``OnePercentConfiguration/schedule``).
    /// An hourly tick instead of one long timer catches up within an hour after sleep or a failed attempt.
    /// Call ``stopAutomaticChecks()`` before you replace this updater with another one.
    public func startAutomaticChecks() {
        guard timer == nil, !suspended else { return }
        wasScheduled = true
        if case .every(let interval) = configuration.schedule, !interval.isFinite || interval <= 0 {
            onePercentLog.error("schedule .every(\(interval, privacy: .public)) is not a usable interval — see CheckSchedule.every")
        }
        firstCheck = Task { [weak self] in
            try? await Task.sleep(for: self?.environment.firstCheckDelay ?? .seconds(15))
            guard !Task.isCancelled else { return }
            await self?.checkNow(userInitiated: false)
        }
        let timer = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] timer in
            // 2026-12-28 (#59): 반복 타이머는 실행 루프가 붙들고 있어서, 업데이터가 사라져도 매시간 헛돌았다.
            guard self != nil else { timer.invalidate(); return }
            Task { @MainActor [weak self] in
                guard let self, self.timer != nil else { return }   // stopped between the tick and this task
                await self.checkNow(userInitiated: false)
            }
        }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Also ends an automatic check that is waiting for GitHub: nothing is recorded or announced after this.
    public func stopAutomaticChecks() {
        timer?.invalidate()
        timer = nil
        firstCheck?.cancel()
        firstCheck = nil
        wasScheduled = false
        if activeCheck?.isAutomatic == true { dropActiveCheck() }
    }

    /// Ends the check that is waiting for GitHub. Its answer no longer counts, and the next check can start at once.
    private func dropActiveCheck() {
        guard let check = activeCheck else { return }
        activeCheck = nil
        check.fetch.cancel()
        if phase == .checking { phase = check.restore }
    }

    /// Pauses all checking and writing — for example while your app removes its own data. A check in progress is cancelled.
    /// Returns `false` (and does nothing) while an install is starting or running.
    public func suspend() -> Bool {
        // 2026-11-20 (리뷰 P2-7): 설치를 시작한 직후(아직 phase 가 .available)에도 거절한다.
        guard !installing else { return false }
        switch phase { case .downloading, .verifying, .installing: return false; default: break }
        suspended = true
        timer?.invalidate()
        timer = nil
        firstCheck?.cancel()
        firstCheck = nil
        dropActiveCheck()
        return true
    }

    /// Ends a ``suspend()``. Does nothing when not suspended. When the stored values changed meanwhile (your app reset its
    /// data), OnePercent starts over from what is stored now.
    public func resume() {
        // 2026-11-20 (리뷰 P2-8): 짝 없는 resume 이 진행 중인 확인의 응답을 버려 .checking 에 멈췄다.
        guard suspended else { return }
        suspended = false
        reloadStoredState()
        if wasScheduled { startAutomaticChecks() }
    }

    /// 2026-12-27 (#57): 멈춘 동안 앱이 ``storedKeys(configuration:)`` 를 지워도 메모리의 값이 남아, 다시 켤 때까지 예전 설정·버전이 보였다.
    private func reloadStoredState() {
        let stored = StoredState(store: store, configuration: configuration)
        guard stored != StoredState(automaticChecksEnabled: automaticChecksEnabled, lastCheck: lastCheck, latestVersion: latestVersion,
                                    lastNotifiedVersion: lastNotifiedVersion) else { return }
        automaticChecksEnabled = stored.automaticChecksEnabled
        lastCheck = stored.lastCheck
        latestVersion = stored.latestVersion
        lastNotifiedVersion = stored.lastNotifiedVersion
        phase = .idle
        lastError = nil
        needsRecheck = false
    }

    // MARK: - Check

    /// Asks GitHub for the latest release and updates ``phase``.
    /// - Parameters:
    ///   - userInitiated: The user asked — ignore the switch and the schedule.
    ///   - showNotice: Call ``onUpdateAvailable`` for a found update. Pass `false` when the result is shown in place
    ///     (a settings screen); the version then also counts as announced so no popup repeats it later.
    public func checkNow(userInitiated: Bool = true, showNotice: Bool = true) async {
        await check(userInitiated: userInitiated, showNotice: showNotice)
    }

    /// ``checkNow(userInitiated:showNotice:)``. Returns whether this very check ran to its end — `false` when it was turned
    /// down, or dropped while it waited (``phase`` may then show what another check found).
    @discardableResult
    func check(userInitiated: Bool, showNotice: Bool) async -> Bool {
        guard activeCheck == nil, !busy, !suspended, !installing else { return false }
        // 2026-11-22 (#22): 앱의 다른 작업이 작업권을 쥐고 있을 때, 사용자가 누른 확인은 말없이 끝내지 않는다 —
        // 설치 버튼과 같은 "다른 작업 중"을 남긴다(예전엔 아무 표시 없이 돌아와 버튼이 고장 난 것처럼 보였다). 자동 확인은 조용히 넘어간다.
        if gate.operation != nil {
            if userInitiated { refuse(.busy) }
            return false
        }
        if !userInitiated { refreshAutomaticChecks() }
        guard UpdateDecision.shouldCheckNow(
            schedule: configuration.schedule, automaticChecksEnabled: automaticChecksEnabled,
            lastCheck: lastCheck, now: now(), forced: userInitiated,
            awaitingAsset: store.object(forKey: keys.awaitingAsset).map { $0 as? Date ?? .distantPast }) else { return false }
        guard configuration.problems.isEmpty else {
            refuse(.badConfiguration(configuration.problems.joined(separator: "; ")))
            return false
        }
        // 2026-11-22 (#6): 묻지 않는다. 물으면 "최신"으로 기록돼 오류가 사라지고, 한 달 일정이면 다음 달까지 조용했다.
        if let problem = unreadableRunningVersion {
            refuse(problem)
            return false
        }
        // 2026-12-27 (#57): 조회마다 번호를 둔다. 예전엔 `busy` 하나라서, 멈췄다 바로 재개하면 옛 응답이 올 때까지 새 확인이 말없이 무시됐다.
        let restore: Phase = if case .available = phase { phase } else { .idle }
        let fetch = Task { try await self.fetchLatestRelease() }
        let check = ActiveCheck(fetch: fetch, restore: restore, isAutomatic: !userInitiated)
        activeCheck = check
        phase = .checking
        lastError = nil
        let operationsBefore = gate.started
        let answer: Result<ReleaseInfo, Error>
        do {
            answer = .success(try await withTaskCancellationHandler { try await fetch.value } onCancel: { fetch.cancel() })
        } catch {
            answer = .failure(error)
        }
        // Dropped by suspend() or stopAutomaticChecks(): the answer counts for nothing, and a newer check may be waiting by now.
        guard activeCheck?.id == check.id else { return false }
        activeCheck = nil
        // 2026-12-27 (#57): 기다리는 동안 앱의 다른 작업(초기화 등)이 작업권을 잡았으면, 그 작업이 지운 값을 응답이 되살리지 않게 버린다.
        guard gate.started == operationsBefore else {
            phase = restore
            if userInitiated { lastError = .busy }
            return false
        }
        refreshInstalledRelease()
        do {
            let release = try answer.get()
            guard let releaseVersion = ReleaseDecision.version(fromTag: release.tag, configuration: configuration) else {
                // 2026-11-20 (리뷰 P3-11): 태그 꼴이 설정과 안 맞는 건 서버 고장이 아니라 설정 문제다.
                throw OnePercentError.badConfiguration("tag \"\(release.tag)\" is not a \(configuration.versionScheme.name) version "
                                                       + "with tag prefix \"\(configuration.tagPrefix)\"")
            }
            let installed = effectiveInstalledVersion
            if let update = ReleaseDecision.availableUpdate(currentVersion: installed, release: release, configuration: effectiveConfiguration) {
                recordSuccessfulCheck(latest: releaseVersion)
                // 2026-12-27 (#57): 같은 버전이라도 파일이 바뀌었으면(고친 ZIP 을 다시 올림) 예전 판정을 쓰지 않는다.
                if let record = incompatible, configuration.versionScheme.isSame(record.version, update.version), record.isAbout(update.asset) {
                    // 2026-11-24 (#33): 이 Mac 에서 열 수 없다고 이미 확인한 버전 — 다시 권하지도 알리지도 않고, 이유만 남긴다.
                    phase = .upToDate
                    lastError = record.error(on: environment.system)
                } else {
                    // 더 새 버전이 나왔거나 이 Mac 이 바뀌었다(macOS 업데이트) — 기록은 더 쓸모가 없다.
                    // 2026-11-24 (#50, 0.2.0 리뷰): 같은 버전이 이제 설치 가능해졌으면 "알림 완료" 기록도 지워 다시 알린다 —
                    // 처음 알렸을 땐 이 Mac 에서 열 수 없었다.
                    if let stale = IncompatibleRecord(stored: store.object(forKey: keys.incompatibleUpdate)),
                       configuration.versionScheme.isSame(stale.version, update.version),
                       lastNotifiedVersion.map({ configuration.versionScheme.isSame($0, update.version) }) ?? false {
                        lastNotifiedVersion = nil
                        store.removeObject(forKey: keys.lastNotifiedVersion)
                    }
                    store.removeObject(forKey: keys.incompatibleUpdate)
                    phase = .available(update)
                    onePercentLog.notice("update available: \(update.tag, privacy: .public) (installed \(installed, privacy: .public))")
                    announce(update, userInitiated: userInitiated, showNotice: showNotice)
                }
            } else if configuration.versionScheme.isNewer(releaseVersion, than: installed) {
                // 2026-11-20 (Fable 리뷰): 새 태그는 있는데 받을 파일이 아직 없다. 확인 시각을 남기면 다음 주기(최대 한 달)까지 다시 묻지 않으므로
                // 남기지 않는다 — 다음 정시 틱에 다시 확인한다.
                // 2026-11-20 (PR #1 리뷰 P2-4): 최신 번호로도 저장하지 않는다. 저장하면 설치할 수 없는 버전의 설치 버튼이 재실행 뒤에도 남았다.
                // 2026-12-27 (#57): 이번 달에 이미 확인했어도 다음 정시에 다시 묻도록 표시를 남긴다. 알고 있던 바로 그 버전의 파일이
                // 내려갔으면 후보도 거둔다.
                // 2026-12-28 (#59): 번호만 남은 후보(다시 켠 뒤, 또는 파일이 달라진 것)도 거둔다. GitHub 는 최신 태그만 알려 주므로 그
                // 버전을 받을 길이 없는데, 누를 때마다 같은 오류만 내는 설치 버튼이 남았다. 이번 실행에서 찾아 파일 주소를 아는 후보는 둔다.
                store.set(now(), forKey: keys.awaitingAsset)
                phase = restore
                let fileIsKnown = if case .available = restore { !needsRecheck } else { false }
                if let latestVersion, configuration.versionScheme.isSame(latestVersion, releaseVersion) || (storedLatestIsNewer && !fileIsKnown) {
                    self.latestVersion = nil
                    store.removeObject(forKey: keys.latestVersion)
                    needsRecheck = false
                    phase = .idle
                }
                lastError = .assetNotReady(releaseVersion)
            } else {
                recordSuccessfulCheck(latest: releaseVersion)
                phase = .upToDate
            }
        } catch {
            phase = restore
            lastError = Self.describe(error)
            onePercentLog.error("check failed: \(self.lastError?.code ?? "?", privacy: .public)")
        }
        return true
    }

    private func recordSuccessfulCheck(latest: String) {
        let checkedAt = now()
        lastCheck = checkedAt
        store.set(checkedAt, forKey: keys.lastCheck)
        latestVersion = latest
        store.set(latest, forKey: keys.latestVersion)
        store.removeObject(forKey: keys.awaitingAsset)
        needsRecheck = false
    }

    private func announce(_ update: AvailableUpdate, userInitiated: Bool, showNotice: Bool) {
        let alreadyNotified = lastNotifiedVersion.map { configuration.versionScheme.isSame($0, update.version) } ?? false
        if !userInitiated { refreshAutomaticChecks() }
        if !showNotice {
            markNotified(update.version)
        } else if (userInitiated || automaticChecksEnabled), (userInitiated || !alreadyNotified), let onUpdateAvailable {
            // 조회 중에 스위치를 끈 경우에도 응답 시점의 설정을 지킨다. 알림 창이 연결되지 않았으면 알렸다고 기록하지 않는다.
            markNotified(update.version)
            onUpdateAvailable(update)
        }
    }

    private func markNotified(_ version: String) {
        lastNotifiedVersion = version
        store.set(version, forKey: keys.lastNotifiedVersion)
    }

    private func fetchLatestRelease() async throws -> ReleaseInfo {
        try await GitHubReleases.latest(repository: repository, configuration: configuration, session: sessionConfiguration,
                                        userAgent: userAgent)
    }

    /// `configuration.userAgent`, or `<appName>/<installed version>`.
    private var userAgent: String { configuration.userAgent ?? "\(configuration.appName)/\(currentVersion)" }

    /// The request OnePercent sends to `url` (see ``GitHubReleases/request(for:userAgent:)``).
    func request(for url: URL) -> URLRequest { GitHubReleases.request(for: url, userAgent: userAgent) }

    // MARK: - Install

    /// Downloads, verifies and installs the available update, then reopens the app.
    /// After a relaunch only the stored latest version is known (``UpdateStatusPresentation/installRechecksFirst``);
    /// this then asks GitHub again first and continues if the same version is still there. If a different version is out by
    /// now, it is only shown — installing it takes another call.
    /// On failure the update stays available and ``lastError`` says why. If even restoring the old app failed, the error
    /// names the backup and where it belongs.
    public func installAvailableUpdate() async {
        // 2026-11-20 (리뷰 P1-2): 다시 켠 뒤 보이는 설치 버튼이 아무 일도 하지 않았다. 여기서 스스로 다시 확인한다.
        if let shown = versionToRecheck, activeCheck == nil, !busy, !suspended, !installing {
            // 2026-12-28 (#59): 앱이 suspend() 로 버린 확인이면 여기서 끝난다 — 그 뒤 다른 확인이 찾은 결과로 설치를 이어 가지 않는다.
            guard await check(userInitiated: true, showNotice: false) else { return }
            // 2026-12-27 (#57): 사용자가 누른 버튼은 화면에 보이던 버전의 것이다 — 그새 다른 버전이 나왔으면 보여 주기만 한다.
            guard case .available(let found) = phase, !needsRecheck, configuration.versionScheme.isSame(found.version, shown) else { return }
        }
        guard case .available(let update) = phase, !busy, !suspended, !installing else { return }
        // 2026-11-20 (리뷰 P2-7): 맨 처음부터 "설치 중"으로 표시해, 시작 직후의 suspend() 를 거절한다.
        installing = true
        defer { installing = false }
        if let reason = installGuard?() { lastError = .blocked(reason); return }
        guard configuration.problems.isEmpty else {
            refuse(.badConfiguration(configuration.problems.joined(separator: "; ")))
            return
        }
        guard let token = gate.begin("OnePercent.update") else { lastError = .busy; return }
        busy = true
        defer { busy = false; gate.finish(token) }
        lastError = nil
        let task = Task { await self.performInstall(update) }
        installTask = task
        await task.value
        installTask = nil
    }

    /// The version on the install button when GitHub must be asked again before installing it, otherwise `nil`.
    private var versionToRecheck: String? {
        switch phase {
        case .idle where storedLatestIsNewer: latestVersion
        case .available(let update) where needsRecheck: update.version
        default: nil
        }
    }

    /// Stops a download or verification in progress. Once replacing has begun it cannot be cancelled.
    public func cancel() {
        switch phase {
        case .downloading, .verifying: installTask?.cancel()
        default: break
        }
    }

    private var signatureRequirement: String {
        UpdateDecision.codeRequirement(bundleIdentifier: configuration.bundleIdentifier, team: configuration.teamIdentifier)
    }

    private var installRequirement: String { UpdateDecision.installRequirement(signatureRequirement) }

    /// Retry a temporary launch failure once, never a cancellation or policy refusal.
    /// Another process may have replaced the app in the meantime. Recheck before retrying.
    static func openWithRecovery(_ url: URL, requirement: String,
                                 open: @MainActor (URL) async throws -> Void) async throws {
        do { try await open(url) } catch {
            let problem = error as NSError
            guard problem.domain == NSPOSIXErrorDomain,
                  [EAGAIN, EBUSY, ETXTBSY].contains(Int32(clamping: problem.code)) else { throw error }
            try await Task.sleep(for: .milliseconds(500))
            let valid = await Task.detached(priority: .userInitiated) {
                BundleTrust.satisfies(url, requirement: requirement)
            }.value
            guard valid else { throw error }
            try Task.checkCancellation()
            try await open(url)
        }
    }

    private func performInstall(_ update: AvailableUpdate) async {
        let running = environment.runningBundleURL()
        let readOnly = (try? running.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        let target: URL
        switch UpdateDecision.installTarget(runningBundlePath: running.path, configuration: configuration, isReadOnlyVolume: readOnly,
                                            applicationsDirectory: environment.applicationsDirectory) {
        case .failure(let error):
            lastError = error
            return
        case .success(let path):
            target = URL(fileURLWithPath: path)
        }
        // 2026-11-20 오너 결정(A): 관리자 경로가 꺼져 있으면 내려받기 전에 알린다(받아 놓고 못 쓰지 않게).
        let needsAdministrator = environment.strategy(target) == .adminPrompt
        if needsAdministrator, !configuration.allowsAdministratorInstall {
            lastError = .administratorInstallDisabled
            return
        }
        // 2026-12-27 (#57): 받은 뒤에 어차피 거부될 두 경우도 내려받기 전에 알린다 — 실행 중인 앱의 빌드 번호를 못 읽을 때,
        // 그리고 같은 앱의 다른 실행이 이미 이 버전 이상을 깔아 놓았을 때.
        if configuration.requireBuildIncrease, !(environment.currentBuild().map(UpdateDecision.buildScheme.isValid) ?? false) {
            lastError = .verificationFailed([.buildUnreadable])
            return
        }
        if alreadyReplaced(at: target, by: update) {
            phase = .idle
            lastError = .verificationFailed([.versionNotHigher])
            return
        }
        // 2026-12-28 (#59): 디버그 빌드의 자기 ID 는 실행 중인 앱에서 얻는다. 디스크의 그 자리에서 읽었더니, 설치를 누르기 전에 같은 자리에
        // 들어온 다른 앱의 ID 가 "이 앱의 ID"가 되어 그 앱을 덮어썼다(실측: 실행 중인 앱은 자리를 빼앗겨도 자기 경로와 ID 를 그대로 답한다).
        // 관리자 스크립트는 설정의 번들 ID 만 받는다.
        let ownIdentifier = needsAdministrator ? nil : environment.currentIdentifier()
        guard UpdateDecision.installedApp(at: target, configuration: configuration, alsoKnownAs: ownIdentifier) != nil else {
            lastError = UpdateDecision.notThisApp
            return
        }
        let workDir = environment.temporaryDirectory.appendingPathComponent(workPrefix + UUID().uuidString, isDirectory: true)
        let previousTag = store.object(forKey: keys.installedTag) as? String
        var recovery: LaunchRecovery?
        var placedBuild: String?
        var failure: Error?
        do { (placedBuild, recovery) = try await place(update, at: target, ownIdentifier: ownIdentifier, workDir: workDir) } catch { failure = error }
        if placedBuild != nil { rememberTag(of: update, at: target) }
        // 재실행은 앱을 끝내므로 그 전에 지운다(2026-11-07 하늘키보드 #176 F-7).
        // 2026-12-27 (#57): 큰 앱(파일 5만 개)은 지우는 데 3.7초가 걸렸다 — 메인 액터 밖에서 지우고 기다린다.
        await Task.detached(priority: .userInitiated) { try? FileManager.default.removeItem(at: workDir) }.value
        if placedBuild != nil {
            willRelaunch?()
            do {
                try await Self.openWithRecovery(target, requirement: installRequirement, open: environment.relaunch)
            } catch let error as OnePercentError {
                failure = error
            } catch {
                failure = OnePercentError.relaunchFailed(error.localizedDescription)
                if let recovery, LaunchRecovery.shouldRestore(error) {
                    let requirement = installRequirement
                    let restored = await Task.detached(priority: .userInitiated) {
                        recovery.restore(at: target, requirement: requirement)
                    }.value
                    if restored {
                        placedBuild = nil
                        failure = OnePercentError.placeFailedRestored
                        if store.object(forKey: keys.installedTag) as? String == update.tag {
                            if let previousTag { store.set(previousTag, forKey: keys.installedTag) }
                            else { store.removeObject(forKey: keys.installedTag) }
                        }
                        needsRecheck = true
                    }
                }
            }
            if let recovery {
                await Task.detached(priority: .userInitiated) { recovery.discard() }.value
            }
            if failure == nil { do { try environment.finishRelaunch() } catch { failure = error } }
        }
        guard let failure else { return }
        let described = Self.describe(failure)
        if let placedBuild {
            // 2026-11-20 (리뷰 P2-5): 새 앱은 이미 제자리에 있다(다시 열지 못했거나, 앱이 종료를 거부했다).
            // 같은 버전을 또 설치하라고 권하지 않도록 이 실행에서 설치한 버전을 기억한다.
            installedRelease = (update.version, placedBuild)
            phase = .idle
        } else if let record = IncompatibleRecord(error: described, system: environment.system, asset: update.asset) {
            // 2026-11-24 (#33): 이 Mac 에서 열리지 않는 버전 — 설치 버튼을 거두고, 다음 확인들이 다시 권하지 않게 기억한다.
            store.set(record.stored, forKey: keys.incompatibleUpdate)
            phase = .upToDate
        } else if alreadyReplaced(at: target, by: update) {
            phase = .idle
        } else {
            phase = .available(update)
            if Self.meansTheFileChanged(described) { needsRecheck = true }
        }
        lastError = described
        onePercentLog.error("install failed: \(described.code, privacy: .public)")
    }

    /// Stores the tag of the release just put in place — unless another running copy has already put a newer one there.
    /// 2026-12-28 (#59): 작업 폴더를 지운 뒤에(큰 앱은 몇 초) 적었더니, 그 사이 다른 실행이 깐 더 새 버전의 태그를 옛 태그로 덮었다.
    private func rememberTag(of update: AvailableUpdate, at target: URL) {
        let onDisk = UpdateDecision.installedApp(at: target, configuration: configuration)
        if let onDisk, configuration.versionScheme.isNewer(onDisk.version, than: update.version) { return }
        store.set(update.tag, forKey: keys.installedTag)
    }

    /// Downloads, verifies and puts `update` in place of `target`. Returns the installed build and any short-lived recovery copy.
    /// `ownIdentifier`: the running app's bundle ID, which may differ from the configured one (a debug build).
    private func place(_ update: AvailableUpdate, at target: URL, ownIdentifier: String?, workDir: URL) async throws -> (String, LaunchRecovery?) {
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let workLock = try UpdateReplacement.lockDirectory(workDir)
        defer { try? workLock.close() }
        lastReportedFraction = -1
        phase = .downloading(fraction: nil)
        let zip = workDir.appendingPathComponent("update.zip")
        try await download(update.asset, to: zip)
        try Task.checkCancellation()

        phase = .verifying
        var input = UpdateVerifier.Input(zip: zip, workDir: workDir, configuration: configuration,
                                         currentVersion: effectiveInstalledVersion,
                                         currentBuild: installedRelease?.build ?? environment.currentBuild(),
                                         releaseVersion: update.version)
        input.system = environment.system
        let checks = environment.checks
        // 2026-11-20 (리뷰 P2-3): detached 작업은 부모의 취소를 물려받지 않는다 — 취소를 직접 넘긴다.
        // 검증 쪽은 풀기 감시 루프, 바깥 도구를 기다리는 동안, 검사 사이에서 취소를 본다.
        let verification = Task.detached(priority: .userInitiated) { try UpdateVerifier.extractAndVerify(input, checks: checks) }
        let verified = try await withTaskCancellationHandler { try await verification.value } onCancel: { verification.cancel() }
        try Task.checkCancellation()
        onePercentLog.notice("update \(update.tag, privacy: .public) verified")
        // 내려받는 동안 앱 상태가 바뀌었을 수 있다(예: 타이머 시작). 바꾸기 직전에 한 번 더 묻는다.
        if let reason = installGuard?() { throw OnePercentError.blocked(reason) }
        // 2026-12-27 (#57): 묻는 동안(앱이 창을 띄울 수 있다) 누른 취소도 지킨다.
        try Task.checkCancellation()

        phase = .installing
        let configuration = configuration
        // Recheck notarization on the actual staged copy, including after the administrator prompt.
        let requirement = installRequirement
        var recovery: LaunchRecovery?
        switch environment.strategy(target) {
        case .adminPrompt where !configuration.allowsAdministratorInstall:
            throw OnePercentError.administratorInstallDisabled
        case .userAtomic:
            let verifyCopy = environment.verifyCopy
            recovery = try await Task.detached(priority: .userInitiated) {
                try UpdateReplacement.replaceAtomically(destination: target, with: verified, requirement: requirement,
                                                        retainPrevious: true, verifyCopy: verifyCopy,
                                                        beforeSwap: {
                    try UpdateDecision.requireNewer(than: $0, alsoKnownAs: ownIdentifier, version: verified.publicVersion,
                                                    build: verified.identity.build, configuration: configuration)
                })
            }.value
        case .adminPrompt:
            let compared = try UpdateDecision.requireNewer(than: target, version: verified.publicVersion, build: verified.identity.build,
                                                           configuration: configuration)
            let token = UUID().uuidString
            var script = AdminReplacementScript(
                source: verified.app, destination: target,
                staging: AdminReplacementScript.privateStaging(bundleID: configuration.bundleIdentifier, token: token),
                backup: target.deletingLastPathComponent()
                    .appendingPathComponent(".\(UpdateReplacement.fittingName(target.lastPathComponent)).old-\(token)"),
                identity: verified.identity, requirement: signatureRequirement)
            script.installedValues = compared.values
            if let notice = try environment.adminReplace(script), !notice.isEmpty {
                onePercentLog.notice("administrator replacement: \(notice, privacy: .private)")
            }
        }
        onePercentLog.notice("update \(update.tag, privacy: .public) installed — reopening")
        return (verified.identity.build, recovery)
    }

    /// The app on disk is `update` or newer already — another running copy of this app put it there. Then this copy only has
    /// to be reopened, so what is on disk counts as installed (``installedThisRun``).
    private func alreadyReplaced(at target: URL, by update: AvailableUpdate) -> Bool {
        let scheme = configuration.versionScheme
        guard let onDisk = UpdateDecision.installedApp(at: target, configuration: configuration), let build = onDisk.build,
              scheme.isNewer(onDisk.version, than: effectiveInstalledVersion) else { return false }
        installedRelease = (onDisk.version, build)
        return !scheme.isNewer(update.version, than: onDisk.version)
    }

    /// Trying the same file again cannot help: it is gone, or it is not the one GitHub described when the update was found.
    /// 2026-12-27 (#57): 같은 태그의 ZIP 을 바꿔 올리면, 예전 크기·지문으로 같은 실패를 되풀이했다.
    private static func meansTheFileChanged(_ error: OnePercentError) -> Bool {
        switch error {
        case .sizeMismatch, .digestMismatch, .badSize, .responseTooLarge, .archiveRejected, .extractFailed, .verificationFailed: true
        case .httpStatus(let status): status == 404 || status == 410
        default: false
        }
    }

    private func download(_ asset: ReleaseAsset, to destination: URL) async throws {
        // 2026-11-20 (리뷰 P3-14): 1% 걸러내기를 전송 쪽에서 해 청크마다 메인 액터 작업을 만들지 않는다.
        // Content-Length 가 없으면 API 의 자산 크기를 쓴다.
        let throttle = ProgressThrottle(fallbackTotal: asset.size > 0 ? Int64(asset.size) : nil)
        let id = UUID()
        currentDownload = id
        let progress: UpdateTransport.Progress = { [weak self] received, expected in
            guard let fraction = throttle.next(received: received, expected: expected) else { return }
            Task { @MainActor [weak self] in self?.reportProgress(fraction, of: id) }
        }
        try await GitHubReleases.download(asset, to: destination, configuration: configuration, session: sessionConfiguration,
                                          userAgent: userAgent, progress: progress)
    }

    /// `download` tells a late report of a cancelled download from the current one.
    private func reportProgress(_ fraction: Double, of download: UUID) {
        guard case .downloading = phase, currentDownload == download else { return }
        let clamped = min(max(fraction, 0), 1)
        guard clamped > lastReportedFraction else { return }
        lastReportedFraction = clamped
        phase = .downloading(fraction: clamped)
    }

    nonisolated static func describe(_ error: Error) -> OnePercentError {
        if let error = error as? OnePercentError { return error }
        if error is CancellationError { return .cancelled }
        if let error = error as? URLError { return error.code == .cancelled ? .cancelled : .network(error.localizedDescription) }
        // 2026-11-20 (리뷰 P3-12): 디스크 가득 참·폴더 만들기 실패 같은 파일 오류를 "네트워크 오류"로 부르지 않는다.
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSPOSIXErrorDomain { return .fileSystem(nsError.localizedDescription) }
        return .network(error.localizedDescription)
    }
}

/// Forwards download progress only when it moved by at least 1 %. Thread-safe; called on the transfer queue.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Double = -1
    private let fallbackTotal: Int64?

    init(fallbackTotal: Int64?) { self.fallbackTotal = fallbackTotal }

    func next(received: Int64, expected: Int64?) -> Double? {
        guard let total = expected ?? fallbackTotal, total > 0 else { return nil }
        let fraction = min(Double(received) / Double(total), 1)
        return lock.withLock {
            guard fraction - last >= 0.01 || (fraction == 1 && last < 1) else { return nil }
            last = fraction
            return fraction
        }
    }
}

// MARK: - Environment (swapped in tests)

extension OnePercentUpdater {
    struct Environment {
        var currentVersion: @MainActor (OnePercentConfiguration) -> String
        var currentBuild: @MainActor () -> String?
        /// The running app's own bundle ID, read from memory — not from whatever is at its path now.
        var currentIdentifier: @MainActor () -> String?
        var runningBundleURL: @MainActor () -> URL
        var applicationsDirectory: String
        var temporaryDirectory: URL
        var checks: BundleChecks
        var strategy: @MainActor (URL) -> UpdateDecision.ReplaceStrategy
        var verifyCopy: (@Sendable (URL, VerifiedIdentity) -> Bool)?
        var adminReplace: @MainActor (AdminReplacementScript) throws -> String?
        var relaunch: @MainActor (URL) async throws -> Void
        var finishRelaunch: @MainActor () throws -> Void = {}
        /// The wait before the first background check after ``OnePercentUpdater/startAutomaticChecks()``.
        var firstCheckDelay: Duration = .seconds(15)
        /// This Mac, for the "can the new version run here" check (#33).
        var system: SystemProfile = .current

        static var live: Environment {
            Environment(
                currentVersion: { UpdateDecision.runningVersion(info: Bundle.main.infoDictionary, configuration: $0) },
                currentBuild: { Bundle.main.infoDictionary?["CFBundleVersion"] as? String },
                currentIdentifier: { Bundle.main.bundleIdentifier },
                runningBundleURL: { Bundle.main.bundleURL },
                applicationsDirectory: "/Applications",
                temporaryDirectory: FileManager.default.temporaryDirectory,
                checks: .live,
                strategy: { UpdateReplacement.strategy(for: $0) },
                verifyCopy: nil,
                adminReplace: { script in
                    // NSAppleScript 의 관리자 인증 창은 메인 스레드에서 띄운다. 인증 뒤 복사·서명 확인 동안 메인 스레드가 멈춘다
                    // (Fable 리뷰 — 알려진 한계. 하늘키보드도 같다).
                    var errorInfo: NSDictionary?
                    guard let appleScript = NSAppleScript(source: script.appleScriptSource) else {
                        throw OnePercentError.replaceFailed("AppleScript")
                    }
                    let result = appleScript.executeAndReturnError(&errorInfo)
                    if let errorInfo {
                        let number = errorInfo[NSAppleScript.errorNumber] as? Int ?? 1
                        let message = errorInfo[NSAppleScript.errorMessage] as? String ?? ""
                        if number == -128 { throw OnePercentError.cancelled }   // 사용자가 인증 창에서 취소
                        throw script.error(status: number, message: message)
                    }
                    return result.stringValue
                },
                relaunch: { url in
                    // 하늘키보드와 같은 방식: 바뀐 번들을 새 인스턴스로 열고, 열렸을 때만 지금 앱을 끝낸다(설명 없이 사라지지 않게).
                    let config = NSWorkspace.OpenConfiguration()
                    config.createsNewApplicationInstance = true
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        }
                    }
                },
                finishRelaunch: {
                    NSApp.terminate(nil)
                    // 2026-11-20 (리뷰 P2-5b): terminate 가 돌아왔다 = 앱이 종료를 거부했다. 새 앱은 이미 떠 있다.
                    throw OnePercentError.quitCancelled
                })
        }
    }
}
