// onepercent-check — checks a release ZIP with the same code the updater runs, before you upload it.
// 2026-11-20 (PR #1 코드 리뷰 P3-18 반영: 규칙 오타 거부, 이전 릴리스와의 상승 검사, 접미어 키, --help).
// 2026-11-22 (#20): 앱이 바꾼 설정(상한·자산 이름·빌드 규칙)을 넘길 옵션을 더했다 — 기본값으로만 보면 '사용자 Mac 과 같은 검사'가
// 아니었다(더 엄격한 상한의 앱은 여기서 통과하고 앱에서 거부될 수 있었다).
// 2026-12-27 (#57): 메타데이터 상한·허용 호스트 옵션, 큰 수 넘침 안내, 건너뛴 검사를 결과에 적기.
// 2026-11-24 (#38): --published(올린 뒤, 앱이 실제로 받을 것을 같은 코드로 받아 검사) · AppleDouble 경고 · 최소 macOS·프로세서 표시.
import Foundation
import OnePercent

let usage = """
Usage:
  onepercent-check --zip MyApp_1.2.zip --tag 1.2 --repository you/MyApp --team ABCDE12345 \\
                   --bundle-id com.example.myapp --app-name MyApp [options]
  onepercent-check --published --repository you/MyApp --team ABCDE12345 \\
                   --bundle-id com.example.myapp --app-name MyApp [options]

  The first form checks a ZIP before you upload it. --published checks what apps get now: it asks GitHub for the
  repository's latest release the way apps do, downloads its ZIP and checks it the same way (wait a minute after
  publishing — GitHub caches answers for up to 60 seconds).

Options:
  --scheme numeric|calendar     how versions are read (default numeric)
  --tag-prefix v                text before the version in tags
  --suffix-key KEY              Info.plist key appended to the version (for example a hotfix suffix)
  --previous-version 1.1        the previous release's version …
  --previous-build 7            … and its CFBundleVersion: the ZIP must be newer, as on users' Macs
  --no-signature                skip the Developer ID, codesign and notarization checks
  --published                   check the latest published release instead of --zip/--tag
  --help                        show this text

If your app changes these settings, pass the same values so the check matches users' Macs:
  --asset-name NAME             the asset name your assetName gives for this tag
  --no-build-increase           requireBuildIncrease = false
  --max-asset-mb N              limits.maxAssetBytes (default 500)
  --max-metadata-kb N           limits.maxMetadataBytes (default 2048; used with --published)
  --allowed-hosts A,B           allowedHosts (default GitHub's; used with --published)
  --max-entries N               limits.archive.entries (default 50000)
  --max-unpacked-mb N           limits.archive.bytes (default 2048)
  --unpack-seconds N            limits.archive.seconds (default 300)
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n\n" + usage + "\n").utf8))
    exit(2)
}

let flagNames: Set<String> = ["no-signature", "no-build-increase", "published"]
var values: [String: String] = [:]
var flags: Set<String> = []
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    guard argument.hasPrefix("--") else { fail("unexpected argument \(argument)") }
    let key = String(argument.dropFirst(2))
    if key == "help" { print(usage); exit(0) }
    if flagNames.contains(key) { flags.insert(key); continue }
    guard let value = arguments.popFirst(), !value.hasPrefix("--") else { fail("missing value for \(argument)") }
    values[key] = value
}
let known: Set<String> = ["zip", "tag", "repository", "team", "bundle-id", "app-name", "scheme", "tag-prefix", "suffix-key",
                          "previous-version", "previous-build", "asset-name", "max-asset-mb", "max-metadata-kb", "allowed-hosts",
                          "max-entries", "max-unpacked-mb", "unpack-seconds"]
if let unknown = values.keys.first(where: { !known.contains($0) }) { fail("unknown option --\(unknown)") }
let published = flags.contains("published")
if published, values["zip"] != nil || values["tag"] != nil { fail("--published checks the latest release — leave out --zip and --tag") }
let missing = (published ? [] : ["zip", "tag"]) + ["repository", "team", "bundle-id", "app-name"]
let absent = missing.filter { values[$0] == nil }
guard absent.isEmpty else { fail("missing: \(absent.map { "--" + $0 }.joined(separator: " "))") }
let scheme: VersionScheme
switch values["scheme"] ?? "numeric" {
case "numeric": scheme = .numeric
case "calendar": scheme = .calendar()
case let other: fail("unknown scheme \(other) (numeric or calendar)")
}
if (values["previous-version"] == nil) != (values["previous-build"] == nil) {
    fail("--previous-version and --previous-build go together")
}

/// A positive whole number for `--name`, or the default when the option is absent.
@MainActor func positive(_ name: String, default fallback: Int) -> Int {
    guard let text = values[name] else { return fallback }
    guard let number = Int(text), number > 0 else { fail("--\(name) needs a positive whole number, not \(text)") }
    return number
}

/// `--name` in bytes, given in units of `unit` bytes.
@MainActor func bytes(_ name: String, unit: Int, default fallback: Int) -> Int {
    let (value, overflow) = positive(name, default: fallback / unit).multipliedReportingOverflow(by: unit)
    guard !overflow else { fail("--\(name) is too large: \(values[name] ?? "")") }
    return value
}
let kibibyte = 1024, mebibyte = 1024 * 1024
let standard = Limits.standard
let limits = Limits(
    maxAssetBytes: bytes("max-asset-mb", unit: mebibyte, default: standard.maxAssetBytes),
    maxMetadataBytes: bytes("max-metadata-kb", unit: kibibyte, default: standard.maxMetadataBytes),
    archive: ArchiveLimits(entries: positive("max-entries", default: standard.archive.entries),
                           bytes: UInt64(bytes("max-unpacked-mb", unit: mebibyte, default: Int(standard.archive.bytes))),
                           seconds: TimeInterval(positive("unpack-seconds", default: Int(standard.archive.seconds)))))
let allowedHosts = values["allowed-hosts"].map { list in
    Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
} ?? OnePercentConfiguration.githubHosts
let assetName = values["asset-name"]
let configuration = OnePercentConfiguration(repository: values["repository"]!, teamIdentifier: values["team"]!,
                                            bundleIdentifier: values["bundle-id"]!, appName: values["app-name"]!,
                                            versionScheme: scheme, tagPrefix: values["tag-prefix"] ?? "",
                                            assetName: assetName.map { name in { @Sendable _ in name } },
                                            versionSuffixInfoKey: values["suffix-key"],
                                            requireBuildIncrease: !flags.contains("no-build-increase"),
                                            limits: limits, allowedHosts: allowedHosts)
let checkSignature = !flags.contains("no-signature")
let report = published
    ? await OnePercentReleaseCheck.checkPublished(configuration: configuration, checkSignature: checkSignature,
                                                  previousVersion: values["previous-version"], previousBuild: values["previous-build"])
    : OnePercentReleaseCheck.check(zip: URL(fileURLWithPath: values["zip"]!), tag: values["tag"]!,
                                   configuration: configuration, checkSignature: checkSignature,
                                   previousVersion: values["previous-version"], previousBuild: values["previous-build"])
if published, let tag = report.tag { print("Latest release of \(configuration.repository): \(tag)") }
for warning in report.warnings { print("⚠ \(warning)") }
if report.problems.isEmpty {
    let app = "\(values["app-name"]!) \(report.bundleVersion ?? "?") (build \(report.build ?? "?"))"
    let compared = values["previous-version"].map { " and is newer than \($0) (build \(values["previous-build"]!))" } ?? ""
    // Apps run these two as well, so without them the answer is not "would be accepted".
    let skipped = (checkSignature ? [] : ["the Developer ID signature and notarization (--no-signature)"])
        + (compared.isEmpty ? ["that it is newer than the release before it (--previous-version, --previous-build)"] : [])
    if skipped.isEmpty {
        print("OK — \(app) would be accepted\(compared).")
    } else {
        print("OK as far as checked — \(app) passed every check that ran\(compared).")
        for check in skipped { print("  Not checked: \(check)") }
    }
    let processors = report.architectures.isEmpty ? "unreadable" : report.architectures.joined(separator: ", ")
    // 2026-12-28 (#59): 실제로 필요한 macOS(실행 파일까지 본 값)와 Info.plist 에 적힌 값을 나눠 적는다.
    let needed = report.requiredSystemVersions, declared = report.minimumSystemVersion
    let lowest = Set(needed.values).count > 1
        ? needed.sorted { $0.key < $1.key }.map { "\($0.value) or later on \($0.key)" }.joined(separator: ", ")
        : (needed.values.first ?? declared).map { "\($0) or later" } ?? "— (not stated)"
    print("  Needs macOS \(lowest) · LSMinimumSystemVersion: \(declared ?? "none") · processors: \(processors)")
    print("  Apps do not install it on a Mac below that macOS or without one of those processors (OnePercent 0.2.3 or later;")
    print("  0.2.0 to 0.2.2 go by LSMinimumSystemVersion alone).")
    exit(0)
}
for problem in report.problems { print("✗ \(problem)") }
exit(1)
