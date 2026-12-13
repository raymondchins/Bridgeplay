// The third free engine, opt-in: native arm64 Wine 12.0 that runs x86-64 code through FEX's
// ARM64EC JIT instead of Rosetta, with DXMT for Direct3D 10/11. scripts/build-arm64-engine.sh
// builds it already laid out like a CrossOver bundle, so unlike the other free engines nothing
// is reshaped or laid in here: the archive is checked against its pins and unpacked as is.
// Its loader, lib/wine/aarch64-unix/wine.app, is signed with Bridgeplay's Developer ID and a
// profile granting com.apple.developer.cross-architecture-support. Re-signing it, even ad hoc,
// drops that entitlement, so nothing here or in RunnerPatcher ever signs it; its signature is
// verified instead. docs/WINECX.md, docs/ARM64-ENGINE.md.

import Darwin
import Foundation

struct Arm64Release: Sendable {
    let build: String
    let archive: String
    let sha256: String
    // Empty for an archive that is not hosted: only a local copy installs (FreeEngineArm64.archiveVariable).
    let bases: [URL]
    let bundleName: String
    // Path below the CrossOver root -> sha256, from engine-manifest.json (whose paths start at
    // Contents/SharedSupport/CrossOver/). The loader is pinned through runner.loaderSHA256.
    let files: [String: String]
    let runner: RunnerBuild
    // Download size, shown before Get.
    var archiveBytes: Int64 = 0
}

enum FreeEngineArm64 {

    static let step = String(localized: "Set up Bridgeplay ARM64 engine")
    // Steam drops a tool whose name contains "arm64" as one for another target platform.
    static let toolName = "bridgeplay-proton-silicon"
    static let loaderBundle = "lib/wine/aarch64-unix/wine.app"
    static let teamIdentifier = "AF38EA29BA"
    // Local builds must pass the same checks as downloads.
    static let archiveVariable = "BRIDGEPLAY_ARM64_ENGINE_ARCHIVE"

    // Pins from engine-manifest.json's app_pins (scripts/build-arm64-engine.sh).
    static let current = Arm64Release(
        build: "arm64fex-12.0",
        archive: "bridgeplay-arm64-engine-12.0.tar.xz",
        sha256: "14eaf6f6fb5df376fdf869587fa4a9b0371da834cf1b89a0a42cde8e65c1050e",
        bases: [URL(string: "https://github.com/raymondchins/Bridgeplay/releases/download/arm64-engine-12.0-r1/")!],
        bundleName: "Bridgeplay ARM64.app",
        files: [
            "lib/wine/aarch64-windows/libarm64ecfex.dll": "32a3b117e917cb31659ac74280da5d0aa311d2c8b0886593abc0a3ac270f15cb",
            "lib/wine/aarch64-windows/xtajit64.dll": "32a3b117e917cb31659ac74280da5d0aa311d2c8b0886593abc0a3ac270f15cb",
            "lib/wine/aarch64-unix/winemetal.so": "38265e74a5d83d1195ad6f80e73601bb3502784cdaacf7ff6011c905722c529d",
            "lib/wine/aarch64-windows/ntdll.dll": "29161ca5d13150fe4312daeb22761afb00e005c3bc1a5528bff8d43d18358d4a",
            "lib/wine/i386-windows/ntdll.dll": "59fb4d14501655d7d1d802522952577b696a1858058dd17b6fa99df616c1095c",
        ],
        runner: RunnerBuild(
            bundleVersion: "arm64fex-12.0",
            releaseVersion: "Bridgeplay ARM64 12.0",
            flavor: nil,
            loaderSHA256: "624e08cda6d1f91840b80693aa948d11c489f964a1ab64d8276bd6487e5a02ea",
            // The lsteamclient detour is built into this ntdll from source (ntdll-patch/arm64/), so
            // NtdllPatcher has nothing to do; its ntdll.dll files are pinned in files above.
            cleanNtdll: [:],
            patchedNtdll: [:],
            tools: [
                CompatTool(name: toolName, flavor: .fex, display: "Bridgeplay ARM64 (FEX)"),
            ],
            isFree: true
        ),
        archiveBytes: 230_285_948
    )
    static let releases = [current]
    static let toolNames = Set(releases.flatMap { $0.runner.tools.map(\.name) })

    static var runnerBuilds: [RunnerBuild] { releases.map(\.runner) }

    // FEX's ARM64EC JIT and the loader's entitlement need macOS 27 on Apple Silicon.
    static let isSupportedHere = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    ) && hasAppleSilicon()

    static var isHosted: Bool { !current.bases.isEmpty }

    static func hasAppleSilicon() -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }

    static func release(build id: String) -> Arm64Release? {
        releases.first { $0.build == id }
    }

    static var downloads: URL { FreeEngine.downloads }

    static func runnerIsCurrent(in runners: URL = SupportPaths.runners) -> Bool {
        let root = SupportPaths.clonedRoot(forBuild: current.build, runners: runners)
        return (try? RunnerInstaller.verifyClone(build: current.runner, root: root)) != nil
            && isCurrent(root: root, release: current)
    }

    static func bundle(for release: Arm64Release = current, engines: URL = SupportPaths.engines) -> URL {
        engines.appending(path: release.bundleName, directoryHint: .isDirectory)
    }

    static func isInstalled(_ release: Arm64Release = current, engines: URL = SupportPaths.engines) -> Bool {
        let install = CrossOverSource.inspect(bundle: bundle(for: release, engines: engines))
        guard case .supported(let build) = install.support, build.id == release.build else { return false }
        return isCurrent(root: install.crossOverRoot, release: release)
    }

    static func isCurrent(root: URL, release: Arm64Release) -> Bool {
        layoutProblems(root: root, release: release).isEmpty && (try? verifyLoader(root: root)) != nil
    }

    // Pinned files that are absent or differ. The loader is identified by its hash already.
    static func layoutProblems(root: URL, release: Arm64Release = current) -> [String] {
        release.files.filter { path, hash in
            Digest.sha256IfPresent(root.appending(path: path)) != hash
        }.keys.sorted()
    }

    // Developer ID AF38EA29BA, intact, still carrying the restricted entitlement.
    static func verifyLoader(root: URL) throws {
        let app = root.appending(path: loaderBundle).path(percentEncoded: false)
        guard try Shell.run("/usr/bin/codesign", ["--verify", "--strict", app]).succeeded else {
            throw StepFailure(step: step, detail: String(localized:
                "The engine's Wine loader has a broken signature. Download the engine again."))
        }
        let described = try Shell.run("/usr/bin/codesign", ["-dv", app])
        guard (described.stderr + described.stdout).contains("TeamIdentifier=\(teamIdentifier)") else {
            throw StepFailure(step: step, detail: String(localized:
                "The engine's Wine loader is not signed by Bridgeplay. Download the engine again."))
        }
        let entitlements = try Shell.run("/usr/bin/codesign", ["-d", "--entitlements", ":-", app])
        guard entitlements.succeeded, grantsCrossArchitecture(Data(entitlements.stdout.utf8)) else {
            throw StepFailure(step: step, detail: String(localized:
                "The engine's Wine loader lacks the cross-architecture entitlement. Download the engine again."))
        }
    }

    static func grantsCrossArchitecture(_ data: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let value = plist[RunnerPatcher.restrictedEntitlement] as? NSNumber else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID() && value.boolValue
    }

    enum Phase: Sendable {
        case downloading(PinnedDownload.Progress)
        case unpacking

        var label: String {
            switch self {
            case .downloading(let progress): progress.label
            case .unpacking: String(localized: "Unpacking Bridgeplay ARM64")
            }
        }
    }

    static func prepare(engines: URL = SupportPaths.engines, progress: @escaping @Sendable (String) -> Void) async throws -> CrossOverInstall {
        if isInstalled(engines: engines) {
            return CrossOverSource.inspect(bundle: bundle(engines: engines))
        }
        return try await install(engines: engines) { progress($0.label) }
    }

    // A local archive comes from the argument or archiveVariable; without one the archive is
    // downloaded, which needs bases.
    static func install(
        _ release: Arm64Release = current,
        archive local: URL? = ProcessInfo.processInfo.environment[archiveVariable].map { URL(filePath: $0) },
        engines: URL = SupportPaths.engines,
        downloads: URL = FreeEngineArm64.downloads,
        report: @escaping @Sendable (Phase) -> Void = { _ in }
    ) async throws -> CrossOverInstall {
        // unpack checks the pin, on its own copy.
        let archive: URL
        if let local {
            archive = local
        } else {
            guard !release.bases.isEmpty else {
                throw StepFailure(step: step, detail: String(localized:
                    "\(release.archive) is not hosted yet. Set \(archiveVariable) to a local copy."))
            }
            archive = try await PinnedDownload.obtain(
                file: release.archive, sha256: release.sha256, bases: release.bases,
                into: downloads, step: step, from: "GitHub",
                report: { report(.downloading($0)) }
            )
        }
        report(.unpacking)
        return try unpack(archive, release: release, engines: engines)
    }

    // A copy of the archive in the private staging folder, checked against the pin: tar reads
    // the bytes that were hashed, whatever happens to the caller's file (a clone on APFS).
    static func pinnedCopy(_ archive: URL, release: Arm64Release, into staging: URL) throws -> URL {
        let copy = staging.appending(path: ".archive")
        do {
            try FileManager.default.copyItem(at: archive, to: copy)
        } catch {
            throw StepFailure(step: step, detail: String(localized:
                "Copying \(archive.path(percentEncoded: false)) failed. \(error.localizedDescription)"))
        }
        guard try copy.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType == .regular,
              Digest.sha256IfPresent(copy) == release.sha256 else {
            throw StepFailure(step: step, detail: String(localized:
                "\(archive.path(percentEncoded: false)) is not the pinned \(release.archive)."))
        }
        return copy
    }

    static func unpack(
        _ archive: URL,
        release: Arm64Release,
        engines: URL,
        verifyLoader: (URL) throws -> Void = FreeEngineArm64.verifyLoader(root:)
    ) throws -> CrossOverInstall {
        let fm = FileManager.default
        let target = bundle(for: release, engines: engines)
        let staging = engines.appending(path: ".\(release.bundleName).\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let copy = try pinnedCopy(archive, release: release, into: staging)
        let result = try Shell.run("/usr/bin/tar", [
            "-xf", copy.path(percentEncoded: false), "-C", staging.path(percentEncoded: false),
        ])
        try? fm.removeItem(at: copy)
        guard result.status == 0 else {
            let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw StepFailure(step: step, detail: String(localized: "Unpacking \(archive.lastPathComponent) failed. \(reason)"))
        }

        let shaped = staging.appending(path: release.bundleName, directoryHint: .isDirectory)
        let root = SupportPaths.crossOverRoot(inBundle: shaped)
        guard fm.fileExists(atPath: root.appending(path: "lib/wine").path(percentEncoded: false)) else {
            throw StepFailure(step: step, detail: String(localized:
                "\(release.archive) has no \(release.bundleName) laid out like CrossOver."))
        }
        let problems = layoutProblems(root: root, release: release)
        guard problems.isEmpty else {
            throw StepFailure(step: step, detail: String(localized:
                "\(release.archive) does not match its pins: \(problems.joined(separator: ", "))."))
        }
        try verifyLoader(root)

        // CrossOverSource reads the build from here. Only the outer bundle's plist: wine.app
        // keeps its own, which its signature seals.
        let plist = shaped.appending(path: "Contents/Info.plist")
        if !fm.fileExists(atPath: plist.path(percentEncoded: false)) {
            let info: [String: Any] = [
                "CFBundleIdentifier": "dev.bridgeplay.engine.arm64",
                "CFBundleName": release.bundleName.replacingOccurrences(of: ".app", with: ""),
                "CFBundleShortVersionString": release.build.replacingOccurrences(of: "arm64fex-", with: ""),
                "CFBundleVersion": release.build,
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        }
        try RunnerInstaller.clearQuarantine(at: shaped)

        let install = CrossOverSource.inspect(bundle: shaped)
        guard case .supported(let build) = install.support, build.id == release.build else {
            throw StepFailure(step: step, detail: String(localized:
                "The unpacked Wine loader is not the \(release.build) build Bridgeplay was made for."))
        }

        try publish(shaped, to: target)
        return CrossOverSource.inspect(bundle: target)
    }

    static func publish(_ shaped: URL, to target: URL) throws {
        // Only a successful exchange puts the previous engine under staging for cleanup.
        let path = target.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            return try FileManager.default.moveItem(at: shaped, to: target)
        }
        guard renamex_np(shaped.path(percentEncoded: false), path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
