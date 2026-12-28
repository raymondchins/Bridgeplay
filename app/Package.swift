// swift-tools-version: 6.2
import Foundation
import PackageDescription
let testsPath = "Tests/BridgeplayAppTests"
let payloadPath = "Sources/BridgeplayApp/Resources/payload"
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let hasTests = FileManager.default.fileExists(
    atPath: packageRoot.appendingPathComponent(testsPath).path)

// make app-payload stages the payload, so a checkout that has not been built does
// not have it. A declared resource that is missing is a build error, while an app
// missing the payload is a condition InstallPayload already reports.
let hasPayload = FileManager.default.fileExists(
    atPath: packageRoot.appendingPathComponent(payloadPath).path)
let package = Package(
    name: "BridgeplayApp",
    defaultLocalization: "en",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        .executableTarget(
            name: "BridgeplayApp",
            dependencies: [.product(name: "Sparkle", package: "Sparkle"), "BridgeplayUI", "BridgeplayInstallerCore"],
            path: "Sources/BridgeplayApp",
            resources: (hasPayload ? [.copy("Resources/payload")] : []) + [
                .process("Resources/Localization"),
                .copy("Resources/payload.manifest"),
                .copy("Resources/valve-packages.manifest"),
                .copy("Resources/detour2.bin"),
                .copy("Resources/detour2-fex.bin"),
                .copy("Resources/detour32.bin"),
                .copy("Resources/detour32-fex.bin"),
                .copy("Resources/detour64-fex.bin"),
                .copy("Resources/detour2-cx26.bin"),
                .copy("Resources/detour32-cx26.bin"),
                .copy("Resources/detour2-41069.bin"),
                .copy("Resources/detour32-41069.bin"),
                .copy("Resources/detour2-fex-41069.bin"),
                .copy("Resources/detour32-fex-41069.bin"),
                .copy("Resources/detour64-fex-41069.bin"),
                .copy("Resources/detour2-winehq-11.15.bin"),
                .copy("Resources/detour32-winehq-11.15.bin"),
                .copy("Resources/winemac-winehq-11.15.so"),
                .copy("Resources/detour2-winecx-11.15.bin"),
                .copy("Resources/detour32-winecx-11.15.bin"),
                .copy("Resources/winemac-winecx-11.15.so"),
                .copy("Resources/winebus-winecx-11.15.so"),
                .copy("Resources/detour2-winecx-11.17.bin"),
                .copy("Resources/detour32-winecx-11.17.bin"),
                .copy("Resources/winemac-winecx-11.17.so"),
                .copy("Resources/winebus-winecx-11.17.so"),
                .copy("Resources/winebus-winecx-11.17.sys"),
                .copy("Resources/ntdll-winecx-11.17.so"),
                .copy("Resources/mfreadwrite-winecx-11.17.dll"),
                .copy("Resources/mfreadwrite-winecx-11.17-i386.dll"),
                .copy("Resources/winegstreamer-winecx-11.17.dll"),
                .copy("Resources/winegstreamer-winecx-11.17-i386.dll"),
                .copy("Resources/ws2_32-winecx-11.17.dll"),
                .copy("Resources/kernel32-winecx-11.17.dll"),
                .copy("Resources/kernelbase-winecx-11.17.dll"),
                .copy("Resources/crypt32-winecx-11.17.dll"),
                .copy("Resources/wintrust-winecx-11.17.dll"),
                .copy("Resources/nvapi64-shim.dll"),
                .copy("Resources/win32u-winecx-11.17.so"),
                .copy("Resources/wined3d-winecx-11.17.dll"),
                .copy("Resources/winecoreaudio-winecx-11.17.so"),
                .copy("Resources/mmdevapi-winecx-11.17.dll"),
                .copy("Resources/mmdevapi-winecx-11.17-i386.dll"),
                .copy("Resources/d3dx11_43-winecx-11.17.dll"),
                .copy("Resources/d3dx11_43-winecx-11.17-i386.dll"),
                .copy("Resources/d3dx11_42-winecx-11.17.dll"),
                .copy("Resources/d3dx11_42-winecx-11.17-i386.dll"),
                .copy("Resources/d3dx9_41-winecx-11.17.dll"),
                .copy("Resources/d3dx9_41-winecx-11.17-i386.dll"),
                .copy("Resources/d3dx9_36-winecx-11.17.dll"),
                .copy("Resources/d3dx9_36-winecx-11.17-i386.dll"),
                .copy("Resources/detour2-winecx-11.23.bin"),
                .copy("Resources/detour32-winecx-11.23.bin"),
                .copy("Resources/winemac-winecx-11.23.so"),
                .copy("Resources/winebus-winecx-11.23.sys"),
                .copy("Resources/ws2_32-winecx-11.23.dll"),
                .copy("Resources/kernel32-winecx-11.23.dll"),
                .copy("Resources/kernelbase-winecx-11.23.dll"),
                .copy("Resources/ntdll-winecx-11.23.so"),
                .copy("Resources/crypt32-winecx-11.23.dll"),
                .copy("Resources/wintrust-winecx-11.23.dll"),
                .copy("Resources/win32u-winecx-11.23.so"),
                .copy("Resources/wined3d-winecx-11.23.dll"),
                .copy("Resources/winecoreaudio-winecx-11.23.so"),
                .copy("Resources/mmdevapi-winecx-11.23.dll"),
                .copy("Resources/winmm-winecx-11.23.dll"),
                .copy("Resources/mmdevapi-winecx-11.23-i386.dll"),
                .copy("Resources/winmm-winecx-11.23-i386.dll"),
                .copy("Resources/d3dx11_43-winecx-11.23.dll"),
                .copy("Resources/d3dx11_43-winecx-11.23-i386.dll"),
                .copy("Resources/d3dx11_42-winecx-11.23.dll"),
                .copy("Resources/d3dx11_42-winecx-11.23-i386.dll"),
                .copy("Resources/d3dx9_41-winecx-11.23.dll"),
                .copy("Resources/d3dx9_41-winecx-11.23-i386.dll"),
                .copy("Resources/d3dx9_36-winecx-11.23.dll"),
                .copy("Resources/d3dx9_36-winecx-11.23-i386.dll"),
                .copy("Resources/version-rockstar-shim.dll"),
                .copy("Resources/opengl32-hwgl-shim.dll"),
                .copy("Resources/dxgi-dxvk-macos-1.10.3.dll"),
                .copy("Resources/d3d12-stub.dll"),
                .copy("Resources/version-int2e-shim.dll"),
                .copy("Resources/libSDL2-2.0.0.dylib"),
                .copy("Resources/cabextract"),
                .copy("Resources/detour2-41073.bin"),
                .copy("Resources/detour32-41073.bin"),
                .copy("Resources/detour2-fex-41073.bin"),
                .copy("Resources/detour32-fex-41073.bin"),
                .copy("Resources/detour64-fex-41073.bin"),
                .copy("Resources/detour2-fex-41303.bin"),
                .copy("Resources/detour32-fex-41303.bin"),
                .copy("Resources/detour64-fex-41303.bin"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ] + (hasTests ? [
        .testTarget(
            name: "BridgeplayAppTests",
            dependencies: ["BridgeplayApp"],
            path: testsPath
        ),
    ] : []) + [
        .target(
            name: "BridgeplayUI",
            path: "Sources/BridgeplayUI",
            resources: [.copy("Resources/Fonts")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "BridgeplayInstallerCore",
            path: "Sources/BridgeplayInstallerCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "BridgeplayInstaller",
            dependencies: ["BridgeplayUI", "BridgeplayInstallerCore"],
            path: "Sources/BridgeplayInstaller",
            resources: [.process("Resources/Localization")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "BridgeplayInstallerCoreTests",
            dependencies: ["BridgeplayInstallerCore"],
            path: "Tests/BridgeplayInstallerCoreTests"
        ),
    ]
)
