import CryptoKit
import Darwin
import Foundation

@main
struct NativeInstallerCoreSmoke {
    private static let archiveURL = URL(
        string: "https://github.com/raymondchins/Bridgeplay/releases/download/v3.5.0/Bridgeplay.zip"
    )!

    static func main() {
        do {
            if CommandLine.arguments.count == 2 {
                unsetenv("DYLD_INSERT_LIBRARIES")
                try placement(in: URL(fileURLWithPath: CommandLine.arguments[1])).place()
            } else if CommandLine.arguments.count == 4 {
                unsetenv("DYLD_INSERT_LIBRARIES")
                let destination = URL(fileURLWithPath: CommandLine.arguments[1])
                let archive = URL(fileURLWithPath: CommandLine.arguments[2])
                let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: CommandLine.arguments[3])!)
                let release = try makeRelease(build: 35, version: "3.5.0", archive: archive, key: key)
                try InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {}).install(release: release, archive: archive)
            } else if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--tree-commit" {
                try TreeReplacementSmoke.childCommit(Array(CommandLine.arguments.dropFirst(2)))
            } else if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--hold-copy-lock" {
                try holdCopyLock(in: URL(fileURLWithPath: CommandLine.arguments[2]))
            } else {
                try run()
            }
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        guard CommandLine.arguments.count == 3 else {
            throw SmokeFailure("Pass a temporary work directory and the crash hook.")
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        try testAppcastValidation()
        print("PASS appcast fields, URL, size, version, hardware, and XML validation")

        let key = Curve25519.Signing.PrivateKey()
        let bytes = Data("signed fixture".utf8)
        let signature = try key.signature(for: bytes)
        try InstallerRelease.verify(bytes, signature: signature, publicKey: key.publicKey.rawRepresentation)
        try expectInstallerError("tampered signature") {
            try InstallerRelease.verify(Data("tampered fixture".utf8), signature: signature,
                                        publicKey: key.publicKey.rawRepresentation)
        } matches: {
            if case .signatureMismatch = $0 { return true }
            return false
        }
        print("PASS Ed25519 signature accepts authentic bytes and rejects tampering")

        let (release35, archive35) = try makeSignedArchive(in: root, build: "35", version: "3.5.0", key: key)
        try testDetectionAndInstall(release: release35, archive: archive35, key: key, root: root)
        try testRejectedReplacement(release: release35, archive: archive35, root: root)
        try testLockAndReadonlyLock(release: release35, archive: archive35, root: root)
        try testReadonlyParent(release: release35, archive: archive35, root: root)
        try testProcessGate(release: release35, archive: archive35, root: root)
        try testRollback(release: release35, archive: archive35, root: root)
        try testBackupRecovery(release: release35, root: root)
        try testDanglingSymlink(root: root)

        print("PASS isolated fresh install, update detection, user-data preservation, backup recovery, rollback, lock, and destination checks")
        let hook = CommandLine.arguments[2]
        try testAppCrashes(root: root, hook: hook, release: release35, archive: archive35, key: key)
        try testToolkitCrashes(root: root, hook: hook)
        try testOrphanCopyLock(root: root)
        try testUnverifiedBackupReplaced(release: release35, archive: archive35, root: root)
        try testUnverifiedLiveReplacement(release: release35, archive: archive35, root: root)
        try testShellTransactionRecovery(root: root, hook: hook)
        try testImportedToolkitAfterSwap(root: root, hook: hook)
        try testSetupResetBeforeCopies(root: root)
        try testNewerPackageAfterInterruptedSwap(root: root, hook: hook)
        try testShellSteamJournal(root: root, hook: hook)
        guard let helper = ProcessInfo.processInfo.environment["BRIDGEPLAY_TEST_REPLACE_TREE"] else {
            throw SmokeFailure("Set BRIDGEPLAY_TEST_REPLACE_TREE to the built replace-tree helper.")
        }
        try TreeReplacementSmoke.run(root: root, hook: hook, helper: helper)
        print("PASS all native installer core smoke checks")
    }

    private static func holdCopyLock(in directory: URL) throws {
        let lock = try InstallLock(parent: directory)
        defer { lock.release() }
        _ = try InstallerComponents.run("/bin/sh", ["-c", """
            touch "$1/started"
            for i in $(jot 500); do
                [ ! -e "$1/release" ] || exit 0
                sleep 0.02
            done
            """, "copy-worker", directory.path], input: lock.workerInput)
    }

    private static func testOrphanCopyLock(root: URL) throws {
        let directory = root.appending(path: "orphan-copy")
        let preparing = TreeReplacement.transaction(for: directory.appending(path: "Bridgeplay.app"))
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: preparing, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let owner = Process()
        owner.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        owner.arguments = ["--hold-copy-lock", directory.path]
        try owner.run()
        let release = directory.appending(path: "release")
        defer { try? Data().write(to: release) }
        for _ in 0..<500 {
            if fm.fileExists(atPath: directory.appending(path: "started").path) { break }
            usleep(10_000)
        }
        try require(fm.fileExists(atPath: directory.appending(path: "started").path), "copy worker started")
        kill(owner.processIdentifier, SIGKILL)
        owner.waitUntilExit()

        let service = InstallerService(destination: directory.appending(path: "Bridgeplay.app"), recoveryRequirement: nil, ensureAppIsClosed: {})
        try expectInstallerError("orphaned copy still holds lock") {
            try service.recoverIfNeeded()
        } matches: {
            if case .installLocked = $0 { return true }
            return false
        }
        try require(fm.fileExists(atPath: preparing.path), "active preparation was preserved")
        try Data().write(to: release)
        for _ in 0..<500 {
            do {
                try service.recoverIfNeeded()
                break
            } catch InstallerError.installLocked {
                usleep(10_000)
            }
        }
        try require(!fm.fileExists(atPath: preparing.path), "worker exit let recovery reclaim preparation")
        print("PASS orphaned copy retains the lock until it exits")
    }

    private static func crash(_ args: [String], hook: String, point: String, target: URL) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = args
        child.environment = ProcessInfo.processInfo.environment.merging([
            "DYLD_INSERT_LIBRARIES": hook,
            "BRIDGEPLAY_TEST_SWAP_POINT": point,
            "BRIDGEPLAY_TEST_SWAP_TARGET": target.path,
        ]) { _, new in new }
        try child.run()
        child.waitUntilExit()
        try require(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL,
                    "child reached \(point) crash checkpoint for \(target.lastPathComponent)")
    }

    private static func testAppCrashes(root: URL, hook: String, release: InstallerRelease, archive: URL,
                                       key: Curve25519.Signing.PrivateKey) throws {
        let fm = FileManager.default
        for step in ["journal", "publish", "keep"] {
            for point in ["before", "after"] {
                let directory = root.appending(path: "app-\(step)-\(point)")
                let target = directory.appending(path: "Bridgeplay.app")
                let backup = directory.appending(path: ".Bridgeplay.app.previous")
                let txn = TreeReplacement.transaction(for: target)
                try writeSignedApp(at: target, version: "3.4.1", build: "34")
                try writeSignedApp(at: backup, version: "3.3.0", build: "33")
                let checkpoint = ["journal": txn.appending(path: "journal"), "publish": target, "keep": backup][step]!
                try crash([target.path, archive.path, key.rawRepresentation.base64EncodedString()],
                          hook: hook, point: point, target: checkpoint)
                let service = InstallerService(destination: target, recoveryRequirement: nil, ensureAppIsClosed: {})
                try service.recoverIfNeeded()
                let journaled = !(step == "journal" && point == "before")
                try require(try installedBuild(at: target) == (journaled ? "35" : "34"), "recovered live build")
                try require(try installedBuild(at: backup) == (journaled ? "34" : "33"), "recovered previous build")
                try require(!fm.fileExists(atPath: txn.path), "recovery cleared the transaction")
                if !journaled { try service.install(release: release, archive: archive) }
                try require(try service.state(for: release).isCurrent, "retry finished app replacement")
                print("PASS native app crash \(point) \(step) and retry")
            }
        }
    }

    /// Commits T with the C helper and kills it at a checkpoint, as the shell installer would stop.
    private static func crashHelperCommit(_ txn: URL, target: String, hook: String, point: String, at checkpoint: URL) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BRIDGEPLAY_TEST_REPLACE_TREE"] ?? "/missing")
        child.arguments = ["commit", txn.path, target, "-"]
        child.environment = ProcessInfo.processInfo.environment.merging([
            "DYLD_INSERT_LIBRARIES": hook, "BRIDGEPLAY_TEST_SWAP_POINT": point, "BRIDGEPLAY_TEST_SWAP_TARGET": checkpoint.path,
        ]) { _, new in new }
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        try require(child.terminationReason == .uncaughtSignal, "helper reached the crash checkpoint")
    }

    private static func placement(in root: URL) -> ComponentsPlacement {
        var placement = ComponentsPlacement(source: root.appending(path: "source"))
        placement.home = root.appending(path: "home")
        placement.applications = root.appending(path: "Applications")
        placement.resetSetupAssistant = {}
        placement.log = { _ in }
        return placement
    }

    private static func testToolkitCrashes(root: URL, hook: String) throws {
        let fm = FileManager.default
        for (point, step) in [("before", "journal"), ("after", "journal"), ("before", "publish"), ("after", "publish"),
                              ("before-mkdir", "begin")] {
            let directory = root.appending(path: "toolkit-\(point)-\(step)")
            let placement = placement(in: directory)
            let support = placement.folders().support
            let toolkit = support.appending(path: "gptk")
            let txn = TreeReplacement.transaction(for: toolkit)
            let source = placement.source
            for folder in [source.appending(path: "gptk"), source.appending(path: "cache"),
                           source.appending(path: "config"), toolkit,
                           placement.applications.appending(path: "Steam.app")] {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let version = toolkit.appending(path: "version")
            try Data("old".utf8).write(to: version)
            try Data("new".utf8).write(to: source.appending(path: "gptk/version"))
            try Data().write(to: source.appending(path: "config/gamecontrollerdb.txt"))

            let checkpoint = ["journal": txn.appending(path: "journal"), "publish": toolkit, "begin": txn][step]!
            try crash([directory.path], hook: hook, point: point, target: checkpoint)
            let published = point == "after" && step == "publish"
            try require(try String(contentsOf: version, encoding: .utf8) == (published ? "new" : "old"), "toolkit remains complete")
            try require(InstallerComponents.needed(home: placement.home, applications: placement.applications),
                        "interrupted components still needed with Steam and toolkit present")
            let journaled = step == "publish" || (step == "journal" && point == "after")
            if journaled {
                // The journal alone finishes it, even from a package without a toolkit.
                try fm.removeItem(at: source.appending(path: "gptk"))
                try InstallerComponents.recoverIfNeeded(home: placement.home, applications: placement.applications)
                try Data().write(to: toolkit.appending(path: "License.rtf"))
                try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: toolkit.appending(path: "lib.dylib"))
                let outcome = try InstallerComponents.place(placement, check: { _ in true }, download: { _ in })
                try require(outcome == .placed, "recovered toolkit is reported as placed")
            } else {
                try placement.place()
            }
            try require(try String(contentsOf: version, encoding: .utf8) == "new", "toolkit retry finished")
            try require(!InstallerComponents.needed(home: placement.home, applications: placement.applications),
                        "successful retry clears pending state")
            try require(!fm.fileExists(atPath: txn.path), "retry cleared the toolkit transaction")
            print("PASS native toolkit crash \(point) \(step) and retry")
        }
    }

    private static func testUnverifiedBackupReplaced(release: InstallerRelease, archive: URL, root: URL) throws {
        let directory = root.appending(path: "unverified-backup")
        let target = directory.appending(path: "Bridgeplay.app")
        let backup = directory.appending(path: ".Bridgeplay.app.previous")
        try writeSignedApp(at: target, version: "3.4.1", build: "34")
        try writeSignedApp(at: backup, version: "3.3.0", build: "33")
        // Only the live app meets the recovery signer, like a release over an older ad hoc backup.
        let service = InstallerService(destination: target,
                                       recoveryRequirement: #"=identifier "com.bridgeplay.Bridgeplay" and info [CFBundleVersion] = "34""#,
                                       ensureAppIsClosed: {})
        try service.install(release: release, archive: archive)
        try require(try installedBuild(at: target) == "35", "update proceeds past an unverified backup")
        try require(try installedBuild(at: backup) == "34", "verified live app becomes the backup")
        print("PASS native update replaces an unverified backup with the verified live app")
    }

    private static func testUnverifiedLiveReplacement(release: InstallerRelease, archive: URL, root: URL) throws {
        let directory = root.appending(path: "unverified-live")
        let target = directory.appending(path: "Bridgeplay.app")
        let backup = directory.appending(path: ".Bridgeplay.app.previous")
        try writeSignedApp(at: target, version: "3.4.1", build: "34")
        // Only the incoming release meets the recovery signer, like a release over a local build.
        let service = InstallerService(destination: target,
                                       recoveryRequirement: #"=identifier "com.bridgeplay.Bridgeplay" and info [CFBundleVersion] = "35""#,
                                       ensureAppIsClosed: {})
        try service.install(release: release, archive: archive)
        try require(try installedBuild(at: target) == "35", "release replaces an unverified live app")
        try require(!FileManager.default.fileExists(atPath: backup.path), "unverified live app never becomes the backup")
        try require(!FileManager.default.fileExists(atPath: TreeReplacement.transaction(for: target).path),
                    "replacement clears the swap")
        print("PASS native release replaces an unverified live app")
    }

    private static func testShellTransactionRecovery(root: URL, hook: String) throws {
        let fm = FileManager.default
        for point in ["before", "after"] {
            // The shell installer journaled its app and stopped at the publish rename.
            let directory = root.appending(path: "shell-transaction-\(point)")
            let target = directory.appending(path: "Bridgeplay.app")
            let txn = TreeReplacement.transaction(for: target)
            try writeSignedApp(at: target, version: "3.4.1", build: "34")
            try TreeReplacement.begin(txn)
            try writeSignedApp(at: txn.appending(path: "new"), version: "3.5.0", build: "35")
            try crashHelperCommit(txn, target: "Bridgeplay.app", hook: hook, point: point, at: target)
            let service = InstallerService(destination: target, recoveryRequirement: nil, ensureAppIsClosed: {})
            try service.recoverIfNeeded()
            try require(try installedBuild(at: target) == "35", "native recovery finishes the shell's transaction")
            try require(!fm.fileExists(atPath: txn.path), "shared transaction cleared")
        }
        print("PASS native recovery finishes a transaction the shell installer journaled")
    }

    private final class Flag: @unchecked Sendable { var set = false }

    private static func testSetupResetBeforeCopies(root: URL) throws {
        let fm = FileManager.default
        var placement = placement(in: root.appending(path: "setup-reset"))
        let reset = Flag()
        placement.resetSetupAssistant = { reset.set = true }
        // No cache folder in the source, so the engine copy fails after setup starts.
        for folder in [placement.source.appending(path: "config"), placement.applications.appending(path: "Steam.app")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if (try? placement.place()) != nil { throw SmokeFailure("Placement without a cache folder must fail.") }
        try require(reset.set, "Setup Assistant is reset before the first copy")
        try require(InstallerComponents.needed(home: placement.home, applications: placement.applications),
                    "failed copy leaves setup pending")
        print("PASS native resets the Setup Assistant before a failed copy")
    }

    /// A placement whose live toolkit says "live" and whose journaled transaction stages "staged".
    private static func interruptedToolkit(_ directory: URL, hook: String) throws -> (ComponentsPlacement, URL) {
        let fm = FileManager.default
        var placement = placement(in: directory)
        placement.placesToolkit = false
        let toolkit = placement.folders().support.appending(path: "gptk")
        for folder in [placement.source.appending(path: "cache"), placement.source.appending(path: "config"), toolkit,
                       placement.applications.appending(path: "Steam.app")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data().write(to: placement.source.appending(path: "config/gamecontrollerdb.txt"))
        try Data("live".utf8).write(to: toolkit.appending(path: "version"))
        let txn = TreeReplacement.transaction(for: toolkit)
        try TreeReplacement.begin(txn)
        try fm.createDirectory(at: txn.appending(path: "new"), withIntermediateDirectories: false)
        try Data("staged".utf8).write(to: txn.appending(path: "new/version"))
        try crashHelperCommit(txn, target: "gptk", hook: hook, point: "before", at: toolkit)
        return (placement, toolkit)
    }

    private static func testNewerPackageAfterInterruptedSwap(root: URL, hook: String) throws {
        let fm = FileManager.default
        var (placement, toolkit) = try interruptedToolkit(root.appending(path: "toolkit-newer-package"), hook: hook)
        try InstallerComponents.recoverIfNeeded(home: placement.home, applications: placement.applications)
        try require(try String(contentsOf: toolkit.appending(path: "version"), encoding: .utf8) == "staged",
                    "startup recovers the toolkit before a download")
        // This retry carries a newer toolkit than the interrupted one.
        placement.placesToolkit = true
        try fm.createDirectory(at: placement.source.appending(path: "gptk"), withIntermediateDirectories: true)
        try Data("newer".utf8).write(to: placement.source.appending(path: "gptk/version"))
        try placement.place()
        try require(try String(contentsOf: toolkit.appending(path: "version"), encoding: .utf8) == "newer",
                    "retry places the current package's toolkit")
        try require(!fm.fileExists(atPath: TreeReplacement.transaction(for: toolkit).path), "retry clears the transaction")
        try require(!InstallerComponents.needed(home: placement.home, applications: placement.applications),
                    "retry clears pending state")
        print("PASS native retry from a newer package places its own toolkit")
    }

    private static func testShellSteamJournal(root: URL, hook: String) throws {
        let fm = FileManager.default
        var placement = placement(in: root.appending(path: "shell-steam"))
        placement.placesToolkit = false
        placement.installSteam = { _, _, _ in throw SmokeFailure("A journaled Steam copy must not be downloaded again.") }
        for folder in [placement.source.appending(path: "cache"), placement.source.appending(path: "config"), placement.applications] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data().write(to: placement.source.appending(path: "config/gamecontrollerdb.txt"))
        // Install.command journaled its first Steam copy and stopped before publishing it.
        let steam = placement.applications.appending(path: "Steam.app")
        let txn = TreeReplacement.transaction(for: steam)
        try TreeReplacement.begin(txn)
        try fm.createDirectory(at: txn.appending(path: "new"), withIntermediateDirectories: false)
        try Data("valve".utf8).write(to: txn.appending(path: "new/marker"))
        try crashHelperCommit(txn, target: "Steam.app", hook: hook, point: "before", at: steam)
        try InstallerComponents.recoverIfNeeded(home: placement.home, applications: placement.applications)
        try require(try String(contentsOf: steam.appending(path: "marker"), encoding: .utf8) == "valve",
                    "native setup finishes the shell's Steam copy")
        try require(!fm.fileExists(atPath: txn.path), "Steam transaction cleared")
        try placement.place()
        print("PASS native setup finishes a first Steam copy the shell installer journaled")
    }

    private static func testImportedToolkitAfterSwap(root: URL, hook: String) throws {
        let fm = FileManager.default
        let (placement, toolkit) = try interruptedToolkit(root.appending(path: "toolkit-imported"), hook: hook)
        // Bridgeplay imported a toolkit before the retry, so the journaled replacement is superseded.
        try fm.removeItem(at: toolkit)
        try fm.createDirectory(at: toolkit, withIntermediateDirectories: false)
        try Data("imported".utf8).write(to: toolkit.appending(path: "version"))
        try placement.place()
        try require(try String(contentsOf: toolkit.appending(path: "version"), encoding: .utf8) == "imported",
                    "imported toolkit stays live")
        try require(!fm.fileExists(atPath: TreeReplacement.transaction(for: toolkit).path), "superseded transaction is dropped")
        try require(!InstallerComponents.needed(home: placement.home, applications: placement.applications),
                    "retry clears pending state")
        print("PASS native retry keeps a toolkit imported after the interruption")
    }

    private static func testAppcastValidation() throws {
        let signature = Data(repeating: 0xA5, count: 64).base64EncodedString()
        let valid = appcast(signature: signature, minimumOS: "26.0.1")
        let release = try InstallerRelease.parse(appcast: valid)
        try require(release.build == 35 && release.shortVersion == "3.5.0", "parsed build and release version")
        try require(release.minimumOS == "26.0.1", "three-component minimum OS version")
        try require(release.archiveLength == 512 && release.archiveURL == archiveURL, "archive metadata")

        _ = try InstallerRelease.parse(appcast: appcast(signature: signature, minimumOS: "26.0"))
        try expectInstallerError("wrong archive host") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature,
                                                            archive: "https://github.com.attacker.invalid/raymondchins/Bridgeplay/releases/download/v3.5.0/Bridgeplay.zip"))
        }
        try expectInstallerError("wrong archive path") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature,
                                                            archive: "https://github.com/raymondchins/Bridgeplay/releases/download/v3.5.0/Other.zip"))
        }
        try expectInstallerError("oversized archive length") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, length: "1073741825"))
        }
        try expectInstallerError("invalid version") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, version: "3.release"))
        }
        try expectInstallerError("four-component OS version") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, minimumOS: "26.0.1.1"))
        }
        try expectInstallerError("wrong hardware") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, hardware: "x86_64"))
        }
        try expectInstallerError("missing hardware") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, hardware: nil))
        }
        try expectInstallerError("DTD") {
            _ = try InstallerRelease.parse(appcast: Data("<!DOCTYPE rss [<!ENTITY x SYSTEM 'file:///etc/passwd'>]><rss>&x;</rss>".utf8))
        }
        try expectInstallerError("oversized feed") {
            _ = try InstallerRelease.parse(appcast: Data(repeating: 0x20, count: 256_001))
        }
        try testChannelItems(signature: signature)
        try testSignedAndCatchUpFeeds()
    }

    /// A channel item, whatever its value, is never installed; the stable item after it is.
    private static func testChannelItems(signature: String) throws {
        let beta = channelItem(channel: "beta", build: "90", version: "3.6.0", signature: signature)
        for channel in ["beta", "beta-critical", "", "other"] {
            let first = channelItem(channel: channel, build: "90", version: "3.6.0", signature: signature)
            let release = try InstallerRelease.parse(appcast: appcast(signature: signature, preceding: first))
            try require(release.build == 35 && release.shortVersion == "3.5.0", "stable item after a '\(channel)' item")
        }
        let twoBetas = try InstallerRelease.parse(appcast: appcast(signature: signature, preceding: beta + beta))
        try require(twoBetas.build == 35, "stable item after two channel items")
        try expectInstallerError("only channel items") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, channel: "beta"))
        }
        try expectInstallerError("invalid stable item after a channel item") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, version: "3.release", preceding: beta))
        }
        try expectInstallerError("x86_64 stable item after a channel item") {
            _ = try InstallerRelease.parse(appcast: appcast(signature: signature, hardware: "x86_64", preceding: beta))
        }
        print("PASS channel items are skipped; a feed with only channel items is refused")
    }

    /// Feeds signed by Sparkle's generate_appcast (throwaway key), with and without the
    /// bridgeplay:containsBetas element.
    private static func testSignedAndCatchUpFeeds() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "fixtures/appcast")
        for name in ["signed.xml", "signed-betas-empty.xml", "signed-betas-list.xml"] {
            let data = try Data(contentsOf: folder.appending(path: name))
            try require(String(decoding: data, as: UTF8.self).contains("sparkle-signatures"), "\(name) is signed")
            let release = try InstallerRelease.parse(appcast: data)
            try require(release.build == 35 && release.shortVersion == "3.5.0" && release.minimumOS == "26.0",
                        "\(name) fields")
            try require(release.archiveURL == archiveURL && release.signature.count == 64, "\(name) enclosure")
        }
        for text in ["", "81-85,87"] {
            let xml = String(decoding: appcast(signature: Data(repeating: 0xA5, count: 64).base64EncodedString()), as: UTF8.self)
                .replacingOccurrences(of: "<enclosure", with: "<bridgeplay:containsBetas>\(text)</bridgeplay:containsBetas><enclosure")
                .replacingOccurrences(of: "<rss ", with: "<rss xmlns:bridgeplay=\"https://bridgeplay.dev/ns/appcast/1\" ")
            try require(try InstallerRelease.parse(appcast: Data(xml.utf8)).build == 35, "containsBetas '\(text)'")
        }
        print("PASS Sparkle-signed feeds and the containsBetas element parse as before")
    }

    private static func channelItem(channel: String, build: String, version: String, signature: String) -> String {
        """
        <item>
            <sparkle:channel>\(channel)</sparkle:channel>
            <sparkle:version>\(build)</sparkle:version>
            <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
            <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
            <enclosure url="https://github.com/raymondchins/Bridgeplay/releases/download/v\(version)/Bridgeplay.zip"
                       length="512" type="application/octet-stream" sparkle:edSignature="\(signature)" />
        </item>

        """
    }

    private static func appcast(
        signature: String,
        minimumOS: String = "26.0",
        archive: String = "https://github.com/raymondchins/Bridgeplay/releases/download/v3.5.0/Bridgeplay.zip",
        length: String = "512",
        version: String = "3.5.0",
        hardware: String? = "arm64",
        channel: String? = nil,
        preceding: String = ""
    ) -> Data {
        let channelElement = channel.map { "<sparkle:channel>\($0)</sparkle:channel>" } ?? ""
        let hardwareElement = hardware.map { "<sparkle:hardwareRequirements>\($0)</sparkle:hardwareRequirements>" } ?? ""
        let xml = """
        <?xml version="1.0" standalone="yes"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
          <channel>\(preceding)<item>
            \(channelElement)
            <sparkle:version>35</sparkle:version>
            <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>\(minimumOS)</sparkle:minimumSystemVersion>
            \(hardwareElement)
            <enclosure url="\(archive)" length="\(length)" type="application/octet-stream"
                       sparkle:edSignature="\(signature)" />
          </item></channel>
        </rss>
        """
        return Data(xml.utf8)
    }

    private static func testDetectionAndInstall(
        release: InstallerRelease,
        archive: URL,
        key: Curve25519.Signing.PrivateKey,
        root: URL
    ) throws {
        let directory = root.appending(path: "install-flow", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {})
        try require(try service.state(for: release) == .notInstalled, "new-install detection")

        let save = directory.appending(path: "saves/slot.sav")
        let config = directory.appending(path: "Application Support/bridgeplay/gamefixes/default.conf")
        try FileManager.default.createDirectory(at: save.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("save survives".utf8).write(to: save)
        try Data("user config survives".utf8).write(to: config)

        try service.install(release: release, archive: archive)
        try require(try service.state(for: release) == .upToDate(build: 35, version: "3.5.0"), "installed version is current")
        try require(try Data(contentsOf: save) == Data("save survives".utf8), "save remains untouched")
        try require(try Data(contentsOf: config) == Data("user config survives".utf8), "config remains untouched")
        let lockMode = try FileManager.default.attributesOfItem(
            atPath: directory.appending(path: ".Bridgeplay.app.install.lock").path
        )[.posixPermissions] as? NSNumber
        try require(lockMode?.intValue == 0o644, "persistent lock is readable by other macOS accounts")

        let zeroVersionRoot = root.appending(path: "zero-version-release", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: zeroVersionRoot, withIntermediateDirectories: true)
        let (zeroVersion, zeroArchive) = try makeSignedArchive(in: zeroVersionRoot, build: "36", version: "0.7.0", key: key)
        guard case .updateAvailable = try service.state(for: zeroVersion) else {
            throw SmokeFailure("A higher build with a lower public version must remain eligible.")
        }
        try service.install(release: zeroVersion, archive: zeroArchive)
        try require(try service.state(for: zeroVersion) == .upToDate(build: 36, version: "0.7.0"), "build ordering survives public version reset")
        print("PASS higher build updates from 3.x to 0.x public version")

        let updateDirectory = root.appending(path: "update-flow", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: updateDirectory, withIntermediateDirectories: true)
        let updateDestination = updateDirectory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeSignedApp(at: updateDestination, version: "3.4.1", build: "34")
        let updateService = InstallerService(destination: updateDestination, recoveryRequirement: nil, ensureAppIsClosed: {})
        guard case .updateAvailable(let currentBuild, let currentVersion, _) = try updateService.state(for: release) else {
            throw SmokeFailure("Existing Bridgeplay did not report an available update.")
        }
        try require(currentBuild == 34 && currentVersion == "3.4.1", "update detection")

        let beta = root.appending(path: "beta/Bridgeplay.app")
        try writeApp(at: beta, version: "4.0.0-beta.1", build: "34")
        let betaService = InstallerService(destination: beta, recoveryRequirement: nil, ensureAppIsClosed: {})
        // A kept app counts as current, so the wizard goes on to Steam and the toolkit.
        try require(try betaService.state(for: release) == .upToDate(build: 34, version: "4.0.0-beta.1"),
                    "keep beta when inclusion is unknown")
        try expectInstallerError("recheck beta under lock") {
            try betaService.install(release: release, archive: archive)
        } matches: { if case .downgrade = $0 { return true }; return false }
        let feed = appcast(signature: release.signature.base64EncodedString())
        let xml = String(decoding: feed, as: UTF8.self).replacingOccurrences(of: "<item>", with:
            "<item><bridgeplay:containsBetas xmlns:bridgeplay=\"https://bridgeplay.dev/ns/appcast/1\">32-34</bridgeplay:containsBetas>")
        let inclusive = try InstallerRelease.parse(appcast: Data(xml.utf8))
        guard case .updateAvailable = try betaService.state(for: inclusive) else {
            throw SmokeFailure("Stable containing installed beta should be offered")
        }

        let newer = root.appending(path: "newer/Bridgeplay.app")
        try writeApp(at: newer, version: "3.6.0", build: "36")
        let newerService = InstallerService(destination: newer, recoveryRequirement: nil, ensureAppIsClosed: {})
        try require(try newerService.state(for: release) == .upToDate(build: 36, version: "3.6.0"), "keep newer app")
        try expectInstallerError("downgrade") {
            try newerService.install(release: release, archive: archive)
        } matches: {
            if case .downgrade(current: 36, offered: 35) = $0 { return true }
            return false
        }
        let unsupported = try makeRelease(build: 35, version: "3.5.0", minimumOS: "99.0", archive: archive, key: key)
        try expectInstallerError("minimum OS") {
            _ = try updateService.state(for: unsupported)
        } matches: {
            if case .unsupportedSystem(minimum: "99.0") = $0 { return true }
            return false
        }

        try updateService.install(release: release, archive: archive)
        let previousApp = updateDirectory.appending(path: ".Bridgeplay.app.previous", directoryHint: .isDirectory)
        try require(try installedBuild(at: updateDestination) == "35", "update installs offered build")
        try require(try installedBuild(at: previousApp) == "34", "update retains previous signed build")

        let unrelatedDirectory = root.appending(path: "unrelated-app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unrelatedDirectory, withIntermediateDirectories: true)
        let unrelated = unrelatedDirectory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeApp(at: unrelated, identifier: "com.example.other", version: "1.0", build: "1")
        let unrelatedService = InstallerService(destination: unrelated, recoveryRequirement: nil, ensureAppIsClosed: {})
        try expectInstallerError("unrelated app") {
            _ = try unrelatedService.state(for: release)
        } matches: {
            if case .otherAppInstalled("com.example.other") = $0 { return true }
            return false
        }
    }

    private static func testRejectedReplacement(release: InstallerRelease, archive: URL, root: URL) throws {
        let directory = root.appending(path: "reject-replacement", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeApp(at: destination, version: "3.4.1", build: "34")
        let originalInfo = try Data(contentsOf: destination.appending(path: "Contents/Info.plist"))
        let tampered = directory.appending(path: "tampered.zip")
        var bytes = try Data(contentsOf: archive)
        bytes[bytes.startIndex] ^= 0x1
        try bytes.write(to: tampered)

        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {})
        try expectInstallerError("tampered archive replacement") {
            try service.install(release: release, archive: tampered)
        } matches: {
            if case .signatureMismatch = $0 { return true }
            return false
        }
        try require(try Data(contentsOf: destination.appending(path: "Contents/Info.plist")) == originalInfo,
                    "signature failure leaves prior app intact")
    }

    private static func testLockAndReadonlyLock(release: InstallerRelease, archive: URL, root: URL) throws {
        let directory = root.appending(path: "locked-install", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeApp(at: destination, version: "3.4.1", build: "34")
        let originalInfo = try Data(contentsOf: destination.appending(path: "Contents/Info.plist"))
        let lockURL = directory.appending(path: ".Bridgeplay.app.install.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw SmokeFailure("Could not create lock fixture: \(String(cString: strerror(errno)))") }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        try require(flock(fd, LOCK_EX | LOCK_NB) == 0, "fixture obtains install lock")
        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {})
        try expectInstallerError("concurrent installer lock") {
            try service.install(release: release, archive: archive)
        } matches: {
            if case .installLocked = $0 { return true }
            return false
        }
        try require(try Data(contentsOf: destination.appending(path: "Contents/Info.plist")) == originalInfo,
                    "locked install leaves prior app intact")

        let readonlyDirectory = root.appending(path: "readonly-lock", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: readonlyDirectory, withIntermediateDirectories: true)
        let readonlyDestination = readonlyDirectory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeApp(at: readonlyDestination, version: "3.4.1", build: "34")
        let readonlyLock = readonlyDirectory.appending(path: ".Bridgeplay.app.install.lock")
        try Data().write(to: readonlyLock)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readonlyLock.path)
        let readonlyFD = open(readonlyLock.path, O_RDONLY | O_NOFOLLOW)
        guard readonlyFD >= 0 else { throw SmokeFailure("Could not open shared lock read-only.") }
        defer {
            flock(readonlyFD, LOCK_UN)
            close(readonlyFD)
        }
        try require(flock(readonlyFD, LOCK_EX | LOCK_NB) == 0, "another macOS account can hold an exclusive read-only lock")
        let readonlyInfo = try Data(contentsOf: readonlyDestination.appending(path: "Contents/Info.plist"))
        let readonlyService = InstallerService(destination: readonlyDestination, recoveryRequirement: nil, ensureAppIsClosed: {})
        try expectInstallerError("read-only persistent lock") {
            try readonlyService.install(release: release, archive: archive)
        } matches: {
            if case .installLocked = $0 { return true }
            return false
        }
        try require(try Data(contentsOf: readonlyDestination.appending(path: "Contents/Info.plist")) == readonlyInfo,
                    "read-only lock leaves prior app intact")
    }

    private static func testReadonlyParent(release: InstallerRelease, archive: URL, root: URL) throws {
        guard geteuid() != 0 else {
            print("SKIP read-only parent: smoke runner is root and bypasses POSIX write permissions")
            return
        }
        let directory = root.appending(path: "readonly-parent", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeApp(at: destination, version: "3.4.1", build: "34")
        let originalInfo = try Data(contentsOf: destination.appending(path: "Contents/Info.plist"))
        let save = root.appending(path: "readonly-save.dat")
        try Data("untouched".utf8).write(to: save)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }

        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {})
        try expectInstallerError("read-only install parent") {
            try service.install(release: release, archive: archive)
        } matches: {
            if case .writeFailure = $0 { return true }
            return false
        }
        try require(try Data(contentsOf: destination.appending(path: "Contents/Info.plist")) == originalInfo,
                    "read-only parent leaves prior app intact")
        try require(try Data(contentsOf: save) == Data("untouched".utf8), "read-only install leaves save intact")
    }

    private static func testProcessGate(release: InstallerRelease, archive: URL, root: URL) throws {
        let directory = root.appending(path: "running-app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeApp(at: destination, version: "3.4.1", build: "34")
        let originalInfo = try Data(contentsOf: destination.appending(path: "Contents/Info.plist"))
        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {
            throw InstallerError.appIsRunning
        })
        try expectInstallerError("running app process gate") {
            try service.install(release: release, archive: archive)
        } matches: {
            if case .appIsRunning = $0 { return true }
            return false
        }
        try require(try Data(contentsOf: destination.appending(path: "Contents/Info.plist")) == originalInfo,
                    "process gate leaves prior app intact")
    }

    private static func testRollback(release: InstallerRelease, archive: URL, root: URL) throws {
        let directory = root.appending(path: "rollback", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        try writeSignedApp(at: destination, version: "3.4.1", build: "34")
        let originalInfo = try Data(contentsOf: destination.appending(path: "Contents/Info.plist"))
        let staged = TreeReplacement.transaction(for: destination).appending(path: "new")
        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {
            // Called again once the app is staged: losing it then must leave the installed app alone.
            if FileManager.default.fileExists(atPath: staged.path) { try FileManager.default.removeItem(at: staged) }
        })
        try expectInstallerError("replacement rollback") {
            try service.install(release: release, archive: archive)
        } matches: {
            if case .replacementFailure = $0 { return true }
            return false
        }
        try require(try Data(contentsOf: destination.appending(path: "Contents/Info.plist")) == originalInfo,
                    "failed replacement leaves the installed app")
        try require(!FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path),
                    "failed replacement drops its staging")
    }

    private static func testBackupRecovery(release: InstallerRelease, root: URL) throws {
        let directory = root.appending(path: "backup-recovery", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app", directoryHint: .isDirectory)
        let backup = directory.appending(path: ".Bridgeplay.app.previous", directoryHint: .isDirectory)
        try writeSignedApp(at: backup, version: "3.4.1", build: "34")
        let save = directory.appending(path: "saves/slot.sav")
        try FileManager.default.createDirectory(at: save.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("survive backup recovery".utf8).write(to: save)
        let production = InstallerService(destination: destination, ensureAppIsClosed: {})
        try production.recoverIfNeeded()
        try require(!FileManager.default.fileExists(atPath: destination.path), "ad hoc recovery never publishes")
        // A legacy ad hoc backup stays where it is, so a fresh install can go on.
        try require(try installedBuild(at: backup) == "34", "untrusted backup is left in place")
        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {})
        try service.recoverIfNeeded()
        guard case .updateAvailable(let build, let version, _) = try service.state(for: release) else {
            throw SmokeFailure("Recovery must restore the previous app without installing the offered release.")
        }
        try require(build == 34 && version == "3.4.1", "recovered prior build detected as update available")
        try require(try installedBuild(at: destination) == "34", "recovered previous app is restored")
        try require(!FileManager.default.fileExists(atPath: backup.path), "restored backup path is cleared")
        try require(try Data(contentsOf: save) == Data("survive backup recovery".utf8), "backup recovery preserves save")
    }

    private static func testDanglingSymlink(root: URL) throws {
        let directory = root.appending(path: "dangling-symlink", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "Bridgeplay.app")
        let target = directory.appending(path: "target-does-not-exist")
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: target)
        let release = try InstallerRelease(
            build: 35,
            shortVersion: "3.5.0",
            minimumOS: "1.0",
            archiveURL: archiveURL,
            archiveLength: 1,
            signature: Data(repeating: 0, count: 64)
        )
        let service = InstallerService(destination: destination, recoveryRequirement: nil, ensureAppIsClosed: {})
        try expectInstallerError("dangling destination symlink") {
            _ = try service.state(for: release)
        } matches: {
            if case .invalidDestination = $0 { return true }
            return false
        }
        try require(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path) == target.path,
                    "dangling destination link remains untouched")
    }

    private static func makeSignedArchive(
        in root: URL,
        build: String,
        version: String,
        key: Curve25519.Signing.PrivateKey
    ) throws -> (InstallerRelease, URL) {
        let source = root.appending(path: "source-\(build)/Bridgeplay.app", directoryHint: .isDirectory)
        try writeSignedApp(at: source, version: version, build: build)
        let archive = root.appending(path: "Bridgeplay-\(build).zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", source.path, archive.path])
        let bytes = try Data(contentsOf: archive)
        let release = try InstallerRelease(
            build: Int(build)!,
            shortVersion: version,
            minimumOS: "1.0",
            archiveURL: archiveURL,
            archiveLength: Int64(bytes.count),
            signature: try key.signature(for: bytes),
            verificationKey: key.publicKey.rawRepresentation
        )
        return (release, archive)
    }

    private static func makeRelease(
        build: Int,
        version: String,
        minimumOS: String = "1.0",
        archive: URL,
        key: Curve25519.Signing.PrivateKey
    ) throws -> InstallerRelease {
        let bytes = try Data(contentsOf: archive)
        return try InstallerRelease(
            build: build,
            shortVersion: version,
            minimumOS: minimumOS,
            archiveURL: archiveURL,
            archiveLength: Int64(bytes.count),
            signature: try key.signature(for: bytes),
            verificationKey: key.publicKey.rawRepresentation
        )
    }

    private static func writeApp(
        at url: URL,
        identifier: String = InstallerService.bundleIdentifier,
        version: String,
        build: String
    ) throws {
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundleShortVersionString": version,
            "BridgeplayChannel": version.contains("-beta.") ? "beta" : "stable",
            "CFBundleVersion": build,
            "CFBundleExecutable": "BridgeplayApp",
        ]
        let infoURL = url.appending(path: "Contents/Info.plist")
        try FileManager.default.createDirectory(at: infoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: infoURL)
        let executable = url.appending(path: "Contents/MacOS/BridgeplayApp")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    private static func writeSignedApp(at url: URL, version: String, build: String) throws {
        try writeApp(at: url, version: version, build: build)
        let executable = url.appending(path: "Contents/MacOS/BridgeplayApp")
        try FileManager.default.removeItem(at: executable)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--deep", url.path])
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", url.path])
    }

    private static func installedBuild(at url: URL) throws -> String? {
        let data = try Data(contentsOf: url.appending(path: "Contents/Info.plist"))
        let propertyList = try PropertyListSerialization.propertyList(from: data, format: nil)
        return (propertyList as? [String: Any])?["CFBundleVersion"] as? String
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SmokeFailure("\(executable) exited with status \(process.terminationStatus).")
        }
    }

    private static func expectInstallerError(
        _ name: String,
        operation: () throws -> Void,
        matches: (InstallerError) -> Bool = { _ in true }
    ) throws {
        do {
            try operation()
            throw SmokeFailure("Expected \(name) to fail.")
        } catch let error as InstallerError {
            guard matches(error) else { throw SmokeFailure("Unexpected error for \(name): \(error.localizedDescription)") }
        }
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw SmokeFailure("Assertion failed: \(message)") }
    }
}

private struct SmokeFailure: Error, CustomStringConvertible {
    let message: String

    init(_ message: String) { self.message = message }

    var description: String { message }
}
