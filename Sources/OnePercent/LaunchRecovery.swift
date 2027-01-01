import Darwin
import Foundation

/// A private, short-lived copy of a user-owned installation. Created under the install lock.
/// If the volume cannot clone the app, preserve the existing install and relaunch behaviour.
struct LaunchRecovery: Sendable {
    struct DirectoryID: Equatable, Sendable {
        private let device: dev_t
        private let inode: ino_t

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    let folder: URL
    let lock: FileHandle
    let previous: VerifiedIdentity
    let incoming: VerifiedIdentity
    let snapshotID: DirectoryID
    let installedID: DirectoryID

    var snapshot: URL { folder.appendingPathComponent("previous.incoming") }

    static func shouldRestore(_ error: Error) -> Bool {
        // Explicit loader failures only. No rollback on user cancellation, a policy error,
        // a timeout, a crash after launch, or the old app refusing to quit.
        let failure = error as NSError
        if failure.domain == NSCocoaErrorDomain {
            return failure.code == CocoaError.executableNotLoadable.rawValue ||
                   failure.code == CocoaError.executableArchitectureMismatch.rawValue
        }
        return failure.domain == NSPOSIXErrorDomain &&
            [ENOEXEC, EBADARCH, EBADEXEC, EBADMACHO].contains(Int32(clamping: failure.code))
    }

    static func capture(installed: URL, incomingCopy: URL, identity: VerifiedIdentity,
                        staging: URL, lock: FileHandle) -> Self? {
        let snapshot = staging.appendingPathComponent("previous.incoming")
        guard let source = DirectoryID(installed), let installedID = DirectoryID(incomingCopy),
              let info = NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == identity.bundleID,
              let version = info["CFBundleShortVersionString"] as? String, let build = info["CFBundleVersion"] as? String,
              clonefile(installed.path, snapshot.path, 0) == 0,
              DirectoryID(installed) == source, let snapshotID = DirectoryID(snapshot) else { return nil }
        return Self(folder: staging, lock: lock,
                    previous: VerifiedIdentity(bundleID: identity.bundleID, version: version, build: build),
                    incoming: identity, snapshotID: snapshotID, installedID: installedID)
    }

    func restore(at destination: URL, requirement: String) -> Bool {
        // Never replace another installation, even one with the same version and build.
        (try? UpdateReplacement.whileReplacing(destination) {
            guard DirectoryID(destination) == installedID, DirectoryID(snapshot) == snapshotID,
                  UpdateReplacement.copyMatchesIdentity(at: destination, identity: incoming),
                  UpdateReplacement.copyMatchesIdentity(at: snapshot, identity: previous),
                  BundleTrust.satisfies(destination, requirement: requirement),
                  BundleTrust.satisfies(snapshot, requirement: requirement),
                  DirectoryID(destination) == installedID, DirectoryID(snapshot) == snapshotID else { return false }
            return renamex_np(snapshot.path, destination.path, UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY)) == 0
        }) == true
    }

    func discard() {
        defer { try? lock.close() }
        var held = stat(), current = stat()
        guard fstat(lock.fileDescriptor, &held) == 0, lstat(folder.path, &current) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}
