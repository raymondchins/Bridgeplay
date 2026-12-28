// The second free engine: WineCX, CodeWeavers' LGPL CrossOver 26.3 Wine changes rebased
// onto upstream Wine by dappermint (github.com/dappermint/winecx) and built into a Whisky
// runtime by dappermint/winecx-gptk's CI. The current release is Wine 11.17; the 11.15 one
// stays installable and selectable beside it, and the 11.23 one can be installed beside both. Over the WineHQ engine it adds
// msync and the CrossOver hooks Apple's D3DMetal needs. DXMT (the same master build as the
// WineHQ engine, not the archive's 0.80) and DXVK are backends a game opts into; Wine's own
// Direct3D, or D3DMetal once a user's Game Porting Toolkit is linked, is the builtin.
// docs/WINECX.md.

import Foundation

struct WinecxBackendFile: Sendable, Equatable {
    // Path inside the archive, below Libraries/.
    let source: String
    // Path below lib/notproton-backends/ in the engine.
    let destination: String
    let sha256: String
}

// A file Bridgeplay ships in its own bundle and lays into the engine, checked against its pin.
struct WinecxBundledFile: Sendable, Equatable {
    // Resource name and extension in the app bundle.
    let resource: String
    let ext: String
    // Path below the engine root.
    let path: String
    let sha256: String
    // sha256 of the runtime's own file at `path`, kept when the app's copy is missing,
    // unreadable or changed (an antivirus quarantine, #2688). Nil: the app's copy is required.
    var fallback: String? = nil
}

struct WinecxRelease: Sendable {
    let build: String
    // The winecx-gptk runtime version, which is what its WhiskyWineVersion.plist carries.
    let runtime: String
    let archive: String
    let sha256: String
    let bases: [URL]
    let bundleName: String
    // Path of the Wine tree inside the archive.
    let wineTree: String
    // DXVK, copied out of the archive. The archive's DXMT 0.80 is not used.
    let backends: [WinecxBackendFile]
    // DXMT, from its own tarball: the D3D DLLs as natives under lib/notproton-backends/dxmt,
    // the winemetal pair over the archive's in lib/wine.
    let renderer: RendererRelease
    // lib/wine/x86_64-windows/<name> -> sha256 of Wine's own copy, for the four DLLs a linked
    // Game Porting Toolkit replaces (WinecxD3DMetal.forwarders).
    let d3dStock: [String: String]
    // sha256 of the winemac.so Bridgeplay ships for this build: winecx's own with
    // winemac-patch/winecx-d3dmetal-retina.patch, so D3DMetal sizes a Retina-mode
    // swapchain in Win32 pixels rather than points.
    let macDriver: String
    // Controller support. The runtime's CI built winebus.so without SDL2, so a controller
    // only reached Wine through the IOHID bus, as a raw HID device XInput does not open.
    // Bridgeplay ships winecx's winebus.so rebuilt with SDL2 and the x86_64 libSDL2 it
    // dlopens by leaf name, which dyld finds through winebus.so's @loader_path/../../
    // rpath, i.e. in lib/.
    let gamepad: [WinecxBundledFile]
    let media: [WinecxBundledFile]
    // ws2_32 rebuilt so getaddrinfo on this machine's own host name drops the loopback and
    // link-local addresses macOS lists first, as Windows never returns them
    // (ws2_32-patch/). Empty where the runtime's own ws2_32 is kept.
    let network: [WinecxBundledFile]
    // What the NVIDIA identity D3DMetal is given needs from the engine (NVAPI=1): crypt32 and
    // wintrust that let Streamline load Apple's unsigned NGX bridge (ngx-signer-patch/), a
    // native nvapi64 reporting a current driver (nvapi-shim/), and a win32u whose display
    // class DriverVersion says the same (win32u-patch/). Empty where none of it ships.
    let nvidia: [WinecxBundledFile]
    // winecoreaudio.so rebuilt so an output stream asks CoreAudio for half a period per
    // pull, not a whole one, which Wine padded with silence and was heard as crackling
    // (winecoreaudio-patch/), and mmdevapi rebuilt so games are told when macOS changes its
    // default output or input (mmdevapi-patch/). Empty where the runtime's own are kept.
    let audio: [WinecxBundledFile]
    // d3dx11_43 and d3dx11_42 rebuilt to export D3DX11CreateThreadPump, which games such as
    // Persona 4 Golden import and Wine leaves as a stub (d3dx11-patch/), and d3dx9_41 and
    // d3dx9_36 rebuilt so D3DXGatherFragments fails instead of aborting, as Granado Espada
    // needs (d3dx9-patch/). Empty where the runtime's own are kept.
    let d3dx: [WinecxBundledFile]
    // kernel32 and kernelbase rebuilt so GetProcAddress can hide ntdll's wine_* exports from
    // games that turn features off under Wine (hide-wine-exports-patch/,
    // NOTPROTON_HIDE_WINE_EXPORTS). Empty where the runtime's own are kept.
    let loader: [WinecxBundledFile]
    // rockstar-shim/: a version.dll the run script stages next to SocialClubHelper.exe and the
    // game for ROCKSTAR_SHIM=1 (GTA V Legacy), and DXVK's dxgi as dxgx.dll, which that shim
    // hands GTA5.exe on the dxvk backend. Empty where it is not shipped.
    let rockstar: [WinecxBundledFile]
    // hwgl-shim/: a 32-bit opengl32.dll the run script stages beside the exe of an OpenGL game
    // for HWGL_SHIM=1 (Homeworld Remastered). Empty where it is not shipped.
    let hwgl: [WinecxBundledFile]
    // d3d12-stub/: a d3d12.dll that creates no device, which the run script stages for the
    // dxmt backend on a D3DMetal engine, so games that try D3D12 first fall back to D3D11
    // instead of crashing in Apple's d3d12 (#2513). Empty where it is not shipped.
    let dxmt: [WinecxBundledFile]
    // int2e-shim/: version.dll proxy for INT2E_SHIM=1 (forwards int 0x2e syscalls to Wine).
    // Empty on releases that do not ship it.
    let int2e: [WinecxBundledFile]
    // The runner build this release unpacks to, keyed by its pinned loader, and the ntdll
    // detours for it (NtdllPatcher.byBuild).
    let runner: RunnerBuild
    let ntdllPatches: [NtdllPatch]

    // The app's own files, every category above.
    var bundled: [WinecxBundledFile] {
        [gamepad, media, network, nvidia, audio, d3dx, loader, rockstar, hwgl, dxmt, int2e].flatMap { $0 }
    }
}

enum FreeEngineWinecx {
    static let optimizedLabel = String(localized: "Optimized by Bridgeplay")

    static func visibleReleases(installedBuilds: Set<String>) -> [WinecxRelease] {
        upgradePath + candidates.filter { installedBuilds.contains($0.build) }
    }


    static let patchRevision = 1

    static func patchedVersion(for release: WinecxRelease) -> String {
        "\(release.build.dropFirst("winecx-".count))-bp.\(patchRevision)"
    }

    static let manifestPath = ".bridgeplay-runtime.json"

    // A local development build may change its patches without changing the upstream archive.
    static func manifest(for release: WinecxRelease) throws -> Data {
        let record: [String: Any] = [
            "name": release.runner.releaseVersion, "version": patchedVersion(for: release), "base": release.build,
            "winecxGPTK": release.runtime, "archiveSHA256": release.sha256,
            "rendererSHA256": release.renderer.sha256, "filePins": expectedFiles(release)
        ]
        return try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .prettyPrinted])
    }

    static let step = "Download free WineCX engine"

    // What the WineCX row installs. It gets its own tool, bridgeplay-proton-winecx-11.17, beside
    // the 11.15 release, which keeps bridgeplay-proton-winecx: every existing prefix is claimed by
    // winecx-11.15, so the default tool only moves once 11.17 is verified on real games.
    static let current = v1117
    static let previous = v1115
    // A candidate becomes the default only when the user explicitly selects it.
    static let candidates = [v1123]
    static let candidateToolNames = Set(candidates.flatMap { $0.runner.tools.map(\.name) })
    // The releases a user is moved along, newest first (WinecxUpgrade, SteamDefaultTool).
    static let upgradePath = [current, previous]
    static let releases = upgradePath + candidates

    static var runnerBuilds: [RunnerBuild] { releases.map(\.runner) }

    static func release(build id: String) -> WinecxRelease? {
        releases.first { $0.build == id }
    }

    // The release whose pinned loader a tree carries, which is what makes it that WineCX.
    static func release(forRoot root: URL) -> WinecxRelease? {
        let loader = Clean.copy(of: CrossOverSource.unixLoader(inRoot: root))
        guard let hash = Digest.sha256IfPresent(loader) else { return nil }
        return releases.first { $0.runner.loaderSHA256 == hash }
    }

    // DXVK-macOS 1.10.3 is the same repack in both runtimes. nvapi64 and nvngx are left out
    // for the reason FreeEngine gives. The repack ships no dxgi, and its DLLs carry no
    // builtin marker.
    private static let dxvk: [WinecxBackendFile] = [
        WinecxBackendFile(source: "DXVK/x64/d3d10core.dll", destination: "dxvk/x86_64-windows/d3d10core.dll",
                          sha256: "0fa08bba860c63e3abeeabfc96d0e7aa327411a975f8f23d2dc63594ef5f796e"),
        WinecxBackendFile(source: "DXVK/x64/d3d11.dll", destination: "dxvk/x86_64-windows/d3d11.dll",
                          sha256: "0ff0b0835dde29556bd01dfce7b1ae348d7f229cb1e1a37cc71ea1a028beeca4"),
        WinecxBackendFile(source: "DXVK/x32/d3d10core.dll", destination: "dxvk/i386-windows/d3d10core.dll",
                          sha256: "2277187a4e13fc2049fe28cb8dd05b34b48c68031c386c3597ba0e18b0c3d327"),
        WinecxBackendFile(source: "DXVK/x32/d3d11.dll", destination: "dxvk/i386-windows/d3d11.dll",
                          sha256: "f79d417f675d00008375eb4ea2318af6fcd0b27971d604d3cf345a0dcfa998a0"),
    ]

    // SDL 2.32.10 (zlib license, NOTICE) built x86_64 with winemac-patch/sdl2-iokit-gamepad-collection.patch
    // (pads whose gamepad is a secondary HID collection, e.g. GameSir G7 Pro over Bluetooth) and
    // winemac-patch/sdl2-iousb-xinput.patch (USB XInput 0xFF/0x5D/0x01 controllers/dongles via IOKit IOUSBLib)
    // and winemac-patch/sdl2-iokit-unsigned-axes.patch (16-bit axes IOKit reports as -1..0),
    // signed ad hoc, since a release build strips unsigned Mach-O resources and would break the pin.
    private static let sdl = WinecxBundledFile(
        resource: "libSDL2-2.0.0", ext: "dylib", path: "lib/libSDL2-2.0.0.dylib",
        sha256: "1455cb2f1f478950e41cb7a39e63cabe48292241f88d97e882cc66935d0385d3")

    // runtime 4.7.3: winecx e0aa380 (Wine 11.17), built by winecx-gptk 0bf3eab, minos 26.0.
    // Over 4.5.125 it carries the later msync fixes, kernelbase's FlsGetValue2 for Unity
    // 6000.3, dxgi's CheckInterfaceSupport, the winemac client-view flush fix and the
    // Wine 11.16 and 11.17 merges.
    static let v1117 = WinecxRelease(
        build: "winecx-11.17",
        runtime: "4.7.3",
        archive: "Libraries.tar.gz",
        sha256: "a4b5d63493f80698cce5cad8e7212d9a51c8292037b00c478f4652636fcfd331",
        bases: [
            URL(string: "https://github.com/dappermint/winecx-gptk/releases/download/runtime-v4.7.3")!,
        ],
        bundleName: "WineCX 11.17.app",
        wineTree: "Libraries/Wine",
        backends: dxvk,
        renderer: FreeEngine.dxmt,
        d3dStock: [
            "d3d10.dll": "9a9efe0cdaad2f41b0c5fe0f216c97720cdf82b21fbbb6e59f361112cdc4ccc3",
            "d3d11.dll": "0a3d9e758a491c99d34dce1aa4ee744671d1faeef498c6dfc5d26eecb9dff7ec",
            "d3d12.dll": "974e132bcafb150bb97f33fa63199346a3b942b3e09d6d06c0cbc1755f30afa5",
            "dxgi.dll": "6f7cf2d60c991ad26b60316935bb9d3587b0c83cc01991bf55564bcfbfa47e09",
        ],
        macDriver: "aa192f846ad15d56de200fc92752eaf2d455700846ae2cf1ccc7b27b535f1c00",
        // winebus.so: winecx e0aa380 built with SONAME_LIBSDL2. winebus.sys: the same tree's
        // PE half with sdl_bus_load_mappings fixed (winebus-patch/), so a winebus "map" key
        // no longer writes past the array and takes every pad down with it.
        gamepad: [
            WinecxBundledFile(resource: "winebus-winecx-11.17", ext: "so", path: "lib/wine/x86_64-unix/winebus.so",
                              sha256: "6223c035c824c90708abbc3e733f8d1d6ed6b8b4e9a3e1a5c813493ceba50473"),
            WinecxBundledFile(resource: "winebus-winecx-11.17", ext: "sys",
                              path: "lib/wine/x86_64-windows/winebus.sys",
                              sha256: "6c428002e99937837c9ebc408d4ab8f6ec73172003e880e517c1691410e13403"),
            sdl,
        ],
        media: [
            WinecxBundledFile(resource: "mfreadwrite-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/mfreadwrite.dll",
                              sha256: "d2402f6d53d2ede8cfeb34c3a4041e07f8f8a4d89f395099a836c39c1b5f424a"),
            WinecxBundledFile(resource: "mfreadwrite-winecx-11.17-i386", ext: "dll",
                              path: "lib/wine/i386-windows/mfreadwrite.dll",
                              sha256: "740b1f0573ffd6a4acabcb3429b9592115c4e8c35af0be305f2b5242524b528c"),
            // winegstreamer.dll: winecx e0aa380's PE halves with winegstreamer-patch/, so the
            // H.264 decoder lists NV12 on macOS (UE5's Electra player takes only NV12).
            WinecxBundledFile(resource: "winegstreamer-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/winegstreamer.dll",
                              sha256: "28a3026174987f7d2bd7d7630e2e8ea6ca376e5a5c293a35f41f7f810ab52a3a"),
            WinecxBundledFile(resource: "winegstreamer-winecx-11.17-i386", ext: "dll",
                              path: "lib/wine/i386-windows/winegstreamer.dll",
                              sha256: "4eceaf082616ced69fb976c8d406e927548399ef777d917b7e88690fd5d887e9"),
        ],
        // ws2_32.dll: winecx e0aa380's PE half with ws2_32-patch/winecx-own-hostname.patch.
        network: [
            WinecxBundledFile(resource: "ws2_32-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/ws2_32.dll",
                              sha256: "cb0a5670ce6dbf949ed25cca54e9f1c4930cd4c2ade895836d518d3d9073079c"),
        ],
        // crypt32.dll, wintrust.dll: winecx e0aa380's PE halves with
        // ngx-signer-patch/winecx-ngx-signer.patch.
        nvidia: [
            WinecxBundledFile(resource: "crypt32-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/crypt32.dll",
                              sha256: "27b485cc2a6bf651d8d72173e5d40dbc914666d3f8e8f6a4031a91c5ff22ebbf"),
            WinecxBundledFile(resource: "wintrust-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/wintrust.dll",
                              sha256: "256f3b7106cb8f7f390e1551f209bfb72ccf43744d6d583e5664e44d7602bfee"),
            // nvapi-shim/: a native nvapi64 that reports a newer NVIDIA driver than
            // Apple's 561.09 and passes everything else to Apple's nvapi.dll.
            WinecxBundledFile(resource: "nvapi64-shim", ext: "dll",
                              path: "lib/notproton-backends/nvapi-shim/x86_64-windows/nvapi64.dll",
                              sha256: "a80aea6347a8b1e72542e458f410d37fdedb39e194c0fcee45a5ae6cd7f571be"),
            // win32u.so: runtime 4.7.3's, with NVIDIA's DriverVersion 35.0.15.9541 (595.41) by
            // win32u-patch/patch-driver-version.sh, signed ad hoc.
            WinecxBundledFile(resource: "win32u-winecx-11.17", ext: "so",
                              path: "lib/wine/x86_64-unix/win32u.so",
                              sha256: "b012382d09b2ff1b3c0750d93867f72dd04a7c902bc4179be406b6c558ab162d"),
            // wined3d.dll: winecx e0aa380's PE half with wined3d-patch/winecx-driver-version.patch
            // (NOTPROTON_DRIVER_VERSION replaces the GeForce 8 era driver version d3d9 reports).
            WinecxBundledFile(resource: "wined3d-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/wined3d.dll",
                              sha256: "9298c83d927b3b80d0fa36f52bb5f2ecd60ec4daffff3c93d9b080293e59dfe9"),
        ],
        // winecoreaudio.so: winecx e0aa380 with winecoreaudio-patch/winecx-render-buffer.patch,
        // signed ad hoc under the runtime's identifier.
        audio: [
            WinecxBundledFile(resource: "winecoreaudio-winecx-11.17", ext: "so",
                              path: "lib/wine/x86_64-unix/winecoreaudio.so",
                              sha256: "119cd426e830583c80d420507acb258f70c6b243788900758da1cd0c3689ef9b"),
            // mmdevapi.dll: winecx e0aa380's PE halves, both arches, with
            // mmdevapi-patch/winecx-follow-system-default.patch. No fallback, so an engine set
            // up with the runtime's own shows "Update & Set Up" once and gets these.
            WinecxBundledFile(resource: "mmdevapi-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/mmdevapi.dll",
                              sha256: "02fe4297e27f072f97936588405a93367ff64f7141b77a24cfbffd3cd4c0833f"),
            WinecxBundledFile(resource: "mmdevapi-winecx-11.17-i386", ext: "dll",
                              path: "lib/wine/i386-windows/mmdevapi.dll",
                              sha256: "b74a092860c7ae3a212b8b6d34d6bdf0ea0a10f371868deea10aab96818d0c18"),
        ],
        // d3dx11_43.dll, d3dx11_42.dll: winecx e0aa380's PE halves, both arches, with
        // d3dx11-patch/winecx-create-thread-pump.patch. The fallbacks are the runtime's own,
        // from Libraries.tar.gz above: only games that call D3DX11CreateThreadPump need ours.
        d3dx: [
            WinecxBundledFile(resource: "d3dx11_43-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx11_43.dll",
                              sha256: "7d23cdfacc922f67dfa2eba98df277ae2ae351ad3646c3191a84966b55dbbfd3",
                              fallback: "fe5c706255c39f5575f00c59602f1bcee58f995c81d03036c58c905a19ad527c"),
            WinecxBundledFile(resource: "d3dx11_43-winecx-11.17-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx11_43.dll",
                              sha256: "dd4dd351f2a5880c9848d5ccf4944a0b5e7622bb7fb196544115b1f9c92d749c",
                              fallback: "c4357370a29625cc69d79b8a7ebee328704950562d026d684240a6e52feea0de"),
            WinecxBundledFile(resource: "d3dx11_42-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx11_42.dll",
                              sha256: "3d97e1de9000a78e27eb5c90d0ab9b36d54fd350760063da27226d22c90c8e1b",
                              fallback: "b835f5ff9bc88a535997a9e5281ab4efe1a6359d3381a6d78c176deebe6e6e46"),
            WinecxBundledFile(resource: "d3dx11_42-winecx-11.17-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx11_42.dll",
                              sha256: "85075f8b4f30f1a993238a0d6ab772a3a3df6c031e87ee9401c4367a527cd57c",
                              fallback: "f4d8b1310cea5f7b51aa62c87fcd685ce6fde7f1901fda1bcf1236bb8a942d2f"),
            // d3dx9_41.dll, d3dx9_36.dll: the same, with d3dx9-patch/winecx-gather-fragments.patch.
            // No fallbacks yet: an 11.17 engine set up before these shipped has the runtime's
            // own, which would match one and keep the engine from ever being updated.
            WinecxBundledFile(resource: "d3dx9_41-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx9_41.dll",
                              sha256: "87f2d91e518bdb30d6fd279068124ee80f2b38ec1a145a10d3199bcb64fd6624"),
            WinecxBundledFile(resource: "d3dx9_41-winecx-11.17-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx9_41.dll",
                              sha256: "9bb3846af7815be2ac6790ec574aeac62419b60436e74029656019a557418565"),
            WinecxBundledFile(resource: "d3dx9_36-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx9_36.dll",
                              sha256: "18b3fb3952581976a0ba4ff94ea899995d128c7677ed4ba72988868b63949415"),
            WinecxBundledFile(resource: "d3dx9_36-winecx-11.17-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx9_36.dll",
                              sha256: "5eec69a49afa6debbc8e5020bab5f44e2d0c2897e393be40c33d9cbd766dd893"),
        ],
        // kernel32.dll, kernelbase.dll: winecx e0aa380's PE halves with
        // hide-wine-exports-patch/winecx-hide-wine-exports.patch.
        loader: [
            WinecxBundledFile(resource: "ntdll-winecx-11.17", ext: "so",
                              path: "lib/wine/x86_64-unix/ntdll.so",
                              sha256: "1fabfea57929894f26f9c55776afd38e8a08b8127d234ff4da3c96f457a1d435"),
            WinecxBundledFile(resource: "kernel32-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/kernel32.dll",
                              sha256: "9cffe153abd3f91f7157f936377baac47c5aef9fa807e263a0f9e051c6010af3"),
            WinecxBundledFile(resource: "kernelbase-winecx-11.17", ext: "dll",
                              path: "lib/wine/x86_64-windows/kernelbase.dll",
                              sha256: "4d55600b204724046567688ca96132e49e53af1baac7a362f3e2bf285f669a8a"),
        ],
        // version.dll: rockstar-shim/build.sh. dxgx.dll: x64/dxgi.dll of DXVK-macOS
        // v1.10.3-20230507, whose d3d11.dll is byte-identical to the repack's above.
        rockstar: [
            WinecxBundledFile(resource: "version-rockstar-shim", ext: "dll",
                              path: "lib/notproton-backends/rockstar-shim/x86_64-windows/version.dll",
                              sha256: "deedb5d799330a3e274fe5cc7f569536280a2420543ef12145fcaa8fcbb7f6d4"),
            WinecxBundledFile(resource: "dxgi-dxvk-macos-1.10.3", ext: "dll",
                              path: "lib/notproton-backends/rockstar-shim/x86_64-windows/dxgx.dll",
                              sha256: "e74f5c985fe98f38f1a096258ef35d62e03a64df7096837965c7383e3cfe153d"),
        ],
        // opengl32.dll: hwgl-shim/build.sh.
        hwgl: [
            WinecxBundledFile(resource: "opengl32-hwgl-shim", ext: "dll",
                              path: "lib/notproton-backends/hwgl-shim/i386-windows/opengl32.dll",
                              sha256: "72093f31699c267b80c2bacc740fff87d7b47121ce85d24df045329312e1eba6"),
        ],
        // d3d12.dll: d3d12-stub/build.sh.
        dxmt: [
            WinecxBundledFile(resource: "d3d12-stub", ext: "dll",
                              path: "lib/notproton-backends/d3d12-stub/x86_64-windows/d3d12.dll",
                              sha256: "d802d04ae9fb18a3dda90984bb11def0bda89b4d929b6297fe026b6cf883d1db"),
        ],
        // version.dll: int2e-shim/build.sh.
        int2e: [
            WinecxBundledFile(resource: "version-int2e-shim", ext: "dll",
                              path: "lib/notproton-backends/int2e-shim/x86_64-windows/version.dll",
                              sha256: "8c3512cde92b70ece6609ad41ccf127f2700d551504c7a3e0acf3d5253a3b9be"),
        ],
        runner: RunnerBuild(
            bundleVersion: "winecx-11.17",
            releaseVersion: "WineCX 11.17",
            flavor: nil,
            loaderSHA256: "a680abba30b4888355adb39d8b62255e43546eb33d163897260627f7741ef648",
            cleanNtdll: [
                .x86_64Windows: "8b32c9f6f71b4f15fcaccb19b0f2adab9391ae73ad539cae9e136f8ee7d24128",
                .i386Windows: "cc8a9035cea0e26c5d333ef220f1becefc27ae44d2cdcdaea3278e8739d26fd9",
            ],
            patchedNtdll: [
                .x86_64Windows: "2ea218a661c8716e47c52b414bd3ae1f1e6bc63a9b69d58c3712b3ded68b2d85",
                .i386Windows: "41a858ac8669200c0844e7e00497182fcb6e7b6c847dc81f3bb0b9c1c28fa084",
            ],
            tools: [
                CompatTool(name: "bridgeplay-proton-winecx-11.17", flavor: .rosetta, display: "WineCX 11.17 (msync, D3DMetal)"),
            ],
            isFree: true
        ),
        ntdllPatches: [
            // From ntdll-patch/resolve.py on the archive's ntdlls, payloads from build.sh and
            // build32.sh with the variant winecx-11.17. Both detours fit in .text padding.
            NtdllPatch(
                arch: .x86_64Windows,
                payloadResource: "detour2-winecx-11.17",
                payloadSHA256: "e1bbd185b19de3e23d627ae3a8bf25ed1b767bff5690102c5312a5ed3813e736",
                caveRVA: 0x83360,
                payloadRVA: 0x83360,
                hooks: [
                    NtdllHook(rva: 0x52de3,
                              stolen: [0x48, 0x83, 0xbc, 0x24, 0xf0, 0x00, 0x00, 0x00, 0x00]),
                ],
                caveSize: 3232,
                cavePad: 0x00,
                machine: 0x8664,
                magic: 0x20b,
                imageBase: 0x1_7000_0000,
                // RtlWakeAddressAll/Single cleared entry->addr, which lets a timed-out waiter
                // return, and then read the entry on that waiter's reused stack. The futex
                // queue head became 0x102 (STATUS_TIMEOUT) and the next wake crashed
                // (Ravenswatch). Unlink and read the tid first; clearing addr is the last touch.
                fixes: [
                    NtdllFix(rva: 0x3eed4,
                             old: [0x49, 0x8b, 0x0a, 0x49, 0x8b, 0x42, 0x08, 0x49, 0xc7, 0x42, 0x10, 0x00, 0x00,
                                   0x00, 0x00, 0x48, 0x89, 0x41, 0x08, 0x49, 0x8b, 0x0a, 0x48, 0x89, 0x08, 0x81,
                                   0xfa, 0x00, 0x01, 0x00, 0x00, 0x74, 0x6b, 0x89, 0xd0, 0x83, 0xc2, 0x01, 0x41,
                                   0x8b, 0x4a, 0x18, 0x4d, 0x89, 0xda, 0x48, 0x89, 0x4c, 0xc4, 0x40],
                             new: [0x49, 0x8b, 0x0a, 0x49, 0x8b, 0x42, 0x08, 0x48, 0x89, 0x41, 0x08, 0x48, 0x89,
                                   0x08, 0x81, 0xfa, 0x00, 0x01, 0x00, 0x00, 0x74, 0x76, 0x89, 0xd0, 0x83, 0xc2,
                                   0x01, 0x41, 0x8b, 0x4a, 0x18, 0x48, 0x89, 0x4c, 0xc4, 0x40, 0x49, 0xc7, 0x42,
                                   0x10, 0x00, 0x00, 0x00, 0x00, 0x4d, 0x89, 0xda, 0x0f, 0x1f, 0x00]),
                    // The full-batch path jumps back to the tid read, now at 0x3eeef.
                    NtdllFix(rva: 0x3ef90,
                             old: [0xe9, 0x65, 0xff, 0xff, 0xff],
                             new: [0xe9, 0x5a, 0xff, 0xff, 0xff]),
                    NtdllFix(rva: 0x3f074,
                             old: [0x4d, 0x8b, 0x41, 0x08, 0x41, 0x8b, 0x49, 0x18, 0x49, 0xc7, 0x41, 0x10, 0x00,
                                   0x00, 0x00, 0x00, 0x4c, 0x89, 0x40, 0x08, 0x49, 0x8b, 0x01, 0x49, 0x89, 0x00],
                             new: [0x4d, 0x8b, 0x41, 0x08, 0x41, 0x8b, 0x49, 0x18, 0x4c, 0x89, 0x40, 0x08, 0x49,
                                   0x89, 0x00, 0x49, 0xc7, 0x41, 0x10, 0x00, 0x00, 0x00, 0x00, 0x0f, 0x1f, 0x00]),
                ]
            ),
            NtdllPatch(
                arch: .i386Windows,
                payloadResource: "detour32-winecx-11.17",
                payloadSHA256: "085df281ffe81c2803f44dd30df885248e5510c8560f0f20a5ae36e8446f7559",
                caveRVA: 0x808a0,
                payloadRVA: 0x808a0,
                hooks: [
                    NtdllHook(rva: 0x4f880, stolen: [0xf6, 0x45, 0xb4, 0x02, 0x75, 0x29]),
                ],
                caveSize: 1888,
                cavePad: 0x00,
                machine: 0x14c,
                magic: 0x10b,
                imageBase: 0x7bc0_0000,
                // The same wake-order fix as x86_64, for 32-bit games.
                fixes: [
                    NtdllFix(rva: 0x394af,
                             old: [0x8b, 0x06, 0x8b, 0x56, 0x04, 0xc7, 0x46, 0x08, 0x00, 0x00, 0x00, 0x00, 0x89,
                                   0x50, 0x04, 0x8b, 0x06, 0x89, 0x02, 0x8b, 0x85, 0xf0, 0xfb, 0xff, 0xff, 0x3d,
                                   0x00, 0x01, 0x00, 0x00, 0x0f, 0x84, 0x9d, 0x00, 0x00, 0x00, 0x89, 0xc2, 0x83,
                                   0xc0, 0x01, 0x89, 0x85, 0xf0, 0xfb, 0xff, 0xff, 0x8b, 0x76, 0x0c, 0x89, 0xb4,
                                   0x95, 0xf4, 0xfb, 0xff, 0xff],
                             new: [0x8b, 0x06, 0x8b, 0x56, 0x04, 0x89, 0x50, 0x04, 0x89, 0x02, 0x8b, 0x85, 0xf0,
                                   0xfb, 0xff, 0xff, 0x3d, 0x00, 0x01, 0x00, 0x00, 0x0f, 0x84, 0xa6, 0x00, 0x00,
                                   0x00, 0x89, 0xc2, 0x83, 0xc0, 0x01, 0x89, 0x85, 0xf0, 0xfb, 0xff, 0xff, 0x8b,
                                   0x46, 0x0c, 0x89, 0x84, 0x95, 0xf4, 0xfb, 0xff, 0xff, 0xc7, 0x46, 0x08, 0x00,
                                   0x00, 0x00, 0x00, 0x66, 0x90]),
                    // The full-batch path jumps back to the tid read, now at 0x394d5.
                    NtdllFix(rva: 0x395b1,
                             old: [0xe9, 0x28, 0xff, 0xff, 0xff],
                             new: [0xe9, 0x1f, 0xff, 0xff, 0xff]),
                    NtdllFix(rva: 0x3967f,
                             old: [0x8b, 0x5f, 0x04, 0x8b, 0x4f, 0x0c, 0xc7, 0x47, 0x08, 0x00, 0x00, 0x00, 0x00,
                                   0x89, 0x58, 0x04, 0x8b, 0x07, 0x89, 0x03],
                             new: [0x8b, 0x5f, 0x04, 0x8b, 0x4f, 0x0c, 0x89, 0x58, 0x04, 0x89, 0x03, 0xc7, 0x47,
                                   0x08, 0x00, 0x00, 0x00, 0x00, 0x66, 0x90]),
                ]
            ),
        ]
    )

    // runtime 4.9.0: winecx aa8cf4a (Wine 11.23), built by winecx-gptk a334671 at -O3 with
    // its patches/ applied (winecx-gptk-patches/), minos 26.0. Its CI builds winebus.so with
    // SDL2 and ships a libSDL2, so only winebus.sys and our libSDL2 are laid over it. Wine
    // 11.23 moved ntdll's image bases (x86_64 0x180000000, i386 0x10000000).
    static let v1123 = WinecxRelease(
        build: "winecx-11.23",
        runtime: "4.9.0",
        archive: "Libraries.tar.gz",
        sha256: "9842da3ec082536a8b872dced01575eeb67fab42a2834bf9b00db82bdeba1717",
        bases: [
            URL(string: "https://github.com/dappermint/winecx-gptk/releases/download/runtime-v4.9.0")!,
        ],
        bundleName: "WineCX 11.23.app",
        wineTree: "Libraries/Wine",
        backends: dxvk,
        renderer: FreeEngine.dxmt,
        d3dStock: [
            "d3d10.dll": "1b271788fda6e9fe52fe0b20687e2d4c3f67f82028949e80887943aca69744c0",
            "d3d11.dll": "d0153b57b92c9ead257d13c2e010c2319404966b528de6de36df9e2983e42d2d",
            "d3d12.dll": "db42e0b0a62951c88e4c54ba74dbf2c35e98aabce2a64ce6bc250138f8da8113",
            "dxgi.dll": "2ce39e07489afd0a5c975a2b0809278236b6e44362e721092e21dcb5e3aab9c6",
        ],
        macDriver: "ec6552a1316ec79db53e1a0cf492e2c8901ca5482aa0ef4b044076325b77a259",
        // winebus.so is the runtime's own (SDL bus built in). winebus.sys: winecx aa8cf4a's PE
        // half with winebus-patch/winecx-sdl-mappings.patch. libSDL2 replaces the runtime's.
        gamepad: [
            WinecxBundledFile(resource: "winebus-winecx-11.23", ext: "sys",
                              path: "lib/wine/x86_64-windows/winebus.sys",
                              sha256: "5c7aab46da14c0a74cd3a64ef1d820e4288399ee41df2ed1268af0bf1872d5ce"),
            sdl,
        ],
        media: [],
        // ws2_32.dll: winecx aa8cf4a's PE half with ws2_32-patch/winecx-11.23-own-hostname.patch.
        network: [
            WinecxBundledFile(resource: "ws2_32-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/ws2_32.dll",
                              sha256: "dff04a5d205a99c3bf311d35a9fce55d9df9bc1b091e5a7558eafd081be95c07"),
        ],
        // crypt32.dll, wintrust.dll: ngx-signer-patch/winecx-ngx-signer.patch. win32u.so: runtime
        // 4.9.0's, by win32u-patch/patch-driver-version.sh. wined3d.dll:
        // wined3d-patch/winecx-driver-version.patch.
        nvidia: [
            WinecxBundledFile(resource: "crypt32-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/crypt32.dll",
                              sha256: "cdab16127287c9986ae492ed95dd9ef7e389788a7008ab642f8529b0d0e8068e"),
            WinecxBundledFile(resource: "wintrust-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/wintrust.dll",
                              sha256: "ade87eb447a20fa06b93807c3747d5e107f4539fb95105681735b1a5a40b6529"),
            WinecxBundledFile(resource: "nvapi64-shim", ext: "dll",
                              path: "lib/notproton-backends/nvapi-shim/x86_64-windows/nvapi64.dll",
                              sha256: "a80aea6347a8b1e72542e458f410d37fdedb39e194c0fcee45a5ae6cd7f571be"),
            WinecxBundledFile(resource: "win32u-winecx-11.23", ext: "so",
                              path: "lib/wine/x86_64-unix/win32u.so",
                              sha256: "73be648ace9b1879d706c62db2b33cfe3692fd6c287b89bab16ff1b3c63f1cc1"),
            WinecxBundledFile(resource: "wined3d-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/wined3d.dll",
                              sha256: "34a5c8eca72d266fa255a89d4e6b68a0f7cf0e4ef3b0e443671b41305ddefa31"),
        ],
        // winecoreaudio.so: winecoreaudio-patch/winecx-11.23-render-buffer.patch over winecx-gptk's
        // 0005, signed ad hoc under the runtime's identifier. mmdevapi.dll, both arches:
        // mmdevapi-patch/winecx-11.23-follow-system-default.patch over winecx-gptk's 0006.
        // Both winmm DLLs guard the endpoint maps when mmdevapi delivers a default change.
        audio: [
            WinecxBundledFile(resource: "winecoreaudio-winecx-11.23", ext: "so",
                              path: "lib/wine/x86_64-unix/winecoreaudio.so",
                              sha256: "be140096fc276bf49ecc1e4342add7fa662735aafd6cbbff0f791fb389c59a33"),
            WinecxBundledFile(resource: "mmdevapi-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/mmdevapi.dll",
                              sha256: "3b689fc96802f33d0c99b39f1830db1e6e4e31b22ae2c68f6f485da1c4bdce47"),
            WinecxBundledFile(resource: "winmm-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/winmm.dll",
                              sha256: "043cd0f0bb902533c9cbf50468accb37b4da68f437863e24a7de5070c2426d24"),
            WinecxBundledFile(resource: "mmdevapi-winecx-11.23-i386", ext: "dll",
                              path: "lib/wine/i386-windows/mmdevapi.dll",
                              sha256: "1c67707a51020fb8d48a6cbae360e84f58ea6659e1b061b59e65b8dedf070695"),
            WinecxBundledFile(resource: "winmm-winecx-11.23-i386", ext: "dll",
                              path: "lib/wine/i386-windows/winmm.dll",
                              sha256: "e31b5471187f60542c54b843840cdf2ba78f4d52ab76e2709420afce5f20f82f"),
        ],
        // d3dx11-patch/ and d3dx9-patch/, both arches. The d3dx11 fallbacks are runtime 4.9.0's own.
        d3dx: [
            WinecxBundledFile(resource: "d3dx11_43-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx11_43.dll",
                              sha256: "509d730030794867c34c12c76e219d437f52566add2fde80b4c2b4e0b396f13d",
                              fallback: "9ab1a972a5ee7ab916ab7d20a70f240db69c2bf88ec53b72b1e32b501e5cc126"),
            WinecxBundledFile(resource: "d3dx11_43-winecx-11.23-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx11_43.dll",
                              sha256: "5aec57a1451d06cd88e43f8f07b53c534b5e037754aa9588a7ab923e8b51dfd7",
                              fallback: "b3b0bec20b8c1eeda6e9af9dadb2b38e87754cac9c28c3927bb5172aaec747e6"),
            WinecxBundledFile(resource: "d3dx11_42-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx11_42.dll",
                              sha256: "eabbcf237371193a95e9eea4a8a1f30a47c662d4ece809efe3be041946861271",
                              fallback: "863ea1d292542955a107af8bb5d9adc0a8f31d83cf6dfe1f395a2f61ecf7f57d"),
            WinecxBundledFile(resource: "d3dx11_42-winecx-11.23-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx11_42.dll",
                              sha256: "f72e3ec89fedd65beb51b625306a956b74d3bad9018a100734eec87c114d9602",
                              fallback: "7913137fb27f03b2b5967b302dfbde5301957bf25ac6cd15714f97db2fb52821"),
            WinecxBundledFile(resource: "d3dx9_41-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx9_41.dll",
                              sha256: "48d6731db8a8fc044cf01ed867f4ff5417a98a9696777a69c1f4312b48c93ea0"),
            WinecxBundledFile(resource: "d3dx9_41-winecx-11.23-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx9_41.dll",
                              sha256: "d820d611fa296a474ebe62ac67326234cef981a76f4d1a68feb498a1ec8ad094"),
            WinecxBundledFile(resource: "d3dx9_36-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/d3dx9_36.dll",
                              sha256: "c35fdc3f4cdf07731eba3b3838e6c3450c58b0fbba8698fda71621aefc344766"),
            WinecxBundledFile(resource: "d3dx9_36-winecx-11.23-i386", ext: "dll",
                              path: "lib/wine/i386-windows/d3dx9_36.dll",
                              sha256: "57a437e049f31cedf1dff5fb0496f88f0dd376aa2fd6251fef2f67d817aeb424"),
        ],
        // kernel32.dll: hide-wine-exports-patch/winecx-hide-wine-exports.patch. kernelbase.dll:
        // the same over winecx-gptk's 0001 fiber fix. The Unix ntdll keeps the QoS slot
        // valid for signals during the return to PE code.
        loader: [
            WinecxBundledFile(resource: "kernel32-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/kernel32.dll",
                              sha256: "5fb3a10309627934c9a6ab2024e7d6ce7eac7088d346c6c9cf77dfb99df07602"),
            WinecxBundledFile(resource: "kernelbase-winecx-11.23", ext: "dll",
                              path: "lib/wine/x86_64-windows/kernelbase.dll",
                              sha256: "3c7222d8b3b6de8a384d2a1bfe681fe102251b520039d206aa973e109c480980"),
            WinecxBundledFile(resource: "ntdll-winecx-11.23", ext: "so",
                              path: "lib/wine/x86_64-unix/ntdll.so",
                              sha256: "19bcf66cf4aebec20b1ebd9f18752351301e941a5447f30120ae8525bc572c87"),
        ],
        rockstar: v1117.rockstar,
        hwgl: [],
        dxmt: v1117.dxmt,
        int2e: v1117.int2e,
        runner: RunnerBuild(
            bundleVersion: "winecx-11.23",
            releaseVersion: "WineCX 11.23",
            flavor: nil,
            loaderSHA256: "93babb5f703e40001bbdf420f762c3d8ecb1512a8a0c1d4817b436d4c39ddd78",
            cleanNtdll: [
                .x86_64Windows: "a444ced659a870557bf167dda8704f566cdc2a8c676657232e56e7bb8d7fb534",
                .i386Windows: "65e02a40cb24f6111d97d15b725440b4370c7b4f1803b588520dfdb46a38ef62",
            ],
            patchedNtdll: [
                .x86_64Windows: "03c22b684917d248f696e3c9cec1ca41085fd039c53ab178716722a57410c910",
                .i386Windows: "84c5015dd3b996ed66ecc4f0670f0744ba203f2bcec2ec5c65d14bfcd2129647",
            ],
            tools: [
                CompatTool(name: "bridgeplay-proton-winecx-11.23", flavor: .rosetta, display: "WineCX 11.23 (msync, D3DMetal)"),
            ],
            isFree: true
        ),
        ntdllPatches: [
            // From ntdll-patch/resolve.py on the archive's ntdlls, payloads from build.sh and
            // build32.sh with the variant winecx-11.23. Both detours fit in .text padding.
            NtdllPatch(
                arch: .x86_64Windows,
                payloadResource: "detour2-winecx-11.23",
                payloadSHA256: "bafb31879a0a1e3483e160308c6bd0c24d3102717377dbf030d40ecf608df55d",
                caveRVA: 0x9d0b0,
                payloadRVA: 0x9d0b0,
                hooks: [
                    NtdllHook(rva: 0x64c86,
                              stolen: [0x48, 0x83, 0xbc, 0x24, 0xf0, 0x00, 0x00, 0x00, 0x00]),
                ],
                caveSize: 3920,
                cavePad: 0x00,
                machine: 0x8664,
                magic: 0x20b,
                imageBase: 0x1_8000_0000
            ),
            NtdllPatch(
                arch: .i386Windows,
                payloadResource: "detour32-winecx-11.23",
                payloadSHA256: "c9787852fd0c8563589d37719da29922a3287912d2bd0e51591a522377f0cf87",
                caveRVA: 0x9aa50,
                payloadRVA: 0x9aa50,
                hooks: [
                    NtdllHook(rva: 0x62190, stolen: [0xf6, 0x45, 0xb4, 0x02, 0x75, 0x29]),
                ],
                caveSize: 1456,
                cavePad: 0x00,
                machine: 0x14c,
                magic: 0x10b,
                imageBase: 0x1000_0000
            ),
        ]
    )

    // runtime 4.5.125 is the last wine1115 build (winecx 5b45f45, built from winecx-gptk
    // 7a0349b, minos 26.0). The same bytes are mirrored on dappermint/Whisky, which is what
    // Whisky itself downloads. It keeps the bridgeplay-proton-winecx tool.
    static let v1115 = WinecxRelease(
        build: "winecx-11.15",
        runtime: "4.5.125",
        archive: "Libraries.tar.gz",
        sha256: "6db83765d9bd9d9941cacf8e09d2b8a3014738305ca4672d2188f3e6e51fae87",
        bases: [
            URL(string: "https://github.com/dappermint/winecx-gptk/releases/download/runtime-v4.5.125")!,
            URL(string: "https://github.com/dappermint/Whisky/releases/download/v4.5.125")!,
        ],
        bundleName: "WineCX 11.15.app",
        wineTree: "Libraries/Wine",
        backends: dxvk,
        // winecx's winemac.so already exports the macdrv_functions DXMT reads, and that
        // table is unchanged between 0.80 and master, so DXMT needs no winemac-patch.
        renderer: FreeEngine.dxmt,
        d3dStock: [
            "d3d10.dll": "bcbd3fb8a59a5992bd3035babc5c046327f19cdc0669ce9e7c438c3ce3a9546d",
            "d3d11.dll": "84f5a337fdd7405bbbee5f0542427842a22aff749a3d061ba6334f10cf01dee4",
            "d3d12.dll": "c6e285308bb3241efca3d94da4746b16a526a9fb5113f61922e7bd86694bebf9",
            "dxgi.dll": "f1f24da777c65a583b29f74475c6a9464da35068d75def6cee806268def9ecbb",
        ],
        macDriver: "76d8f93839386f37e8badf0c82bb31b5ead22ac580f17896f9d2a729af0fc147",
        // winebus.so: winecx 5b45f45 built with SONAME_LIBSDL2 (docs/WINECX.md).
        gamepad: [
            WinecxBundledFile(resource: "winebus-winecx-11.15", ext: "so", path: "lib/wine/x86_64-unix/winebus.so",
                              sha256: "1bc53184f5d026ab84a26cf6ef721348fc3b028c019ff969e69eb6cf9b9d1af9"),
            sdl,
        ],
        media: [],
        network: [],
        nvidia: [],
        audio: [],
        d3dx: [],
        loader: [],
        rockstar: [],
        hwgl: [],
        dxmt: [],
        int2e: [],
        // The hash-pinned loader is what makes it free, so a CrossOver install can never be
        // taken for it.
        runner: RunnerBuild(
            bundleVersion: "winecx-11.15",
            releaseVersion: "WineCX 11.15",
            flavor: nil,
            loaderSHA256: "a4b677428a6834f97f536a84d32c5da982c9a449e5d483c6be3d1c9b8f308998",
            cleanNtdll: [
                .x86_64Windows: "5710d16382c7a822ed8b1cba58d95fd86fe01905f039c296ca7224abff8f98e8",
                .i386Windows: "e1b208073c804a443e64ada577899d96a5c8eaee435813e4a30e0d143bca6e3c",
            ],
            patchedNtdll: [
                .x86_64Windows: "4efd956e573726777827cddaa89ef3b7f72d6cfd7b8e2049e41f5f5bdf4a6306",
                .i386Windows: "ffdf7f49a4b07b582a1172092a4af452b5beb7377b59f423cb2d1a1e9c18c9af",
            ],
            tools: [
                CompatTool(name: "bridgeplay-proton-winecx", flavor: .rosetta, display: "WineCX 11.15 (msync, D3DMetal)"),
            ],
            isFree: true
        ),
        // From ntdll-patch/resolve.py on the archive's ntdlls, payloads from build.sh and
        // build32.sh with the variant winecx-11.15. The x86_64 hook is the CrossOver one
        // (cmp [rsp+0xf0], 0), and its .text padding holds the detour; the i386 padding does
        // not, so that one gets the appended section.
        ntdllPatches: [
            NtdllPatch(
                arch: .x86_64Windows,
                payloadResource: "detour2-winecx-11.15",
                payloadSHA256: "fde56854b9a7a32da19babe2427d19ff6a6b83de1917fe8d32aaddd2991fc6b9",
                caveRVA: 0x82b20,
                payloadRVA: 0x82b20,
                hooks: [
                    NtdllHook(rva: 0x52e43,
                              stolen: [0x48, 0x83, 0xbc, 0x24, 0xf0, 0x00, 0x00, 0x00, 0x00]),
                ],
                caveSize: 1248,
                cavePad: 0x00,
                machine: 0x8664,
                magic: 0x20b,
                imageBase: 0x1_7000_0000
            ),
            NtdllPatch(
                arch: .i386Windows,
                payloadResource: "detour32-winecx-11.15",
                payloadSHA256: "b8363acbaeedeb5f22379e0ec6394cf721c384f484b80e1f51a08fb74e41d13b",
                caveRVA: 0xb9000,
                payloadRVA: 0xb9000,
                hooks: [
                    NtdllHook(rva: 0x4f7c0, stolen: [0xf6, 0x45, 0xb4, 0x02, 0x75, 0x29]),
                ],
                caveSize: 0x1000,
                cavePad: 0x00,
                machine: 0x14c,
                magic: 0x10b,
                imageBase: 0x7bc0_0000,
                placement: .section
            ),
        ]
    )

    // Runtime contract with compat_run.sh: the engine root says it can run msync, and the
    // backends sit outside lib/wine, whose Direct3D builtins are Wine's own or, with
    // d3dmetal.enabled, Apple's (WinecxD3DMetal).
    static let backendsPath = "lib/notproton-backends"
    static let msyncMarkerPath = ".notproton-msync"

    static func downloads(for release: WinecxRelease = current) -> URL {
        SupportPaths.home.appending(
            path: "Library/Caches/\(SupportPaths.supportDirName)/engines/winecx-\(release.runtime)",
            directoryHint: .isDirectory
        )
    }

    static func bundle(for release: WinecxRelease = current, engines: URL = SupportPaths.engines) -> URL {
        engines.appending(path: release.bundleName, directoryHint: .isDirectory)
    }

    static func isInstalled(_ release: WinecxRelease = current, engines: URL = SupportPaths.engines) -> Bool {
        let install = CrossOverSource.inspect(bundle: bundle(for: release, engines: engines))
        guard case .supported(let build) = install.support, build.id == release.build else { return false }
        return hasBackends(root: install.crossOverRoot, release: release)
    }

    static func hasBackends(root: URL, release: WinecxRelease = current) -> Bool {
        layoutProblems(root: root, release: release).isEmpty
    }

    // Every pinned file Bridgeplay lays out, relative to the engine root, with its sha256. The
    // four Direct3D DLLs D3DMetal can replace are not in here: WinecxD3DMetal.layoutProblems
    // checks them, since they are either Wine's own or links into a Game Porting Toolkit.
    static func expectedFiles(_ release: WinecxRelease = current) -> [String: String] {
        var table: [String: String] = [FreeEngine.macDriverPath: release.macDriver]
        for file in release.bundled { table[file.path] = file.sha256 }
        for file in release.backends { table["\(backendsPath)/\(file.destination)"] = file.sha256 }
        for path in release.renderer.files.keys {
            table[release.renderer.installPath(of: path)] = release.renderer.installedHash(of: path)
        }
        return table
    }

    static func laidOut(_ file: URL, pin: String, fallback: String?) -> Bool {
        SignedPin.matches(file, sha256: pin) || (fallback != nil && Digest.sha256IfPresent(file) == fallback)
    }

    // The runtime's own files that may stand in for a bundled one, by path.
    static func fallbackFiles(_ release: WinecxRelease = current) -> [String: String] {
        var table: [String: String] = [:]
        for file in release.bundled {
            if let fallback = file.fallback { table[file.path] = fallback }
        }
        return table
    }

    // Files that are absent or differ from their pin, the msync marker, and a Direct3D
    // layout that is neither stock nor a complete D3DMetal link.
    static func layoutProblems(root: URL, release: WinecxRelease = current) -> [String] {
        let fallbacks = fallbackFiles(release)
        var problems = expectedFiles(release).filter { path, hash in
            !laidOut(root.appending(path: path), pin: hash, fallback: fallbacks[path])
        }.keys.sorted()
        if !FileManager.default.fileExists(atPath: msyncMarker(in: root).path(percentEncoded: false)) {
            problems.append(msyncMarkerPath)
        }
        if release.build == current.build {
            let actual = Digest.sha256IfPresent(root.appending(path: manifestPath))
            if actual == nil || actual != (try? Digest.sha256(of: manifest(for: release))) {
                problems.append(manifestPath)
            }
        }
        return problems + WinecxD3DMetal.layoutProblems(root: root, stock: release.d3dStock)
    }

    static func backend(_ path: String, in root: URL) -> URL {
        root.appending(path: "\(backendsPath)/\(path)")
    }

    static func msyncMarker(in root: URL) -> URL {
        root.appending(path: msyncMarkerPath)
    }

    enum Phase: Sendable {
        case downloading(PinnedDownload.Progress)
        case unpacking

        var label: String {
            switch self {
            case .downloading(let progress): progress.label
            case .unpacking: "Unpacking WineCX"
            }
        }
    }

    static func install(
        _ release: WinecxRelease = current,
        engines: URL = SupportPaths.engines,
        report: @escaping @Sendable (Phase) -> Void = { _ in }
    ) async throws -> CrossOverInstall {
        let archive = try await PinnedDownload.obtain(
            file: release.archive, sha256: release.sha256, bases: release.bases,
            into: downloads(for: release), step: step, from: "GitHub",
            report: { report(.downloading($0)) }
        )
        let renderer = try await PinnedDownload.obtain(
            file: release.renderer.archive, sha256: release.renderer.sha256, bases: release.renderer.bases,
            into: FreeEngine.downloads, step: step, from: "GitHub",
            report: { report(.downloading($0)) }
        )
        report(.unpacking)
        return try unpack(archive, renderer: renderer, release: release, engines: engines)
    }

    // Without a renderer archive (tests only) the engine gets no DXMT and does not count
    // as installed.
    static func unpack(
        _ archive: URL,
        renderer: URL?,
        release: WinecxRelease,
        engines: URL,
        gptkRoots: [URL] = WinecxD3DMetal.searchRoots()
    ) throws -> CrossOverInstall {
        let fm = FileManager.default
        let target = bundle(for: release, engines: engines)
        let staging = engines.appending(path: ".\(release.bundleName).new", directoryHint: .isDirectory)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let extracted = staging.appending(path: "extract", directoryHint: .isDirectory)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        try untar(archive, into: extracted)

        let wine = extracted.appending(path: release.wineTree, directoryHint: .isDirectory)
        guard fm.fileExists(atPath: wine.appending(path: "lib/wine").path(percentEncoded: false)) else {
            throw StepFailure(step: step, detail: "\(release.archive) has no Wine tree at \(release.wineTree).")
        }

        let shaped = staging.appending(path: release.bundleName, directoryHint: .isDirectory)
        let root = SupportPaths.crossOverRoot(inBundle: shaped)
        try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: wine, to: root)
        try FreeEngine.installMacDriver(root: root, build: release.build, sha256: release.macDriver, step: step)
        try installBundled(release.bundled, root: root)

        let libraries = wine.deletingLastPathComponent()
        for file in release.backends {
            let source = libraries.appending(path: file.source)
            guard Digest.sha256IfPresent(source) == file.sha256 else {
                throw StepFailure(step: step, detail: "\(release.archive) has no pinned \(file.source).")
            }
            let destination = backend(file.destination, in: root)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.copyItem(at: source, to: destination)
        }
        // The archive's own DXMT 0.80 frontends stay out, and its winemetal pair is replaced
        // with master's: the two halves share one unix-call table and never mix versions.
        if let renderer {
            let unpacked = staging.appending(path: "renderer", directoryHint: .isDirectory)
            try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
            try untar(renderer, into: unpacked)
            try FreeEngine.installRenderer(
                release.renderer, from: unpacked.appending(path: release.renderer.tree, directoryHint: .isDirectory),
                root: root, step: step)
        }
        try Data("\(release.build)\n".utf8).write(to: msyncMarker(in: root))
        if release.build == current.build {
            try manifest(for: release).write(to: root.appending(path: manifestPath), options: .atomic)
        }

        // The winecx tree keeps its unix loader beside the unix libraries the way
        // CrossOver does, so like the WineHQ engine it needs no reshaping inside.
        let info: [String: Any] = [
            "CFBundleIdentifier": "org.winehq.wine.notproton.winecx",
            "CFBundleName": release.bundleName.replacingOccurrences(of: ".app", with: ""),
            "CFBundleShortVersionString": release.build.replacingOccurrences(of: "winecx-", with: ""),
            "CFBundleVersion": release.build,
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: shaped.appending(path: "Contents/Info.plist"))
        try RunnerInstaller.clearQuarantine(at: shaped)

        let install = CrossOverSource.inspect(bundle: shaped)
        guard case .supported(let build) = install.support, build.id == release.build else {
            throw StepFailure(
                step: step,
                detail: "The unpacked Wine loader is not the \(release.build) build Bridgeplay was made for."
            )
        }

        // Only links, and only to a Game Porting Toolkit the user installed. An engine
        // without one keeps Wine's own Direct3D and is complete, it just has no D3DMetal.
        WinecxD3DMetal.refresh(root: install.crossOverRoot, roots: gptkRoots)

        try fm.createDirectory(at: engines, withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path(percentEncoded: false)) {
            try fm.removeItem(at: target)
        }
        try fm.moveItem(at: shaped, to: target)
        return CrossOverSource.inspect(bundle: target)
    }

    // Puts each bundled file, checked against its pin, over or beside the engine's own.
    static func installBundled(_ files: [WinecxBundledFile], root: URL, bundle: Bundle = .module) throws {
        let fm = FileManager.default
        for file in files {
            let destination = root.appending(path: file.path)
            let source: URL
            do {
                source = try bundledSource(file, in: bundle)
            } catch where file.fallback != nil && Digest.sha256IfPresent(destination) == file.fallback {
                // #2688: an antivirus took the app's copy. The runtime's own still runs
                // nearly every game, so setup goes on instead of stopping here.
                // CEILING: an engine set up this way keeps the runtime's file after the copy
                // is restored — reinstalling the engine lays ours in.
                AppLog.note("bundled file: keeping the runtime's own \(file.path)")
                continue
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.copyItem(at: source, to: destination)
        }
    }

    // The app's copy of a bundled file. Each failure says which check failed (#1295 could
    // not tell a missing file from a damaged one), and the log gets the path and hashes.
    static func bundledSource(_ file: WinecxBundledFile, in bundle: Bundle = .module) throws -> URL {
        let name = "\(file.resource).\(file.ext)"
        guard let source = bundle.url(forResource: file.resource, withExtension: file.ext) else {
            AppLog.note("bundled file: \(name) not found in \(bundle.bundleURL.path(percentEncoded: false))")
            throw StepFailure(step: step, detail: String(localized: """
                Bridgeplay is missing its \(name). An antivirus or endpoint protection app may have \
                quarantined it. Restore or allow the file, or exclude Bridgeplay.app, then reinstall Bridgeplay.
                """))
        }
        let path = source.path(percentEncoded: false)
        let actual: String
        do {
            actual = try Digest.sha256(of: source)
        } catch {
            AppLog.note("bundled file: \(name) at \(path) can't be read: \(error.localizedDescription)")
            throw StepFailure(step: step, detail: String(localized: """
                Bridgeplay can't read its \(name). An antivirus or endpoint protection app may be blocking it. \
                Allow the file, or exclude Bridgeplay.app, then reinstall Bridgeplay.
                """))
        }
        guard actual == file.sha256 || SignedPin.matches(source, sha256: file.sha256) else {
            AppLog.note("bundled file: \(name) at \(path) has sha256 \(actual), expected \(file.sha256)")
            throw StepFailure(step: step, detail: String(localized: """
                Bridgeplay's \(name) doesn't match its pinned checksum. An antivirus or endpoint protection app \
                may have changed it. Allow the file, or exclude Bridgeplay.app, then reinstall Bridgeplay.
                """))
        }
        return source
    }

    private static func untar(_ archive: URL, into directory: URL) throws {
        let result = try Shell.run("/usr/bin/tar", [
            "-xf", archive.path(percentEncoded: false), "-C", directory.path(percentEncoded: false),
        ])
        guard result.status == 0 else {
            throw StepFailure(
                step: step,
                detail: "Unpacking \(archive.lastPathComponent) failed. "
                    + result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }
}
