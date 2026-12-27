import Foundation

/// This Mac, as far as "can the new version run here" goes.
///
/// 2026-11-24 (#33): 예전엔 서명·공증·버전만 맞으면 바꿔 끼웠다. 새 릴리스가 최소 macOS 를 올리거나 이 Mac 의 프로세서를 빼면
/// "업데이트 성공 → 앱이 안 열림"이 됐다. 이 검사는 **그 릴리스보다 앞선 버전 안에** 들어 있어야 효과가 있다.
struct SystemProfile: Sendable {
    /// macOS version, for example `[27, 2, 1]`.
    var version: [Int]
    /// CPU types (`NSBundleExecutableArchitecture…`) a new version may contain and still run here: this Mac's own processor,
    /// and the one this copy of the app runs as — so an Intel app running under Rosetta keeps working the way it does now.
    var runnableArchitectures: Set<Int>
    /// The executable architectures of an app, or `nil` when they cannot be read. Swapped in tests (fixture apps are not Mach-O).
    var architectures: @Sendable (URL) -> [Int]?
    /// The parts of an app's executable, in file order, with the macOS each was built for. Empty when unreadable.
    var executableParts: @Sendable (URL) -> [ExecutablePart] = { ExecutablePart.read(app: $0) }

    /// The version as people write it: `27.2.1`, or `28.0` for 28.0.0.
    var versionText: String { Compatibility.display(version) }

    static var current: SystemProfile {
        let running = ProcessInfo.processInfo.operatingSystemVersion
        var runnable: Set<Int> = [machineArchitecture]
        #if arch(arm64)
        runnable.insert(NSBundleExecutableArchitectureARM64)
        #elseif arch(x86_64)
        runnable.insert(NSBundleExecutableArchitectureX86_64)
        #endif
        return SystemProfile(version: [running.majorVersion, running.minorVersion, running.patchVersion],
                             runnableArchitectures: runnable,
                             architectures: { readArchitectures(of: $0) })
    }

    /// What `Bundle` says, or — when it says nothing — what the executable's own header says.
    /// 2026-12-28 (#59): 실측(macOS 27.2.1) — 헤더가 64비트 fat(FAT_MAGIC_64)인 실행 파일은 서명 검사를 통과하는데 `Bundle` 은 목록을 주지
    /// 않는다. 그러면 이 Mac 에서 못 도는 프로세서뿐이어도 거부하지 못했다. 모든 조각을 온전히 읽었을 때만 헤더를 쓴다.
    static func readArchitectures(of app: URL) -> [Int]? {
        if let listed = Bundle(url: app)?.executableArchitectures?.map(\.intValue), !listed.isEmpty { return listed }
        return ExecutablePart.architectures(app: app)
    }

    /// This Mac's own processor — also when this process runs under Rosetta (`hw.optional.arm64` answers for the machine).
    static var machineArchitecture: Int {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0, value == 1 { return NSBundleExecutableArchitectureARM64 }
        return NSBundleExecutableArchitectureX86_64
    }
}

enum Compatibility {
    /// `14`, `14.0`, `10.15.7` → numbers. `nil` for anything else (then there is no requirement to check — macOS itself
    /// does not refuse an app for an unreadable `LSMinimumSystemVersion`).
    static func parseVersion(_ text: String) -> [Int]? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        return parts.compactMap { Int($0) }
    }

    /// `running` is at least `minimum` (missing parts count as 0).
    static func isAtLeast(_ running: [Int], _ minimum: [Int]) -> Bool {
        for index in 0..<max(running.count, minimum.count) {
            let have = index < running.count ? running[index] : 0
            let need = index < minimum.count ? minimum[index] : 0
            if have != need { return have > need }
        }
        return true
    }

    /// `[27, 2, 1]` → `27.2.1`, `[28, 0, 0]` → `28.0`.
    static func display(_ version: [Int]) -> String {
        var parts = version
        while parts.count > 2, parts.last == 0 { parts.removeLast() }
        return parts.map(String.init).joined(separator: ".")
    }

    /// Why the app at `app` (with Info.plist `info`) cannot run on `system`, or `nil`. `version` is the release version, for the message.
    /// The macOS requirement is judged first; an unreadable architecture list is not a reason to refuse — the code signature
    /// check already refused a broken executable.
    static func problem(info: [String: Any]?, app: URL, version: String, system: SystemProfile) -> OnePercentError? {
        if let required = requirement(info: info, parts: system.executableParts(app), runnable: system.runnableArchitectures),
           !isAtLeast(system.version, required.version) {
            return .requiresNewerSystem(version: version, minimum: required.text, running: system.versionText)
        }
        if let architectures = system.architectures(app), !architectures.isEmpty,
           system.runnableArchitectures.isDisjoint(with: architectures) {
            return .unsupportedProcessor(version: version)
        }
        return nil
    }

    /// The highest macOS an app asks for on a Mac that runs `runnable`, or `nil` when it asks for none.
    ///
    /// 2026-12-27 (#57): `LSMinimumSystemVersion` 만 봤다. 실측(macOS 27.2.1, Apple silicon) — macOS 는 그 키와 함께 **실행 파일의
    /// 첫 조각**에 적힌 최소 macOS 도 보고 거부한다(-10825). 키가 14.0 이어도 실행 파일이 더 높으면 앱이 안 열린다.
    /// `LSMinimumSystemVersionByArchitecture` 는 이 macOS 가 강제하지 않았지만, 개발자가 적은 요구라 지킨다.
    static func requirement(info: [String: Any]?, parts: [ExecutablePart], runnable: Set<Int>) -> (version: [Int], text: String)? {
        var found: [(version: [Int], text: String)] = []
        func add(_ value: Any?) {
            guard let text = value as? String, let version = parseVersion(text) else { return }
            found.append((version, text.trimmingCharacters(in: .whitespaces)))
        }
        add(info?["LSMinimumSystemVersion"])
        // The part this Mac runs: its own processor's when there is one.
        let arm = NSBundleExecutableArchitectureARM64, intel = NSBundleExecutableArchitectureX86_64
        let present = parts.isEmpty ? runnable : runnable.intersection(parts.map(\.architecture))
        if let native = present.contains(arm) ? arm : present.first {
            let name = native == arm ? "arm64" : native == intel ? "x86_64" : ""
            add((info?["LSMinimumSystemVersionByArchitecture"] as? [String: Any])?[name])
            for part in parts where part.architecture == native { if let minimum = part.minimumSystem { found.append((minimum, display(minimum))) } }
        }
        if let first = parts.first?.minimumSystem { found.append((first, display(first))) }
        return found.reduce(nil) { highest, next in
            guard let highest else { return next }
            return isAtLeast(highest.version, next.version) ? highest : next
        }
    }
}

/// One part of a Mach-O file: the processor it is for, and the macOS it was built for (`nil` when it does not say).
struct ExecutablePart: Equatable, Sendable {
    let architecture: Int
    let minimumSystem: [Int]?

    static func read(app: URL) -> [ExecutablePart] { executable(of: app).map { read(file: $0) } ?? [] }

    /// The processors of an app's executable, or `nil` unless every part of it could be read: a list that misses one must not
    /// refuse a Mac.
    static func architectures(app: URL) -> [Int]? {
        guard let file = executable(of: app) else { return nil }
        let (parts, complete) = scan(file: file)
        return complete && !parts.isEmpty ? parts.map(\.architecture) : nil
    }

    private static func executable(of app: URL) -> URL? {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        guard let name = info?["CFBundleExecutable"] as? String, !name.isEmpty, !name.contains("/") else { return nil }
        return app.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
    }

    /// Reads headers only. Anything unexpected ends the reading — what was read so far counts.
    static func read(file: URL) -> [ExecutablePart] { scan(file: file).parts }

    /// `complete`: every part the header names was read.
    private static func scan(file: URL) -> (parts: [ExecutablePart], complete: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return ([], false) }
        defer { try? handle.close() }
        func bytes(at offset: UInt64, count: Int) -> [UInt8]? {
            guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: count), data.count == count else { return nil }
            return [UInt8](data)
        }
        func big(_ b: [UInt8], _ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(b[i + $1]) } }
        func little(_ b: [UInt8], _ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[i + $1]) << (8 * UInt32($1)) } }

        guard let head = bytes(at: 0, count: 8) else { return ([], false) }
        var starts: [UInt64] = [0]
        let wide = big(head, 0) == 0xcafe_babf                               // FAT_MAGIC_64
        if wide || big(head, 0) == 0xcafe_babe {                             // FAT_MAGIC
            let count = Int(big(head, 4)), size = wide ? 32 : 20
            guard (1...16).contains(count), let table = bytes(at: 8, count: count * size) else { return ([], false) }
            starts = (0..<count).map { index in
                let at = index * size + 8
                return wide ? UInt64(big(table, at)) << 32 | UInt64(big(table, at + 4)) : UInt64(big(table, at))
            }
        }
        var parts: [ExecutablePart] = []
        for start in starts {
            guard let header = bytes(at: start, count: 32), little(header, 0) == 0xfeed_facf else { return (parts, false) }   // MH_MAGIC_64
            let commands = Int(little(header, 16)), length = Int(little(header, 20))
            guard length <= 1 << 20, let table = bytes(at: start + 32, count: length) else { return (parts, false) }
            var minimum: [Int]?
            var at = 0
            for _ in 0..<commands {
                guard at + 16 <= length else { break }
                let command = little(table, at), size = Int(little(table, at + 4))
                guard size >= 8 else { break }
                // LC_BUILD_VERSION for macOS (platform, then minos), or the older LC_VERSION_MIN_MACOSX.
                let packed = command == 0x32 && little(table, at + 8) == 1 ? little(table, at + 12) : command == 0x24 ? little(table, at + 8) : nil
                if let packed { minimum = [Int(packed >> 16), Int(packed >> 8 & 0xff), Int(packed & 0xff)] }
                at += size
            }
            parts.append(ExecutablePart(architecture: Int(little(header, 4)), minimumSystem: minimum))
        }
        return (parts, true)
    }
}

/// A version this Mac could not run, remembered so checks do not offer it again (#33).
/// Stored as a small dictionary under ``OnePercentUpdater`` 's `incompatibleUpdate` key.
struct IncompatibleRecord: Equatable {
    let version: String
    /// The `LSMinimumSystemVersion` that was too high, or `nil` when the processor was the reason.
    let minimumSystem: String?
    /// The processors that could run here when the record was made — a record moved to another Mac (Migration Assistant
    /// copies preferences) does not apply there.
    let runnable: [Int]
    /// Which file was judged — a release's ZIP can be replaced without a new version. `nil` in records before 0.2.3.
    let file: String?

    init(version: String, minimumSystem: String?, runnable: [Int], file: String? = nil) {
        self.version = version
        self.minimumSystem = minimumSystem
        self.runnable = runnable.sorted()
        self.file = file
    }

    private static func fileKey(_ asset: ReleaseAsset) -> String { "\(asset.size) \(asset.sha256 ?? "-")" }

    /// The record is about this very file (or is too old to say).
    func isAbout(_ asset: ReleaseAsset) -> Bool { file == nil || file == Self.fileKey(asset) }

    /// The record for an incompatibility error, or `nil` for any other error.
    init?(error: OnePercentError, system: SystemProfile, asset: ReleaseAsset? = nil) {
        let file = asset.map(Self.fileKey)
        switch error {
        case .requiresNewerSystem(let version, let minimum, _):
            self.init(version: version, minimumSystem: minimum, runnable: Array(system.runnableArchitectures), file: file)
        case .unsupportedProcessor(let version):
            self.init(version: version, minimumSystem: nil, runnable: Array(system.runnableArchitectures), file: file)
        default:
            return nil
        }
    }

    init?(stored: Any?) {
        guard let dictionary = stored as? [String: Any], let version = dictionary["version"] as? String,
              let runnable = dictionary["runnable"] as? [Int] else { return nil }
        self.init(version: version, minimumSystem: dictionary["minimumSystem"] as? String, runnable: runnable, file: dictionary["file"] as? String)
    }

    var stored: [String: Any] {
        var dictionary: [String: Any] = ["version": version, "runnable": runnable]
        if let minimumSystem { dictionary["minimumSystem"] = minimumSystem }
        if let file { dictionary["file"] = file }
        return dictionary
    }

    /// Still true on `system`: the same processors, and (for a macOS requirement) macOS is still older than it.
    func applies(to system: SystemProfile) -> Bool {
        guard runnable == system.runnableArchitectures.sorted() else { return false }
        guard let minimumSystem else { return true }
        guard let minimum = Compatibility.parseVersion(minimumSystem) else { return false }
        return !Compatibility.isAtLeast(system.version, minimum)
    }

    /// The error to show again on later checks.
    func error(on system: SystemProfile) -> OnePercentError {
        minimumSystem.map { .requiresNewerSystem(version: version, minimum: $0, running: system.versionText) }
            ?? .unsupportedProcessor(version: version)
    }
}
