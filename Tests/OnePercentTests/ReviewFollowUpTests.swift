import AppKit
import Foundation
import SwiftUI
import Testing
@testable import OnePercent

// 2026-12-27 (#57): 0.2.1 코드 리뷰에서 남아 있던 문제들의 회귀 시험. 고치기 전 코드(0.2.2)에서는 실패한다.

/// Mach-O bytes with only what ``ExecutablePart`` reads.
enum FakeExecutable {
    static let arm = NSBundleExecutableArchitectureARM64, intel = NSBundleExecutableArchitectureX86_64

    private static func little(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * UInt32($0)) & 0xff) } }
    private static func big(_ value: UInt32) -> [UInt8] { little(value).reversed() }

    /// One part. `old` writes LC_VERSION_MIN_MACOSX instead of LC_BUILD_VERSION; `minimum` nil writes neither.
    static func part(_ architecture: Int, minimum: (UInt32, UInt32, UInt32)?, old: Bool = false) -> [UInt8] {
        var commands: [[UInt8]] = [little(0x1b) + little(24) + [UInt8](repeating: 9, count: 16)]    // LC_UUID, to be skipped
        if let minimum {
            let packed = little(minimum.0 << 16 | minimum.1 << 8 | minimum.2)
            commands.append(old ? Fixture.join(little(0x24), little(16), packed, packed)
                                : Fixture.join(little(0x32), little(24), little(1), packed, packed, little(0)))
        }
        let table = commands.flatMap { $0 }
        return Fixture.join(little(0xfeed_facf), little(UInt32(architecture)), little(0), little(2),
                            little(UInt32(commands.count)), little(UInt32(table.count)), little(0), little(0), table)
    }

    static func universal(_ parts: [(Int, [UInt8])]) -> [UInt8] {
        var head = Fixture.join(big(0xcafe_babe), big(UInt32(parts.count))), body: [UInt8] = []
        let start = 8 + parts.count * 20
        for (architecture, bytes) in parts {
            head += Fixture.join(big(UInt32(architecture)), big(0), big(UInt32(start + body.count)), big(UInt32(bytes.count)), big(0))
            body += bytes
        }
        return head + body
    }
}

@Suite struct ReviewFollowUpTests {
    typealias Part = ExecutablePart
    static let arm = FakeExecutable.arm, intel = FakeExecutable.intel

    // MARK: - What a version needs to run (37)

    @Test func readsTheMinimumOfEachPart() throws {
        let root = try Fixture.temporaryRoot("macho")
        defer { try? FileManager.default.removeItem(at: root) }
        func read(_ bytes: [UInt8]) throws -> [Part] {
            let file = root.appendingPathComponent(UUID().uuidString)
            try Data(bytes).write(to: file)
            return Part.read(file: file)
        }
        let arm15 = FakeExecutable.part(Self.arm, minimum: (15, 2, 0)), intel14 = FakeExecutable.part(Self.intel, minimum: (14, 0, 0), old: true)
        #expect(try read(arm15) == [Part(architecture: Self.arm, minimumSystem: [15, 2, 0])])
        #expect(try read(FakeExecutable.universal([(Self.intel, intel14), (Self.arm, arm15)]))
                == [Part(architecture: Self.intel, minimumSystem: [14, 0, 0]), Part(architecture: Self.arm, minimumSystem: [15, 2, 0])])
        #expect(try read(FakeExecutable.part(Self.arm, minimum: nil)) == [Part(architecture: Self.arm, minimumSystem: nil)])
        for broken in [[], Array("#!/bin/sh\n".utf8), Array(arm15.prefix(40)), [0xca, 0xfe, 0xba, 0xbe, 0xff, 0xff, 0xff, 0xff]] {
            #expect(try read(broken).isEmpty, "\(broken.count) bytes: unreadable, not a crash")
        }
        let real = Part.read(file: URL(fileURLWithPath: "/usr/bin/true"))
        #expect(real.contains { $0.architecture == SystemProfile.machineArchitecture && $0.minimumSystem != nil }, "a real system tool: \(real)")
    }

    /// The combinations tried with real apps on macOS 27.2.1 (Apple silicon), and the other processor's side.
    @Test func theHighestRequirementCounts() {
        func needs(_ key: String?, byArchitecture: [String: Any]? = nil, _ parts: [Part], runs: Set<Int> = [ReviewFollowUpTests.arm]) -> String? {
            var info: [String: Any] = [:]
            info["LSMinimumSystemVersion"] = key
            info["LSMinimumSystemVersionByArchitecture"] = byArchitecture
            return Compatibility.requirement(info: info, parts: parts, runnable: runs)?.text
        }
        let arm14 = Part(architecture: Self.arm, minimumSystem: [14, 0, 0]), arm99 = Part(architecture: Self.arm, minimumSystem: [99, 0, 0])
        let intel14 = Part(architecture: Self.intel, minimumSystem: [14, 0, 0]), intel99 = Part(architecture: Self.intel, minimumSystem: [99, 0, 0])
        #expect(needs("14.0", [arm14]) == "14.0")
        #expect(needs("99.0", [arm14]) == "99.0")
        #expect(needs("14.0", [arm99]) == "99.0", "macOS refused this one although the key says 14.0")
        #expect(needs(nil, [arm99]) == "99.0", "no key at all")
        #expect(needs("14.0", [intel99, arm14]) == "99.0", "macOS judges the first part, also when this Mac runs another")
        #expect(needs("14.0", [intel14, arm99]) == "99.0", "this Mac's own part")
        #expect(needs("14.0", [intel14, arm99], runs: [Self.intel]) == "14.0", "an Intel Mac is not held to the Apple silicon part")
        #expect(needs("14.0", byArchitecture: ["arm64": "15.0"], [arm14]) == "15.0")
        #expect(needs("14.0", byArchitecture: ["x86_64": "15.0"], [arm14]) == "14.0", "another processor's value")
        #expect(needs(nil, []) == nil && needs("soon", []) == nil)
    }

    @Test func theReleaseCheckNamesAMismatch() throws {
        let root = try Fixture.temporaryRoot("minimum-mismatch")
        defer { try? FileManager.default.removeItem(at: root) }
        func warnings(_ minimum: (UInt32, UInt32, UInt32)) throws -> [String] {
            let folder = root.appendingPathComponent("\(minimum.0)")
            let app = try Fixture.makeApp(folder.appendingPathComponent("src/TestApp.app"), version: "1.1", build: "2",
                                          extraInfo: ["LSMinimumSystemVersion": "14.0", "CFBundleExecutable": Fixture.appName])
            try Data(FakeExecutable.part(Self.arm, minimum: minimum)).write(to: app.appendingPathComponent("Contents/MacOS/TestApp"))
            let zip = folder.appendingPathComponent("TestApp_1.1.zip")
            #expect(Fixture.zip(app, to: zip))
            return OnePercentReleaseCheck.check(zip: zip, tag: "1.1", configuration: Fixture.configuration(), checkSignature: false).warnings
        }
        #expect(try warnings((14, 0, 0)).isEmpty && warnings((13, 0, 0)).isEmpty)
        let named = try warnings((15, 0, 0))
        #expect(named.count == 1 && named[0].contains("arm64 code needs macOS 15.0"), "\(named)")
    }

    // MARK: - The release check (11, 12, 13, 24, 26)

    func releaseZip(_ root: URL, name: String = "TestApp_1.1.zip", version: String = "1.1", build: String, info: [String: Any] = [:]) throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString)
        let app = try Fixture.makeApp(folder.appendingPathComponent("src/TestApp.app"), version: version, build: build, extraInfo: info)
        let zip = folder.appendingPathComponent(name)
        #expect(Fixture.zip(app, to: zip))
        return zip
    }

    @Test func theReleaseCheckFindsWhatAppsWouldRefuse() throws {
        let root = try Fixture.temporaryRoot("check-more")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = Fixture.configuration()
        func check(_ zip: URL, tag: String = "1.1", _ configuration: OnePercentConfiguration, version: String? = nil, build: String? = nil)
            -> OnePercentReleaseCheck.Report {
            OnePercentReleaseCheck.check(zip: zip, tag: tag, configuration: configuration, checkSignature: false, previousVersion: version, previousBuild: build)
        }
        // 11: the first release has nothing to compare with, but its build number decides about every later update.
        let odd = try releaseZip(root, build: "1.0b1")
        #expect(check(odd, config).problems.count == 1 && check(odd, config).problems[0].contains("buildUnreadable"))
        #expect(check(odd, Fixture.configuration(requireBuildIncrease: false)).problems.isEmpty, "not used by this app")

        // 12: the version people see, with its suffix.
        let calendar = Fixture.configuration(scheme: .calendar(), suffixKey: "HotfixSuffix")
        let hotfix = try releaseZip(root, name: "TestApp_2026.11.17_hotfix2.zip", version: "2026.11.17", build: "5", info: ["HotfixSuffix": "_hotfix2"])
        let report = check(hotfix, tag: "2026.11.17_hotfix2", calendar)
        #expect(report.problems.isEmpty && report.bundleVersion == "2026.11.17_hotfix2", "\(report)")

        // 13: names apps never pick.
        for name in [".TestApp_1.1.zip", ""] {
            var custom = config
            custom.assetName = { _ in name }
            let zip = name.isEmpty ? odd : try releaseZip(root, name: name, build: "2")
            #expect(check(zip, custom).problems.contains { $0.contains("assetNotReady") }, "\"\(name)\"")
        }
        var spaced = config
        spaced.assetName = { _ in "Test App.zip" }
        let renamed = check(try releaseZip(root, name: "Test App.zip", build: "2"), spaced)
        #expect(renamed.problems.isEmpty && renamed.warnings.contains { $0.contains("GitHub may rename") }, "\(renamed)")

        // 26: half a comparison is a mistake, not a pass.
        let plain = try releaseZip(root, build: "2")
        #expect(check(plain, config, build: "9").problems.contains { $0.contains("go together") })
        #expect(check(plain, config, version: "1.0").problems.contains { $0.contains("go together") })
        #expect(check(plain, Fixture.configuration(requireBuildIncrease: false), version: "1.0").problems.isEmpty, "builds are not compared")
        #expect(check(plain, config, version: "one", build: "1").problems.contains { $0.contains("not a numeric version") })
    }

    /// 24: a listing over 4 MiB, inside the default limit of 50,000 entries.
    @Test func longListingsAreRead() throws {
        let names = (0..<40_000).map { (String(format: "TestApp.app/Contents/Resources/%064d", $0), UInt32(1)) }
        let bytes = Fixture.zipBytes(names)
        #expect(Fixture.parse(bytes)?.count == 40_000)
        let root = try Fixture.temporaryRoot("listing")
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appendingPathComponent("TestApp_1.1.zip")
        try Data(bytes).write(to: zip)
        #expect(UpdateVerifier.listingBytes(zip) ?? 0 > UpdateArchive.oldMaxDirectoryBytes)
        let report = OnePercentReleaseCheck.check(zip: zip, tag: "1.1", configuration: Fixture.configuration(), checkSignature: false)
        #expect(report.warnings.contains { $0.contains("before 0.2.3") }, "\(report.warnings)")
    }

    // MARK: - Settings and words (14, 25, 34, 35)

    @Test func impossibleSettingsAreReported() {
        var config = Fixture.configuration()
        for archive in [ArchiveLimits(entries: 0, bytes: 1, seconds: 1), ArchiveLimits(entries: 1, bytes: 0, seconds: 1),
                        ArchiveLimits(entries: 1, bytes: 1, seconds: -5), ArchiveLimits(entries: 1, bytes: 1, seconds: 0),
                        ArchiveLimits(entries: 1, bytes: 1, seconds: .nan)] {
            config.limits.archive = archive
            #expect(config.problems.count == 1, "\(archive): \(config.problems)")
        }
        config.limits.archive = ArchiveLimits(entries: 1, bytes: 1, seconds: 0.5)
        #expect(config.problems.isEmpty)
        config.limits.archive.seconds = .infinity
        #expect(config.problems.isEmpty, "no time limit")
        // An odd interval never blocks the updates themselves: an app already out could not be repaired.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for (interval, due) in [(0, true), (-1, true), (.nan, true), (.infinity, false)] as [(TimeInterval, Bool)] {
            config.schedule = .every(interval)
            #expect(config.problems.isEmpty, "\(interval)")
            for (ago, expected) in [(50 * 60, false), (3600, due)] as [(TimeInterval, Bool)] {
                #expect(UpdateDecision.shouldCheckNow(schedule: config.schedule, automaticChecksEnabled: true, lastCheck: now.addingTimeInterval(-ago),
                                                      now: now, forced: false) == expected, "\(interval) after \(ago)")
            }
        }
    }

    @Test func numbersInMessagesTellTheDifference() {
        let english = L10n.table("en")
        let sizes = OnePercentError.sizeMismatch(expected: 80_000_001, actual: 80_000_000).message(english)
        let digits = sizes.filter(\.isNumber)
        #expect(digits.contains("80000001") && digits.contains("80000000"), "\(sizes)")
        func refusal(_ limits: ArchiveLimits, bytes: UInt64 = 0, elapsed: TimeInterval = 0) -> String {
            UpdateArchive.extractionProblem(bytes: bytes, items: 0, elapsed: elapsed, limits: limits)?.message(english) ?? "none"
        }
        #expect(refusal(ArchiveLimits(entries: 9, bytes: 512 * 1024, seconds: 5), bytes: 600_000).contains("max < 1 MB"))
        #expect(refusal(ArchiveLimits(entries: 9, bytes: 9, seconds: 0.5), elapsed: 1).contains("within < 1 seconds"))
        #expect(refusal(ArchiveLimits(entries: 9, bytes: 3 * 1024 * 1024 / 2, seconds: 5), bytes: 2_000_000).contains("max 2 MB"), "rounded, not cut")
        for word in ["봄", "달", "나무"] {
            #expect(L10n.koreanDirectionalParticle(after: word.decomposedStringWithCanonicalMapping) == L10n.koreanDirectionalParticle(after: word), "\(word)")
        }
    }

    // MARK: - Tools that hang (9)

    @Test func aHangingToolCanBeCancelledAndTimesOut() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task.detached { ProcessRunner.run("/bin/sleep", ["60"]).status }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        #expect(await task.value == ProcessRunner.stoppedStatus)
        #expect(clock.now - start < .seconds(20), "stops when cancelled")
        let late = await Task.detached { ProcessRunner.run("/bin/sleep", ["60"], timeLimit: 0.2).status }.value
        #expect(late == ProcessRunner.stoppedStatus)
        // Ignores the polite request, and leaves a child that keeps the pipe open.
        let stubborn = await Task.detached { ProcessRunner.run("/bin/sh", ["-c", "trap '' TERM; echo hi; sleep 60 & sleep 60"], timeLimit: 0.3) }.value
        #expect(stubborn.status == ProcessRunner.stoppedStatus && stubborn.output == "hi")
        #expect(clock.now - start < .seconds(50))
        let long = ProcessRunner.run("/bin/sh", ["-c", "/usr/bin/head -c 300000 /dev/zero | /usr/bin/tr '\\0' x; exit 3"])
        #expect(long.status == 3 && long.output.count == 300_000, "more output than a pipe holds")
    }

    // MARK: - Two running copies (3)

    @Test func replacingWaitsForTheOtherCopy() async throws {
        let root = try Fixture.temporaryRoot("two-copies")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try Fixture.makeApp(root.appendingPathComponent("TestApp.app"), version: "1.0", build: "1")
        let log = CallLog()
        let first = Task.detached {
            try UpdateReplacement.whileReplacing(app) {
                log.add("first in")
                for _ in 0..<2000 where !log.all.contains("busy seen") { Thread.sleep(forTimeInterval: 0.005) }
                // The folder is swapped for another one, as an install does.
                let next = try Fixture.makeApp(root.appendingPathComponent("next"), version: "1.2", build: "3")
                _ = try FileManager.default.replaceItemAt(app, withItemAt: next)
                log.add("first out")
            }
        }
        while log.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(throws: OnePercentError.busy) { try UpdateReplacement.whileReplacing(app, waitingUpTo: 0.1) {} }
        log.add("busy seen")
        let seen = try await Task.detached {
            try UpdateReplacement.whileReplacing(app) { () -> String? in
                log.add("second in")
                return UpdateDecision.installedApp(at: app, configuration: Fixture.configuration())?.version
            }
        }.value
        try await first.value
        #expect(log.all == ["first in", "busy seen", "first out", "second in"])
        #expect(seen == "1.2", "the second sees what the first installed")
        #expect(throws: OnePercentError.self) { try UpdateReplacement.whileReplacing(root.appendingPathComponent("none.app")) {} }
    }

    // MARK: - Long names (39)

    @Test func longNamesStillFit() throws {
        let long = String(repeating: "a", count: 240)
        #expect(UpdateReplacement.fittingName("com.example.testapp") == "com.example.testapp", "ordinary names stay as they were")
        for name in [long, String(repeating: "닦", count: 80)] {
            let fitted = UpdateReplacement.fittingName(name)
            #expect(fitted.decomposedStringWithCanonicalMapping.utf8.count <= 200 && fitted != name)
            #expect(UpdateReplacement.fittingName(name) == fitted && UpdateReplacement.fittingName(name + "b") != fitted, "stable, and one per name")
        }
        #expect(AdminReplacementScript.privateStaging(bundleID: long, token: UUID().uuidString).lastPathComponent.utf8.count <= 255)
    }
}

/// The same follow-ups where the whole updater runs against the fake network.
extension NetworkTests {
    func version(onDisk app: URL) -> String {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        return "\(info?["CFBundleShortVersionString"] ?? "?")/\(info?["CFBundleVersion"] ?? "?")"
    }

    /// Holds the answer about the latest release until `NetworkStub.release()`.
    func holdAnswer(_ tag: String) { NetworkStub.set(ReleaseJSON.apiPath, .init(body: ReleaseJSON.body(tag: tag), holdAfterChunks: 0)) }

    /// 1: the button said 1.1; meanwhile 1.2 came out.
    @Test func installNeverSwitchesVersionsSilently() async throws {
        NetworkStub.reset()
        let release = try makeRelease("other-version", version: "1.2", build: "3")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release, tag: "1.2")
        let h = harness(release)
        h.store.set("1.1", forKey: keys.latestVersion)
        let updater = h.make()
        #expect(UpdateSectionContent(updater: updater).detail.contains("1.1"))
        await updater.installAvailableUpdate()
        #expect(version(onDisk: release.installed) == "1.0/1" && NetworkStub.count(ReleaseJSON.assetPath("1.2")) == 0, "only shown")
        #expect(UpdateSectionContent(updater: updater).detail.contains("1.2") && updater.presentation.showsInstallButton)
        await updater.installAvailableUpdate()
        #expect(version(onDisk: release.installed) == "1.2/3", "installed once the user has seen it")
    }

    /// 3: two running copies; the one that still knows 1.1 must not undo 1.2.
    @Test func anOlderUpdateNeverReplacesANewerApp() async throws {
        NetworkStub.reset()
        let old = try makeRelease("copies-old"), new = try makeRelease("copies-new", version: "1.2", build: "3")
        defer { for release in [old, new] { try? FileManager.default.removeItem(at: release.root) } }
        let first = harness(old), second = harness(old)
        let a = first.make(), b = second.make()
        serve(old)
        await b.checkNow()
        serve(new, tag: "1.2")
        await a.checkNow()
        await a.installAvailableUpdate()
        #expect(version(onDisk: old.installed) == "1.2/3")
        serve(old)
        await b.installAvailableUpdate()
        #expect(version(onDisk: old.installed) == "1.2/3", "kept")
        #expect(b.lastError == .verificationFailed([.versionNotHigher]) && NetworkStub.count(ReleaseJSON.assetPath("1.1")) == 0, "refused before downloading")
        #expect(b.installedThisRun == "1.2" && !b.presentation.showsInstallButton)
        #expect(UpdateSectionContent(updater: b).headline == OnePercentText.installedVersion + " 1.2")
    }

    /// 3: the other copy installs while this one is already past its download.
    @Test func theLastLookIsRightBeforeTheSwap() async throws {
        for strategy in [UpdateDecision.ReplaceStrategy.userAtomic, .adminPrompt] {
            NetworkStub.reset()
            let release = try makeRelease("last-look")
            defer { try? FileManager.default.removeItem(at: release.root) }
            serve(release)
            let h = harness(release)
            h.strategy = strategy
            var configuration = Fixture.configuration()
            configuration.allowsAdministratorInstall = true
            let updater = h.make(configuration)
            await updater.checkNow()
            var calls = 0
            updater.installGuard = {
                calls += 1
                if calls == 2 { _ = try? Fixture.makeApp(release.installed, version: "1.3", build: "9") }
                return nil
            }
            await updater.installAvailableUpdate()
            #expect(version(onDisk: release.installed) == "1.3/9" && h.adminScripts.isEmpty, "\(strategy)")
            #expect(updater.lastError == .verificationFailed([.versionNotHigher]) && updater.phase == .idle, "\(strategy)")
            #expect(leftovers(release).isEmpty)
        }
    }

    /// 5: a check after suspend + resume asks again, and the old answer changes nothing.
    @Test func checkingAgainRightAfterAResume() async {
        NetworkStub.reset()
        let h = Harness()
        let updater = h.make()
        holdAnswer("1.1")
        let old = Task { await updater.checkNow() }
        await waitUntil { NetworkStub.isHolding }
        #expect(updater.suspend())
        updater.resume()
        #expect(updater.phase == .idle && updater.lastError == nil, "a dropped check is not an error")
        respond("1.2")
        await updater.checkNow()
        #expect(apiCount == 2 && updater.latestVersion == "1.2", "asked again although the first answer is still out")
        NetworkStub.release()
        await old.value
        #expect(updater.latestVersion == "1.2" && updater.lastError == nil && h.notices == ["1.2"])
    }

    /// 6: an app operation that starts during a check is not undone by the late answer.
    @Test func anAnswerAfterAnotherOperationIsDropped() async {
        for userInitiated in [true, false] {
            for finishesFirst in [true, false] {
                NetworkStub.reset()
                let h = Harness()
                let updater = h.make()
                holdAnswer("1.1")
                let check = Task { await updater.checkNow(userInitiated: userInitiated) }
                await waitUntil { NetworkStub.isHolding }
                let token = h.gate.begin("app.reset")
                #expect(token != nil, "a check never keeps the app from its own work")
                if finishesFirst, let token { h.gate.finish(token) }
                NetworkStub.release()
                await check.value
                #expect(h.store.keys.isEmpty && h.notices.isEmpty && updater.phase == .idle)
                #expect(updater.lastError == (userInitiated ? .busy : nil))
            }
        }
    }

    /// 7: the ZIP of the same tag was replaced after it was found.
    @Test func aReplacedZipIsLookedUpAgain() async throws {
        NetworkStub.reset()
        let release = try makeRelease("replaced"), fixed = try makeRelease("replaced-fixed", build: "4", info: ["Note": String(repeating: "z", count: 500)])
        defer { for item in [release, fixed] { try? FileManager.default.removeItem(at: item.root) } }
        serve(release)
        let h = harness(release)
        let updater = h.make()
        await updater.checkNow()
        #expect(!updater.presentation.installRechecksFirst)
        serve(fixed)
        await updater.installAvailableUpdate()
        #expect(updater.lastError?.code == "sizeMismatch" && updater.presentation.showsInstallButton && updater.presentation.installRechecksFirst)
        let before = apiCount
        await updater.installAvailableUpdate()
        #expect(apiCount == before + 1 && updater.lastError == nil && version(onDisk: release.installed) == "1.1/4")
    }

    /// 7: it was taken down instead — the old candidate goes away, now and after a relaunch.
    @Test func aWithdrawnZipIsNoLongerOffered() async throws {
        NetworkStub.reset()
        let release = try makeRelease("withdrawn")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        let updater = h.make()
        await updater.checkNow()
        respond("1.1", asset: false)
        NetworkStub.set(ReleaseJSON.assetPath("1.1"), .init(status: 404))
        await updater.installAvailableUpdate()
        #expect(updater.lastError == .httpStatus(404) && updater.presentation.showsInstallButton)
        await updater.installAvailableUpdate()
        #expect(updater.lastError == .assetNotReady("1.1") && !updater.presentation.showsInstallButton && !h.make().presentation.showsInstallButton)
        serve(release)
        h.now.addTimeInterval(3600)
        await updater.checkNow(userInitiated: false)
        await updater.installAvailableUpdate()
        #expect(version(onDisk: release.installed) == "1.1/2", "found again at the next hourly tick")
    }

    /// 7: a network failure is not a changed file — no extra question.
    @Test func otherFailuresDoNotAskAgain() async throws {
        NetworkStub.reset()
        let release = try makeRelease("plain-failure")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release, asset: .init(status: 500))
        let updater = harness(release).make()
        await updater.checkNow()
        await updater.installAvailableUpdate()
        #expect(updater.lastError == .httpStatus(500) && !updater.presentation.installRechecksFirst)
    }

    /// 8: the same version, repaired and uploaded again.
    @Test func aRepairedZipIsOfferedAgain() async throws {
        NetworkStub.reset()
        let broken = try makeRelease("too-new-again", info: ["LSMinimumSystemVersion": "28.0"])
        let fixed = try makeRelease("too-new-fixed", build: "3", info: ["LSMinimumSystemVersion": "14.0"])
        defer { for item in [broken, fixed] { try? FileManager.default.removeItem(at: item.root) } }
        serve(broken)
        let h = harness(broken)
        let updater = h.make()
        await updater.checkNow(userInitiated: false)
        await updater.installAvailableUpdate()
        await updater.checkNow()
        #expect(!updater.presentation.showsInstallButton, "the same file stays refused")
        serve(fixed)
        h.nextMonth()
        await updater.checkNow(userInitiated: false)
        #expect(updater.presentation.showsInstallButton && h.notices == ["1.1", "1.1"], "announced again: \(h.notices)")
        await updater.installAvailableUpdate()
        #expect(updater.lastError == nil && version(onDisk: broken.installed) == "1.1/3")
        let old = IncompatibleRecord(stored: ["version": "1.1", "minimumSystem": "28.0", "runnable": [FakeExecutable.arm]])
        #expect(old?.isAbout(ReleaseAsset(name: "x", downloadURL: URL(string: "https://github.com/x")!, size: 1)) == true, "records of 0.2.2 still count")
    }

    /// 11: an app whose own build number cannot be read is told before anything is downloaded.
    @Test func anUnreadableRunningBuildIsToldFirst() async throws {
        NetworkStub.reset()
        let release = try makeRelease("own-build")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        h.build = "1.0b1"
        let updater = h.make()
        await updater.checkNow()
        await updater.installAvailableUpdate()
        #expect(updater.lastError == .verificationFailed([.buildUnreadable]) && NetworkStub.count(ReleaseJSON.assetPath("1.1")) == 0)
    }

    /// 15: replaced but not reopened — the installed version is the new one.
    @Test func theSectionShowsWhatIsInstalled() async throws {
        NetworkStub.reset()
        let release = try makeRelease("installed-words")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        h.relaunchError = OnePercentError.relaunchFailed("test")
        let updater = h.make()
        await updater.checkNow()
        await updater.installAvailableUpdate()
        #expect(UpdateSectionContent(updater: updater).headline == OnePercentText.installedVersion + " 1.1")
    }

    /// 15: updated, reopened, updated again without reopening — the headline is about what is on disk.
    @Test func aSecondUpdateInTheSameRunReplacesTheWords() async throws {
        NetworkStub.reset()
        let release = try makeRelease("second-update", version: "1.2", build: "3")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release, tag: "1.2")
        let h = harness(release)
        h.store.set("0.9", forKey: keys.lastLaunchedVersion)
        h.store.set("1.0", forKey: keys.latestVersion)
        h.relaunchError = OnePercentError.relaunchFailed("test")
        let updater = h.make()
        #expect(updater.noteLaunch() == "1.0")
        #expect(UpdateSectionContent(updater: updater).headline == OnePercentText.updated(to: "1.0"))
        await updater.checkNow()
        await updater.installAvailableUpdate()
        let content = UpdateSectionContent(updater: updater)
        #expect(content.headline == OnePercentText.installedVersion + " 1.2" && content.releasePage == nil)
    }

    /// A debug build with its own bundle ID could be replaced by a release in 0.2.2, and still can. Another app that takes its place cannot.
    @Test func aDebugIdentifierIsStillReplaced() async throws {
        for intruder in [false, true] {
            NetworkStub.reset()
            let release = try makeRelease("debug-id")
            defer { try? FileManager.default.removeItem(at: release.root) }
            try Fixture.makeApp(release.installed, version: "1.0", build: "1", marker: "old", extraInfo: ["CFBundleIdentifier": "com.example.testapp.debug"])
            serve(release)
            let h = harness(release)
            h.identifier = "com.example.testapp.debug"   // 2026-12-28 (#59): 실행 중인 앱의 ID — 디스크가 아니라 여기서 읽는다
            let updater = h.make()
            await updater.checkNow()
            var calls = 0
            updater.installGuard = {
                calls += 1
                if calls == 2, intruder {
                    _ = try? Fixture.makeApp(release.installed, version: "0.1", build: "1", marker: "other", extraInfo: ["CFBundleIdentifier": "com.example.other"])
                }
                return nil
            }
            await updater.installAvailableUpdate()
            #expect(Fixture.marker(release.installed) == (intruder ? "other" : "new") && updater.lastError?.code == (intruder ? "replaceFailed" : nil))
        }
    }

    /// 16: the app removed the stored values while OnePercent was suspended.
    @Test func resumeStartsFromWhatIsStored() async {
        NetworkStub.reset()
        let h = Harness()
        let updater = h.make()
        respond("1.1")
        await updater.checkNow()
        updater.setAutomaticChecksEnabled(false)
        #expect(updater.suspend())
        updater.resume()
        if case .available = updater.phase {} else { Issue.record("nothing changed, nothing forgotten: \(updater.phase)") }
        #expect(updater.suspend())
        for key in OnePercentUpdater.storedKeys(configuration: Fixture.configuration()) { h.store.removeObject(forKey: key) }
        updater.resume()
        #expect(updater.automaticChecksEnabled && updater.lastCheck == nil && updater.latestVersion == nil && updater.phase == .idle)
        #expect(!updater.presentation.showsInstallButton)
        await updater.checkNow(userInitiated: false)
        #expect(h.notices == ["1.1", "1.1"], "announced as if new")
    }

    /// 21: another error replaces the reason, but never turns it into "up to date".
    @Test func aRefusedVersionIsNeverUpToDate() async throws {
        NetworkStub.reset()
        let release = try makeRelease("not-up-to-date", info: ["LSMinimumSystemVersion": "28.0"])
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let h = harness(release)
        let updater = h.make()
        await updater.checkNow()
        await updater.installAvailableUpdate()
        let token = try #require(h.gate.begin("other"))
        await updater.checkNow()
        h.gate.finish(token)
        #expect(updater.lastError == .busy && updater.phase != .upToDate, "apps with their own screens read the phase")
        #expect(UpdateSectionContent(updater: updater).headline == OnePercentText.installedVersion + " 1.0")
    }

    /// 22: found without its ZIP by a user check, in a month that already had its automatic check.
    @Test func aMissingZipIsAskedForEveryHour() async {
        NetworkStub.reset()
        let h = Harness()
        let updater = h.make()
        respond("1.0")
        await updater.checkNow(userInitiated: false)
        respond("1.1", asset: false)
        h.now.addTimeInterval(60)
        await updater.checkNow()
        #expect(updater.lastError == .assetNotReady("1.1"))
        let relaunched = h.make()
        respond("1.1")
        h.now.addTimeInterval(3600)
        await relaunched.checkNow(userInitiated: false)
        #expect(h.notices == ["1.1"])
        let before = apiCount
        h.now.addTimeInterval(3600)
        await relaunched.checkNow(userInitiated: false)
        #expect(apiCount == before, "back to the schedule once it is there")
    }

    /// 23: the tag says 1.1.0, the app says 1.1.
    @Test func whatsNewLeadsToTheRealTag() async throws {
        NetworkStub.reset()
        let release = try makeRelease("real-tag")
        defer { try? FileManager.default.removeItem(at: release.root) }
        NetworkStub.set(ReleaseJSON.apiPath, .init(body: ReleaseJSON.body(tag: "1.1.0", size: release.zip.count, digest: release.digest)))
        NetworkStub.set(ReleaseJSON.assetPath("1.1.0"), .init(body: release.zip))
        let h = harness(release)
        let updater = h.make()
        await updater.checkNow()
        await updater.installAvailableUpdate()
        #expect(updater.lastError == nil)
        h.version = "1.1"
        let reopened = h.make()
        #expect(reopened.releasePageURL(forVersion: "1.1")?.absoluteString == "https://github.com/owner/TestApp/releases/tag/1.1.0")
        #expect(reopened.releasePageURL(forVersion: "1.0")?.absoluteString == "https://github.com/owner/TestApp/releases/tag/1.0")
    }

    /// 27: a folder that cannot be made is a file problem, not a network one.
    @Test func thePublishedCheckNamesFileProblems() async throws {
        NetworkStub.reset()
        let release = try makeRelease("no-folder")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let file = release.root.appendingPathComponent("not-a-folder")
        try Data().write(to: file)
        let report = await OnePercentReleaseCheck.checkPublished(configuration: Fixture.configuration(), checkSignature: false, previousVersion: nil,
                                                                 previousBuild: nil, session: NetworkStub.session().configuration, temporary: file)
        #expect(report.problems.count == 1 && report.problems[0].hasSuffix("(fileSystem)"), "\(report.problems)")
    }

    /// 29: stopping also ends an automatic check that is already waiting. A check the user asked for goes on.
    @Test func stoppingEndsAnAutomaticCheck() async {
        for userInitiated in [false, true] {
            NetworkStub.reset()
            let h = Harness()
            let updater = h.make()
            holdAnswer("1.1")
            let check = Task { await updater.checkNow(userInitiated: userInitiated) }
            await waitUntil { NetworkStub.isHolding }
            updater.stopAutomaticChecks()
            NetworkStub.release()
            await check.value
            #expect(h.notices == (userInitiated ? ["1.1"] : []) && (updater.lastCheck != nil) == userInitiated)
            #expect(updater.phase != .checking && updater.lastError == nil)
        }
    }

    /// 30: the body of an error answer is not the update.
    @Test func errorAnswersShowNoProgress() async throws {
        NetworkStub.reset()
        let url = URL(string: "https://github.com/owner/TestApp/x.zip")!
        for (status, reports) in [(503, false), (200, true)] {
            let calls = CallLog()
            NetworkStub.set(url.path, .init(status: status, body: Data(repeating: 1, count: 4000), chunkSize: 1000))
            _ = try await UpdateTransport.receive(URLRequest(url: url), configuration: NetworkStub.session().configuration, limit: 100_000,
                                                  allowedHosts: OnePercentConfiguration.githubHosts, progress: { _, _ in calls.add("x") })
            #expect(calls.all.isEmpty != reports, "HTTP \(status): \(calls.all.count)")
        }
    }

    /// 36: cancelled while the app was being asked the second time.
    @Test func cancellingInsideTheSecondQuestionCounts() async throws {
        NetworkStub.reset()
        let release = try makeRelease("cancel-guard")
        defer { try? FileManager.default.removeItem(at: release.root) }
        serve(release)
        let updater = harness(release).make()
        await updater.checkNow()
        var calls = 0
        updater.installGuard = { [unowned updater] in
            calls += 1
            if calls == 2 { updater.cancel() }
            return nil
        }
        await updater.installAvailableUpdate()
        #expect(calls == 2 && updater.lastError == .cancelled && Fixture.marker(release.installed) == "old")
    }

    /// 39: the longest bundle ID the settings allow installs like any other.
    @Test func theLongestBundleIdentifierInstalls() async throws {
        NetworkStub.reset()
        var configuration = Fixture.configuration()
        configuration.bundleIdentifier = "com.example." + String(repeating: "a", count: 243)
        #expect(configuration.problems.isEmpty && configuration.bundleIdentifier.count == 255)
        let identifier = ["CFBundleIdentifier": configuration.bundleIdentifier]
        let release = try makeRelease("long-id", info: identifier)
        defer { try? FileManager.default.removeItem(at: release.root) }
        try Fixture.makeApp(release.installed, version: "1.0", build: "1", marker: "old", extraInfo: identifier)
        serve(release)
        let h = harness(release)
        let updater = h.make(configuration)
        await updater.checkNow()
        await updater.installAvailableUpdate()
        #expect(updater.lastError == nil && Fixture.marker(release.installed) == "new" && leftovers(release).isEmpty)
        let left = h.temporary.appendingPathComponent(updater.workPrefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        #expect(UpdateReplacement.removeLeftovers(installedApp: release.installed, workPrefix: updater.workPrefix, temporaryDirectory: h.temporary,
                                                  olderThan: 0) == 1, "cleanup finds the shortened name")
    }

    /// 20: a switch that would do nothing is not shown.
    @Test func manualAppsHaveNoSwitch() {
        let h = Harness()
        func height(_ schedule: CheckSchedule, _ shows: Bool) -> CGFloat {
            ImageRenderer(content: OnePercentUpdateSection(updater: h.make(Fixture.configuration(schedule: schedule)), showsAutomaticChecksSwitch: shows)
                .frame(width: 420)).nsImage?.size.height ?? 0
        }
        #expect(height(.manual, true) == height(.manual, false) && height(.monthly, true) > height(.monthly, false))
    }
}
