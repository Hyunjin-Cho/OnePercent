import Foundation
import Testing
@testable import OnePercent

// 2026-12-28 (#59): 0.2.3 코드 리뷰에서 나온 문제들의 회귀 시험. 번호는 리뷰의 지적 번호.
// 고치기 전 코드(0.2.3)에서 실패하는 것을 확인했다 — `aDroppedCheckNeverInstalls`(17)만 빼고.

/// Does something once, the next time it is asked after `arm`.
final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    func arm(_ action: @escaping () -> Void) { lock.withLock { self.action = action } }
    func fire() {
        let pending = lock.withLock { () -> (() -> Void)? in defer { action = nil }; return action }
        pending?()
    }
}

@Suite struct Review023Tests {
    /// 6: only the unpacking itself counts, not the wait and the measuring after it.
    @Test func theTimeLimitIsAboutUnpacking() throws {
        let root = try Fixture.temporaryRoot("finished-in-time")
        defer { try? FileManager.default.removeItem(at: root) }
        let limits = ArchiveLimits(entries: 100, bytes: 1 << 20, seconds: 0.4)
        try UpdateVerifier.extractGuarded(zip: root, into: root, limits: limits, log: root.appendingPathComponent("log"),
                                          tool: "/bin/sleep", arguments: ["0.05"], interval: 1)
    }

    /// 7: no ZIP entry may have a backslash, so no app with one in its name could ever be updated.
    @Test func namesTheArchiveCheckRefusesAreReported() {
        var config = Fixture.configuration()
        config.assetName = { "App_\($0).zip" }
        for name in ["My\\App", "My\\\u{301}App", "My/\u{301}App", "My\r\nApp"] {
            config.appName = name
            #expect(config.problems.contains { $0.contains("plain file name") }, "\(name.debugDescription)")
        }
        config.appName = "닦아 (Beta)"
        #expect(config.problems.isEmpty)
    }

    /// 4: the ZIP is fine; the app's own list of hosts is not.
    @Test func aBlockedHostIsNamed() throws {
        var config = Fixture.configuration()
        config.allowedHosts = ["api.github.com"]
        let asset = ReleaseAsset(name: "TestApp_1.1.zip", downloadURL: URL(string: "https://github.com\(ReleaseJSON.assetPath("1.1"))")!, size: 10)
        let release = ReleaseInfo(tag: "1.1", assets: [asset], pageURL: nil, notes: nil)
        #expect(ReleaseDecision.selectAsset(in: release, configuration: config) == nil)
        let reason = OnePercentReleaseCheck.missingAssetReason(release, configuration: config)
        #expect(reason.contains("allowedHosts") && !reason.contains("is not served from"), "\(reason)")
    }

    @Test func theReleaseCheckKnowsTheHostsAppsNeed() throws {
        let root = try Fixture.temporaryRoot("hosts")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try Fixture.makeApp(root.appendingPathComponent("src/TestApp.app"), version: "1.1", build: "2", extraInfo: ["LSMinimumSystemVersion": "14.0"])
        let zip = root.appendingPathComponent("TestApp_1.1.zip")
        #expect(Fixture.zip(app, to: zip))
        func report(_ hosts: Set<String>) -> OnePercentReleaseCheck.Report {
            var config = Fixture.configuration()
            config.allowedHosts = hosts
            return OnePercentReleaseCheck.check(zip: zip, tag: "1.1", configuration: config, checkSignature: false)
        }
        #expect(report(OnePercentConfiguration.githubHosts).problems.isEmpty && report(OnePercentConfiguration.githubHosts).warnings.isEmpty)
        #expect(report(["api.github.com", "*.githubusercontent.com"]).problems.count == 1)
        #expect(report(["github.com", "*.githubusercontent.com"]).problems.contains { $0.contains("api.github.com") })
        #expect(report(["api.github.com", "github.com"]).warnings.contains { $0.contains("redirectBlocked") })
    }

    /// 8: Info.plist says 14.0, the executable needs more.
    @Test func theReleaseCheckNamesWhatTheAppReallyNeeds() throws {
        let root = try Fixture.temporaryRoot("really-needs")
        defer { try? FileManager.default.removeItem(at: root) }
        let arm = FakeExecutable.arm, intel = FakeExecutable.intel
        func report(_ name: String, _ bytes: [UInt8]?, declared: String?) throws -> OnePercentReleaseCheck.Report {
            var info: [String: Any] = ["CFBundleExecutable": Fixture.appName]
            info["LSMinimumSystemVersion"] = declared
            let app = try Fixture.makeApp(root.appendingPathComponent("\(name)/TestApp.app"), version: "1.1", build: "2", extraInfo: info)
            if let bytes { try Data(bytes).write(to: app.appendingPathComponent("Contents/MacOS/\(Fixture.appName)")) }
            let zip = root.appendingPathComponent("\(name)/TestApp_1.1.zip")
            #expect(Fixture.zip(app, to: zip))
            return OnePercentReleaseCheck.check(zip: zip, tag: "1.1", configuration: Fixture.configuration(), checkSignature: false)
        }
        let one = try report("one", FakeExecutable.part(arm, minimum: (15, 0, 0)), declared: "14.0")
        #expect(one.minimumSystemVersion == "14.0" && one.requiredSystemVersions == ["arm64": "15.0"], "\(one.requiredSystemVersions)")
        let both = FakeExecutable.universal([(intel, FakeExecutable.part(intel, minimum: (13, 0, 0))), (arm, FakeExecutable.part(arm, minimum: (15, 0, 0)))])
        #expect(try report("two", both, declared: nil).requiredSystemVersions == ["arm64": "15.0", "x86_64": "13.0"])
        #expect(try report("none", nil, declared: "14.0").requiredSystemVersions.isEmpty, "unreadable: nothing is claimed")
    }

    /// 18: `Bundle` gives no processors for a 64-bit universal header, and macOS opens no app that has one — whatever is in it.
    @Test func anExecutableMacOSNeverOpensIsRefused() throws {
        let root = try Fixture.temporaryRoot("fat64")
        defer { try? FileManager.default.removeItem(at: root) }
        let arm = FakeExecutable.arm, intel = FakeExecutable.intel
        let parts = [(intel, FakeExecutable.part(intel, minimum: (13, 0, 0))), (arm, FakeExecutable.part(arm, minimum: (13, 0, 0)))]
        func app(_ name: String, _ bytes: [UInt8]) throws -> URL {
            let app = try Fixture.makeApp(root.appendingPathComponent("\(name)/TestApp.app"), version: "1.1", build: "2",
                                          extraInfo: ["CFBundleExecutable": Fixture.appName, "LSMinimumSystemVersion": "13.0"])
            try Data(bytes).write(to: app.appendingPathComponent("Contents/MacOS/\(Fixture.appName)"))
            return app
        }
        func problems(_ app: URL) -> [String] {
            let zip = app.deletingLastPathComponent().appendingPathComponent("TestApp_1.1.zip")
            #expect(Fixture.zip(app, to: zip))
            return OnePercentReleaseCheck.check(zip: zip, tag: "1.1", configuration: Fixture.configuration(), checkSignature: false).problems
        }
        let wide = try app("wide", FakeExecutable.wide(parts)), ordinary = try app("ordinary", FakeExecutable.universal(parts))
        let script = try app("script", Array("#!/bin/sh".utf8))
        #expect(Bundle(url: wide)?.executableArchitectures == nil, "premise: Bundle says nothing")
        #expect(Compatibility.problem(info: nil, app: wide, version: "1.1", system: .current) == .unsupportedProcessor(version: "1.1"))
        #expect(problems(wide).contains { $0.contains("64-bit universal header") })
        for fine in [ordinary, script] {
            #expect(Compatibility.problem(info: nil, app: fine, version: "1.1", system: .current) == nil && problems(fine).isEmpty, "\(fine.path)")
        }
    }

    /// 5: a tool that never finished says nothing about the app.
    @Test func aToolThatDidNotFinishIsNotAVerdict() throws {
        #expect(try ProcessRunner.accepts("/usr/bin/true", []))
        #expect(try ProcessRunner.accepts("/usr/bin/false", []) == false)
        func failure(_ body: () throws -> Bool) -> OnePercentError? { do { _ = try body(); return nil } catch { return error as? OnePercentError } }
        let slow = failure { try ProcessRunner.accepts("/bin/sleep", ["20"], timeLimit: 0.2) }
        #expect(slow?.code == "replaceFailed" && "\(String(describing: slow))".contains("sleep did not finish"), "\(String(describing: slow))")
        #expect(failure { try ProcessRunner.accepts("/nonexistent/codesign", []) }?.code == "replaceFailed")
        #expect(failure { try ProcessRunner.accepts("/bin/sh", ["-c", "kill -9 $$"]) }?.code == "replaceFailed", "killed by something else")
    }

    /// 5: what is already known to be wrong is said, even when a later check has no result.
    @Test func aMissingResultDoesNotHideAFailure() throws {
        let root = try Fixture.temporaryRoot("hidden-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try Fixture.makeApp(root.appendingPathComponent("src/TestApp.app"), version: "1.1", build: "2")
        let zip = root.appendingPathComponent("TestApp_1.1.zip")
        #expect(Fixture.zip(app, to: zip))
        func verify(_ name: String, signed: Bool, _ answer: @escaping @Sendable () throws -> Bool) -> (any Error)? {
            let work = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            var input = UpdateVerifier.Input(zip: zip, workDir: work, configuration: Fixture.configuration(), currentVersion: "1.0", currentBuild: "1", releaseVersion: "1.1")
            input.system = nil
            let checks = BundleChecks(signedByTeam: { _, _ in signed }, codesignValid: { _, _ in try answer() }, notarizationAccepted: { _ in true })
            do { _ = try UpdateVerifier.extractAndVerify(input, checks: checks); return nil } catch { return error }
        }
        let noResult = OnePercentError.replaceFailed("codesign did not finish")
        #expect(verify("bad", signed: false) { throw noResult } as? OnePercentError == .verificationFailed([.notSignedByTeam]))
        #expect(verify("good", signed: true) { throw noResult } as? OnePercentError == noResult)
        #expect(verify("cancelled", signed: false) { throw CancellationError() } is CancellationError)
    }

    /// 2: only an app the script had checked is called a backup, and only a place where it really is.
    @Test func exitCodesNameOnlyWhatWasChecked() {
        let backup = "/Applications/.TestApp.app.old-1"
        let script = AdminReplacementScript(source: URL(fileURLWithPath: "/tmp/a.app"), destination: URL(fileURLWithPath: "/Applications/TestApp.app"),
                                            staging: URL(fileURLWithPath: "/private/tmp/s"), backup: URL(fileURLWithPath: backup),
                                            identity: VerifiedIdentity(bundleID: Fixture.bundleID, version: "1.1", build: "2"), requirement: "")
        guard case .replaceFailed(let moved) = script.error(status: 81, message: "x") else { Issue.record("81"); return }
        #expect(moved.contains(backup) && moved.contains("has not been checked"), "\(moved)")
        guard case .replaceFailed(let stuck) = script.error(status: 84, message: "x") else { Issue.record("84"); return }
        #expect(stuck.contains(script.stagedApp.path) && !stuck.contains(backup) && stuck.contains("a few days"), "\(stuck)")
    }

    /// 14: the rule by itself.
    @Test func anAwaitedZipIsLookedForOnceAnHour() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func due(_ schedule: CheckSchedule, sinceTry: TimeInterval) -> Bool {
            UpdateDecision.shouldCheckNow(schedule: schedule, automaticChecksEnabled: true, lastCheck: now, now: now, forced: false,
                                          awaitingAsset: now.addingTimeInterval(-sinceTry))
        }
        for schedule in [CheckSchedule.monthly, .daily, .every(.infinity)] {
            #expect(!due(schedule, sinceTry: 1800) && due(schedule, sinceTry: 3600) && due(schedule, sinceTry: 3600 - 6 * 60), "\(schedule)")
            #expect(due(schedule, sinceTry: -60), "the clock went backwards")
        }
        #expect(!due(.manual, sinceTry: 86400))
    }

    /// 20: the user's region also counts in Chinese; a language that names its region keeps it.
    @Test func datesFollowTheRegion() {
        let day = Date(timeIntervalSince1970: 1_798_000_000)
        func expected(_ identifier: String) -> String {
            day.formatted(Date.FormatStyle(date: .long, time: .omitted).locale(Locale(identifier: identifier)))
        }
        for (language, region, identifier) in [("zh-Hant", "CZ", "zh_Hant_CZ"), ("zh-Hans", "PT", "zh_Hans_PT"), ("zh-Hant", "HK", "zh_Hant_HK"),
                                               ("en", "GB", "en_GB"), ("en", "US", "en_US"), ("ko", "KR", "ko_KR"), ("pt-BR", "PT", "pt_BR")] {
            #expect(L10n.table(language).date(day, region: Locale.Region(region)) == expected(identifier), "\(language) in \(region)")
        }
        #expect(expected("zh_Hant_CZ") != expected("zh_Hant"), "premise: the region changes the text")
        #expect(L10n.table("ko").date(day, region: nil) == expected("ko"))
    }
}

extension FakeExecutable {
    /// Like `universal`, with the 64-bit header (FAT_MAGIC_64).
    static func wide(_ parts: [(Int, [UInt8])]) -> [UInt8] {
        func big(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8(value >> (8 * $0) & 0xff) } }
        var head = big(0xcafe_babf, 4) + big(parts.count, 4), body: [UInt8] = []
        let start = 8 + parts.count * 32
        for (architecture, bytes) in parts {
            head += big(architecture, 4) + big(0, 4)
            head += big(start + body.count, 8) + big(bytes.count, 8) + big(0, 8)
            body += bytes
        }
        return head + body
    }
}

extension NetworkTests {
    /// Settings whose version rule lets a test act in the middle of a version comparison.
    func configuration(asking hook: OneShot, about text: String) -> OnePercentConfiguration {
        Fixture.configuration(scheme: VersionScheme(name: "hooked") { version in
            if version == text { hook.fire() }
            return VersionScheme.numeric.key(version)
        })
    }

    /// 1: another copy installs 1.2 right after 1.0 was compared. The script must still be told 1.0, so that it refuses as root.
    @Test func theScriptGetsTheVersionThatWasCompared() async throws {
        NetworkStub.reset()
        let release = try makeRelease("one-read")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        h.strategy = .adminPrompt
        let hook = OneShot()
        var configuration = configuration(asking: hook, about: "1.0")
        configuration.allowsAdministratorInstall = true
        let updater = h.make(configuration)
        await updater.checkNow()
        var calls = 0
        updater.installGuard = {
            calls += 1
            if calls == 2 { hook.arm { _ = try? Fixture.makeApp(release.installed, version: "1.2", build: "3") } }
            return nil
        }
        await updater.installAvailableUpdate()
        #expect(version(onDisk: release.installed) == "1.2/3", "premise: the other copy was in time")
        let script = try #require(h.adminScripts.first)
        #expect(script.installedValues == ["CFBundleShortVersionString": "1.0", "CFBundleVersion": "1"], "\(script.installedValues)")
    }

    /// 3: reopened with only the number 1.1; the latest tag is now 1.2 and has no ZIP. Nothing can be installed.
    @Test func aStoredVersionNobodyCanInstallIsNotOffered() async throws {
        NetworkStub.reset()
        let h = Harness()
        h.store.set("1.1", forKey: keys.latestVersion)
        let updater = h.make()
        #expect(updater.presentation.showsInstallButton, "premise")
        respond("1.2", asset: false)
        await updater.installAvailableUpdate()
        #expect(updater.lastError == .assetNotReady("1.2") && !updater.presentation.showsInstallButton && !updater.presentation.showsMenuNotice)
        #expect(!h.make().presentation.showsInstallButton, "nor after another relaunch")
        h.now.addTimeInterval(3600)
        respond("1.2")
        await updater.checkNow(userInitiated: false)
        #expect(h.notices == ["1.2"] && updater.presentation.showsInstallButton, "found once its ZIP is there")
    }

    /// 3: found in this run, its file is known and still there — it stays installable.
    @Test func aFoundVersionSurvivesANewerTagWithoutItsZip() async throws {
        NetworkStub.reset()
        let release = try makeRelease("still-there")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let updater = harness(release).make()
        await updater.checkNow()
        respond("1.2", asset: false)
        await updater.checkNow()
        #expect(updater.lastError == .assetNotReady("1.2") && updater.presentation.showsInstallButton && !updater.presentation.installRechecksFirst)
        await updater.installAvailableUpdate()
        #expect(updater.lastError == nil && version(onDisk: release.installed) == "1.1/2")
    }

    /// 12: two running copies share the stored switch.
    @Test func theSwitchCountsInEveryRunningCopy() async {
        NetworkStub.reset()
        let h = Harness()
        let one = h.make(), other = h.make()
        one.setAutomaticChecksEnabled(false)
        respond("1.1")
        await other.checkNow(userInitiated: false)
        #expect(apiCount == 0 && !other.automaticChecksEnabled, "no request, and its switch shows it")
        one.setAutomaticChecksEnabled(true)
        holdAnswer("1.1")
        let check = Task { await other.checkNow(userInitiated: false) }
        await waitUntil { NetworkStub.isHolding }
        one.setAutomaticChecksEnabled(false)
        NetworkStub.release()
        await check.value
        #expect(h.notices.isEmpty, "turned off while the answer was on its way")
        respond("1.1")
        await other.checkNow()
        #expect(h.notices == ["1.1"], "the user may always ask")
    }

    /// 14: a ZIP is awaited; the app is opened again and again.
    @Test func waitingForAZipAsksOncePerHour() async {
        NetworkStub.reset()
        let h = Harness()
        respond("1.0")
        await h.make().checkNow(userInitiated: false)
        h.nextMonth()
        respond("1.1", asset: false)
        await h.make().checkNow(userInitiated: false)
        let before = apiCount
        for _ in 0..<3 {
            h.now.addTimeInterval(10 * 60)
            await h.make().checkNow(userInitiated: false)
        }
        #expect(apiCount == before, "asked again within the hour")
        h.now.addTimeInterval(30 * 60)
        await h.make().checkNow(userInitiated: false)
        #expect(apiCount == before + 1, "asked after an hour")
        h.store.set(true, forKey: keys.awaitingAsset)
        await h.make().checkNow(userInitiated: false)
        #expect(apiCount == before + 2, "0.2.3 stored no time: ask")
    }

    /// 15: replaced, not reopened, and then the user put the old app back.
    @Test func anAppPutBackByTheUserIsNotUpToDate() async throws {
        NetworkStub.reset()
        let release = try makeRelease("put-back")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        h.relaunchError = OnePercentError.relaunchFailed("test")
        let updater = h.make()
        await updater.checkNow()
        await updater.installAvailableUpdate()
        await updater.checkNow()
        #expect(updater.phase == .upToDate && updater.installedThisRun == "1.1", "still in place")
        try Fixture.makeApp(release.installed, version: "1.0", build: "1", marker: "old")
        await updater.checkNow()
        #expect(updater.installedThisRun == nil && updater.presentation.showsInstallButton, "\(updater.phase)")
        h.relaunchError = nil
        await updater.installAvailableUpdate()
        #expect(updater.lastError == nil && version(onDisk: release.installed) == "1.1/2")
    }

    /// 16: another app is in the app's place before Install is pressed.
    @Test func anotherAppInItsPlaceIsNeverReplaced() async throws {
        NetworkStub.reset()
        let release = try makeRelease("taken-place")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let updater = harness(release).make()
        await updater.checkNow()
        try Fixture.makeApp(release.installed, version: "0.1", build: "1", marker: "other", extraInfo: ["CFBundleIdentifier": "com.example.other"])
        await updater.installAvailableUpdate()
        #expect(Fixture.marker(release.installed) == "other" && updater.lastError?.code == "replaceFailed", "\(String(describing: updater.lastError))")
        #expect(NetworkStub.count(ReleaseJSON.assetPath("1.1")) == 0, "told before anything is downloaded")
        #expect(leftovers(release).isEmpty)
    }

    /// 5: `codesign` gave no answer: nothing is installed, and it is not called a bad signature.
    @Test func aCheckWithoutAResultInstallsNothing() async throws {
        NetworkStub.reset()
        let release = try makeRelease("no-result")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        h.checks.codesignValid = { _, _ in try ProcessRunner.accepts("/bin/sleep", ["20"], timeLimit: 0.2) }
        let updater = h.make()
        await updater.checkNow()
        await updater.installAvailableUpdate()
        #expect(updater.lastError?.code == "replaceFailed" && version(onDisk: release.installed) == "1.0/1", "\(String(describing: updater.lastError))")
        #expect(updater.presentation.showsInstallButton && !updater.presentation.installRechecksFirst, "the file is not to blame: try again as it is")
        #expect(leftovers(release).isEmpty)
    }

    /// 13: the run loop holds a repeating timer; it ends itself once its updater is gone.
    @Test func theTimerOfAReleasedUpdaterEnds() throws {
        let h = Harness()
        var updater: OnePercentUpdater? = h.make()
        weak let released = updater
        updater?.startAutomaticChecks()
        let timer = try #require(updater?.timer)
        updater = nil
        #expect(released == nil && timer.isValid, "premise")
        timer.fire()
        #expect(!timer.isValid)
    }

    /// 17: the app dropped the check that came before installing; another check finds the same version. Only a new press installs.
    /// 2026-12-28: 0.2.3 에서도 통과한다(25번 되풀이해도 재현 못 함) — 순서상 가능한 일이라 코드로 막고, 여기서는 흐름만 지킨다.
    @Test func aDroppedCheckNeverInstalls() async throws {
        NetworkStub.reset()
        let release = try makeRelease("dropped")
        defer { try? FileManager.default.removeItem(at: release.root) }
        for round in 0..<25 {
            serve(release)
            let h = harness(release)
            h.store.set("1.1", forKey: keys.latestVersion)
            let updater = h.make()
            holdAnswer("1.1")
            let install = Task { await updater.installAvailableUpdate() }
            await waitUntil { NetworkStub.isHolding }
            serve(release)
            #expect(updater.suspend())
            updater.resume()
            await updater.checkNow()
            await install.value
            NetworkStub.release()
            guard version(onDisk: release.installed) == "1.0/1" else { Issue.record("installed in round \(round)"); return }
        }
    }

    /// 19: this copy put 1.1 in place and is still cleaning up when another one installs 1.2 from the tag 1.2.0.
    @Test func aSlowCleanUpKeepsTheNewerTag() async throws {
        NetworkStub.reset()
        let release = try makeRelease("slow-cleanup")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        let updater = h.make()
        await updater.checkNow()
        var calls = 0
        updater.installGuard = {
            calls += 1
            guard calls == 2, let work = try? FileManager.default.contentsOfDirectory(at: h.temporary, includingPropertiesForKeys: nil).first else { return nil }
            for index in 0..<4000 { FileManager.default.createFile(atPath: work.appendingPathComponent("filler\(index)").path, contents: nil) }
            return nil
        }
        let install = Task { await updater.installAvailableUpdate() }
        await waitUntil("1.1 in place") { version(onDisk: release.installed) == "1.1/2" }
        try Fixture.makeApp(release.installed, version: "1.2", build: "3")
        h.store.set("1.2.0", forKey: keys.installedTag)
        await install.value
        #expect(updater.releasePageURL(forVersion: "1.2")?.lastPathComponent == "1.2.0")
    }
}
