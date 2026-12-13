import Foundation
import Testing

@testable import BridgeplayApp

@Suite("Bridgeplay ARM64 engine")
struct FreeEngineArm64Tests {

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "np-arm64-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var build: RunnerBuild { FreeEngineArm64.current.runner }

    @Test("The public ARM64 archive installs only on request on a fresh Mac")
    func publicArchive() async throws {
        let release = FreeEngineArm64.current
        #expect(FreeEngineArm64.isHosted)
        let plan = SystemStatus.updatePlan(steam: .installed(version: "3.0.1"), hasRunner: true,
                                           winecx: .current, winehq: .current, arm64: .missing)
        #expect(plan.isEmpty)
        guard ProcessInfo.processInfo.environment["BRIDGEPLAY_LIVE_DOWNLOAD"] == "1",
              FreeEngineArm64.isSupportedHere else { return }
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let install = try await FreeEngineArm64.install(archive: nil, engines: dir, downloads: dir)
        #expect(FreeEngineArm64.isInstalled(release, engines: dir))
        try FreeEngineArm64.verifyLoader(root: install.crossOverRoot)
    }

    @Test("A cloned ARM64 runner needs both original ntdll files even without detours")
    func verifiesUnpatchedLibraries() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dll = root.appending(path: "lib/wine/aarch64-windows/ntdll.dll")
        try FileManager.default.createDirectory(at: dll.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: dll)
        let failures = RunnerPatcher.verify(build: build, root: root, bridge: root)
        #expect(failures.contains { $0.contains("aarch64-windows") && $0.contains("ntdll.dll") })
        #expect(failures.contains { $0.contains("i386-windows") && $0.contains("ntdll.dll") })
    }

    @Test("The release is a free, FEX-only build with the opt-in tool")
    func releaseShape() throws {
        let known = try #require(SupportedRunners.build(id: FreeEngineArm64.current.build))
        #expect(known.isFree)
        #expect(known.id == "arm64fex-12.0")
        #expect(known.displayVersion == "Bridgeplay ARM64 12.0 FEX")
        #expect(known.tools.map(\.name) == ["bridgeplay-proton-silicon"])
        #expect(known.tools.allSatisfy { $0.flavor == .fex && $0.prefixArch == .arm64 })
        #expect(FreeEngine.family(ofBuild: known.id) == "Bridgeplay ARM64")
        #expect(SupportedRunners.optInToolNames.contains(FreeEngineArm64.toolName))
        // After every tool that can be a default, so it is never picked for a game without a mapping.
        let rank = try #require(SupportedRunners.toolPreference.firstIndex(of: FreeEngineArm64.toolName))
        #expect(SupportedRunners.toolPreference[rank...].allSatisfy { SupportedRunners.optInToolNames.contains($0) })
        // No ntdll is patched until a detour exists for this Wine.
        #expect(NtdllPatcher.patches(for: known).isEmpty && known.cleanNtdll.isEmpty)
    }

    @Test("Its tool is listed only where the engine can run, and marked opt-in")
    func toolGating() {
        let hidden = SupportedRunners.tools(for: [build], fexAvailable: true, arm64Available: false)
        #expect(hidden.isEmpty)
        let shown = SupportedRunners.tools(for: [build], fexAvailable: true, arm64Available: true)
        #expect(shown.map(\.name) == [FreeEngineArm64.toolName])
        #expect(CompatToolList.contents(shown)
            == "bridgeplay-proton-silicon\tarm64fex-12.0\tfex\tBridgeplay ARM64 (FEX)\topt-in\n")
    }

    @Test("A tree with only the arm64 loader is identified by wine.app; one with x86_64 keeps that")
    func loaderPath() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let arm = root.appending(path: "lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine")
        let x86 = root.appending(path: "lib/wine/x86_64-unix/wine")
        #expect(CrossOverSource.unixLoader(inRoot: root) == x86)
        try FileManager.default.createDirectory(at: arm.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("arm".utf8).write(to: arm)
        #expect(CrossOverSource.unixLoader(inRoot: root) == arm)
        try FileManager.default.createDirectory(at: x86.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x86".utf8).write(to: x86)
        #expect(CrossOverSource.unixLoader(inRoot: root) == x86)
    }


    @Test("The runner gets lsteamclient for x86_64-windows and aarch64-unix though the engine has neither folder's file")
    func lsteamclientTargets() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = root.appending(path: "lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine")
        try FileManager.default.createDirectory(at: loader.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("arm".utf8).write(to: loader)
        let targets = RunnerPatcher.builtins(in: root).map { "\($0.arch)/\($0.name)" }
        #expect(Set(targets) == ["i386-windows/lsteamclient.dll", "x86_64-windows/lsteamclient.dll", "aarch64-unix/lsteamclient.so"])
    }

    // Runs against the real archive when it is in the engine cache or named by BRIDGEPLAY_ARM64_ENGINE_ARCHIVE.
    @Test("Unpacking the real archive yields the pinned, signed, license-free engine")
    func unpacksRealArchive() throws {
        let release = FreeEngineArm64.current
        let archive = ProcessInfo.processInfo.environment[FreeEngineArm64.archiveVariable].map { URL(filePath: $0) }
            ?? FreeEngineArm64.downloads.appending(path: release.archive)
        guard Digest.sha256IfPresent(archive) == release.sha256 else { return }
        let engines = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: engines) }

        let install = try FreeEngineArm64.unpack(archive, release: release, engines: engines)
        guard case .supported(let build) = install.support else {
            Issue.record("unpacked engine is \(install.support)")
            return
        }
        #expect(build.id == release.build && build.isFree)
        #expect(CrossOverLicense.freeBuild(at: install.crossOverRoot)?.id == release.build)
        #expect(FreeEngineArm64.isInstalled(release, engines: engines))
        // Untouched by unpacking, so the restricted entitlement survives.
        try FreeEngineArm64.verifyLoader(root: install.crossOverRoot)
        #expect(RunnerPatcher.unixArches(in: install.crossOverRoot) == ["aarch64-unix"])
        let info = install.crossOverRoot.appending(path: FreeEngineArm64.loaderBundle + "/Contents/Info.plist")
        var data = try Data(contentsOf: info)
        data.append(0x0a)
        try data.write(to: info, options: .atomic)
        #expect(FreeEngineArm64.layoutProblems(root: install.crossOverRoot).isEmpty)
        #expect(!FreeEngineArm64.isInstalled(release, engines: engines))
        #expect(!FreeEngineStatus.isCurrent(install))
    }

    @Test("An outdated engine is updated only once the archive is hosted")
    func updatePlan() {
        let plan = { (hosted: Bool) in
            SystemStatus.updatePlan(steam: .installed(version: "3.0.1"), hasRunner: true, winecx: .current, winehq: .current,
                                    arm64: .outdated, arm64Hosted: hosted)
        }
        #expect(plan(false).isEmpty)
        #expect(plan(true) == [.arm64])
    }

    @Test("Install refuses a local archive that does not match the pin, and a download with no host")
    func installRefusals() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrong = dir.appending(path: "engine.tar.xz")
        try Data("not the engine".utf8).write(to: wrong)
        await #expect(throws: StepFailure.self) {
            _ = try await FreeEngineArm64.install(archive: wrong, engines: dir)
        }
        let unhosted = Arm64Release(build: "arm64fex-12.0", archive: "x.tar.xz", sha256: "0", bases: [],
                                    bundleName: "Bridgeplay ARM64.app", files: [:], runner: build)
        await #expect(throws: StepFailure.self) {
            _ = try await FreeEngineArm64.install(unhosted, archive: nil, engines: dir)
        }
    }

    @Test("Only a true boolean grants the loader cross-architecture support")
    func loaderEntitlement() throws {
        for value: Any in [true, false, 1, "true"] {
            let data = try PropertyListSerialization.data(
                fromPropertyList: [RunnerPatcher.restrictedEntitlement: value], format: .xml, options: 0)
            #expect(FreeEngineArm64.grantsCrossArchitecture(data) == ((value as? Bool) == true))
        }
    }

    @Test("The archive tar reads is a private copy, the one that was hashed")
    func pinnedCopyIsPrivate() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appending(path: "engine.tar.xz")
        try Data("the engine".utf8).write(to: archive)
        let pinned = Arm64Release(build: "arm64fex-12.0", archive: "engine.tar.xz", sha256: Digest.sha256(of: Data("the engine".utf8)),
                                  bases: [], bundleName: "Bridgeplay ARM64.app", files: [:], runner: build)
        let staging = dir.appending(path: "staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let copy = try FreeEngineArm64.pinnedCopy(archive, release: pinned, into: staging)
        let link = dir.appending(path: "link.tar.xz")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
        let other = dir.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(throws: StepFailure.self) { _ = try FreeEngineArm64.pinnedCopy(link, release: pinned, into: other) }
        #expect(copy.path(percentEncoded: false).hasPrefix(staging.path(percentEncoded: false) + "/"))
        // A swap of the caller's file after the check does not reach what tar reads.
        try Data("something else".utf8).write(to: archive)
        #expect(Digest.sha256IfPresent(copy) == pinned.sha256)

        try FileManager.default.removeItem(at: copy)
        #expect(throws: StepFailure.self) { _ = try FreeEngineArm64.pinnedCopy(archive, release: pinned, into: staging) }
    }

    @Test("Unpacking checks every pin and the loader signature before anything is moved in place")
    func unpackChecks() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "src")
        let root = source.appending(path: "Bridgeplay ARM64.app/Contents/SharedSupport/CrossOver")
        let fex = root.appending(path: "lib/wine/aarch64-windows/libarm64ecfex.dll")
        try FileManager.default.createDirectory(at: fex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fex".utf8).write(to: fex)
        let archive = dir.appending(path: "engine.tar")
        #expect(try Shell.run("/usr/bin/tar", ["-cf", archive.path(percentEncoded: false), "-C",
                                               source.path(percentEncoded: false), "Bridgeplay ARM64.app"]).succeeded)
        let engines = dir.appending(path: "engines")

        let archiveSHA = try #require(Digest.sha256IfPresent(archive))
        func release(pin: String, archiveSHA: String = archiveSHA) -> Arm64Release {
            Arm64Release(build: "arm64fex-12.0", archive: "engine.tar", sha256: archiveSHA, bases: [],
                         bundleName: "Bridgeplay ARM64.app",
                         files: ["lib/wine/aarch64-windows/libarm64ecfex.dll": pin], runner: build)
        }
        #expect(throws: StepFailure.self) {
            _ = try FreeEngineArm64.unpack(archive, release: release(pin: "bad"), engines: engines) { _ in }
        }
        // The archive itself is pinned too, before tar reads anything.
        var reached = false
        #expect(throws: StepFailure.self) {
            _ = try FreeEngineArm64.unpack(archive, release: release(pin: Digest.sha256(of: Data("fex".utf8)), archiveSHA: "bad"),
                                           engines: engines) { _ in reached = true }
        }
        #expect(!reached)
        struct Refused: Error {}
        var checked = false
        #expect(throws: Refused.self) {
            _ = try FreeEngineArm64.unpack(archive, release: release(pin: Digest.sha256(of: Data("fex".utf8))),
                                           engines: engines) { _ in checked = true; throw Refused() }
        }
        #expect(checked)
        #expect(!FileManager.default.fileExists(atPath: FreeEngineArm64.bundle(engines: engines).path(percentEncoded: false)))
    }
}
