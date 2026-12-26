import Darwin
import Foundation
import Testing

@testable import BridgeplayApp

@Suite("Wine processes that keep a runner busy")
struct RunnerProcessesTests {

    private final class Signals: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [(pid_t, Int32)] = []
        func add(_ pid: pid_t, _ sig: Int32) { lock.withLock { sent.append((pid, sig)) } }
        var all: [(pid_t, Int32)] { lock.withLock { sent } }
        var kinds: [Int32] { all.map(\.1) }
    }

    private static func process(_ pid: pid_t, _ name: String) -> RunnerProcess {
        RunnerProcess(pid: pid, name: name, build: "winecx-11.17")
    }

    private static let leftover = RunnerActivity(
        build: "winecx-11.17", processes: [process(10, "wineserver"), process(11, "explorer.exe")])

    @Test("ps lines keep paths with spaces and skip what is not a pid")
    func parsesPidLines() {
        let lines = RunnerInstaller.pidLines("""
              123 /Users/a/Library/Application Support/Bridgeplay/runners/crossover-27/bin/wineserver
            45\tC:\\windows\\system32\\explorer.exe /desktop
            junk line
              9
            """)
        #expect(lines.map(\.0) == [123, 45])
        #expect(lines[0].1 == "/Users/a/Library/Application Support/Bridgeplay/runners/crossover-27/bin/wineserver")
        #expect(lines[1].1 == "C:\\windows\\system32\\explorer.exe /desktop")
    }

    @Test("A process is named by its Windows program, or else by its command")
    func namesProcesses() {
        #expect(RunnerInstaller.processName(args: "C:\\windows\\system32\\explorer.exe /desktop", command: "/r/bin/wine") == "explorer.exe")
        #expect(RunnerInstaller.processName(args: "Z:\\Games\\My Game\\Game.EXE -windowed", command: "/r/bin/wine") == "Game.EXE")
        #expect(RunnerInstaller.processName(args: "/r/bin/wineserver", command: "/r/bin/wineserver") == "wineserver")
        #expect(RunnerInstaller.processName(args: nil, command: "/r/bin/wine-preloader") == "wine-preloader")
    }

    @Test("Processes under a clone are listed with their names, others are not")
    func listsProcessesUnderAClone() throws {
        let fm = FileManager.default
        let dir = URL(filePath: try scratchDirectory("runner-processes").path(percentEncoded: false)).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: dir) }
        let runners = dir.appending(path: "runners")
        let root = runners.appending(path: "crossover-winecx-11.17").path(percentEncoded: false)
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        let ps = dir.appending(path: "ps")
        try """
            #!/bin/sh
            case "$*" in
            *comm=*) printf '  10 %s/CrossOver/bin/wineserver\\n  11 %s/CrossOver/bin/wine\\n  12 /usr/bin/other\\n  13 %sx/bin/wine\\n' "\(root)" "\(root)" "\(root)" ;;
            *) printf '10 %s/CrossOver/bin/wineserver\\n11 C:\\\\windows\\\\system32\\\\explorer.exe /desktop\\n' "\(root)" ;;
            esac
            """.write(to: ps, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ps.path(percentEncoded: false))

        let found = try #require(RunnerInstaller.processes(in: runners, ps: ps.path(percentEncoded: false)))
        #expect(found == [Self.process(10, "wineserver"), Self.process(11, "explorer.exe")])
        #expect(RunnerInstaller.processes(in: runners, ps: "/nonexistent/ps") == nil)
        #expect(RunnerInstaller.processes(in: dir.appending(path: "none"), ps: "/nonexistent/ps") == [])
    }

    @Test("Game guard sees the launcher shell after Wine renames the game, and ignores leftover wineserver")
    func gameMayRunDetectsLauncherShellAndExcludesServer() throws {
        let fm = FileManager.default
        let dir = URL(filePath: try scratchDirectory("runner-game-guard").path(percentEncoded: false)).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: dir) }
        let runners = dir.appending(path: "runners")
        let root = runners.appending(path: "crossover-winecx-11.17").path(percentEncoded: false)
        let launchers = dir.appending(path: "launchers")
        let launcherRoot = launchers.path(percentEncoded: false)
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: launchers, withIntermediateDirectories: true)

        func fakePS(_ name: String, script: String) throws -> String {
            let url = dir.appending(path: name)
            try script.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path(percentEncoded: false))
            return url.path(percentEncoded: false)
        }

        // Realistic running game after Steam force-quit: Wine renamed the game process to a Windows
        // path, wineserver is on the engine path, and the launcher shell stays alive in args=.
        let runningGamePS = try fakePS("ps-running-game", script: """
            #!/bin/sh
            case "$*" in
            *comm=*)
                printf '  10 %s/CrossOver/bin/wineserver\\n  20 /bin/sh\\n  21 S:\\\\SteamLibrary\\\\steamapps\\\\common\\\\My Game\\\\Game.exe\\n' "\(root)"
                ;;
            *-p*)
                printf '10 %s/CrossOver/bin/wineserver\\n' "\(root)"
                ;;
            *)
                printf '%s/CrossOver/bin/wineserver\\n/bin/sh %s/4150720/My Game.app/Contents/MacOS/launcher S:\\\\SteamLibrary\\\\steamapps\\\\common\\\\My Game\\\\Game.exe\\nS:\\\\SteamLibrary\\\\steamapps\\\\common\\\\My Game\\\\Game.exe -fullscreen\\n' "\(root)" "\(launcherRoot)"
                ;;
            esac
            """)
        let foundProcesses = try #require(RunnerInstaller.processes(in: runners, ps: runningGamePS))
        #expect(foundProcesses == [Self.process(10, "wineserver")])
        #expect(RunnerInstaller.gameMayRun(launchers: launchers, ps: runningGamePS, steamOpen: { false }))
        let liveActivity = try #require(RunnerInstaller.activity(
            in: runners,
            processes: { RunnerInstaller.processes(in: $0, ps: runningGamePS) },
            launching: { "winecx-11.17" },
            gameMayRun: { RunnerInstaller.gameMayRun(launchers: launchers, ps: runningGamePS, steamOpen: { false }) }
        ))
        #expect(!liveActivity.outlivedSteam && !liveActivity.isLeftover)

        // Setup / early launch before the launcher shell or before Wine renames the loader:
        // a non-server process under launchers/ still counts as a game running.
        let earlyLoaderPS = try fakePS("ps-early-loader", script: """
            #!/bin/sh
            case "$*" in
            *comm=*)
                printf '  10 %s/CrossOver/bin/wineserver\\n  20 %s/4150720/My Game.app/Contents/MacOS/wine\\n' "\(root)" "\(launcherRoot)"
                ;;
            *-p*)
                printf '20 %s/4150720/My Game.app/Contents/MacOS/wine\\n' "\(launcherRoot)"
                ;;
            *)
                printf '%s/CrossOver/bin/wineserver\\n%s/4150720/My Game.app/Contents/MacOS/wine\\n' "\(root)" "\(launcherRoot)"
                ;;
            esac
            """)
        #expect(RunnerInstaller.gameMayRun(launchers: launchers, ps: earlyLoaderPS, steamOpen: { false }))

        // Teardown leftover: launcher shell has exited, only wineserver remains on the engine path,
        // and unrelated tools referencing launchers/ paths do not trigger the guard.
        let engineLeftoverPS = try fakePS("ps-engine-leftover", script: """
            #!/bin/sh
            case "$*" in
            *comm=*)
                printf '  10 %s/CrossOver/bin/wineserver\\n  30 /usr/bin/tail\\n' "\(root)"
                ;;
            *-p*)
                printf '10 %s/CrossOver/bin/wineserver\\n' "\(root)"
                ;;
            *)
                printf '%s/CrossOver/bin/wineserver\\ntail -f %s/4150720/bridgeplay-wine.log\\ncat %s/4150720/My Game.app/Contents/MacOS/launcher\\n' "\(root)" "\(launcherRoot)" "\(launcherRoot)"
                ;;
            esac
            """)
        #expect(!RunnerInstaller.gameMayRun(launchers: launchers, ps: engineLeftoverPS, steamOpen: { false }))
        let leftoverActivity = try #require(RunnerInstaller.activity(
            in: runners,
            processes: { RunnerInstaller.processes(in: $0, ps: engineLeftoverPS) },
            launching: { "winecx-11.17" },
            gameMayRun: { RunnerInstaller.gameMayRun(launchers: launchers, ps: engineLeftoverPS, steamOpen: { false }) }
        ))
        #expect(leftoverActivity.outlivedSteam && leftoverActivity.isLeftover)

        // Direct launcher execution (without a shell prefix) and /./ path normalization also guard.
        let directLauncherPS = try fakePS("ps-direct-launcher", script: """
            #!/bin/sh
            case "$*" in
            *comm=*)
                printf '  10 %s/CrossOver/bin/wineserver\\n' "\(root)"
                ;;
            *-p*)
                printf '10 %s/CrossOver/bin/wineserver\\n' "\(root)"
                ;;
            *)
                printf '%s/4150720/./My Game.app/Contents/MacOS/launcher\\n' "\(launcherRoot)"
                ;;
            esac
            """)
        #expect(RunnerInstaller.gameMayRun(launchers: launchers, ps: directLauncherPS, steamOpen: { false }))

        // Real leftover where wineserver itself is under launchers/: excluded from the game check
        // (including wineserver-arm64 and wineserver-x86).
        let launcherServerPS = try fakePS("ps-launcher-server", script: """
            #!/bin/sh
            case "$*" in
            *comm=*)
                printf '  10 %s/4150720/My Game.app/Contents/MacOS/wineserver\\n  11 %s/4150720/My Game.app/Contents/MacOS/wineserver-arm64\\n  12 %s/4150720/My Game.app/Contents/MacOS/wineserver-x86\\n' "\(launcherRoot)" "\(launcherRoot)" "\(launcherRoot)"
                ;;
            *-p*)
                printf '10 %s/4150720/My Game.app/Contents/MacOS/wineserver\\n11 %s/4150720/My Game.app/Contents/MacOS/wineserver-arm64\\n12 %s/4150720/My Game.app/Contents/MacOS/wineserver-x86\\n' "\(launcherRoot)" "\(launcherRoot)" "\(launcherRoot)"
                ;;
            *)
                printf '%s/4150720/My Game.app/Contents/MacOS/wineserver\\n%s/4150720/My Game.app/Contents/MacOS/wineserver-arm64\\n%s/4150720/My Game.app/Contents/MacOS/wineserver-x86\\n' "\(launcherRoot)" "\(launcherRoot)" "\(launcherRoot)"
                ;;
            esac
            """)
        #expect(!RunnerInstaller.gameMayRun(launchers: launchers, ps: launcherServerPS, steamOpen: { false }))

        // Failed ps (either args= or comm=) stays fail-closed, and open Steam always guards.
        let failCommPS = try fakePS("ps-fail-comm", script: """
            #!/bin/sh
            case "$*" in
            *comm=*) exit 1 ;;
            *) printf '%s/CrossOver/bin/wineserver\\n' "\(root)" ;;
            esac
            """)
        #expect(RunnerInstaller.gameMayRun(launchers: launchers, ps: failCommPS, steamOpen: { false }))
        #expect(RunnerInstaller.gameMayRun(launchers: launchers, ps: "/nonexistent/ps", steamOpen: { false }))
        #expect(RunnerInstaller.gameMayRun(launchers: launchers, ps: engineLeftoverPS, steamOpen: { true }))
    }

    @Test("Only Wine processes with no run script live count as leftovers")
    func decidesLeftovers() throws {
        let runners = try scratchDirectory("runner-activity")
        defer { try? FileManager.default.removeItem(at: runners) }
        try FileManager.default.createDirectory(at: runners.appending(path: "crossover-winecx-11.17"), withIntermediateDirectories: true)
        let found = Self.leftover.processes

        let left = try #require(RunnerInstaller.activity(in: runners, processes: { _ in found }, launching: { nil }))
        #expect(left.isLeftover)
        #expect(left.build == "winecx-11.17")

        let starting = try #require(RunnerInstaller.activity(in: runners, processes: { _ in found }, launching: { "winecx-11.17" }))
        #expect(!starting.isLeftover)

        let scriptOnly = try #require(RunnerInstaller.activity(in: runners, processes: { _ in [] }, launching: { "winecx-11.17" }))
        #expect(scriptOnly.launching && scriptOnly.processes.isEmpty && !scriptOnly.isLeftover)

        // ps failing still counts the clone as busy, but nothing is offered for stopping.
        let unknown = try #require(RunnerInstaller.activity(in: runners, processes: { _ in nil }, launching: { nil }))
        #expect(unknown.build == "winecx-11.17" && unknown.processesUnknown && !unknown.isLeftover)
        let unknownWithScript = try #require(RunnerInstaller.activity(in: runners, processes: { _ in nil }, launching: { "winecx-11.17" }))
        #expect(unknownWithScript.launching && unknownWithScript.processesUnknown && !unknownWithScript.isLeftover)

        #expect(RunnerInstaller.activity(in: runners, processes: { _ in [] }, launching: { nil }) == nil)

        // ps failing for the run scripts may hide a game that is starting: never a leftover.
        let blind = try #require(RunnerInstaller.activity(in: runners, processes: { _ in found },
                                                          launching: { throw RunnerInstaller.ProcessListFailed() }))
        #expect(blind.launching && !blind.isLeftover)
        #expect(RunnerInstaller.activity(in: runners, processes: { _ in [] },
                                         launching: { throw RunnerInstaller.ProcessListFailed() }) == nil)
    }

    @Test("A run script that outlived Steam with only wineserver left is a leftover (#6899)")
    func serverLeftAfterSteam() throws {
        let runners = try scratchDirectory("runner-outlived")
        defer { try? FileManager.default.removeItem(at: runners) }
        try FileManager.default.createDirectory(at: runners.appending(path: "crossover-winecx-11.17"), withIntermediateDirectories: true)
        let servers = [Self.process(10, "wineserver"), Self.process(11, "wineserver")]

        let left = try #require(RunnerInstaller.activity(in: runners, processes: { _ in servers },
                                                         launching: { "winecx-11.17" }, gameMayRun: { false }))
        #expect(left.launching && left.outlivedSteam && left.isLeftover)
        #expect(left.refusal(step: "s", plain: "p", named: "n").busyRunner == left)

        let steam = try #require(RunnerInstaller.activity(in: runners, processes: { _ in servers },
                                                          launching: { "winecx-11.17" }, gameMayRun: { true }))
        #expect(!steam.isLeftover)

        // A Windows program beside the server may be the game: never a leftover while a script runs.
        let game = try #require(RunnerInstaller.activity(in: runners, processes: { _ in servers + [Self.process(12, "Game.exe")] },
                                                         launching: { "winecx-11.17" },
                                                         gameMayRun: { Issue.record("Steam was asked"); return false }))
        #expect(!game.isLeftover)

        // A failed script check is not a script that outlived Steam: it stays fail-closed.
        let unknown = try #require(RunnerInstaller.activity(in: runners, processes: { _ in servers },
                                                            launching: { throw CocoaError(.fileReadUnknown) },
                                                            gameMayRun: { Issue.record("Steam was asked"); return false }))
        #expect(unknown.launching && !unknown.outlivedSteam && !unknown.isLeftover)

        let arm64 = RunnerActivity(build: "b", processes: [Self.process(1, "wineserver-arm64")], launching: true)
        var closed = arm64
        closed.noteSteam(gameMayRun: { false })
        #expect(closed.isLeftover)
    }

    @Test("Stopping a server whose script outlived Steam waits for the script, without SIGKILL")
    func stopsServerLeftAfterSteam() throws {
        var confirmed = RunnerActivity(build: "winecx-11.17", processes: [Self.process(10, "wineserver")], launching: true)
        confirmed.noteSteam(gameMayRun: { false })
        let scriptOnly = RunnerActivity(build: "winecx-11.17", launching: true)

        let ends = Signals()
        var looks = 0
        try RunnerInstaller.stopLeftovers(confirmed, steamRunning: { false }, busy: {
            looks += 1
            return ends.all.isEmpty ? confirmed : (looks < 4 ? scriptOnly : nil)
        }, signal: ends.add, pause: {})
        #expect(ends.kinds == [SIGTERM])

        // A script that never ends is reported, and the gone pids get no SIGKILL.
        let stays = Signals()
        let stuck = #expect(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(confirmed, steamRunning: { false },
                                              busy: { stays.all.isEmpty ? confirmed : scriptOnly },
                                              signal: stays.add, pause: {}, patience: 3)
        }
        #expect(stuck?.detail.contains("wineserver") == true)
        #expect(stays.kinds == [SIGTERM])

        // A pid that went away and shows up again may have been reused: it gets no signal.
        let reused = Signals()
        var polls = 0
        try RunnerInstaller.stopLeftovers(confirmed, steamRunning: { false }, busy: {
            guard !reused.all.isEmpty else { return confirmed }
            polls += 1
            return polls == 1 ? scriptOnly : confirmed
        }, signal: reused.add, pause: {}, patience: 3)
        #expect(reused.kinds == [SIGTERM])

        // A failed ps during the stop loop is never mistaken for "only the script is left".
        let psFailed = RunnerActivity(build: "winecx-11.17", launching: true, processesUnknown: true)
        let failedSignals = Signals()
        var failedPolls = 0
        let failedStop = #expect(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(confirmed, steamRunning: { false }, busy: {
                guard !failedSignals.all.isEmpty else { return confirmed }
                failedPolls += 1
                return failedPolls == 1 ? psFailed : confirmed
            }, signal: failedSignals.add, pause: {}, patience: 3)
        }
        #expect(failedStop?.detail.contains("wineserver") == true)
        #expect(failedSignals.kinds == [SIGTERM])

        // A failed ps after the server exited also reports the failure with the confirmed name.
        let lateFailSignals = Signals()
        var latePolls = 0
        let lateFail = #expect(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(confirmed, steamRunning: { false }, busy: {
                guard !lateFailSignals.all.isEmpty else { return confirmed }
                latePolls += 1
                return latePolls == 1 ? scriptOnly : psFailed
            }, signal: lateFailSignals.add, pause: {}, patience: 3)
        }
        #expect(lateFail?.detail.contains("wineserver") == true)
        #expect(lateFailSignals.kinds == [SIGTERM])

        // A plain leftover keeps the old rule: a run script showing up means a game is starting.
        let plain = Signals()
        #expect(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false },
                                              busy: { plain.all.isEmpty ? Self.leftover : scriptOnly },
                                              signal: plain.add, pause: {})
        }
    }

    @Test("The refusal names what runs, and only leftovers carry an offer")
    func refusalNamesProcesses() {
        let named = Self.leftover.refusal(step: "Repair Steam", plain: "plain", named: "named: \(Self.leftover.names).")
        #expect(named.detail.hasPrefix("named: wineserver"))
        #expect(named.detail.contains("explorer.exe"))
        #expect(named.busyRunner == Self.leftover)

        var starting = Self.leftover
        starting.launching = true
        let game = starting.refusal(step: "Repair Steam", plain: "plain", named: "named")
        #expect(game.detail == "named")
        #expect(game.busyRunner?.isLeftover == false)

        let bare = RunnerActivity(build: "27.0.0").refusal(step: "Repair Steam", plain: "plain", named: "named")
        #expect(bare.detail == "plain" && bare.busyRunner == nil)
    }

    @Test("The leftover hint says it for one process name, they for several")
    func leftoverHintAgrees() {
        #expect(Self.leftover.refusal(step: "s", plain: "p", named: "n").detail.contains("so they are"))
        let one = RunnerActivity(build: "winecx-11.17", processes: [
            RunnerProcess(pid: 1, name: "wineserver", build: "winecx-11.17"),
            RunnerProcess(pid: 2, name: "wineserver", build: "winecx-11.17"),
        ])
        #expect(one.refusal(step: "s", plain: "p", named: "n").detail.contains("so it is"))
    }

    @Test("Nothing is stopped while Steam is open or a game is starting")
    func refusesToStopUnderAGame() {
        let signals = Signals()
        #expect(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { true }, busy: { Self.leftover },
                                              signal: signals.add, pause: {})
        }
        var starting = Self.leftover
        starting.launching = true
        #expect(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false }, busy: { starting },
                                              signal: signals.add, pause: {})
        }
        #expect(signals.all.isEmpty)
    }

    @Test("Leftovers get SIGTERM, and SIGKILL only if they outlast it")
    func stopsLeftovers() throws {
        let gentle = Signals()
        try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false },
                                          busy: { gentle.all.isEmpty ? Self.leftover : nil },
                                          signal: gentle.add, pause: {})
        #expect(gentle.all.map(\.0) == [10, 11])
        #expect(gentle.kinds == [SIGTERM, SIGTERM])

        // explorer.exe ignores SIGTERM and only gets SIGKILL from the second pass.
        let stubborn = Signals()
        let stuck = RunnerActivity(build: "winecx-11.17", processes: [Self.process(11, "explorer.exe")])
        try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false },
                                          busy: { stubborn.kinds.contains(SIGKILL) ? nil : (stubborn.all.isEmpty ? Self.leftover : stuck) },
                                          signal: stubborn.add, pause: {}, patience: 3)
        #expect(stubborn.kinds == [SIGTERM, SIGTERM, SIGKILL])
        #expect(stubborn.all.last?.0 == 11)

        let immortal = Signals()
        let failure = try #require(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false }, busy: { stuck },
                                              signal: immortal.add, pause: {}, patience: 2)
        }
        #expect(failure.detail.contains("explorer.exe"))
        #expect(immortal.kinds == [SIGTERM, SIGKILL])
    }

    @Test("A game starting while leftovers stop ends the stop before SIGKILL")
    func gameStartingStopsTheStop() {
        let signals = Signals()
        var starting = Self.leftover
        starting.launching = true
        #expect(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false },
                                              busy: { signals.all.isEmpty ? Self.leftover : starting },
                                              signal: signals.add, pause: {})
        }
        #expect(signals.kinds == [SIGTERM, SIGTERM])
    }

    @Test("Only processes the user confirmed get a signal, even ones Wine starts while it stops")
    func signalsOnlyConfirmedProcesses() throws {
        // A process on another clone that the dialog never named is left alone.
        let other = RunnerProcess(pid: 20, name: "notepad.exe", build: "crossover-27")
        let both = RunnerActivity(build: "winecx-11.17", processes: Self.leftover.processes + [other])
        let skipped = Signals()
        try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false },
                                          busy: { skipped.all.isEmpty ? both : RunnerActivity(build: "crossover-27", processes: [other]) },
                                          signal: skipped.add, pause: {})
        #expect(skipped.all.map(\.0) == [10, 11])

        // A child started during the SIGTERM wait is neither terminated nor killed.
        let spawned = Signals()
        let child = Self.process(30, "winedevice.exe")
        let failure = try #require(throws: StepFailure.self) {
            try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false },
                                              busy: { spawned.all.isEmpty ? Self.leftover
                                                      : RunnerActivity(build: "winecx-11.17", processes: [Self.process(10, "wineserver"), child]) },
                                              signal: spawned.add, pause: {}, patience: 2)
        }
        #expect(!spawned.all.contains { $0.0 == 30 })
        #expect(spawned.all.map(\.0) == [10, 11, 10])
        #expect(failure.detail.contains("wineserver") && !failure.detail.contains("winedevice.exe"))

        // Nothing confirmed still runs: no signal, and the retry looks again.
        let none = Signals()
        try RunnerInstaller.stopLeftovers(Self.leftover, steamRunning: { false },
                                          busy: { RunnerActivity(build: "winecx-11.17", processes: [child]) },
                                          signal: none.add, pause: {})
        #expect(none.all.isEmpty)
    }

    @Test("Leftovers on two clones name both builds")
    func namesEveryBuild() {
        let two = RunnerActivity(build: "winecx-11.17", processes: Self.leftover.processes
                                 + [RunnerProcess(pid: 20, name: "wineserver", build: "crossover-27")])
        #expect(two.builds.contains("winecx-11.17") && two.builds.contains("crossover-27"))
        #expect(two.names.components(separatedBy: "wineserver").count == 2)
        #expect(RunnerActivity(build: "27.0.0").builds == "27.0.0")
    }

    @Test("Status's engine updates name what runs and offer to stop leftovers (#5664)")
    func engineUpdateRefusal() throws {
        #expect(throws: Never.self) { try RunnerInstaller.refuseIfBusy(step: "Download free WineCX engine", busy: { nil }) }

        let left = #expect(throws: StepFailure.self) {
            try RunnerInstaller.refuseIfBusy(step: "Download free WineCX engine", busy: { Self.leftover })
        }
        #expect(left?.step == "Download free WineCX engine")
        #expect(left?.detail.contains("wineserver") == true && left?.detail.contains("explorer.exe") == true)
        #expect(left?.detail.contains("left over") == true)
        #expect(left?.busyRunner == Self.leftover)

        var game = Self.leftover
        game.launching = true
        let playing = #expect(throws: StepFailure.self) { try RunnerInstaller.refuseIfBusy(step: "s", busy: { game }) }
        #expect(playing?.detail.contains("explorer.exe") == true && playing?.detail.contains("left over") == false)
        #expect(playing?.busyRunner?.isLeftover == false)

        // Only a run script: a game is starting, named by its build, nothing to stop.
        let script = #expect(throws: StepFailure.self) {
            try RunnerInstaller.refuseIfBusy(step: "s", busy: { RunnerActivity(build: "winecx-11.17", launching: true) })
        }
        #expect(script?.detail.contains("winecx-11.17") == true && script?.busyRunner == nil)
    }
}
