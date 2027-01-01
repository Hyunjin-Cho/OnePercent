import Foundation
import Security
import Testing
@testable import OnePercent

@Suite struct PrivacyTests {
    @Test func requestsNeverUseStoredCredentials() {
        let config = OnePercentUpdater.sessionConfiguration()
        #expect(config.urlCredentialStorage == nil)
        #expect(config.httpCookieStorage == nil)
        let hosts = OnePercentConfiguration.githubHosts
        for address in ["https://name@github.com/a", "https://name:example@api.github.com/b",
                        "https://name@release-assets.githubusercontent.com/c"] {
            #expect(!ReleaseDecision.isAllowedURL(URL(string: address)!, hosts: hosts))
        }
        #expect(ReleaseDecision.display("/download?key=example") == "?")
        #expect(ReleaseDecision.display("https://name:example@github.com/file?key=example") == "https://github.com")
        #expect(ReleaseDecision.display("https://example%2Fsecret.github.com/") == "?")
    }

    @Test func stagedCopyRequiresNotarization() {
        let text = UpdateDecision.installRequirement(UpdateDecision.codeRequirement(bundleIdentifier: Fixture.bundleID, team: Fixture.team))
        #expect(text == UpdateDecision.codeRequirement(bundleIdentifier: Fixture.bundleID, team: Fixture.team) + " and notarized")
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
    }

    @Test @MainActor func launchRecoveryRequiresTrustedCodeAndATemporaryError() async throws {
        let root = try Fixture.temporaryRoot("launch-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try Fixture.signedApp(root.appendingPathComponent("TestApp.app"), version: "1.1", build: "2")
        let expected = "identifier \"\(Fixture.bundleID)\""
        var attempts = 0
        try await OnePercentUpdater.openWithRecovery(app, requirement: expected) { _ in
            attempts += 1
            if attempts == 1 { throw POSIXError(.EBUSY) }
        }
        #expect(attempts == 2)
        for (code, requirement) in [(POSIXErrorCode.EACCES, expected), (.EBUSY, "never")] {
            attempts = 0
            do {
                try await OnePercentUpdater.openWithRecovery(app, requirement: requirement) { _ in
                    attempts += 1
                    throw POSIXError(code)
                }
                Issue.record("expected a launch failure")
            } catch { #expect((error as? POSIXError)?.code == code) }
            #expect(attempts == 1)
        }
    }

    @Test func releaseCheckWarnsWithoutPrintingThePath() throws {
        let root = try Fixture.temporaryRoot("path-warning")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try Fixture.makeApp(root.appendingPathComponent("TestApp.app"), version: "1.1", build: "2",
                                      marker: String(repeating: "a", count: 65533) + "/Users/example-user/Build/app.o",
                                      extraInfo: ["CFBundleExecutable": Fixture.appName])
        let zip = root.appendingPathComponent("TestApp_1.1.zip")
        try #require(Fixture.zip(app, to: zip))
        let report = OnePercentReleaseCheck.check(zip: zip, tag: "1.1", configuration: Fixture.configuration(), checkSignature: false)
        #expect(report.problems.isEmpty)
        #expect(report.warnings.contains { $0.contains("home path") })
        #expect(!report.warnings.contains { $0.contains("example-user") })
        try Data("/Users/".utf8).write(to: app.appendingPathComponent("Contents/MacOS/\(Fixture.appName)"))
        #expect(!OnePercentReleaseCheck.containsUserPath(in: app))
    }
}
