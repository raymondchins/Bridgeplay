import Foundation
import Testing

@testable import BridgeplayApp

// Run against a real pinned Valve bundle staged into scratch, not /Applications/Steam.app.
// The chain seals a dylib inside a bundle inside another signature.
@Suite("Steam installer")
struct SteamInstallerTests {
    @Test func backgroundResetWarning() {
        let defaults = scratchDefaults()
        let failed = SteamInstaller.resetInputAccess(["ListenEvent"], reset: { $0 }, defaults: defaults)
        #expect(failed == ["ListenEvent"])
        #expect(defaults.stringArray(forKey: "steamInputResetFailures") == ["ListenEvent"])
        #expect(SteamInstaller.resetInputAccess([], reset: { _ in [] }, defaults: defaults) == [])
        #expect(defaults.stringArray(forKey: "steamInputResetFailures") == ["ListenEvent"])
        #expect(SteamInstaller.resetInputAccess(["ListenEvent"], reset: { _ in [] }, defaults: defaults) == [])
        #expect(defaults.object(forKey: "steamInputResetFailures") == nil)
        defaults.set(["PostEvent", "ListenEvent"], forKey: "steamInputResetFailures")
        #expect(SteamInstaller.resetInputAccess(["ListenEvent"], reset: { _ in [] }, defaults: defaults) == ["PostEvent"])
        #expect(defaults.stringArray(forKey: "steamInputResetFailures") == ["PostEvent"])
    }

    // Stage the pinned bundle and compile the probe once. Tests mutate only their own copies.
    private static let seed = URL.temporaryDirectory.appending(path: "np-install-seed-\(UUID())")
    private static let template = Task { () throws -> URL in
        try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: false)
        atexit { try? FileManager.default.removeItem(at: SteamInstallerTests.seed) }
        let manifest = try ValvePackageManifest.bundled()
        let bundle = try #require(manifest.bundle)
        try makePayload(in: seed)
        return try await SteamRepair.stage(
            bundle,
            bases: manifest.bases,
            downloads: try await isolatedValveDownloads(in: seed),
            work: seed.appending(path: "staging")
        )
    }

    // A stand-in payload rather than the shipped one, so the tests do not depend on make
    // having been run. The dylib has to be a real Mach-O because it gets signed.
    private static func makePayload(in work: URL) throws {
        let root = work.appending(path: "payload")
        let signatureDir = root.appending(path: "signatures/macos.arm64")
        try FileManager.default.createDirectory(at: signatureDir, withIntermediateDirectories: true)

        let source = work.appending(path: "probe.c")
        try Data("int np_probe(void) { return 1; }\n".utf8).write(to: source)

        let dylib = root.appending(path: SupportPaths.dylibName)
        try Shell.check("/usr/bin/clang", [
            "-dynamiclib", "-o", dylib.path(percentEncoded: false), source.path(percentEncoded: false),
        ])

        let shim = root.appending(path: "overlay-shim.dylib")
        try FileManager.default.copyItem(at: dylib, to: shim)

        let iconmaker = root.appending(path: "iconmaker")
        try FileManager.default.copyItem(at: dylib, to: iconmaker)

        let appinfo = root.appending(path: "appinfo")
        try FileManager.default.copyItem(at: dylib, to: appinfo)
        let discordPresence = root.appending(path: "discord-presence")
        try FileManager.default.copyItem(at: dylib, to: discordPresence)
        let discordBridge = root.appending(path: "discord-bridge.exe")
        try FileManager.default.copyItem(at: dylib, to: discordBridge)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: root.appending(path: "run"))
        try Data("100\n".utf8).write(to: root.appending(path: "build-time"))

        try Data("{}".utf8).write(to: signatureDir.appending(path: "1788400362.json"))
        try Data("{}".utf8).write(to: signatureDir.appending(path: "1788652215.json"))
        let altFonts = root.appending(path: "fonts/alt")
        try FileManager.default.createDirectory(at: altFonts, withIntermediateDirectories: true)
        try Data("arial".utf8).write(to: root.appending(path: "fonts/arial.ttf"))
        try Data("alt arial".utf8).write(to: altFonts.appending(path: "arial.ttf"))
    }

    private struct Fixture {
        let work: URL
        let app: URL
        let payload: InstallPayload.Located
        let support: URL

        var plist: URL { app.appending(path: "Contents/Info.plist") }
        var deployedDylib: URL { app.appending(path: "Contents/MacOS/\(SupportPaths.dylibName)") }
        var signatures: URL { support.appending(path: "signatures/macos.arm64") }
        var fonts: URL { support.appending(path: "fonts") }
        var overlayShim: URL { support.appending(path: "overlay-shim.dylib") }
        var iconmaker: URL { support.appending(path: "iconmaker") }
        var appinfo: URL { support.appending(path: "appinfo") }
        var discordPresence: URL { support.appending(path: "discord-presence") }
        var discordBridge: URL { support.appending(path: "discord-bridge.exe") }
        var deployedVersion: URL { support.appending(path: "dylib.version") }
        var backups: URL { support.appending(path: "backups") }
        var bridge: URL { support.appending(path: "bridge") }
        var modifications: SteamModifications {
            SteamModifications(file: work.appending(path: "steam-bundles.json"),
                               legacyRecord: DeploymentContent.record(beside: deployedVersion))
        }
    }

    private func fixture(into work: URL) async throws -> Fixture {
        let stock = try await Self.template.value
        let staging = work.appending(path: "staging")
        let app = staging.appending(path: stock.lastPathComponent)
        let payload = work.appending(path: "payload")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: stock, to: app)
        try FileManager.default.copyItem(at: Self.seed.appending(path: "payload"), to: payload)
        return Fixture(
            work: work,
            app: app,
            payload: try InstallPayload.locate(root: payload),
            support: work.appending(path: "support")
        )
    }

    @Test("Installer fixtures isolate mutations to the app and payload")
    func isolatedFixtures() async throws {
        let work = try scratchDirectory("install-isolation")
        defer { try? FileManager.default.removeItem(at: work) }
        let first = try await fixture(into: work)
        let plist = try Data(contentsOf: first.plist)
        let dylib = try Data(contentsOf: first.payload.dylib)
        try Data("changed".utf8).write(to: first.plist)
        try Data("changed".utf8).write(to: first.payload.dylib)
        let next = work.appending(path: "next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: false)
        let second = try await fixture(into: next)
        #expect(try Data(contentsOf: second.plist) == plist)
        #expect(try Data(contentsOf: second.payload.dylib) == dylib)
    }

    // The registrar and stopper a test uses: record the call, do nothing.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var registered: [URL] = []
        func register(_ url: URL) { lock.lock(); registered.append(url); lock.unlock() }
        var registrations: [URL] { lock.lock(); defer { lock.unlock() }; return registered }
        private var resets = 0
        func resetInputAccess() { lock.lock(); resets += 1; lock.unlock() }
        var inputAccessResets: Int { lock.lock(); defer { lock.unlock() }; return resets }
        private var stopRequests = 0
        func stop() { lock.lock(); stopRequests += 1; lock.unlock() }
        var stops: Int { lock.lock(); defer { lock.unlock() }; return stopRequests }
        private var runnerLooks = 0
        // Which look at the runners this is, from 1.
        func lookAtRunners() -> Int { lock.lock(); defer { lock.unlock() }; runnerLooks += 1; return runnerLooks }
    }

    // An unattended install turns keychain prompts off for the whole process, and an ad-hoc
    // install refuses to sign meanwhile. So the first kind waits until it is alone.
    nonisolated(unsafe) private static let prompts = {
        let lock = UnsafeMutablePointer<pthread_rwlock_t>.allocate(capacity: 1)
        pthread_rwlock_init(lock, nil)
        return lock
    }()

    private func install(
        _ fixture: Fixture,
        version: String = "9.9.9-test",
        calls: Calls = Calls(),
        stopped: Bool = false,
        running: Bool = false,
        unattended: Bool = false,
        recordBuild: Bool = true,
        arm64Update: CrossOverInstall? = nil,
        afterPatch: () throws -> Void = {},
        refusedResets: [String] = [],
        runnerIsRunning: (@Sendable (URL) -> Bool)? = nil,
        launchingBuild: (URL) throws -> String? = { _ in nil },
        runnerProcesses: (String, URL) -> [RunnerProcess]? = { _, _ in [] },
        gameMayRun: @escaping () -> Bool = { false },
        stopClient: SteamInstaller.ClientStopper? = nil,
        verifyRunner: (RunnerBuild, URL) throws -> Void = { _, _ in },
        register: SteamInstaller.BundleRegistrar? = nil,
        onInputReset: ([String]) -> Void = { _ in },
        swapSupported: Bool = true,
        steamClosed: (() -> Bool)? = nil,
        recordSignature: (String?) -> Void = { _ in }
    ) throws -> InstallOutcome {
        _ = unattended ? pthread_rwlock_wrlock(Self.prompts) : pthread_rwlock_rdlock(Self.prompts)
        defer { pthread_rwlock_unlock(Self.prompts) }
        let outcome = try SteamInstaller.run(
            payload: fixture.payload,
            version: version,
            app: fixture.app,
            bridge: fixture.bridge,
            signatures: fixture.signatures,
            fonts: fixture.fonts,
            overlayShim: fixture.overlayShim,
            iconmaker: fixture.iconmaker,
            appinfo: fixture.appinfo,
            discordPresence: fixture.discordPresence,
            discordBridge: fixture.discordBridge,
            deployedVersion: fixture.deployedVersion,
            backups: fixture.backups,
            compatTools: fixture.work.appending(path: "compatibilitytools.d"),
            arm64Update: arm64Update,
            lockFolder: fixture.work,
            modifications: fixture.modifications,
            runnerIsRunning: runnerIsRunning ?? { _ in running },
            runnerProcesses: runnerProcesses,
            launchingBuild: launchingBuild,
            gameMayRun: gameMayRun,
            verifyRunner: verifyRunner,
            patchRunner: { build, root, bridge in
                guard arm64Update != nil else { return }
                _ = try NtdllPatcher.stage(build: build, runnerRoot: root, bridge: bridge)
                _ = try RunnerPatcher.install(build: build, root: root, bridge: bridge)
                try afterPatch()
            },
            stopClient: stopClient ?? { _, onStopping in
                calls.stop()
                if stopped { onStopping() }
                return stopped
            },
            unattended: unattended,
            // The scratch bundle is not the Steam that may be open on this Mac.
            steamClosed: steamClosed ?? { true },
            register: register ?? { calls.register($0) },
            resetInputAccess: { services in calls.resetInputAccess(); return refusedResets.filter(services.contains) },
            onInputReset: onInputReset,
            swapSupported: { _ in swapSupported },
            // Ad hoc, as on a Mac without the identity: this one's keychain stays out of tests.
            signingIdentity: { nil },
            recordSignature: recordSignature
        )
        if recordBuild {
            try SteamInstaller.finish(outcome, deployedVersion: fixture.deployedVersion, isCurrent: { _ in true })
        }
        return outcome
    }

    @Test("A full install puts every artifact in place and declares the insert")
    func installsEverything() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let calls = Calls()

        let outcome = try install(fixture, calls: calls)

        #expect(outcome.version == "9.9.9-test")
        #expect(outcome.signatureDatabases == 2)
        #expect(outcome.backedUpPlist)
        #expect(!outcome.stoppedClient)
        #expect(calls.inputAccessResets == 1)
        #expect(outcome.failedInputResets == [])

        let files = FileManager.default
        #expect(files.fileExists(atPath: fixture.deployedDylib.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: fixture.overlayShim.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: fixture.iconmaker.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: fixture.appinfo.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: fixture.discordPresence.path(percentEncoded: false)))
        #expect(files.isExecutableFile(atPath: fixture.discordPresence.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: fixture.discordBridge.path(percentEncoded: false)))
        #expect(
            try String(contentsOf: fixture.deployedVersion, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines) == "9.9.9-test"
        )

        // Both databases, and the arch component preserved: the dylib builds that path
        // itself, so a database one level up resolves nothing.
        let installed = try files.contentsOfDirectory(atPath: fixture.signatures.path(percentEncoded: false))
        #expect(installed.sorted() == ["1788400362.json", "1788652215.json"])

        #expect(
            SteamBundle.currentInsert(at: fixture.plist)
                == fixture.deployedDylib.path(percentEncoded: false)
        )
        #expect(calls.registrations == [fixture.app], "the bundle was not re-registered")
    }

    @Test("A reset stays known when the install fails after it")
    func reportsInputResetBeforeALaterFailure() async throws {
        let work = try scratchDirectory("install-reset-then-fail")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let calls = Calls()
        let plist = fixture.app.appending(path: "Contents/Info.plist")
        var told: [String]?

        // Another writer changing the insert trips the check after registering.
        let failure = try #require(throws: StepFailure.self) {
            try install(fixture, calls: calls, refusedResets: ["ListenEvent"], register: { _ in
                guard var dict = SteamBundle.readInfoPlist(at: plist),
                      var env = dict[SteamBundle.environmentKey] as? [String: Any] else { return }
                env[SteamBundle.insertKey] = "/elsewhere.dylib"
                dict[SteamBundle.environmentKey] = env
                try? SteamBundle.writeInfoPlist(dict, at: plist)
            }, onInputReset: { told = $0 })
        }

        #expect(failure.detail.contains("different dylib"))
        #expect(calls.inputAccessResets == 1)
        #expect(told == ["ListenEvent"])
    }

    @Test("Only an install that reset input access reports on it")
    func reportsInputResetsOnlyWhenTheyRan() async throws {
        let work = try scratchDirectory("install-input-resets")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let calls = Calls()

        #expect(try install(fixture, calls: calls).failedInputResets == [])
        #expect(try install(fixture, calls: calls).failedInputResets == nil)
        #expect(calls.inputAccessResets == 1)
    }

    @Test("A Steam that won't stop is left as it was, and the failure is the stopper's")
    func stopFailureLeavesSteamAlone() async throws {
        let work = try scratchDirectory("install-stop-failure")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let plist = try Data(contentsOf: fixture.plist)

        #expect(throws: SteamInstaller.ClientStarted.self) {
            try install(fixture, stopClient: { _, _ in throw SteamInstaller.ClientStarted() })
        }
        let refusal = try #require(throws: StepFailure.self) {
            try install(fixture, stopClient: { _, _ in
                throw StepFailure(step: "Test", detail: "Steam did not quit.")
            })
        }

        #expect(refusal.detail == "Steam did not quit.")
        #expect(try Data(contentsOf: fixture.plist) == plist)
        for untouched in [fixture.deployedDylib, fixture.bridge, fixture.deployedVersion, fixture.overlayShim] {
            #expect(!FileManager.default.fileExists(atPath: untouched.path(percentEncoded: false)))
        }
    }

    @Test("Steam is stopped before anything in or beside it changes")
    func stopsBeforeWriting() async throws {
        let work = try scratchDirectory("install-stop-order")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let calls = Calls()
        let plist = fixture.plist, dylib = fixture.deployedDylib, bridge = fixture.bridge
        let original = try Data(contentsOf: plist)

        _ = try install(fixture, stopClient: { _, _ in
            calls.stop()
            #expect((try? Data(contentsOf: plist)) == original)
            #expect(!FileManager.default.fileExists(atPath: dylib.path(percentEncoded: false)))
            #expect(!FileManager.default.fileExists(atPath: bridge.path(percentEncoded: false)))
            return true
        })

        #expect(calls.stops == 1)
        #expect(FileManager.default.fileExists(atPath: dylib.path(percentEncoded: false)))
    }

    @Test("Setting the insert keeps the rest of Valve's environment")
    func preservesValveEnvironment() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        // What Valve actually ships, asserted before the install rather than assumed.
        let before = try #require(SteamBundle.readInfoPlist(at: fixture.plist))
        let stock = try #require(before[SteamBundle.environmentKey] as? [String: Any])
        #expect(stock["LC_ALL"] as? String == "en_US.UTF-8")

        _ = try install(fixture)

        let after = try #require(SteamBundle.readInfoPlist(at: fixture.plist))
        let environment = try #require(after[SteamBundle.environmentKey] as? [String: Any])
        #expect(environment["LC_ALL"] as? String == "en_US.UTF-8", "LC_ALL is Valve's and has to survive")
        #expect(environment[SteamBundle.controllerBlockKey] as? String == SteamBundle.controllerBlockValue)
        #expect(environment.count == 3, "only the insert and the controller block should have been added")
        #expect(after["CFBundleVersion"] as? String == "6.1", "the rest of the plist was disturbed")
    }

    private func signedSteam(in work: URL) throws -> URL {
        let app = work.appending(path: "Steam.app")
        let macOS = app.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try SteamBundle.writeInfoPlist([
            "CFBundleExecutable": "steam_osx", "CFBundleIdentifier": "test.steam", "CFBundlePackageType": "APPL",
        ], at: app.appending(path: "Contents/Info.plist"))
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: macOS.appending(path: "steam_osx"))
        try Shell.check("/usr/bin/codesign", ["-f", "-s", "-", app.path])
        return app
    }

    @Test("Staged signing preserves signed files and seals unsigned cache data", arguments: [(0, 0o644), (1, 0o755), (1, 0o444), (210, 0o755)])
    func stagedSigningCache(count: Int, mode: Int) throws {
        let work = try scratchDirectory("sign")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try signedSteam(in: work)
        let macOS = app.appending(path: "Contents/MacOS")
        let signed = macOS.appending(path: "existing.tga")
        try Data("signed".utf8).write(to: signed)
        try Shell.check("/usr/bin/codesign", ["-s", "-", "-i", "test.existing", signed.path])
        try Shell.check("/usr/bin/codesign", ["-f", "-s", "-", app.path])
        let before = try BundlePublisher.fingerprint(macOS)
        let files = (0..<count).map { macOS.appending(path: "steam/cached/\($0 % 3)/icon \($0).tga") }
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.lastPathComponent.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        try SteamInstaller.replaceWithSignedBundle(app, steamClosed: { true }, keepIn: work) { candidate in
            try SteamInstaller.signStagedSteam(candidate, identity: nil, allowAdHoc: true)
        }
        try Shell.check("/usr/bin/codesign", ["--verify", "--strict", app.path])
        let after = try BundlePublisher.fingerprint(macOS)
        #expect(after["existing.tga"] == before["existing.tga"])
        if count == 0 { #expect(after == before) }
        for file in files {
            #expect(try Data(contentsOf: file) == Data(file.lastPathComponent.utf8))
        }
    }

    @Test("An unsigned Mach-O disguised as cache data still blocks staged signing", arguments: [0o644, 0o755])
    func stagedSigningRefusesMachO(mode: Int) throws {
        let work = try scratchDirectory("sign")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try signedSteam(in: work)
        let macOS = app.appending(path: "Contents/MacOS")
        let stray = macOS.appending(path: "icon.tga")
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: stray)
        try Shell.check("/usr/bin/codesign", ["--remove-signature", stray.path])
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: stray.path)
        let before = try Data(contentsOf: stray)
        do {
            try SteamInstaller.signStagedSteam(app, identity: nil, allowAdHoc: true)
            Issue.record("Accepted an unsigned executable")
        } catch let failure as StepFailure {
            #expect(failure.detail.contains("icon.tga"))
        }
        #expect(try Data(contentsOf: stray) == before)
    }

    @Test("The bundle is signed inner to outer, so every seal verifies afterwards")
    func signsInnerToOuter() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        _ = try install(fixture)

        // The outer seal covers the executable and the dylib is sealed in its own right, so
        // signing outer first would leave the bundle describing files that changed afterwards.
        for target in [fixture.deployedDylib, fixture.app.appending(path: "Contents/MacOS/steam_osx"), fixture.app] {
            let result = try Shell.run("/usr/bin/codesign", ["--verify", "--strict", target.path(percentEncoded: false)])
            #expect(result.succeeded, "\(target.lastPathComponent) does not verify: \(result.stderr)")
        }

        // Valve's authority is gone, which is the whole reason repair replaces the bundle
        // rather than editing it back.
        let described = try Shell.run("/usr/bin/codesign", ["-dvv", fixture.app.path(percentEncoded: false)])
        #expect(!(described.stdout + described.stderr).contains("TeamIdentifier=MXGJJ98X76"))
    }

    @Test("A Steam carrying Finder info or a resource fork still installs, and only those are cleared")
    func installsOverFinderData() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let app = fixture.app.path(percentEncoded: false)
        let icon = fixture.app.appending(path: "Icon\r").path(percentEncoded: false)
        try Data().write(to: URL(filePath: icon))
        try Shell.check("/usr/bin/xattr", ["-w", "com.apple.ResourceFork", "icns", icon])
        try Shell.check("/usr/bin/xattr", ["-wx", "com.apple.FinderInfo", String(repeating: "0", count: 64), icon])
        try Shell.check("/usr/bin/xattr", [
            "-wx", "com.apple.FinderInfo", "0000000000000000040000000000000000000000000000000000000000000000", app,
        ])
        try Shell.check("/usr/bin/xattr", ["-w", "com.bridgeplay.keep", "1", app])
        #expect(!(try Shell.run("/usr/bin/codesign", ["-f", "-s", "-", app])).succeeded)

        _ = try install(fixture)

        let verified = try Shell.run("/usr/bin/codesign", ["--verify", "--strict", app])
        #expect(verified.succeeded, "\(verified.stderr)")
        let left = try Shell.run("/usr/bin/xattr", ["-lr", app]).stdout
        #expect(!left.contains("com.apple.FinderInfo"))
        #expect(!left.contains("com.apple.ResourceFork"))
        #expect(left.contains("com.bridgeplay.keep"))
    }

    @Test("An insert belonging to something else stops the install and is left alone")
    func refusesForeignInsert() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        let foreign = "/Applications/Steam.app/Contents/MacOS/somethingelse.dylib"
        try SteamInstaller.setInsert(at: fixture.plist, to: URL(filePath: foreign))

        do {
            _ = try install(fixture)
            Issue.record("an install over a foreign insert was allowed")
        } catch let failure as SteamInstaller.ForeignInsert {
            #expect(failure.tool == "somethingelse.dylib")
            #expect(failure.localizedDescription.contains("somethingelse.dylib is already set up in Steam"))
        }

        #expect(SteamBundle.currentInsert(at: fixture.plist) == foreign, "the foreign insert was modified")
        #expect(
            !FileManager.default.fileExists(atPath: fixture.deployedDylib.path(percentEncoded: false)),
            "the dylib was copied in despite the refusal"
        )
    }

    @Test("An insert another tool adds after preflight is still refused, on the staged copy")
    func refusesForeignInsertAddedAfterPreflight() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let foreign = "/Applications/Steam.app/Contents/MacOS/somethingelse.dylib"

        #expect(throws: SteamInstaller.ForeignInsert.self) {
            try install(fixture, stopClient: { _, _ in
                try SteamInstaller.setInsert(at: fixture.plist, to: URL(filePath: foreign))
                return false
            })
        }
        #expect(SteamBundle.currentInsert(at: fixture.plist) == foreign, "the foreign insert was replaced")
    }

    @Test("Installing over an existing install is allowed and refreshes it")
    func reinstallIsAllowed() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        _ = try install(fixture, version: "1.0.0")
        let second = try install(fixture, version: "2.0.0")

        #expect(second.version == "2.0.0")
        #expect(
            try String(contentsOf: fixture.deployedVersion, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines) == "2.0.0"
        )
        // Taken by the first install, and not retaken: a backup of what Bridgeplay itself
        // left behind is not a backup of the original.
        #expect(second.backedUpPlist == false)
    }

    @Test("A failure while signing puts the plist back, so the bundle still starts")
    func revertsInsertWhenSigningFails() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        let before = try Data(contentsOf: fixture.plist)

        // Signing walks inner to outer with the client executable second, so removing it fails
        // between the insert and the signature. That window left a Steam its own seal misses.
        try FileManager.default.removeItem(at: fixture.app.appending(path: "Contents/MacOS/steam_osx"))

        let failure = try #require(throws: StepFailure.self) { try install(fixture) }

        // Asserting where the failure came from, because a test that stopped earlier
        // than the signing step would pass on a plist that was never touched.
        #expect(
            failure.detail.contains("could not be signed"),
            "the install failed before the window this test is about: \(failure.detail)"
        )
        #expect(
            try Data(contentsOf: fixture.plist) == before,
            "the plist kept the insert, so the executable no longer matches its signature"
        )
        #expect(SteamBundle.currentInsert(at: fixture.plist) == nil)
        #expect(!FileManager.default.fileExists(atPath: DeploymentContent.record(beside: fixture.deployedVersion).path))
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedVersion.path))
    }

    @Test("Failed signing leaves the original Steam bundle intact")
    func signingFailureLeavesSteamUntouched() async throws {
        struct SigningFailed: Error {}
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let original = try Data(contentsOf: fixture.plist)
        #expect(throws: SigningFailed.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { candidate in
                try Data("changed".utf8).write(to: SupportPaths.Steam.infoPlist(inBundle: candidate))
                throw SigningFailed()
            }
        }
        #expect(try Data(contentsOf: fixture.plist) == original)
        #expect(SteamInstaller.sealIsIntact(fixture.app))
    }

    @Test("Steam opening while the candidate is signed prevents publishing")
    func clientRestartPreventsPublishing() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let original = try Data(contentsOf: fixture.plist)
        var closed = true
        #expect(throws: SteamInstaller.ClientStarted.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { closed }) { candidate in
                try Data("changed".utf8).write(to: SupportPaths.Steam.infoPlist(inBundle: candidate))
                closed = false
            }
        }
        #expect(try Data(contentsOf: fixture.plist) == original)
        #expect(SteamInstaller.sealIsIntact(fixture.app))
    }

    @Test("Signing a staged copy refuses an executable directory outside the bundle")
    func signingDoesNotFollowExternalLinks() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let executableDirectory = fixture.app.appending(path: "Contents/MacOS")
        let outside = work.appending(path: "outside")
        try FileManager.default.moveItem(at: executableDirectory, to: outside)
        try FileManager.default.createSymbolicLink(at: executableDirectory, withDestinationURL: outside)

        #expect(throws: StepFailure.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { _ in
                Issue.record("staged signing followed the external link")
            }
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: executableDirectory.path) == outside.path)
    }

    @Test("Staged signing works when Steam's owner cannot write to the parent folder")
    func stagedSigningWithReadOnlyParent() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let parent = fixture.app.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }

        _ = try install(fixture)

        #expect(SteamBundle.currentInsert(at: fixture.plist) == fixture.deployedDylib.path)
        let verified = try Shell.run("/usr/bin/codesign", ["--verify", "--strict", fixture.app.path])
        #expect(verified.succeeded, "\(verified.stderr)")
    }

    @Test("An account-only install completes a reset interrupted after signing")
    func pendingInputResetCompletesOnRetry() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture)
        let requirement = try #require(SteamInstaller.designatedRequirement(of: fixture.app))
        let state = fixture.support.appending(path: "steam-input-signing-state.json")
        let app = fixture.app.resolvingSymlinksInPath().path
        struct SigningState: Codable { let observed: String; let pending: [String: Set<String>] }
        try JSONEncoder().encode([app: SigningState(observed: requirement, pending: [requirement: ["Accessibility"], "unpublished candidate": ["ListenEvent"]])])
            .write(to: state)
        let calls = Calls()

        _ = try install(fixture, calls: calls, refusedResets: ["Accessibility", "ListenEvent"])
        let waiting = try JSONDecoder().decode([String: SigningState].self, from: Data(contentsOf: state))
        #expect(waiting[app]?.pending == [requirement: ["Accessibility"], "unpublished candidate": ["ListenEvent"]])

        _ = try install(fixture, calls: calls)
        let finished = try JSONDecoder().decode([String: SigningState].self, from: Data(contentsOf: state))
        #expect(calls.inputAccessResets == 2)
        #expect(finished[app]?.pending == ["unpublished candidate": ["ListenEvent"]])

        try JSONEncoder().encode(waiting).write(to: state)
        try SteamInstaller.acknowledgeInputReset(app: fixture.app, support: fixture.support)
        #expect(try install(fixture, calls: calls).failedInputResets == nil)
        #expect(calls.inputAccessResets == 2)
    }

    @Test("A signing requirement change supersedes an earlier partial reset")
    func changedRequirementRetriesEveryInputService() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture)
        let requirement = try #require(SteamInstaller.designatedRequirement(of: fixture.app))
        let app = fixture.app.resolvingSymlinksInPath().path
        struct SigningState: Encodable { let observed: String; let pending: [String: Set<String>] }
        let previous = SigningState(observed: "another account's requirement", pending: [requirement: ["Accessibility"]])
        let state = fixture.support.appending(path: "steam-input-signing-state.json")
        try JSONEncoder().encode([app: previous]).write(to: state)

        let outcome = try install(fixture, refusedResets: SteamInstaller.inputAccessServices)

        #expect(outcome.failedInputResets == SteamInstaller.inputAccessServices)
    }

    @Test("Changes to another Steam resource invalidate the staged candidate")
    func otherChangesPreventPublishing() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let changed = fixture.app.appending(path: "Contents/other-resource")
        #expect(throws: StepFailure.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { _ in
                try Data("changed".utf8).write(to: changed)
            }
        }
        #expect(try String(contentsOf: changed, encoding: .utf8) == "changed")
        #expect(SteamBundle.currentInsert(at: fixture.plist) == nil, "the signed candidate stayed in place")
        #expect(!FileManager.default.fileExists(atPath: fixture.app.deletingLastPathComponent()
            .appending(path: BundlePublisher.stagingName(for: fixture.app.lastPathComponent)).path))
    }

    @Test("A permission change made while the copy is signed sends Steam back as it was")
    func modeChangePreventsPublishing() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let executable = fixture.app.appending(path: "Contents/MacOS/steam_osx")
        #expect(throws: StepFailure.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { candidate in
                try Data("new".utf8).write(to: candidate.appending(path: "Contents/Resources/bridgeplay-publish-test"))
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            }
        }
        let mode = try FileManager.default.attributesOfItem(atPath: executable.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        #expect(!FileManager.default.fileExists(atPath: fixture.app.appending(path: "Contents/Resources/bridgeplay-publish-test").path))
    }

    @Test("A Steam that changed and then started is kept beside it, not deleted")
    func changedSteamIsKeptWhenItCannotGoBack() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let changed = fixture.app.appending(path: "Contents/updated-by-steam")
        var checks = 0
        #expect(throws: StepFailure.self) {
            // Written after the pre-exchange check, so only the swap shows it.
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: {
                checks += 1
                if checks == 2 { try? Data("update".utf8).write(to: changed) }
                return checks < 3
            }) { _ in }
        }
        let folder = fixture.app.deletingLastPathComponent()
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("-kept-") }
        #expect(kept.count == 1)
        let keptUpdate = folder.appending(path: kept.first ?? "none").appending(path: fixture.app.lastPathComponent)
            .appending(path: "Contents/updated-by-steam")
        #expect(try String(contentsOf: keptUpdate, encoding: .utf8) == "update")
    }

    @Test("A Steam that changed while the copy was signed is left live, with nothing displaced")
    func changeBeforeExchangeIsCaughtFirst() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let changed = fixture.app.appending(path: "Contents/updated-by-steam")
        #expect(throws: StepFailure.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { candidate in
                try Data("new".utf8).write(to: candidate.appending(path: "Contents/Resources/bridgeplay-publish-test"))
                try Data("update".utf8).write(to: changed)
            }
        }
        #expect(try String(contentsOf: changed, encoding: .utf8) == "update")
        #expect(!FileManager.default.fileExists(atPath: fixture.app.appending(path: "Contents/Resources/bridgeplay-publish-test").path))
        let folder = fixture.app.deletingLastPathComponent()
        #expect(try !FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.contains("-kept-") })
    }

    @Test("A leftover whose journal can't be looked up is kept, not deleted")
    func unsearchableLeftoverIsKept() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let folder = fixture.app.deletingLastPathComponent()
        let staging = folder.appending(path: BundlePublisher.stagingName(for: fixture.app.lastPathComponent))
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: fixture.app, to: staging.appending(path: fixture.app.lastPathComponent))
        try Data("{}".utf8).write(to: staging.appending(path: "journal.json"))
        // Without search permission the journal lookup fails with EACCES, not ENOENT.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        try BundlePublisher.removeStaleStaging(of: fixture.app, keepIn: fixture.support)
        let kept = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.contains("-kept-") })
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.appending(path: kept).path)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: kept).appending(path: "journal.json").path))
    }

    @Test("A crash after the exchange leaves a staging folder the next run clears or keeps by its journal")
    func staleStagingFollowsTheJournal() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let folder = fixture.app.deletingLastPathComponent()
        let staging = folder.appending(path: BundlePublisher.stagingName(for: fixture.app.lastPathComponent))
        let staged = staging.appending(path: fixture.app.lastPathComponent)
        struct Journal: Encodable { let original: [String: String]; let candidate: [String: String] }

        // The displaced bundle matches the journal: an ordinary leftover, removed.
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: fixture.app, to: staged)
        let print = try BundlePublisher.fingerprint(staged)
        try JSONEncoder().encode(Journal(original: print, candidate: [:])).write(to: staging.appending(path: "journal.json"))
        try BundlePublisher.removeStaleStaging(of: fixture.app, keepIn: fixture.support)
        #expect(!FileManager.default.fileExists(atPath: staging.path))

        // It matches neither: a Steam that changed meanwhile, moved aside and kept.
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: fixture.app, to: staged)
        try Data("update".utf8).write(to: staged.appending(path: "Contents/updated-by-steam"))
        try JSONEncoder().encode(Journal(original: print, candidate: [:])).write(to: staging.appending(path: "journal.json"))
        try BundlePublisher.removeStaleStaging(of: fixture.app, keepIn: fixture.support)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.contains("-kept-") })
    }

    @Test("A second change during the swap back is kept too")
    func secondChangeDuringRollbackIsKept() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        var checks = 0
        #expect(throws: StepFailure.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: {
                checks += 1
                if checks == 2 { try? Data("first".utf8).write(to: fixture.app.appending(path: "Contents/first-change")) }
                if checks == 3 { try? Data("second".utf8).write(to: fixture.app.appending(path: "Contents/second-change")) }
                return true
            }) { _ in }
        }
        let folder = fixture.app.deletingLastPathComponent()
        let kept = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.contains("-kept-") })
        let keptBundle = folder.appending(path: kept).appending(path: fixture.app.lastPathComponent)
        #expect(FileManager.default.fileExists(atPath: keptBundle.appending(path: "Contents/second-change").path))
        #expect(FileManager.default.fileExists(atPath: fixture.app.appending(path: "Contents/first-change").path))
    }

    // A small bundle for the publish checks: no download and no signing, so only the
    // exchange and its fingerprints are under test.
    private func plainBundle(in work: URL) throws -> URL {
        let app = work.appending(path: "Steam.app")
        let macos = app.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: macos.appending(path: "steam_osx"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macos.appending(path: "steam_osx").path)
        try Data("<plist/>".utf8).write(to: app.appending(path: "Contents/Info.plist"))
        try Data("script".utf8).write(to: app.appending(path: "Contents/MacOS/helper.sh"))
        try FileManager.default.createSymbolicLink(atPath: app.appending(path: "Contents/Current").path, withDestinationPath: "MacOS")
        return app
    }

    private func setAttribute(_ name: String, _ value: String = "x", on url: URL) {
        let bytes = Array(value.utf8)
        #expect(setxattr(url.path, name, bytes, bytes.count, 0, XATTR_NOFOLLOW) == 0, "setxattr \(name)")
    }

    private func setFlags(_ flags: UInt32, on url: URL) {
        var info = stat()
        #expect(lstat(url.path, &info) == 0)
        #expect(lchflags(url.path, info.st_flags | flags) == 0)
    }

    private func flags(of url: URL) -> UInt32 {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_flags : 0
    }

    // Publishes the bundle with a marker written into the copy; `prepared` says whether it got that far.
    private func publishPlain(
        _ app: URL, keepIn: URL, steamClosed: () -> Bool = { true }, check: (URL) throws -> Void = { _ in }
    ) throws {
        try BundlePublisher.publish(app, steamClosed: steamClosed, keepIn: keepIn, check: check) { candidate in
            try Data("signed".utf8).write(to: candidate.appending(path: "Contents/bridgeplay-publish-test"))
        }
    }

    private func keptCopies(beside app: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path).filter { $0.contains("-kept-") }
    }

    @Test("The fingerprint ignores what macOS changes on its own and sees the payload")
    func fingerprintIsThePayload() throws {
        let work = try scratchDirectory("fingerprint")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try plainBundle(in: work)
        let executable = app.appending(path: "Contents/MacOS/steam_osx")
        let before = try BundlePublisher.fingerprint(app)

        setFlags(UInt32(UF_TRACKED), on: app)
        setFlags(UInt32(UF_TRACKED), on: executable)
        for name in ["com.apple.macl", "com.apple.quarantine", "com.apple.lastuseddate#PS",
                     "com.apple.metadata:kMDItemWhereFroms", "com.apple.provenance"] {
            setAttribute(name, on: app)
            setAttribute(name, on: executable)
        }
        #expect(chmod(executable.path, 0o4755) == 0)
        #expect(try BundlePublisher.fingerprint(app) == before)

        #expect(chmod(executable.path, 0o4700) == 0)
        #expect(try BundlePublisher.fingerprint(app) != before, "a permission change")
        #expect(chmod(executable.path, 0o755) == 0)
        #expect(try BundlePublisher.fingerprint(app) == before)

        // A script's signature lives in its extended attributes, so it is payload.
        setAttribute("com.apple.cs.CodeSignature", "signature", on: app.appending(path: "Contents/MacOS/helper.sh"))
        #expect(try BundlePublisher.fingerprint(app) != before, "a code signature attribute")

        // Two spellings of the same name are equal as Swift strings but are different targets.
        let link = app.appending(path: "Contents/Accented").path
        // symlink(2) keeps the bytes; FileManager would normalize both to one spelling.
        #expect(symlink("caf\u{E9}", link) == 0)
        let composed = try BundlePublisher.fingerprint(app)
        try FileManager.default.removeItem(atPath: link)
        #expect(symlink("cafe\u{301}", link) == 0)
        #expect(try BundlePublisher.fingerprint(app) != composed, "a link retargeted to another spelling")

        // The same for a file renamed to another spelling of its name.
        let nfc = app.appending(path: "Contents").path + "/caf\u{E9}.txt"
        let fd = open(nfc, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        #expect(fd >= 0)
        close(fd)
        let renamedFrom = try BundlePublisher.fingerprint(app)
        #expect(rename(nfc, app.appending(path: "Contents").path + "/cafe\u{301}.txt") == 0)
        #expect(try BundlePublisher.fingerprint(app) != renamedFrom, "a file renamed to another spelling")
    }

    @Test("A copy that loses UF_TRACKED, setuid or com.apple.macl still publishes")
    func cloneLosingSystemMetadataPublishes() throws {
        let work = try scratchDirectory("publish")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try plainBundle(in: work)
        let executable = app.appending(path: "Contents/MacOS/steam_osx")
        // What macOS leaves on an app in /Applications.
        setFlags(UInt32(UF_TRACKED), on: app)
        setFlags(UInt32(UF_TRACKED), on: executable)
        setAttribute("com.apple.macl", on: app)
        #expect(chmod(executable.path, 0o4755) == 0)

        try publishPlain(app, keepIn: work.appending(path: "support"), check: { candidate in
            // clonefileat drops the flag and setuid by itself; macl goes on one file and off another.
            #expect(flags(of: candidate) & UInt32(UF_TRACKED) == 0, "the clone kept UF_TRACKED, so this test proves less")
            #expect(removexattr(candidate.path, "com.apple.macl", XATTR_NOFOLLOW) == 0)
            setAttribute("com.apple.macl", on: candidate.appending(path: "Contents/Info.plist"))
        })

        #expect(FileManager.default.fileExists(atPath: app.appending(path: "Contents/bridgeplay-publish-test").path))
        #expect(try keptCopies(beside: app).isEmpty)
    }

    @Test("Metadata macOS changes on Steam during the exchange doesn't send Steam back")
    func systemMetadataAroundTheExchangePublishes() throws {
        let work = try scratchDirectory("publish")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try plainBundle(in: work)
        setFlags(UInt32(UF_TRACKED), on: app)
        var checks = 0
        try publishPlain(app, keepIn: work.appending(path: "support"), steamClosed: {
            checks += 1
            // After the last look before the exchange, so only the one after it sees these.
            if checks == 2 {
                #expect(lchflags(app.path, 0) == 0)
                setAttribute("com.apple.macl", on: app)
                setAttribute("com.apple.quarantine", on: app.appending(path: "Contents/Info.plist"))
                setAttribute("com.apple.metadata:kMDItemLastUsedDate", on: app.appending(path: "Contents/MacOS/steam_osx"))
            }
            return true
        })
        #expect(FileManager.default.fileExists(atPath: app.appending(path: "Contents/bridgeplay-publish-test").path))
        #expect(try keptCopies(beside: app).isEmpty)
    }

    @Test("A change to Steam's payload during the exchange still sends Steam back",
          arguments: ["content", "added", "removed", "link", "permission", "signature attribute"])
    func payloadChangeAroundTheExchangeIsRefused(change: String) throws {
        let work = try scratchDirectory("publish")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try plainBundle(in: work)
        let contents = app.appending(path: "Contents")
        var checks = 0
        #expect(throws: StepFailure.self) {
            try publishPlain(app, keepIn: work.appending(path: "support"), steamClosed: {
                checks += 1
                guard checks == 2 else { return true }
                switch change {
                case "content": try? Data("<plist>new</plist>".utf8).write(to: contents.appending(path: "Info.plist"))
                case "added": try? Data("new".utf8).write(to: contents.appending(path: "added"))
                case "removed": try? FileManager.default.removeItem(at: contents.appending(path: "MacOS/helper.sh"))
                case "link":
                    try? FileManager.default.removeItem(at: contents.appending(path: "Current"))
                    try? FileManager.default.createSymbolicLink(atPath: contents.appending(path: "Current").path, withDestinationPath: "Resources")
                case "permission": _ = chmod(contents.appending(path: "MacOS/steam_osx").path, 0o700)
                default: setAttribute("com.apple.cs.CodeSignature", "signature", on: contents.appending(path: "MacOS/helper.sh"))
                }
                return true
            })
        }
        #expect(!FileManager.default.fileExists(atPath: contents.appending(path: "bridgeplay-publish-test").path))
        #expect(try keptCopies(beside: app).count == 1)
        // The changed Steam is the one live again, not a copy from before the change.
        switch change {
        case "content": #expect(try String(contentsOf: contents.appending(path: "Info.plist"), encoding: .utf8) == "<plist>new</plist>")
        case "added": #expect(FileManager.default.fileExists(atPath: contents.appending(path: "added").path))
        case "removed": #expect(!FileManager.default.fileExists(atPath: contents.appending(path: "MacOS/helper.sh").path))
        case "link": #expect(try FileManager.default.destinationOfSymbolicLink(atPath: contents.appending(path: "Current").path) == "Resources")
        case "permission":
            let mode = try FileManager.default.attributesOfItem(atPath: contents.appending(path: "MacOS/steam_osx").path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
        default: #expect(getxattr(contents.appending(path: "MacOS/helper.sh").path, "com.apple.cs.CodeSignature", nil, 0, 0, XATTR_NOFOLLOW) > 0)
        }
    }

    @Test("A Steam that can't be read fails as unreadable, not as changed")
    func unreadableSteamIsItsOwnFailure() throws {
        let work = try scratchDirectory("publish")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try plainBundle(in: work)
        #expect(chmod(app.appending(path: "Contents/Info.plist").path, 0) == 0)
        #expect(throws: BundlePublisher.Unreadable.self) {
            try BundlePublisher.publish(app, steamClosed: { true }, keepIn: work.appending(path: "support")) { _ in
                Issue.record("prepared a copy of a Steam that couldn't be read")
            }
        }
        #expect(try keptCopies(beside: app).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: work.appending(path: BundlePublisher.stagingName(for: "Steam.app")).path))
    }

    @Test("A Steam that can't be read after the exchange goes back and fails as unreadable")
    func unreadableAfterTheExchangeGoesBack() throws {
        let work = try scratchDirectory("publish")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try plainBundle(in: work)
        var checks = 0
        #expect(throws: BundlePublisher.Unreadable.self) {
            try publishPlain(app, keepIn: work.appending(path: "support"), steamClosed: {
                checks += 1
                if checks == 2 { _ = chmod(app.appending(path: "Contents/Info.plist").path, 0) }
                return true
            })
        }
        #expect(!FileManager.default.fileExists(atPath: app.appending(path: "Contents/bridgeplay-publish-test").path))
        #expect(try keptCopies(beside: app).count == 1)
        // What went back is the Steam that couldn't be read, still as it was.
        var info = stat()
        #expect(lstat(app.appending(path: "Contents/Info.plist").path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0)
    }

    @Test("A group change made while the copy is signed sends Steam back as it was")
    func groupChangePreventsPublishing() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let resource = fixture.app.appending(path: "Contents/Info.plist")
        var info = stat()
        #expect(lstat(resource.path, &info) == 0)
        let groups = (try Shell.run("/usr/bin/id", ["-G"]).stdout).split(separator: " ")
            .compactMap { gid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let other = try #require(groups.first { $0 != info.st_gid }, "this account belongs to only one group")
        #expect(throws: StepFailure.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { _ in
                #expect(lchown(resource.path, uid_t.max, other) == 0)
            }
        }
        #expect(lstat(resource.path, &info) == 0)
        #expect(info.st_gid == other)
    }

    @Test("In a read-only folder, a Steam replaced while the copy is signed is left alone")
    func replacedBundleInReadOnlyFolderIsNotPatched() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let parent = fixture.app.deletingLastPathComponent()
        let aside = work.appending(path: "moved-away.app")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }
        #expect(throws: StepFailure.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }, keepIn: fixture.support) { candidate in
                try Data("new".utf8).write(to: candidate.appending(path: "Contents/Resources/bridgeplay-publish-test"))
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
                try FileManager.default.moveItem(at: fixture.app, to: aside)
                try FileManager.default.copyItem(at: aside, to: fixture.app)
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: aside.appending(path: "Contents/Resources/bridgeplay-publish-test").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.app.appending(path: "Contents/Resources/bridgeplay-publish-test").path))
    }

    @Test("In a read-only folder, a crash leftover that doesn't match its journal is kept in the support folder")
    func readOnlyFolderLeftoverIsKept() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let staging = try BundlePublisher.stagingFolder(for: fixture.app.resolvingSymlinksInPath(), beside: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        let contents = staging.appending(path: fixture.app.lastPathComponent).appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.app.appending(path: "Contents"), to: contents)
        let print = try BundlePublisher.fingerprint(contents)
        try Data("update".utf8).write(to: contents.appending(path: "updated-by-steam"))
        struct Journal: Encodable { let original: [String: String]; let candidate: [String: String] }
        try JSONEncoder().encode(Journal(original: print, candidate: [:])).write(to: staging.appending(path: "journal.json"))

        try BundlePublisher.removeStaleStaging(of: fixture.app, keepIn: fixture.support)

        #expect(!FileManager.default.fileExists(atPath: staging.path))
        let kept = try #require(try FileManager.default.contentsOfDirectory(atPath: fixture.support.path).first { $0.hasPrefix("kept-steam-") })
        #expect(FileManager.default.fileExists(atPath: fixture.support.appending(path: kept)
            .appending(path: "\(fixture.app.lastPathComponent)/Contents/updated-by-steam").path))
    }

    @Test("A leftover whose journal can't be read is kept, not deleted")
    func unreadableJournalKeepsLeftover() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let folder = fixture.app.deletingLastPathComponent()
        let staging = folder.appending(path: BundlePublisher.stagingName(for: fixture.app.lastPathComponent))
        try FileManager.default.createDirectory(at: staging.appending(path: fixture.app.lastPathComponent), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: staging.appending(path: "journal.json"))

        try BundlePublisher.removeStaleStaging(of: fixture.app, keepIn: fixture.support)

        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.contains("-kept-") })
    }

    @Test("An ad hoc signature is recorded before the signed Steam is published")
    func adHocRecordedBeforePublishing() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        var recorded: [String?] = []
        _ = try install(fixture, recordSignature: { recorded.append($0) })
        #expect(recorded.count >= 2, "the ad hoc requirement was only recorded after the exchange")
        #expect(recorded.first??.contains("cdhash") == true)
    }

    @Test("A publish that fails with the signed copy left live records that copy's dylib")
    func failedPublishWithCandidateLiveTracksItsDylib() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: true)
        let record = DeploymentContent.record(beside: fixture.deployedVersion)
        let old = DeploymentContent.Build(version: "1.2.9", builtAt: 1, dylibHashes: ["stale"])
        try JSONEncoder().encode(old).write(to: record)
        var signed = false, checks = 0
        #expect(throws: (any Error).self) {
            // Steam changes right before the exchange and starts right after it: the signed copy stays.
            _ = try install(fixture, steamClosed: {
                guard signed else { return true }
                checks += 1
                if checks == 1 { try? Data("update".utf8).write(to: fixture.app.appending(path: "Contents/updated-by-steam")) }
                return checks == 1
            }, recordSignature: { _ in signed = true })
        }
        #expect(FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
        let recorded = try #require(try DeploymentContent.readBuild(at: record))
        #expect(recorded.version == old.version)
        #expect(recorded.dylibHashes == (try MachOBuild.hashesIgnoringSignature(of: fixture.payload.dylib)))
    }

    @Test("A publish that fails records the signature Steam kept, not the staged one")
    func failedPublishCorrectsRecordedSignature() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let kept = SteamInstaller.designatedRequirement(of: fixture.app)
        var closed = true
        var recorded: [String?] = []
        #expect(throws: (any Error).self) {
            // Steam opens right after the staged copy is signed, so the exchange is refused.
            _ = try install(fixture, steamClosed: { closed }, recordSignature: { recorded.append($0); closed = false })
        }
        #expect(recorded.count == 2)
        #expect(recorded.last == kept)
    }

    @Test("Each account stages under its own name")
    func stagingIsPerAccount() {
        #expect(BundlePublisher.stagingName(for: "Steam.app", uid: 501) != BundlePublisher.stagingName(for: "Steam.app", uid: 502))
    }

    @Test("A volume without directory exchange is refused before Steam is copied or signed")
    func volumeWithoutSwapIsRefusedFirst() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let before = try BundlePublisher.fingerprint(fixture.app)
        #expect(throws: BundlePublisher.Unsupported.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }, swapSupported: { _ in false }) { _ in
                Issue.record("signed a copy on a volume that can't publish it")
            }
        }
        #expect(try BundlePublisher.fingerprint(fixture.app) == before)
        let left = try FileManager.default.contentsOfDirectory(atPath: fixture.app.deletingLastPathComponent().path)
        #expect(!left.contains { $0.hasPrefix(".bridgeplay-signing") })
    }

    @Test("An install on a volume without directory exchange stops before Steam is asked to quit")
    func installRefusesNonAtomicVolumeBeforeStopping() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let before = try BundlePublisher.fingerprint(fixture.app)
        let calls = Calls()
        #expect(throws: BundlePublisher.Unsupported.self) {
            try install(fixture, calls: calls, recordBuild: false, swapSupported: false)
        }
        #expect(calls.stops == 0)
        #expect(try BundlePublisher.fingerprint(fixture.app) == before)
    }

    @Test("The volume probe sees directory exchange on the scratch volume")
    func scratchVolumeSupportsSwap() throws {
        #expect(BundlePublisher.swapSupported(URL.temporaryDirectory))
    }

    // Point BRIDGEPLAY_NON_APFS_DIR at a folder on an HFS+ or exFAT volume, for example a
    // mounted `hdiutil create -fs HFS+` image: the install must stop with Steam untouched.
    @Test("A real non-APFS volume refuses the install and keeps Steam as it was",
          .enabled(if: ProcessInfo.processInfo.environment["BRIDGEPLAY_NON_APFS_DIR"] != nil))
    func realNonAPFSVolume() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["BRIDGEPLAY_NON_APFS_DIR"]))
        #expect(!BundlePublisher.swapSupported(root))
        let work = root.appending(path: "np-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let before = try BundlePublisher.fingerprint(fixture.app)
        #expect(throws: BundlePublisher.Unsupported.self) {
            try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { _ in
                Issue.record("signed a copy on a volume that can't publish it")
            }
        }
        #expect(try BundlePublisher.fingerprint(fixture.app) == before)
    }

    @Test("A staging folder left by a crash is removed by the next install")
    func staleStagingIsRemoved() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let stale = fixture.app.deletingLastPathComponent()
            .appending(path: BundlePublisher.stagingName(for: fixture.app.lastPathComponent))
        try FileManager.default.createDirectory(at: stale.appending(path: "Steam.app/Contents"), withIntermediateDirectories: true)

        _ = try install(fixture)

        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(SteamBundle.currentInsert(at: fixture.plist) == fixture.deployedDylib.path)
        #expect(SteamInstaller.sealIsIntact(fixture.app))
    }

    @Test("A published bundle replaces Steam whole and leaves no staging behind")
    func publishLeavesNoStaging() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let marker = "Contents/Resources/bridgeplay-publish-test"
        try SteamInstaller.replaceWithSignedBundle(fixture.app, steamClosed: { true }) { candidate in
            try Data("new".utf8).write(to: candidate.appending(path: marker))
        }
        #expect(try String(contentsOf: fixture.app.appending(path: marker), encoding: .utf8) == "new")
        let left = try FileManager.default.contentsOfDirectory(atPath: fixture.app.deletingLastPathComponent().path)
        #expect(!left.contains { $0.hasPrefix(".bridgeplay-signing") })
    }

    @Test("A revert that also failed names the install step once")
    func revertFailureSaysTheStepOnce() {
        let signing = StepFailure(step: SteamInstaller.step, detail: "x could not be signed.", retryable: true)
        let failure = SteamInstaller.revertFailed(signing, WriteRefused(path: "/x", remedy: .ownership))
        let message = failure.localizedDescription
        #expect(message.hasPrefix("\(SteamInstaller.step): x could not be signed."))
        #expect(!message.contains("\(SteamInstaller.step): \(SteamInstaller.step)"))
        #expect(failure.retryable)

        // A failure from another step keeps its own name.
        let other = SteamInstaller.revertFailed(StepFailure(step: "Keychain", detail: "locked"), WriteRefused(path: "/x", remedy: .ownership))
        #expect(other.detail.hasPrefix("Keychain: locked"))
        #expect(!other.retryable)
    }

    @Test("A revert refused by permissions says what is holding it off")
    func revertFailureCarriesTheRemedy() {
        let signing = StepFailure(step: SteamInstaller.step, detail: "x could not be signed.")
        let refused = SteamInstaller.revertFailed(signing, WriteRefused(path: "/x", remedy: .appManagement))
        #expect(refused.detail.contains(Remedy.appManagement.advice))

        let rooted = SteamInstaller.revertFailed(signing, WriteRefused(path: "/x", remedy: .rootOwned(handOver: "/Applications/Steam.app")))
        #expect(rooted.detail.contains(Remedy.chownCommand("/Applications/Steam.app")))

        // Any other failure is reported as it is, with no advice to add.
        let started = SteamInstaller.revertFailed(signing, SteamInstaller.ClientStarted())
        #expect(started.detail.hasSuffix("Use Repair Steam to restore it."))
    }

    @Test("A broken seal this account can't sign again is reported, not taken as installed")
    func brokenSealElsewhereIsReported() throws {
        let other = try #require(SteamInstaller.brokenSealDetail(.otherAccount))
        #expect(other.contains("may not start"))
        #expect(other.contains("account that owns Steam"))
        #expect(SteamInstaller.brokenSealDetail(.rootOwned(handOver: nil))?.contains("may not start") == true)
        // These keep the write refusal, whose remedy says what to change on this Mac.
        #expect(SteamInstaller.brokenSealDetail(.appManagement) == nil)
        #expect(SteamInstaller.brokenSealDetail(.ownership) == nil)
    }

    private static func codesignResult(_ stderr: String) -> CommandResult {
        CommandResult(status: stderr.isEmpty ? 0 : 1, stdout: "", stderr: stderr)
    }

    @Test("codesign's internal error is retried after a pause, and a later success counts")
    func signingRetriesTransientError() throws {
        var results = [Self.codesignResult("x: internal error in Code Signing subsystem"), Self.codesignResult("")]
        var pauses = 0
        try SteamInstaller.sign(URL(filePath: "/tmp/x.dylib"), identity: "-",
                                codesign: { _ in results.removeFirst() }, pause: { _ in pauses += 1 }, steamClosed: { true })
        #expect(results.isEmpty)
        #expect(pauses == 1)
    }

    @Test("A codesign that keeps hitting its internal error gives up, and says it may pass later")
    func signingRetriesAreBounded() throws {
        var calls = 0
        let failure = try #require(throws: StepFailure.self) {
            try SteamInstaller.sign(URL(filePath: "/tmp/x.dylib"), identity: "-", codesign: { _ in
                calls += 1
                return Self.codesignResult("x: internal error in Code Signing subsystem")
            }, pause: { _ in }, steamClosed: { true })
        }
        #expect(calls == 1 + SteamInstaller.signingRetries)
        #expect(failure.retryable)
    }

    @Test("A Steam that opened during the pause is not signed again")
    func signingStopsWhenSteamOpens() throws {
        var calls = 0
        var closed = true
        let failure = try #require(throws: StepFailure.self) {
            try SteamInstaller.sign(URL(filePath: "/tmp/x.dylib"), identity: "-", codesign: { _ in
                calls += 1
                return Self.codesignResult("x: internal error in Code Signing subsystem")
            }, pause: { _ in closed = false }, steamClosed: { closed })
        }
        #expect(calls == 1)
        #expect(failure.retryable)
    }

    @Test("A real codesign failure is reported at once and not marked as passing")
    func signingDoesNotRetryRealFailures() throws {
        var calls = 0
        let failure = try #require(throws: StepFailure.self) {
            try SteamInstaller.sign(URL(filePath: "/tmp/x.dylib"), identity: "-", codesign: { _ in
                calls += 1
                return Self.codesignResult("x: No such file or directory")
            }, pause: { _ in Issue.record("paused for a failure that does not pass") }, steamClosed: { true })
        }
        #expect(calls == 1)
        #expect(!failure.retryable)
        #expect(failure.detail.contains("could not be signed"))
    }

    @Test("The plist backup records the state before the first install only")
    func backsUpOriginalPlistOnce() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        _ = try install(fixture)

        let backup = fixture.backups.appending(path: "Info.plist.before-bridgeplay")
        let saved = try #require(SteamBundle.readInfoPlist(at: backup))
        let environment = try #require(saved[SteamBundle.environmentKey] as? [String: Any])
        #expect(environment[SteamBundle.insertKey] == nil, "the backup already carries an insert")
        #expect(environment["LC_ALL"] as? String == "en_US.UTF-8")
    }

    @Test("A missing Steam bundle is reported as its own condition")
    func reportsMissingBundle() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        var fixture = try await self.fixture(into: work)
        fixture = Fixture(
            work: work,
            app: work.appending(path: "nothing-here/Steam.app"),
            payload: fixture.payload,
            support: fixture.support
        )

        do {
            _ = try install(fixture)
            Issue.record("an install into a bundle that is not there was allowed")
        } catch let failure as StepFailure {
            #expect(failure.detail.contains("is not there"))
        }
    }

    // Straight at the probe, so neither of these needs a Valve bundle to be fetched first.
    private func bundle(writable: Bool) throws -> URL {
        let app = try scratchDirectory("install").appending(path: "Steam.app")
        try FileManager.default.createDirectory(
            at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true
        )
        if !writable {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o500],
                ofItemAtPath: app.appending(path: "Contents/MacOS").path(percentEncoded: false)
            )
        }
        return app
    }

    @Test("A read-only bundle is reported as a refused write")
    func permissionsRefusalIsARefusal() throws {
        let app = try bundle(writable: false)
        let inside = app.appending(path: "Contents/MacOS").path(percentEncoded: false)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: inside)
            try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
        }

        let refusal = try #require(throws: WriteRefused.self) {
            try SteamInstaller.checkBundlePermissions(app)
        }

        #expect(refusal.path == inside)
    }

    // The probe used to call every failure a refused write, so anything that stopped it sent
    // the user to grant a permission that had nothing to do with it.
    @Test("A permission check that fails for another reason keeps that reason")
    func permissionsFailureKeepsItsOwnReason() throws {
        let app = try scratchDirectory("install").appending(path: "Steam.app")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        let failure = try #require(throws: StepFailure.self) {
            try SteamInstaller.checkBundlePermissions(app)
        }

        #expect(failure.detail.contains("could not be written"))
        #expect(
            failure.detail.contains("App Management") == false,
            "a bundle that is not there was reported as a permission to grant"
        )
    }

    @Test("Checking permissions leaves the bundle as it was")
    func permissionsCheckLeavesNothingBehind() throws {
        let app = try bundle(writable: true)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        try SteamInstaller.checkBundlePermissions(app)

        let left = try FileManager.default.contentsOfDirectory(
            atPath: app.appending(path: "Contents/MacOS").path(percentEncoded: false)
        )
        #expect(left.isEmpty, "the probe file was left in the bundle")
    }

    @Test("A second account installs its own components without touching a patched Steam")
    func secondAccountLeavesTheBundleAlone() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let files = FileManager.default

        _ = try install(fixture)

        let pinned = Date(timeIntervalSince1970: 1_000_000)
        try files.setAttributes(
            [.modificationDate: pinned],
            ofItemAtPath: fixture.deployedDylib.path(percentEncoded: false)
        )
        try files.removeItem(at: fixture.support)

        let calls = Calls()
        let outcome = try install(fixture, calls: calls, stopped: true)

        #expect(!outcome.stoppedClient, "Steam was stopped for an install that changed nothing")
        #expect(calls.inputAccessResets == 0)
        #expect(!outcome.backedUpPlist)
        #expect(outcome.signatureDatabases == 2)

        let untouched = try files.attributesOfItem(
            atPath: fixture.deployedDylib.path(percentEncoded: false)
        )[.modificationDate] as? Date
        #expect(untouched == pinned, "the deployed dylib was rewritten")

        #expect(files.fileExists(atPath: fixture.overlayShim.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: fixture.iconmaker.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: fixture.appinfo.path(percentEncoded: false)))
        #expect(
            try files.contentsOfDirectory(atPath: fixture.signatures.path(percentEncoded: false))
                .sorted() == ["1788400362.json", "1788652215.json"]
        )
        #expect(
            try String(contentsOf: fixture.deployedVersion, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines) == "9.9.9-test"
        )
    }

    @Test("A Steam carrying a different build of the dylib is patched again")
    func differentBuildIsPatched() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        _ = try install(fixture)
        #expect(
            try !SteamInstaller.needsPatching(
                plist: fixture.plist,
                dylib: fixture.deployedDylib,
                shipping: fixture.payload.dylib,
                app: fixture.app
            )
        )

        // Signing failed and the plist could not be put back: the insert is there but the
        // seal no longer matches, so the next install signs Steam again.
        var dict = try #require(SteamBundle.readInfoPlist(at: fixture.plist))
        dict["BridgeplayTestKey"] = "changed"
        try SteamBundle.writeInfoPlist(dict, at: fixture.plist)
        #expect(!SteamInstaller.sealIsIntact(fixture.app))
        #expect(
            try SteamInstaller.needsPatching(
                plist: fixture.plist,
                dylib: fixture.deployedDylib,
                shipping: fixture.payload.dylib,
                app: fixture.app
            )
        )

        try Data("a different build".utf8).write(to: fixture.deployedDylib)

        #expect(
            try SteamInstaller.needsPatching(
                plist: fixture.plist,
                dylib: fixture.deployedDylib,
                shipping: fixture.payload.dylib,
                app: fixture.app
            )
        )
    }

    @Test("An unattended codesign failure does not retry ad hoc")
    func unattendedSigningNeverFallsBack() {
        var signers: [String] = []
        #expect(throws: StepFailure.self) {
            try SteamInstaller.sign(URL(filePath: "/tmp/x.dylib"), identity: "certificate", allowAdHoc: false,
                                    codesign: { args in
                signers.append(args[2])
                return Self.codesignResult("User interaction is not allowed.")
            })
        }
        #expect(signers == ["certificate"])
    }

    @Test("An ad hoc install is recorded, and signed again once an identity exists")
    func adHocInstallIsRecordedAndResigned() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        let defaults = scratchDefaults()
        _ = try install(fixture, recordSignature: { LocalSigning.recordSteamSignature($0, defaults: defaults) })
        #expect(LocalSigning.steamSignedAdHoc(defaults: defaults))

        let identity = LocalSigning.Identity(hash: "AD4BEE45AD9A599F6E4107FAC1363A83A52BE06E", keychain: nil)
        func patching(_ requirement: String?) throws -> Bool {
            try SteamInstaller.needsPatching(
                plist: fixture.plist, dylib: fixture.deployedDylib, shipping: fixture.payload.dylib, app: fixture.app,
                identity: identity, requirement: { _ in requirement })
        }
        #expect(try patching(#"designated => cdhash H"0123""#))
        #expect(try !patching(#"designated => certificate leaf = H"ad4bee45ad9a599f6e4107fac1363a83a52be06e""#))
        #expect(try !patching(#"designated => certificate leaf = H"fedcba9876543210""#))
        // codesign could not say: left as it is.
        #expect(try !patching(nil))
    }

    @Test("A broken seal this account can't sign again doesn't stop its own install")
    func brokenSealElsewhereKeepsInstalling() async throws {
        let work = try scratchDirectory("install")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)

        _ = try install(fixture)
        var dict = try #require(SteamBundle.readInfoPlist(at: fixture.plist))
        dict["BridgeplayTestKey"] = "changed"
        try SteamBundle.writeInfoPlist(dict, at: fixture.plist)

        var warning: String?
        let patching = try SteamInstaller.needsPatching(
            plist: fixture.plist, dylib: fixture.deployedDylib, shipping: fixture.payload.dylib, app: fixture.app,
            checkWritable: { throw WriteRefused(path: $0.path(percentEncoded: false), remedy: .otherAccount) },
            onBrokenSeal: { warning = $0 })
        #expect(!patching)
        #expect(warning == SteamInstaller.brokenSealDetail(.otherAccount))

        // A refusal this account can fix itself is still reported.
        #expect(throws: WriteRefused.self) {
            try SteamInstaller.needsPatching(
                plist: fixture.plist, dylib: fixture.deployedDylib, shipping: fixture.payload.dylib, app: fixture.app,
                checkWritable: { throw WriteRefused(path: $0.path(percentEncoded: false), remedy: .ownership) })
        }
    }

    @Test("The installer records the package build time rather than the installation time")
    func recordsPackageBuild() async throws {
        let work = try scratchDirectory("install-record")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture)
        let build = try #require(try DeploymentContent.readBuild(at: DeploymentContent.record(beside: fixture.deployedVersion)))
        #expect(build.builtAt == 100)
        #expect(build.version == "9.9.9-test")
        #expect(build.dylibHashes == (try MachOBuild.hashesIgnoringSignature(of: fixture.payload.dylib)))
        #expect(try fixture.modifications.paths().map(\.path) == [fixture.app.standardizedFileURL.path])
    }

    @Test("An unattended install with no signing identity leaves Steam alone")
    func unattendedInstallRefusesBeforeSteamWrites() async throws {
        let work = try scratchDirectory("install-no-identity")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let before = try Data(contentsOf: fixture.plist)
        let calls = Calls()

        #expect(throws: StepFailure.self) { try install(fixture, calls: calls, unattended: true) }

        #expect(calls.stops == 0)
        #expect(try Data(contentsOf: fixture.plist) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
        #expect(try fixture.modifications.paths().isEmpty)
    }

    @Test("Failing to stage support files leaves the Steam signature intact")
    func tracksFailedInstallation() async throws {
        let work = try scratchDirectory("install-failure-record")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: fixture.support.appending(path: "signatures"))

        #expect(throws: (any Error).self) { try install(fixture) }

        #expect(!FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
        #expect(try fixture.modifications.paths().map(\.path) == [fixture.app.standardizedFileURL.path])
        #expect(try DeploymentContent.readBuild(at: DeploymentContent.record(beside: fixture.deployedVersion)) == nil)
    }

    // #5928: an install that failed after copying its dylib left the old record's hashes, so the
    // next build refused Steam's dylib as another app's ("does not match this account's build record").
    @Test("A failed install keeps the old version but records the hashes of the dylib it copied")
    func failedInstallTracksCopiedDylib() async throws {
        let work = try scratchDirectory("install-failure-hashes")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: true)
        let record = DeploymentContent.record(beside: fixture.deployedVersion)
        let old = DeploymentContent.Build(version: "1.2.9", builtAt: 1, dylibHashes: ["stale"])
        try JSONEncoder().encode(old).write(to: record)
        let plist = fixture.plist

        // Fails after Steam was swapped: another writer changes the insert while registering.
        #expect(throws: (any Error).self) {
            try install(fixture, register: { _ in
                guard var dict = SteamBundle.readInfoPlist(at: plist),
                      var env = dict[SteamBundle.environmentKey] as? [String: Any] else { return }
                env[SteamBundle.insertKey] = "/elsewhere.dylib"
                dict[SteamBundle.environmentKey] = env
                try? SteamBundle.writeInfoPlist(dict, at: plist)
            })
        }

        #expect(FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
        let recorded = try #require(try DeploymentContent.readBuild(at: record))
        #expect(recorded.version == old.version && recorded.builtAt == old.builtAt)
        #expect(recorded.dylibHashes == (try MachOBuild.hashesIgnoringSignature(of: fixture.payload.dylib)))
    }

    @Test("Installing another Steam preserves the disconnected installation")
    func tracksBothInstallations() async throws {
        let work = try scratchDirectory("install-two-bundles")
        defer { try? FileManager.default.removeItem(at: work) }
        let first = try await fixture(into: work)
        let other = work.appending(path: "other/Steam.app")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: first.app, to: other)
        let second = Fixture(work: work, app: other, payload: first.payload, support: first.support)
        _ = try install(first)
        try FileManager.default.moveItem(at: first.app.deletingLastPathComponent(), to: work.appending(path: "disconnected"))

        _ = try install(second)

        let recorded = Set(try first.modifications.paths().map(\.path))
        let expected = Set([first.app.standardizedFileURL.path, second.app.standardizedFileURL.path])
        #expect(recorded == expected)
    }

    @Test("An older package is refused before any installed files change")
    func refusesDowngrade() async throws {
        let work = try scratchDirectory("install-newer")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture)
        let record = DeploymentContent.record(beside: fixture.deployedVersion)
        let newer = DeploymentContent.Build(version: "9.9.9-test", builtAt: 300)
        try JSONEncoder().encode(newer).write(to: record)
        let before = try Data(contentsOf: fixture.deployedDylib)
        let calls = Calls()

        let error = try #require(throws: StepFailure.self) { try install(fixture, calls: calls, stopped: true) }

        #expect(error.detail.contains("newer Bridgeplay"))
        #expect(try Data(contentsOf: fixture.deployedDylib) == before)
        #expect(try DeploymentContent.readBuild(at: record) == newer)
        #expect(calls.registrations.isEmpty)
    }

    @Test("Changed helpers are updated without replacing the matching dylib")
    func updatesHelperOnly() async throws {
        let work = try scratchDirectory("install-helper")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture)
        let before = try Data(contentsOf: fixture.deployedDylib)
        let helper = try Data(contentsOf: fixture.payload.appinfo)
        try Data(repeating: 7, count: helper.count).write(to: fixture.appinfo)

        let result = try install(fixture, stopped: true)

        #expect(result.stoppedClient)
        #expect(!result.backedUpPlist)
        #expect(try Data(contentsOf: fixture.appinfo) == helper)
        #expect(try Data(contentsOf: fixture.deployedDylib) == before)
    }

    @Test("Changed Discord helpers are updated and missing ones are repaired")
    func repairsDiscordHelpers() async throws {
        let work = try scratchDirectory("install-discord-helpers")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture)
        let presence = try Data(contentsOf: fixture.payload.discordPresence)
        let bridge = try Data(contentsOf: fixture.payload.discordBridge)
        try Data("changed".utf8).write(to: fixture.discordPresence)
        try FileManager.default.removeItem(at: fixture.discordBridge)

        let result = try install(fixture, stopped: true)

        #expect(result.stoppedClient)
        #expect(try Data(contentsOf: fixture.discordPresence) == presence)
        #expect(try Data(contentsOf: fixture.discordBridge) == bridge)
        #expect(FileManager.default.isExecutableFile(atPath: fixture.discordPresence.path(percentEncoded: false)))
    }

    @Test("Repairing missing pinned components stops Steam even when bundled files already match")
    func pinnedRepairStopsSteam() async throws {
        let work = try scratchDirectory("install-pinned")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture)
        #expect(try install(fixture, stopped: true).stoppedClient)
    }

    @Test("Install updates every deployed tool's script and runner bridge copy")
    func updatesScriptsAndRunnerCopies() async throws {
        let work = try scratchDirectory("install-scripts")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let runners = fixture.support.appending(path: "runners")
        let build = SupportedRunners.all[0]
        let runner = SupportPaths.clonedRoot(forBuild: build.id, runners: runners)
        try FileManager.default.createDirectory(at: runner.appending(path: "lib/wine"), withIntermediateDirectories: true)

        _ = try install(fixture)

        let tools = CompatToolList.installed(runners: runners, file: fixture.support.appending(path: "tools"))
        try #require(!tools.isEmpty)
        for tool in tools {
            let script = work.appending(path: "compatibilitytools.d/\(tool.name)/run")
            #expect(try Data(contentsOf: script) == Data(contentsOf: fixture.payload.run))
            #expect(FileManager.default.isExecutableFile(atPath: script.path))
        }
        let bridge = try BridgePayload.locate()
        let files = DeploymentContent.files(payload: fixture.payload, bridgePayload: bridge, app: fixture.app,
                                            bridge: fixture.bridge, signatures: fixture.signatures,
                                            fonts: fixture.fonts, overlayShim: fixture.overlayShim, iconmaker: fixture.iconmaker,
                                            appinfo: fixture.appinfo, discordPresence: fixture.discordPresence,
                                            discordBridge: fixture.discordBridge,
                                            compatTools: work.appending(path: "compatibilitytools.d"),
                                            tools: tools, runners: runners)
        #expect(try files.allSatisfy { try $0.matches() })
    }

    @Test("Fonts a newer build no longer ships are removed")
    func removesStaleFonts() throws {
        let work = try scratchDirectory("install-stale-fonts")
        defer { try? FileManager.default.removeItem(at: work) }
        let fonts = work.appending(path: "fonts")
        try FileManager.default.createDirectory(at: fonts.appending(path: "alt"), withIntermediateDirectories: true)
        for name in ["arial.ttf", "old.ttf", "alt/arial.ttf", "alt/old.ttf"] {
            try Data("font".utf8).write(to: fonts.appending(path: name))
        }
        try SteamInstaller.removeStaleFonts(in: fonts, keeping: ["arial.ttf", "alt/arial.ttf"])
        let left = (FileManager.default.subpaths(atPath: fonts.path(percentEncoded: false)) ?? []).sorted()
        #expect(left == ["alt", "alt/arial.ttf", "arial.ttf"])
    }

    @Test("An install keeps the CJK fonts it doesn't ship and still drops stale ones")
    func keepsCJKFonts() async throws {
        let work = try scratchDirectory("install-cjk-fonts")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let seeded = ["msyh.ttf", "source-han-sans/LICENSE.txt", "old.ttf"]
        for name in seeded {
            let file = fixture.fonts.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("font".utf8).write(to: file)
        }

        _ = try install(fixture)

        let left = FileManager.default.subpaths(atPath: fixture.fonts.path(percentEncoded: false)) ?? []
        #expect(left.contains("msyh.ttf"))
        #expect(left.contains("source-han-sans/LICENSE.txt"))
        #expect(left.contains("arial.ttf"))
        #expect(!left.contains("old.ttf"))
    }

    @Test("A running game prevents file replacement before Steam is stopped")
    func refusesRunningRunner() async throws {
        let work = try scratchDirectory("install-running")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let runner = SupportPaths.clonedRoot(forBuild: SupportedRunners.all[0].id,
                                            runners: fixture.support.appending(path: "runners"))
        try FileManager.default.createDirectory(at: runner.appending(path: "lib/wine"), withIntermediateDirectories: true)
        let calls = Calls()

        let error = try #require(throws: StepFailure.self) { try install(fixture, calls: calls, running: true) }

        #expect(error.detail.contains("is running"))
        #expect(calls.stops == 0, "Steam was asked to quit under a running game")
        #expect(!FileManager.default.fileExists(atPath: fixture.bridge.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
    }

    @Test("A game started while Steam was stopping still blocks the install")
    func refusesRunnerStartedDuringStop() async throws {
        let work = try scratchDirectory("install-running-late")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let runner = SupportPaths.clonedRoot(forBuild: SupportedRunners.all[0].id,
                                            runners: fixture.support.appending(path: "runners"))
        try FileManager.default.createDirectory(at: runner.appending(path: "lib/wine"), withIntermediateDirectories: true)
        let calls = Calls()

        // One clone, so one look per pass: quiet before the stop, running after it.
        let error = try #require(throws: StepFailure.self) {
            try install(fixture, calls: calls, runnerIsRunning: { _ in calls.lookAtRunners() > 1 })
        }

        #expect(error.detail.contains("is running"))
        #expect(calls.stops == 1)
        #expect(!FileManager.default.fileExists(atPath: fixture.bridge.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
    }

    @Test("A game still launching, before Wine shows up, blocks installation before Steam is asked to quit")
    func refusesLaunchingGame() async throws {
        let work = try scratchDirectory("install-launching")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let calls = Calls()
        let tools = fixture.work.appending(path: "compatibilitytools.d")
        let error = try #require(throws: StepFailure.self) {
            try install(fixture, calls: calls, launchingBuild: { $0 == tools ? "winecx-11.17" : nil })
        }
        #expect(error.detail.contains("winecx-11.17"))
        #expect(calls.stops == 0, "Steam was asked to quit under a starting game")
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
    }

    @Test("Wine running from an unsupported clone also blocks installation")
    func refusesRunningOrphan() async throws {
        let work = try scratchDirectory("install-orphan")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let runner = SupportPaths.clonedRoot(forBuild: "99.0.0.12345", runners: fixture.support.appending(path: "runners"))
        try FileManager.default.createDirectory(at: runner.appending(path: "lib/wine"), withIntermediateDirectories: true)
        let calls = Calls()
        let error = try #require(throws: StepFailure.self) { try install(fixture, calls: calls, running: true) }
        #expect(error.detail.contains("99.0.0.12345"))
        #expect(calls.stops == 0, "Steam was asked to quit under a running game")
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
    }

    @Test("Leftovers on two clones are all named, so stopping them stops only what was named")
    func namesLeftoversOnEveryClone() async throws {
        let work = try scratchDirectory("install-leftovers")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let runners = fixture.support.appending(path: "runners")
        for build in ["98.0.0.1", "99.0.0.2"] {
            try FileManager.default.createDirectory(
                at: SupportPaths.clonedRoot(forBuild: build, runners: runners).appending(path: "lib/wine"),
                withIntermediateDirectories: true)
        }
        let calls = Calls()
        let error = try #require(throws: StepFailure.self) {
            try install(fixture, calls: calls, running: true, runnerProcesses: { build, _ in
                [RunnerProcess(pid: build == "98.0.0.1" ? 10 : 20, name: build == "98.0.0.1" ? "wineserver" : "notepad.exe", build: build)]
            })
        }
        let busy = try #require(error.busyRunner)
        #expect(busy.isLeftover)
        #expect(busy.processes.map(\.pid) == [10, 20])
        #expect(error.detail.contains("wineserver") && error.detail.contains("notepad.exe"))
        #expect(error.detail.contains("98.0.0.1") && error.detail.contains("99.0.0.2"))
        #expect(calls.stops == 0)
    }

    @Test("A wineserver whose run script outlived Steam is offered for stopping (#6899)")
    func offersServerLeftWithSteamClosed() async throws {
        let work = try scratchDirectory("install-server-left")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        try FileManager.default.createDirectory(
            at: SupportPaths.clonedRoot(forBuild: "winecx-11.17", runners: fixture.support.appending(path: "runners"))
                .appending(path: "lib/wine"),
            withIntermediateDirectories: true)
        let servers: (String, URL) -> [RunnerProcess] = { build, _ in
            [RunnerProcess(pid: 10, name: "wineserver", build: build), RunnerProcess(pid: 11, name: "wineserver", build: build)]
        }
        for steamOpen in [false, true] {
            let calls = Calls()
            let error = try #require(throws: StepFailure.self) {
                try install(fixture, calls: calls, running: true, launchingBuild: { _ in "winecx-11.17" },
                            runnerProcesses: servers, gameMayRun: { steamOpen })
            }
            #expect(error.busyRunner?.isLeftover == !steamOpen)
            #expect(error.detail.contains("left over") == !steamOpen)
            #expect(calls.stops == 0)
        }

        // A failed run-script check or process lookup stays fail-closed (never offered as a leftover).
        let blindLaunch = try #require(throws: StepFailure.self) {
            try install(fixture, running: true, launchingBuild: { _ in throw RunnerInstaller.ProcessListFailed() },
                        runnerProcesses: servers, gameMayRun: { false })
        }
        #expect(blindLaunch.busyRunner?.isLeftover == false)

        try FileManager.default.createDirectory(
            at: SupportPaths.clonedRoot(forBuild: "99.0.0.2", runners: fixture.support.appending(path: "runners"))
                .appending(path: "lib/wine"),
            withIntermediateDirectories: true)
        let partialUnknown = try #require(throws: StepFailure.self) {
            try install(fixture, running: true, launchingBuild: { _ in "winecx-11.17" },
                        runnerProcesses: { build, root in build == "winecx-11.17" ? servers(build, root) : nil },
                        gameMayRun: { false })
        }
        #expect(partialUnknown.busyRunner == nil)
    }

    @Test("Steam setup leaves FEX uninstalled unless the user opted in")
    func freshSteamWithoutFEX() async throws {
        let work = try scratchDirectory("install-no-fex")
        defer { try? FileManager.default.removeItem(at: work) }
        let engines = work.appending(path: "engines")
        let update = try await SteamInstaller.prepareArm64Update(runners: work.appending(path: "runners"), engines: engines,
            preflight: { Issue.record("Unexpected ARM64 setup") }) { _ in }
        #expect(update == nil)
        #expect(!FileManager.default.fileExists(atPath: engines.path))
    }

    @Test("Steam update replaces a stale FEX runner from the signed engine before patching",
          .enabled(if: FreeEngineArm64.isSupportedHere && ProcessInfo.processInfo.environment[FreeEngineArm64.archiveVariable] != nil))
    func updatesStaleFEX() async throws {
        let work = try scratchDirectory("install-stale-fex")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let runners = fixture.support.appending(path: "runners")
        let engines = fixture.support.appending(path: "engines")
        let release = FreeEngineArm64.current
        let root = SupportPaths.clonedRoot(forBuild: release.build, runners: runners)
        let loader = root.appending(path: FreeEngineArm64.loaderBundle + "/Contents/MacOS/wine")
        try FileManager.default.createDirectory(at: loader.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old local FEX".utf8).write(to: loader)
        let file = fixture.support.appending(path: "tools")
        try CompatToolList.contents(SupportedRunners.tools(for: [release.runner])).write(to: file, atomically: true, encoding: .utf8)
        #expect(!EngineSwitch.availableTools(runners: runners, file: file).contains { $0.name == FreeEngineArm64.toolName })
        #expect(!FreeEngineArm64.runnerIsCurrent(in: runners))
        let update = try await SteamInstaller.prepareArm64Update(runners: runners, engines: engines, preflight: {}) { _ in }
        let source = try #require(update)
        #expect(source.support == .supported(release.runner))
        #expect(throws: SteamInstaller.ClientStarted.self) {
            try install(fixture, arm64Update: source, verifyRunner: RunnerInstaller.verifyClone, steamClosed: { false })
        }
        #expect(try Data(contentsOf: loader) == Data("old local FEX".utf8))
        var reopened = false
        #expect(throws: StepFailure.self) {
            try install(fixture, arm64Update: source, afterPatch: { reopened = true },
                        verifyRunner: RunnerInstaller.verifyClone, steamClosed: { !reopened })
        }
        #expect(reopened)
        #expect(try Data(contentsOf: loader) == Data("old local FEX".utf8))
        _ = try install(fixture, arm64Update: source, verifyRunner: RunnerInstaller.verifyClone)
        let repeated = try await SteamInstaller.prepareArm64Update(runners: runners, engines: engines, preflight: {}) { _ in }
        #expect(repeated == nil)
        #expect(Digest.sha256IfPresent(loader) == release.runner.loaderSHA256)
        #expect(FreeEngineArm64.isCurrent(root: root, release: release))
        let tools = EngineSwitch.availableTools(runners: runners, file: file)
        let options = EngineSwitch.options(tools: tools, current: nil, facts: nil)
        let option = try #require(options.first { $0.id == FreeEngineArm64.toolName })
        #expect(option.disabledReason == nil)
        let config = work.appending(path: "config.vdf")
        let queue = work.appending(path: "queue")
        try EngineSwitchTests.config.write(to: config, atomically: true, encoding: .utf8)
        try EngineSwitch.enqueue(option.id, for: "374320", queue: queue,
                                 arm64Ready: { tools.contains { $0.name == option.id } })
        #expect(try EngineSwitch.applyQueue(config: config, queue: queue, steamRunning: { false }, platforms: { EngineSwitchTests.platforms }))
        let text = try String(contentsOf: config, encoding: .utf8)
        #expect(EngineSwitch.currentTool(appID: "374320", config: text, pending: [:]) == option.id)
        #expect(EngineSwitch.currentTool(appID: "500", config: text, pending: [:]) == "bridgeplay-proton-winecx-11.17")
    }

    @Test("A recognized runner folder with invalid binaries is refused before deployment")
    func validatesExistingRunner() async throws {
        let work = try scratchDirectory("install-runner-validation")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let runners = fixture.support.appending(path: "runners")
        let build = SupportedRunners.all[0]
        let runner = SupportPaths.clonedRoot(forBuild: build.id, runners: runners)
        try FileManager.default.createDirectory(at: runner.appending(path: "lib/wine/x86_64-unix"), withIntermediateDirectories: true)
        try Data("wrong loader".utf8).write(to: runner.appending(path: "lib/wine/x86_64-unix/wine"))
        let error = try #require(throws: StepFailure.self) {
            try install(fixture, verifyRunner: RunnerInstaller.verifyClone)
        }
        #expect(error.detail.contains("does not match"))
        #expect(!FileManager.default.fileExists(atPath: fixture.bridge.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedDylib.path))
    }

    @Test("An install writes no build record until it is finished")
    func defersRecord() async throws {
        let work = try scratchDirectory("install-deferred")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        _ = try install(fixture, recordBuild: false)
        #expect(!FileManager.default.fileExists(atPath: DeploymentContent.record(beside: fixture.deployedVersion).path))
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedVersion.path))
    }

    @Test("Finishing records the build")
    func finishRecordsBuild() async throws {
        let work = try scratchDirectory("install-finish")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let outcome = try install(fixture, recordBuild: false)

        try SteamInstaller.finish(outcome, deployedVersion: fixture.deployedVersion, isCurrent: { _ in true })

        #expect(try DeploymentContent.readBuild(at: DeploymentContent.record(beside: fixture.deployedVersion)) == outcome.build)
        #expect(try String(contentsOf: fixture.deployedVersion, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "9.9.9-test")
    }

    @Test("Finishing records nothing when the installed content is not current")
    func finishRefusesUnverifiedContent() async throws {
        let work = try scratchDirectory("install-unverified")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixture = try await self.fixture(into: work)
        let outcome = try install(fixture, recordBuild: false)

        #expect(throws: StepFailure.self) {
            try SteamInstaller.finish(outcome, deployedVersion: fixture.deployedVersion, isCurrent: { _ in false })
        }
        #expect(!FileManager.default.fileExists(atPath: DeploymentContent.record(beside: fixture.deployedVersion).path))
        #expect(!FileManager.default.fileExists(atPath: fixture.deployedVersion.path))
    }

    @Test("An install seeds the controller mappings and only appends the missing ones to the user's own")
    func seedsControllerMappings() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let payload = dir.appending(path: "payload")
        let support = dir.appending(path: "support")
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        let mappings = support.appending(path: "gamecontrollerdb.txt")

        SteamInstaller.seedControllerMappings(from: payload, in: support)
        #expect(!fm.fileExists(atPath: mappings.path(percentEncoded: false)))

        try Data("shipped".utf8).write(to: payload.appending(path: "gamecontrollerdb.txt"))
        SteamInstaller.seedControllerMappings(from: payload, in: support)
        #expect(fm.contents(atPath: mappings.path(percentEncoded: false)) == Data("shipped".utf8))

        try Data("aaaa,mine,a:b9\n".utf8).write(to: mappings)
        try Data("aaaa,shipped,a:b0\nbbbb,new,a:b1\n".utf8).write(to: payload.appending(path: "gamecontrollerdb.txt"))
        SteamInstaller.seedControllerMappings(from: payload, in: support)
        let merged = Data("aaaa,mine,a:b9\nbbbb,new,a:b1\n".utf8)
        #expect(fm.contents(atPath: mappings.path(percentEncoded: false)) == merged)
        SteamInstaller.seedControllerMappings(from: payload, in: support)
        #expect(fm.contents(atPath: mappings.path(percentEncoded: false)) == merged)
    }

}
