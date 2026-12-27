import Foundation

/// Why a check or an install did not happen. ``code`` is stable for logs and tests; the description is localized.
///
/// 2026-11-20: 하늘키보드는 한국어 문장을 오류 값에 바로 넣었다. 여기서는 값(코드)과 문장(29개 언어)을 나눴다.
public enum OnePercentError: Error, Equatable, Sendable {
    case badConfiguration(String)
    case network(String)
    case httpStatus(Int)
    case rateLimited
    case noRelease(String)
    case redirectBlocked(String)
    case malformedResponse
    case responseTooLarge(Int)
    /// A newer tag exists but its ZIP is not attached (yet).
    case assetNotReady(String)
    case badSize(Int)
    case sizeMismatch(expected: Int, actual: Int)
    /// The file's SHA-256 is not the one GitHub published for the asset.
    case digestMismatch
    case extractFailed(String)
    case archiveRejected(ArchiveProblem)
    case verificationFailed([VerificationFailure])
    case notAtRequiredLocation(required: String, running: String)
    case translocated
    case readOnlyVolume
    /// Another update, or an operation the app registered on the shared ``OperationGate``, is running.
    case busy
    /// The app's ``OnePercentUpdater/installGuard`` refused, with the app's own (already localized) reason.
    case blocked(String)
    case cancelled
    case replaceFailed(String)
    case stagingUnsafe
    case copyChanged
    case placeFailedRestored
    case replaceRecoveryFailed(reason: String, backupPath: String, destinationPath: String)
    case relaunchFailed(String)
    /// The new version opened, but this copy of the app refused to quit (`applicationShouldTerminate`).
    case quitCancelled
    /// A file operation failed (for example a full disk).
    case fileSystem(String)
    /// Replacing this copy needs an administrator password, and ``OnePercentConfiguration/allowsAdministratorInstall`` is off.
    case administratorInstallDisabled
    /// The new version's `LSMinimumSystemVersion` is above this Mac's macOS. Nothing was installed, and checks do not offer
    /// this version again on this Mac until macOS is new enough.
    case requiresNewerSystem(version: String, minimum: String, running: String)
    /// The new version has no code for this Mac's processor. Nothing was installed, and checks do not offer it again here.
    case unsupportedProcessor(version: String)

    /// A stable identifier, for logs and tests.
    public var code: String {
        switch self {
        case .badConfiguration: "badConfiguration"
        case .network: "network"
        case .httpStatus: "httpStatus"
        case .rateLimited: "rateLimited"
        case .noRelease: "noRelease"
        case .redirectBlocked: "redirectBlocked"
        case .malformedResponse: "malformedResponse"
        case .responseTooLarge: "responseTooLarge"
        case .assetNotReady: "assetNotReady"
        case .badSize: "badSize"
        case .sizeMismatch: "sizeMismatch"
        case .digestMismatch: "digestMismatch"
        case .extractFailed: "extractFailed"
        case .archiveRejected: "archiveRejected"
        case .verificationFailed: "verificationFailed"
        case .notAtRequiredLocation: "notAtRequiredLocation"
        case .translocated: "translocated"
        case .readOnlyVolume: "readOnlyVolume"
        case .busy: "busy"
        case .blocked: "blocked"
        case .cancelled: "cancelled"
        case .replaceFailed: "replaceFailed"
        case .stagingUnsafe: "stagingUnsafe"
        case .copyChanged: "copyChanged"
        case .placeFailedRestored: "placeFailedRestored"
        case .replaceRecoveryFailed: "replaceRecoveryFailed"
        case .relaunchFailed: "relaunchFailed"
        case .quitCancelled: "quitCancelled"
        case .fileSystem: "fileSystem"
        case .administratorInstallDisabled: "administratorInstallDisabled"
        case .requiresNewerSystem: "requiresNewerSystem"
        case .unsupportedProcessor: "unsupportedProcessor"
        }
    }
}

extension OnePercentError {
    /// ``code`` plus what failed inside it — `verificationFailed: notSignedByTeam, notarizationRejected`,
    /// `archiveRejected: outsideApp`, `httpStatus: 503`. ``OnePercentText/error(_:)`` shows it after the message, so a
    /// screenshot in any language tells you what happened.
    /// 2026-11-24 (#35): `code` 는 로그에만 남았다 — 태국어·핀란드어 화면 캡처로는 무슨 오류인지 개발자가 읽을 수 없었다.
    public var diagnosticCode: String {
        switch self {
        case .verificationFailed(let failures) where !failures.isEmpty: "\(code): \(failures.map(\.code).joined(separator: ", "))"
        case .archiveRejected(let problem): "\(code): \(problem.code)"
        case .httpStatus(let status): "\(code): \(status)"
        default: code
        }
    }
}

extension OnePercentError: LocalizedError {
    /// The message alone, in your app's language (no code — ``OnePercentText/error(_:)`` adds it).
    public var errorDescription: String? { message(L10n.current) }

    func message(_ t: L10n.Table) -> String {
        switch self {
        case .badConfiguration(let reason): t.text("error.badConfiguration", reason)
        case .network(let reason): t.text("error.network", reason)
        case .httpStatus(let code): t.text("error.httpStatus", String(code))
        case .rateLimited: t.text("error.rateLimited")
        case .noRelease(let repository): t.text("error.noRelease", repository)
        case .redirectBlocked(let target): t.text("error.redirectBlocked", target)
        case .malformedResponse: t.text("error.malformedResponse")
        case .responseTooLarge(let limit): t.text("error.responseTooLarge", t.bytes(limit))
        case .assetNotReady(let version): t.text("error.assetNotReady", version)
        case .badSize(let size): t.text("error.badSize", t.bytes(size))
        case .sizeMismatch(let expected, let actual): t.text("error.sizeMismatch", t.exactBytes(expected), t.exactBytes(actual))
        case .digestMismatch: t.text("error.digestMismatch")
        case .extractFailed(let reason): t.text("error.extractFailed", reason)
        case .archiveRejected(let problem): t.text("error.archiveRejected", problem.message(t))
        case .verificationFailed(let failures):
            t.text("error.verificationFailed", failures.map { $0.message(t) }.joined(separator: t.text("list.separator")))
        case .notAtRequiredLocation(let required, let running): t.text("error.notAtRequiredLocation", required, running)
        case .translocated: t.text("error.translocated")
        case .readOnlyVolume: t.text("error.readOnlyVolume")
        case .busy: t.text("error.busy")
        case .blocked(let reason): reason
        case .cancelled: t.text("error.cancelled")
        case .replaceFailed(let reason): t.text("error.replaceFailed", reason)
        case .stagingUnsafe: t.text("error.stagingUnsafe")
        case .copyChanged: t.text("error.copyChanged")
        case .placeFailedRestored: t.text("error.placeFailedRestored")
        case .replaceRecoveryFailed(let reason, let backup, let destination):
            t.text("error.replaceRecoveryFailed", backup, destination, reason)
        case .relaunchFailed(let reason): t.text("error.relaunchFailed", reason)
        case .quitCancelled: t.text("error.quitCancelled")
        case .fileSystem(let reason): t.text("error.fileSystem", reason)
        case .administratorInstallDisabled: t.text("error.administratorInstallDisabled")
        case .requiresNewerSystem(let version, let minimum, let running): t.text("error.requiresNewerSystem", version, minimum, running)
        case .unsupportedProcessor(let version): t.text("error.unsupportedProcessor", version)
        }
    }
}

/// One failed check on the downloaded app.
public enum VerificationFailure: Equatable, Sendable {
    case bundleIdentifierMismatch
    case notSignedByTeam
    case codeSignatureInvalid
    case notarizationRejected
    case versionNotHigher
    /// `CFBundleVersion` did not increase.
    case buildNotHigher
    /// `CFBundleVersion` of the running or the downloaded app could not be read as a build number.
    case buildUnreadable
    case releaseMismatch(bundleVersion: String?, releaseVersion: String)
    case versionUnreadable
    case notARealFolder
    case copyChanged

    /// A stable identifier — the case name.
    public var code: String {
        switch self {
        case .bundleIdentifierMismatch: "bundleIdentifierMismatch"
        case .notSignedByTeam: "notSignedByTeam"
        case .codeSignatureInvalid: "codeSignatureInvalid"
        case .notarizationRejected: "notarizationRejected"
        case .versionNotHigher: "versionNotHigher"
        case .buildNotHigher: "buildNotHigher"
        case .buildUnreadable: "buildUnreadable"
        case .releaseMismatch: "releaseMismatch"
        case .versionUnreadable: "versionUnreadable"
        case .notARealFolder: "notARealFolder"
        case .copyChanged: "copyChanged"
        }
    }

    func message(_ t: L10n.Table) -> String {
        switch self {
        case .bundleIdentifierMismatch: t.text("verify.bundleIdentifier")
        case .notSignedByTeam: t.text("verify.team")
        case .codeSignatureInvalid: t.text("verify.codesign")
        case .notarizationRejected: t.text("verify.notarization")
        case .versionNotHigher: t.text("verify.notHigher")
        case .buildNotHigher: t.text("verify.buildNotHigher")
        case .buildUnreadable: t.text("verify.buildUnreadable")
        case .releaseMismatch(let bundle, let release): t.text("verify.releaseMismatch", bundle ?? t.text("verify.unknownValue"), release)
        case .versionUnreadable: t.text("verify.unreadable")
        case .notARealFolder: t.text("verify.notFolder")
        case .copyChanged: t.text("verify.copyChanged")
        }
    }
}

extension ArchiveProblem {
    /// A stable identifier — the case name.
    public var code: String {
        switch self {
        case .unreadableListing: "unreadableListing"
        case .empty: "empty"
        case .tooManyEntries: "tooManyEntries"
        case .tooLarge: "tooLarge"
        case .outsideApp: "outsideApp"
        case .linkedEntry: "linkedEntry"
        case .unexpectedTopLevel: "unexpectedTopLevel"
        case .extractedTooLarge: "extractedTooLarge"
        case .extractedTooManyItems: "extractedTooManyItems"
        case .extractionTimedOut: "extractionTimedOut"
        case .escapingLink: "escapingLink"
        case .missingApp: "missingApp"
        }
    }

    /// 2026-12-27 (#57): 1 MB·1초보다 작은 상한이 "0" 으로 보였다.
    private static func amount(_ value: UInt64) -> String { value == 0 ? "< 1" : String(value) }

    func message(_ t: L10n.Table) -> String {
        switch self {
        case .unreadableListing: t.text("archive.unreadable")
        case .empty: t.text("archive.empty")
        case .tooManyEntries(let count, let max): t.text("archive.tooManyEntries", String(count), String(max))
        case .tooLarge(let mb): t.text("archive.tooLarge", Self.amount(mb))
        case .outsideApp(let app): t.text("archive.outsideApp", app)
        case .linkedEntry(let app): t.text("archive.linkedEntry", app)
        case .unexpectedTopLevel(let app, let count): t.text("archive.unexpectedTopLevel", app, String(count))
        case .extractedTooLarge(let mb): t.text("archive.extractedTooLarge", Self.amount(mb))
        case .extractedTooManyItems(let max): t.text("archive.extractedTooManyItems", String(max))
        case .extractionTimedOut(let seconds): t.text("archive.timedOut", Self.amount(UInt64(max(0, seconds))))
        case .escapingLink(let app): t.text("archive.escapingLink", app)
        case .missingApp(let app): t.text("archive.missingApp", app)
        }
    }
}
