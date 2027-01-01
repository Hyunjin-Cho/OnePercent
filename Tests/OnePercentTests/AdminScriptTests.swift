import AppKit
import Foundation
import Testing
@testable import OnePercent

/// Runs the administrator script's real shell command against temporary bundles (no administrator rights involved).
/// Inject failures at command boundaries and interrupt only the temporary installer shell.
/// 2026-11-20: 하늘키보드 `UpdateReplacementTests`(#176·#226) 를 옮겼다. 안내 문장 대신 종료 코드를 본다.
@Suite @MainActor struct AdminScriptTests {   // NSAppleScript 는 메인 스레드 전용 — 병렬로 부르면 실패했다(2026-11-20)
    let identity = VerifiedIdentity(bundleID: Fixture.bundleID, version: "1.1", build: "200")
    var requirement: String { UpdateDecision.codeRequirement(bundleIdentifier: Fixture.bundleID, team: Fixture.team) }

    nonisolated static let rejections: Set<String> = ["swapped-id", "swapped-version", "swapped-build", "swapped-signature",
                                          "tampered-after-copy", "linked-copy", "real-codesign", "linked-destination", "unsafe-parent",
                                          "unprotected-folder", "not-this-app", "installed-changed"]
    nonisolated static let successes: Set<String> = ["real", "modes", "acl", "cleanup", "sticky-parent", "private-tmp",
                                                     "backup-link", "swapped-before-backup", "swap-exit"]
    nonisolated static let steps = successes.sorted() + rejections.sorted() + [
        "copy", "prestaged", "swap-raced", "swap-stuck", "swap-stuck-full", "swap-failed", "swap-noop",
        "swap-changed", "swap-unconfirmed", "stop-before", "stop-after"
    ]

    func writeBundle(_ url: URL, version: String, identity: VerifiedIdentity) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try version.write(to: url.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        let info = ["CFBundleIdentifier": identity.bundleID, "CFBundleShortVersionString": identity.version, "CFBundleVersion": identity.build]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: url.appendingPathComponent("Contents/Info.plist"))
        let code = url.appendingPathComponent("Contents/MacOS/app")
        try Data("code".utf8).write(to: code)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: code.path)
    }

    func mode(_ url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : nil
    }

    func version(_ url: URL) -> String? { try? String(contentsOf: url.appendingPathComponent("version"), encoding: .utf8) }

    func aclListing(_ url: URL) -> String {
        let list = Process(); let out = Pipe()
        list.executableURL = URL(fileURLWithPath: "/bin/ls")
        list.arguments = ["-ledR", url.path, url.appendingPathComponent("Contents").path,
                          url.appendingPathComponent("Contents/MacOS").path, url.appendingPathComponent("Contents/MacOS/app").path]
        list.standardOutput = out; list.standardError = FileHandle.nullDevice
        guard (try? list.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        list.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test(arguments: steps) func step(_ step: String) throws {
        let fm = FileManager.default
        let root = try Fixture.temporaryRoot("admin-\(step)")
        defer { try? fm.removeItem(at: root) }
        // 경로에 셸 특수문자를 넣어 인용을 시험한다.
        let name = "하늘 ' \" $HOME $(touch injected) `touch injected2`\n.app"
        var stagingParent = root
        if step == "unsafe-parent" || step == "sticky-parent" {
            stagingParent = root.appendingPathComponent(step == "unsafe-parent" ? "open" : "sticky")
            try fm.createDirectory(at: stagingParent, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: step == "unsafe-parent" ? 0o777 : 0o1777], ofItemAtPath: stagingParent.path)
        }
        let staging = step == "private-tmp" ? AdminReplacementScript.privateStaging(bundleID: Fixture.bundleID, token: UUID().uuidString)
            : stagingParent.appendingPathComponent(".stage \(name)")
        defer { if step == "private-tmp" { try? fm.removeItem(at: staging) } }
        var script = AdminReplacementScript(source: root.appendingPathComponent("new \(name)"), destination: root.appendingPathComponent(name),
                                            staging: staging, backup: root.appendingPathComponent(".backup \(name)"),
                                            identity: identity, requirement: requirement)
        // The installed app (written below) says 1.1 (200), like the incoming one.
        script.installedValues = step == "installed-changed" ? ["CFBundleShortVersionString": "1.0", "CFBundleVersion": "100"]
            : step == "swapped-before-backup" ? [:] : ["CFBundleShortVersionString": "1.1", "CFBundleVersion": "200"]
        if step == "prestaged" {
            try fm.createDirectory(at: script.staging, withIntermediateDirectories: true)
            try Data("planted".utf8).write(to: script.staging.appendingPathComponent("planted"))
        }
        var incoming = identity
        switch step {
        case "swapped-id": incoming = VerifiedIdentity(bundleID: "com.example.other", version: identity.version, build: identity.build)
        case "swapped-version": incoming = VerifiedIdentity(bundleID: identity.bundleID, version: "1.0", build: identity.build)
        case "swapped-build": incoming = VerifiedIdentity(bundleID: identity.bundleID, version: identity.version, build: "100")
        default: break
        }
        try writeBundle(script.source, version: "new", identity: incoming)
        if step == "acl" {
            let code = script.source.appendingPathComponent("Contents/MacOS/app")
            for (path, rights) in [(code.path, "write,delete,append,writeattr,writeextattr"),
                                   (code.deletingLastPathComponent().path, "add_file,add_subdirectory,delete_child"),
                                   (script.source.path, "add_file,add_subdirectory,delete_child")] {
                #expect(Fixture.tool("/bin/chmod", ["+a", "user:\(NSUserName()) allow \(rights)", path]) == 0)
            }
        }
        if step == "linked-destination" {
            let target = root.appendingPathComponent("linked-target.app")
            try writeBundle(target, version: "old", identity: identity)
            try fm.createSymbolicLink(at: script.destination, withDestinationURL: target)
        } else if step == "not-this-app" {
            try writeBundle(script.destination, version: "old", identity: VerifiedIdentity(bundleID: "com.example.other", version: "1.0", build: "1"))
        } else {
            try writeBundle(script.destination, version: "old", identity: identity)
        }
        let other = root.appendingPathComponent("Other.app")
        try writeBundle(other, version: "other-app", identity: VerifiedIdentity(bundleID: "com.example.other", version: "9", build: "9"))
        let protected = root.appendingPathComponent("protected")
        if step == "backup-link" {
            // 보안 리뷰 재현 A: 백업 이름 자리에 보호 폴더를 가리키는 링크를 미리 심는다.
            try fm.createDirectory(at: protected, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: script.backup, withDestinationURL: protected)
        }
        let copy = root.appendingPathComponent("copy.sh")
        let remove = root.appendingPathComponent("remove.sh"), codesign = root.appendingPathComponent("codesign.sh")
        let swap = root.appendingPathComponent("swap.sh")
        let modeLog = root.appendingPathComponent("staging-mode.log"), codesignLog = root.appendingPathComponent("codesign.log")
        let stubs = [
            (copy, """
            #!/bin/sh
            /usr/bin/stat -f %Lp "$(/usr/bin/dirname "$2")" > "$OP_TEST_MODE_LOG"
            case "$OP_TEST_STEP" in
            copy) /bin/mkdir -p "$2"; printf partial > "$2/version"; exit 71 ;;
            tampered-after-copy) /usr/bin/ditto "$1" "$2" || exit 1; printf evil > "$2/Contents/Info.plist"; exit 0 ;;
            linked-copy) /bin/ln -s "$1" "$2"; exit 0 ;;
            modes) /usr/bin/ditto "$1" "$2" || exit 1; /bin/chmod 6775 "$2/Contents/MacOS/app"; exit 0 ;;
            esac
            exec /usr/bin/ditto "$@"
            """),
            (remove, """
            #!/bin/sh
            if [ "$OP_TEST_STEP" = cleanup ] && [ "$2" = "$OP_TEST_STAGING" ]; then exit 75; fi
            exec /bin/rm "$@"
            """),
            (codesign, """
            #!/bin/sh
            printf '%s\\n' "$@" >> "$OP_TEST_CODESIGN_LOG"
            if [ "$OP_TEST_STEP" = swapped-before-backup ] && [ ! -e "$OP_TEST_DEST.real" ]; then
                # 검증하는 동안 같은 사용자가 설치 위치의 옛 앱을 치우고 다른 앱(같은 폴더의 무관한 앱)을 그 자리에 놓는다.
                /bin/mv "$OP_TEST_DEST" "$OP_TEST_DEST.real"; /bin/mv "$OP_TEST_OTHER" "$OP_TEST_DEST"
            fi
            if [ "$OP_TEST_STEP" = swapped-signature ]; then exit 3; fi
            exit 0
            """),
            (swap, """
            #!/bin/sh
            case "$OP_TEST_STEP" in
            swap-failed) exit 1 ;;
            swap-noop) exit 0 ;;
            swap-changed) /bin/mv "$OP_TEST_DEST" "$OP_TEST_DEST.real"; /bin/mv "$OP_TEST_OTHER" "$OP_TEST_DEST"; exit 1 ;;
            swap-raced|swap-stuck|swap-stuck-full)
                # 맞바꾸기 바로 앞에서 다른 앱이 그 자리에 들어온다. swap-stuck 은 도로 맞바꾸는 것도 실패한다.
                if [ ! -e "$OP_TEST_DEST.real" ]; then
                    /bin/mv "$OP_TEST_DEST" "$OP_TEST_DEST.real"; /bin/mv "$OP_TEST_OTHER" "$OP_TEST_DEST"
                elif [ "$OP_TEST_STEP" = swap-stuck ]; then exit 1
                # 백업 자리까지 차 있으면 밀려난 앱은 staging 에 남는다 (2026-12-28 #59).
                elif [ "$OP_TEST_STEP" = swap-stuck-full ]; then /bin/mkdir "$OP_TEST_BACKUP"; exit 1; fi ;;
            esac
            /usr/bin/osascript -l JavaScript -e "$OP_TEST_SWAP" "$@" || exit 1
            if [ "$OP_TEST_STEP" = swap-exit ]; then exit 1; fi
            if [ "$OP_TEST_STEP" = swap-unconfirmed ]; then /bin/mv "$1" "$1.saved"; fi
            """),
        ]
        for (url, text) in stubs {
            try text.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        var commands: AdminReplacementScript.Commands = switch step {
        case "real", "acl", "sticky-parent", "private-tmp", "backup-link": .init(codesign: codesign.path)
        case "real-codesign": .init()
        default: .init(copy: copy.path, remove: remove.path, codesign: codesign.path)
        }
        // 시험은 root 가 아니므로, 보호 폴더의 주인으로 이 사용자를 쓴다. "unprotected-folder" 만 제품 값(root)을 쓴다.
        commands.protectedOwner = step == "unprotected-folder" ? 0 : getuid()
        if step.hasPrefix("swap-") { commands.swap = [swap.path] }
        var command = script.shellCommand(commands: commands)
        // Stop only our disposable shell, on either side of the real rename. Never signal the test runner.
        if step == "stop-before" || step == "stop-after" {
            let exchange = commands.swap.map(AdminReplacementScript.shellQuote).joined(separator: " ")
            let call = try #require(command.range(of: exchange + #" "$staged" "$destination" >/dev/null 2>&1 || :"#))
            command.insert(contentsOf: "\nkill -KILL \"$$\"\n", at: step == "stop-before" ? call.lowerBound : call.upperBound)
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", command]
        task.currentDirectoryURL = root
        task.environment = ProcessInfo.processInfo.environment.merging([
            "OP_TEST_STEP": step, "OP_TEST_BACKUP": script.backup.path,
            "OP_TEST_STAGING": script.staging.path,
            "OP_TEST_MODE_LOG": modeLog.path, "OP_TEST_CODESIGN_LOG": codesignLog.path,
            "OP_TEST_DEST": script.destination.path, "OP_TEST_OTHER": other.path, "OP_TEST_SWAP": AdminReplacementScript.Commands.swapSource,
        ]) { _, new in new }
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        let status = task.terminationStatus

        #expect(version(script.source) == "new", "the verified original is untouched")
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("injected").path)
                && !fm.fileExists(atPath: root.appendingPathComponent("injected2").path), "shell characters in paths are never run")
        if Self.rejections.contains(step) {
            let expected: AdminReplacementScript.Exit = switch step {
            case "unsafe-parent": .stagingUnsafe
            case "unprotected-folder", "not-this-app": .destinationUnsafe
            case "installed-changed": .installedChanged
            default: .copyChanged
            }
            #expect(status == expected.rawValue, "\(step): \(status) \(output)")
            #expect(version(script.destination) == "old" && mode(script.backup) == nil && mode(script.staging) == nil)
            if step == "linked-destination" {
                #expect((try? fm.destinationOfSymbolicLink(atPath: script.destination.path)) != nil, "a linked destination is not followed")
            }
        } else if step == "prestaged" {
            #expect(status != 0 && version(script.destination) == "old")
            #expect((try? Data(contentsOf: script.staging.appendingPathComponent("planted"))) == Data("planted".utf8)
                    && mode(script.stagedApp) == nil && mode(script.backup) == nil, "someone else's staging is left alone")
        } else if step == "stop-before" || step == "stop-after" {
            #expect(task.terminationReason == .uncaughtSignal && status == SIGKILL)
            #expect(version(script.destination) == (step == "stop-before" ? "old" : "new"))
            #expect(version(script.stagedApp) == (step == "stop-before" ? "new" : "old"))
            #expect(mode(script.staging) == 0o700 && mode(script.backup) == nil)
        } else if Self.successes.contains(step) {
            #expect(status == 0 && version(script.destination) == "new", "\(step): \(status) \(output)")
            switch step {
            case "cleanup":
                #expect(version(script.stagedApp) == "old" && output.contains("backup-cleanup-failed"))
                #expect(mode(script.backup) == nil)
            case "backup-link":
                #expect(((try? fm.contentsOfDirectory(atPath: protected.path)) ?? ["?"]).isEmpty, "nothing was moved into the linked folder (mv -h)")
            case "swapped-before-backup":
                // 보안 리뷰 재현 B: 바꿔 놓인 무관한 앱을 옛 앱으로 알고 지우지 않는다.
                #expect(version(script.backup) == "other-app" && output.contains("backup-cleanup-failed"), "\(output)")
            case "acl":
                #expect(aclListing(script.source).contains(" allow "), "premise: the source has ACLs")
                #expect(!aclListing(script.destination).contains(" allow "), "no ACL survives on the placed app")
            case "modes":
                #expect(mode(script.backup) == nil && mode(script.staging) == nil)
                #expect((try? String(contentsOf: modeLog, encoding: .utf8))?.hasPrefix("700") == true, "staging is owner-only before copying")
                #expect(mode(script.destination.appendingPathComponent("Contents/MacOS/app")) == 0o755, "setuid/setgid/group-write removed")
            default:
                #expect(mode(script.backup) == nil && mode(script.staging) == nil)
                let log = (try? String(contentsOf: codesignLog, encoding: .utf8)) ?? ""
                let lines = log.components(separatedBy: "\n")
                #expect(log.contains(script.stagedApp.path) && !log.contains(script.source.path), "the elevated copy is what gets checked")
                #expect(lines.first { $0.hasPrefix("-R=") } == "-R=" + UpdateDecision.installRequirement(requirement))
                #expect(lines.contains("-R=" + requirement), "the previous app needs the same signer for cleanup")
                #expect(["--verify", "--deep", "--strict", "--all-architectures"].allSatisfy(lines.contains))
                var error: NSDictionary?
                let roundTrip = NSAppleScript(source: "return \(AdminReplacementScript.appleScriptLiteral(command))")?.executeAndReturnError(&error)
                #expect(error == nil && roundTrip?.stringValue == command, "AppleScript literal round trip")
                #expect(NSAppleScript(source: script.appleScriptSource)?.compileAndReturnError(&error) == true && error == nil, "the real script compiles")
                let real = script.shellCommand()
                let order = ["pinfo=", "[ -k \"$sparent\" ]", "/bin/mkdir -m 700 \"$staging\"", "\"$(/usr/bin/id -u):700\"",
                             "/usr/bin/stat -f %d \"$staging\"", "\"$source\" \"$staged\"", "/usr/bin/codesign", "/bin/chmod -R u-s,g-s,go-w",
                             "/bin/chmod -RN", "/usr/sbin/chown -hR", "previous_id=", "staged_id=",
                             "Print :CFBundleShortVersionString' \"$destination", "renamex_np", "remaining_id=", "placed_id=",
                             "swap-failed", "swap-unconfirmed", "-rf \"$staging\"", "backup-mismatch"]
                let body = real[try #require(real.range(of: "pinfo=")).lowerBound...]
                let found = order.map { body.range(of: $0)?.lowerBound }
                #expect(!found.contains(nil) && zip(found, found.dropFirst()).allSatisfy { $0! < $1! }, "verify → strip modes → owner → swap → verify")
                #expect(!real.contains(#"-h "$destination" "#) && !real.contains(#"-h "$staged" "$destination""#))
                #expect(!real.contains("-rf \"$backup\""), "the backup in the app folder is never removed directly as root")
            }
        } else {
            #expect(status != 0, "\(step)")
            switch step {
            case "swap-raced":
                #expect(status == AdminReplacementScript.Exit.installedChanged.rawValue && mode(script.staging) == nil && mode(script.backup) == nil)
                #expect(version(script.destination) == "other-app", "what came in between is put back, not deleted")
            case "swap-stuck":
                #expect(status == AdminReplacementScript.Exit.backupMismatch.rawValue && mode(script.staging) == nil)
                #expect(version(script.backup) == "other-app" && version(script.destination) == "new", "kept where the error says")
                #expect("\(script.error(status: Int(status), message: ""))".contains(script.backup.lastPathComponent.prefix(8)))
            case "swap-stuck-full":
                #expect(status == AdminReplacementScript.Exit.displacedInStaging.rawValue && output.contains("displaced-in-staging"), "\(status) \(output)")
                #expect(version(script.stagedApp) == "other-app" && version(script.destination) == "new", "kept in staging, not deleted")
            case "swap-failed", "swap-noop":
                #expect(status == AdminReplacementScript.Exit.swapFailed.rawValue && output.contains("swap-failed"))
                #expect(version(script.destination) == "old" && mode(script.backup) == nil && mode(script.staging) == nil)
            case "swap-changed":
                #expect(status == AdminReplacementScript.Exit.installedChanged.rawValue && version(script.destination) == "other-app")
                #expect(mode(script.staging) == nil && mode(script.backup) == nil)
            case "swap-unconfirmed":
                #expect(status == AdminReplacementScript.Exit.swapUnconfirmed.rawValue && version(script.destination) == "new")
                #expect(version(URL(fileURLWithPath: script.stagedApp.path + ".saved")) == "old" && mode(script.backup) == nil)
            default:
                #expect(version(script.destination) == "old" && mode(script.backup) == nil && mode(script.staging) == nil, "\(step)")
            }
        }
    }

    /// #57: exercise the production shell with real signed apps. Only the folder owner check uses the test user's uid.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONEPERCENT_RECOVERY_DIST"] != nil))
    nonisolated func notarizedAdminExchange() throws {
        let dist = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ONEPERCENT_RECOVERY_DIST"]))
        let fm = FileManager.default
        let root = try Fixture.temporaryRoot("admin-notarized")
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("OnePercentTestApp.app")
        try fm.copyItem(at: dist.appendingPathComponent("2.4/OnePercentTestApp.app"), to: app)
        let team = try #require(BundleTrust.teamIdentifier(at: app))
        let bundleID = "com.example.OnePercentTestApp"
        let signature = UpdateDecision.codeRequirement(bundleIdentifier: bundleID, team: team)
        let trust = UpdateDecision.installRequirement(signature)
        let old = VerifiedIdentity(bundleID: bundleID, version: "2.4", build: "24")
        let new = VerifiedIdentity(bundleID: bundleID, version: "2.5", build: "26")
        let script = AdminReplacementScript(source: dist.appendingPathComponent("2.5/OnePercentTestApp.app"),
            destination: app, staging: root.appendingPathComponent("stage"), backup: root.appendingPathComponent("backup"),
            identity: new, requirement: signature, installedValues: ["CFBundleShortVersionString": old.version, "CFBundleVersion": old.build])
        try #require(try UpdateReplacement.isIntactCopy(at: app, identity: old, requirement: trust))
        let original = try #require(try fm.attributesOfItem(atPath: app.path)[.systemFileNumber] as? NSNumber)
        var commands = AdminReplacementScript.Commands(protectedOwner: getuid())
        commands.swap = ["/usr/bin/false"]
        let failed = Fixture.tool("/bin/sh", ["-c", script.shellCommand(commands: commands)], in: root)
        try #require(failed == AdminReplacementScript.Exit.swapFailed.rawValue)
        #expect(try fm.attributesOfItem(atPath: app.path)[.systemFileNumber] as? NSNumber == original)
        #expect(try UpdateReplacement.isIntactCopy(at: app, identity: old, requirement: trust))
        #expect(try fm.contentsOfDirectory(atPath: root.path) == [app.lastPathComponent])

        let retry = script.shellCommand(commands: .init(protectedOwner: getuid()))
        try #require(Fixture.tool("/bin/sh", ["-c", retry], in: root) == 0)
        #expect(try UpdateReplacement.isIntactCopy(at: app, identity: new, requirement: trust))
        #expect(try fm.contentsOfDirectory(atPath: root.path) == [app.lastPathComponent])
    }

    @Test func exitCodesBecomeErrors() {
        let script = AdminReplacementScript(source: URL(fileURLWithPath: "/tmp/a.app"), destination: URL(fileURLWithPath: "/Applications/TestApp.app"),
                                            staging: URL(fileURLWithPath: "/private/tmp/s"), backup: URL(fileURLWithPath: "/Applications/.TestApp.app.old-1"),
                                            identity: identity, requirement: requirement)
        #expect(script.error(status: 77, message: "") == .copyChanged)
        #expect(script.error(status: 78, message: "") == .stagingUnsafe)
        #expect(script.error(status: 85, message: "").code == "replaceFailed")
        #expect(script.error(status: 86, message: "").code == "replaceFailed")
        #expect(script.error(status: 83, message: "").code == "replaceFailed")
        #expect(script.error(status: 1, message: "boom") == .replaceFailed("boom"))
        let recovery = OnePercentError.replaceRecoveryFailed(reason: "r", backupPath: "/tmp/backup.app", destinationPath: "/tmp/original.app")
            .message(L10n.table("en"))
        #expect(recovery.contains("/tmp/backup.app") && recovery.contains("/tmp/original.app") && recovery.contains("Finder"))
    }

    @Test func productionStagingIsUnderPrivateTmp() {
        let staging = AdminReplacementScript.privateStaging(bundleID: Fixture.bundleID, token: "fixture")
        var info = stat()
        #expect(staging.deletingLastPathComponent().path == "/private/tmp")
        #expect(lstat("/private/tmp", &info) == 0 && info.st_uid == 0 && info.st_mode & S_ISVTX != 0 && info.st_mode & S_IFMT == S_IFDIR)
    }
}
