// The Bridge Payload consists of the components Proton uses to 'bridge'
// communication between the game running under Proton and the native
// Steam client. This component of the app deploys them.

import Foundation

enum BridgePayload {
    static let step = String(localized: "Copy the built bridge files")

    struct Entry: Sendable {
        // Two different lsteamclient binaries, one 32 bit and one 64 bit.
        let resource: String
        let bridgePaths: [String]
    }

    static let entries: [Entry] = [
        Entry(resource: "steam.exe", bridgePaths: [
            "steam.exe",
        ]),
        Entry(resource: "x86_64-windows-lsteamclient.dll", bridgePaths: [
            "lsteamclient.dll",
            "x86_64-windows/lsteamclient.dll",
        ]),
        Entry(resource: "aarch64-unix-lsteamclient.so", bridgePaths: [
            "aarch64-unix/lsteamclient.so",
        ]),
        Entry(resource: "x86_64-unix-lsteamclient.so", bridgePaths: [
            "lsteamclient.so",
            "x86_64-unix/lsteamclient.so",
        ]),
        Entry(resource: "i386-windows-lsteamclient.dll", bridgePaths: [
            "i386-windows/lsteamclient.dll",
        ]),
    ]

    struct Located: Sendable {
        let sources: [(source: URL, bridgePaths: [String])]
    }

    static func locate(root: URL? = nil) throws -> Located {
        let base: URL
        if let root {
            base = root
        } else {
            guard let payloadRoot = try? InstallPayload.root() else {
                throw StepFailure(
                    step: step,
                    detail: String(localized: "Bridgeplay carries no components.")
                )
            }
            base = payloadRoot.appending(path: "bridge")
        }

        let files = FileManager.default
        var missing: [String] = []
        var sources: [(source: URL, bridgePaths: [String])] = []

        for entry in entries {
            let url = base.appending(path: entry.resource)
            if files.fileExists(atPath: url.path(percentEncoded: false)) {
                sources.append((source: url, bridgePaths: entry.bridgePaths))
            } else {
                missing.append(entry.resource)
            }
        }

        guard missing.isEmpty else {
            throw StepFailure(
                step: step,
                detail: String(localized: "Missing components: \(missing.joined(separator: ", ")). Run make app-payload and build the app again.")
            )
        }

        return Located(sources: sources)
    }

    struct Outcome: Sendable {
        let staged: [String]
        let unchanged: [String]
    }

    static func stage(
        located: Located,
        bridge: URL = SupportPaths.bridge,
        beforeReplace: () throws -> Void = {}
    ) throws -> Outcome {
        var staged: [String] = []
        var unchanged: [String] = []

        for entry in located.sources {
            let sourceHash = try Digest.sha256(of: entry.source)
            for bridgePath in entry.bridgePaths {
                let destination = bridge.appending(path: bridgePath)
                if Digest.sha256IfPresent(destination) == sourceHash {
                    unchanged.append(bridgePath)
                    continue
                }

                try beforeReplace()
                try WriteRefused.catching(destination) {
                    try atomicReplace(destination, from: entry.source, step: step)
                }
                staged.append(bridgePath)
            }
        }

        return Outcome(staged: staged, unchanged: unchanged)
    }

    // Only what the bridge lacks: Status can set an engine up before Install Bridgeplay has
    // staged it (#6901), and an installed bridge keeps the build its Steam matches.
    static func stageMissing(
        in bridge: URL = SupportPaths.bridge, locate: () throws -> Located = { try BridgePayload.locate() }
    ) throws -> [String] {
        func absent(_ path: String) -> Bool {
            !FileManager.default.fileExists(atPath: bridge.appending(path: path).path(percentEncoded: false))
        }
        guard entries.contains(where: { $0.bridgePaths.contains(where: absent) }) else { return [] }
        let sources = try locate().sources.compactMap { entry -> (source: URL, bridgePaths: [String])? in
            let paths = entry.bridgePaths.filter(absent)
            return paths.isEmpty ? nil : (entry.source, paths)
        }
        return try stage(located: Located(sources: sources), bridge: bridge).staged
    }
}
