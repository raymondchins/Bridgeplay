import CryptoKit
import Foundation
import Testing
@testable import BridgeplayInstallerCore

@Suite("Placing the installer components")
struct ComponentsPlacementTests {
    private final class Calls: @unchecked Sendable {
        var steam: [URL] = []
        var resets = 0
        var statuses: [String] = []
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    private struct Fixture {
        let root: URL, source: URL, home: URL, applications: URL
        var support: URL { home.appending(path: "Library/Application Support/bridgeplay") }
        var caches: URL { home.appending(path: "Library/Caches/bridgeplay") }
    }

    private func fixture(steam: Bool = true) throws -> Fixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "placement-\(UUID().uuidString)")
        let source = root.appending(path: "Bridgeplay")
        let files = [
            "gptk/external/libd3dshared.dylib": "new gptk",
            "cache/engines/dxmt.tar.gz": "dxmt",
            "config/gamefixes-default/default.conf": "SHIPPED=1\n",
            "config/gamefixes-default/448510.conf": "BACKEND=dxmt\n",
            "config/gamefixes-default/448510.seed": "[lf] a.ini\n|x\n",
            "config/gamefixes-default/notes.txt": "not a conf",
            "config/gamecontrollerdb.txt": "# shipped\naaaa,Pad A,a:b0\nbbbb,Pad B,a:b1\n",
        ]
        for (path, text) in files {
            let url = source.appending(path: path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let applications = root.appending(path: "Applications")
        try fm.createDirectory(at: applications.appending(path: steam ? "Steam.app" : "Other.app"), withIntermediateDirectories: true)
        let home = root.appending(path: "home")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        return Fixture(root: root, source: source, home: home, applications: applications)
    }

    private func placement(_ f: Fixture, _ calls: Calls) -> ComponentsPlacement {
        var placement = ComponentsPlacement(source: f.source)
        placement.home = f.home
        placement.applications = f.applications
        placement.installSteam = { applications, _, _ in calls.steam.append(applications) }
        placement.resetSetupAssistant = { calls.resets += 1 }
        return placement
    }

    private func text(_ url: URL) -> String? {
        FileManager.default.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("A failed mappings merge keeps setup pending until a successful retry")
    func failedMerge() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let setup = placement(f, Calls())
        try setup.place()
        let shipped = f.source.appending(path: "config/gamecontrollerdb.txt")
        try FileManager.default.removeItem(at: shipped)
        #expect(throws: InstallerError.self) { try setup.place() }
        let pending = f.support.appending(path: ComponentsPlacement.pendingPath)
        #expect(FileManager.default.fileExists(atPath: pending.path))
        try Data().write(to: shipped)
        try setup.place()
        #expect(!FileManager.default.fileExists(atPath: pending.path))
    }

    @Test("ValveSteam verifies staging and preserves a concurrent Steam install")
    func steamFirstInstall() throws {
        let f = try fixture(steam: false)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: f.root) }
        let target = f.applications.appending(path: "Steam.app")
        let txn = TreeReplacement.transaction(for: target)
        try ValveSteam.publish(f.source, into: f.applications) { staged in
            #expect(staged.path == txn.appending(path: "new").path)
            #expect(!fm.fileExists(atPath: target.path))
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            try Data().write(to: target.appending(path: "other"))
        }
        #expect(fm.fileExists(atPath: target.appending(path: "other").path))
        #expect(!fm.fileExists(atPath: txn.path))
    }

    @Test("A fresh Mac gets GPTK, the engine archives, the shipped confs and the mappings")
    func freshMac() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let calls = Calls()
        try placement(f, calls).place(status: { calls.statuses.append($0) })

        #expect(text(f.support.appending(path: "gptk/external/libd3dshared.dylib")) == "new gptk")
        #expect(text(f.caches.appending(path: "engines/dxmt.tar.gz")) == "dxmt")
        #expect(text(f.support.appending(path: "gamefixes-default/448510.conf")) == "BACKEND=dxmt\n")
        #expect(text(f.support.appending(path: "gamefixes-default/448510.seed")) == "[lf] a.ini\n|x\n")
        #expect(!FileManager.default.fileExists(atPath: f.support.appending(path: "gamefixes-default/notes.txt").path))
        // The user's own default.conf is never written.
        #expect(!FileManager.default.fileExists(atPath: f.support.appending(path: "gamefixes/default.conf").path))
        #expect(FileManager.default.fileExists(atPath: f.support.appending(path: ".installer").path))
        #expect(text(f.support.appending(path: "gamecontrollerdb.txt")) == "# shipped\naaaa,Pad A,a:b0\nbbbb,Pad B,a:b1\n")
        #expect(calls.steam.isEmpty)
        #expect(calls.resets == 1)
        #expect(calls.statuses == [ComponentsPlacement.copyStatus])
    }

    @Test("Steam is installed first only when Applications has none")
    func steamWhenMissing() throws {
        let f = try fixture(steam: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let calls = Calls()
        try placement(f, calls).place(status: { calls.statuses.append($0) })
        #expect(calls.steam == [f.applications])
        #expect(calls.statuses == [ComponentsPlacement.steamStatus, ComponentsPlacement.copyStatus])
    }

    @Test("With addsSteam off, a Mac without Steam still gets the toolkit and Steam is left alone")
    func steamLeftToCaller() throws {
        let f = try fixture(steam: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let calls = Calls()
        var placement = placement(f, calls)
        placement.addsSteam = false
        try placement.place(status: { calls.statuses.append($0) })
        #expect(calls.steam.isEmpty)
        #expect(calls.statuses == [ComponentsPlacement.copyStatus])
        #expect(text(f.support.appending(path: "gptk/external/libd3dshared.dylib")) == "new gptk")
    }

    @Test("A failed Steam install stops before anything is copied")
    func steamFailure() throws {
        let f = try fixture(steam: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var placement = placement(f, Calls())
        let lines = Lines()
        placement.log = { lines.add($0) }
        placement.installSteam = { _, _, log in
            log("Copying Steam failed: ditto: Permission denied")
            throw InstallerError.componentsFailure("no Steam")
        }
        #expect(throws: InstallerError.self) { try placement.place() }
        #expect(!FileManager.default.fileExists(atPath: f.support.appending(path: "gptk").path))
        // The reason reaches the placement's log, which the app mirrors into its report.
        #expect(lines.all == ["Copying Steam failed: ditto: Permission denied"])
    }

    // Root ignores the mode bits, and a writable folder would download Steam for real.
    @Test("Steam is not downloaded when this account can't write to Applications",
          .disabled(if: getuid() == 0, "root can write to a read-only folder"))
    func steamApplicationsNotWritable() throws {
        let f = try fixture(steam: false)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.applications.path)
            try? FileManager.default.removeItem(at: f.root)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.applications.path)
        try #require(!FileManager.default.isWritableFile(atPath: f.applications.path))
        let lines = Lines()
        let downloads = Lines()
        let failure = try #require(throws: InstallerError.self) {
            try ValveSteam.install(into: f.applications, download: { _ in downloads.add("progress") }, log: { lines.add($0) })
        }
        guard case .componentsFailure(let message) = failure else {
            Issue.record("Unexpected error: \(failure)")
            return
        }
        #expect(message == ValveSteam.notWritableMessage)
        #expect(downloads.all.isEmpty)
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("not writable") == true)
    }

    @Test("A failed copy logs the tool's reason and shows the plain message")
    func failureReasonIsLogged() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.removeItem(at: f.source.appending(path: "cache"))
        let lines = Lines()
        var placement = placement(f, Calls())
        placement.log = { lines.add($0) }

        let failure = try #require(throws: InstallerError.self) { try placement.place() }

        guard case .componentsFailure(let message) = failure else {
            Issue.record("Unexpected error: \(failure)")
            return
        }
        #expect(message == "The engine files could not be copied.")
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.hasPrefix(message) == true)
        #expect(lines.all.first?.contains("ditto") == true)
    }

    @Test("Component writes without a bundled toolkit stay pending on failure")
    func retriesWithoutBundledToolkit() throws {
        let f = try fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: f.root) }
        try fm.removeItem(at: f.source.appending(path: "gptk"))
        let installed = try existingToolkit(f)
        let cache = f.source.appending(path: "cache")
        let heldCache = f.root.appending(path: "held-cache")
        try fm.moveItem(at: cache, to: heldCache)
        let placement = placement(f, Calls())
        #expect(throws: InstallerError.self) {
            try InstallerComponents.place(placement, download: { _ in })
        }
        #expect(InstallerComponents.needed(home: f.home, applications: f.applications))
        try fm.moveItem(at: heldCache, to: cache)
        #expect(try InstallerComponents.place(placement, download: { _ in }) == .notInDownload)
        #expect(!InstallerComponents.needed(home: f.home, applications: f.applications))
        #expect(text(installed) == "the user's own toolkit")
    }

    @Test("An unreadable shipped config directory keeps component setup pending")
    func configReadFailureStaysPending() throws {
        let f = try fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: f.root) }
        let configs = f.source.appending(path: "config/gamefixes-default")
        try fm.removeItem(at: configs)
        try Data().write(to: configs)

        #expect(throws: InstallerError.self) { try placement(f, Calls()).place() }
        #expect(InstallerComponents.needed(home: f.home, applications: f.applications))
    }

    @Test("An older GPTK is replaced whole, and the user's mappings and edited confs stay (missing mappings are appended)")
    func update() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let fm = FileManager.default
        for (path, text) in ["gptk/stale.dylib": "old", "gamecontrollerdb.txt": "aaaa,my pad A,a:b9\n",
                             "gamefixes/111.conf": "untouched copy", "gamefixes/222.conf": "edited copy",
                             "gamefixes-default/448510.conf": "BACKEND=d3dmetal\n"] {
            let url = f.support.appending(path: path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        var placement = placement(f, Calls())
        placement.oldConfs = ["111": ComponentsPlacement.hex(SHA256.hash(data: Data("untouched copy".utf8))),
                              "222": ComponentsPlacement.hex(SHA256.hash(data: Data("original copy".utf8)))]
        try placement.place()

        #expect(!fm.fileExists(atPath: f.support.appending(path: "gptk/stale.dylib").path))
        #expect(try fm.contentsOfDirectory(atPath: f.support.path).filter { $0.hasPrefix(".gptk-") }.isEmpty)
        #expect(text(f.support.appending(path: "gamecontrollerdb.txt")) == "aaaa,my pad A,a:b9\nbbbb,Pad B,a:b1\n")
        #expect(!fm.fileExists(atPath: f.support.appending(path: "gamefixes/111.conf").path))
        #expect(text(f.support.appending(path: "gamefixes/222.conf")) == "edited copy")
        #expect(text(f.support.appending(path: "gamefixes-default/448510.conf")) == "BACKEND=dxmt\n")
    }

    @Test("Two placements at once both succeed and leave one whole toolkit")
    func concurrentPlacements() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var placement = placement(f, Calls())
        // Shared by the workers below, so it must not touch the unlocked call counters.
        placement.resetSetupAssistant = {}
        try placement.place()
        nonisolated(unsafe) let shared = placement
        nonisolated(unsafe) var failures: [Error] = []
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            do { try shared.place() } catch { lock.withLock { failures.append(error) } }
        }
        #expect(failures.isEmpty, "\(failures)")
        #expect(text(f.support.appending(path: "gptk/external/libd3dshared.dylib")) == "new gptk")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.support.path).filter { $0.hasPrefix(".gptk-") }.isEmpty)
    }

    @Test("While only the notproton folders exist, the files go there for the app's own move")
    func legacyFolders() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let library = f.home.appending(path: "Library")
        for legacy in ["Application Support/notproton", "Caches/notproton"] {
            try FileManager.default.createDirectory(at: library.appending(path: legacy), withIntermediateDirectories: true)
        }
        try placement(f, Calls()).place()
        #expect(text(library.appending(path: "Application Support/notproton/gptk/external/libd3dshared.dylib")) == "new gptk")
        #expect(text(library.appending(path: "Caches/notproton/engines/dxmt.tar.gz")) == "dxmt")
        #expect(!FileManager.default.fileExists(atPath: f.support.path))
    }

    @Test("Only a file ending in a UDIF trailer passes as Valve's disk image")
    func diskImage() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "koly-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appending(path: "good.dmg"), bad = dir.appending(path: "bad.dmg"), short = dir.appending(path: "short.dmg")
        try (Data(repeating: 0, count: 1000) + Data("koly".utf8) + Data(repeating: 0, count: 508)).write(to: good)
        try Data(repeating: 0, count: 2000).write(to: bad)
        try Data("koly".utf8).write(to: short)
        #expect(ValveSteam.isDiskImage(good))
        #expect(!ValveSteam.isDiskImage(bad))
        #expect(!ValveSteam.isDiskImage(short))
    }

    // MARK: - Without Apple's toolkit

    // A toolkit that passes every check but Apple's own signature, which the tests stub.
    private func addToolkit(_ f: Fixture, license: Bool = true) throws {
        let gptk = f.source.appending(path: "gptk")
        let fm = FileManager.default
        try fm.createDirectory(at: gptk.appending(path: "external/D3DMetal.framework"), withIntermediateDirectories: true)
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 0]).write(to: gptk.appending(path: "external/libd3dshared.dylib"))
        if license { try Data("apple licence".utf8).write(to: gptk.appending(path: "License.rtf")) }
    }

    private func existingToolkit(_ f: Fixture) throws -> URL {
        let mine = f.support.appending(path: "gptk/external/libd3dshared.dylib")
        try FileManager.default.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("the user's own toolkit".utf8).write(to: mine)
        return mine
    }

    @Test("A zip without the toolkit still places the engine archives and confs, and keeps this Mac's toolkit")
    func zipWithoutToolkit() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.removeItem(at: f.source.appending(path: "gptk"))
        let mine = try existingToolkit(f)
        let calls = Calls()
        let lines = Lines()
        var placement = placement(f, calls)
        placement.log = { lines.add($0) }

        let toolkit = try InstallerComponents.place(placement, check: { _ in true }, status: { calls.statuses.append($0) })

        #expect(toolkit == .notInDownload)
        #expect(text(mine) == "the user's own toolkit")
        #expect(text(f.caches.appending(path: "engines/dxmt.tar.gz")) == "dxmt")
        #expect(text(f.support.appending(path: "gamefixes-default/448510.conf")) == "BACKEND=dxmt\n")
        #expect(calls.statuses == [ComponentsPlacement.copyWithoutToolkitStatus])
        #expect(calls.resets == 1)
        #expect(lines.all.contains { $0.contains("left out") })
    }

    @Test("A toolkit that fails Apple's signature check is left out and the rest is placed")
    func toolkitNotAppleSigned() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.removeItem(at: f.source.appending(path: "gptk"))
        try addToolkit(f)
        let mine = try existingToolkit(f)

        let toolkit = try InstallerComponents.place(placement(f, Calls()), check: { $0.lastPathComponent != "D3DMetal.framework" })

        guard case .refused(let reason) = toolkit else {
            Issue.record("Unexpected outcome: \(toolkit)")
            return
        }
        #expect(reason.contains("not signed by Apple"))
        #expect(text(mine) == "the user's own toolkit")
        #expect(text(f.caches.appending(path: "engines/dxmt.tar.gz")) == "dxmt")
    }

    @Test("A toolkit without Apple's licence file is never placed")
    func toolkitWithoutLicence() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.removeItem(at: f.source.appending(path: "gptk"))
        try addToolkit(f, license: false)

        let toolkit = try InstallerComponents.place(placement(f, Calls()), check: { _ in true })

        #expect(toolkit == .refused("Apple's licence file is missing."))
        #expect(!FileManager.default.fileExists(atPath: f.support.appending(path: "gptk").path))
        #expect(text(f.support.appending(path: "gamefixes-default/448510.conf")) == "BACKEND=dxmt\n")
    }

    @Test("A whole, Apple-signed toolkit with its licence replaces this Mac's copy")
    func toolkitPlaced() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try FileManager.default.removeItem(at: f.source.appending(path: "gptk"))
        try addToolkit(f)
        let mine = try existingToolkit(f)
        let calls = Calls()

        let toolkit = try InstallerComponents.place(placement(f, calls), check: { _ in true }, status: { calls.statuses.append($0) })

        #expect(toolkit == .placed)
        #expect(FileManager.default.contents(atPath: mine.path)?.prefix(4) == Data([0xCF, 0xFA, 0xED, 0xFE]))
        #expect(text(f.support.appending(path: "gptk/License.rtf")) == "apple licence")
        #expect(calls.statuses == [ComponentsPlacement.copyStatus])
    }
}
