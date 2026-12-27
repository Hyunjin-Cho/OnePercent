import Foundation

/// Everything OnePercent needs to know about your app and where its releases live.
///
/// ```swift
/// let configuration = OnePercentConfiguration(
///     repository: "you/YourApp",
///     teamIdentifier: "ABCDE12345",
///     bundleIdentifier: "com.example.yourapp",
///     appName: "YourApp")
/// ```
///
/// Only those four are required. The release ZIP must be named `YourApp_<tag>.zip` by default and contain
/// `YourApp.app` at its top level (`ditto -c -k --norsrc --keepParent YourApp.app YourApp_<tag>.zip`).
public struct OnePercentConfiguration: Sendable {
    /// GitHub `owner/name` whose **latest** release is checked. Drafts and pre-releases are ignored.
    public var repository: String
    /// The 10-character Apple Team ID that signs your Developer ID builds. A download signed by anyone else is refused.
    public var teamIdentifier: String
    /// The bundle identifier the downloaded app must have.
    public var bundleIdentifier: String
    /// Your app's name without `.app`. The release ZIP must contain exactly `<appName>.app` at its top level.
    public var appName: String

    /// How versions are read and ordered. Default: ``VersionScheme/numeric`` (`1.0`, `1.2.3`, `2026.11.17`).
    public var versionScheme: VersionScheme
    /// Text in front of the version in your release tags, such as `"v"` for `v1.2.0`. Default: none.
    public var tagPrefix: String
    /// The release asset file name for a tag. `nil` (default) means `<appName>_<tag>.zip`.
    /// GitHub renames uploaded files whose names have anything other than ASCII letters, digits, `.`, `-` and `_`
    /// (measured 2026-11-22: `Café_1.6.zip` → `Cafe_1.6.zip`, `닦아_1.6.zip` → `_1.6.zip`, `My App (Beta)_1.6.zip` → `My.App.Beta._1.6.zip`).
    /// If your app's name has such characters, set this to a plain name — ``problems`` reports it otherwise.
    public var assetName: (@Sendable (_ tag: String) -> String)?
    /// An optional Info.plist key whose string value is appended to `CFBundleShortVersionString` to form the
    /// public version (for example `_hotfix1`). Info.plist is covered by the code signature, so the value can be trusted.
    public var versionSuffixInfoKey: String?
    /// Also require `CFBundleVersion` (the build number) to increase. Default: `true`.
    public var requireBuildIncrease: Bool

    /// How often the background check runs. Default: ``CheckSchedule/monthly``.
    public var schedule: CheckSchedule
    /// Whether background checks are on before the user ever touches the switch. Default: `true`.
    /// Background checks only *tell* the user — installing always needs a button press.
    public var automaticChecksByDefault: Bool
    /// Where the app must be for an in-app install. Default: ``InstallLocation/inPlace``.
    public var installLocation: InstallLocation
    /// Prefix for the keys OnePercent stores in `UserDefaults`. Default: `"OnePercent."`.
    /// The full list is ``OnePercentUpdater/storedKeys(configuration:)`` — remove them when your app resets itself.
    public var defaultsKeyPrefix: String
    /// The `User-Agent` header. Default: `<appName>/<installed version>`.
    public var userAgent: String?
    /// Size and time limits for the download and the archive.
    public var limits: Limits
    /// Hosts that requests and redirects may reach. HTTPS only. `*.example.com` allows every host below `example.com`.
    /// The release ZIP's own address must still be `github.com/<repository>/releases/download/…`; this list is about where
    /// GitHub may redirect it.
    public var allowedHosts: Set<String>
    /// Allow the administrator-password install (an app the user cannot write, for example installed with `sudo` or used
    /// from a standard account). Default: `false`.
    /// 2026-11-20 오너 결정(A): 보안 리뷰 P1-1 수정은 넣었지만 실제 Mac 의 암호 창으로 아직 해 보지 않았다 — 실기기 확인
    /// (docs/MANUAL-TEST.md 2·3번) 전까지 기본으로 끈다. 꺼져 있으면 앱 안 설치 대신 릴리스 페이지에서 직접 바꾸라고 안내한다.
    public var allowsAdministratorInstall: Bool
    /// A repository to use **instead** of ``repository`` while testing. Set it only inside your own `#if DEBUG`;
    /// OnePercent also ignores it unless it was itself built for debugging. Signature, notarization and version checks still apply.
    /// 2026-11-20 (PR #1 보안 리뷰 P3-6): 예전엔 UserDefaults 키 두 개로 켰다 — 같은 사용자 코드가 `defaults write`(전역 도메인 포함)로
    /// 저장소를 돌릴 수 있었다. 이제는 앱이 코드로만 켠다.
    public var testRepository: String?

    public init(
        repository: String,
        teamIdentifier: String,
        bundleIdentifier: String,
        appName: String,
        versionScheme: VersionScheme = .numeric,
        tagPrefix: String = "",
        assetName: (@Sendable (_ tag: String) -> String)? = nil,
        versionSuffixInfoKey: String? = nil,
        requireBuildIncrease: Bool = true,
        schedule: CheckSchedule = .monthly,
        automaticChecksByDefault: Bool = true,
        installLocation: InstallLocation = .inPlace,
        defaultsKeyPrefix: String = "OnePercent.",
        userAgent: String? = nil,
        limits: Limits = .standard,
        allowedHosts: Set<String> = OnePercentConfiguration.githubHosts
    ) {
        self.repository = repository
        self.teamIdentifier = teamIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.versionScheme = versionScheme
        self.tagPrefix = tagPrefix
        self.assetName = assetName
        self.versionSuffixInfoKey = versionSuffixInfoKey
        self.requireBuildIncrease = requireBuildIncrease
        self.schedule = schedule
        self.automaticChecksByDefault = automaticChecksByDefault
        self.installLocation = installLocation
        self.defaultsKeyPrefix = defaultsKeyPrefix
        self.userAgent = userAgent
        self.limits = limits
        self.allowedHosts = allowedHosts
        self.testRepository = nil
        self.allowsAdministratorInstall = false
    }

    /// GitHub's API host, the release page host and every host below `githubusercontent.com` (where release downloads redirect).
    /// 2026-09-21 실측(하늘키보드): `github.com/…/releases/download/…` → 302 → `release-assets.githubusercontent.com`.
    /// 2026-11-24 (#36): 자산 CDN 두 이름(`objects.`·`release-assets.`)만 적어 두면, GitHub 가 세 번째 이름으로 옮길 때 나간 앱 전부가
    /// 내려받지 못한다. 하위 호스트 전체로 넓혔다 — 자산 주소 자체는 여전히 github.com 의 저장소 경로여야 하고(selectAsset),
    /// 무엇이 설치되는지는 서명·공증 검사가 정한다.
    public static let githubHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "*.githubusercontent.com",
    ]

    /// The `.example.com` part of a `*.example.com` entry, or `nil` when the entry is not a wildcard.
    static func wildcardSuffix(_ entry: String) -> String? {
        guard entry.hasPrefix("*.") else { return nil }
        return String(entry.dropFirst(1)).lowercased()
    }

    /// An allowed-host entry: a lowercase host name, or `*.` followed by one with at least two labels (`*.com` is too wide).
    static func isValidHostEntry(_ entry: String) -> Bool {
        let name = entry.hasPrefix("*.") ? String(entry.dropFirst(2)) : entry
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard !name.isEmpty, name.count <= 253, labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 }),
              name.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "." || $0 == "-") }) else { return false }
        return !entry.hasPrefix("*.") || labels.count >= 2
    }

    /// The `.app` folder name inside the release ZIP.
    public var appFolderName: String { appName + ".app" }

    /// The asset file name OnePercent downloads for `tag`.
    public func assetFileName(forTag tag: String) -> String {
        assetName?(tag) ?? "\(appName)_\(tag).zip"
    }

    /// Problems that make the configuration unusable. Empty means valid.
    /// OnePercent refuses to check or install while this is not empty.
    public var problems: [String] {
        var list: [String] = []
        if !Self.isValidRepository(repository) { list.append("repository must be owner/name") }
        // 2026-12-27 (#57): 배포 빌드는 testRepository 를 쓰지 않는다 — 쓰지 않는 값 때문에 실제 업데이트가 막히지 않게 검사도 같은 조건에서만 한다.
        #if DEBUG
        if let testRepository, !Self.isValidRepository(testRepository) { list.append("testRepository must be owner/name") }
        #endif
        if !Self.isValidTeam(teamIdentifier) { list.append("teamIdentifier must be 10 uppercase letters or digits") }
        if !Self.isValidBundleIdentifier(bundleIdentifier) { list.append("bundleIdentifier has unsupported characters") }
        if !Self.isValidAppName(appName) { list.append("appName must be a plain file name") }
        // 2026-11-22 (#18): GitHub 가 바꿔 올리는 이름이면 기본 자산 이름을 영영 찾지 못한다("설치 파일 준비 안 됨"만 반복) — 미리 알린다.
        if assetName == nil, !appName.allSatisfy(Self.isTagCharacter) {
            list.append("appName has characters GitHub changes in uploaded file names — set assetName to a name of ASCII letters, digits, '.', '-', '_'")
        }
        if tagPrefix.contains(where: { !Self.isTagCharacter($0) }) { list.append("tagPrefix has unsupported characters") }
        if allowedHosts.isEmpty { list.append("allowedHosts is empty") }
        if let bad = allowedHosts.sorted().first(where: { !Self.isValidHostEntry($0) }) {
            list.append("allowedHosts entry \"\(bad)\" must be a lowercase host name, or *. and a name with at least two labels")
        }
        if limits.maxAssetBytes <= 0 || limits.maxMetadataBytes <= 0 { list.append("limits must be positive") }
        // 2026-12-27 (#57): 0·음수는 여기서 알린다. 예전엔 통과해서, 받은 뒤에 늘 거부됐다. 무한대 초(제한 없음)는 예전처럼 된다.
        // 확인 간격은 여기서 막지 않는다 — 간격 하나 때문에 [지금 확인]과 설치까지 막히면, 이미 나간 앱을 고칠 길이 없다(배포 전 리뷰).
        let archive = limits.archive
        if archive.entries <= 0 || archive.bytes == 0 || !(archive.seconds > 0) { list.append("limits.archive must be positive") }
        return list
    }

    // MARK: - Validation rules (values are inserted into URLs, code requirements and a shell script)

    /// `owner/name`, each part ASCII letters, digits, `-`, `_` or `.`, not `.` or `..`.
    static func isValidRepository(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 100, part != ".", part != "..",
                  part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") })
            else { return false }
        }
        return true
    }

    /// Apple Team IDs are 10 uppercase ASCII letters or digits. Anything else could change the meaning of a code requirement.
    static func isValidTeam(_ team: String) -> Bool {
        team.utf8.count == 10 && team.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
    }

    /// Reverse-DNS letters, digits, `.` and `-` only — no quotes, spaces or control characters.
    static func isValidBundleIdentifier(_ identifier: String) -> Bool {
        !identifier.isEmpty && identifier.count <= 255 && !identifier.hasPrefix(".") && !identifier.hasSuffix(".")
            && identifier.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    /// A single file name: no `/`, `\`, NUL, newline, leading `.` or `..`.
    /// 2026-12-28 (#59): `\` 는 여기서 통과하고 ZIP 검사(`UpdateArchive.isInsideApp`)에서 늘 거부됐다. 바이트로 본다 — 글자 단위로는
    /// `\r\n` 이나 결합 문자가 붙은 `/` 가 다른 한 글자로 읽혀 지나갔다.
    static func isValidAppName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && !name.hasPrefix(".")
            && !name.utf8.contains { $0 == 0x2F || $0 == 0x5C || $0 == 0 || $0 == 0x0A || $0 == 0x0D }
    }

    /// Why apps could never pick an asset with this name, or `nil` when they can. The updater, the check before uploading and
    /// the check after publishing all use it. 2026-12-27 (#57): 앱만 거르던 이름이 올리기 전 검사는 통과했다.
    static func assetNameProblem(_ name: String) -> String? {
        if name.isEmpty { return "the asset name is empty" }
        if name.contains("/") { return "the asset name \(name) has a slash" }
        if name.hasPrefix(".") { return "the asset name \(name) starts with a dot" }
        return nil
    }

    static func isTagCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "." || character == "-" || character == "_")
    }
}

/// How often the background check asks GitHub.
public enum CheckSchedule: Sendable, Equatable {
    /// Once per calendar month: the first time the app is running on or after the 1st (local time).
    case monthly
    /// Once every 7 days.
    case weekly
    /// Once every 24 hours.
    case daily
    /// Once every given number of seconds. Anything under an hour — also zero or less — counts as one hour. With `.infinity`
    /// only the very first check runs — again every hour until one succeeds, or while a newer release still lacks its ZIP. Use
    /// ``manual`` for no background checks at all.
    case every(TimeInterval)
    /// Never in the background. Only ``OnePercentUpdater/checkNow(userInitiated:showNotice:)`` asks.
    case manual
}

/// Where the app must be running from for an in-app install.
public enum InstallLocation: Sendable, Equatable {
    /// Replace the running app wherever it is — as long as macOS is not running it from a temporary,
    /// read-only copy (App Translocation) or from a read-only disk such as a disk image.
    case inPlace
    /// Only when running as `/Applications/<appName>.app` (not a subfolder, not renamed).
    case applicationsFolder
}

/// Size and time limits. The defaults leave several times the room a typical app needs.
public struct Limits: Sendable, Equatable {
    /// Largest release ZIP accepted, enforced while downloading.
    public var maxAssetBytes: Int
    /// Largest GitHub release JSON accepted.
    public var maxMetadataBytes: Int
    /// Limits while unpacking the ZIP.
    public var archive: ArchiveLimits

    public init(maxAssetBytes: Int, maxMetadataBytes: Int, archive: ArchiveLimits) {
        self.maxAssetBytes = maxAssetBytes
        self.maxMetadataBytes = maxMetadataBytes
        self.archive = archive
    }

    /// 500 MiB download, 2 MiB metadata, ``ArchiveLimits/standard``. Small apps may tighten these.
    /// 2026-11-20: 하늘키보드는 200 MiB 였다. 여러 앱이 쓰는 기본값이라 넓혔다(Electron 류 앱의 ZIP 은 수백 MB).
    public static let standard = Limits(maxAssetBytes: 500 * 1024 * 1024, maxMetadataBytes: 2 * 1024 * 1024, archive: .standard)
}

/// Limits while unpacking. The ZIP's own size fields cannot be trusted, so these are measured on disk during extraction.
///
/// 근거(2026-11-13 하늘키보드 실측, 후보 111 ZIP): 항목 221개, 풀린 크기 81,828,760바이트, `ditto -x -k` 0.20초.
/// 2026-11-20: 하늘키보드 상한(2,000개·512 MiB·120초)을 그대로 쓰니 실제 Developer ID 앱(Ghostty 1.4.0, 항목 2,283개)이 거부됐다.
/// 여러 앱이 쓰는 기본값이라 넓혔다. 디스크를 채우는 압축 폭탄은 여전히 2 GiB 에서 멈춘다.
public struct ArchiveLimits: Sendable, Equatable {
    /// Most entries in the ZIP listing and most items on disk while unpacking.
    public var entries: Int
    /// Most bytes on disk while unpacking.
    public var bytes: UInt64
    /// Longest time unpacking may take.
    public var seconds: TimeInterval

    public init(entries: Int, bytes: UInt64, seconds: TimeInterval) {
        self.entries = entries
        self.bytes = bytes
        self.seconds = seconds
    }

    /// 50,000 entries, 2 GiB, 300 seconds.
    public static let standard = ArchiveLimits(entries: 50_000, bytes: 2 * 1024 * 1024 * 1024, seconds: 300)
}
