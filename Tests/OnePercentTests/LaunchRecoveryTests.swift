import Darwin
import Foundation
import Testing
@testable import OnePercent

@Suite struct LaunchRecoveryTests {
    @Test func explicitLoaderFailureOnly() {
        #expect(LaunchRecovery.shouldRestore(POSIXError(.ENOEXEC)))
        #expect(LaunchRecovery.shouldRestore(CocoaError(.executableNotLoadable)))
        #expect(!LaunchRecovery.shouldRestore(POSIXError(.EACCES)))
        #expect(!LaunchRecovery.shouldRestore(POSIXError(.ETIMEDOUT)))
        #expect(!LaunchRecovery.shouldRestore(CocoaError(.userCancelled)))
        #expect(!LaunchRecovery.shouldRestore(OnePercentError.quitCancelled))
        #expect(!LaunchRecovery.shouldRestore(OnePercentError.relaunchFailed("unknown")))
    }

    @Test(arguments: ["restore", "replaced", "modified", "wrong signer", "no backup"])
    func signedCopy(_ variant: String) throws {
        let root = try Fixture.temporaryRoot("recovery")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let installed = try Fixture.signedApp(root.appendingPathComponent("Applications/TestApp.app"), version: "1.0", build: "1")
        let incoming = try Fixture.signedApp(root.appendingPathComponent("incoming/TestApp.app"), version: "1.1", build: "2")
        let identity = VerifiedIdentity(bundleID: Fixture.bundleID, version: "1.1", build: "2")
        let requirement = "identifier \"\(Fixture.bundleID)\""
        let backup = try UpdateReplacement.replaceAtomically(destination: installed,
            with: VerifiedUpdate(app: incoming, identity: identity), requirement: requirement, retainPrevious: variant != "no backup")
        try #require(UpdateReplacement.copyMatchesIdentity(at: installed, identity: identity))
        if variant == "no backup" { #expect(backup == nil); return }
        let recovery = try #require(backup)
        defer { recovery.discard() }
        #expect(UpdateReplacement.removeLeftovers(installedApp: installed, workPrefix: "unused-", temporaryDirectory: root,
                                                  now: Date().addingTimeInterval(900)) == 0)
        if variant == "replaced" {
            try fm.moveItem(at: installed, to: root.appendingPathComponent("saved.app"))
            try fm.copyItem(at: incoming, to: installed)
        } else if variant == "modified" {
            try Data("modified".utf8).write(to: recovery.snapshot.appendingPathComponent("Contents/Resources-added"))
        }
        let accepted = recovery.restore(at: installed, requirement: variant == "wrong signer" ? "never" : requirement)
        #expect(accepted == (variant == "restore"))
        #expect(UpdateReplacement.copyMatchesIdentity(at: installed, identity: identity) == (variant != "restore"))
        if accepted {
            #expect(UpdateReplacement.copyMatchesIdentity(at: installed, identity: recovery.previous))
            #expect(!recovery.restore(at: installed, requirement: requirement))
        }
    }
}

// Explicit opt-in. Use two local, notarized TestApp bundles. No real installation or launch.
// This lives in the serialized network suite so the fake GitHub response cannot affect other tests.
extension NetworkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONEPERCENT_RECOVERY_DIST"] != nil))
    func notarizedLaunchRecovery() async throws {
        let dist = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ONEPERCENT_RECOVERY_DIST"]))
        let original = dist.appendingPathComponent("2.4/OnePercentTestApp.app")
        let team = try #require(BundleTrust.teamIdentifier(at: original))
        let bundleID = "com.example.OnePercentTestApp"
        let configuration = OnePercentConfiguration(repository: Fixture.repository, teamIdentifier: team,
            bundleIdentifier: bundleID, appName: "OnePercentTestApp", assetName: { "TestApp_\($0).zip" }, installLocation: .inPlace)
        let root = try Fixture.temporaryRoot("recovery-live")
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = root.appendingPathComponent("OnePercentTestApp.app")
        try FileManager.default.copyItem(at: original, to: installed)
        let zip = try Data(contentsOf: dist.appendingPathComponent("2.5/OnePercentTestApp_2.5.zip"))
        NetworkStub.reset()
        defer { NetworkStub.reset() }
        serve(Release(root: root, installed: installed, zip: zip), tag: "2.5")
        var environment = OnePercentUpdater.Environment.live
        environment.currentVersion = { _ in "2.4" }
        environment.currentBuild = { "24" }
        environment.currentIdentifier = { bundleID }
        environment.runningBundleURL = { installed }
        environment.temporaryDirectory = root
        environment.adminReplace = { _ in throw OnePercentError.administratorInstallDisabled }
        var attempted = false
        environment.relaunch = { target in
            attempted = true
            #expect(UpdateDecision.installedApp(at: target, configuration: configuration)?.version == "2.5")
            throw POSIXError(.ENOEXEC)
        }
        environment.finishRelaunch = { Issue.record("should not terminate") }
        let store = MemoryStore()
        store.set("2.4", forKey: keys.installedTag)
        let updater = OnePercentUpdater(configuration: configuration, store: store, session: NetworkStub.session(),
                                        now: { Date() }, gate: nil, environment: environment)
        await updater.checkNow()
        await updater.installAvailableUpdate()
        #expect(attempted)
        #expect(updater.lastError == .placeFailedRestored)
        #expect(updater.installedThisRun == nil)
        #expect(store.object(forKey: keys.installedTag) as? String == "2.4")
        #expect(UpdateDecision.installedApp(at: installed, configuration: configuration)?.version == "2.4")
        #expect(try BundleChecks.live.notarizationAccepted(installed))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["OnePercentTestApp.app"])
    }
}
